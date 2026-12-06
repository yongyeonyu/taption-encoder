import Foundation

/// The Mac side of `PlaybackClockKeepOpenNotice` (iOS: `Core/Background/BackgroundEncodingCoordinator.swift`).
///
/// On iOS the clocked libvlc decode slows down once the app goes to the background, so the app tracks that and
/// warns the user. A menu bar app on the Mac is never suspended that way, so here it only counts running
/// conversions and never reports a trip to the background.
enum PlaybackClockKeepOpenNotice {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var activeRuns = 0

    static func startObserving() {}

    static func appMoved(toBackground: Bool) {}

    static func begin() {
        lock.lock()
        activeRuns += 1
        lock.unlock()
    }

    static func end() {
        lock.lock()
        activeRuns = max(0, activeRuns - 1)
        lock.unlock()
    }

    static var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeRuns > 0
    }

    static var wentToBackground: Bool { false }

    /// Same rule as iOS; the Mac never goes to the background this way, so only the slower rate decides.
    static func retriesCutShortRun(slowerRateLeft: Bool, wentToBackground: Bool) -> Bool {
        slowerRateLeft && !wentToBackground
    }

    static var backgroundSubtitle: String { "" }

    static func cutShortMessage(written: String, expected: String, inBackground: Bool) -> String {
        String(localized: "Only \(written) of \(expected) seconds of video were converted, so the file was not saved. Convert it again. If it keeps failing, this device cannot convert this video completely yet.")
    }
}
