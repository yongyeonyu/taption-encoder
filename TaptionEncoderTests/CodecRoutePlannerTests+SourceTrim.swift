import AVFoundation
import CoreMedia
import Foundation
import XCTest
@testable import Taption_Encoder

extension CodecRoutePlannerTests {
    func testSourceTrimTreatsHandlesAtTheEdgesAsTheWholeVideoAndKeepsTheMinimumLength() {
        XCTAssertNil(TaptionSourceTrim.effectiveRange(start: 0, end: 60, sourceDuration: 60))
        XCTAssertNil(TaptionSourceTrim.effectiveRange(start: 0.03, end: 59.97, sourceDuration: 60),
                     "A handle a few frames from the edge is still the whole video")

        let trimmed = try? XCTUnwrap(TaptionSourceTrim.effectiveRange(start: 3, end: 45, sourceDuration: 60))
        XCTAssertEqual(trimmed?.start ?? -1, 3, accuracy: 0.0001)
        XCTAssertEqual(trimmed?.duration ?? -1, 42, accuracy: 0.0001)

        let onlyEnd = TaptionSourceTrim.effectiveRange(start: 0, end: 30, sourceDuration: 60)
        XCTAssertEqual(onlyEnd?.start ?? -1, 0, accuracy: 0.0001)
        XCTAssertEqual(onlyEnd?.duration ?? -1, 30, accuracy: 0.0001)

        // Handles pushed past each other keep the minimum stretch, inside the video.
        let crossed = TaptionSourceTrim.clamped(start: 20, end: 10, sourceDuration: 60)
        XCTAssertEqual(crossed.end - crossed.start, TaptionSourceTrim.minimumDuration, accuracy: 0.0001)
        let pastEnd = TaptionSourceTrim.clamped(start: 70, end: 80, sourceDuration: 60)
        XCTAssertEqual(pastEnd.end, 60, accuracy: 0.0001)
        XCTAssertEqual(pastEnd.start, 60 - TaptionSourceTrim.minimumDuration, accuracy: 0.0001)
        let beforeStart = TaptionSourceTrim.clamped(start: -5, end: 0.1, sourceDuration: 60)
        XCTAssertEqual(beforeStart.start, 0, accuracy: 0.0001)
        XCTAssertEqual(beforeStart.end, TaptionSourceTrim.minimumDuration, accuracy: 0.0001)
        // A video shorter than the minimum is kept whole.
        let short = TaptionSourceTrim.clamped(start: 0.1, end: 0.2, sourceDuration: 0.3)
        XCTAssertEqual(short.start, 0, accuracy: 0.0001)
        XCTAssertEqual(short.end, 0.3, accuracy: 0.0001)
    }

    func testCutListBoundaryMovesLengthenOneCutAndShortenItsNeighbour() {
        var list = TaptionCutList(duration: 10)
        XCTAssertNil(list.moveBoundary(at: 0, to: 2), "The first cut has no boundary before it")
        list.split(at: 3)
        list.split(at: 7)

        XCTAssertEqual(list.moveBoundary(at: 1, to: 4.5) ?? -1, 4.5, accuracy: 0.0001)
        XCTAssertEqual(list.segments[0].end, 4.5, accuracy: 0.0001)
        XCTAssertEqual(list.segments[1].start, 4.5, accuracy: 0.0001)

        // Neither neighbour may end up shorter than the minimum.
        XCTAssertEqual(list.moveBoundary(at: 1, to: 99) ?? -1, 7 - TaptionCutList.minimumSegment, accuracy: 0.0001)
        XCTAssertEqual(list.moveBoundary(at: 1, to: -5) ?? -1, TaptionCutList.minimumSegment, accuracy: 0.0001)
        XCTAssertEqual(list.segments.first?.start ?? -1, 0, accuracy: 0.0001, "The trim start does not move")
        XCTAssertEqual(list.segments.last?.end ?? -1, 10, accuracy: 0.0001, "The trim end does not move")
    }

