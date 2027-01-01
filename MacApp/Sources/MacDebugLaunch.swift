#if DEBUG
import AppKit
import Foundation

/// Debug builds only: `--bokki-convert-on-launch <file> [...]` converts the files without the popover,
/// prints one `BOKKI_RESULT` line per file and quits. Add `--taption-debug-pro` to skip the Star wallet.
/// Used to check the conversion path on the Mac from the command line.
enum MacDebugLaunch {
    static let convertArgument = "--bokki-convert-on-launch"

    @MainActor
    static func runIfRequested(model: MacEncoderModel, arguments: [String] = ProcessInfo.processInfo.arguments) {
        LifetimeUnlock.applyDebugOverrideIfRequested(arguments: arguments)
        guard let index = arguments.firstIndex(of: convertArgument) else { return }
        let urls = arguments[(index + 1)...]
            .prefix { !$0.hasPrefix("--") }
            .map { URL(fileURLWithPath: $0) }
        Task { @MainActor in
            await model.refreshWallet()
            await model.add(urls: urls)
            model.startConverting()
            while model.isConverting {
                try? await Task.sleep(for: .milliseconds(200))
            }
            for item in model.items {
                print("BOKKI_RESULT \(item.displayName): \(item.state)")
            }
            if let message = model.message { print("BOKKI_MESSAGE \(message)") }
            NSApp.terminate(nil)
        }
    }
}
#endif

#if DEBUG
import SwiftUI

/// Debug builds only: `--bokki-preview-window` shows the popover with sample rows in an ordinary window at the
/// top left of the screen (add `--bokki-preview-store` for the store page), so it can be captured with
/// `screencapture` without clicking the menu bar. The sample model never touches the wallet or the App Store.
enum MacDebugPreviewWindow {
    static let argument = "--bokki-preview-window"
    @MainActor private static var window: NSWindow?

    @MainActor
    static func showIfRequested(arguments: [String] = ProcessInfo.processInfo.arguments) {
        guard arguments.contains(argument) else { return }
        let model = MacEncoderModel.debugSample()
        let view = MenuBarPopoverView(model: model, startsInStore: arguments.contains("--bokki-preview-store"))
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.styleMask = [.borderless]
        window.setFrameTopLeftPoint(NSPoint(x: 40, y: (NSScreen.main?.frame.maxY ?? 900) - 80))
        window.level = .floating
        window.makeKeyAndOrderFront(nil)
        self.window = window
    }
}
#endif

#if DEBUG
/// Local smoke checks run only under the isolated test bundle ID, never with the installed wallet.
@MainActor
enum MacSettingsChecks {
    private struct Entitlement: LifetimeUnlockStoring {
        let isUnlocked: Bool
        func setUnlocked(_ unlocked: Bool) {}
    }

    private struct RefundFailureWallet: StarWalletManaging, Sendable {
        let wallet: FakeStarWalletStore
        func currentSnapshot() async -> StarWalletSnapshot { await wallet.currentSnapshot() }
        func consumeStar(source: String) async throws -> StarWalletSnapshot {
            try await wallet.consumeStar(source: source)
        }
        func refundStar(source: String) async throws -> StarWalletSnapshot { throw CocoaError(.fileWriteUnknown) }
        func earnStar(source: String) async throws -> StarWalletSnapshot { throw CocoaError(.featureUnsupported) }
        func creditPurchase(product: StoreProduct, transactionID: UInt64) async throws -> Int { 0 }
        func revokePurchase(transactionID: UInt64) async throws -> Int { 0 }
    }

