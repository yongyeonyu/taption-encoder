import SwiftUI
import BOKKIBYOA

enum EncoderBYOADeepLink {
    static func opensSettings(_ url: URL) -> Bool {
        url.absoluteString == "bokki-byoa-encoder://connect"
    }
}

/// The Encoder has no authenticated product backend yet. Never derive an account
/// from StoreKit, a pasteboard, a URL or a device identifier.
@MainActor
final class EncoderHub: ObservableObject {
    static let shared = EncoderHub()
    @Published private(set) var hub: BYOAHub?
    @Published private(set) var job: AgentStatus?
    @Published private(set) var busy = false
    @Published private(set) var failed = false
    private var offer: AgentProposal?

    // Only a trusted app login can supply this tuple. No ticket entry UI.
    struct Login {
        let connection: AgentConnection
        let account: UUID
        let ticket: @Sendable () async throws -> String
    }
    func restore(_ login: Login?) async throws {
        guard let login, hub == nil else { return }
        let saved = try await HubKeychain.loadValidated(login.connection, account: login.account)
        try Task.checkCancellation()
        guard hub == nil else { return }
        if let saved { hub = saved; return }
        let client = try await BYOAHub.connect(to:login.connection, ticket:login.ticket())
        try await Task.detached { try HubKeychain.save(client, account:login.account) }.value
        hub = client
    }

    #if os(iOS)
    func restoreTrustedDevice(_ connection: AgentConnection) async {
        guard hub == nil, !busy else { return }
        do {
            guard let account = try EncoderDeviceIdentity.existingAccount(for: connection) else { return }
            let restored = try await HubKeychain.loadValidated(connection, account: account)
            guard !Task.isCancelled, hub == nil, !busy else { return }
            hub = restored
        } catch { failed = true }
    }

    func connectApprovedDevice(_ connection: AgentConnection, approved: @escaping @MainActor () -> Bool) async throws {
        guard hub == nil, !busy, approved() else { return }
        busy = true
        defer { busy = false }
        let account = try EncoderDeviceIdentity.account(for: connection)
        if let saved = try await HubKeychain.loadValidated(connection, account: account) {
            guard approved() else { throw CancellationError() }
            hub = saved
            return
        }
        try Task.checkCancellation()
        guard approved() else { throw CancellationError() }
        let key = try await EncoderDeviceIdentity.key(for: connection)
        guard approved() else { throw CancellationError() }
        let ticket = try await BYOAHub.deviceTicket(to: connection, product: "encoder", keyID: key) {
            await MainActor.run { approved() }
        }
        guard approved() else { throw CancellationError() }
        let connected = try await BYOAHub.connect(to: connection, ticket: ticket)
        guard approved() else { throw CancellationError() }
        try HubKeychain.save(connected, account: account)
        hub = connected
    }
    #endif

    #if os(iOS) && ENCODER_LEGACY_DEVICE_PIN
    func lockDevice() {
        hub = nil
        offer = nil
        job = nil
        failed = false
    }

    func connectDevice(_ host: AgentConnection, gate: EncoderDeviceLock) async throws {
        guard !busy, hub == nil, gate.open else { return }
        busy = true
        defer { busy = false }
        let epoch = gate.epoch
        let key = try await gate.deviceKey(host.host, epoch: epoch)
        let ticket = try await BYOAHub.deviceTicket(to: host, product: "encoder", keyID: key) {
            await gate.valid(epoch)
        }
        guard gate.valid(epoch) else { throw CancellationError() }
        let session = try await BYOAHub.connect(to: host, ticket: ticket)
        guard gate.valid(epoch) else { throw CancellationError() }
        hub = session
    }
    #endif

    static func candidate() -> AgentProposal {
        AgentProposal(conversation:UUID(), command:UUID(), target:UUID(), options:UUID(),
                      revision:0, tool:"list_presets")
    }

    func refresh(publish: Bool = false) async {
        guard let hub, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            if publish {
                let proposal = offer ?? Self.candidate()
                try await hub.publish([proposal])
                offer = proposal
            }
            guard let offer else { return }
            let current = try await hub.inbox().first { $0.proposal == offer }
            job = current
            failed = false
        } catch { handle(error) }
    }

    func respond(_ current: AgentStatus, approve: Bool) async {
        guard let hub, !busy, current.proposal == offer, job?.phase == current.phase else { return }
        busy = true
        defer { busy = false }
        do {
            switch current.phase {
            case .accepted:
                job = try await hub.report(current, .previewReady)
            case .pending where !approve:
                job = try await hub.report(current, .reject)
            case .pending:
                let running = try await hub.begin(current, confirm: { $0 == current.proposal },
                    isCurrent: { [weak self] candidate in
                        self?.offer == candidate && self?.job?.proposal == candidate &&
                            self?.job?.phase == .pending && candidate.tool == "list_presets"
                    })
                job = running
                guard running.proposal == offer, running.phase == .running else { return }
                // Public catalogue only. Never trigger a conversion or touch the queue.
                job = try await hub.report(running, .complete(UUID()))
            default: return
            }
            failed = false
        } catch { handle(error) }
    }

    private func handle(_ error: Error) {
        failed = true
        if let failure = error as? BYOAHub.Failure, failure == .expired || failure == .server(401) {
            hub = nil
            job = nil
            offer = nil
        }
    }
}

