import Foundation
#if canImport(PostHog)
import PostHog
#endif

/// Anonymous product analytics and structured logs, sent to PostHog.
///
/// Privacy rules, enforced here rather than at each call site:
/// - Events and logs carry codec names, resolution buckets, the HW/SW path, durations and error
///   domains/codes only. Never a file name, folder path, URL, or anything typed by the user.
/// - Every outgoing event and log runs through `DiagnosticsRedactor` as a last line of defence.
/// - With no project token (`POSTHOG_API_KEY` empty) or under XCTest, the SDK is never started.
/// - The user can turn sharing off at any time (`DiagnosticsConsent`); that opts the SDK out.
enum ProductAnalytics {
    enum Event: String, CaseIterable {
        case encodingStarted = "encoding_started"
        case encodingCompleted = "encoding_completed"
        case encodingFailed = "encoding_failed"
        case encodingCancelled = "encoding_cancelled"
        case adGateShown = "ad_gate_shown"
        case adGatePassed = "ad_gate_passed"
        case adGateUnavailable = "ad_gate_unavailable"
    }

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
        processInfo: ProcessInfo = .processInfo,
        consent: DiagnosticsConsent = DiagnosticsConsent()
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
        sink.start(projectToken: token, isSharingEnabled: consent.isSharingEnabled, verbose: sendsTestLog)
        if sendsTestLog {
            log(.info, "posthog integration test log", attributes: ["check": "integration", "build": "debug"])
            sink.flush()
        }
    }

    /// Applies the menu toggle immediately.
    static func setSharingEnabled(_ isEnabled: Bool, consent: DiagnosticsConsent = DiagnosticsConsent()) {
        consent.isSharingEnabled = isEnabled
        sink.setSharingEnabled(isEnabled)
    }

    static func capture(_ event: Event, properties: [String: Any] = [:]) {
        sink.capture(event.rawValue, properties: DiagnosticsRedactor.sanitizedAttributes(properties))
    }

    static func log(_ level: LogLevel, _ body: String, attributes: [String: Any] = [:]) {
        sink.log(
            level,
            DiagnosticsRedactor.redact(body),
            attributes: DiagnosticsRedactor.sanitizedAttributes(attributes)
        )
    }

    /// Production keeps info and above; debug builds keep everything.
    static func shouldSendLog(_ level: LogLevel, environment: String = logsEnvironment) -> Bool {
        guard environment == "production" else {
            return true
        }
        switch level {
        case .trace, .debug:
            return false
        case .info, .warn, .error, .fatal:
            return true
        }
    }
}

