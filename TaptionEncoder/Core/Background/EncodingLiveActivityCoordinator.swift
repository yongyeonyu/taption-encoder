import ActivityKit
import Foundation

@MainActor
protocol EncodingLiveActivityCoordinating {
    var areActivitiesEnabled: Bool { get }
    func start(snapshot: TaptionEncodingActivitySnapshot) async
    func update(snapshot: TaptionEncodingActivitySnapshot) async
    func end(snapshot: TaptionEncodingActivitySnapshot, dismissalDelay: TimeInterval) async
    func cancel() async
}

/// Decides which progress updates reach ActivityKit: at most about one per second, and only
/// when progress moved at least 1% (a changed status, item or session always goes through, and
/// a heartbeat keeps the time texts and stale date fresh on very slow encodes). Within one
/// phase of one item the shown progress never goes backwards.
struct EncodingLiveActivityUpdateThrottle {
    static let minimumInterval: TimeInterval = 1
    static let minimumProgressStep = 0.01
    static let heartbeatInterval: TimeInterval = 15

    private(set) var lastSent: TaptionEncodingActivitySnapshot?
    private(set) var lastSentAt: Date?

    /// Returns the snapshot to send (progress clamped so it cannot drop), or `nil` to skip it.
    mutating func admit(
        _ snapshot: TaptionEncodingActivitySnapshot,
        now: Date
    ) -> TaptionEncodingActivitySnapshot? {
        var next = snapshot
        guard let lastSent, let lastSentAt else {
            (self.lastSent, self.lastSentAt) = (next, now)
            return next
        }

        let samePhase = lastSent.sessionID == next.sessionID
            && lastSent.statusText == next.statusText
            && lastSent.sourceName == next.sourceName
            && lastSent.currentIndex == next.currentIndex
            && lastSent.totalCount == next.totalCount
        if samePhase {
            next.fractionCompleted = max(next.fractionCompleted, lastSent.fractionCompleted)
            let elapsed = now.timeIntervalSince(lastSentAt)
            let step = next.fractionCompleted - lastSent.fractionCompleted
            guard elapsed >= Self.heartbeatInterval
                    || (elapsed >= Self.minimumInterval && step >= Self.minimumProgressStep) else {
                return nil
            }
        }
        (self.lastSent, self.lastSentAt) = (next, now)
        return next
    }

    mutating func reset() {
        (lastSent, lastSentAt) = (nil, nil)
    }
}

@MainActor
final class ActivityKitEncodingLiveActivityCoordinator: EncodingLiveActivityCoordinating {
    /// An activity left behind by a crash stops claiming live progress after this long.
    static let staleInterval: TimeInterval = 120

    private var activity: Activity<TaptionEncodingLiveActivityAttributes>?
    private var throttle = EncodingLiveActivityUpdateThrottle()
    private var pendingSnapshot: TaptionEncodingActivitySnapshot?
    private var updateDrainTask: Task<Void, Never>?

    nonisolated init() {}

    /// Ends every encoding activity present at launch: encodes run in-process, so each one was
    /// left by a launch that crashed or was killed. Activities started later are not touched.
    static func endActivitiesLeftByPreviousLaunch() async {
        let leftovers = Activity<TaptionEncodingLiveActivityAttributes>.activities
        guard !leftovers.isEmpty else {
            return
        }
        for leftover in leftovers {
            await leftover.end(nil, dismissalPolicy: .immediate)
        }
        AppLogger.info(
            "Live Activities left by a previous launch ended",
            category: .encoding,
            metadata: ["count": "\(leftovers.count)"]
        )
    }

