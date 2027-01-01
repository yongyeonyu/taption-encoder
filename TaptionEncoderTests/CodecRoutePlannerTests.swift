import AVFoundation
import AudioToolbox
import CoreImage
import CoreMedia
import SwiftUI
import SwiftVLC
import UIKit
import XCTest
@testable import Taption_Encoder

internal final class RecordingSourcePreservingOutputVerifier: SourcePreservingOutputVerifying {
    struct Call: Equatable {
        var planID: UUID
        var outputURL: URL
    }

    private(set) var calls: [Call] = []
    var result: Result<TaptionSourcePreservingOutputVerificationReport, Error>

    init(result: Result<TaptionSourcePreservingOutputVerificationReport, Error> = .success(
        TaptionSourcePreservingOutputVerificationReport(
            failures: [],
            warnings: [],
            metadata: ["sourcePreservingOutput": "test-verified"]
        )
    )) {
        self.result = result
    }

    func verify(
        plan: TaptionEncodingPlan,
        outputURL: URL
    ) async throws -> TaptionSourcePreservingOutputVerificationReport {
        calls.append(Call(planID: plan.id, outputURL: outputURL))
        return try result.get()
    }
}

enum TaptionEncoderTestSuiteFilter {
    static func filtering(
        _ suite: XCTestSuite,
        excluding methodNames: Set<String>
    ) -> XCTestSuite {
        guard !methodNames.isEmpty else {
            return suite
        }

        let filteredSuite = XCTestSuite(name: suite.name)
        for test in suite.tests where !methodNames.contains(where: test.name.contains) {
            filteredSuite.addTest(test)
        }
        return filteredSuite
    }
}

// Opt-in switches for the proof suites that need material a checkout does not have.
//
// `xcodebuild test` does not reliably forward the shell environment to the test
// host, so an environment variable alone is not something a script can turn on.
// A flag file is, which is why the local real-sample proofs already accept one.
// Both switches now work the same way: env var first, flag file second.
enum TaptionOptInProofs {
    static let retiredProofsFlagPath = "/tmp/taption_run_retired_proof_tests"
    static let localRealSamplesFlagPath = "/tmp/taption_run_local_real_sample_tests"

    static func isEnabled(
        environmentVariable: String,
        flagPath: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if environment[environmentVariable] == "1" {
            return true
        }
        return FileManager.default.fileExists(atPath: flagPath)
    }
}

//  The test methods themselves live in the CodecRoutePlannerTests+*.swift
//  files, split out of this file for size only. This part keeps the class
//  declaration, the shared helpers and the defaultTestSuite exclusion lists.
final class CodecRoutePlannerTests: XCTestCase {
    /// These tests drive the player straight after a video is added. The app no longer opens it
    /// on its own (playback waits for the play button), so the old behaviour is switched on here.
    /// `testAddingAVideoDoesNotStartPlayback` checks the real default.
    override func setUp() {
        super.setUp()
        HomeViewModel.presentsPreviewAfterAddingForTesting = true
    }

    override func tearDown() {
        HomeViewModel.presentsPreviewAfterAddingForTesting = false
        super.tearDown()
    }

    override class var defaultTestSuite: XCTestSuite {
        var excludedMethodNames: Set<String> = []
        let environment = ProcessInfo.processInfo.environment

        if !TaptionOptInProofs.isEnabled(
            environmentVariable: "TAPTION_RUN_RETIRED_PROOF_TESTS",
            flagPath: TaptionOptInProofs.retiredProofsFlagPath,
            environment: environment
        ) {
            excludedMethodNames.formUnion(retiredSourceOnlyProofTestNames)
        }
        if !TaptionOptInProofs.isEnabled(
            environmentVariable: "TAPTION_RUN_LOCAL_REAL_SAMPLE_TESTS",
            flagPath: TaptionOptInProofs.localRealSamplesFlagPath,
            environment: environment
        ) {
            excludedMethodNames.formUnion(localRealSampleProofTestNames)
        }
#if !targetEnvironment(simulator)
        excludedMethodNames.formUnion(hostCheckoutContractTestNames)
#endif

        return TaptionEncoderTestSuiteFilter.filtering(
            super.defaultTestSuite,
            excluding: excludedMethodNames
        )
    }