    func testCutListSplitsDeletesAndRestoresWithTheMinimumLengthKept() {
        var list = TaptionCutList(duration: 10)
        XCTAssertTrue(list.isUntouched)
        XCTAssertEqual(list.joinedRanges(), [])

        XCTAssertFalse(list.split(at: 0.2), "A split too close to the edge is refused")
        XCTAssertTrue(list.split(at: 3))
        XCTAssertTrue(list.split(at: 7))
        XCTAssertFalse(list.split(at: 3.2), "A split too close to another is refused")
        XCTAssertEqual(list.segments.count, 3)

        // A split nobody deleted is not a seam when joined, and is two files when separate.
        XCTAssertEqual(list.joinedRanges().count, 1)
        XCTAssertEqual(list.separateRanges().count, 3)

        XCTAssertTrue(list.setDeleted(true, at: 1))
        let joined = list.joinedRanges()
        XCTAssertEqual(joined.count, 2)
        XCTAssertEqual(joined[0].start, 0, accuracy: 0.0001)
        XCTAssertEqual(joined[0].duration, 3, accuracy: 0.0001)
        XCTAssertEqual(joined[1].start, 7, accuracy: 0.0001)
        XCTAssertEqual(joined[1].duration, 3, accuracy: 0.0001)
        XCTAssertEqual(list.keptDuration, 6, accuracy: 0.0001)
        XCTAssertEqual(list.separateRanges().count, 2)

        // The last kept cut can't be deleted.
        XCTAssertTrue(list.setDeleted(true, at: 0))
        XCTAssertFalse(list.canDelete(at: 2))
        XCTAssertFalse(list.setDeleted(true, at: 2))
        XCTAssertTrue(list.setDeleted(false, at: 1))
        XCTAssertEqual(list.joinedRanges().count, 1)
        XCTAssertEqual(list.joinedRanges()[0].start, 3, accuracy: 0.0001)
        XCTAssertEqual(list.joinedRanges()[0].duration, 7, accuracy: 0.0001)
    }

    func testCutListHandlesStayInsideTheOuterCutsAndCollapseToATrimForFreePeople() {
        var list = TaptionCutList(duration: 10)
        list.split(at: 5)
        list.moveStart(to: 6)
        XCTAssertEqual(list.start, 4.5, accuracy: 0.0001, "The start handle stops a minimum short of its cut's end")
        list.moveStart(to: 2)
        list.moveEnd(to: 8)
        list.setDeleted(true, at: 1)
        XCTAssertEqual(list.start, 2, accuracy: 0.0001)
        XCTAssertEqual(list.end, 8, accuracy: 0.0001)

        // Without the unlock only the handles count: the deleted cut comes back.
        let collapsed = list.collapsedToTrim()
        XCTAssertEqual(collapsed.segments.count, 1)
        let ranges = collapsed.joinedRanges()
        XCTAssertEqual(ranges.count, 1)
        XCTAssertEqual(ranges[0].start, 2, accuracy: 0.0001)
        XCTAssertEqual(ranges[0].duration, 6, accuracy: 0.0001)

        // The list survives a relaunch.
        let data = try? JSONEncoder().encode(list)
        let decoded = data.flatMap { try? JSONDecoder().decode(TaptionCutList.self, from: $0) }
        XCTAssertEqual(decoded, list)
    }

    /// Two kept stretches joined: exactly the kept frames, in order.
    func testJoinedCutsPreserveDelayedAudioThroughLastFrame() async throws {
        let directory = try makeEvidenceDirectory(named: "DelayedCut")
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("take.mov")
        let joined = directory.appendingPathComponent("joined.mov")
        try await writeEvidenceVideo(size: CGSize(width: 160, height: 96), seconds: 0.9,
                                     fill: .white, to: source, withPCMAudio: true, audioDelay: 0.125)
        try await AVFoundationSourceTrimExporter().exportTrimmedSource(
            from: source, ranges: [.init(start: 0, duration: 0.3), .init(start: 0.6, duration: 0.3)],
            to: joined, progress: { _ in })
        let asset = AVURLAsset(url: joined)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let audio = try await XCTUnwrap(tracks.first).load(.timeRange)
        XCTAssertEqual(audio.end.seconds, 0.6, accuracy: 0.03)
        let frames = try await decodedVideoFrameCount(at: joined)
        XCTAssertEqual(frames, 18)
    }

