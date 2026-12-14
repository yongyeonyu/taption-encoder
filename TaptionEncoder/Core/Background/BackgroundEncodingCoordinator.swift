import Foundation
import BackgroundTasks
import UIKit

protocol BackgroundEncodingCoordinating: TaptionBackgroundEncodingCoordinating {}

/// Asks the user to keep the app open while a conversion runs on libvlc's clocked decode.
///
/// That decode takes its pictures at playback speed, and iOS slows it in the background. On an iPhone 11 Pro
/// (2026-12-05) a 20 s interlaced 4K MPEG-2 came out 16.7 s at 1x and 11.6 s at 0.5x once the app was sent to the
/// background, and was refused as cut short, while the same file kept all 600 frames in the foreground. iOS did not
/// stop the work, so the only help is telling the user, and only for these conversions: the clock-free decode and the
/// hardware paths are not tied to playback speed.
enum PlaybackClockKeepOpenNotice {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var activeRuns = 0
    nonisolated(unsafe) private static var appIsInBackground = false
    nonisolated(unsafe) private static var hasObservedAppState = false
    nonisolated(unsafe) private static var wentToBackgroundStorage = false

    private static let observers: [NSObjectProtocol] = {
        if Thread.isMainThread {
            let inBackground = MainActor.assumeIsolated {
                UIApplication.shared.applicationState == .background
            }
            lock.lock()
            if !hasObservedAppState {
                appIsInBackground = inBackground
                hasObservedAppState = true
            }
            lock.unlock()
        }
        return [
            NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil
            ) { _ in PlaybackClockKeepOpenNotice.appMoved(toBackground: true) },
            NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil
            ) { _ in PlaybackClockKeepOpenNotice.appMoved(toBackground: false) }
        ]
    }()

    /// Starts watching the app's state. Called at launch so a conversion started later knows where the app is.
    static func startObserving() {
        _ = observers
    }

    static func appMoved(toBackground: Bool) {
        lock.lock()
        hasObservedAppState = true
        appIsInBackground = toBackground
        if toBackground, activeRuns > 0 {
            wentToBackgroundStorage = true
        }
        lock.unlock()
    }

    /// Marks the start of a conversion on the clocked decode; pair it with `end()`.
    static func begin() {
        startObserving()
        lock.lock()
        if activeRuns == 0 {
            wentToBackgroundStorage = appIsInBackground
        }
        activeRuns += 1
        lock.unlock()
    }

    static func end() {
        lock.lock()
        activeRuns = max(0, activeRuns - 1)
        lock.unlock()
    }

    /// True while a conversion is on the clocked decode.
    static var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeRuns > 0
    }

    /// True when the app was in the background at some point of the current clocked conversion.
    static var wentToBackground: Bool {
        lock.lock()
        defer { lock.unlock() }
        return wentToBackgroundStorage
    }

    /// Whether a cut-short clocked run is tried again at a slower playback rate. Not after the app went to the
    /// background: the slower run is slowed there just the same (11.2 s of 20 s at 0.5x on an iPhone 11 Pro after
    /// 16.5 s at 1x), so it only keeps the user waiting about 80 s longer for the same "keep the app open" failure.
    static func retriesCutShortRun(slowerRateLeft: Bool, wentToBackground: Bool) -> Bool {
        slowerRateLeft && !wentToBackground
    }

    /// The line the system shows for the continued-processing task while the app is away.
    static var backgroundSubtitle: String {
        String(localized: "Open BOKKI Encoder again: this video converts completely only while the app stays open.")
    }

    /// The error text for a picture that came out cut short.
    static func cutShortMessage(written: String, expected: String, inBackground: Bool) -> String {
        inBackground
            ? String(localized: "Only \(written) of \(expected) seconds of video were converted while the app was in the background, so the file was not saved. This video converts completely only while the app stays open: convert it again and keep the app open until it finishes.")
            : String(localized: "Only \(written) of \(expected) seconds of video were converted, so the file was not saved. Convert it again. If it keeps failing, this device cannot convert this video completely yet.")
    }
}

