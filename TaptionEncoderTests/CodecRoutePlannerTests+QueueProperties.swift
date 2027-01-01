import XCTest
@testable import Taption_Encoder

extension CodecRoutePlannerTests {
    /// Home can be asked to restore saves at any point, also after the user has already opened a video. Restoring
    /// must not take the screen from it.
    @MainActor
    func testRestoringPendingSavesLeavesAnOpenVideoAlone() async throws {
        let directory = try makeEvidenceDirectory(named: "RestoreAfterOpen")
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceURL = directory.appendingPathComponent("open.mov")
        try await writeEvidenceVideo(size: CGSize(width: 160, height: 96), seconds: 1, fill: .noise, to: sourceURL)
        let store = FakePendingSaveStore()
        try await store.savePendingState(try makeStoredPendingState(in: directory))

        let viewModel = HomeViewModel(environment: makeHomeViewModelTestEnvironment(pendingSaveStore: store))
        viewModel.startFilesFlow(urls: [sourceURL])
        try await waitForReadyToStartState(in: viewModel)
        let before = viewModel.state

        await viewModel.restorePendingSavesIfNeeded()

        XCTAssertEqual(viewModel.state, before)
        XCTAssertEqual(viewModel.pendingSaveQueue.count, 1)
    }

    /// While a finished video waits to be saved, no queue gesture may take its card or its state away.
    @MainActor
    func testQueueGesturesKeepAPendingSave() async throws {
        let directory = try makeEvidenceDirectory(named: "PendingSaveGestures")
        defer { try? FileManager.default.removeItem(at: directory) }
        let pending = try makeStoredPendingState(in: directory)
        let store = FakePendingSaveStore()
        try await store.savePendingState(pending)
        let viewModel = HomeViewModel(environment: makeHomeViewModelTestEnvironment(pendingSaveStore: store))
        await viewModel.restorePendingSavesIfNeeded()
        let before = viewModel.state

        var random = PropertyRandom(seed: 0x5A4E)
        for _ in 0..<50 {
            let ids = viewModel.fileCardSnapshots.map(\.id) + ["unknown"]
            switch random.int(0...2) {
            case 0: viewModel.deleteQueueFile(id: random.element(of: ids))
            case 1: viewModel.moveQueueFiles(draggedID: random.element(of: ids), before: random.element(of: ids))
            default: viewModel.finishQueueMove()
            }
            XCTAssertEqual(viewModel.state, before)
            XCTAssertEqual(viewModel.pendingSaveQueue.map(\.state.id), [pending.id])
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: pending.temporaryOutputURL.path))
    }

    /// The same with several videos queued while a saved-earlier video still waits: no card leaves or moves.
    @MainActor
    func testAQueueWithAPendingSaveHoldsStill() async throws {
        let directory = try makeEvidenceDirectory(named: "PendingSaveBatch")
        defer { try? FileManager.default.removeItem(at: directory) }
        let sources = try (0..<4).map { index in
            let url = directory.appendingPathComponent("\(index).mp4")
            try Data("source".utf8).write(to: url)
            return url
        }
        let store = FakePendingSaveStore()
        let pending = try makeStoredPendingState(in: directory)
        try await store.savePendingState(pending)
        let viewModel = HomeViewModel(environment: makeHomeViewModelTestEnvironment(
            pendingSaveStore: store,
            mediaInspector: StubMediaInspector(asset: makeAsset(sourceCodec: .h264))
        ))
        viewModel.startFilesFlow(urls: sources)
        try await waitForReadyToStartState(in: viewModel)
        await viewModel.restorePendingSavesIfNeeded()
        let cards = viewModel.fileCardSnapshots.map(\.id)
        XCTAssertEqual(cards.count, sources.count)

        var random = PropertyRandom(seed: 0x4001D)
        for _ in 0..<100 {
            switch random.int(0...2) {
            case 0: viewModel.deleteQueueFile(id: random.element(of: cards))
            case 1: viewModel.moveQueueFiles(draggedID: random.element(of: cards), before: random.element(of: cards))
            default: viewModel.finishQueueMove()
            }
            guard viewModel.fileCardSnapshots.map(\.id) == cards else {
                return XCTFail("the queue changed: \(viewModel.fileCardSnapshots.map(\.id))")
            }
        }
        XCTAssertEqual(viewModel.pendingSaveQueue.map(\.state.id), [pending.id])
        for source in sources { XCTAssertTrue(FileManager.default.fileExists(atPath: source.path)) }
        viewModel.reset()
    }

    /// Cut copies and merged files are emptied by the app, so nothing the user keeps may be planned into them.
    @MainActor
    func testACutCardsOutputIsNotPlannedIntoATemporaryFolder() async throws {
        try await checkCutOutputFolder(fixture: bundledTestVideosURL().appendingPathComponent("H.264 AVC.mp4"),
                                       duration: 5)
    }

    @MainActor
    func testMOVCutCardsAlsoPlanOutsideTheTemporaryFolder() async throws {
        try await checkCutOutputFolder(fixture: bundledTestFixtureURL(resourceName: "Audio Source", extension: "mov"),
                                       duration: 3)
    }

    @MainActor
    private func checkCutOutputFolder(fixture: URL, duration: Double) async throws {
        let previousStore = LifetimeUnlock.store
        LifetimeUnlock.store = ProUnlockedStoreForQueueProperties()
        defer { LifetimeUnlock.store = previousStore }
        let directory = try makeEvidenceDirectory(named: "CutOutputFolder")
        defer { try? FileManager.default.removeItem(at: directory) }
        // Exercise the real split and output planner without first waiting for
        // a second video encoder to generate an unrelated noise fixture.
        let sourceURL = directory.appendingPathComponent("trip").appendingPathExtension(fixture.pathExtension)
        try FileManager.default.copyItem(at: fixture, to: sourceURL)

        let viewModel = HomeViewModel(
            environment: makeHomeViewModelTestEnvironment(pendingSaveStore: FakePendingSaveStore())
        )
        viewModel.startFilesFlow(urls: [sourceURL])
        try await waitForReadyToStartState(in: viewModel)
        var cuts = TaptionCutList(duration: duration)
        XCTAssertTrue(cuts.split(at: 2))
        viewModel.finishTrimEditor(
            TrimEditorTarget(id: sourceURL.absoluteString, sourceURL: sourceURL, displayName: sourceURL.lastPathComponent, initialCuts: nil),
            cuts: cuts,
            mode: .separate
        )
        // Cutting can take over 30 s on a Mac loaded by other projects' builds.
        try await waitForCondition(timeout: 180) {
            viewModel.state.preparedEncodingReview?.source.url.lastPathComponent == "trip 1.mov"
        }

        let review = try XCTUnwrap(viewModel.state.preparedEncodingReview)
        XCTAssertTrue(HomeViewModel.isInDisposableFolder(review.source.url))
        let output = try XCTUnwrap(review.job.plan.finalOutputURL)
        XCTAssertFalse(HomeViewModel.isInDisposableFolder(output), output.path)
        viewModel.reset()
    }

    /// However the list of pending saves is damaged, the next finished video can still be recorded, the entries that
    /// can be read stay, and no finished video is removed. A list that could not be decoded used to fail every later
    /// save, and each failed save deleted the video just converted.
    func testADamagedPendingSaveListNeverCostsAFinishedVideo() async throws {
        let directory = try makeEvidenceDirectory(named: "DamagedPendingList")
        defer { try? FileManager.default.removeItem(at: directory) }
        var random = PropertyRandom(seed: 0xDA7A)

        for run in 0..<200 {
            let folder = directory.appendingPathComponent("\(run)", isDirectory: true)
            let outputs = folder.appendingPathComponent("outputs", isDirectory: true)
            try FileManager.default.createDirectory(at: outputs, withIntermediateDirectories: true)
            let list = folder.appendingPathComponent("pending-saves.json")
            let makeStore = {
                FilePendingSaveStore(fileURL: list, recoveryDirectoryURL: outputs,
                                     orphanedOutputCutoff: Date().addingTimeInterval(3_600))
            }
            let earlier = try makeStoredPendingState(in: outputs)
            try await makeStore().savePendingState(earlier)
            var data = try Data(contentsOf: list)
            let damage = random.int(0...3)
            switch damage {
            case 0: data = data.prefix(random.int(0...(data.count - 3)))
            case 1:
                for _ in 0..<random.int(1...12) {
                    data[random.int(0...(data.count - 1))] = random.bytes(count: 1)[0]
                }
            case 2: data = Data(random.bytes(count: random.int(1...200)))
            default:
                // One entry from a version that writes something this one cannot read.
                let text = try XCTUnwrap(String(data: data, encoding: .utf8))
                data = Data(text.replacingOccurrences(of: "[", with: "[{\"id\": 3},", options: .anchored).utf8)
            }
            try data.write(to: list)

            let later = try makeStoredPendingState(in: outputs)
            let store = makeStore()
            // The first read may report the damage; what matters is what works afterwards.
            _ = try? await store.loadPendingStates()
            try await store.savePendingState(later)
            let ids = try await makeStore().loadPendingStates().map(\.id)

            XCTAssertTrue(ids.contains(later.id), "seed \(run), damage \(damage)")
            if damage == 3 { XCTAssertTrue(ids.contains(earlier.id), "seed \(run)") }
            // A list that still reads as a list may have lost an entry's name; its video is then an orphan.
            if !ids.contains(earlier.id), damage != 1 {
                XCTAssertTrue(FileManager.default.fileExists(atPath: earlier.temporaryOutputURL.path),
                              "seed \(run), damage \(damage)")
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: later.temporaryOutputURL.path), "seed \(run)")
        }
    }

    /// A Star the user is owed, a refund or an ad reward, is paid exactly once however many times the wallet
    /// refuses the write first. The refund used to be attempted once and then forgotten, and a reward whose write
    /// failed was lost with the ad already watched.
    @MainActor
    func testAStarOwedAfterFailedWritesIsPaidExactlyOnce() async throws {
        let directory = try makeEvidenceDirectory(named: "OwedStar")
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceURL = directory.appendingPathComponent("source.mp4")
        try Data("source".utf8).write(to: sourceURL)

        // One refusal is settled by the immediate retries, four only when Stars are read again.
        for failures in [1, 4] {
            for owesReward in [false, true] {
                let wallet = RefusingStarWallet(balance: owesReward ? 0 : 1, failures: failures)
                let viewModel = HomeViewModel(environment: makeHomeViewModelTestEnvironment(
                    pendingSaveStore: FakePendingSaveStore(),
                    encoderService: FailingEncoderService(),
                    starWalletStore: wallet
                ))
                await viewModel.refreshStarsIfNeeded()
                if owesReward {
                    viewModel.watchAdForStar()
                } else {
                    viewModel.startFilesFlow(url: sourceURL)
                    try await waitForReadyToStartState(in: viewModel)
                    viewModel.startPreparedEncoding()
                    try await waitForCondition(timeout: 5) {
                        if case .failed = viewModel.state { return true }
                        return false
                    }
                }
                let label = "\(owesReward ? "reward" : "refund") after \(failures) refused writes"
                // Each read of the Stars tries what is still owed again.
                for _ in 0..<100 where viewModel.starWalletSnapshot.balance != 1 {
                    try await Task.sleep(nanoseconds: 200_000_000)
                    await viewModel.refreshStarsIfNeeded()
                }
                try await waitForCondition(timeout: 10) { viewModel.starWalletSnapshot.balance == 1 }
                await viewModel.refreshStarsIfNeeded()
                await viewModel.refreshStarsIfNeeded()
                XCTAssertEqual(viewModel.starWalletSnapshot.balance, 1, label)
                let stored = await wallet.currentSnapshot().balance
                XCTAssertEqual(stored, 1, label)
                let attempts = await wallet.creditAttempts()
                XCTAssertEqual(attempts, failures + 1, label)
                viewModel.reset()
            }
        }
    }

    @MainActor
    func testLateMergeCallbacksOnlyCleanTheirOwnOutputAfterCancelTimeout() async throws {
        let directory = try makeEvidenceDirectory(named: "LateMerge")
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = directory.appendingPathComponent("old.mov")
        let next = directory.appendingPathComponent("next.mov")
        let model = HomeViewModel(environment: makeHomeViewModelTestEnvironment(pendingSaveStore: FakePendingSaveStore()))
        let previousSeconds = HomeViewModel.cancelWatchdogSeconds
        defer { HomeViewModel.cancelWatchdogSeconds = previousSeconds }
        HomeViewModel.cancelWatchdogSeconds = 0.05
        model.activeMergeOutput = old
        model.state = .cancelling
        model.armCancelWatchdog()
        try await waitForCondition(timeout: 5) { model.state == .cancelled }
        XCTAssertNil(model.activeMergeOutput)

        model.activeMergeOutput = next
        let start = Date()
        model.state = .encoding(model.mergeProgressSnapshot(fraction: 0, count: 2, startedAt: start))
        let before = model.state
        try Data("new".utf8).write(to: next)
        model.updateMergeProgress(outputURL: old, fraction: 1, count: 3, startedAt: start)
        XCTAssertEqual(model.state, before)
        for success in [true, false] {
            try Data("old".utf8).write(to: old)
            if success {
                model.finishMerge(outputURL: old, outputFolderURL: directory, count: 3)
            } else {
                model.handleMergeFailure(CancellationError(), outputURL: old)
            }
            XCTAssertEqual(model.state, before)
            XCTAssertEqual(model.activeMergeOutput, next)
            XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
            XCTAssertEqual(try Data(contentsOf: next), Data("new".utf8))
        }
        model.state = .cancelling
        model.finishMerge(outputURL: next, outputFolderURL: directory, count: 2)
        XCTAssertEqual(model.state, .cancelled)
        XCTAssertNil(model.activeMergeOutput)
        XCTAssertFalse(FileManager.default.fileExists(atPath: next.path))
    }

    /// When Cancel is not answered in time the screen is released. Whatever the abandoned conversion does
    /// afterwards, finish or fail, it must not touch the video the user has opened since, must not save its own
    /// output and must not move a Star.
    @MainActor
    func testAConversionReleasedByTheCancelWatchdogLeavesTheNextVideoAlone() async throws {
        let previousSeconds = HomeViewModel.cancelWatchdogSeconds
        HomeViewModel.cancelWatchdogSeconds = 0.2
        defer { HomeViewModel.cancelWatchdogSeconds = previousSeconds }
        let directory = try makeEvidenceDirectory(named: "CancelWatchdog")
        defer { try? FileManager.default.removeItem(at: directory) }

        for (run, endsInFailure) in [false, true].enumerated() {
            let first = directory.appendingPathComponent("first\(run).mp4")
            let second = directory.appendingPathComponent("second\(run).mp4")
            try Data("source".utf8).write(to: first)
            try Data("source".utf8).write(to: second)
            let encoder = UnansweringEncoder()
            let wallet = FakeStarWalletStore(snapshot: makeStarWalletSnapshot(balance: 3))
            let pendingStore = FakePendingSaveStore()
            let viewModel = HomeViewModel(environment: makeHomeViewModelTestEnvironment(
                pendingSaveStore: pendingStore,
                encoderService: encoder,
                starWalletStore: wallet
            ))
            await viewModel.refreshStarsIfNeeded()
            viewModel.startFilesFlow(url: first)
            try await waitForReadyToStartState(in: viewModel)
            viewModel.startPreparedEncoding()
            for _ in 0..<500 where !(await encoder.isWaiting) { try await Task.sleep(nanoseconds: 20_000_000) }
            viewModel.cancel()
            try await waitForCondition(timeout: 5) { viewModel.state == .cancelled }

            viewModel.reset()
            viewModel.startFilesFlow(url: second)
            try await waitForReadyToStartState(in: viewModel)
            let before = viewModel.state
            let balance = viewModel.starWalletSnapshot.balance

            await encoder.finish(failing: endsInFailure)
            try await Task.sleep(nanoseconds: 600_000_000)

            XCTAssertEqual(viewModel.state, before, "ended in failure: \(endsInFailure)")
            XCTAssertTrue(viewModel.pendingSaveQueue.isEmpty)
            let stored = await wallet.currentSnapshot().balance
            XCTAssertEqual(stored, balance, "ended in failure: \(endsInFailure)")
            let pending = try await pendingStore.loadPendingStates()
            XCTAssertTrue(pending.isEmpty)
            if let output = await encoder.outputURL {
                XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
            }
            viewModel.reset()
        }
    }

    /// A Star is charged when a conversion starts. However that conversion ends, the Star is accounted for:
    /// finished or cancelled by the user it stays spent, stopped by the system or lost with the app it comes
    /// back, once. A conversion that died with the app used to keep the Star.
    @MainActor
    func testAChargedStarIsAccountedForHoweverTheConversionEnds() async throws {
        enum Ending: CaseIterable { case appKilled, appKilledAfterFinishing, systemStop, userCancel }
        let directory = try makeEvidenceDirectory(named: "ChargedStar")
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceURL = directory.appendingPathComponent("source.mp4")
        try Data("source".utf8).write(to: sourceURL)

        for ending in Ending.allCases {
            let wallet = FakeStarWalletStore(snapshot: makeStarWalletSnapshot(balance: 1))
            let journal = InMemoryStarChargeJournal()
            let pendingStore = FakePendingSaveStore()
            let background = ExpiringBackgroundCoordinator()
            let viewModel = HomeViewModel(environment: makeHomeViewModelTestEnvironment(
                pendingSaveStore: pendingStore,
                encoderService: CancellableEncoderService(),
                starWalletStore: wallet,
                starChargeJournal: journal,
                backgroundCoordinator: background
            ))
            await viewModel.refreshStarsIfNeeded()
            viewModel.startFilesFlow(url: sourceURL)
            try await waitForReadyToStartState(in: viewModel)
            viewModel.startPreparedEncoding()
            try await waitForCondition(timeout: 5) {
                if case .encoding = viewModel.state { return journal.activeCharge != nil }
                return false
            }
            let charged = await wallet.currentSnapshot().balance
            XCTAssertEqual(charged, 0, "\(ending)")
            let charge = try XCTUnwrap(journal.activeCharge)

            var expected = 0
            switch ending {
            case .userCancel:
                viewModel.cancel()
                try await waitForCondition(timeout: 5) { viewModel.state == .cancelled }
            case .systemStop:
                expected = 1
                let planID = charge.planID
                background.expire(planID: planID)
                try await waitForCondition(timeout: 5) { viewModel.state == .cancelled }
                try await waitForCondition(timeout: 5) { viewModel.starWalletSnapshot.balance == 1 }
            case .appKilled, .appKilledAfterFinishing:
                // The next launch finds what the last one left: the journal, the wallet and the saved list.
                let left = InMemoryStarChargeJournal()
                left.activeCharge = charge
                if ending == .appKilledAfterFinishing {
                    var finished = try makeStoredPendingState(in: directory)
                    finished.planID = charge.planID
                    try await pendingStore.savePendingState(finished)
                } else {
                    expected = 1
                }
                let relaunched = HomeViewModel(environment: makeHomeViewModelTestEnvironment(
                    pendingSaveStore: pendingStore, starWalletStore: wallet, starChargeJournal: left
                ))
                await relaunched.refreshStarsIfNeeded()
                await relaunched.refreshStarsIfNeeded()
                XCTAssertEqual(relaunched.starWalletSnapshot.balance, expected, "\(ending)")
                XCTAssertNil(left.activeCharge, "\(ending)")
                XCTAssertTrue(left.owedCredits.isEmpty, "\(ending)")
                let again = HomeViewModel(environment: makeHomeViewModelTestEnvironment(
                    pendingSaveStore: pendingStore, starWalletStore: wallet, starChargeJournal: left
                ))
                await again.refreshStarsIfNeeded()
                viewModel.cancel()
                try await waitForCondition(timeout: 5) { viewModel.state == .cancelled }
            }
            await viewModel.refreshStarsIfNeeded()
            let stored = await wallet.currentSnapshot().balance
            XCTAssertEqual(stored, expected, "\(ending)")
            XCTAssertNil(journal.activeCharge, "\(ending)")
            XCTAssertTrue(journal.owedCredits.isEmpty, "\(ending)")
            viewModel.reset()
        }
    }

    /// A Star still owed when the app ends is written by the next launch, and what the journal holds survives
    /// being stored and read back.
    @MainActor
    func testAnOwedStarOutlivesTheApp() async throws {
        let suite = "OwedStar-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var random = PropertyRandom(seed: 0x0ED5)

        for _ in 0..<50 {
            let owed = (0..<random.int(0...4)).map { _ in
                OwedStarCredit(kind: random.int(0...1) == 0 ? .refund : .adReward, source: "video \(random.int(0...99))")
            }
            let charge = random.int(0...1) == 0 ? nil : StarChargeRecord(planID: UUID(), sourceName: "running")
            let written = UserDefaultsStarChargeJournal(defaults: defaults)
            written.owedCredits = owed
            written.activeCharge = charge
            let read = UserDefaultsStarChargeJournal(defaults: defaults)
            XCTAssertEqual(read.owedCredits, owed)
            XCTAssertEqual(read.activeCharge, charge)

            let wallet = FakeStarWalletStore(snapshot: makeStarWalletSnapshot(balance: 0))
            let relaunched = HomeViewModel(environment: makeHomeViewModelTestEnvironment(
                pendingSaveStore: FakePendingSaveStore(), starWalletStore: wallet, starChargeJournal: read
            ))
            await relaunched.refreshStarsIfNeeded()
            await relaunched.refreshStarsIfNeeded()
            let expected = owed.count + (charge == nil ? 0 : 1)
            let stored = await wallet.currentSnapshot().balance
            XCTAssertEqual(stored, expected)
            XCTAssertTrue(UserDefaultsStarChargeJournal(defaults: defaults).owedCredits.isEmpty)
            XCTAssertNil(UserDefaultsStarChargeJournal(defaults: defaults).activeCharge)
        }
    }

    /// Clear All asks first exactly when a finished video is not saved yet.
    func testClearAllAsksOnlyWhenAVideoIsNotSavedYet() {
        checkProperty(runs: 200, seed: 0xC1EA) { random in
            let count = random.int(0...50)
            return HomeClearAllPolicy.needsConfirmation(unsavedOutputCount: count) == (count > 0)
                ? nil : "\(count) unsaved"
        }
    }

    private func makeStoredPendingState(in directory: URL) throws -> TaptionPendingSaveState {
        let temporaryURL = directory.appendingPathComponent("\(UUID().uuidString)_done.mp4")
        try Data("finished video".utf8).write(to: temporaryURL)
        return TaptionPendingSaveState(
            planID: UUID(),
            temporaryOutputURL: temporaryURL,
            finalOutputURL: directory.appendingPathComponent("done.mp4"),
            saveDestination: .sourceFolder,
            requiresRewardedAd: false
        )
    }
}