    func testJoinedCutsKeepExactlyTheKeptFrames() async throws {
        let directory = try makeEvidenceDirectory(named: "SourceCutJoin")
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceURL = directory.appendingPathComponent("trip.mov")
        try await writeEvidenceVideo(size: CGSize(width: 160, height: 96), seconds: 4, fill: .noise, to: sourceURL)
        let joinedURL = directory.appendingPathComponent("joined.mov")

        // Frames 15 ..< 45 and 75 ..< 105: 30 + 30 frames, 2 s.
        try await AVFoundationSourceTrimExporter().exportTrimmedSource(
            from: sourceURL,
            ranges: [TaptionTimeRange(start: 0.5, duration: 1.0), TaptionTimeRange(start: 2.5, duration: 1.0)],
            to: joinedURL,
            progress: { _ in }
        )

        let joined = AVURLAsset(url: joinedURL)
        let duration = try await joined.load(.duration).seconds
        XCTAssertEqual(duration, 2.0, accuracy: 1.0 / 30 + 0.02)
        let frames = try await decodedVideoFrameCount(at: joinedURL)
        XCTAssertEqual(frames, 60)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceURL.path))
    }

    /// Cancelling a joined export part-way throws `CancellationError`, leaves no file and does not hang on a writer
    /// that is still running (the join stops the reader and writer itself).
    func testCancellingAJoinedExportStopsItAndLeavesNoFile() async throws {
        let directory = try makeEvidenceDirectory(named: "SourceCutJoinCancel")
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceURL = directory.appendingPathComponent("long.mov")
        try await writeEvidenceVideo(size: CGSize(width: 640, height: 360), seconds: 12, fill: .noise, to: sourceURL)
        let joinedURL = directory.appendingPathComponent("joined.mov")

        let box = CancelOnProgressBox()
        let task = Task {
            try await AVFoundationSourceTrimExporter().exportTrimmedSource(
                from: sourceURL,
                ranges: [TaptionTimeRange(start: 0.5, duration: 5), TaptionTimeRange(start: 6.5, duration: 5)],
                to: joinedURL,
                progress: { value in if value > 0.1 { box.cancel() } }
            )
        }
        box.task = task
        do {
            try await task.value
            XCTFail("The export finished before the cancel landed; the source is too short for this check")
        } catch is CancellationError {
            // expected
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: joinedURL.path))
    }

    func testJoinedCutsFailCleanlyAndLeaveNoPartialFile() async throws {
        let directory = try makeEvidenceDirectory(named: "SourceCutJoinFailure")
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceURL = directory.appendingPathComponent("notavideo.mov")
        try Data("not a video".utf8).write(to: sourceURL)
        let joinedURL = directory.appendingPathComponent("joined.mov")
        do {
            try await AVFoundationSourceTrimExporter().exportTrimmedSource(
                from: sourceURL,
                ranges: [TaptionTimeRange(start: 0, duration: 1), TaptionTimeRange(start: 2, duration: 1)],
                to: joinedURL,
                progress: { _ in }
            )
            XCTFail("A source that can't be read must fail")
        } catch {
            XCTAssertFalse(FileManager.default.fileExists(atPath: joinedURL.path))
        }
    }

    func testTrimTimeTextShowsTenthsAndHoursOnlyForLongVideos() {
        XCTAssertEqual(TrimTimeText.string(42.56, total: 60), "0:42.5")
        XCTAssertEqual(TrimTimeText.string(125, total: 600), "2:05.0")
        XCTAssertEqual(TrimTimeText.string(3723.4, total: 4000), "1:02:03.4")
        XCTAssertEqual(TrimTimeText.string(-1, total: 60), "0:00.0")
    }

    /// The whole path a trimmed card takes: cut out the kept stretch, encode it, and come back with exactly the
    /// kept frames under the source's own output name.
    func testTrimmedEncodeKeepsExactlyTheKeptFramesUnderTheSourceName() async throws {
        let directory = try makeEvidenceDirectory(named: "SourceTrim")
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceURL = directory.appendingPathComponent("holiday.mov")
        // 4 s at 30 fps = 120 frames.
        try await writeEvidenceVideo(size: CGSize(width: 160, height: 96), seconds: 4, fill: .noise, to: sourceURL)
        let outputURL = directory.appendingPathComponent("holiday-output.mp4")

        let core = TaptionVideoCore(
            services: TaptionVideoCoreServices(
                inspector: AVFoundationMediaInspector(),
                encoder: AVFoundationHEVCEncoderService(),
                storageChecker: FakeStorageChecker(),
                pendingSaveStore: FakePendingSaveStore(),
                saveGateAuthorizer: FakeAdGate()
            )
        )
        var job = try await core.prepareSingleAssetJob(
            sourceURL: sourceURL,
            temporaryOutputURL: outputURL,
            outputPolicy: TaptionVideoOutputPolicy(videoCodec: .hevc, audioCodec: .aac, container: .mp4),
            savePolicy: TaptionSavePolicy(destination: .temporaryOnly, saveGate: .none)
        )
        let untrimmedFinalURL = job.plan.finalOutputURL
        // Frames 30 ..< 75: 45 frames, 1.5 s.
        job.plan.sourceKeptRanges = [TaptionTimeRange(start: 1.0, duration: 1.5)]

        let result = try await core.encodePreparedJob(job, progress: { _ in })

        XCTAssertEqual(result.planID, job.plan.id)
        XCTAssertEqual(result.temporaryOutputURL, outputURL)
        XCTAssertEqual(result.finalOutputURL, untrimmedFinalURL, "The trimmed output keeps the source's name")
        XCTAssertEqual(result.finalOutputURL?.lastPathComponent.hasPrefix("holiday"), true)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasPrefix("trim-") })
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceURL.path), "The source is left alone")

        let output = AVURLAsset(url: result.temporaryOutputURL)
        let outputDuration = try await output.load(.duration).seconds
        XCTAssertEqual(outputDuration, 1.5, accuracy: 1.0 / 30 + 0.01)
        let frames = try await decodedVideoFrameCount(at: result.temporaryOutputURL)
        XCTAssertEqual(frames, 45)
    }

    func testFailedTrimRemovesTheCutOutCopyAndNeverStartsTheEncode() async throws {
        let directory = try makeEvidenceDirectory(named: "SourceTrimFailure")
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceURL = directory.appendingPathComponent("source.mov")
        try Data("source".utf8).write(to: sourceURL)
        let outputURL = directory.appendingPathComponent("output.mp4")
        let encoder = SourceTrimRecordingEncoder()

        let core = TaptionVideoCore(
            services: TaptionVideoCoreServices(
                inspector: FakeMediaInspector(),
                encoder: encoder,
                storageChecker: FakeStorageChecker(),
                pendingSaveStore: FakePendingSaveStore(),
                saveGateAuthorizer: FakeAdGate(),
                trimExporter: FailingSourceTrimExporter()
            )
        )
        let asset = try await FakeMediaInspector().inspectVideo(at: sourceURL)
        var plan = TaptionEncodingPlanner.makeSingleAssetPlan(
            asset: asset,
            sourceURL: sourceURL,
            temporaryOutputURL: outputURL,
            outputPolicy: TaptionVideoOutputPolicy(videoCodec: .hevc, container: .mp4),
            savePolicy: TaptionSavePolicy(destination: .temporaryOnly, saveGate: .none)
        )
        plan.sourceKeptRanges = [TaptionTimeRange(start: 1, duration: 2)]
        let job = TaptionPreparedEncodingJob(
            asset: asset,
            plan: plan,
            routeSelection: TaptionCodecRoutePlanner.selectRoute(for: asset, outputCodec: .hevc, requestedMode: .automatic),
            storageRequirement: TaptionStorageRequirement(estimatedOutputBytes: 0, requiredWorkingBytes: 0)
        )

        // A previous attempt's file must survive even if this export fails partway.
        let previous = directory.appendingPathComponent("trim-\(plan.id.uuidString).mov")
        try Data("previous".utf8).write(to: previous)
        var aliased = job
        aliased.plan.temporaryOutputURL = sourceURL
        do {
            _ = try await core.encodePreparedJob(aliased, progress: { _ in })
            XCTFail("The original must be protected before trimming")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("separate local file"))
        }
        do {
            _ = try await core.encodePreparedJob(job, progress: { _ in })
            XCTFail("A failed trim must fail the encode")
        } catch {
            XCTAssertEqual(error.localizedDescription, FailingSourceTrimExporter.message)
        }
        XCTAssertEqual(try Data(contentsOf: previous), Data("previous".utf8))
        XCTAssertEqual(try Data(contentsOf: sourceURL), Data("source".utf8))
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)),
                       Set([previous.lastPathComponent, sourceURL.lastPathComponent]))
        XCTAssertEqual(encoder.encodedSourceURLs, [])
    }

    func testUntrimmedEncodeHandsTheEncoderTheSourceItself() async throws {
        let directory = try makeEvidenceDirectory(named: "SourceTrimNone")
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceURL = directory.appendingPathComponent("source.mov")
        try Data("source".utf8).write(to: sourceURL)
        let outputURL = directory.appendingPathComponent("output.mp4")
        let encoder = SourceTrimRecordingEncoder()
        let core = TaptionVideoCore(
            services: TaptionVideoCoreServices(
                inspector: FakeMediaInspector(),
                encoder: encoder,
                storageChecker: FakeStorageChecker(),
                pendingSaveStore: FakePendingSaveStore(),
                saveGateAuthorizer: FakeAdGate(),
                trimExporter: FailingSourceTrimExporter()
            )
        )
        let job = try await core.prepareSingleAssetJob(
            sourceURL: sourceURL,
            temporaryOutputURL: outputURL,
            outputPolicy: TaptionVideoOutputPolicy(videoCodec: .hevc, container: .mp4),
            savePolicy: TaptionSavePolicy(destination: .temporaryOnly, saveGate: .none)
        )
        _ = try await core.encodePreparedJob(job, progress: { _ in })
        XCTAssertEqual(encoder.encodedSourceURLs, [sourceURL])
    }

    /// "Each cut separately": the source's card is replaced, in place, by one card per kept cut, each a real file
    /// holding just that cut; deleting a cut card removes its copy.
    @MainActor
    func testLateCutCompletionCannotClearRetry() async throws {
        let previousStore = LifetimeUnlock.store
        LifetimeUnlock.store = ProUnlockedStoreForCutTests()
        defer { LifetimeUnlock.store = previousStore }
        let exporter = SuspendedCutExporter()
        var environment = makeHomeViewModelTestEnvironment(pendingSaveStore: FakePendingSaveStore())
        environment.trimExporter = exporter
        let model = HomeViewModel(environment: environment)
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("trip.mov")
        let target = TrimEditorTarget(id: source.absoluteString, sourceURL: source, displayName: "trip.mov", initialCuts: nil)
        var cuts = TaptionCutList(duration: 4)
        XCTAssertTrue(cuts.split(at: 2))
        model.finishTrimEditor(target, cuts: cuts, mode: .separate)
        let old = try XCTUnwrap(model.cutPreparationTask)
        try await waitForCondition(timeout: 2) { exporter.waiting }
        model.cancelCutPreparation()
        model.finishTrimEditor(target, cuts: cuts, mode: .separate)
        let retry = try XCTUnwrap(model.cutPreparationTask)
        let directory = try XCTUnwrap(model.cutPreparationDirectory)
        exporter.finish()
        await old.value
        XCTAssertEqual(model.cutPreparationDirectory, directory)
        XCTAssertNotNil(model.cutPreparation)
        model.cancelCutPreparation()
        await retry.value
    }

    @MainActor
    func testEachCutSeparatelyReplacesTheCardWithOneCardPerCut() async throws {
        let previousStore = LifetimeUnlock.store
        LifetimeUnlock.store = ProUnlockedStoreForCutTests()
        defer { LifetimeUnlock.store = previousStore }

        let directory = try makeEvidenceDirectory(named: "SourceCutCards")
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceURL = directory.appendingPathComponent("a-trip.mov")
        try await writeEvidenceVideo(size: CGSize(width: 160, height: 96), seconds: 4, fill: .noise, to: sourceURL)
        let otherURL = directory.appendingPathComponent("b-other.mov")
        try Data("other".utf8).write(to: otherURL)

        let viewModel = HomeViewModel(
            environment: makeHomeViewModelTestEnvironment(pendingSaveStore: FakePendingSaveStore())
        )
        viewModel.startFilesFlow(urls: [sourceURL, otherURL])
        try await waitForReadyToStartState(in: viewModel)
        try await waitForCondition(timeout: 2) { viewModel.fileCardSnapshots.count == 2 }

        var cuts = TaptionCutList(duration: 4)
        XCTAssertTrue(cuts.split(at: 1.5))
        XCTAssertTrue(cuts.split(at: 3))
        XCTAssertTrue(cuts.setDeleted(true, at: 1))
        let target = TrimEditorTarget(
            id: sourceURL.absoluteString,
            sourceURL: sourceURL,
            displayName: "a-trip.mov",
            initialCuts: nil
        )
        viewModel.finishTrimEditor(target, cuts: cuts, mode: .separate)

        try await waitForCondition(timeout: 30) {
            let names = viewModel.fileCardSnapshots.map(\.fileName)
            return names == ["a-trip 1.mov", "a-trip 2.mov", "b-other.mov"]
        }
        XCTAssertNil(viewModel.cutPreparation)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceURL.path), "The source is left alone")

        let firstCut = try XCTUnwrap(viewModel.fileCardSnapshots.first)
        let firstCutURL = try XCTUnwrap(URL(string: firstCut.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstCutURL.path))
        let duration = try await AVURLAsset(url: firstCutURL).load(.duration).seconds
        XCTAssertEqual(duration, 1.5, accuracy: 1.0 / 30 + 0.02)

        // The queue is re-inspected after the replacement; a delete is refused while it is busy.
        try await waitForReadyToStartState(in: viewModel)
        viewModel.deleteQueueFile(id: firstCut.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstCutURL.path), "A deleted cut card removes its copy")
    }

    /// Whatever is removed from a queue that holds cut cards, and in whatever order, only the app's own copies are
    /// deleted from disk. The user's files stay.
    @MainActor
    func testRemovingQueueCardsNeverDeletesTheUsersFiles() async throws {
        let previousStore = LifetimeUnlock.store
        LifetimeUnlock.store = ProUnlockedStoreForCutTests()
        defer { LifetimeUnlock.store = previousStore }

        let directory = try makeEvidenceDirectory(named: "SourceCutCardsDeletion")
        defer { try? FileManager.default.removeItem(at: directory) }
        let splitURL = directory.appendingPathComponent("a-trip.mov")
        try await writeEvidenceVideo(size: CGSize(width: 160, height: 96), seconds: 4, fill: .noise, to: splitURL)
        let userURLs = ["b.mov", "c.mov", "d.mov"].map { directory.appendingPathComponent($0) }
        for url in userURLs {
            try Data("the user's video".utf8).write(to: url)
        }

        let viewModel = HomeViewModel(
            environment: makeHomeViewModelTestEnvironment(pendingSaveStore: FakePendingSaveStore())
        )
        viewModel.startFilesFlow(urls: [splitURL] + userURLs)
        try await waitForReadyToStartState(in: viewModel)
        try await waitForCondition(timeout: 2) { viewModel.fileCardSnapshots.count == 4 }

        var cuts = TaptionCutList(duration: 4)
        XCTAssertTrue(cuts.split(at: 2))
        viewModel.finishTrimEditor(
            TrimEditorTarget(id: splitURL.absoluteString, sourceURL: splitURL, displayName: "a-trip.mov", initialCuts: nil),
            cuts: cuts,
            mode: .separate
        )
        try await waitForCondition(timeout: 30) { viewModel.fileCardSnapshots.count == 5 }

        var random = PropertyRandom(seed: 0xDE1E)
        while viewModel.fileCardSnapshots.count > 1 {
            try await waitForReadyToStartState(in: viewModel)
            let card = random.element(of: viewModel.fileCardSnapshots)
            let url = try XCTUnwrap(URL(string: card.id))
            let before = viewModel.fileCardSnapshots.count
            viewModel.deleteQueueFile(id: card.id)
            XCTAssertEqual(viewModel.fileCardSnapshots.count, before - 1, card.fileName)
            for userURL in [splitURL] + userURLs {
                XCTAssertTrue(
                    FileManager.default.fileExists(atPath: userURL.path),
                    "Removing the card \(card.fileName) deleted \(userURL.lastPathComponent)"
                )
            }
            let isCut = url.lastPathComponent.hasPrefix("a-trip ")
            XCTAssertEqual(FileManager.default.fileExists(atPath: url.path), !isCut, card.fileName)
        }
    }

    /// AVFoundation's export state sequence can stop the app when a short export finishes while it is being read,
    /// which no test can trigger reliably, so the source is checked instead.
    func testAppNeverReadsTheExportStateSequence() throws {
        let appURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("TaptionEncoder")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: appURL, includingPropertiesForKeys: nil))
        var checked = 0
        for case let url as URL in files where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            XCTAssertFalse(text.contains(".states(updateInterval"), url.lastPathComponent)
            checked += 1
        }
        XCTAssertGreaterThan(checked, 0)
    }

    private func decodedVideoFrameCount(at url: URL) async throws -> Int {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        )
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var count = 0
        while let sample = output.copyNextSampleBuffer() {
            if CMSampleBufferGetImageBuffer(sample) != nil {
                count += 1
            }
        }
        XCTAssertEqual(reader.status, .completed)
        return count
    }
}