/// The lease decisions that do not need a device, kept apart so they can be unit tested.
enum BackgroundEncodingLeasePolicy {
    /// With `.queue` the system can launch a continued-processing task after its plan already
    /// ended. Such a task has no owner, so it must be completed at once instead of being stored.
    static func shouldAdoptLaunchedContinuedTask(planID: UUID, activePlanIDs: Set<UUID>) -> Bool {
        activePlanIDs.contains(planID)
    }

    /// The UIKit background-time expiry only means the encode stops when no continued-processing
    /// task was submitted for the plan; otherwise that task keeps the app running and its own
    /// expiration handler is the one that tells the owner.
    static func shouldNotifyOwnerOnBackgroundTimeExpiry(hasContinuedTask: Bool) -> Bool {
        !hasContinuedTask
    }
}

final class UIApplicationBackgroundEncodingCoordinator: BackgroundEncodingCoordinating {
    private var activePlanIDs: Set<UUID> = []
    private var backgroundTasks: [UUID: UIBackgroundTaskIdentifier] = [:]
    private var continuedTaskIDs: [UUID: String] = [:]
    private var continuedTasks: [UUID: AnyObject] = [:]
    private let application: UIApplication
    /// One fixed identifier, matching the `com.taption.encoder.encoding.*` pattern in Info.plist. The
    /// system only accepts a launch handler registered before launch finishes, so the identifier
    /// cannot carry a per-plan UUID.
    static let continuedTaskIdentifier = "com.taption.encoder.encoding.task"
    /// The coordinator the launch handler hands tasks to. Set when the coordinator is created.
    /// Written once at startup (init, registration) and read on the main actor.
    nonisolated(unsafe) private static weak var launchTarget: UIApplicationBackgroundEncodingCoordinator?
    nonisolated(unsafe) private static var didRegisterLaunchHandler = false
    private var expirationHandler: (@MainActor (UUID) -> Void)?

    init(application: UIApplication = .shared) {
        self.application = application
        Self.launchTarget = self
    }

