import SwiftUI
import UIKit
import AppIntents
import UniformTypeIdentifiers

extension Notification.Name {
    static let taptionExternalVideoOpenRequested = Notification.Name("TaptionExternalVideoOpenRequested")
}

@MainActor
enum ExternalVideoOpenInbox {
    private static var pendingURLs: [URL] = []

    static func enqueue(_ url: URL, postsNotification: Bool = true) {
        guard ExternalVideoOpenPolicy.canHandle(url: url) || CreatorProject.accepts(url),
              !pendingURLs.contains(where: { $0.standardizedFileURL == url.standardizedFileURL }) else { return }
        pendingURLs.append(url)
        if postsNotification {
            NotificationCenter.default.post(name: .taptionExternalVideoOpenRequested, object: nil)
        }
    }

    static func discardCompetingProjects() {
        pendingURLs.removeAll(where: CreatorProject.accepts)
    }

    static func drainPendingURLs(whenReady ready: Bool = true) -> [URL] {
        guard ready else { return [] }
        let urls = pendingURLs
        pendingURLs.removeAll()
        return urls
    }
}

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // Must happen before launch finishes or the system rejects the registration.
        UIApplicationBackgroundEncodingCoordinator.registerLaunchHandler()
        try? FileManager.default.removeItem(at: EncodeFilesIntent.directory)
        // The queue is not kept across launches, so cut copies left by an earlier run belong to no card.
        try? FileManager.default.removeItem(
            at: FileManager.default.temporaryDirectory.appendingPathComponent("taption-cuts", isDirectory: true)
        )
        return true
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        AppOrientationController.shared.supportedOrientations
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        application.isIdleTimerDisabled = true
        AppLogger.info("Idle timer disabled while app is active", category: .app)
    }

    func applicationWillResignActive(_ application: UIApplication) {
        application.isIdleTimerDisabled = false
        AppLogger.info("Idle timer restored because app is no longer active", category: .app)
    }

    func application(
        _ application: UIApplication,
        open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        if EncoderBYOADeepLink.opensSettings(url) {
            return true
        }
        let canHandleURL = ExternalVideoOpenPolicy.canHandle(url: url) || CreatorProject.accepts(url)
        AppLogger.info(
            "Application received external URL",
            category: .fileImport,
            metadata: [
                "name": CreatorProject.accepts(url) ? "BOKKI Creator" : url.lastPathComponent,
                "handled": "\(canHandleURL)"
            ]
        )
        if canHandleURL {
            AdMobBootstrapper.suppressAppOpenAdsForExternalPlayback()
            ExternalVideoOpenInbox.enqueue(url)
        }
        return canHandleURL
    }
}

@MainActor
final class AppOrientationController {
    static let shared = AppOrientationController()

    /// Set while a full-screen preview is up, `nil` while the home policy applies.
    ///
    /// Keeping the preview mask separate matters: the home policy is derived from the live window
    /// size, so unfolding the device mid-playback would otherwise snap the preview back to portrait.
    private var previewOrientations: UIInterfaceOrientationMask?

    /// What `application(_:supportedInterfaceOrientationsFor:)` should answer right now.
    ///
    /// The home branch is computed, not cached, so it is correct the first time UIKit asks — which
    /// is the case that matters at launch on an already-unfolded foldable.
    var supportedOrientations: UIInterfaceOrientationMask {
        if let previewOrientations {
            return previewOrientations
        }
        return Self.homeOrientations(
            for: UIDevice.current.userInterfaceIdiom,
            size: Self.activeWindowSize()
        )
    }

