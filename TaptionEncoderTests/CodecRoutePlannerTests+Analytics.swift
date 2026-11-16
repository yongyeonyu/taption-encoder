import XCTest
@testable import Taption_Encoder

/// Analytics must never carry a file name, a path or personal data, whatever the call site passes.
extension CodecRoutePlannerTests {
    func testDiagnosticsRedactorMasksPathsURLsEmailsAndVideoFileNames() {
        let text = "Could not open /private/var/mobile/Containers/Data/Vacation 2026.mov at file:///var/mobile/x.mp4 for me@example.com (Wedding.MOV)"
        let redacted = DiagnosticsRedactor.redact(text)

        XCTAssertFalse(redacted.contains("/private/var"))
        XCTAssertFalse(redacted.contains("file://"))
        XCTAssertFalse(redacted.contains("me@example.com"))
        XCTAssertFalse(redacted.contains("Wedding"))
        XCTAssertTrue(redacted.contains(DiagnosticsRedactor.redactedURL))
        XCTAssertTrue(redacted.contains(DiagnosticsRedactor.redactedEmail))
        XCTAssertEqual(DiagnosticsRedactor.redact("hevc hw_sw 1080p"), "hevc hw_sw 1080p")
    }

    func testDiagnosticsRedactorDropsIdentifyingKeysAndKeepsCodecFacts() {
        let sanitized = DiagnosticsRedactor.sanitizedAttributes([
            "source": "Holiday.mov",
            "fileName": "Holiday.mov",
            "outputURL": URL(fileURLWithPath: "/tmp/a.mp4"),
            "folder_path": "/Users/me/Movies",
            "$device_name": "My iPhone",
            "source_codec": "av1",
            "output_codec": "hevc",
            "route": "hw",
            "error_code": 3,
            "nested": ["note": "see /var/mobile/a/b.mp4"]
        ])

        XCTAssertEqual(Set(sanitized.keys), ["source_codec", "output_codec", "route", "error_code", "nested"])
        XCTAssertEqual(sanitized["route"] as? String, "hw")
        XCTAssertEqual(sanitized["error_code"] as? Int, 3)
        let nested = sanitized["nested"] as? [String: Any]
        XCTAssertFalse((nested?["note"] as? String ?? "").contains("/var/mobile"))
    }

    func testProductionLogsDropDebugAndTraceOnly() {
        for level in [ProductAnalytics.LogLevel.trace, .debug] {
            XCTAssertFalse(ProductAnalytics.shouldSendLog(level, environment: "production"))
            XCTAssertTrue(ProductAnalytics.shouldSendLog(level, environment: "debug"))
        }
        for level in [ProductAnalytics.LogLevel.info, .warn, .error, .fatal] {
            XCTAssertTrue(ProductAnalytics.shouldSendLog(level, environment: "production"))
        }
    }

    func testPostHogTokenIsMissingWhenEmptyOrUnexpanded() {
        XCTAssertNil(AppConfiguration.postHogProjectToken(from: nil))
        XCTAssertNil(AppConfiguration.postHogProjectToken(from: ""))
        XCTAssertNil(AppConfiguration.postHogProjectToken(from: "  "))
        XCTAssertNil(AppConfiguration.postHogProjectToken(from: "$(POSTHOG_API_KEY)"))
        XCTAssertEqual(AppConfiguration.postHogProjectToken(from: " phc_test "), "phc_test")
    }

    func testDiagnosticsConsentDefaultsOnAndToggleReachesTheSDK() throws {
        let suiteName = "diagnostics-consent-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let consent = DiagnosticsConsent(defaults: defaults)
        let recorder = RecordingAnalyticsSink()

        XCTAssertTrue(consent.isSharingEnabled)
        try withAnalyticsSink(recorder) {
            ProductAnalytics.setSharingEnabled(false, consent: consent)
            XCTAssertFalse(consent.isSharingEnabled)
            ProductAnalytics.setSharingEnabled(true, consent: consent)
        }
        XCTAssertEqual(recorder.sharingChanges, [false, true])
        XCTAssertTrue(consent.isSharingEnabled)
    }

