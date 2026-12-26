import Foundation
import SwiftUI
#if canImport(PostHog)
import PostHog
#endif

/// Automatic error reporting to PostHog Logs, the purchase flow on the same channel, and anonymous usage events.
/// Error and warning logs are sent when something goes wrong (an encode fails, background time runs out).
/// Purchase-flow diagnostics (`purchaseEvent`) ride the log channel. Usage events (`event`) go to PostHog Events
/// and are limited to the closed list in `UsageEvent`.
///
/// Owner decision 2026-12-08 (PHG1208A01): usage events are collected too — app launch, screen entry, feature
/// use (with outcome), and durations for long operations — alongside the existing error logs and purchase
/// diagnostics. Automatic capture is still off (screen names come from a closed list; lifecycle, element
/// interactions and session replay stay disabled), nothing typed by the user, no file name or path, and no person
/// profile. Always on when a token is present; disclosed in the privacy policy and App Store privacy label.
/// (It replaces the 2026-11-16 rule: "No app-launch events. The only usage signal is the purchase flow.")
///
/// Privacy rules, enforced here rather than at each call site:
/// - Logs and events carry codec names, resolution, duration and size buckets, the HW/SW path, durations and
///   error domains/codes only. Never a file name, folder path, URL, or anything typed by the user.
/// - Every outgoing log and event runs through `DiagnosticsRedactor` as a last line of defence.
/// - With no project token (`POSTHOG_API_KEY` empty) or under XCTest, the SDK is never started.
enum ProductAnalytics {
    enum LogLevel: String {
        case trace, debug, info, warn, error, fatal
    }

    static let host = "https://us.i.posthog.com"
    /// Debug builds only: launch with this argument to send one test log and print the SDK's upload result.
    static let testLogLaunchArgument = "--posthog-test-log"
    static let logsServiceName = "bokki-encoder-ios"

    static var logsEnvironment: String {
        #if DEBUG
        return "debug"
        #else
        return "production"
        #endif
    }

    /// Where events go. Tests swap in a recorder; the app uses PostHog.
    nonisolated(unsafe) static var sink: ProductAnalyticsSink = PostHogAnalyticsSink()