    var areActivitiesEnabled: Bool {
        if #available(iOS 16.1, *) {
            return ActivityAuthorizationInfo().areActivitiesEnabled
        }
        return false
    }

    func start(snapshot: TaptionEncodingActivitySnapshot) async {
        guard #available(iOS 16.2, *) else {
            return
        }
        guard areActivitiesEnabled else {
            AppLogger.info("Live Activity skipped because activities are disabled", category: .encoding)
            return
        }

        if let activity {
            await update(snapshot: snapshot)
            AppLogger.info(
                "Live Activity reused",
                category: .encoding,
                metadata: ["activity": activity.id, "session": snapshot.sessionID]
            )
            return
        }

        do {
            let content = Self.liveContent(for: snapshot)
            throttle.reset()
            _ = throttle.admit(snapshot, now: Date())
            activity = try Activity.request(
                attributes: snapshot.activityAttributes,
                content: content,
                pushType: nil
            )
            AppLogger.info(
                "Live Activity started",
                category: .encoding,
                metadata: ["session": snapshot.sessionID]
            )
        } catch {
            AppLogger.warning(
                "Live Activity could not start",
                category: .encoding,
                metadata: ["error": error.localizedDescription]
            )
        }
    }

    func update(snapshot: TaptionEncodingActivitySnapshot) async {
        guard #available(iOS 16.2, *),
              activity != nil,
              let admitted = throttle.admit(snapshot, now: Date()) else {
            return
        }
        // One drain loop sends updates in call order; a caller arriving while an update is in
        // flight only replaces the pending snapshot, so ActivityKit never sees them reordered.
        pendingSnapshot = admitted
        guard updateDrainTask == nil else {
            return
        }
        updateDrainTask = Task { @MainActor [weak self] in
            await self?.drainPendingUpdates()
        }
    }

    private func drainPendingUpdates() async {
        while let snapshot = pendingSnapshot, let activity {
            pendingSnapshot = nil
            await activity.update(Self.liveContent(for: snapshot))
        }
        // Cleared here, right after the loop saw nothing pending and with no suspension in between, so
        // an update arriving after this point starts a new drain instead of waiting on a finished one.
        updateDrainTask = nil
    }

    /// Drops any queued update and waits for the one in flight, so an end or cancel is the last
    /// thing ActivityKit receives.
    private func finishPendingUpdates() async {
        pendingSnapshot = nil
        await updateDrainTask?.value
        throttle.reset()
    }

    private static func liveContent(
        for snapshot: TaptionEncodingActivitySnapshot,
        now: Date = Date()
    ) -> ActivityContent<TaptionEncodingLiveActivityAttributes.ContentState> {
        ActivityContent(
            state: snapshot.contentState,
            staleDate: now.addingTimeInterval(staleInterval),
            relevanceScore: 1
        )
    }

    func end(snapshot: TaptionEncodingActivitySnapshot, dismissalDelay: TimeInterval = 12) async {
        await finishPendingUpdates()
        guard #available(iOS 16.2, *),
              let activity else {
            self.activity = nil
            return
        }
        let content = ActivityContent(
            state: snapshot.contentState,
            staleDate: nil,
            relevanceScore: 0
        )
        await activity.end(
            content,
            dismissalPolicy: .after(Date().addingTimeInterval(max(dismissalDelay, 0)))
        )
        self.activity = nil
        AppLogger.info(
            "Live Activity ended",
            category: .encoding,
            metadata: ["session": snapshot.sessionID]
        )
    }

    func cancel() async {
        await finishPendingUpdates()
        guard #available(iOS 16.2, *),
              let activity else {
            self.activity = nil
            return
        }
        await activity.end(nil, dismissalPolicy: .immediate)
        self.activity = nil
        AppLogger.info("Live Activity cancelled", category: .encoding)
    }
}

struct NoopEncodingLiveActivityCoordinator: EncodingLiveActivityCoordinating {
    nonisolated init() {}

    var areActivitiesEnabled: Bool { false }
    func start(snapshot: TaptionEncodingActivitySnapshot) async {}
    func update(snapshot: TaptionEncodingActivitySnapshot) async {}
    func end(snapshot: TaptionEncodingActivitySnapshot, dismissalDelay: TimeInterval) async {}
    func cancel() async {}
}