    func testEncodingFailureReportsCodecRouteAndErrorCodeWithoutFileNames() throws {
        let plan = TaptionEncodingPlan(
            input: TaptionEncodingInput(kind: .singleAsset),
            codecRoute: TaptionCodecRoute(sourceCodec: .av1, outputCodec: .hevc),
            codecExecutionKind: .hardware,
            sourcePreservationRequirements: TaptionSourcePreservationRequirements(
                displaySize: TaptionPixelSize(width: 3840, height: 2160)
            ),
            sourceURL: URL(fileURLWithPath: "/var/mobile/Documents/Secret Family Trip.mov"),
            temporaryOutputURL: URL(fileURLWithPath: "/var/mobile/tmp/Secret Family Trip_taption.mp4")
        )
        let error = NSError(
            domain: "TaptionTest",
            code: 42,
            userInfo: [NSLocalizedDescriptionKey: "Secret Family Trip.mov could not be read"]
        )
        let recorder = RecordingAnalyticsSink()

        try withAnalyticsSink(recorder) {
            let context = EncodingAnalyticsContext(plan: plan)
            context.started()
            context.failed(error, elapsed: 1.26)
        }

        XCTAssertEqual(recorder.events.map(\.name), ["encoding_started", "encoding_failed"])
        let failure = try XCTUnwrap(recorder.events.last?.properties)
        XCTAssertEqual(failure["source_codec"] as? String, "av1")
        XCTAssertEqual(failure["output_codec"] as? String, "hevc")
        XCTAssertEqual(failure["route"] as? String, "hw")
        XCTAssertEqual(failure["resolution_bucket"] as? String, "2160p")
        XCTAssertEqual(failure["error_domain"] as? String, "TaptionTest")
        XCTAssertEqual(failure["error_code"] as? Int, 42)
        XCTAssertEqual(failure["duration_seconds"] as? Double, 1.3)

        let log = try XCTUnwrap(recorder.logs.first)
        XCTAssertEqual(log.level, .error)
        XCTAssertEqual(log.body, "encoding failed")
        XCTAssertEqual(log.attributes["codec"] as? String, "av1->hevc")
        XCTAssertEqual(log.attributes["error_code"] as? Int, 42)

        let everything = "\(recorder.events.map(\.properties))\(recorder.logs.map(\.attributes))"
        XCTAssertFalse(everything.contains("Secret"))
        XCTAssertFalse(everything.contains("/var/mobile"))
    }

    func testAnalyticsEventNamesMatchTheTrackingPlan() {
        XCTAssertEqual(
            Set(ProductAnalytics.Event.allCases.map(\.rawValue)),
            [
                "encoding_started", "encoding_completed", "encoding_failed", "encoding_cancelled",
                "ad_gate_shown", "ad_gate_passed", "ad_gate_unavailable"
            ]
        )
        XCTAssertEqual(ProductAnalytics.logsServiceName, "bokki-encoder-ios")
        XCTAssertEqual(ProductAnalytics.host, "https://us.i.posthog.com")
    }

    private func withAnalyticsSink(_ sink: ProductAnalyticsSink, _ body: () throws -> Void) rethrows {
        let previous = ProductAnalytics.sink
        ProductAnalytics.sink = sink
        defer { ProductAnalytics.sink = previous }
        try body()
    }
}

private final class RecordingAnalyticsSink: ProductAnalyticsSink {
    struct Event { var name: String; var properties: [String: Any] }
    struct Log { var level: ProductAnalytics.LogLevel; var body: String; var attributes: [String: Any] }

    var events: [Event] = []
    var logs: [Log] = []
    var sharingChanges: [Bool] = []

    func start(projectToken: String, isSharingEnabled: Bool, verbose: Bool) {}
    func flush() {}
    func setSharingEnabled(_ isEnabled: Bool) { sharingChanges.append(isEnabled) }
    func capture(_ event: String, properties: [String: Any]) {
        events.append(Event(name: event, properties: properties))
    }
    func log(_ level: ProductAnalytics.LogLevel, _ body: String, attributes: [String: Any]) {
        logs.append(Log(level: level, body: body, attributes: attributes))
    }
}