private struct ProUnlockedStoreForCutTests: LifetimeUnlockStoring {
    var isUnlocked: Bool { true }
    func setUnlocked(_ unlocked: Bool) {}
}

@MainActor
private final class SuspendedCutExporter: TaptionSourceTrimExporting {
    private var count = 0
    private var continuation: CheckedContinuation<Void, Never>?
    var waiting: Bool { continuation != nil }

    func exportTrimmedSource(from sourceURL: URL, ranges: [TaptionTimeRange], to outputURL: URL,
                             progress: @escaping @Sendable (Double) -> Void) async throws {
        count += 1
        if count == 2 {
            await withCheckedContinuation { continuation = $0 }
        } else if count > 2 {
            try await Task.sleep(for: .seconds(10))
        }
    }

    func finish() {
        continuation?.resume()
        continuation = nil
    }
}

private struct FailingSourceTrimExporter: TaptionSourceTrimExporting {
    static let message = "trim failed for the test"

    func exportTrimmedSource(
        from sourceURL: URL,
        ranges: [TaptionTimeRange],
        to outputURL: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        // A half-written copy is left behind, as a real failure can.
        try Data("partial".utf8).write(to: outputURL)
        throw TaptionVideoCoreError.exportFailed(Self.message)
    }
}

private final class SourceTrimRecordingEncoder: TaptionVideoEncoding, @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []

    var encodedSourceURLs: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return urls
    }

    func encode(
        plan: TaptionEncodingPlan,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionEncodingResult {
        lock.lock()
        if let sourceURL = plan.sourceURL { urls.append(sourceURL) }
        lock.unlock()
        return TaptionEncodingResult(
            planID: plan.id,
            temporaryOutputURL: plan.temporaryOutputURL ?? URL(fileURLWithPath: "/dev/null"),
            finalOutputURL: plan.finalOutputURL,
            usedBackend: .simulatedHardware,
            usedMode: .automatic
        )
    }

}