    /// Starts the SDK once, from the app's `init`. Does nothing without a project token.
    static func start(
        bundle: Bundle = .main,
        processInfo: ProcessInfo = .processInfo
    ) {
        guard processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            return
        }
        guard let token = AppConfiguration.postHogProjectToken(bundle: bundle) else {
            AppLogger.info("Product analytics disabled: no PostHog project token", category: .app)
            return
        }
        #if DEBUG
        let sendsTestLog = processInfo.arguments.contains(testLogLaunchArgument)
        #else
        let sendsTestLog = false
        #endif
        sink.start(projectToken: token, verbose: sendsTestLog)
        if sendsTestLog {
            log(.info, "posthog integration test log", attributes: ["check": "integration", "build": "debug"])
            sink.flush()
        }
    }


    static func log(_ level: LogLevel, _ body: String, attributes: [String: Any] = [:]) {
        sink.log(
            level,
            DiagnosticsRedactor.redact(body),
            attributes: DiagnosticsRedactor.sanitizedAttributes(attributes)
        )
    }

    /// Purchase-flow events ride the log channel with this body prefix. They carry a size bucket (`pack_tier`),
    /// an outcome and yes/no flags, never an Apple ID, a transaction id or a price.
    static let purchaseEventPrefix = "purchase: "

    static func purchaseEvent(_ name: String, attributes: [String: Any] = [:]) {
        log(.info, purchaseEventPrefix + name, attributes: attributes)
    }

    static func isPurchaseEvent(_ body: String) -> Bool {
        body.hasPrefix(purchaseEventPrefix)
    }

    // MARK: Usage events

    /// The only events that leave the device. Anything else the SDK would produce is dropped before it is queued.
    enum UsageEvent: String, CaseIterable {
        case appOpen = "app_open"
        case screenView = "screen_view"
        case featureUsed = "feature_used"
        case perf
        case error
    }

    /// Screen names come from this list, never from a view's type name.
    enum Screen: String, CaseIterable {
        case home, trim, preview, store, settings
        case encodeMode = "encode_mode"
        case encodingProgress = "encoding_progress"
        case outputSummary = "output_summary"
        case pendingSave = "pending_save"
    }

    static let appName = "bokki-encoder"
    static let eventSchema = 1
    /// `feature_used`, `perf` and `error` beyond this many a minute are dropped, with one log line.
    static let eventsPerMinuteLimit = 120

    static func allowsEvent(_ name: String) -> Bool {
        UsageEvent(rawValue: name) != nil
    }

    static func event(_ name: UsageEvent, attributes: [String: Any] = [:], now: Date = Date()) {
        if name != .appOpen, name != .screenView, !eventLimiter.admits(at: now) {
            return
        }
        var properties = commonProperties
        properties.merge(attributes, uniquingKeysWith: { _, new in new })
        sink.capture(name.rawValue, DiagnosticsRedactor.sanitizedAttributes(properties))
    }

    static func featureUsed(_ feature: String, _ action: String, result: String = "ok", attributes: [String: Any] = [:]) {
        event(.featureUsed, attributes: attributes.merging([
            "feature": feature,
            "action": action,
            "result": result
        ]) { _, new in new })
    }

    static func perf(_ operation: String, durationSeconds: TimeInterval, result: String = "ok", attributes: [String: Any] = [:]) {
        event(.perf, attributes: attributes.merging([
            "operation": operation,
            "duration_ms": milliseconds(durationSeconds),
            "result": result
        ]) { _, new in new })
    }

    private static func milliseconds(_ seconds: TimeInterval) -> Int {
        Int((max(0, seconds) * 1000).rounded())
    }

    nonisolated(unsafe) private static var launchStartedAt: Date?
    nonisolated(unsafe) private static var reportedAppOpen = false

    /// From the app's `init`, so `app_open` can say how long the launch took.
    static func noteLaunchStarted(now: Date = Date()) {
        launchStartedAt = now
    }

    /// Called on every move to the active phase; sends `app_open` the first time only.
    static func appBecameActiveForTheFirstTime(now: Date = Date()) {
        guard !reportedAppOpen else {
            return
        }
        reportedAppOpen = true
        appOpened(launchSeconds: launchStartedAt.map { now.timeIntervalSince($0) } ?? 0)
    }

    /// Once per cold start, when the first scene becomes active.
    static func appOpened(launchSeconds: TimeInterval, defaults: UserDefaults = .standard) {
        let key = "analytics.hasOpenedBefore"
        let isFirstOpen = !defaults.bool(forKey: key)
        defaults.set(true, forKey: key)
        event(.appOpen, attributes: [
            "launch_ms": milliseconds(launchSeconds),
            "is_first_open": isFirstOpen,
            "entry": "direct"
        ])
    }

    private static let screenLock = NSLock()
    nonisolated(unsafe) private static var currentScreen: (screen: Screen, since: Date)?

    /// A screen came into view. `stay_ms` is how long the previous screen was in view.
    static func screenAppeared(_ screen: Screen, now: Date = Date()) {
        screenLock.lock()
        let previous = currentScreen
        currentScreen = (screen, now)
        screenLock.unlock()
        guard previous?.screen != screen else {
            return
        }
        event(.screenView, attributes: [
            "screen": screen.rawValue,
            "from_screen": previous?.screen.rawValue ?? "none",
            "stay_ms": previous.map { milliseconds(now.timeIntervalSince($0.since)) } ?? 0
        ])
    }

    static var commonProperties: [String: Any] {
        let info = Bundle.main.infoDictionary ?? [:]
        return [
            "app": appName,
            "schema": eventSchema,
            "app_version": info["CFBundleShortVersionString"] as? String ?? "unknown",
            "build": info["CFBundleVersion"] as? String ?? "unknown",
            "build_channel": buildChannel,
            "locale": Locale.current.language.languageCode?.identifier ?? "unknown",
            "$process_person_profile": false
        ]
    }

    static var buildChannel: String {
        #if DEBUG
        return "debug"
        #else
        return Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt" ? "testflight" : "app_store"
        #endif
    }

    nonisolated(unsafe) static var eventLimiter = EventRateLimiter(limit: eventsPerMinuteLimit, window: 60)

    /// Video length, never the exact seconds.
    static func durationBucket(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else {
            return "unknown"
        }
        switch seconds {
        case ...10: return "~10s"
        case ...30: return "~30s"
        case ...60: return "~1m"
        case ...300: return "~5m"
        case ...900: return "~15m"
        default: return "15m+"
        }
    }

    static func sizeBucket(bytes: Int64?) -> String {
        guard let bytes, bytes >= 0 else {
            return "unknown"
        }
        let megabytes = Double(bytes) / 1_000_000
        switch megabytes {
        case ..<10: return "<10MB"
        case ..<100: return "<100MB"
        case ..<1000: return "<1GB"
        default: return "1GB+"
        }
    }

    static func countBucket(_ count: Int) -> String {
        switch count {
        case ...0: return "0"
        case 1: return "1"
        case ...5: return "2-5"
        case ...20: return "6-20"
        default: return "21+"
        }
    }

    /// Only problems are sent: warn, error and fatal. Debug builds also keep info (the test log).
    static func shouldSendLog(_ level: LogLevel, environment: String = logsEnvironment) -> Bool {
        switch level {
        case .trace, .debug:
            return false
        case .info:
            return environment != "production"
        case .warn, .error, .fatal:
            return true
        }
    }
}

