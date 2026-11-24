import XCTest
@testable import Taption_Encoder

/// Analytics must never carry a file name, a path or personal data, whatever the call site passes.
extension CodecRoutePlannerTests {
    func testDiagnosticsRedactorMasksPathsURLsEmailsAndVideoFileNames() {
        let text = "Could not open /private/var/mobile/Containers/Data/Vacation 2026.mov at file:///var/mobile/x.mp4 for me@example.com (Wedding.MOV)"
        let redacted = DiagnosticsRedactor.redact(text)

        XCTAssertTrue(DiagnosticsRedactor.allPatternsCompile)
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

    /// Only problems leave the device: warn, error and fatal. Info is kept for the debug test log.
    func testOnlyWarningsAndErrorsAreSentInProduction() {
        for level in [ProductAnalytics.LogLevel.trace, .debug, .info] {
            XCTAssertFalse(ProductAnalytics.shouldSendLog(level, environment: "production"))
        }
        for level in [ProductAnalytics.LogLevel.trace, .debug] {
            XCTAssertFalse(ProductAnalytics.shouldSendLog(level, environment: "debug"))
        }
        XCTAssertTrue(ProductAnalytics.shouldSendLog(.info, environment: "debug"))
        for level in [ProductAnalytics.LogLevel.warn, .error, .fatal] {
            XCTAssertTrue(ProductAnalytics.shouldSendLog(level, environment: "production"))
        }
    }

    /// The purchase flow is the one usage signal. It rides the log channel and must keep its attributes.
    func testPurchaseEventsReachPostHogWithoutPersonalData() throws {
        XCTAssertTrue(ProductAnalytics.isPurchaseEvent("purchase: finished"))
        XCTAssertFalse(ProductAnalytics.isPurchaseEvent("encoding failed"))
        let recorder = RecordingAnalyticsSink()
        try withAnalyticsSink(recorder) {
            ProductAnalytics.purchaseEvent("finished", attributes: [
                "pack_tier": StoreProduct.stars30.analyticsPackTier,
                "outcome": "stars_granted",
                "unlimited_cached": false,
                "user_email": "owner@example.com"
            ])
        }
        let log = try XCTUnwrap(recorder.logs.first)
        XCTAssertEqual(log.body, "purchase: finished")
        XCTAssertEqual(log.attributes["pack_tier"] as? String, "small")
        XCTAssertNil(log.attributes["product"])
        XCTAssertEqual(log.attributes["outcome"] as? String, "stars_granted")
        XCTAssertEqual(log.attributes["unlimited_cached"] as? Bool, false)
        XCTAssertNil(log.attributes["user_email"])
    }

    func testPackTiersNeverContainTheProductId() {
        for product in StoreProduct.allCases {
            XCTAssertFalse(product.analyticsPackTier.contains("stars"))
            XCTAssertFalse(product.analyticsPackTier.contains("com.taption"))
        }
    }

    func testPurchaseEventKeysAreNotBlockedByTheRedactor() {
        for key in ["pack_tier", "outcome", "products_loaded", "unlimited_cached", "store_owned",
                    "cached_before", "cached_after", "applied", "revoked", "unlimited_owned"] {
            XCTAssertFalse(DiagnosticsRedactor.isBlockedKey(key), key)
        }
    }

    func testPostHogTokenIsMissingWhenEmptyOrUnexpanded() {
        XCTAssertNil(AppConfiguration.postHogProjectToken(from: nil))
        XCTAssertNil(AppConfiguration.postHogProjectToken(from: ""))
        XCTAssertNil(AppConfiguration.postHogProjectToken(from: "  "))
        XCTAssertNil(AppConfiguration.postHogProjectToken(from: "$(POSTHOG_API_KEY)"))
        XCTAssertEqual(AppConfiguration.postHogProjectToken(from: " phc_test "), "phc_test")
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
            EncodingAnalyticsContext(plan: plan).failed(error, elapsed: 1.26)
        }

        XCTAssertEqual(recorder.logs.count, 1)
        let log = try XCTUnwrap(recorder.logs.first)
        XCTAssertEqual(log.level, .error)
        XCTAssertEqual(log.body, "encoding failed")
        XCTAssertEqual(log.attributes["codec"] as? String, "av1->hevc")
        XCTAssertEqual(log.attributes["source_codec"] as? String, "av1")
        XCTAssertEqual(log.attributes["route"] as? String, "hw")
        XCTAssertEqual(log.attributes["resolution_bucket"] as? String, "2160p")
        XCTAssertEqual(log.attributes["error_domain"] as? String, "TaptionTest")
        XCTAssertEqual(log.attributes["error_code"] as? Int, 42)
        XCTAssertEqual(log.attributes["duration_seconds"] as? Double, 1.3)

        let everything = "\(recorder.logs.map(\.body))\(recorder.logs.map(\.attributes))"
        XCTAssertFalse(everything.contains("Secret"))
        XCTAssertFalse(everything.contains("/var/mobile"))
    }

    func testErrorReportingTargetsTheEncoderLogsService() {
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
    struct Log { var level: ProductAnalytics.LogLevel; var body: String; var attributes: [String: Any] }

    var logs: [Log] = []

    func start(projectToken: String, verbose: Bool) {}
    func flush() {}
    func log(_ level: ProductAnalytics.LogLevel, _ body: String, attributes: [String: Any]) {
        logs.append(Log(level: level, body: body, attributes: attributes))
    }
}