    /// Home orientations for an idiom, optionally refined by the window geometry.
    ///
    /// An iPad (and a Mac running the iPad app) takes every orientation whatever its window size:
    /// its windows resize in Split View and Stage Manager, and a scene that resizes cannot be locked.
    /// A phone stays portrait unless its window is laid out like an iPad: an unfolded foldable still
    /// reports `UIUserInterfaceIdiom.phone` but gets the wide layout (see
    /// `HomeLayoutMetrics.usesWideLayout`), so it should also rotate like one. Pass the current
    /// window size to get that behaviour; omit it and a phone stays portrait.
    static func homeOrientations(
        for userInterfaceIdiom: UIUserInterfaceIdiom,
        size: CGSize? = nil
    ) -> UIInterfaceOrientationMask {
        if userInterfaceIdiom == .pad {
            return .all
        }
        let isWide = size.map(HomeLayoutMetrics.usesWideLayout(size:)) ?? false

        return isWide
            ? [.portrait, .landscapeLeft, .landscapeRight]
            : .portrait
    }

    /// Preview orientations for an idiom. A phone turns every way but upside down; an iPad (or a Mac
    /// running the iPad app) keeps `.all`, so opening a preview never turns an upside-down iPad around.
    static func previewOrientations(for userInterfaceIdiom: UIUserInterfaceIdiom) -> UIInterfaceOrientationMask {
        userInterfaceIdiom == .pad ? .all : [.portrait, .landscapeLeft, .landscapeRight]
    }

    func activatePreviewOrientations(requestGeometryUpdate: Bool = true) {
        apply(
            Self.previewOrientations(for: UIDevice.current.userInterfaceIdiom),
            preview: true,
            requestGeometryUpdate: requestGeometryUpdate
        )
    }

    func restorePortrait(requestGeometryUpdate: Bool = true) {
        apply(
            Self.homeOrientations(
                for: UIDevice.current.userInterfaceIdiom,
                size: Self.activeWindowSize()
            ),
            preview: false,
            requestGeometryUpdate: requestGeometryUpdate
        )
    }

    /// Re-applies the home policy after the window changed shape.
    ///
    /// Unfolding a foldable crosses the wide-layout threshold while the app is already running, and
    /// the system does not re-ask for supported orientations on its own. Called from the home
    /// screen whenever its layout class changes.
    func refreshHomeOrientationsForCurrentGeometry() {
        guard previewOrientations == nil else {
            return
        }
        restorePortrait()
    }

    /// Size of the foreground window, in the current interface orientation.
    private static func activeWindowSize() -> CGSize? {
        let windowScenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = windowScenes.first { $0.activationState == .foregroundActive } ?? windowScenes.first
        guard let scene else {
            return nil
        }
        if let window = scene.windows.first(where: \.isKeyWindow) {
            return window.bounds.size
        }
        return scene.coordinateSpace.bounds.size
    }

    private func apply(
        _ orientations: UIInterfaceOrientationMask,
        preview: Bool,
        requestGeometryUpdate: Bool
    ) {
        let previous = supportedOrientations
        previewOrientations = preview ? orientations : nil

        guard requestGeometryUpdate, previous != orientations else {
            return
        }

        let windowScenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }

        if #available(iOS 16.0, *) {
            windowScenes.forEach { scene in
                scene.windows.forEach {
                    $0.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
                }
                scene.requestGeometryUpdate(
                    .iOS(interfaceOrientations: orientations)
                ) { error in
                    AppLogger.warning(
                        "Orientation geometry update failed",
                        category: .ui,
                        metadata: ["error": String(describing: error)]
                    )
                }
            }
        } else {
            UIViewController.attemptRotationToDeviceOrientation()
        }
    }
}