    static func makeIfRequested() -> MacEncoderModel? {
        guard Bundle.main.bundleIdentifier == "com.bokki.encoder.settingscheck",
              let path = ProcessInfo.processInfo.environment["BOKKI_SETTINGS_CHECK"] else { return nil }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let folder = root.appendingPathComponent("out", isDirectory: true)
        LifetimeUnlock.store = Entitlement(isUnlocked: true)
        let wallet = FakeStarWalletStore()
        let model = MacEncoderModel.isolatedCheckModel(wallet: wallet, folder: folder)
        Task { @MainActor in
            do {
                if ProcessInfo.processInfo.environment["BOKKI_AGENT_FIXTURE"] == "1",
                   CommandLine.arguments.contains("--encoder-mcp") {
                    // Isolated fake wallet. Restrict this test to a single generated movie and fixed policy.
                    let fixture = root.appendingPathComponent("inputs/synthetic.mov")
                    await model.add(urls: [fixture])
                    try check(model.items.count == 1, "Expected one synthetic clip")
                    model.agent.enabled = true
                    model.agent.start(model: model)
                    let until = ContinuousClock.now.advanced(by: .seconds(180))
                    while model.agent.connected && ContinuousClock.now < until {
                        if let request = model.agent.pending {
                            let valid = request.selection.count == 1 && request.selection.first?.sourceURL == fixture
                                && request.proposal == MacOutputSettings(codec:.hevc, resolution:.hd720, container:.mp4)
                            model.agent.resolve(request, approve:valid)
                        }
                        try await Task.sleep(for:.milliseconds(100))
                    }
                    return
                }
                if let target = ProcessInfo.processInfo.environment["BOKKI_FRAME_CHECK"] {
                    model.settings.codec = target == "h264" ? .h264 : .hevc
                    if ProcessInfo.processInfo.environment["BOKKI_FRAME_MOV"] == "1" { model.settings.container = .mov }
                    await model.add(urls: [root.appendingPathComponent("inputs", isDirectory: true)])
                    try check(!model.items.isEmpty, "No frame fixtures imported")
                    model.startConverting()
                    while model.isConverting { try await Task.sleep(for: .milliseconds(100)) }
                    for item in model.items { print("FRAME_CHECK", item.displayName, item.state) }
                    try check(model.items.allSatisfy {
                        if case .done = $0.state { return true }
                        return false
                    }, "Incomplete conversion")
                } else if ProcessInfo.processInfo.environment["BOKKI_COMPARE_SPEED"] == "1" {
                    try await compareSpeed(root: root)
                } else {
                    try await run(model, wallet: wallet, root: root)
                }
                print("MAC_SETTINGS_OK")
                exit(0)
            } catch {
                print("MAC_SETTINGS_FAILURE", error)
                exit(1)
            }
        }
        return model
    }

    static func compareSpeed(root: URL) async throws {
        let engine = TaptionVideoCore(services: TaptionVideoCoreServices(
            inspector: AVFoundationMediaInspector(), encoder: AVFoundationHEVCEncoderService(),
            storageChecker: FileSystemStorageChecker(),
            pendingSaveStore: FilePendingSaveStore(fileURL: root.appendingPathComponent("bench.json"),
                                                   recoveryDirectoryURL: root, orphanedOutputCutoff: nil),
            saveGateAuthorizer: MacSaveGate()))
        let software = ProcessInfo.processInfo.environment["BOKKI_COMPARE_CLOCK"] == "1"
        let source = root.appendingPathComponent(software ? "input.webm" : "input.mp4")
        let originalClockSetting = SW_ClockFreeDecode.isEnabled
        defer { SW_ClockFreeDecode.isEnabled = originalClockSetting }
        for (index, fast) in [false, true, true, false, false, true, true, false].enumerated() {
            if software { SW_ClockFreeDecode.isEnabled = fast }
            let prior = SW_ClockFreeDecode.completedRunCount
            let start = ProcessInfo.processInfo.systemUptime
            let output = root.appendingPathComponent("trial-\(index).mp4")
            let policy = TaptionVideoOutputPolicy(advancedOptions: .init(optimizationProfile: fast && !software ? .performance : nil))
            let job = try await engine.prepareSingleAssetJob(sourceURL: source, temporaryOutputURL: output,
                                                             outputPolicy: policy)
            let result = try await engine.encodePreparedJob(job) { _ in }
            if let state = result.pendingSaveState { try await engine.services.pendingSaveStore.removePendingState(id: state.id) }
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            if software {
                let expected = try SW_VP8FrameAudit.sourceCount(source)
                try await SW_VP8FrameAudit.verify(output, expected: expected)
                print("VERIFIED", index, expected)
            }
            let copied = result.usedLosslessCopy == true
            let label = software ? (fast ? "clockFree" : "paced") : (fast ? "performance" : "default")
            print("SPEED", index, label, copied ? "copy" : "encode", elapsed, SW_ClockFreeDecode.completedRunCount - prior)
            fflush(stdout)
            if index == 0 && !software {
                let copy = root.appendingPathComponent("unchanged.mp4")
                let second = try await engine.prepareSingleAssetHEVCJob(sourceURL: output, temporaryOutputURL: copy)
                let same = try await engine.encodePreparedJob(second) { _ in }
                try check(same.usedLosslessCopy == true &&
                          FileManager.default.contentsEqual(atPath: output.path, andPath: copy.path), "HEVC copy")
                if let state = same.pendingSaveState { try await engine.services.pendingSaveStore.removePendingState(id: state.id) }
            }
        }
    }