    /// Call from `application(_:didFinishLaunchingWithOptions:)`, unconditionally.
    @MainActor
    static func registerLaunchHandler() {
        PlaybackClockKeepOpenNotice.startObserving()
        guard #available(iOS 26.0, *), !didRegisterLaunchHandler else { return }
        let didRegister = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: continuedTaskIdentifier,
            using: nil
        ) { task in
            Task { @MainActor in
                guard let continuedTask = task as? BGContinuedProcessingTask,
                      let target = launchTarget else {
                    // Cold launch with nothing encoding: the encode lives only in a process, so it cannot resume.
                    task.setTaskCompleted(success: true)
                    return
                }
                target.handleLaunchedContinuedProcessingTask(continuedTask)
            }
        }
        didRegisterLaunchHandler = didRegister
        if !didRegister {
            AppLogger.error(
                "Continued processing launch handler registration failed",
                category: .encoding,
                metadata: ["identifier": continuedTaskIdentifier]
            )
            ProductAnalytics.log(.warn, "background encoding not started", attributes: ["task": "continued_register"])
        }
    }

    var support: TaptionBackgroundEncodingSupport {
        .availableWhenUserChooses
    }

    func beginBackgroundEncoding(plan: TaptionEncodingPlan) async throws {
        await MainActor.run {
            beginBackgroundEncodingOnMainActor(plan: plan)
        }
    }

    func endBackgroundEncoding(planID: UUID) async {
        await endBackgroundEncoding(planID: planID, success: true)
    }

    func endBackgroundEncoding(planID: UUID, success: Bool) async {
        await MainActor.run {
            endBackgroundEncodingOnMainActor(planID: planID, success: success)
        }
    }

    func setExpirationHandler(_ handler: (@MainActor (UUID) -> Void)?) {
        expirationHandler = handler
    }

    @MainActor
    private func beginBackgroundEncodingOnMainActor(plan: TaptionEncodingPlan) {
        guard !activePlanIDs.contains(plan.id) else {
            return
        }

        activePlanIDs.insert(plan.id)

        var taskID: UIBackgroundTaskIdentifier = .invalid
        // The expiration handler is main-actor isolated, so end the task before it returns. A hop
        // through a new Task would let UIKit suspend the app (and watchdog-kill it) before the
        // task is ended.
        taskID = application.beginBackgroundTask(withName: "Taption Encoding") { [weak self] in
            self?.expireBackgroundTask(planID: plan.id)
        }

        guard taskID != .invalid else {
            AppLogger.warning(
                "Background task could not be started; idle timer remains disabled while active",
                category: .encoding,
                metadata: ["plan": plan.id.uuidString]
            )
            ProductAnalytics.log(.warn, "background encoding not started", attributes: ["task": "background_task"])
            return
        }

        backgroundTasks[plan.id] = taskID
        submitContinuedProcessingTaskIfAvailable(plan: plan)
        AppLogger.info(
            "Background encoding task started",
            category: .encoding,
            metadata: ["plan": plan.id.uuidString]
        )
    }

    func updateBackgroundEncoding(planID: UUID, snapshot: TaptionBackgroundEncodingSnapshot) async {
        await MainActor.run {
            updateBackgroundEncodingOnMainActor(planID: planID, snapshot: snapshot)
        }
    }

    @MainActor
    private func updateBackgroundEncodingOnMainActor(
        planID: UUID,
        snapshot: TaptionBackgroundEncodingSnapshot
    ) {
        guard #available(iOS 26.0, *),
              let task = continuedTasks[planID] as? BGContinuedProcessingTask else {
            return
        }

        let subtitle = PlaybackClockKeepOpenNotice.isActive
            ? PlaybackClockKeepOpenNotice.backgroundSubtitle
            : snapshot.subtitle
        task.updateTitle(snapshot.title, subtitle: subtitle)
        task.progress.totalUnitCount = 1000
        task.progress.completedUnitCount = Int64((snapshot.fractionCompleted * 1000).rounded())
    }

    @MainActor
    private func endBackgroundEncodingOnMainActor(planID: UUID, success: Bool) {
        activePlanIDs.remove(planID)

        if let taskID = backgroundTasks.removeValue(forKey: planID) {
            application.endBackgroundTask(taskID)
            AppLogger.info(
                "Background encoding task ended",
                category: .encoding,
                metadata: ["plan": planID.uuidString, "success": "\(success)"]
            )
        }

        completeContinuedProcessingTask(planID: planID, success: success)
    }

    @MainActor
    private func expireBackgroundTask(planID: UUID) {
        guard let taskID = backgroundTasks.removeValue(forKey: planID) else {
            return
        }

        application.endBackgroundTask(taskID)
        let hasContinuedTask = continuedTaskIDs[planID] != nil || continuedTasks[planID] != nil
        AppLogger.warning(
            "Background encoding time expired",
            category: .encoding,
            metadata: ["plan": planID.uuidString, "continuedTask": "\(hasContinuedTask)"]
        )
        ProductAnalytics.log(.warn, "background encoding expired", attributes: ["task": "background_task"])
        if BackgroundEncodingLeasePolicy.shouldNotifyOwnerOnBackgroundTimeExpiry(
            hasContinuedTask: hasContinuedTask
        ) {
            expirationHandler?(planID)
        }
    }

    @MainActor
    private func submitContinuedProcessingTaskIfAvailable(plan: TaptionEncodingPlan) {
        guard #available(iOS 26.0, *) else {
            return
        }

        let taskIdentifier = Self.continuedTaskIdentifier
        guard Self.didRegisterLaunchHandler else {
            AppLogger.error(
                "Continued processing not submitted: no launch handler is registered",
                category: .encoding,
                metadata: ["plan": plan.id.uuidString]
            )
            return
        }

        let request = BGContinuedProcessingTaskRequest(
            identifier: taskIdentifier,
            title: "BOKKI Encoder",
            subtitle: plan.sourceURL?.lastPathComponent ?? "Encoding video"
        )
        request.strategy = .queue
        request.requiredResources = []
        do {
            try BGTaskScheduler.shared.submit(request)
            continuedTaskIDs[plan.id] = taskIdentifier
            AppLogger.info(
                "Continued processing task submitted",
                category: .encoding,
                metadata: ["plan": plan.id.uuidString, "identifier": taskIdentifier]
            )
        } catch {
            AppLogger.warning(
                "Continued processing task could not be submitted",
                category: .encoding,
                metadata: ["plan": plan.id.uuidString, "error": error.localizedDescription]
            )
            var attributes: [String: Any] = ["task": "continued_processing"]
            attributes.merge(EncodingAnalyticsContext.errorAttributes(error), uniquingKeysWith: { _, new in new })
            ProductAnalytics.log(.warn, "background encoding not started", attributes: attributes)
        }
    }

    @available(iOS 26.0, *)
    @MainActor
    private func handleLaunchedContinuedProcessingTask(_ task: BGContinuedProcessingTask) {
        // At most one encode runs at a time; the plan that submitted the request owns this task.
        guard let planID = continuedTaskIDs.first(where: { $0.value == Self.continuedTaskIdentifier })?.key else {
            task.setTaskCompleted(success: true)
            AppLogger.info("Continued processing task had no owner; completed at once", category: .encoding)
            return
        }
        handleContinuedProcessingTask(task, planID: planID)
    }

    @available(iOS 26.0, *)
    @MainActor
    private func handleContinuedProcessingTask(
        _ task: BGContinuedProcessingTask,
        planID: UUID
    ) {
        guard BackgroundEncodingLeasePolicy.shouldAdoptLaunchedContinuedTask(
            planID: planID,
            activePlanIDs: activePlanIDs
        ) else {
            task.setTaskCompleted(success: true)
            AppLogger.info(
                "Continued processing task launched after its plan ended; completed at once",
                category: .encoding,
                metadata: ["plan": planID.uuidString]
            )
            return
        }
        continuedTasks[planID] = task
        task.progress.totalUnitCount = 1000
        task.progress.completedUnitCount = 0
        task.expirationHandler = { [weak self] in
            Task { @MainActor [weak self] in
                self?.expireContinuedProcessingTask(planID: planID)
            }
        }
        AppLogger.info(
            "Continued processing task started",
            category: .encoding,
            metadata: ["plan": planID.uuidString]
        )
    }

    @MainActor
    private func expireContinuedProcessingTask(planID: UUID) {
        completeContinuedProcessingTask(planID: planID, success: false)
        AppLogger.warning(
            "Continued processing task expired",
            category: .encoding,
            metadata: ["plan": planID.uuidString]
        )
        ProductAnalytics.log(.warn, "background encoding expired", attributes: ["task": "continued_processing"])
        // Expiry and the user's stop button in the system UI both land here; the encode itself
        // is still running until the owner cancels it.
        expirationHandler?(planID)
    }

    @MainActor
    private func completeContinuedProcessingTask(planID: UUID, success: Bool) {
        if #available(iOS 26.0, *),
           let task = continuedTasks.removeValue(forKey: planID) as? BGContinuedProcessingTask {
            task.progress.completedUnitCount = success ? task.progress.totalUnitCount : task.progress.completedUnitCount
            task.setTaskCompleted(success: success)
        }

        if #available(iOS 26.0, *),
           let identifier = continuedTaskIDs.removeValue(forKey: planID) {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
        }
    }
}

struct FakeBackgroundEncodingCoordinator: BackgroundEncodingCoordinating {
    var support: TaptionBackgroundEncodingSupport {
        .unavailableKeepAppOpen
    }

    func beginBackgroundEncoding(plan: TaptionEncodingPlan) async throws {}

    func updateBackgroundEncoding(planID: UUID, snapshot: TaptionBackgroundEncodingSnapshot) async {}

    func endBackgroundEncoding(planID: UUID) async {}
}