/// The "Share Anonymous Diagnostics" switch. On by default.
struct DiagnosticsConsent {
    static let defaultsKey = "diagnostics.shareAnonymous"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var isSharingEnabled: Bool {
        get { defaults.object(forKey: Self.defaultsKey) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Self.defaultsKey) }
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
        "$screen_name", "service.name", "error_domain", "error_type", "source_codec", "output_codec"
    ]

    private static let patterns: [(NSRegularExpression, String)] = {
        func regex(_ pattern: String) -> NSRegularExpression {
            // The patterns are constants; a failure here is a programming error caught by tests.
            try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        }
        return [
            (regex(#"[a-z][a-z0-9+.-]*://\S+"#), redactedURL),
            (regex(#"[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#), redactedEmail),
            (regex(#"(?:~|\.{1,2})?(?:/[^\s/"':;,]+){2,}/?"#), redactedPath),
            (regex(#"[^\s/"':;,]+\.(?:mp4|mov|m4v|mkv|webm|avi|wmv|flv|ts|mts|m2ts|mpg|mpeg|3gp|ogv|vob|dat|heic|jpg|png|srt|txt)\b"#), redactedFileName)
        ]
    }()

    static func redact(_ text: String) -> String {
        patterns.reduce(text) { partial, entry in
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

    init(plan: TaptionEncodingPlan) {
        sourceCodec = plan.codecRoute?.sourceCodec.rawValue ?? "unknown"
        outputCodec = plan.outputPolicy.videoCodec.rawValue
        container = plan.outputPolicy.container.defaultFileExtension.lowercased()
        plannedRoute = Self.routeName(plan.codecExecutionKind ?? .software)
        resolutionBucket = DiagnosticsRedactor.resolutionBucket(plan.sourcePreservationRequirements?.displaySize)
        hasAudio = plan.audioPlan != nil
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

    func started() {
        ProductAnalytics.capture(.encodingStarted, properties: baseProperties)
    }

    func completed(_ result: TaptionEncodingResult, elapsed: TimeInterval) {
        var properties = baseProperties
        properties["used_route"] = Self.routeName(result.usedMode)
        properties["used_backend"] = result.usedBackend.rawValue
        properties["lossless_copy"] = result.usedLosslessCopy ?? false
        properties["duration_seconds"] = Self.rounded(elapsed)
        ProductAnalytics.capture(.encodingCompleted, properties: properties)
    }

    func cancelled(elapsed: TimeInterval) {
        var properties = baseProperties
        properties["duration_seconds"] = Self.rounded(elapsed)
        ProductAnalytics.capture(.encodingCancelled, properties: properties)
    }

    func failed(_ error: Error, elapsed: TimeInterval) {
        let failure = Self.errorAttributes(error)
        var properties = baseProperties
        properties["duration_seconds"] = Self.rounded(elapsed)
        properties.merge(failure, uniquingKeysWith: { _, new in new })
        ProductAnalytics.capture(.encodingFailed, properties: properties)

        var attributes: [String: Any] = [
            "codec": "\(sourceCodec)->\(outputCodec)",
            "route": plannedRoute,
            "resolution_bucket": resolutionBucket
        ]
        attributes.merge(failure, uniquingKeysWith: { _, new in new })
        ProductAnalytics.log(.error, "encoding failed", attributes: attributes)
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

protocol ProductAnalyticsSink {
    func start(projectToken: String, isSharingEnabled: Bool, verbose: Bool)
    func setSharingEnabled(_ isEnabled: Bool)
    func flush()
    func capture(_ event: String, properties: [String: Any])
    func log(_ level: ProductAnalytics.LogLevel, _ body: String, attributes: [String: Any])
}

struct PostHogAnalyticsSink: ProductAnalyticsSink {
    func start(projectToken: String, isSharingEnabled: Bool, verbose: Bool) {
        #if canImport(PostHog)
        let config = PostHogConfig(projectToken: projectToken, host: ProductAnalytics.host)
        config.debug = verbose
        config.optOut = !isSharingEnabled
        // SwiftUI screens have no useful names, and autocapture could read on-screen text.
        config.captureScreenViews = false
        config.captureElementInteractions = false
        config.sessionReplay = false
        config.personProfiles = .never
        config.setBeforeSend { event in
            event.properties = DiagnosticsRedactor.sanitizedAttributes(event.properties)
            return event
        }

        config.logs.serviceName = ProductAnalytics.logsServiceName
        config.logs.environment = ProductAnalytics.logsEnvironment
        config.logs.setBeforeSend { record in
            guard ProductAnalytics.shouldSendLog(ProductAnalytics.LogLevel(record.level)) else {
                return nil
            }
            record.body = DiagnosticsRedactor.redact(record.body)
            record.attributes = DiagnosticsRedactor.sanitizedAttributes(record.attributes)
            record.screenName = nil
            return record
        }

        PostHogSDK.shared.setup(config)
        #endif
    }

    func flush() {
        #if canImport(PostHog)
        PostHogSDK.shared.flush()
        #endif
    }

    func setSharingEnabled(_ isEnabled: Bool) {
        #if canImport(PostHog)
        if isEnabled {
            PostHogSDK.shared.optIn()
        } else {
            PostHogSDK.shared.optOut()
        }
        #endif
    }

    func capture(_ event: String, properties: [String: Any]) {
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