enum EncoderAgentPolicy {
    static let requests = "encoder.agent.allowRequests"
    static let cancellation = "encoder.agent.allowCancellation"

    static func allows(_ key: String, defaults: UserDefaults = .standard) -> Bool {
        guard key == requests || key == cancellation else { return false }
        guard let value = defaults.object(forKey:key) else { return true }
        return value as? Bool ?? false
    }
}

struct EncoderHubPanel: View {
    @ObservedObject private var client = EncoderHub.shared
    @Environment(\.scenePhase) private var phase
    @AppStorage(EncoderAgentPolicy.requests) private var requests = true
    @AppStorage(EncoderAgentPolicy.cancellation) private var cancellation = true
    #if os(iOS)
    @State private var confirmDevice = false
    @State private var deviceMessage = ""
    @State private var deviceRequest = UUID()
    private var trustedConnection: AgentConnection? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "BYOAHost") as? String,
              !value.isEmpty, !value.contains("$(") else { return nil }
        return AgentConnection(host: value)
    }
    #endif
    var body: some View {
        Form {
            BYOAAppSettings(product: "encoder", hub: client.hub) {
                #if os(iOS)
                if let connection = trustedConnection, client.hub == nil {
                    Button("이 기기를 BYOA에 연결") { confirmDevice = true }
                        .confirmationDialog("BOKKI Encoder의 AI 연결을 이 기기에서 승인하시겠습니까?", isPresented: $confirmDevice) {
                            Button("연결") {
                                let request = UUID()
                                deviceRequest = request
                                Task {
                                    do {
                                        try await client.connectApprovedDevice(connection) {
                                            deviceRequest == request && phase == .active
                                        }
                                        deviceMessage = client.hub == nil
                                            ? "기기 연결이 완료되지 않았습니다. 앱이 열린 상태에서 다시 시도하세요."
                                            : "Encoder 기기 인증이 완료됐습니다. 아래에서 ‘이 앱의 AI 연결 관리 맡기기’를 눌러 BYOA에 등록하세요."
                                    } catch { deviceMessage = "기기 연결을 확인할 수 없습니다." }
                                }
                            }
                        }
                }
                if !deviceMessage.isEmpty { Text(deviceMessage).font(.footnote) }
                #endif
                Toggle("영상 변환 요청 받기", isOn: $requests)
                Toggle("진행 중인 변환의 취소 요청 받기", isOn: $cancellation)
                Text("연결 수는 온라인 상태나 실행 승인을 뜻하지 않습니다.")
                    .font(.footnote).foregroundStyle(.secondary)
                #if os(iOS)
                Text("선택한 영상의 코덱, 해상도, 형식을 검토한 뒤 직접 변환을 시작합니다. 취소도 별도로 확인합니다.")
                #else
                Text("대기열에서 지정한 영상 한 편만 승인 후 변환합니다. 취소도 별도로 확인합니다.")
                #endif
            }
            if client.hub != nil {
                Button("Share preset candidate") { Task { await client.refresh(publish:true) } }
                Button("Refresh") { Task { await client.refresh() } }
                if let job = client.job {
                    Text(TaptionOutputResolutionPreset.standard.map(\.menuTitle).joined(separator:" · "))
                    Text(job.phase.rawValue)
                    if job.phase == .pending {
                        Button("Approve preset list") { Task { await client.respond(job,approve:true) } }
                        Button("Reject") { Task { await client.respond(job,approve:false) } }
                    }
                }
                if client.failed { Text("Refresh to check the request status.") }
            }
        }
        .formStyle(.grouped)
        #if os(iOS)
        .onChange(of: requests) { _, enabled in
            if !enabled { EncoderRequestInbox.shared.close() }
        }
        .onChange(of: cancellation) { _, enabled in
            if !enabled { EncoderRequestInbox.shared.cancellation = nil }
        }
        #else
        .frame(width: 410, height: 420)
        #endif
        .disabled(client.busy)
        .task {
            #if os(iOS)
            if let connection = trustedConnection { await client.restoreTrustedDevice(connection) }
            #else
            try? await client.restore(nil)
            #endif
            await client.refresh()
        }
        .task(id:client.job?.phase) {
            if let job = client.job, job.phase == .accepted { await client.respond(job,approve:false) }
        }
        .onChange(of:phase) { _, value in
            if value == .active { Task { await client.refresh() } }
            if value != .active {
                #if os(iOS)
                deviceRequest = UUID()
                #endif
            }
        }
    }
}