    struct CheckFailure: Error { let reason: String }
    static func check(_ condition: Bool, _ reason: String) throws {
        guard condition else { throw CheckFailure(reason: reason) }
    }

    static func run(_ model: MacEncoderModel, wallet: FakeStarWalletStore, root: URL) async throws {
        let inputs = root.appendingPathComponent("inputs")
        let source = inputs.appendingPathComponent("clip.mov")
        let broken = root.appendingPathComponent("broken.mp4")
        try await checkAgent(source:source, root:root)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try check(board.writeObjects([inputs as NSURL, source as NSURL]), "Finder pasteboard")
        let urls = MenuBarAppDelegate.selectedFiles(board)
        try check(urls.map(\.path) == [inputs.path, source.path], "Finder multi-selection")
        await model.add(urls: urls + [source])
        try check(model.waitingCount == 2, "Folder scan or duplicate filtering")
        await model.add(urls: [inputs, source])
        try check(model.items.count == 2 && model.message == nil, "Already queued files should be ignored")
        try check(model.items.allSatisfy { $0.sourceFolder?.path == inputs.path }, "First import keeps the folder layout")
        let ids = model.items.map(\.id)
        try check(model.reorder(ids[1], onto: ids[0]) && model.items.first?.id == ids[1], "Queue priority")
        try check(model.reorder(ids[0], onto: ids[1]), "Restore order")
        let preview = MacEncoderModel.isolatedCheckModel(wallet: wallet, folder: root)
        preview.restoreAutomaticSaving()
        await preview.add(urls: [inputs])
        try await checkPopover(preview, root: root)
        model.settings = preview.settings
        for (codec, resolution, container) in [
            (model.settings.codec, model.settings.resolution, model.settings.container),
            (.hevc, .source, .mp4),
            (.hevc, .hd720, .mov), (.h264, .hd720, .mp4), (.h264, .source, .mov)
        ] {
            model.settings = .init(codec: codec, resolution: resolution, container: container)
            await model.add(urls: [inputs])
            print("BATCH", model.settings.summary)
            model.startConverting()
            model.settings = .init()
            try await waitForFinish(model)
            try check(model.items.count == 2, "Batch count")
            for item in model.items {
                guard case .done(let url) = item.state else { throw CheckFailure(reason: String(describing: item.state)) }
                let asset = try await AVFoundationMediaInspector().inspectVideo(at: url)
                print("OUTPUT", url.lastPathComponent, asset.videoTrack?.codec.rawValue ?? "missing")
                try check(asset.videoTrack?.codec == codec && url.pathExtension == container.defaultFileExtension,
                          "Codec or extension")
                if resolution == .source && codec == .h264 && container == .mov {
                    try check(FileManager.default.contentsEqual(atPath: item.sourceURL.path, andPath: url.path),
                              "Unchanged H.264 MOV was re-encoded")
                }
                let portrait = item.displayName == "portrait.mov"
                let width = resolution == .source ? 1920 : 1280
                let height = resolution == .source ? 1080 : 720
                try check(asset.videoTrack?.displaySize == TaptionPixelSize(
                    width: portrait ? height : width, height: portrait ? width : height), "Dimensions")
            }
            model.clearFinished()
        }
        let automatic = MacEncoderModel.isolatedCheckModel(wallet: wallet, folder: root)
        automatic.restoreAutomaticSaving()
        let sub = root.appendingPathComponent("group/nested", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source, to: sub.appendingPathComponent("item.mov"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("group_BOKKI"), withIntermediateDirectories: true)
        await automatic.add(urls: [source, sub.deletingLastPathComponent()])
        automatic.settings = .init(codec: .h264, resolution: .source, container: .mov)
        automatic.startConverting()
        try await waitForFinish(automatic)
        for relative in ["inputs/clip_BOKKI.mov", "group_BOKKI 2/nested/item_BOKKI.mov"] {
            try check(FileManager.default.contentsEqual(atPath: source.path, andPath: root.appendingPathComponent(relative).path),
                      "Automatic location " + relative)
        }
        for preset in TaptionOutputResolutionPreset.devices {
            let size = preset.standardSize(for: .init(width: 1080, height: 1920))
            try check(size?.height == preset.referenceSize?.width, "Device orientation")
        }
        _ = try await wallet.earnStar(source: "fixture")
        for paid in [true, false] {
            LifetimeUnlock.store = Entitlement(isUnlocked: paid)
            await model.refreshWallet()
            try check(model.starBalance == 1 && model.isUnlimited == paid, "Entitlement")
            await model.add(urls: [source])
            model.startConverting()
            while model.isConverting && model.items.first?.state == .waiting { await Task.yield() }
            model.cancel()
            try await waitForFinish(model)
            guard case .cancelled(let text) = model.items.first?.state else { throw CheckFailure(reason: "Cancel state") }
            print("CANCEL", paid, text)
            let returned = String(localized: "The Star was returned.")
            try check(text.contains(returned) == !paid && model.starBalance == 1, "Cancel refund")
            model.clearFinished()
            await model.add(urls: [broken])
            model.startConverting()
            try await waitForFinish(model)
            guard case .failed(let detail) = model.items.first?.state else { throw CheckFailure(reason: "Failure state") }
            print("ERROR", paid, detail)
            try check(detail.contains(returned) == !paid && model.starBalance == 1, "Failure refund")
            model.clearFinished()
            let events = await wallet.currentSnapshot().events
            try check(events.filter { $0.kind == .encodingStart }.count == (paid ? 0 : 2), "Debits")
            try check(events.filter { $0.kind == .failureRefund }.count == (paid ? 0 : 2), "Refunds")
        }
        await model.add(urls: [source])
        model.startConverting()
        try await waitForFinish(model)
        try check(model.starBalance == 0, "Free conversion charge")
        model.clearFinished()
        await model.add(urls: [source])
        model.startConverting()
        try check(!model.isConverting && model.waitingCount == 1 && model.message != nil, "Insufficient balance")
        _ = try await wallet.earnStar(source: "fixture")
        let failing = MacEncoderModel.isolatedCheckModel(wallet: RefundFailureWallet(wallet: wallet),
                                                        folder: root.appendingPathComponent("out"))
        await failing.refreshWallet()
        await failing.add(urls: [source])
        failing.startConverting()
        while failing.isConverting && failing.items.first?.state == .waiting { await Task.yield() }
        failing.cancel()
        try await waitForFinish(failing)
        guard case .cancelled(let detail) = failing.items.first?.state else { throw CheckFailure(reason: "Failed refund") }
        print("CANCEL refund-error", detail)
        try check(failing.starBalance == 0 && detail.contains(String(localized: "Could not return the Star."))
                  && !detail.contains(String(localized: "The Star was returned.")), "False refund confirmation")
    }

    private static func checkAgent(source: URL, root: URL) async throws {
        let folder = root.appendingPathComponent("agent", isDirectory:true)
        try FileManager.default.createDirectory(at:folder, withIntermediateDirectories:true)
        let model = MacEncoderModel.isolatedCheckModel(wallet:FakeStarWalletStore(), folder:folder)
        let other = root.appendingPathComponent("other-agent.mov")
        try FileManager.default.copyItem(at:source,to:other)
        await model.add(urls:[source,other])
        try check(model.items.count == 2,"Agent queue")
        let agent = model.agent
        agent.start(model:model)
        func call(_ method:String, _ name:String = "", _ args:[String:String] = [:]) throws -> String {
            let params:[String:Any] = ["name":name, "arguments":args]
            let data = try JSONSerialization.data(withJSONObject:["jsonrpc":"2.0","id":1,"method":method,"params":params] as [String:Any])
            guard let response = agent.reply(data) else { throw CheckFailure(reason:"MCP response") }
            let text = String(decoding:response, as:UTF8.self)
            try check(!text.contains("clip.mov") && !text.contains(root.path),"Agent privacy")
            return text
        }
        _ = try call("initialize")
        try check(try call("tools/list").contains("list_presets"),"Tool list")
        var args = ["video_id":model.items[1].id.uuidString,"id":UUID().uuidString,"codec":"hevc","format":"mp4","resolution":"hd720"]
        _ = try call("tools/call","request_encode",args)
        try check(agent.pending == nil,"Agent starts disabled")
        agent.enabled = true
        try check(try call("tools/call","list_videos").contains(model.items[1].id.uuidString),"Agent video ID")
        for status in ["rejected","stale","applied"] {
            args["id"] = UUID().uuidString
            _ = try call("tools/call","request_encode",args)
            guard let request = agent.pending else { throw CheckFailure(reason:"Approval absent") }
            try check(!model.isConverting,"Agent must wait")
            if status == "stale" { model.settings.container = .mov }
            agent.resolve(request, approve:status != "rejected")
            if status == "applied" {
                let target = ["id":request.id]
                try check(try call("tools/call","request_cancel",["id":UUID().uuidString]).contains("No matching"),"Wrong cancellation ID")
                try check(try call("tools/call","request_cancel",target).contains("cancel_pending"),"Cancel needs review")
                let beforeDismissal = try call("tools/call", "get_changes", ["after":"0"])
                agent.enabled = false
                agent.enabled = true
                try check(try call("tools/call", "get_progress", target).contains("running"), "Disabling clears cancellation")
                try check(try call("tools/call", "get_changes", ["after":"0"]) != beforeDismissal,
                          "Clearing cancellation must advance the change cursor")
                try check(try call("tools/call","request_cancel",target).contains("cancel_pending"),"New cancellation review")
                agent.resolveCancellation(request.id,approve:false)
                try check(try call("tools/call","get_progress",target).contains("running"),"Continue encoding")
            }
            try await waitForFinish(model)
            let result = try call("tools/call","get_command_results",["id":request.id])
            try check(result.contains(status),"Agent status " + status)
            _ = try call("tools/call","request_encode",args)
            try check(agent.pending == nil && !model.isConverting,"Agent replay")
        }
        try check(model.items[0].state == .waiting && model.waitingCount == 1 && model.settings.container == .mov,"Only selected video")
        args["video_id"] = model.items[0].id.uuidString
        try check(try call("tools/call","request_encode",args).contains("Duplicate ID"),"No retargeting")
        let changes = try call("tools/call","get_changes",["after":"0"])
        try check(changes.contains("next_cursor") && changes.contains("encoder"),"Agent cursor")
        try check(try call("tools/call","get_changes",["after":"-1"]).contains("Unavailable cursor"),"Invalid cursor")
        try check(try call("tools/call","get_progress",["id":args["id"]!]).contains("applied 100%"),"Final progress")
        agent.enabled = false
        try check(try call("tools/call","get_command_results",["id":args["id"]!]).contains("Unknown request"),"Revoke")
        print("AGENT_APPROVAL_OK")
    }

    static func waitForFinish(_ model: MacEncoderModel) async throws {
        while model.isConverting { try await Task.sleep(for: .milliseconds(50)) }
    }

    /// Send events only to our own popover. No global cursor or keyboard events.
    static func click(_ point: CGPoint, in window: NSWindow) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else {
                throw CheckFailure(reason: "Click event")
            }
            window.sendEvent(event)
        }
    }

    static func checkPopover(_ model: MacEncoderModel, root: URL) async throws {
        let anchor = NSPanel(contentRect: NSRect(x: 100, y: (NSScreen.main?.visibleFrame.maxY ?? 800) - 32,
                                                 width: 24, height: 22),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        anchor.alphaValue = 0.01
        anchor.orderBack(nil)
        let popover = NSPopover()
        let controller = NSHostingController(rootView: MenuBarPopoverView(model: model, close: {}))
        controller.sizingOptions = .preferredContentSize
        popover.contentViewController = controller
        popover.animates = false
        popover.behavior = .applicationDefined
        guard let view = anchor.contentView else { throw CheckFailure(reason: "Anchor") }
        popover.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
        defer { popover.close(); anchor.orderOut(nil) }
        guard let window = controller.view.window else { throw CheckFailure(reason: "Popover") }
        window.alphaValue = 0.01
        var frames: [NSRect] = []
        var sizes: [NSSize] = []
        for index in 0...2 {
            if index > 0 {
                let view = controller.view
                let fromBottom = 108 + view.bounds.height - sizes[0].height
                let point = CGPoint(x: 150, y: view.isFlipped ? view.bounds.height - fromBottom : fromBottom)
                try click(view.convert(point, to: nil), in: window)
            }
            try await Task.sleep(for: .milliseconds(700))
            let content = controller.view
            content.layoutSubtreeIfNeeded()
            frames.append(window.frame)
            sizes.append(content.bounds.size)
            print("POPOVER", index, window.frame, content.bounds)
            if index == 1 {
                for y: CGFloat in [264, 332] {
                    let point = CGPoint(x: 260, y: content.isFlipped ? y : content.bounds.height - y)
                    try click(content.convert(point, to: nil), in: window)
                    try await Task.sleep(for: .milliseconds(180))
                }
                try check(model.settings.codec == .h264 && model.settings.container == .mov, "Option buttons")
                let observer = NotificationCenter.default.addObserver(
                    forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main
                ) { note in
                    guard let menu = note.object as? NSMenu else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        let index = menu.indexOfItem(withTitle: "720p")
                        if index >= 0 { menu.performActionForItem(at: index) }
                        menu.cancelTracking()
                    }
                }
                defer { NotificationCenter.default.removeObserver(observer) }
                let menuPoint = CGPoint(x: 204, y: content.isFlipped ? 298 : content.bounds.height - 298)
                try click(content.convert(menuPoint, to: nil), in: window)
                try await Task.sleep(for: .milliseconds(500))
                try check(model.settings.resolution == .hd720, "Resolution menu")
            }
            if let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
                content.cacheDisplay(in: content.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?.write(to: root.appendingPathComponent("view-\(index).png"))
            }
        }
        try check(model.settings.summary == "H.264 · 720p · MOV",
                  "Collapsed summary")
        try check(frames[1].height > frames[0].height + 55 && abs(frames[1].maxY - frames[0].maxY) < 2
                  && sizes[2] == sizes[0] && abs(frames[2].height - frames[0].height) <= 1
                  && frames[1].width == frames[0].width, "Popover expansion")
    }
}
#endif