/// Strips anything that could identify a file or a person before it leaves the device.
enum DiagnosticsRedactor {
    static let redactedPath = "<path>"
    static let redactedURL = "<url>"
    static let redactedEmail = "<email>"
    static let redactedFileName = "<file>"

    /// Keys that may hold a file name, path or personal data are dropped outright.
    private static let blockedKeyFragments = [
        "path", "url", "file", "name", "folder", "directory", "source", "output", "email", "user", "title"
    ]

    /// Keys PostHog sets itself and which are known to be safe, even though they contain a blocked fragment.
    private static let allowedKeys: Set<String> = [
        "$lib", "$lib_version", "$app_name", "$app_version", "$app_build", "$app_namespace",
        "$os_name", "$os_version", "$device_type", "$device_model", "$device_manufacturer",
        "$screen_name", "service.name", "error_domain", "error_type", "source_codec", "output_codec",
        "$process_person_profile"
    ]

    /// Replaces the whole text when the patterns cannot be compiled, so nothing leaks unredacted.
    static let redactedText = "<redacted>"

    private static let patternSources: [(String, String)] = [
        (#"[a-z][a-z0-9+.-]*://\S+"#, redactedURL),
        (#"[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#, redactedEmail),
        (#"(?:~|\.{1,2})?(?:/[^\s/"':;,]+){2,}/?"#, redactedPath),
        (#"[^\s/"':;,]+\.(?:mp4|mov|m4v|mkv|webm|avi|wmv|flv|ts|mts|m2ts|mpg|mpeg|3gp|ogv|vob|dat|heic|jpg|png|srt|txt)\b"#, redactedFileName)
    ]

    /// `nil` when any pattern fails to compile. The patterns are constants, so a test checks this.
    private static let patterns: [(NSRegularExpression, String)]? = {
        var compiled: [(NSRegularExpression, String)] = []
        for (pattern, replacement) in patternSources {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                return nil
            }
            compiled.append((regex, replacement))
        }
        return compiled
    }()

    static var allPatternsCompile: Bool {
        patterns != nil
    }

    static func redact(_ text: String) -> String {
        guard let patterns else {
            return redactedText
        }
        return patterns.reduce(text) { partial, entry in
            let range = NSRange(partial.startIndex..., in: partial)
            return entry.0.stringByReplacingMatches(in: partial, range: range, withTemplate: entry.1)
        }
    }

    static func isBlockedKey(_ key: String) -> Bool {
        if allowedKeys.contains(key) {
            return false
        }
        let lowered = key.lowercased()
        return blockedKeyFragments.contains { lowered.contains($0) }
    }

    static func sanitizedAttributes(_ attributes: [String: Any]) -> [String: Any] {
        attributes.reduce(into: [:]) { result, entry in
            guard !isBlockedKey(entry.key) else {
                return
            }
            result[entry.key] = sanitizedValue(entry.value)
        }
    }

    private static func sanitizedValue(_ value: Any) -> Any {
        switch value {
        case let string as String:
            return redact(string)
        case let dictionary as [String: Any]:
            return sanitizedAttributes(dictionary)
        case let array as [Any]:
            return array.map(sanitizedValue)
        case let url as URL:
            return url.isFileURL ? redactedPath : redactedURL
        default:
            return value
        }
    }

    /// Short-edge bucket, so exact frame sizes never identify a clip.
    static func resolutionBucket(_ size: TaptionPixelSize?) -> String {
        guard let size, size.width > 0, size.height > 0 else {
            return "unknown"
        }
        let shortEdge = min(abs(size.width), abs(size.height))
        switch shortEdge {
        case ...480: return "sd"
        case ...720: return "720p"
        case ...1080: return "1080p"
        case ...1440: return "1440p"
        case ...2160: return "2160p"
        default: return "above_2160p"
        }
    }
}

/// What an encode reports. Built from the plan alone: no URLs are read.
struct EncodingAnalyticsContext {
    var sourceCodec: String
    var outputCodec: String
    var container: String
    var plannedRoute: String
    var resolutionBucket: String
    var hasAudio: Bool
    var durationBucket: String
    var mode: String

    init(plan: TaptionEncodingPlan) {
        sourceCodec = plan.codecRoute?.sourceCodec.rawValue ?? "unknown"
        outputCodec = plan.outputPolicy.videoCodec.rawValue
        container = plan.outputPolicy.container.defaultFileExtension.lowercased()
        plannedRoute = Self.routeName(plan.codecExecutionKind ?? .software)
        resolutionBucket = DiagnosticsRedactor.resolutionBucket(plan.sourcePreservationRequirements?.displaySize)
        hasAudio = plan.audioPlan != nil
        durationBucket = ProductAnalytics.durationBucket(plan.sourcePreservationRequirements?.duration)
        mode = Self.routeName(plan.encoderSelection.requestedMode)
    }

    static func routeName(_ kind: TaptionCodecRouteExecutionKind) -> String {
        switch kind {
        case .hardware: return "hw"
        case .software: return "sw"
        case .mixed: return "hw_sw"
        case .planned: return "planned"
        case .unsupported: return "unsupported"
        }
    }

    static func routeName(_ mode: TaptionEncoderMode) -> String {
        switch mode {
        case .hardware: return "hw"
        case .software: return "sw"
        case .automatic: return "auto"
        }
    }

    var baseProperties: [String: Any] {
        [
            "source_codec": sourceCodec,
            "output_codec": outputCodec,
            "container": container,
            "route": plannedRoute,
            "resolution_bucket": resolutionBucket,
            "has_audio": hasAudio
        ]
    }

    /// What `feature_used` and `perf` carry for an encode.
    var eventProperties: [String: Any] {
        [
            "codec": "\(sourceCodec)->\(outputCodec)",
            "source_codec": sourceCodec,
            "output_codec": outputCodec,
            "resolution_bucket": resolutionBucket,
            "duration_bucket": durationBucket,
            "mode": mode,
            "route": plannedRoute
        ]
    }

    func started() {
        ProductAnalytics.featureUsed("encode", "start", attributes: eventProperties)
    }

    func finished(elapsed: TimeInterval) {
        ProductAnalytics.featureUsed("encode", "finish", attributes: eventProperties)
        ProductAnalytics.perf("encode", durationSeconds: elapsed, attributes: eventProperties)
    }

    func cancelled(elapsed: TimeInterval) {
        ProductAnalytics.featureUsed("encode", "cancel", result: "cancel", attributes: eventProperties)
        ProductAnalytics.perf("encode", durationSeconds: elapsed, result: "cancel", attributes: eventProperties)
    }

    func failed(_ error: Error, elapsed: TimeInterval) {
        var attributes = baseProperties
        attributes["codec"] = "\(sourceCodec)->\(outputCodec)"
        attributes["duration_seconds"] = Self.rounded(elapsed)
        attributes.merge(Self.errorAttributes(error), uniquingKeysWith: { _, new in new })
        ProductAnalytics.log(.error, "encoding failed", attributes: attributes)
        ProductAnalytics.featureUsed("encode", "fail", result: "fail", attributes: eventProperties)
        ProductAnalytics.perf("encode", durationSeconds: elapsed, result: "fail", attributes: eventProperties)
        var errorEvent = Self.errorAttributes(error)
        errorEvent["feature"] = "encode"
        ProductAnalytics.event(.error, attributes: errorEvent)
    }

    /// Domain, code and type only. `localizedDescription` can quote a file name, so it is never sent.
    static func errorAttributes(_ error: Error) -> [String: Any] {
        let nsError = error as NSError
        return [
            "error_domain": nsError.domain,
            "error_code": nsError.code,
            "error_type": String(describing: type(of: error))
        ]
    }

    private static func rounded(_ seconds: TimeInterval) -> Double {
        (max(0, seconds) * 10).rounded() / 10
    }
}

/// Counts events in a sliding window and turns away the ones over the limit, logging the first one turned away.
final class EventRateLimiter {
    private let limit: Int
    private let window: TimeInterval
    private let lock = NSLock()
    private var times: [Date] = []
    private var reportedDrop = false

    init(limit: Int, window: TimeInterval) {
        self.limit = limit
        self.window = window
    }

    func admits(at now: Date) -> Bool {
        lock.lock()
        times.removeAll { now.timeIntervalSince($0) >= window }
        guard times.count < limit else {
            let firstDrop = !reportedDrop
            reportedDrop = true
            lock.unlock()
            if firstDrop {
                AppLogger.info("Usage events over \(self.limit) a minute are dropped", category: .app)
            }
            return false
        }
        times.append(now)
        reportedDrop = false
        lock.unlock()
        return true
    }
}

protocol ProductAnalyticsSink {
    func start(projectToken: String, verbose: Bool)
    func flush()
    func log(_ level: ProductAnalytics.LogLevel, _ body: String, attributes: [String: Any])
    func capture(_ event: String, _ properties: [String: Any])
}

struct PostHogAnalyticsSink: ProductAnalyticsSink {
    func start(projectToken: String, verbose: Bool) {
        #if canImport(PostHog)
        let config = PostHogConfig(projectToken: projectToken, host: ProductAnalytics.host)
        config.debug = verbose
        config.optOut = false
        // No automatic screen, lifecycle, interaction, exception or feature-flag traffic. Events outside
        // `ProductAnalytics.UsageEvent` are dropped before they are queued; the rest are redacted again.
        config.captureScreenViews = false
        config.captureApplicationLifecycleEvents = false
        #if os(iOS)
        // iOS-only switches in the PostHog SDK; the native Mac app has neither feature.
        config.captureElementInteractions = false
        config.sessionReplay = false
        #endif
        config.preloadFeatureFlags = false
        config.errorTrackingConfig.autoCapture = false
        config.personProfiles = .never
        config.setBeforeSend { event in
            guard ProductAnalytics.allowsEvent(event.event) else {
                return nil
            }
            event.properties = DiagnosticsRedactor.sanitizedAttributes(event.properties)
            return event
        }

        config.logs.serviceName = ProductAnalytics.logsServiceName
        config.logs.environment = ProductAnalytics.logsEnvironment
        config.logs.setBeforeSend { record in
            guard ProductAnalytics.shouldSendLog(ProductAnalytics.LogLevel(record.level))
                    || ProductAnalytics.isPurchaseEvent(record.body) else {
                return nil
            }
            record.body = DiagnosticsRedactor.redact(record.body)
            record.attributes = DiagnosticsRedactor.sanitizedAttributes(record.attributes)
            record.screenName = nil
            return record
        }

        PostHogSDK.shared.setup(config)
        // The SDK remembers an opt-out from the old in-app switch (TestFlight builds 59 and 60).
        PostHogSDK.shared.optIn()
        UserDefaults.standard.removeObject(forKey: "diagnostics.shareAnonymous")
        #endif
    }

    func flush() {
        #if canImport(PostHog)
        PostHogSDK.shared.flush()
        #endif
    }

    func capture(_ event: String, _ properties: [String: Any]) {
        #if canImport(PostHog)
        PostHogSDK.shared.capture(event, properties: properties)
        #endif
    }



    func log(_ level: ProductAnalytics.LogLevel, _ body: String, attributes: [String: Any]) {
        #if canImport(PostHog)
        guard let logger = PostHogSDK.shared.logger else {
            return
        }
        switch level {
        case .trace: logger.trace(body, attributes: attributes)
        case .debug: logger.debug(body, attributes: attributes)
        case .info: logger.info(body, attributes: attributes)
        case .warn: logger.warn(body, attributes: attributes)
        case .error: logger.error(body, attributes: attributes)
        case .fatal: logger.fatal(body, attributes: attributes)
        }
        #endif
    }
}

#if canImport(PostHog)
extension ProductAnalytics.LogLevel {
    init(_ severity: PostHogLogSeverity) {
        switch severity {
        case .trace: self = .trace
        case .debug: self = .debug
        case .info: self = .info
        case .warn: self = .warn
        case .error: self = .error
        case .fatal: self = .fatal
        }
    }
}
#endif


extension View {
    /// Reports `screen_view` when this view appears, and the screen it returns to (`returnsTo`) when it goes away,
    /// for sheets and panels shown over another screen that does not appear again.
    func analyticsScreen(_ screen: ProductAnalytics.Screen, returnsTo parent: ProductAnalytics.Screen?) -> some View {
        onAppear { ProductAnalytics.screenAppeared(screen) }
            .onDisappear {
                if let parent {
                    ProductAnalytics.screenAppeared(parent)
                }
            }
    }
}