@main
struct TaptionEncoderApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var hasSeenActiveScene = false
    /// True once the scene has really been in the background since it was last active. Control Center,
    /// system alerts and Face ID only bounce through `.inactive`, and must not trigger an app-open ad.
    @State private var returningFromBackground = false

    init() {
        AppLogger.configure()
        AppLogger.info("Application init", category: .app)
        ProductAnalytics.noteLaunchStarted()
        ProductAnalytics.start()
        #if DEBUG
        LifetimeUnlock.applyDebugOverrideIfRequested()
        // The seeder replaces Documents/test video wholesale, so it must never run for users.
        TaptionTestVideoSeeder.seedBundledSamplesIntoDocuments()
        #endif
        Task { @MainActor in
            await ActivityKitEncodingLiveActivityCoordinator.endActivitiesLeftByPreviousLaunch()
        }
        AdMobBootstrapper.start()
    }

    var body: some Scene {
        WindowGroup {
            rootView
        }
        .onChange(of: scenePhase) { _, newPhase in
            AppLogger.info(
                "Scene phase changed",
                category: .app,
                metadata: ["phase": "\(newPhase)"]
            )
            if newPhase == .background {
                returningFromBackground = true
            }
            guard newPhase == .active else {
                return
            }
            ProductAnalytics.appBecameActiveForTheFirstTime()
            let cameFromBackground = returningFromBackground
            returningFromBackground = false
            Task {
                await AdMobBootstrapper.refreshOnActive()
                guard hasSeenActiveScene else {
                    hasSeenActiveScene = true
                    AppLogger.info("App open ad skipped for initial active scene", category: .ads)
                    return
                }
                guard cameFromBackground else {
                    AppLogger.info("App open ad skipped: scene was only inactive", category: .ads)
                    return
                }
                await AdMobBootstrapper.showAppOpenAdIfAvailable()
            }
        }
    }

    private var rootView: some View {
        let view = ThemedHomeRoot()

        #if DEBUG
        return view.task {
            await DebugLiveActivityProbe.startIfRequested()
        }
        #else
        return view
        #endif
    }
}

/// Gives system controls (toggles, sheets, alerts) the theme's accent, which turns gold with Pro.
private struct ThemedHomeRoot: View {
    @AppStorage(UserDefaultsLifetimeUnlockStore.key) private var isProUnlocked = false

    var body: some View {
        // Reading the flag makes this body re-run on a purchase, so the tint follows Pro.
        let _ = isProUnlocked
        HomeView()
            .tint(TaptionTheme.accent)
    }
}

#if DEBUG
@MainActor
private enum DebugLiveActivityProbe {
    private static let coordinator = ActivityKitEncodingLiveActivityCoordinator()
    private static var didStart = false

    static func startIfRequested() async {
        guard !didStart else {
            return
        }
        let environment = ProcessInfo.processInfo.environment
        guard environment["TAPTION_DEBUG_LIVE_ACTIVITY"] == "1"
            || ProcessInfo.processInfo.arguments.contains("--taption-debug-live-activity") else {
            return
        }

        didStart = true
        let snapshot = TaptionEncodingActivitySnapshot(
            sessionID: "debug-live-activity-\(UUID().uuidString)",
            statusText: String(localized: "Encoding"),
            sourceName: "iPad Lock Screen Preview.mov",
            mode: .folder,
            currentIndex: 2,
            totalCount: 5,
            fractionCompleted: 0.42,
            elapsedSeconds: 65,
            remainingSeconds: 125,
            codecPathText: "HW/SW Codec Path",
            outputText: "H.265 / HEVC MP4"
        )
        await coordinator.start(snapshot: snapshot)
        AppLogger.info(
            "Debug Live Activity probe requested",
            category: .encoding,
            metadata: [
                "source": snapshot.sourceName,
                "progress": snapshot.contentState.percentText
            ]
        )
    }
}
#endif

