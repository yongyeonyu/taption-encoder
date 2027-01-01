import AppKit
import BOKKIBYOA
import Foundation

/// A private stdio session. No listener, persisted token, file argument or URL handler.
@MainActor @Observable
final class EncoderAgent {
    private(set) var connected = false
    private var deadline: Date?
    var enabled = false {
        didSet {
            if !enabled { cancellation = nil }
            if !enabled, let p = pending {
                setResult("rejected", for: p.id)
                pending = nil
            }
        }
    }
    struct Request {
        let command: AgentProposal
        var id: String { command.command.uuidString }
        let proposal: MacOutputSettings
        let previous: MacOutputSettings
        let selection: [MacQueueItem]
        let destination: URL?
        let unlimited: Bool
        let expires: ContinuousClock.Instant
    }
    @ObservationIgnored private var expiryTask: Task<Void, Never>?
    private(set) var pending: Request? {
        didSet {
            expiryTask?.cancel()
            expiryTask = nil
            guard let deadline = pending?.expires else { return }
            expiryTask = Task { [weak self] in
                do { try await Task.sleep(until: deadline, clock: .continuous) }
                catch { return }
                self?.expire()
            }
        }
    }
    private let conversation = UUID()
    private(set) var cancellation: String? {
        didSet {
            if cancellation != oldValue { recordChange() }
        }
    }
    private var running: String?
    private var percentages: [String:Int] = [:]
    func updateProgress(_ fraction: Double, video: UUID) {
        guard let id = running, seen[id]?.video == video, fraction.isFinite else { return }
        let value = Int(min(99,max(0, fraction * 100)))
        guard value > percentages[id,default:0] else { return }
        percentages[id] = value
        recordChange()
    }

    private var changes: [Int64] = []
    private var results: [String: String] = [:]
    private func recordChange() {
        changes.append(Int64(Date().timeIntervalSince1970 * 1000))
    }
    private func setResult(_ status: String, for id: String) {
        guard results[id] != status else { return }
        results[id] = status
        recordChange()
    }
    private var seen: [String: (settings: MacOutputSettings, video: UUID)] = [:]
    @ObservationIgnored private weak var model: MacEncoderModel?
    @ObservationIgnored private var initialized = false
    private static let presets = TaptionOutputResolutionPreset.standard + TaptionOutputResolutionPreset.devices

    func start(model: MacEncoderModel) {
        self.model = model
        guard CommandLine.arguments.contains("--encoder-mcp"), !connected else { return }
        let output = dup(STDOUT_FILENO)
        guard output >= 0 else { return }
        dup2(STDERR_FILENO, STDOUT_FILENO)
        if let raw = ProcessInfo.processInfo.environment["BOKKI_AGENT_UNTIL"], let epoch = TimeInterval(raw) {
            deadline = Date(timeIntervalSince1970: epoch)
        }
        signal(SIGPIPE, SIG_IGN)
        connected = true
        Task.detached(priority: .utility) { [weak self] in
            let pipe = FileHandle(fileDescriptor: output, closeOnDealloc: true)
            var line = Data()
            do {
                for try await byte in FileHandle.standardInput.bytes {
                    guard byte == 10 else {
                        if line.count >= 16384 { break }
                        line.append(byte)
                        continue
                    }
                    if let response = await self?.reply(line) {
                        try pipe.write(contentsOf: response + Data([10]))
                    }
                    line.removeAll(keepingCapacity: true)
                }
            } catch {}
            await self?.disconnect()
        }
    }

    private func disconnect() {
        connected = false
        enabled = false
        results.removeAll()
        seen.removeAll()
        running = nil
        percentages.removeAll()
        changes.removeAll()
    }

    private typealias Object = [String: Any]
    private func tools() -> [Object] {
        func tool(_ name: String, _ description: String, _ fields: [String: [String]]) -> Object {
            let properties: Object = fields.mapValues { options -> Object in
                options.isEmpty ? ["type":"string"] : ["type":"string", "enum":options]
            }
            return ["name":name, "description":description, "inputSchema":[
                "type":"object", "properties":properties, "required":Array(fields.keys).sorted(),
                "additionalProperties":false
            ] as Object]
        }
        return [
            tool("list_videos", "Waiting videos in visible order, by queue position and opaque video_id. No paths.", [:]),
            tool("list_presets", "Supported resolution keys, codecs and output formats.", [:]),
            tool("recommend_preset", "Suggest settings by goal without reading media.", ["goal":["source","share","compatibility"]]),
            tool("preview_encode", "Preview proposed settings without reading files or changing the queue.",
                 ["codec":["h264","hevc"],"format":["mp4","mov"],"resolution":Self.presets.map(\.rawValue)]),
            tool("request_encode", "Ask the user to review exactly one waiting video locally. Never starts conversion by itself.",
                 ["video_id":[],"id":[],"codec":["h264","hevc"],"format":["mp4","mov"],"resolution":Self.presets.map(\.rawValue)]),
            tool("get_changes", "Content-free change sequence after a nonnegative decimal cursor.", ["after":[]]),
            tool("get_progress", "Status and integer percentage for a single request.", ["id":[]]),
            tool("request_cancel", "Ask the owner to cancel this running conversion. Wait for confirmation.", ["id":[]]),
            tool("get_command_results", "Status of one request in this session.", ["id":[]])
        ]
    }