private struct ProUnlockedStoreForQueueProperties: LifetimeUnlockStoring {
    var isUnlocked: Bool { true }
    func setUnlocked(_ unlocked: Bool) {}
}

/// A wallet whose next writes of an owed Star are refused, as a locked Keychain or a full disk refuses them.
private actor RefusingStarWallet: StarWalletManaging {
    private let store: FakeStarWalletStore
    private var failuresLeft: Int
    private var attempts = 0

    init(balance: Int, failures: Int) {
        store = FakeStarWalletStore(snapshot: StarWalletSnapshot(
            balance: balance, totalEarned: balance, totalSpent: 0, totalPurchased: 0,
            sequence: 0, lastUpdatedAt: Date(), events: []
        ))
        failuresLeft = failures
    }

    func creditAttempts() -> Int { attempts }

    private func refuseIfNeeded() throws {
        attempts += 1
        if failuresLeft > 0 {
            failuresLeft -= 1
            throw NSError(domain: NSOSStatusErrorDomain, code: -25308)
        }
    }

    func currentSnapshot() async -> StarWalletSnapshot { await store.currentSnapshot() }
    func consumeStar(source: String) async throws -> StarWalletSnapshot { try await store.consumeStar(source: source) }
    func earnStar(source: String) async throws -> StarWalletSnapshot {
        try refuseIfNeeded()
        return try await store.earnStar(source: source)
    }
    func refundStar(source: String) async throws -> StarWalletSnapshot {
        try refuseIfNeeded()
        return try await store.refundStar(source: source)
    }
    func creditPurchase(product: StoreProduct, transactionID: UInt64) async throws -> Int {
        try await store.creditPurchase(product: product, transactionID: transactionID)
    }
    func revokePurchase(transactionID: UInt64) async throws -> Int {
        try await store.revokePurchase(transactionID: transactionID)
    }
}