/// A Files share-sheet shortcut prepares the selection without spending Stars.
struct EncodeFilesIntent: AppIntent {
    static let title: LocalizedStringResource = "Encode with BOKKI Encoder"
    static let openAppWhenRun = true
    static var directory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("EncoderShortcutVideos", isDirectory: true)
    }

    @Parameter(title: "Videos", supportedContentTypes: [.movie])
    var videos: [IntentFile]

    func perform() async throws -> some IntentResult {
        let urls = try Self.stage(videos, in: Self.directory.appendingPathComponent(UUID().uuidString, isDirectory: true))
        await MainActor.run {
            for url in urls { ExternalVideoOpenInbox.enqueue(url, postsNotification: false) }
            NotificationCenter.default.post(name: .taptionExternalVideoOpenRequested, object: nil)
        }
        return .result()
    }

    static func stage(_ videos: [IntentFile], in batch: URL) throws -> [URL] {
        var urls: [URL] = []
        guard !videos.isEmpty else { throw CocoaError(.fileReadUnsupportedScheme) }
        try FileManager.default.createDirectory(at: batch.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: batch, withIntermediateDirectories: false)
        do {
            for (index, video) in videos.enumerated() {
                try Task.checkCancellation()
                let name = (video.filename as NSString).lastPathComponent
                let folder = batch.appendingPathComponent(String(index), isDirectory: true)
                let destination = folder.appendingPathComponent(name)
                guard ExternalVideoOpenPolicy.canHandle(url: destination) else {
                    throw CocoaError(.fileReadUnknown)
                }
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                if let source = video.fileURL {
                    let access = source.startAccessingSecurityScopedResource()
                    defer { if access { source.stopAccessingSecurityScopedResource() } }
                    let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    guard values.isRegularFile == true, values.isSymbolicLink != true else {
                        throw CocoaError(.fileReadUnsupportedScheme)
                    }
                    try FileManager.default.copyItem(at: source, to: destination)
                } else {
                    try video.data.write(to: destination, options: .atomic)
                }
                urls.append(destination)
            }
            try Task.checkCancellation()
        } catch {
            try? FileManager.default.removeItem(at: batch)
            throw error
        }
        return urls
    }
}

import BOKKIBYOA

/// A short-lived capability for exactly one local review. Never accepts a file path.
@MainActor
final class EncoderRequestInbox: ObservableObject {
    static let shared = EncoderRequestInbox()
    struct Draft {
        let proposal: AgentProposal
        let output: TaptionOutputSelection
    }
    @Published private(set) var target: UUID?
    @Published private(set) var draft: Draft?
    private var source: HomeSelectedSource?
    private var previous: TaptionOutputSelection?
    private var until = ContinuousClock.now
    private var expirationTask: Task<Void, Never>?
    private var results: [UUID: String] = [:]
    private var approved: (video: HomeSelectedSource, draft: Draft, expires: ContinuousClock.Instant)?
    private var plans: [UUID: UUID] = [:]
    struct Cancellation: Identifiable {
        let id: UUID
        let plan: UUID
    }
    @Published var cancellation: Cancellation?

    func requestCancellation(_ id: UUID) throws {
        guard EncoderAgentPolicy.allows(EncoderAgentPolicy.cancellation), let plan = plans.first(where:{ $0.value == id })?.key,
              results[id]?.hasPrefix("running ") == true else { throw RequestError.invalid }
        cancellation = Cancellation(id:id,plan:plan)
    }

    func mayCancel(_ request: Cancellation, activePlan: UUID?) -> Bool {
        EncoderAgentPolicy.allows(EncoderAgentPolicy.cancellation) && request.plan == activePlan && plans[request.plan] == request.id
            && results[request.id]?.hasPrefix("running ") == true
    }

    func status(_ id: UUID) throws -> String {
        if let approved, approved.expires <= .now {
            results[approved.draft.proposal.command] = "expired"
            self.approved = nil
        }
        if cancellation?.id == id { return "cancel_pending" }
        guard let result = results[id] else { throw RequestError.invalid }
        return result
    }

    func start(_ video: HomeSelectedSource, settings: TaptionOutputSelection, plan: UUID, single: Bool) {
        guard let approved else { return }
        self.approved = nil
        let id = approved.draft.proposal.command
        guard single, approved.expires > .now, approved.video == video, approved.draft.output == settings else {
            results[id] = "stale"
            return
        }
        plans[plan] = id
        results[id] = "running 0%"
    }

    func progress(_ fraction: Double, plan: UUID) {
        guard let id = plans[plan], fraction.isFinite, results[id]?.hasPrefix("running ") == true else { return }
        results[id] = "running \(Int(min(99,max(0,fraction * 100))))%"
    }

    enum Event: String { case pendingSave, saving, saveFailed, applied, cancelled, failed }
    func report(_ event: Event, plan: UUID) {
        guard let id = plans[plan] else { return }
        if cancellation?.id == id { cancellation = nil }
        results[id] = event.rawValue
        switch event {
        case .applied, .cancelled, .failed: plans[plan] = nil
        default: break
        }
    }