    internal static let retiredSourceOnlyProofTestNames: Set<String> = [
        "testBundledAMRWBH263SampleEncodesHEVCMOVWithALACAudio",
        "testBundledAMRWBH263SampleEncodesHEVCMOVWithPCMAudio",
        "testBundledAvailableNowSamplesAreReadyOnSoftwareOnlyProfile",
        "testBundledAvailableNowSamplesGenerateQueueThumbnails",
        "testBundledAvailableNowSamplesInspectToExpectedLaunchCodecs",
        "testBundledCodecBenchmarkScriptCoversPlaybackEncodingAndProfiles",
        "testBundledFlashVideoMP3SampleEncodesHEVCMOVWithALACAudio",
        "testBundledFlashVideoMP3SampleEncodesHEVCMOVWithPCMAudio",
        "testBundledH264AC3SampleEncodesHEVCMOVWithALACAudioOnSoftwarePath",
        "testBundledH264AC3SampleEncodesHEVCMOVWithPCMAudioOnSoftwarePath",
        "testBundledH264EAC3SampleEncodesHEVCMOVWithALACAudioOnSoftwarePath",
        "testBundledH264EAC3SampleEncodesHEVCMOVWithPCMAudioOnSoftwarePath",
        "testBundledProResSampleKeepsHardwareGate",
        "testBundledQuickTimeVideoAACSampleEncodesHEVCMOVWithALACAudio",
        "testBundledQuickTimeVideoAACSampleEncodesHEVCMOVWithPCMAudio",
        "testBundledSampleSourceNoticeRejectsGeneratedOnlyFixtures",
        "testBundledSampleThumbnailResourcesCoverSeededVideos",
        "testBundledTestVideosMatchCurrentLaunchVideoSupport",
        "testBundledTheoraOpusSampleEncodesHEVCMOVWithALACAudio",
        "testBundledTheoraOpusSampleEncodesHEVCMOVWithPCMAudio",
        "testBundledTheoraVorbisSampleEncodesHEVCMOVWithALACAudio",
        "testBundledTheoraVorbisSampleEncodesHEVCMOVWithPCMAudio",
        "testExternalPlayerRegistrationVerifierCoversInstalledDocumentOwnership",
        "testExternalVideoPlayerFlowVerifierCoversRealOpenURLPath",
        "testNextIntermediateBundledSamplesEncodeToHEVCMP4",
        "testNextLegacyBundledSamplesEncodeToHEVCMP4",
        "testPictureInPictureProbeVerifierCoversSimulatorAndDeviceLaunches",
        "testPreviewRegressionSamplesProduceVisibleVideoSnapshots",
        "testQueuePreviewVideoViewProducesVideoOutputForFirstBundledSample",
        "testRealDeviceBundledAMRWBH263SampleEncodesHEVCWithAACAudio",
        "testRealDeviceBundledTheoraOpusSampleEncodesHEVCWithAACAudio",
        "testRealVideoAndRoQBundledSamplesEncodeToHEVCMP4",
        "testRepresentativeBundledAvailableNowSamplesEncodeToHEVCMP4",
        "testScreenAndArchiveBundledSamplesEncodeToHEVCMP4"
    ]