    func reply(_ data: Data) -> Data? {
        func encode(_ value: Object) -> Data? { try? JSONSerialization.data(withJSONObject: value,options:.sortedKeys) }
        let message = (try? JSONSerialization.jsonObject(with: data)) as? Object
        let id = message?["id"] ?? NSNull()
        func error(_ code: Int, _ text: String) -> Data? {
            encode(["jsonrpc":"2.0","id":id,"error":["code":code,"message":text] as Object])
        }
        guard let message, message["jsonrpc"] as? String == "2.0",
              let method = message["method"] as? String else { return error(-32600,"Invalid request") }
        guard message["id"] != nil else { return nil }
        guard id is String || (id is NSNumber && CFGetTypeID(id as CFTypeRef) != CFBooleanGetTypeID()) else {
            return encode(["jsonrpc":"2.0","id":NSNull(),"error":["code":-32600,"message":"Invalid id"] as Object])
        }
        func result(_ value: Object) -> Data? { encode(["jsonrpc":"2.0","id":id,"result":value]) }
        let params = message["params"] as? Object ?? [:]
        switch method {
        case "initialize":
            initialized = true
            return result(["protocolVersion":"2025-06-18","capabilities":["tools":Object()],
                           "serverInfo":["name":"bokki-encoder","version":"1.0"]])
        case "ping": return result([:])
        default: break
        }
        guard initialized else { return error(-32002,"Initialize first") }
        if method == "tools/list" { return result(["tools":tools()]) }
        guard method == "tools/call" else { return error(-32601,"Unknown method") }
        guard let name = params["name"] as? String,
              let args = (params["arguments"] ?? Object()) as? [String:String] else { return error(-32602,"Invalid arguments") }
        func text(_ value: String, failed: Bool = false) -> Data? {
            result(["content":[["type":"text","text":value]],"isError":failed])
        }
        switch name {
        case "list_presets" where args.isEmpty:
            return text("hevc h264 | mp4 mov | " + Self.presets.map(\.rawValue).joined(separator:" "))
        case "recommend_preset" where args.count == 1:
            guard let goal = args["goal"], let value = ["share":"hevc hd720 mp4","source":"hevc source mp4",
                "compatibility":"h264 fullHD mp4 (SDR only)"][goal] else { return error(-32602,"Invalid goal") }
            return text(value)
        case "list_videos" where args.isEmpty:
            expire()
            guard enabled, let model else { return text("Agent disabled",failed:true) }
            let videos: [Object] = model.items.enumerated().compactMap { index, item in
                guard item.state == .waiting else { return nil }
                return ["position":index + 1, "video_id":item.id.uuidString]
            }
            guard let encoded = try? JSONSerialization.data(withJSONObject:videos) else { return error(-32603,"Queue error") }
            return text(String(decoding:encoded,as:UTF8.self))
        case "request_encode" where args.count == 5, "preview_encode" where args.count == 3:
            guard let codec = args["codec"], ["hevc","h264"].contains(codec),
                  let format = args["format"], ["mov","mp4"].contains(format),
                  let resolution = Self.presets.first(where: { $0.rawValue == args["resolution"] }) else {
                return error(-32602,"Invalid settings")
            }
            if name == "preview_encode" {
                return text([codec,MacOutputSettings.title(for:resolution),format].joined(separator:" · "))
            }
            guard EncoderAgentPolicy.allows(EncoderAgentPolicy.requests) else { return text("Encoding requests disabled",failed:true) }
            guard let inputID = args["id"], let uuid = UUID(uuidString:inputID) else { return error(-32602,"Provide a request UUID") }
            expire()
            guard enabled, let model else { return text("Enable AI Agent in the Encoder menu first.",failed:true) }
            let key = uuid.uuidString
            let proposal = MacOutputSettings(codec: codec == "hevc" ? .hevc : .h264, resolution: resolution,
                                             container: format == "mov" ? .mov : .mp4)
            guard let raw = args["video_id"], let target = UUID(uuidString:raw) else { return error(-32602,"Provide video_id") }
            if let old = seen[key] {
                return old.settings == proposal && old.video == target ? text(key) : text("Duplicate ID with different settings", failed:true)
            }
            guard !model.isImporting, !model.isConverting, pending == nil,
                  results.count < 100 else { return text("Not ready. Check the local queue or pending request.",failed:true) }
            guard let video = model.items.first(where: { $0.id == target && $0.state == .waiting }) else {
                return text("Video unavailable",failed:true)
            }
            seen[key] = (proposal,target)
            let command = AgentProposal(conversation:conversation, command:uuid, target:target,
                                        options:UUID(), revision:0, tool:name)
            pending = Request(command:command, proposal:proposal, previous:model.settings,
                              selection:[video], destination:model.outputFolderURL,
                              unlimited:LifetimeUnlock.isActive, expires:.now.advanced(by:.seconds(300)))
            setResult("pending", for: key)
            return text(key)
        case "get_changes" where args.count == 1:
            expire()
            guard enabled, let raw = args["after"], let cursor = Int(raw), changes.indices.contains(cursor) || cursor == changes.count else {
                return text("Unavailable cursor",failed:true)
            }
            let end = min(changes.count, cursor + 50)
            let events: [Object] = (cursor..<end).map { ["seq":$0+1, "entity":"encoder", "at":changes[$0]] }
            guard let data = encode(["events":events,"next_cursor":end,"last_seq":changes.count,"has_more":end < changes.count]),
                  let page = try? JSONDecoder().decode(AgentChangePage.self,from:data), page.follows(cursor) else {
                return error(-32603,"Invalid change sequence")
            }
            return text(String(decoding:data,as:UTF8.self))
        case "request_cancel" where args.count == 1:
            expire()
            guard EncoderAgentPolicy.allows(EncoderAgentPolicy.cancellation), enabled, let id = args["id"]?.uppercased(), running == id, results[id] == "running",
                  model?.isConverting == true else { return text("No matching active conversion",failed:true) }
            if cancellation != id { cancellation = id }
            return text("cancel_pending")
        case "get_progress" where args.count == 1:
            expire()
            guard enabled, let id = args["id"]?.uppercased(), let status = results[id] else { return text("Unknown request",failed:true) }
            let state = cancellation == id ? "cancel_pending" : status
            return text("\(state) \(percentages[id, default:0])%")
        case "get_command_results" where args.count == 1:
            expire()
            guard enabled, let key = args["id"], let status = results[key.uppercased()] else { return text("Unknown request",failed:true) }
            return text(status)
        default: return error(-32602,"Unsupported tool or arguments")
        }
    }