#if os(iOS)
import LocalAuthentication
import Security
import CommonCrypto
import CryptoKit

private enum EncoderDeviceIdentity {
    private static let service = "com.taption.encoder.byoa.device.v1"

    private static func query(_ name: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: name]
    }

    private static func read(_ name: String) throws -> String? {
        var fields = query(name)
        fields[kSecReturnData as String] = true
        fields[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(fields as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = result as? Data,
              let value = String(data: bytes, encoding: .utf8) else { throw BYOAHub.Failure.blocked }
        return value
    }

    private static func save(_ value: String, name: String) throws {
        var fields = query(name)
        fields[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        fields[kSecValueData as String] = Data(value.utf8)
        guard SecItemAdd(fields as CFDictionary, nil) == errSecSuccess else { throw BYOAHub.Failure.blocked }
    }

    static func account(for connection: AgentConnection) throws -> UUID {
        let name = "account." + connection.host.lowercased()
        if let saved = try read(name) { guard let id = UUID(uuidString: saved) else { throw BYOAHub.Failure.blocked }; return id }
        let id = UUID()
        try save(id.uuidString, name: name)
        return id
    }

    static func existingAccount(for connection: AgentConnection) throws -> UUID? {
        guard let saved = try read("account." + connection.host.lowercased()) else { return nil }
        guard let id = UUID(uuidString: saved) else { throw BYOAHub.Failure.blocked }
        return id
    }

    static func key(for connection: AgentConnection) async throws -> String {
        let name = "key." + connection.host.lowercased()
        if let saved = try read(name) { return saved }
        let generated = try await BYOAHub.makeDeviceKey()
        try save(generated, name: name)
        return generated
    }
}

struct EncoderPINRecord: Codable {
    let salt: Data
    let verifier: Data
    let faceState: Data?
    var failures = 0
    var retry = Date.distantPast

    static func accepts(_ value: String) -> Bool {
        value.utf8.count == 6 && value.utf8.allSatisfy { (48...57).contains($0) }
    }

    static func derive(_ value: String, salt: Data) throws -> Data {
        guard accepts(value), salt.count == 32 else { throw CancellationError() }
        var output = [UInt8](repeating: 0, count: 32)
        let status = value.withCString { bytes in
            salt.withUnsafeBytes { buffer in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), bytes, 6,
                    buffer.bindMemory(to: UInt8.self).baseAddress, salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 600_000, &output, 32)
            }
        }
        guard status == kCCSuccess else { throw CancellationError() }
        return Data(output)
    }

    mutating func verify(_ pin: String, now: Date) throws -> Bool {
        guard now >= retry, verifier.count == 32 else { throw CancellationError() }
        let candidate = try Self.derive(pin, salt: salt)
        let match = zip(candidate, verifier).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
        failures = match ? 0 : min(10, failures + 1)
        retry = failures < 5 ? .distantPast : now.addingTimeInterval(Double(30 << (failures - 5)))
        return match
    }
}

#if ENCODER_LEGACY_DEVICE_PIN
@MainActor
final class EncoderDeviceLock: ObservableObject {
    @Published private(set) var open = false
    private(set) var epoch = UUID()
    private var context: LAContext?

    func valid(_ id: UUID) -> Bool { open && epoch == id }
    func lock() {
        epoch = UUID()
        open = false
        context?.invalidate()
        context = nil
        EncoderHub.shared.lockDevice()
    }

    private func query(_ name: String) -> [String:Any] {
        [kSecClass as String:kSecClassGenericPassword,
         kSecAttrService as String:"com.bokki.encoder.byoa.device.v1",
         kSecAttrAccount as String:name]
    }

