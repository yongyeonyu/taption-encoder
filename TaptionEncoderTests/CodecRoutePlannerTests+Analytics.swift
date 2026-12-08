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
        let errorEvent = try XCTUnwrap(recorder.events.first { $0.name == "error" })
        XCTAssertEqual(errorEvent.properties["error_domain"] as? String, "TaptionTest")
        XCTAssertEqual(errorEvent.properties["feature"] as? String, "encode")

        let everything = "\(recorder.logs.map(\.body))\(recorder.logs.map(\.attributes))"
        XCTAssertFalse(everything.contains("Secret"))
        XCTAssertFalse(everything.contains("/var/mobile"))
    }

    func testErrorReportingTargetsTheEncoderLogsService() {
        XCTAssertEqual(ProductAnalytics.logsServiceName, "bokki-encoder-ios")
        XCTAssertEqual(ProductAnalytics.host, "https://us.i.posthog.com")
    }

    // MARK: Usage events (owner decision 2026-12-08, PHG1208A01)

    func testOnlyTheClosedListOfUsageEventsIsAllowed() {
        for name in ["app_open", "screen_view", "feature_used", "perf", "error"] {
            XCTAssertTrue(ProductAnalytics.allowsEvent(name), name)
        }
        for name in ["$screen", "$autocapture", "$pageview", "Application Opened", "$exception", "purchase"] {
            XCTAssertFalse(ProductAnalytics.allowsEvent(name), name)
        }
    }

    func testUsageEventsCarryTheCommonSchemaAndPassTheRedactor() throws {
        let recorder = RecordingAnalyticsSink()
        try withAnalyticsSink(recorder) {
            ProductAnalytics.featureUsed("save", "photos", attributes: [
                "size_bucket": "<100MB",
                "fileName": "Secret Family Trip.mov",
                "note": "saved /var/mobile/Media/DCIM/Secret.mov"
            ])
        }
        let event = try XCTUnwrap(recorder.events.first)
        XCTAssertEqual(event.name, "feature_used")
        XCTAssertEqual(event.properties["app"] as? String, "bokki-encoder")
        XCTAssertEqual(event.properties["schema"] as? Int, 1)
        XCTAssertEqual(event.properties["$process_person_profile"] as? Bool, false)
        for key in ["app_version", "build", "build_channel", "locale"] {
            XCTAssertNotNil(event.properties[key], key)
        }
        XCTAssertEqual(event.properties["feature"] as? String, "save")
        XCTAssertEqual(event.properties["action"] as? String, "photos")
        XCTAssertEqual(event.properties["result"] as? String, "ok")
        XCTAssertEqual(event.properties["size_bucket"] as? String, "<100MB")
        XCTAssertNil(event.properties["fileName"])
        XCTAssertFalse("\(event.properties)".contains("Secret"))
        for key in ["feature", "action", "result", "screen", "from_screen", "stay_ms", "launch_ms", "is_first_open",
                    "entry", "operation", "duration_ms", "size_bucket", "duration_bucket", "resolution_bucket",
                    "codec", "mode", "route", "error_code", "app", "schema", "app_version", "build",
                    "build_channel", "locale", "$process_person_profile"] {
            XCTAssertFalse(DiagnosticsRedactor.isBlockedKey(key), key)
        }
    }

    func testPurchaseEventsStayOnTheLogChannel() throws {
        let recorder = RecordingAnalyticsSink()
        try withAnalyticsSink(recorder) {
            ProductAnalytics.purchaseEvent("started", attributes: ["pack_tier": "small"])
        }
        XCTAssertEqual(recorder.logs.map(\.body), ["purchase: started"])
        XCTAssertTrue(recorder.events.isEmpty)
    }

    func testTheSDKIsNotStartedUnderXCTest() {
        let recorder = RecordingAnalyticsSink()
        withAnalyticsSink(recorder) {
            ProductAnalytics.start()
        }
        XCTAssertFalse(recorder.started)
    }

    func testScreenViewsSayWhereTheyCameFromAndHowLongThatScreenWasShown() throws {
        let recorder = RecordingAnalyticsSink()
        let start = Date(timeIntervalSince1970: 1_000)
        // Another test may have left a screen behind; start from a known one.
        ProductAnalytics.screenAppeared(.settings, now: start.addingTimeInterval(-1))
        try withAnalyticsSink(recorder) {
            ProductAnalytics.screenAppeared(.home, now: start)
            ProductAnalytics.screenAppeared(.store, now: start.addingTimeInterval(2.5))
            ProductAnalytics.screenAppeared(.store, now: start.addingTimeInterval(3))
            ProductAnalytics.screenAppeared(.home, now: start.addingTimeInterval(4))
        }
        let views = recorder.events.filter { $0.name == "screen_view" }
        XCTAssertEqual(views.count, 3)
        let store = try XCTUnwrap(views.first { $0.properties["screen"] as? String == "store" })
        XCTAssertEqual(store.properties["from_screen"] as? String, "home")
        XCTAssertEqual(store.properties["stay_ms"] as? Int, 2500)
        XCTAssertEqual(views.last?.properties["from_screen"] as? String, "store")
    }

    func testFeatureEventsOverTheMinuteLimitAreDropped() {
        let limiter = EventRateLimiter(limit: 3, window: 60)
        let start = Date(timeIntervalSince1970: 0)
        XCTAssertEqual((0..<5).map { limiter.admits(at: start.addingTimeInterval(Double($0))) },
                       [true, true, true, false, false])
        XCTAssertTrue(limiter.admits(at: start.addingTimeInterval(61)))
    }

    func testAnEncodeReportsItsFinishAndDurationWithoutFileNames() throws {
        let plan = TaptionEncodingPlan(
            input: TaptionEncodingInput(kind: .singleAsset),
            codecRoute: TaptionCodecRoute(sourceCodec: .av1, outputCodec: .hevc),
            codecExecutionKind: .software,
            sourcePreservationRequirements: TaptionSourcePreservationRequirements(
                displaySize: TaptionPixelSize(width: 1920, height: 1080),
                duration: 42
            ),
            sourceURL: URL(fileURLWithPath: "/var/mobile/Documents/Secret Family Trip.mov")
        )
        let recorder = RecordingAnalyticsSink()
        try withAnalyticsSink(recorder) {
            EncodingAnalyticsContext(plan: plan).finished(elapsed: 3.21)
        }
        XCTAssertEqual(recorder.events.map(\.name), ["feature_used", "perf"])
        let perf = try XCTUnwrap(recorder.events.last)
        XCTAssertEqual(perf.properties["operation"] as? String, "encode")
        XCTAssertEqual(perf.properties["duration_ms"] as? Int, 3210)
        XCTAssertEqual(perf.properties["duration_bucket"] as? String, "~1m")
        XCTAssertEqual(perf.properties["resolution_bucket"] as? String, "1080p")
        XCTAssertEqual(perf.properties["route"] as? String, "sw")
        XCTAssertFalse("\(recorder.events.map(\.properties))".contains("Secret"))
        XCTAssertEqual(ProductAnalytics.durationBucket(10), "~10s")
        XCTAssertEqual(ProductAnalytics.durationBucket(901), "15m+")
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

    struct Event { var name: String; var properties: [String: Any] }

    var logs: [Log] = []
    var events: [Event] = []
    var started = false

    func start(projectToken: String, verbose: Bool) {
        started = true
    }
    func capture(_ event: String, _ properties: [String: Any]) {
        events.append(Event(name: event, properties: properties))
    }
    func flush() {}
    func log(_ level: ProductAnalytics.LogLevel, _ body: String, attributes: [String: Any]) {
        logs.append(Log(level: level, body: body, attributes: attributes))
    }
}