/// An encoder that does not answer Cancel: it ends only when the test lets it, with a finished file or an error.
private actor UnansweringEncoder: EncoderServicing {
    private var continuation: CheckedContinuation<Bool, Never>?
    private(set) var outputURL: URL?
    var isWaiting: Bool { continuation != nil }

    func finish(failing: Bool) {
        continuation?.resume(returning: failing)
        continuation = nil
    }

    func encode(
        plan: TaptionEncodingPlan,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionEncodingResult {
        guard let temporaryOutputURL = plan.temporaryOutputURL else {
            throw TaptionVideoCoreError.missingTemporaryOutputURL
        }
        progress(TaptionEncodingProgress(stage: .encoding, fractionCompleted: 0.1))
        let failing = await withCheckedContinuation { continuation = $0 }
        if failing { throw TaptionVideoCoreError.exportFailed("Synthetic late failure.") }
        try FileManager.default.createDirectory(
            at: temporaryOutputURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data("encoded".utf8).write(to: temporaryOutputURL)
        outputURL = temporaryOutputURL
        return TaptionEncodingResult(
            planID: plan.id, temporaryOutputURL: temporaryOutputURL, finalOutputURL: plan.finalOutputURL,
            usedBackend: .customSoftware, usedMode: .software
        )
    }
}

/// A background coordinator whose time the test can take away, as iOS does.
private final class ExpiringBackgroundCoordinator: BackgroundEncodingCoordinating, @unchecked Sendable {
    private var handler: (@MainActor (UUID) -> Void)?
    var support: TaptionBackgroundEncodingSupport { .unavailableKeepAppOpen }
    func beginBackgroundEncoding(plan: TaptionEncodingPlan) async throws {}
    func updateBackgroundEncoding(planID: UUID, snapshot: TaptionBackgroundEncodingSnapshot) async {}
    func endBackgroundEncoding(planID: UUID) async {}
    func setExpirationHandler(_ handler: (@MainActor (UUID) -> Void)?) { self.handler = handler }
    @MainActor func expire(planID: UUID) { handler?(planID) }
}