    func expire() {
        if let deadline, deadline <= Date() { disconnect() }
        if let p = pending, p.expires <= .now {
            setResult("expired", for: p.id)
            pending = nil
        }
    }

    func review() {
        expire()
        if let id = cancellation {
            let alert = NSAlert()
            alert.messageText = String(localized:"AI requests cancellation")
            alert.informativeText = model?.items.first(where:{ $0.id == seen[id]?.video })?.displayName ?? ""
            alert.addButton(withTitle:String(localized:"Keep converting"))
            alert.addButton(withTitle:String(localized:"Cancel conversion"))
            resolveCancellation(id, approve:alert.runModal() == .alertSecondButtonReturn)
            return
        }
        guard let p = pending else { return }
        let alert = NSAlert()
        alert.messageText = String(localized:"Review AI encoding request")
        let names = p.selection.map { $0.displayName.components(separatedBy:.newlines).joined(separator:" ") }.joined(separator:"\n")
        let cost = p.unlimited ? "∞" : "★ × \(p.selection.count)"
        let agent = ProcessInfo.processInfo.environment["BOKKI_AGENT_NAME"] ?? "MCP"
        alert.informativeText = [agent, "\(p.selection.count) × \(p.proposal.summary)", cost, p.destination?.path ?? String(localized:"Automatic Save Location"),
                                 String(names.prefix(800)) + (names.count > 800 ? "…" : "")].joined(separator:"\n")
        alert.addButton(withTitle:String(localized:"Reject"))
        alert.addButton(withTitle:String(localized:"Approve and convert"))
        resolve(p, approve:alert.runModal() == .alertSecondButtonReturn)
    }

    func resolveCancellation(_ id: String, approve: Bool) {
        expire()
        guard enabled, cancellation == id, running == id, results[id] == "running" else { return }
        cancellation = nil
        if approve && EncoderAgentPolicy.allows(EncoderAgentPolicy.cancellation) { model?.cancel() }
    }

    func resolve(_ p: Request, approve: Bool) {
        expire()
        guard enabled, pending?.command == p.command, let model else { return }
        pending = nil
        guard approve, EncoderAgentPolicy.allows(EncoderAgentPolicy.requests) else { setResult("rejected", for: p.id); return }
        guard !model.isImporting, !model.isConverting, model.settings == p.previous,
              model.outputFolderURL == p.destination, p.unlimited == LifetimeUnlock.isActive,
              let video = p.selection.first, video.id == p.command.target, model.items.contains(video) else {
            setResult("stale", for: p.id)
            model.message = String(localized:"Queue or settings changed. Request approval again.")
            return
        }
        model.startConverting(target:p.command.target, proposal:p.proposal)
        guard model.isConverting else {
            setResult("failed", for: p.id)
            return
        }
        running = p.id
        setResult("running", for: p.id)
        model.agentCompletion = { [weak self] status in
            guard let self, self.results[p.id] == "running" else { return }
            self.running = nil
            self.cancellation = nil
            if status == "applied" { self.percentages[p.id] = 100 }
            self.setResult(status, for: p.id)
        }
    }
}