    internal static let localRealSampleProofTestNames: Set<String> = [
        "testLocalJPEGAndJPEGXLVideosEncodeToHEVCMP4AndMOV",
        "testLocalProResPerformanceSampleMeasuresBalancedAndMaxPerformance",
        "testLocalRealAMRNBH263SampleEncodesHEVCWithAACAudio",
        "testLocalRealAMRWBH263SampleEncodesHEVCWithAACAudio",
        "testLocalRealQuickTimeRPZASampleEncodesWithLegacyFrameHoldDuration",
        "testLocalRealVC1RawSampleUsesBundledFFmpegDecodeBridgeRoute",
        "testLocalRealVC1WrappedPCMSamplePreservesAudioInMP4AndMOV",
        "testLocalRealVP8WebMSampleCanEncodeHEVCWithAACAudio",
        "testLocalRealVP8WebMSampleCanPrepareHEVCJob",
        "testLocalRealXHEAACSampleEncodesHEVCWithNativeAACAudio",
        "testLocalRealY41PSampleUsesBundledFFmpegDecodeBridgeRoute",
        "testLocalRemainingCodecSamplesEncodeToHEVCMP4AndMOV"
    ]

    internal static let hostCheckoutContractTestNames: Set<String> = [
        "testAdMobNativeAndPlacementSurfacesAreWiredWithoutPrivacyMenu",
        "testAppNeverReadsTheExportStateSequence",
        "testBatterySettingsSheetContainsEncodingOptimizationSlider",
        "testDebugLiveActivityProbeCanStartForLockScreenVerification",
        "testEncodingLiveActivityLockScreenSmallFamilyUsesCondensedLayout",
        "testEncodingProgressViewDisplaysResourceUsageWidgetDuringEncodingOnly",
        "testExternalVideoOpenSuppressesAppOpenAdsBeforePreviewRouting",
        "testFFmpegBridgeRebuildRecipeKeepsNarrowDecodeAndHEVCOutputPolicy",
        "testFileAndFolderButtonsUseSystemPickersWithFolderSelection",
        "testHelpOpenSourceSectionShowsShippedComponentsWithoutInternalPlanning",
        "testHelpSheetIntegratesVersionDeviceInfoAndOpenSourceNotices",
        "testHomeHeaderDoesNotDisplayAppName",
        "testHomeLayoutMetricsDoesNotReserveMiddleNativeAdSlot",
        "testHomeViewModelStartsAndStopsResourceMonitoringAroundEncoding",
        "testImportableVideoTypesMatchCurrentLaunchInputContainers",
        "testLibVLCComplianceInventoryPinsExactSourceInputsAndBlocksPublicRelease",
        "testOpenSourceNoticesMatchResolvedThirdPartyPackagePins",
        "testOutputSummaryKeepsCodecLabelsSmall",
        "testProtectedAppFlowsSuppressFullScreenAdsUntilTheyClose",
        "testQueueCardGestureControlsAreWiredForSelectionDeleteAndDrag",
        "testQueuePreviewCanMinimizeIntoBannerOnlyFloatingPlayer",
        "testQueuePreviewPlayerUsesPictureInPictureSurfaceAndBannerOnlyAds",
        "testQuickLookThumbnailExtensionCoversDocumentBrowserVideoTypes",
        "testReleaseConfigurationAndDistributionGateKeepBinaryHardening",
        "testStarBadgeRunsRewardedAdFlowWithoutPurchaseSheet",
        "testTaptionThemeUsesBlueGreenSlateAndIcePalette"
    ]
}

internal actor RecordingPhotoVideoLoader: PhotoVideoLoading {
    internal var loaded: [String] = []
    internal let unavailable: Set<String>
    internal let delayed: Set<String>
    init(unavailable: Set<String> = [], delayed: Set<String> = []) { self.unavailable = unavailable; self.delayed = delayed }
    func loadedIDs() -> [String] { loaded }
    func loadVideo(_ video: PhotoLibraryVideo, to destination: URL) async throws {
        if FileManager.default.fileExists(atPath: destination.path) { return }
        loaded.append(video.id)
        if delayed.contains(video.id) { try await Task.sleep(for: .milliseconds(100)) }
        if unavailable.contains(video.id) { throw PhotoLibraryVideoError.unavailable }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("source".utf8).write(to: destination)
    }
}

