import SwiftUI
import BOKKIBYOA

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
        let saved = try await Task.detached {
            try HubKeychain.load(login.connection, account: login.account)
        }.value
        if let saved { hub = saved; return }
        let client = try await BYOAHub.connect(to:login.connection, ticket:login.ticket())
        try await Task.detached { try HubKeychain.save(client, account:login.account) }.value
        hub = client
    }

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
                let running = try await hub.begin(current) { $0 == current.proposal }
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

struct EncoderHubPanel: View {
    @ObservedObject private var client = EncoderHub.shared
    @Environment(\.scenePhase) private var phase
    var body: some View {
        VStack(alignment:.leading, spacing:10) {
            if let hub = client.hub {
                BYOAConnectView(hub:hub)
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
            } else {
                Text("BYOA · Sign-in server unavailable. Local requests only.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .disabled(client.busy)
        .task {
            try? await client.restore(nil)
            await client.refresh()
        }
        .task(id:client.job?.proposal.command) {
            if let job = client.job, job.phase == .accepted { await client.respond(job,approve:false) }
        }
        .onChange(of:phase) { _, value in
            if value == .active { Task { await client.refresh() } }
        }
    }
}