    func open(_ video: HomeSelectedSource, settings: TaptionOutputSelection, token: UUID = UUID()) {
        close()
        target = token
        source = video
        previous = settings
        until = .now.advanced(by: .seconds(300))
        expirationTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(300)) } catch { return }
            if self?.target == token { self?.close(expired:true) }
        }
    }

    func close(expired: Bool = false) {
        expirationTask?.cancel()
        expirationTask = nil
        if let draft { results[draft.proposal.command] = expired ? "expired" : "rejected" }
        source = nil
        previous = nil
        draft = nil
        target = nil
    }

    func receive(_ json: String) throws {
        guard EncoderAgentPolicy.allows(EncoderAgentPolicy.requests), json.utf8.count <= 2048, let target, .now < until, let source,
              let args = try? JSONDecoder().decode([String:String].self, from: Data(json.utf8)),
              args.count == 5, UUID(uuidString:args["video_id"] ?? "") == target,
              let command = UUID(uuidString:args["id"] ?? ""),
              let codec = args["codec"], ["hevc","h264"].contains(codec),
              let format = args["format"], ["mp4","mov"].contains(format),
              let resolution = (TaptionOutputResolutionPreset.standard + TaptionOutputResolutionPreset.devices)
                .first(where: { $0.rawValue == args["resolution"] }) else { throw RequestError.invalid }
        let output = TaptionOutputSelection(videoCodec: codec == "hevc" ? .hevc : .h264,
                                             container: format == "mp4" ? .mp4 : .mov,
                                             resolutionPreset: resolution)
        if let draft, draft.proposal.command == command, draft.output == output { return }
        guard draft == nil, results.count < 1000, results[command] == nil else { throw RequestError.invalid }
        results[command] = "pending"
        draft = Draft(proposal: AgentProposal(conversation: source.id, command: command, target: target,
                                              options: UUID(), revision: 0, tool: "request_encode"), output: output)
    }

    func accept(_ request: Draft, for video: HomeSelectedSource, settings: TaptionOutputSelection) -> TaptionOutputSelection? {
        // A delayed tap from a previous review must not close the new request.
        guard let draft, draft.proposal == request.proposal else { return nil }
        defer { close() }
        guard EncoderAgentPolicy.allows(EncoderAgentPolicy.requests), target == draft.proposal.target,
              .now < until, source == video, previous == settings else { return nil }
        if let approved { results[approved.draft.proposal.command] = "stale" }
        approved = (video, draft, until)
        results[draft.proposal.command] = "awaitingStart"
        self.draft = nil
        return draft.output
    }

    enum RequestError: LocalizedError {
        case invalid
        var errorDescription: String? { String(localized:"Check the BYOA request and open a new video ID in Output Settings.") }
    }
}

struct ReceiveEncoderRequestIntent: AppIntent {
    static let title: LocalizedStringResource = "Review BYOA encoding request"
    static let openAppWhenRun = true
    @Parameter(title: "Request JSON") var request: String
    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> {
        try EncoderRequestInbox.shared.receive(request)
        return .result(value: "pending")
    }
}

struct EncoderRequestStatusIntent: AppIntent {
    static let title: LocalizedStringResource = "Check BYOA conversion status"
    static let openAppWhenRun = false
    @Parameter(title: "Request ID") var requestID: String

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> {
        guard let id = UUID(uuidString:requestID) else { throw EncoderRequestInbox.RequestError.invalid }
        return .result(value:try EncoderRequestInbox.shared.status(id))
    }
}

struct RequestEncoderCancellationIntent: AppIntent {
    static let title: LocalizedStringResource = "Request BYOA cancellation"
    static let openAppWhenRun = true
    @Parameter(title: "Request ID") var requestID: String

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> {
        guard let id = UUID(uuidString:requestID) else { throw EncoderRequestInbox.RequestError.invalid }
        try EncoderRequestInbox.shared.requestCancellation(id)
        return .result(value:"cancel_pending")
    }
}