/// Renders the home screen at the exact App Store screenshot sizes for iPhone Duo.
///
/// Xcode 27.0 ships no Duo device type, so `simctl io screenshot` cannot produce these images on
/// this machine. This renders the same views at the same point sizes instead, which is the closest
/// honest substitute: the pixels come from the real `HomeView`, not from a mock.
///
/// It stays inert unless a marker file exists, so ordinary runs and CI skip it.
@MainActor
final class DuoAppStoreScreenshotTests: XCTestCase {
    /// Point sizes are the required pixel sizes divided by 3.
    /// Outer 1398 x 2034, inner 2007 x 2853 — both from Apple's screenshot specification table.
    internal let cases: [(name: String, points: CGSize, pixels: CGSize)] = [
        ("outer", CGSize(width: 466, height: 678), CGSize(width: 1398, height: 2034)),
        ("inner", CGSize(width: 669, height: 951), CGSize(width: 2007, height: 2853)),
    ]

    func testRenderDuoScreenshotsWhenRequested() throws {
        let marker = URL(fileURLWithPath: "/tmp/taption-render-duo")
        guard FileManager.default.fileExists(atPath: marker.path) else {
            throw XCTSkip("Create /tmp/taption-render-duo to render the Duo screenshots.")
        }

        let output = URL(fileURLWithPath: "/tmp/taption-duo-shots")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        for item in cases {
            let frame = CGRect(origin: .zero, size: item.points)
            let window = UIWindow(frame: frame)
            let host = UIHostingController(rootView: HomeView())
            host.view.frame = frame
            window.rootViewController = host
            window.makeKeyAndVisible()
            window.layoutIfNeeded()

            // SwiftUI lays out on the next run-loop turn, and the banner/queue settle after that.
            RunLoop.current.run(until: Date().addingTimeInterval(1.5))

            // A first launch raises the folder-access alert, which composites as a stray overlay in
            // an offscreen render (UIKit presents it in its own window). Screenshots must show the
            // screen, not a prompt about a folder that only exists on a real device.
            for _ in 0..<3 where host.presentedViewController != nil {
                host.dismiss(animated: false)
                RunLoop.current.run(until: Date().addingTimeInterval(0.4))
            }

            window.layoutIfNeeded()

            let format = UIGraphicsImageRendererFormat()
            format.scale = 3
            format.opaque = true
            let renderer = UIGraphicsImageRenderer(size: item.points, format: format)
            let image = renderer.image { context in
                window.layer.render(in: context.cgContext)
            }

            let data = try XCTUnwrap(image.pngData(), "PNG encoding failed for \(item.name)")
            XCTAssertEqual(image.size.width * image.scale, item.pixels.width)
            XCTAssertEqual(image.size.height * image.scale, item.pixels.height)

            let file = output.appendingPathComponent("duo-\(item.name)-\(Int(item.pixels.width))x\(Int(item.pixels.height)).png")
            try data.write(to: file)
            print("rendered \(file.path) \(Int(item.pixels.width))x\(Int(item.pixels.height))")
        }
    }
}

/// Renders Home at the window sizes a resizable scene goes through: a full iPad screen, Split View thirds
/// and halves, Slide Over and Mac windows. A layout that only works at full screen shows up here. Screens
/// that load asynchronously (the store's price list, the cut editor's clip) stay on their spinner in an
/// offscreen window, so they are checked in the running app instead.
///
/// Marker-gated like the renders around it: create `/tmp/taption-render-sizes` on a simulator. The PNGs go
/// to `/tmp/taption-size-shots`, at 2x.
@MainActor
final class ResizableWindowRenderTests: XCTestCase {
    /// iPad sizes are a 13-inch iPad (1032 × 1376 pt); the Mac ones are common window sizes.
    private let homeSizes: [(name: String, points: CGSize)] = [
        ("pad-portrait", CGSize(width: 1032, height: 1376)),
        ("pad-landscape", CGSize(width: 1376, height: 1032)),
        ("split-third", CGSize(width: 375, height: 1032)),
        ("split-half-portrait", CGSize(width: 512, height: 1376)),
        ("split-half-landscape", CGSize(width: 683, height: 1032)),
        ("split-two-thirds", CGSize(width: 995, height: 1032)),
        ("slide-over", CGSize(width: 320, height: 960)),
        ("mac-small", CGSize(width: 640, height: 520)),
        ("mac-wide", CGSize(width: 1440, height: 900)),
    ]