/// Cancels the task it is handed the first time it is told to.
private final class CancelOnProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Task<Void, Error>?
    var task: Task<Void, Error>? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
    func cancel() { task?.cancel() }
}

extension CodecRoutePlannerTests {
    func testTrimAndMergeRejectSourceAliasesWithoutDeletingFiles() async throws {
        let folder = try makeEvidenceDirectory(named: "ProtectedInputs")
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("camera.mov")
        let alias = folder.appendingPathComponent("alias.mov")
        let data = Data("protected".utf8)
        try data.write(to: source)
        try FileManager.default.linkItem(at: source, to: alias)
        do {
            try await AVFoundationSourceTrimExporter().exportTrimmedSource(
                from: source, ranges: [.init(start: 0, duration: 1)], to: alias, progress: { _ in })
            XCTFail("Expected a source alias error")
        } catch is TaptionVideoCoreError {}
        XCTAssertEqual(try Data(contentsOf: alias), data)
        do {
            try await VideoMerger.merge(urls: [source, source], to: alias, progress: { _ in })
            XCTFail("Expected a source alias error")
        } catch is TaptionVideoCoreError {}
        XCTAssertEqual(try Data(contentsOf: source), data)
        XCTAssertEqual(try Data(contentsOf: alias), data)
    }

    func testMergeCleanupDoesNotTouchAnotherPendingFile() throws {
        let folder = VideoMerger.workingDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let pending = folder.appendingPathComponent("pending.mov")
        try Data([1]).write(to: pending)
        VideoMerger.removeEmptyRunDirectory(for: pending)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pending.path))
        try FileManager.default.removeItem(at: pending)
        VideoMerger.removeEmptyRunDirectory(for: pending)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }
}
