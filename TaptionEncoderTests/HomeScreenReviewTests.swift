import Combine
import XCTest
@testable import Taption_Encoder

/// Regression tests for the home screen review. They carry their own small helpers so the
/// class can run alone, without the large shared `CodecRoutePlannerTests` suite.
final class HomeScreenReviewTests: XCTestCase {
    // MARK: - Helpers

    private struct ScriptedPurchaseService: PurchaseServing {
        var outcome: PurchaseOutcome

        func loadProducts() async -> [StoreProductInfo] { [] }
        func purchase(_ product: StoreProduct) async throws -> PurchaseOutcome { outcome }
        func restorePurchases() async throws -> Bool { false }
        func startObservingTransactions() async {}
        func refundablePurchases() async -> [RefundablePurchase] { [] }
    }

    /// Waits for a cancel, then fails with an error of its own, the way an export that is torn
    /// down mid-flight can.
    private struct FailsWhenCancelledPhotoLoader: PhotoVideoLoading {
        func loadVideo(_ video: PhotoLibraryVideo, to destination: URL) async throws {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            throw PhotoLibraryVideoError.unavailable
        }
    }

    private func makeAsset(duration: TimeInterval, audioBitrate: Int? = nil) -> TaptionVideoAsset {
        TaptionVideoAsset(
            displayName: "clip.mp4",
            location: TaptionVideoAssetLocation(kind: .file),
            container: .mp4,
            duration: duration,
            videoTrack: TaptionVideoTrackInfo(
                codec: .h264,
                naturalSize: TaptionPixelSize(width: 1920, height: 1080),
                displaySize: TaptionPixelSize(width: 1920, height: 1080),
                nominalFrameRate: TaptionRationalFrameRate(numerator: 30),
                estimatedBitrate: nil,
                color: TaptionColorDescription()
            ),
            audioTracks: [
                TaptionAudioTrackInfo(
                    codec: .aac,
                    channelCount: 2,
                    sampleRate: 48_000,
                    estimatedBitrate: audioBitrate
                )
            ],
            fingerprint: TaptionMediaFingerprint(fileSize: 1_000_000)
        )
    }

    @MainActor
    private func makeEnvironment(rewardedAdProvider: RewardedAdProviding = FakeRewardedAdProvider()) -> AppEnvironment {
        let configuration = AppConfiguration()
        let starWalletStore = FakeStarWalletStore()
        return AppEnvironment(
            configuration: configuration,
            featureFlags: .phase0,
            mediaInspector: FakeMediaInspector(),
            encoderService: FakeEncoderService(),
            storageChecker: FakeStorageChecker(),
            sourceOpener: FakeSourceOpener(),
            outputResolver: DefaultOutputResolver(
                namingPolicy: TaptionOutputNamingPolicy(suffix: configuration.outputSuffix)
            ),
            pendingSaveStore: FakePendingSaveStore(),
            adGate: FakeAdGate(),
            bannerAdProvider: FakeBannerAdProvider(),
            nativeAdProvider: FakeNativeAdProvider(),
            rewardedAdProvider: rewardedAdProvider,
            starWalletStore: starWalletStore,
            starEarningService: DefaultStarEarningService(
                walletStore: starWalletStore,
                rewardedAdProvider: rewardedAdProvider
            ),
            sessionEndAdProvider: FakeSessionEndAdProvider(),
            backgroundCoordinator: FakeBackgroundEncodingCoordinator(),
            projectDocumentStore: FakeProjectFileStore()
        )
    }