    func testAdaptiveEncoderWorkspace() {
        for width in [466, 626, 669, 834, 1024, 1194] {
            let metrics = HomeLayoutMetrics(size: CGSize(width: CGFloat(width), height: 890))
            XCTAssertTrue(metrics.usesWorkspace)
            XCTAssertEqual(metrics.usesInlineSources, width >= 626)
            XCTAssertEqual(metrics.inspectorWidth != nil, width >= 834)
            if let width = metrics.inspectorWidth {
                XCTAssertGreaterThanOrEqual(metrics.workspaceWidth - width - 33, 420)
            }
        }
        let cover = HomeLayoutMetrics(
            size: CGSize(width: 382, height: 678),
            safeAreaInsets: EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 84)
        )
        XCTAssertTrue(cover.usesWorkspace)
        XCTAssertLessThanOrEqual(cover.canvasWidth, 382)
        XCTAssertNil(cover.inspectorWidth)
        let insetInner = HomeLayoutMetrics(size: CGSize(width: 890, height: 532))
        XCTAssertNotNil(insetInner.inspectorWidth)
        XCTAssertFalse(HomeLayoutMetrics(size: CGSize(width: 440, height: 956)).usesWorkspace)
    }

    #if DEBUG
    private func renderLoadedWorkspace(at directory: URL) throws {
        let model = HomeViewModel(environment: .phase0)
        let urls = ["Seoul.mp4", "Evening.mp4", "River.mp4", "Garden.mp4"].map {
            directory.deletingLastPathComponent().appendingPathComponent($0)
        }
        model.startFilesFlow(urls: urls)
        let deadline = Date().addingTimeInterval(90)
        while (model.fileCardSnapshots.count != urls.count || model.state.isBusy) && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        XCTAssertFalse(model.state.isBusy)
        XCTAssertEqual(model.fileCardSnapshots.count, urls.count)
        // The first appearance starts wallet refresh and async thumbnail loading.
        // Mount once before sampling either scheme so both see the same queue.
        let warmup = UIHostingController(rootView: HomeView(previewModel: model, showingOutput: false))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 834, height: 1194))
        window.rootViewController = warmup
        window.makeKeyAndVisible()
        RunLoop.current.run(until: Date().addingTimeInterval(12))
        window.isHidden = true
        let enlarged = ProcessInfo.processInfo.environment["ENCODER_MAX_TYPE"] == "1"
        let sizes = [("pad", 834, 1194), ("wide", 1194, 834),
                     ("inner", 669, 951), ("open", 951, 669),
                     ("folded", 466, 678), ("short", 890, 532)]
        for (name, width, height) in sizes {
            let size = CGSize(width: CGFloat(width), height: CGFloat(height))
            for output in [false, true] {
                for scheme in [ColorScheme.light, .dark] {
                    let suffix = output ? "settings" : "queue"
                    let mode = scheme == .light ? "light" : "dark"
                    let view = HomeView(previewModel: model, showingOutput: output)
                        .environment(\.dynamicTypeSize, enlarged ? .accessibility5 : .large)
                        .environment(\.colorScheme, scheme)
                        .frame(width: size.width, height: size.height)
                        .ignoresSafeArea()
                    try render(AnyView(view), named: "\(name)-\(suffix)-\(mode)", size: size,
                               into: directory, style: scheme == .dark ? .dark : .light)
                }
            }
        }
    }
    #endif

    func testEmptyQueueAtMaximumTypeExpandsBeyondPhonePanelMinimum() {
        func height(at size: DynamicTypeSize) -> CGFloat {
            let panel = LoadedFilesPanelView(
                files: [], contentScale: 1, panelHeight: 90,
                onSelect: { _ in }, onPlay: { _ in }, onToggleSelection: { _ in },
                onDelete: { _ in }, onMove: { _, _ in }, onMoveEnded: {}
            )
            .environment(\.locale, Locale(identifier: "ko"))
            .environment(\.dynamicTypeSize, size)
            .fixedSize(horizontal: false, vertical: true)
            return UIHostingController(rootView: panel).sizeThatFits(in: CGSize(width: 330, height: 800)).height
        }

        XCTAssertGreaterThanOrEqual(height(at: .large), 90)
        XCTAssertGreaterThan(height(at: .accessibility5), height(at: .large))
    }

    func testRenderHomeAtResizableWindowSizesWhenRequested() throws {
        if let path = ProcessInfo.processInfo.environment["ENCODER_WORKSPACE_SHOTS"] {
            let output = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            #if DEBUG
            if ProcessInfo.processInfo.environment["ENCODER_LOADED_PREVIEW"] == "1" {
                return try renderLoadedWorkspace(at: output)
            }
            #endif
            for (name, width, height) in [("pad", 834, 1194), ("wide", 1194, 834),
                                         ("cover", 466, 678), ("inner", 626, 890),
                                         ("open", 890, 626), ("ax", 834, 1194), ("phoneMax", 375, 812)] {
                let size = CGSize(width: CGFloat(width), height: CGFloat(height))
                let view = HomeView()
                    .environment(\.dynamicTypeSize, name == "phoneMax" ? .accessibility5 : (name == "ax" ? .accessibility3 : .large))
                    .frame(width: size.width, height: size.height)
                    .ignoresSafeArea()
                try render(AnyView(view), named: name, size: size, into: output)
            }
            return
        }
        let output = try outputFolder()
        for item in homeSizes {
            try render(AnyView(HomeView()), named: "home-\(item.name)", size: item.points, into: output)
        }
    }

    private func outputFolder() throws -> URL {
        guard FileManager.default.fileExists(atPath: "/tmp/taption-render-sizes") else {
            throw XCTSkip("Create /tmp/taption-render-sizes to render at resizable window sizes.")
        }
        let output = URL(fileURLWithPath: "/tmp/taption-size-shots", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        return output
    }

    private func render(
        _ view: AnyView,
        named name: String,
        size: CGSize,
        into output: URL,
        style: UIUserInterfaceStyle = .unspecified
    ) throws {
        let frame = CGRect(origin: .zero, size: size)
        let window = UIWindow(frame: frame)
        window.overrideUserInterfaceStyle = style
        let host = UIHostingController(rootView: view)
        host.view.frame = frame
        window.rootViewController = host
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(ProcessInfo.processInfo.environment["ENCODER_WORKSPACE_SHOTS"] == nil ? 1.5 : 6))
        for _ in 0..<3 where style == .unspecified && host.presentedViewController != nil {
            host.dismiss(animated: false)
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        }
        window.layoutIfNeeded()
        if style != .unspecified {
            XCTAssertEqual(host.presentedViewController != nil, name.contains("-settings-"), name)
        }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            window.layer.render(in: context.cgContext)
        }
        let file = output.appendingPathComponent("\(name)-\(Int(size.width))x\(Int(size.height)).png")
        try XCTUnwrap(image.pngData(), name).write(to: file)
        window.isHidden = true
    }
}

