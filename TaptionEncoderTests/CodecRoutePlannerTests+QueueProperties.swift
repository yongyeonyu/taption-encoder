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
        let previousStore = LifetimeUnlock.store
        LifetimeUnlock.store = ProUnlockedStoreForQueueProperties()
        defer { LifetimeUnlock.store = previousStore }
        let directory = try makeEvidenceDirectory(named: "CutOutputFolder")
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceURL = directory.appendingPathComponent("trip.mov")
        try await writeEvidenceVideo(size: CGSize(width: 160, height: 96), seconds: 4, fill: .noise, to: sourceURL)

        let viewModel = HomeViewModel(
            environment: makeHomeViewModelTestEnvironment(pendingSaveStore: FakePendingSaveStore())
        )
        viewModel.startFilesFlow(urls: [sourceURL])
        try await waitForReadyToStartState(in: viewModel)
        var cuts = TaptionCutList(duration: 4)
        XCTAssertTrue(cuts.split(at: 2))
        viewModel.finishTrimEditor(
            TrimEditorTarget(id: sourceURL.absoluteString, sourceURL: sourceURL, displayName: "trip.mov", initialCuts: nil),
            cuts: cuts,
            mode: .separate
        )
        try await waitForCondition(timeout: 30) {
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