    private func read(_ name: String) throws -> Data? {
        var q = query(name)
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw CancellationError() }
        return data
    }

    private func write(_ name: String, _ data: Data, create: Bool) throws {
        var q = query(name)
        let values = [kSecValueData as String:data]
        if create {
            q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            q[kSecValueData as String] = data
            guard SecItemAdd(q as CFDictionary,nil) == errSecSuccess else { throw CancellationError() }
        } else {
            guard SecItemUpdate(q as CFDictionary, values as CFDictionary) == errSecSuccess else { throw CancellationError() }
        }
    }

    func record() throws -> EncoderPINRecord? {
        try read("pin").map { try JSONDecoder().decode(EncoderPINRecord.self, from:$0) }
    }

    func deviceKey(_ host: String, epoch: UUID) async throws -> String {
        guard valid(epoch) else { throw CancellationError() }
        let name = "encoder." + host.lowercased()
        if let data = try read(name) { return String(decoding:data, as:UTF8.self) }
        let key = try await BYOAHub.makeDeviceKey()
        guard valid(epoch) else { throw CancellationError() }
        try write(name, Data(key.utf8), create:true)
        return key
    }

    func unlock(_ pin: String, confirm: String, setup: Bool, face: Bool) async throws {
        let id = epoch
        var state: Data?
        if face {
            let auth = LAContext()
            context = auth
            guard auth.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error:nil),
                  auth.biometryType == .faceID,
                  try await auth.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,
                                                localizedReason:"Unlock BYOA"),
                  id == epoch, let domain = auth.evaluatedPolicyDomainState else { throw CancellationError() }
            state = domain
        }
        try Task.checkCancellation()
        guard id == epoch else { throw CancellationError() }
        if var saved = try record() {
            guard !setup else { throw CancellationError() }
            if face {
                guard saved.faceState == state else { throw CancellationError() }
            } else {
                let accepted = try saved.verify(pin, now: Date())
                try write("pin", JSONEncoder().encode(saved), create:false)
                guard accepted else { throw CancellationError() }
            }
        } else {
            guard setup, pin == confirm else { throw CancellationError() }
            let salt = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
            let saved = EncoderPINRecord(salt:salt, verifier:try EncoderPINRecord.derive(pin, salt:salt), faceState:state)
            try write("pin", JSONEncoder().encode(saved), create:true)
        }
        open = true
    }
}

private struct EncoderDeviceConnect: View {
    @EnvironmentObject var gate: EncoderDeviceLock
    @State private var failed = false
    var body: some View {
        if let name = Bundle.main.object(forInfoDictionaryKey:"EncoderApprovedDeviceHost") as? String,
           let host = AgentConnection(host:name) {
            Button("Connect this device") {
                Task {
                    do { try await EncoderHub.shared.connectDevice(host, gate:gate) }
                    catch { failed = true }
                }
            }
            if failed { Text("Device connection unavailable.") }
        } else { Text("BYOA · Local requests only").font(.footnote) }
    }
}

struct EncoderDeviceGate<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @StateObject private var gate = EncoderDeviceLock()
    @Environment(\.scenePhase) private var phase
    @State private var expanded = false
    @State private var setup = false
    @State private var face = false
    @State private var hasFace = false
    @State private var pin = ""
    @State private var repeatPIN = ""
    @State private var busy = false
    @State private var failed = false

    private func close() {
        gate.lock()
        pin = ""
        repeatPIN = ""
        expanded = false
        face = false
        failed = false
    }

    private func check(_ useFace: Bool) {
        guard !busy else { return }
        busy = true
        let id = gate.epoch
        Task { @MainActor in
            defer { busy = false; pin = ""; repeatPIN = "" }
            guard id == gate.epoch else { return }
            do { try await gate.unlock(pin, confirm:repeatPIN, setup:setup, face:useFace) }
            catch { failed = true }
        }
    }

    var body: some View {
        VStack(alignment:.leading) {
            if gate.open {
                content().environmentObject(gate)
                Button("Lock BYOA") { close() }
            } else if expanded {
                SecureField("BYOA PIN (6 digits)", text:$pin).keyboardType(.numberPad)
                if setup {
                    SecureField("Confirm BYOA PIN", text:$repeatPIN).keyboardType(.numberPad)
                    Toggle("Use Face ID", isOn:$face)
                } else if hasFace { Button("Use Face ID") { check(true) } }
                Button(setup ? "Set BYOA PIN" : "Unlock BYOA") { check(setup && face) }
                    .disabled(!EncoderPINRecord.accepts(pin) || (setup && pin != repeatPIN))
                Button("Cancel") { close() }
            } else {
                Button("BYOA · AI encoding request") {
                    do {
                        let saved = try gate.record()
                        setup = saved == nil
                        hasFace = saved?.faceState != nil
                        failed = false
                        expanded = true
                    } catch { failed = true }
                }
            }
            if failed { Text("Unable to unlock BYOA. Check your PIN or try again later.").font(.footnote) }
        }
        .disabled(busy)
        .onDisappear { close() }
        .onChange(of:phase) { _, value in if value == .background { close() } }
    }
}
#endif
#endif