    private func sourceText(_ relativePath: String) throws -> String {
        let rootURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: rootURL.appendingPathComponent(relativePath), encoding: .utf8)
    }

    // MARK: - Store

    @MainActor
    func testFirstPurchaseBonusIsNoLongerAdvertisedAfterAPackIsBought() async {
        let model = StoreViewModel(
            service: ScriptedPurchaseService(outcome: .starsGranted(20)),
            isFirstStarPurchase: true
        )
        XCTAssertTrue(model.isFirstStarPurchase)

        await model.buy(.stars30)

        XCTAssertFalse(model.isFirstStarPurchase, "The open sheet must stop promising a bonus already paid out")
    }

    @MainActor
    func testFirstPurchaseBonusStaysWhenThePurchaseIsCancelled() async {
        let model = StoreViewModel(
            service: ScriptedPurchaseService(outcome: .cancelled),
            isFirstStarPurchase: true
        )

        await model.buy(.stars30)

        XCTAssertTrue(model.isFirstStarPurchase)
    }

    // MARK: - Manual target size

    func testManualTargetSizeIsNotScaledByTheOptimizationProfile() throws {
        let asset = makeAsset(duration: 60)
        var bitrates: [TaptionEncodingOptimizationProfile: Int] = [:]
        for profile in TaptionEncodingOptimizationProfile.allCases {
            let selection = TaptionOutputSelection(
                sizePreset: .manual,
                targetSizeMB: 50,
                optimizationProfile: profile
            )
            bitrates[profile] = try XCTUnwrap(selection.outputPolicy(for: asset).advancedOptions.targetBitrate)
        }

        XCTAssertEqual(Set(bitrates.values).count, 1, "A requested size must not depend on the profile: \(bitrates)")
    }

    // MARK: - Photos album import

    @MainActor
    func testPhotoImportCancelEndsCancelledWhenTheLoaderFailsWhileCancelling() async throws {
        let model = HomeViewModel(
            environment: makeEnvironment(),
            photoVideoLoader: FailsWhenCancelledPhotoLoader()
        )
        defer { model.reset() }
        let videos = [PhotoLibraryVideo(id: "a", fileName: "a.mp4", duration: 10)]

        model.startPhotoLibraryFlow(PhotoLibrarySelection(albumName: "Trip", videos: videos, selectedID: "a"))
        guard case .importing = model.state else {
            return XCTFail("Expected importing, got \(model.state)")
        }
        model.cancel()
        XCTAssertEqual(model.state, .cancelling)

        let deadline = Date().addingTimeInterval(15)
        while model.state == .cancelling, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(model.state, .cancelled)
    }

    // MARK: - Ad polling

    /// A Home that waits for an ad used to publish once a second although nothing changed, which
    /// re-rendered the whole screen each time.
    @MainActor
    func testUnchangedRewardedAdStateDoesNotRepublishWhilePolling() async throws {
        let model = HomeViewModel(
            environment: makeEnvironment(rewardedAdProvider: FakeRewardedAdProvider(currentState: .loading))
        )
        defer { model.reset() }
        await model.refreshStarsIfNeeded()

        var publishCount = 0
        let subscription = model.objectWillChange.sink { publishCount += 1 }
        try await Task.sleep(nanoseconds: 3_500_000_000)
        subscription.cancel()

        print("HOME_REVIEW_METRIC objectWillChange while polling an unchanged ad state for 3.5 s: \(publishCount)")
        XCTAssertEqual(publishCount, 0)
    }

    // MARK: - Source guards
    // These behaviours need a mid-batch pause or a finished encode to drive at runtime, so the
    // fix is pinned in the source, the way the neighbouring Home tests do.

    func testFolderBatchNeverPreparesAFinishedItemAgain() throws {
        let text = try sourceText("TaptionEncoder/Features/Home/HomeViewModel.swift")
        XCTAssertTrue(text.contains("batch.itemStates[url]?.isEnabled == false || batch.itemStates[url]?.isFinished == true"))
        XCTAssertTrue(text.contains("                  !item.isFinished,\n                  let asset = item.asset else {"))
    }

    func testFolderPreflightChecksForCancellationBeforePreparingTheFirstItem() throws {
        let text = try sourceText("TaptionEncoder/Features/Home/HomeViewModel.swift")
        XCTAssertTrue(text.contains("try await preflightFolderBatch()\n                // Cancel can land"))
        XCTAssertTrue(text.contains("try Task.checkCancellation()\n                guard folderBatch?.hasEncodableFiles == true"))
    }

    func testOptimizationProfileChangeDoesNotReplaceAWaitingSave() throws {
        let text = try sourceText("TaptionEncoder/Features/Home/HomeViewModel.swift")
        XCTAssertTrue(text.contains("guard canChangeOutputSelection,\n              state.pendingSaveJob == nil,\n              state.completedTemporaryOutput == nil else {"))
    }

    func testBatterySlidersAreLabelledForVoiceOver() throws {
        let text = try sourceText("TaptionEncoder/Features/Home/HomeMenuSheetView.swift")
        XCTAssertTrue(text.contains(".accessibilityLabel(\"Encoding optimization\")"))
        XCTAssertTrue(text.contains(".accessibilityValue(settings.optimizationProfile.menuTitle)"))
        XCTAssertTrue(text.contains(".accessibilityLabel(\"Battery limit\")"))
        XCTAssertTrue(text.contains(".accessibilityValue(\"\\(settings.batteryLimitPercent) percent\")"))
    }

    func testQueueSnapshotsAreReadOncePerPanelRender() throws {
        let home = try sourceText("TaptionEncoder/Features/Home/HomeView.swift")
        let panel = try XCTUnwrap(home.range(of: "private func loadedFilesPanel(metrics: HomeLayoutMetrics)"))
        let body = String(home[panel.lowerBound...].prefix(900))
        XCTAssertEqual(body.components(separatedBy: "viewModel.fileCardSnapshots").count - 1, 1)

        let list = try sourceText("TaptionEncoder/Features/Home/LoadedFilesPanelView.swift")
        XCTAssertTrue(list.contains("let selectedCount = selectedFileCount"))
        XCTAssertFalse(list.contains("selectedGroupCount: selectedFileCount"))
    }

    func testManualSizeIsNotOfferedWhenTheVideoLengthIsUnknown() throws {
        let model = try sourceText("TaptionEncoder/Features/Home/HomeViewModel.swift")
        XCTAssertTrue(model.contains("guard preset != .manual || canUseManualOutputSize else {"))
        XCTAssertTrue(model.contains("guard canChangeOutputSizeSelection, canUseManualOutputSize else {"))
        let presentation = try sourceText("TaptionEncoder/Features/Home/HomeViewModel+OutputPresentation.swift")
        XCTAssertTrue(presentation.contains("var canUseManualOutputSize: Bool {"))
        let home = try sourceText("TaptionEncoder/Features/Home/HomeView.swift")
        XCTAssertTrue(home.contains(".disabled(preset == .manual && !viewModel.canUseManualOutputSize)"))
        XCTAssertTrue(home.contains(".disabled(!viewModel.canUseManualOutputSize)"))
    }
}