/// Renders the surfaces a colour change actually reaches, at iPhone 11 size (414 × 896 pt).
///
/// Why it exists: the Duo render above covers `HomeView` only, so the file rows, folder tiles and
/// the import browser had no visual evidence for a design-token change. This hosts the real views
/// with fixtures — no device capture, no ad, no folder-access sheet — and writes PNGs into the app
/// container, which `devicectl device copy from` can pull off a phone.
///
/// Marker-gated like the Duo render, so ordinary runs and CI skip it. On a simulator create
/// `/tmp/taption-render-phone`; on a device copy a file to `tmp/taption-render-phone` inside the
/// app data container, because `/tmp` there is the sandbox's own tmp.
@MainActor
final class PhoneUIRenderTests: XCTestCase {
    /// iPhone 11: 414 × 896 pt. Rendered at 3× so text stays legible when inspected.
    private let points = CGSize(width: 414, height: 896)

    func testRenderPhoneSurfacesWhenRequested() throws {
        // On a device the app's tmp is `<container>/tmp`, and a literal `/tmp` is not redirected
        // there — so the marker has to be looked up through NSTemporaryDirectory() as well.
        // On a simulator both resolve to paths the host can see.
        let sandboxTmp = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let markerCandidates = [
            sandboxTmp.appendingPathComponent("taption-render-phone"),
            URL(fileURLWithPath: "/tmp/taption-render-phone"),
        ]
        guard markerCandidates.contains(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            throw XCTSkip("Create taption-render-phone in tmp to render the phone surfaces.")
        }

        let output = sandboxTmp.appendingPathComponent("taption-phone-shots", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        try render(
            named: "home",
            view: AnyView(HomeView().background(TaptionTheme.appBackground)),
            into: output
        )
        try render(
            named: "queue",
            view: AnyView(
                LoadedFilesPanelView(
                    files: Self.queueFixtures,
                    contentScale: 1,
                    panelHeight: 86 * CGFloat(Self.queueFixtures.count),
                    onSelect: { _ in },
                    onPlay: { _ in },
                    onToggleSelection: { _ in },
                    onDelete: { _ in },
                    onMove: { _, _ in },
                    onMoveEnded: {}
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(TaptionTheme.appBackground)
            ),
            into: output
        )
    }

    private func render(named name: String, view: AnyView, into output: URL) throws {
        let frame = CGRect(origin: .zero, size: points)
        let window = UIWindow(frame: frame)
        let host = UIHostingController(rootView: view)
        host.view.frame = frame
        window.rootViewController = host
        window.makeKeyAndVisible()
        window.layoutIfNeeded()

        // SwiftUI lays out on the next run-loop turn; the panel settles after that.
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))

        // A first launch raises the folder-access alert in its own window, which would composite
        // into the render as a stray overlay.
        for _ in 0..<3 where host.presentedViewController != nil {
            host.dismiss(animated: false)
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        }
        window.layoutIfNeeded()

        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: points, format: format)
        let image = renderer.image { context in
            window.layer.render(in: context.cgContext)
        }

        let data = try XCTUnwrap(image.pngData(), "PNG encoding failed for \(name)")
        try data.write(to: output.appendingPathComponent("phone-\(name).png"))
    }

    /// One row per state the panel draws: active and selected, idle, star-limited, disabled.
    private static var queueFixtures: [EncodingFileCardSnapshot] {
        [
            EncodingFileCardSnapshot(
                id: "active",
                fileName: "beach-4k.mp4",
                sourceKind: .files,
                videoInfo: nil,
                statusText: "Ready",
                detailText: "3840×2160 · 60 fps · 12.4 s",
                progress: nil,
                isActive: true,
                isSelected: true,
                isEnabled: true,
                isPreviewable: true
            ),
            EncodingFileCardSnapshot(
                id: "idle",
                fileName: "interview-hevc.mov",
                sourceKind: .photos,
                videoInfo: nil,
                statusText: "Ready",
                detailText: nil,
                progress: nil,
                isActive: false,
                isSelected: false,
                isEnabled: true,
                isPreviewable: true
            ),
            EncodingFileCardSnapshot(
                id: "limited",
                fileName: "timelapse.mov",
                sourceKind: .folder,
                videoInfo: nil,
                statusText: "Star limited",
                detailText: nil,
                progress: nil,
                isActive: false,
                isSelected: false,
                isEnabled: false,
                isStarLimited: true,
                isPreviewable: true
            ),
        ]
    }
}
