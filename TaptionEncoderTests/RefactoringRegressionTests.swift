import CoreMedia
import VideoToolbox
import Foundation
import AVFoundation
import XCTest
@testable import Taption_Encoder

final class RefactoringRegressionTests: XCTestCase {
    func testRawTimelinePreservesCameraCadenceAndTrackOffset() {
        let duration = CMTime(value: 3001, timescale: 90_000)
        let start = CMTime(value: 120, timescale: 600)
        var timeline = SW_FrameTiming.CameraTimeline()
        for tick in [120, 140, 160, 181, 201, 221] {
            let pts = timeline.next(seconds: Double(tick) / 600, start: start, duration: duration)
            XCTAssertEqual(CMTimeCompare(pts, CMTime(value: Int64(tick), timescale: 600)), 0)
        }
        let end = CMTime(value: 221, timescale: 600)
        for (i, bad) in [Double.nan, -1, 0, 221.0 / 600].enumerated() {
            let pts = timeline.next(seconds: bad, start: start, duration: duration)
            XCTAssertEqual(CMTimeCompare(pts, CMTimeAdd(end, CMTimeMultiply(duration, multiplier: Int32(i+1)))), 0)
        }
        var rebased = SW_FrameTiming.CameraTimeline()
        XCTAssertEqual(rebased.next(seconds: 2, start: .zero, duration: duration), .zero)
        XCTAssertEqual(CMTimeCompare(rebased.next(seconds: 2.035, start: .zero, duration: duration),
                                     CMTime(value: 21, timescale: 600)), 0)
    }

    #if os(iOS)
    func testSoftwareChromaRespectsIndependentRowPadding() {
        let uv: [UInt8] = [1, 2, 3, 4, 99, 99, 5, 6, 7, 8, 99, 99]
        var u = [UInt8](repeating: 0, count: 6)
        var v = u
        let status = SoftwareHEVC.splitChroma(uv, 6, &u, &v, 3, 4, 4)
        XCTAssertEqual(status, 0)
        XCTAssertEqual(u, [1, 3, 0, 5, 7, 0])
        XCTAssertEqual(v, [2, 4, 0, 6, 8, 0])
    }

    func testSoftwareHEVCSeparatesMixedPrefixesWithoutSplittingEscapedPayloads() throws {
        let first: [UInt8] = [64, 1, 0, 0, 3, 1, 0, 1]
        let second: [UInt8] = [66, 1, 8]
        let third: [UInt8] = [68, 1]
        var stream: [UInt8] = [0, 0, 0, 1]
        stream += first
        stream += [0, 0, 1] + second
        stream += [0, 0, 0, 0, 1] + third
        let units = try SoftwareHEVC.splitAnnexB(stream)
        XCTAssertEqual(units.map { Array($0) }, [first, second, third])
        for invalid: [UInt8] in [[], [0, 1], [0, 0, 1, 64], [0, 0, 1, 0, 0, 1, 66, 1]] {
            XCTAssertThrowsError(try SoftwareHEVC.splitAnnexB(invalid))
        }
    }

    func testSoftwareHEVCPackagesDirectAVCCBlockBufferWithBigEndianLengths() throws {
        let vps: [UInt8] = [64, 1, 12, 1, 255]
        let idr: [UInt8] = [38, 1, 170, 187]
        let nonIdr: [UInt8] = [2, 1, 9]

        let syncUnits = try SoftwareHEVC.splitAnnexB([0, 0, 1] + vps + [0, 0, 0, 1] + idr)
        let syncResult = try SoftwareHEVC.makeAVCCBlockBuffer(from: syncUnits)
        XCTAssertTrue(syncResult.isSync)
        XCTAssertEqual(syncResult.length, 4 + vps.count + 4 + idr.count)

        var syncBytes = [UInt8](repeating: 0, count: syncResult.length)
        XCTAssertEqual(
            CMBlockBufferCopyDataBytes(syncResult.block, atOffset: 0, dataLength: syncResult.length, destination: &syncBytes),
            noErr
        )
        XCTAssertEqual(syncBytes, [0, 0, 0, UInt8(vps.count)] + vps + [0, 0, 0, UInt8(idr.count)] + idr)

        let interUnits = try SoftwareHEVC.splitAnnexB([0, 0, 1] + nonIdr)
        let interResult = try SoftwareHEVC.makeAVCCBlockBuffer(from: interUnits)
        XCTAssertFalse(interResult.isSync)
        var interBytes = [UInt8](repeating: 0, count: interResult.length)
        XCTAssertEqual(
            CMBlockBufferCopyDataBytes(interResult.block, atOffset: 0, dataLength: interResult.length, destination: &interBytes),
            noErr
        )
        XCTAssertEqual(interBytes, [0, 0, 0, UInt8(nonIdr.count)] + nonIdr)
    }

    func testSoftwareHEVCPacingCreditsSlowFramesAndDoesNotAccumulateDebt() {
        typealias Cooling = SoftwareHEVC.Cooling
        XCTAssertEqual(Cooling.policy(.nominal, seconds: 0, sinceLastStart: nil), .none)
        XCTAssertEqual(Cooling.policy(.nominal, seconds: 0, sinceLastStart: 0.5), .pace(milliseconds: 150))
        XCTAssertEqual(Cooling.policy(.nominal, seconds: 0, sinceLastStart: 0.625), .pace(milliseconds: 75))
        XCTAssertEqual(Cooling.policy(.nominal, seconds: 0, sinceLastStart: 1), .none)
        XCTAssertEqual(Cooling.policy(.fair, seconds: 0, sinceLastStart: 0.25), .pace(milliseconds: 650))
        XCTAssertEqual(Cooling.policy(.fair, seconds: 0, sinceLastStart: 1), .pace(milliseconds: 100))
        XCTAssertEqual(Cooling.policy(.fair, seconds: 0, sinceLastStart: 45), .none)
        XCTAssertEqual(Cooling.policy(.serious, seconds: 0, sinceLastStart: 0.5), .pace(milliseconds: 600))
        XCTAssertFalse(Cooling.pace(milliseconds: 100).waitUnlessCancelled(wait: { _ in false }, state: { .fair }))
    }

    func testSustainedHeatPacing() {
        typealias Cooling = SoftwareHEVC.Cooling
        let pace = Cooling.policy(.serious, seconds: 59, sinceLastStart: 1.5)
        XCTAssertEqual(pace, .pace(milliseconds: 250))
        XCTAssertEqual(Cooling.policy(.serious, seconds: 60, sinceLastStart: 0.1), .recover)
        XCTAssertEqual(Cooling.policy(.critical, seconds: 0, sinceLastStart: nil), .recover)

        var delays: [Int] = []
        func record(_ milliseconds: Int) -> Bool {
            delays.append(milliseconds)
            return true
        }
        XCTAssertTrue(Cooling.none.waitUnlessCancelled(wait: record, state: { .fair }))
        XCTAssertTrue(pace.waitUnlessCancelled(wait: record, state: { .serious }))
        XCTAssertEqual(delays, [250])
        delays.removeAll()
        XCTAssertTrue(Cooling.recover.waitUnlessCancelled(wait: record, state: { .serious }))
        XCTAssertEqual(delays, Array(repeating: 500, count: 90))
        delays.removeAll()
        XCTAssertTrue(Cooling.recover.waitUnlessCancelled(wait: record, state: { .fair }))
        XCTAssertEqual(delays, [500])
        XCTAssertFalse(Cooling.recover.waitUnlessCancelled(wait: { _ in false }, state: {
            XCTFail("Cancellation must interrupt the wait immediately")
            return .critical
        }))
    }

    func testFullSizeHEVCChecksPreparationAndPreservesSupportedDevices() {
        XCTAssertFalse(SoftwareHEVC.needsFallback(width: 4096, height: 2176) { _, _ in
            XCTFail("Standard dimensions must keep their existing path")
            return kVTParameterErr
        })
        XCTAssertTrue(SoftwareHEVC.needsFallback(width: 4112, height: 2176) { w, h in
            XCTAssertEqual(w, 4112)
            XCTAssertEqual(h, 2176)
            return kVTParameterErr
        })
        XCTAssertTrue(SoftwareHEVC.needsFallback(width: 2176, height: 4112) { _, _ in kVTParameterErr })
        XCTAssertFalse(SoftwareHEVC.needsFallback(width: 4112, height: 2176) { _, _ in noErr })
        XCTAssertFalse(SoftwareHEVC.needsFallback(width: 4112, height: 2176) { _, _ in kVTAllocationFailedErr })
    }
    #endif

    func testProResRetryRequiresUnsupportedAsset() {
        let retry = HW_AppleHEVCCodecAlgorithm.shouldRetryProResInSoftware
        let unsupported = NSError(domain: AVFoundationErrorDomain, code: -11838)
        XCTAssertTrue(retry(.proRes, unsupported))
        XCTAssertFalse(retry(.proResRaw, unsupported))
        XCTAssertFalse(retry(.h264, unsupported))
        XCTAssertFalse(retry(.proRes, NSError(domain: NSCocoaErrorDomain, code: -11838)))
        XCTAssertFalse(retry(.proRes, NSError(domain: AVFoundationErrorDomain, code: -11800)))
    }

    private func makePNGTestCore() -> TaptionVideoCore {
        TaptionVideoCore(services: TaptionVideoCoreServices(
            inspector: AVFoundationMediaInspector(),
            encoder: AVFoundationHEVCEncoderService(),
            storageChecker: FakeStorageChecker(),
            pendingSaveStore: FakePendingSaveStore(),
            saveGateAuthorizer: FakeAdGate()
        ))
    }

    func testPNGCursorAcceptsResolvedSourceDefaultsOnly() async throws {
        let source = try temporaryDirectory().appendingPathComponent("input.mov")
        let size = TaptionPixelSize(width: 320, height: 240)
        let asset = TaptionVideoAsset(
            displayName: source.lastPathComponent, location: .init(kind: .file, url: source),
            container: .mov, duration: 1,
            videoTrack: .init(codec: .pngVideo, naturalSize: size, displaySize: size,
                              nominalFrameRate: .init(numerator: 30), color: .init(primaries: .bt709))
        )
        let core = makePNGTestCore()
        let policy = TaptionOutputSelection().outputPolicy(for: asset)
        let job = try await core.prepareSingleAssetJob(
            asset: asset, sourceURL: source, temporaryOutputURL: source.deletingLastPathComponent().appendingPathComponent("out.mp4"),
            outputPolicy: policy, savePolicy: .init(destination: .temporaryOnly, saveGate: .none)
        )
        let resolved = job.plan.outputPolicy
        XCTAssertEqual(resolved.advancedOptions.resizeTo, size)
        XCTAssertNotNil(resolved.advancedOptions.color)
        XCTAssertEqual(SW_PNGVideoHEVCTranscoder.requestPolicy(for: job.plan), policy)
        let changes: [(inout TaptionAdvancedOutputOptions) -> Void] = [
            { $0.resizeTo = .init(width: 160, height: 120) },
            { $0.frameRate = .init(numerator: 24) },
            { $0.rotationDegrees = 90 },
            { $0.color = .init(primaries: .bt2020) }
        ]
        for change in changes {
            var plan = job.plan
            change(&plan.outputPolicy.advancedOptions)
            XCTAssertEqual(SW_PNGVideoHEVCTranscoder.requestPolicy(for: plan), plan.outputPolicy)
        }
    }

    // Ten grayscale bars encode the picture number, least significant bit on the left.
    // Counting alone misses an early repeated picture displacing the last one.
    func testMPEG1AndPNGPreserveEveryPicture() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires the device HEVC encoder.")
        #else
        let fixtures: [(TaptionVideoCodec, String, String, Bool)] = [
            (.mpeg1, "Numbered MPEG1", "avi", false),
            (.pngVideo, "Numbered PNG", "mov", false),
            (.pngVideo, "Numbered PNG", "avi", false),
            (.pngVideo, "Numbered PNG AAC", "mov", true)
        ]
        for (codec, name, ext, hasAudio) in fixtures {
            let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: ext))
            let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
            defer { try? FileManager.default.removeItem(at: output) }
            if codec == .pngVideo {
                let core = makePNGTestCore()
                let input = try await core.services.inspector.inspectVideo(at: source)
                let job = try await core.prepareSingleAssetJob(
                    asset: input, sourceURL: source, temporaryOutputURL: output,
                    outputPolicy: TaptionOutputSelection().outputPolicy(for: input),
                    savePolicy: .init(destination: .temporaryOnly, saveGate: .none)
                )
                XCTAssertEqual(job.plan.codecRoute?.sourceCodec, .pngVideo)
                XCTAssertNotNil(job.plan.outputPolicy.advancedOptions.resizeTo)
                let result = try await core.encodePreparedJob(job, progress: { _ in })
                XCTAssertEqual(result.usedBackend, .appleAVAssetExport, "PNG sample cursor was bypassed for \(name).\(ext)")
            } else {
                let request = TaptionCodecTranscodeRequest(
                    sourceURL: source,
                    outputURL: output,
                    route: TaptionCodecRoute(sourceCodec: codec, outputCodec: .hevc),
                    options: TaptionCodecTranscodeOptions(
                        outputPolicy: TaptionVideoOutputPolicy(videoCodec: .hevc, container: .mp4),
                        preserveAudioWhenPossible: hasAudio
                    )
                )
                _ = try await TaptionCodecTranscodingRegistry.live.transcode(
                    request: request, executionKind: .mixed, progress: { _ in }
                )
            }
            let asset = AVURLAsset(url: output)
            let audio = try await asset.loadTracks(withMediaType: .audio)
            XCTAssertEqual(audio.count, hasAudio ? 1 : 0)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            let reader = try AVAssetReader(asset: asset)
            let stream = AVAssetReaderTrackOutput(
                track: try XCTUnwrap(tracks.first),
                outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            )
            reader.add(stream)
            XCTAssertTrue(reader.startReading())
            var numbers: [Int] = []
            while let sample = stream.copyNextSampleBuffer() {
                if codec == .pngVideo {
                    // MOV uses 512/15360 s per sample. AVI uses one nonempty slot per 20 ticks at 600 Hz.
                    XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(sample).seconds,
                                   Double(numbers.count) / 30, accuracy: 0.001, "\(name).\(ext)")
                }
                let image = try XCTUnwrap(CMSampleBufferGetImageBuffer(sample))
                guard CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else {
                    return XCTFail("Cannot read picture in \(name)")
                }
                defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
                let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(image)).assumingMemoryBound(to: UInt8.self)
                let row = (CVPixelBufferGetHeight(image) / 2) * CVPixelBufferGetBytesPerRow(image)
                var number = 0
                for bit in 0..<10 {
                    let x = (2 * bit + 1) * CVPixelBufferGetWidth(image) / 20
                    if bytes[row + 4 * x + 1] > 125 { number |= 1 << bit }
                }
                numbers.append(number)
            }
            XCTAssertEqual(reader.status, .completed)
            XCTAssertEqual(numbers, Array(0..<32), "\(name).\(ext)")
        }
        #endif
    }

    func testMPEGDefersOnlySingleSlotGapsUntilAnotherPictureArrives() {
        for codec in [TaptionVideoCodec.mpeg1, .mpeg2] {
            XCTAssertTrue(SW_ClockFreeDecode.deferSingleGap(codec, slots: 1))
            XCTAssertFalse(SW_ClockFreeDecode.deferSingleGap(codec, slots: 2))
            XCTAssertFalse(SW_ClockFreeDecode.deferSingleGap(codec, slots: 0))
        }
        XCTAssertFalse(SW_ClockFreeDecode.deferSingleGap(.vp8, slots: 1))
    }

    func testPNGFramesAreNotVideoFields() {
        XCTAssertFalse(SW_ClockFreeDecode.needsDeinterlacing(.pngVideo, detected: true))
        XCTAssertTrue(SW_ClockFreeDecode.needsDeinterlacing(.mpeg2, detected: true))
        XCTAssertFalse(SW_ClockFreeDecode.needsDeinterlacing(.mpeg2, detected: false))
    }

    func testPacedRetryRejectsShortOutputEvenWithinDurationTolerance() throws {
        let output = try temporaryDirectory().appendingPathComponent("retry.mov")
        try Data([1]).write(to: output)
        for count in [46, 47] {
            try SW_AV1HEVCTranscoder.checkPictureFloor(written: count, minimum: 46, output: output)
            XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
        }
        for count in [34, 45] {
            try Data([1]).write(to: output)
            XCTAssertThrowsError(try SW_AV1HEVCTranscoder.checkPictureFloor(written: count, minimum: 46, output: output)) {
                XCTAssertTrue(SW_AV1HEVCTranscoder.isCutShortVideo($0 as NSError))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        }
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("BOKKI-Refactor-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func state(_ output: URL) -> TaptionPendingSaveState {
        TaptionPendingSaveState(planID: UUID(), temporaryOutputURL: output,
                                saveDestination: .temporaryOnly, requiresRewardedAd: false)
    }

    func testRepeatedTemporaryCleanupPreservesDirectoriesAndReportsErrors() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("retry.mp4")
        try Data([1]).write(to: file)
        XCTAssertThrowsError(try MediaFileIdentity.removeTemporaryFileIfPresent(folder))
        XCTAssertEqual(try Data(contentsOf: file), Data([1]))
        try MediaFileIdentity.removeTemporaryFileIfPresent(file)
        try MediaFileIdentity.removeTemporaryFileIfPresent(file)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testEncoderRejectsSourceAsTemporaryOutputBeforeChangingBytes() async throws {
        let source = try temporaryDirectory().appendingPathComponent("source.mp4")
        let original = Data("original-video-do-not-remove".utf8)
        try original.write(to: source)
        let asset = TaptionVideoAsset(displayName: "source.mp4", location: .init(kind: .file, url: source),
            container: .mp4, duration: 1, videoTrack: .init(codec: .h264,
                naturalSize: .init(width: 64, height: 64), displaySize: .init(width: 64, height: 64)))
        let plan = TaptionEncodingPlanner.makeSingleAssetPlan(asset: asset, sourceURL: source,
            temporaryOutputURL: source, outputPolicy: .init(videoCodec: .hevc, container: .mp4),
            savePolicy: .init(destination: .temporaryOnly, saveGate: .none))
        do { _ = try await AVFoundationHEVCEncoderService().encode(plan: plan, progress: { _ in }); XCTFail("Aliased output accepted") }
        catch { XCTAssertTrue(error.localizedDescription.contains("separate local file")) }
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testOutputSafetyRejectsSymlinkAndHardLinkAliases() throws {
        let root = try temporaryDirectory(), source = root.appendingPathComponent("source.mp4")
        try Data("source".utf8).write(to: source)
        XCTAssertThrowsError(try MediaFileIdentity.validateEncodingOutput(source: source, temporary: root))
        let symlink = root.appendingPathComponent("symbolic.mp4"), hardlink = root.appendingPathComponent("hard.mp4")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: source)
        try FileManager.default.linkItem(at: source, to: hardlink)
        XCTAssertThrowsError(try MediaFileIdentity.validateEncodingOutput(source: source, temporary: symlink))
        XCTAssertThrowsError(try MediaFileIdentity.validateEncodingOutput(source: source, temporary: hardlink))
        XCTAssertNoThrow(try MediaFileIdentity.validateEncodingOutput(source: source, temporary: root.appendingPathComponent("output.mp4")))
        XCTAssertEqual(try Data(contentsOf: source), Data("source".utf8))
    }

    func testResetCleanupKeepsNewOutputAndItsManifest() async throws {
        let root = try temporaryDirectory()
        let old = state(root.appendingPathComponent("old.mp4")), new = state(root.appendingPathComponent("new.mp4"))
        try Data("old".utf8).write(to: old.temporaryOutputURL)
        let store = FilePendingSaveStore(fileURL: root.appendingPathComponent("manifest.json"), recoveryDirectoryURL: root)
        try await store.savePendingState(old)
        let captured = [old]
        try Data("new".utf8).write(to: new.temporaryOutputURL)
        try await store.savePendingState(new)
        await PendingSaveCleanup.removeCapturedStates(captured, from: store)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.temporaryOutputURL.path))
        XCTAssertEqual(try Data(contentsOf: new.temporaryOutputURL), Data("new".utf8))
        let remaining = try await store.loadPendingStates()
        XCTAssertEqual(remaining.map(\.id), [new.id])
    }

    func testCleanupPreservesVideoWhenManifestRemovalFails() async throws {
        let output = try temporaryDirectory().appendingPathComponent("pending.mp4")
        try Data("preserved".utf8).write(to: output)
        await PendingSaveCleanup.removeCapturedStates([state(output)], from: RejectingPendingSaveStore())
        XCTAssertEqual(try Data(contentsOf: output), Data("preserved".utf8))
    }

    func testPendingRecoveryPreservesManifestOnTransientReadFailure() async throws {
        let root = try temporaryDirectory(), manifest = root.appendingPathComponent("manifest.json")
        let pending = state(root.appendingPathComponent("pending.mp4"))
        let writer = FilePendingSaveStore(fileURL: manifest)
        try await writer.savePendingState(pending)
        let before = try Data(contentsOf: manifest)
        let blocked = FilePendingSaveStore(fileURL: manifest, isRegularFile: { _ in throw CocoaError(.fileReadNoPermission) })
        do { _ = try await blocked.loadPendingStates(); XCTFail("Read failure treated as missing video") } catch {}
        XCTAssertEqual(try Data(contentsOf: manifest), before)
    }

    func testPendingRecoveryRebasesExistingFileAndDropsOnlyMissingEntries() async throws {
        let root = try temporaryDirectory(), output = root.appendingPathComponent("pending.mp4")
        try Data("encoded".utf8).write(to: output)
        let store = FilePendingSaveStore(fileURL: root.appendingPathComponent("manifest.json"), recoveryDirectoryURL: root)
        let recoverable = state(root.appendingPathComponent("obsolete-container/pending.mp4"))
        try await store.savePendingState(recoverable)
        try await store.savePendingState(state(root.appendingPathComponent("missing.mp4")))
        let loaded = try await store.loadPendingStates()
        XCTAssertEqual(loaded.map(\.id), [recoverable.id])
        XCTAssertEqual(loaded.first?.temporaryOutputURL, output)
        let reloaded = try await store.loadPendingStates()
        XCTAssertEqual(reloaded, loaded)
    }

    func testPendingRecoveryDoesNotTreatDirectoryAsVideo() async throws {
        let root = try temporaryDirectory()
        let store = FilePendingSaveStore(fileURL: root.appendingPathComponent("manifest.json"), recoveryDirectoryURL: root)
        try await store.savePendingState(state(root))
        let loaded = try await store.loadPendingStates()
        XCTAssertTrue(loaded.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.path))
    }

    func testScopeOwnerDeduplicatesAliasesAndBalancesShutdown() {
        let source = URL(fileURLWithPath: "/tmp/folder/video.mp4")
        var starts = 0, stops = 0
        var owner: SecurityScopedAccessStore? = .init(start: { _ in starts += 1; return true }, stop: { _ in stops += 1 })
        XCTAssertTrue(owner!.acquire(source))
        XCTAssertTrue(owner!.acquire(URL(fileURLWithPath: "/tmp/folder/../folder/video.mp4")))
        XCTAssertEqual(starts, 1)
        owner!.releaseAll(); owner!.releaseAll()
        XCTAssertEqual(stops, 1)
        owner!.acquire(source); owner = nil
        XCTAssertEqual(starts, 2); XCTAssertEqual(stops, 2)
    }

    @MainActor
    func testUnavailableAdPollingDoesNotRetainReleasedHomeModel() async throws {
        let service = UnavailableStarEarningService()
        var environment = AppEnvironment.phase0
        environment.starWalletStore = FakeStarWalletStore()
        environment.starEarningService = service
        var model: HomeViewModel? = HomeViewModel(environment: environment)
        await model?.refreshStarsIfNeeded()
        for _ in 0..<50 {
            if await service.numberOfCalls() >= 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let calls = await service.numberOfCalls()
        XCTAssertGreaterThanOrEqual(calls, 2, "Polling must begin before lifetime assertion")
        weak var releasedModel = model
        model = nil
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertNil(releasedModel, "The long-lived ad poll must not retain its model across sleep/await")
    }

    func testFailedScopeIsNeverReleased() {
        var stops = 0
        let owner = SecurityScopedAccessStore(start: { _ in false }, stop: { _ in stops += 1 })
        XCTAssertFalse(owner.acquire(URL(fileURLWithPath: "/tmp/denied")))
        owner.releaseAll()
        XCTAssertEqual(stops, 0)
    }

    func testMetadataCacheEvictsLeastRecentlyUsedAndInvalidatesChanges() {
        let fingerprint = TaptionMediaFingerprint(fileSize: 8)
        func asset(_ number: Int) -> TaptionVideoAsset {
            let url = URL(fileURLWithPath: "/tmp/\(number).mp4")
            return .init(displayName: url.lastPathComponent, location: .init(kind: .file, url: url),
                         container: .mp4, duration: 1, fingerprint: fingerprint)
        }
        let one = asset(1), two = asset(2), three = asset(3)
        var cache = TaptionInspectedMediaCache(capacity: 2)
        let first = one.location.url!, second = two.location.url!, third = three.location.url!
        cache.store(one, for: first); cache.store(two, for: second)
        XCTAssertEqual(cache.asset(for: first, currentFingerprint: fingerprint), one)
        cache.store(three, for: third)
        XCTAssertNil(cache.asset(for: second, currentFingerprint: fingerprint))
        XCTAssertEqual(cache.asset(for: third, currentFingerprint: fingerprint), three)
        XCTAssertNil(cache.asset(for: first, currentFingerprint: .init(fileSize: 9)))
        XCTAssertNil(cache.asset(for: first, currentFingerprint: fingerprint))
    }

    func testBookmarkStoreRenewsStalePrunesInvalidAndDeduplicatesGrants() throws {
        let suite = "BOKKI-Bookmarks-\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let folder = URL(fileURLWithPath: "/tmp/videos", isDirectory: true)
        let stale = Data([1]), fresh = Data([2]), invalid = Data([3])
        defaults.set([stale, invalid, stale], forKey: PreviewFolderBookmarkStore.key)
        let store = PreviewFolderBookmarkStore(defaults: defaults, resolve: { data in
            data == invalid ? .missing : .resolved(.init(url: folder, isStale: data == stale))
        }, create: { _ in fresh })
        XCTAssertEqual(store.folders(containing: folder.appendingPathComponent("video.mp4")), [folder])
        XCTAssertEqual(defaults.array(forKey: PreviewFolderBookmarkStore.key) as? [Data], [fresh])
        XCTAssertTrue(store.folders(containing: URL(fileURLWithPath: "/tmp/videos-other/video.mp4")).isEmpty)
        store.remember(folder)
        XCTAssertEqual(defaults.array(forKey: PreviewFolderBookmarkStore.key) as? [Data], [fresh])
    }

    func testBookmarkStoreKeepsGrantsOnUnmountedVolumes() throws {
        let suite = "BOKKI-Bookmarks-\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let local = URL(fileURLWithPath: "/tmp/videos", isDirectory: true)
        let usb = URL(fileURLWithPath: "/tmp/new-folder", isDirectory: true)
        let localData = Data([1]), unplugged = Data([2]), newData = Data([3])
        defaults.set([localData, unplugged], forKey: PreviewFolderBookmarkStore.key)
        var volumeMounted = false
        let store = PreviewFolderBookmarkStore(defaults: defaults, resolve: { data in
            switch data {
            case localData: return .resolved(.init(url: local, isStale: false))
            case unplugged: return volumeMounted ? .resolved(.init(url: usb, isStale: false)) : .unavailable
            default: return .resolved(.init(url: URL(fileURLWithPath: "/tmp/new", isDirectory: true), isStale: false))
            }
        }, create: { _ in newData })
        XCTAssertEqual(store.authorizedFolders(), [local])
        XCTAssertEqual(defaults.array(forKey: PreviewFolderBookmarkStore.key) as? [Data], [localData, unplugged],
                       "Reading while the volume is away must not drop its grant")
        XCTAssertTrue(store.remember(URL(fileURLWithPath: "/tmp/new", isDirectory: true)))
        XCTAssertEqual(defaults.array(forKey: PreviewFolderBookmarkStore.key) as? [Data], [newData, localData, unplugged])
        volumeMounted = true
        XCTAssertEqual(store.authorizedFolders().last, usb)
    }

    func testBookmarkOutcomeOnlyPrunesDefinitiveMissingFiles() {
        let noData = Data()
        let missing = NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError)
        let noPermission = NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
        let posix = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))
        guard case .missing = PreviewFolderBookmarkStore.outcome(for: missing, bookmark: noData) else {
            return XCTFail("A missing file on an undeterminable volume is definitive")
        }
        let corrupt = NSError(domain: NSCocoaErrorDomain, code: NSFileReadCorruptFileError)
        guard case .missing = PreviewFolderBookmarkStore.outcome(for: corrupt, bookmark: Data([0xff])) else {
            return XCTFail("Bytes that are not a bookmark can never resolve, so the grant goes")
        }
        guard case .unavailable = PreviewFolderBookmarkStore.outcome(for: noPermission, bookmark: noData),
              case .unavailable = PreviewFolderBookmarkStore.outcome(for: posix, bookmark: noData) else {
            return XCTFail("Other errors keep the grant")
        }
    }

    func testPhotoImportSweepKeepsOnlyReferencedImports() throws {
        let tmp = try temporaryDirectory(), fm = FileManager.default
        let photos = tmp.appendingPathComponent(PhotoImportStorage.photoImportsFolderName, isDirectory: true)
        let albums = tmp.appendingPathComponent(PhotoImportStorage.albumImportsFolderName, isDirectory: true)
        let keptAlbum = albums.appendingPathComponent("A/1", isDirectory: true)
        let staleAlbum = albums.appendingPathComponent("B/2", isDirectory: true)
        for dir in [photos, keptAlbum, staleAlbum] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        let keptPhoto = photos.appendingPathComponent("x_kept.mov"), stalePhoto = photos.appendingPathComponent("y_old.mov")
        let keptAlbumFile = keptAlbum.appendingPathComponent("clip.mov")
        for file in [keptPhoto, stalePhoto, keptAlbumFile, staleAlbum.appendingPathComponent("old.mov")] {
            XCTAssertTrue(fm.createFile(atPath: file.path, contents: Data([0])))
        }
        let removed = PhotoImportStorage.sweepStaleImports(keeping: [keptPhoto, keptAlbumFile], temporaryDirectory: tmp)
        XCTAssertEqual(Set(removed.map(\.lastPathComponent)), ["y_old.mov", "B"])
        XCTAssertTrue(fm.fileExists(atPath: keptPhoto.path))
        XCTAssertTrue(fm.fileExists(atPath: keptAlbumFile.path))
        XCTAssertFalse(fm.fileExists(atPath: albums.appendingPathComponent("B").path))
        XCTAssertTrue(PhotoImportStorage.sweepStaleImports(keeping: [], temporaryDirectory: tmp.appendingPathComponent("none")).isEmpty)
    }

    func testPhotoImportSpaceCheckAndAdoptMovesWithoutLeavingCopies() throws {
        let tmp = try temporaryDirectory()
        XCTAssertThrowsError(try PhotoImportStorage.ensureSpace(forBytes: 20 << 30, at: tmp, available: { _ in 10 << 30 }))
        XCTAssertNoThrow(try PhotoImportStorage.ensureSpace(forBytes: 1 << 30, at: tmp, available: { _ in 10 << 30 }))
        XCTAssertNoThrow(try PhotoImportStorage.ensureSpace(forBytes: .max, at: tmp, available: { _ in nil }))
        let source = tmp.appendingPathComponent("received.mov"), destination = tmp.appendingPathComponent("imported.mov")
        XCTAssertTrue(FileManager.default.createFile(atPath: source.path, contents: Data([1, 2, 3])))
        try PhotoImportStorage.adopt(source, to: destination)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path), "The system copy is moved, not duplicated")
        XCTAssertEqual(try Data(contentsOf: destination), Data([1, 2, 3]))
        XCTAssertThrowsError(try PhotoImportStorage.adopt(source, to: tmp.appendingPathComponent("never.mov")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmp.appendingPathComponent("never.mov").path))
    }

    func testStorageBudgetSaturatesAndRejectsNegativeEstimates() {
        XCTAssertEqual(StorageByteBudget.workingBytes(source: .max, output: .max), .max)
        XCTAssertEqual(StorageByteBudget.workingBytes(source: -50, output: -20), 272 * 1024 * 1024)
        XCTAssertEqual(StorageByteBudget.workingBytes(source: 1000 * 1024 * 1024, output: 200 * 1024 * 1024), 1200 * 1024 * 1024)
    }

    func testCapacityProbeUsesExistingOutputVolumeAncestor() throws {
        let root = try temporaryDirectory()
        XCTAssertEqual(FileSystemStorageChecker.existingAncestor(of: root.appendingPathComponent("not-created/yet")), root)
    }

    func testMalformedMediaNumbersDoNotTrapOrCreateInvalidSeek() {
        for seconds in [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude] {
            XCTAssertEqual(MediaDisplayFormatting.time(seconds), "--:--")
        }
        XCTAssertEqual(MediaDisplayFormatting.time(3661), "1:01:01")
        XCTAssertEqual(MediaDisplayFormatting.time(-5), "00:00")
        XCTAssertEqual(MediaDisplayFormatting.byteCount(-1), "Unknown size")
        XCTAssertEqual(MediaDisplayFormatting.frameRate(.init(numerator: Int.max)), "Unknown fps")
        XCTAssertNil(QueuePreviewPlaybackMath.clampedSeekSeconds(5, duration: .infinity))
        XCTAssertNil(QueuePreviewPlaybackMath.clampedSeekSeconds(.nan, duration: 10))
        XCTAssertEqual(QueuePreviewPlaybackMath.clampedSeekSeconds(80, duration: 30), 30)
        XCTAssertEqual(QueuePreviewPlaybackMath.clampedSeekSeconds(-5, duration: 30), 0)
        XCTAssertEqual(QueuePreviewPlaybackMath.verticalAdjustmentDelta(translation: .nan, containerHeight: 100), 0)
        XCTAssertEqual(QueuePreviewPlaybackMath.verticalAdjustmentDelta(translation: 10000, containerHeight: 100), -1)
        XCTAssertEqual(QueuePreviewPlaybackMath.horizontalDragPosition(startPosition: 0.5, translation: 10, containerWidth: .infinity), 0.5)
    }

    func testPreviewVerticalGesturesUseSideStripsAndAWideMiddle() {
        // An iPhone-wide player: 15% strips on each side, the middle 70% closes.
        let size = CGSize(width: 400, height: 800)
        for y in [CGFloat(-100), 100] {
            let drag = CGSize(width: 4, height: y)
            XCTAssertEqual(QueuePreviewSurfaceGesturePolicy.verticalAction(start: CGPoint(x: 59, y: 400), translation: drag, size: size), .brightness)
            for x in [CGFloat(61), 100, 200, 300, 339] {
                XCTAssertEqual(QueuePreviewSurfaceGesturePolicy.verticalAction(start: CGPoint(x: x, y: 400), translation: drag, size: size), .close)
            }
            XCTAssertEqual(QueuePreviewSurfaceGesturePolicy.verticalAction(start: CGPoint(x: 341, y: 400), translation: drag, size: size), .volume)
        }
        // Narrow players keep a 56 pt strip; a tiny one never lets the strips cover the middle.
        XCTAssertEqual(QueuePreviewSurfaceGesturePolicy.edgeWidth(for: CGSize(width: 300, height: 800)), 56)
        XCTAssertEqual(QueuePreviewSurfaceGesturePolicy.edgeWidth(for: CGSize(width: 120, height: 200)), 40)
    }

    func testPreviewBrightnessRestoresTheValueFromBeforeTheFirstSwipe() {
        var screen: CGFloat = 0.4
        let brightness = QueuePreviewScreenBrightness(read: { screen }, write: { screen = $0 })

        brightness.restore()
        XCTAssertEqual(screen, 0.4, "restore without a swipe must not touch the screen")

        brightness.set(0.9)
        brightness.set(1.7)
        XCTAssertEqual(screen, 1, "values are clamped to 0...1")
        XCTAssertEqual(brightness.originalBrightness, 0.4)

        brightness.restore()
        XCTAssertEqual(screen, 0.4)
        XCTAssertNil(brightness.originalBrightness)

        screen = 0.6
        brightness.set(0.1)
        brightness.restore()
        XCTAssertEqual(screen, 0.6, "a later preview remembers the brightness it started from")

        // Leaving the app (Home, lock) gives the system brightness back; returning re-applies the choice.
        screen = 0.5
        brightness.set(0.05)
        brightness.suspend()
        XCTAssertEqual(screen, 0.5, "the system brightness is back while the app is inactive")
        brightness.resume()
        XCTAssertEqual(screen, 0.05, "the preview's brightness returns with the preview")
        brightness.restore()
        XCTAssertEqual(screen, 0.5)
        brightness.suspend()
        brightness.resume()
        XCTAssertEqual(screen, 0.5, "nothing to resume once the preview has closed")
    }

    func testScopeHandoffRetainsSharedFolderAndAcquiresBeforeReleasing() {
        let folder = URL(fileURLWithPath: "/granted/folder", isDirectory: true)
        let file = folder.appendingPathComponent("movie.mp4")
        let other = URL(fileURLWithPath: "/another/movie.mp4")
        var events: [String] = []
        let scopes = SecurityScopedAccessStore(start: { events.append("start:" + $0.path); return true },
            stop: { events.append("stop:" + $0.path) })
        scopes.acquire(folder)
        scopes.replace(with: [folder, file, folder])
        XCTAssertEqual(events, ["start:" + folder.path, "start:" + file.path])
        XCTAssertTrue(scopes.contains(folder))
        scopes.replace(with: [other])
        XCTAssertEqual(events[2], "start:" + other.path)
        XCTAssertFalse(scopes.contains(folder))
        XCTAssertFalse(scopes.contains(file))
        XCTAssertTrue(scopes.contains(other))
        scopes.replace(with: [])
        XCTAssertEqual(scopes.count, 0)
        XCTAssertEqual(events.filter { $0.hasPrefix("start:") }.count, events.filter { $0.hasPrefix("stop:") }.count)
    }

    func testPreviewCloseRequiresEnoughDownwardTravelInPortraitAndLandscape() {
        for (size, threshold) in [(CGSize(width: 300, height: 800), CGFloat(96)),
                                  (CGSize(width: 800, height: 300), 72),
                                  (CGSize(width: 1000, height: 1400), 120)] {
            XCTAssertFalse(QueuePreviewSurfaceGesturePolicy.shouldClose(translation: CGSize(width: 0, height: threshold - 1), size: size))
            XCTAssertTrue(QueuePreviewSurfaceGesturePolicy.shouldClose(translation: CGSize(width: 5, height: threshold), size: size))
            XCTAssertFalse(QueuePreviewSurfaceGesturePolicy.shouldClose(translation: CGSize(width: 0, height: -threshold * 2), size: size))
            XCTAssertFalse(QueuePreviewSurfaceGesturePolicy.shouldClose(translation: CGSize(width: threshold, height: threshold), size: size))
            XCTAssertFalse(QueuePreviewSurfaceGesturePolicy.shouldClose(translation: .zero, size: size))
        }
    }

    func testPreviewVerticalPolicyIgnoresTapJitterAndHorizontalNavigation() {
        for translation in [CGSize.zero, CGSize(width: 0, height: 17), CGSize(width: -100, height: 5),
                            CGSize(width: 100, height: 80), CGSize(width: 30, height: 30)] {
            XCTAssertNil(QueuePreviewSurfaceGesturePolicy.verticalAction(start: CGPoint(x: 150, y: 400), translation: translation, size: CGSize(width: 300, height: 800)))
        }
    }

    func testPreviewSurfaceGestureExcludesVisibleFooterTimelineAndBanner() {
        let size = CGSize(width: 300, height: 800)
        for point in [CGPoint(x: 150, y: 30), CGPoint(x: 150, y: 650), CGPoint(x: 50, y: 750)] {
            XCTAssertFalse(QueuePreviewSurfaceGesturePolicy.canStart(start: point, size: size, excludedFrames: [CGRect(x: 0, y: 0, width: 300, height: 80), CGRect(x: 0, y: 640, width: 300, height: 160)]))
            XCTAssertTrue(QueuePreviewSurfaceGesturePolicy.canStart(start: point, size: size, excludedFrames: []))
        }
        XCTAssertTrue(QueuePreviewSurfaceGesturePolicy.canStart(start: CGPoint(x: 150, y: 400), size: size, excludedFrames: [CGRect(x: 0, y: 0, width: 300, height: 124), CGRect(x: 0, y: 606, width: 300, height: 194)]))
    }

    func testPreviewSurfaceGestureRejectsInvalidGeometry() {
        let valid = CGSize(width: 300, height: 800), down = CGSize(width: 0, height: 150)
        for point in [CGPoint(x: -1, y: 400), CGPoint(x: 301, y: 400), CGPoint(x: 150, y: -1),
                      CGPoint(x: CGFloat.nan, y: 400), CGPoint(x: 150, y: CGFloat.infinity)] {
            XCTAssertNil(QueuePreviewSurfaceGesturePolicy.verticalAction(start: point, translation: down, size: valid))
            XCTAssertFalse(QueuePreviewSurfaceGesturePolicy.canStart(start: point, size: valid, excludedFrames: []))
        }
        for size in [CGSize.zero, CGSize(width: -100, height: 800), CGSize(width: CGFloat.infinity, height: 800), CGSize(width: 300, height: CGFloat.nan)] {
            XCTAssertNil(QueuePreviewSurfaceGesturePolicy.verticalAction(start: CGPoint(x: 150, y: 400), translation: down, size: size))
            XCTAssertFalse(QueuePreviewSurfaceGesturePolicy.shouldClose(translation: down, size: size))
        }
        XCTAssertFalse(QueuePreviewSurfaceGesturePolicy.shouldClose(translation: CGSize(width: CGFloat.nan, height: 200), size: valid))
        XCTAssertFalse(QueuePreviewSurfaceGesturePolicy.shouldClose(translation: CGSize(width: 0, height: CGFloat.infinity), size: valid))
    }

    @MainActor
    func testPreviewSideLevelAdjustmentRaisesUpAndLowersDown() {
        XCTAssertEqual(QueuePreviewPlaybackMath.verticalAdjustmentDelta(translation: -200, containerHeight: 800), 0.25)
        XCTAssertEqual(QueuePreviewPlaybackMath.verticalAdjustmentDelta(translation: 200, containerHeight: 800), -0.25)
        XCTAssertEqual(QueuePreviewSystemVolumeController.clampedVolume(-0.5), 0)
        XCTAssertEqual(QueuePreviewSystemVolumeController.clampedVolume(1.5), 1)
    }

    func testDuplicateSelectionBuildsOneQueueEntryWithoutCrashing() {
        let url = URL(fileURLWithPath: "/tmp/folder/video.mp4")
        let alias = URL(fileURLWithPath: "/tmp/folder/../folder/video.mp4")
        let batch = FolderEncodingBatch(folderName: "Selection", sourceKind: .files, fileURLs: [url, alias, url])
        XCTAssertEqual(batch.fileURLs, [url]); XCTAssertEqual(batch.itemStates.count, 1)
        XCTAssertEqual(batch.cardSnapshots().count, 1)
    }

    func testSoftwareFrameTimingStaysWithinOneFrameAfterAnHour() {
        let frameIndex = 107_892 // about one hour at 29.97 fps
        for (numerator, denominator) in [(30_000, 1_001), (24_000, 1_001), (60_000, 1_001), (25, 1), (30, 1)] {
            let fps = Double(numerator) / Double(denominator)
            let duration = SW_FrameTiming.frameDuration(framesPerSecond: fps)
            let pts = SW_FrameTiming.presentationTime(frameIndex: frameIndex, frameDuration: duration)
            let trueSeconds = Double(frameIndex) * Double(denominator) / Double(numerator)
            XCTAssertLessThan(abs(pts.seconds - trueSeconds), 1 / fps, "\(numerator)/\(denominator)")
        }
        XCTAssertEqual(SW_FrameTiming.frameDuration(framesPerSecond: 29.97), CMTime(value: 1_001, timescale: 30_000))
        XCTAssertEqual(SW_FrameTiming.frameDuration(framesPerSecond: 23.976), CMTime(value: 1_001, timescale: 24_000))
        XCTAssertEqual(SW_FrameTiming.frameDuration(framesPerSecond: 25), CMTime(value: 3_600, timescale: 90_000))
        // The old 1/600 tick rounded 29.97 to 30 and ran 3.6 s ahead after an hour.
        let legacy = CMTimeMultiply(CMTime(seconds: 1_001.0 / 30_000.0, preferredTimescale: 600), multiplier: Int32(frameIndex))
        XCTAssertGreaterThan(abs(legacy.seconds - Double(frameIndex) * 1_001 / 30_000), 3)
    }

    func testSoftwareFrameHoldIsCappedAtTwoSecondsOrTenPercentOfDecodedFrames() {
        let thirty = SW_FrameTiming.frameDuration(framesPerSecond: 30)
        XCTAssertEqual(SW_FrameTiming.maximumHeldFrameCount(decodedFrameCount: 100, frameDuration: thirty), 60)
        XCTAssertEqual(SW_FrameTiming.maximumHeldFrameCount(decodedFrameCount: 10_000, frameDuration: thirty), 1_000)
        let ntsc = SW_FrameTiming.frameDuration(framesPerSecond: 30_000.0 / 1_001.0)
        XCTAssertEqual(SW_FrameTiming.maximumHeldFrameCount(decodedFrameCount: 0, frameDuration: ntsc), 60)
        XCTAssertEqual(SW_FrameTiming.maximumHeldFrameCount(decodedFrameCount: 50, frameDuration: .invalid), 60)
        // A one-minute TS whose header claims 26 hours may only gain 180 held frames, not 2.8 million.
        let corruptExpected = 26 * 3_600 * 30
        let heldTarget = min(corruptExpected, 1_800 + SW_FrameTiming.maximumHeldFrameCount(
            decodedFrameCount: 1_800, frameDuration: thirty))
        XCTAssertEqual(heldTarget, 1_980)
    }

    /// The bridge reports once per written frame; unthrottled that redraws the screen hundreds of times a second (P2-10).
    func testBridgeProgressHandlerThrottlesPerFrameReports() {
        var received: [Double] = []
        let handler = SW_FFmpegDecodeBridgeFallbackTranscoder.makeProgressHandler { received.append($0.fractionCompleted) }

        let startedAt = Date()
        for frame in 1...3_000 {
            handler(Double(frame) / 3_000)
        }

        // A 1% step allows about 100 updates, plus one per half second if the machine is very slow.
        let allowed = 105 + Int(Date().timeIntervalSince(startedAt) / 0.5)
        XCTAssertLessThanOrEqual(received.count, allowed)
        XCTAssertGreaterThan(received.count, 50)
        XCTAssertEqual(received, received.sorted())
        XCTAssertEqual(received.last ?? 0, 0.99, accuracy: 0.011)
    }

    /// An AVI over 1 GB is split into several RIFF segments (OpenDML): the main header counts only the first one and
    /// `dmlh` holds the real total. Reading the first count cut the end off the converted video.
    func testOpenDMLAVIDurationComesFromTheTotalFrameCount() async throws {
        let fixture = try XCTUnwrap(Bundle(for: type(of: self)).url(forResource: "Y41P", withExtension: "avi"))
        var data = try Data(contentsOf: fixture)
        // The 25-frame fixture, made to look like a split file: its reserved odml block is switched on with the
        // real total, and the main header is left counting 10 frames.
        let odml = try XCTUnwrap(data.range(of: Data("odmldmlh".utf8))).lowerBound
        let mainHeader = try XCTUnwrap(data.range(of: Data("avih".utf8))).lowerBound
        XCTAssertEqual(data.subdata(in: (odml - 8)..<(odml - 4)), Data("JUNK".utf8))
        data.replaceSubrange((odml - 8)..<(odml - 4), with: Data("LIST".utf8))
        data.replaceSubrange((odml + 12)..<(odml + 16), with: withUnsafeBytes(of: UInt32(25).littleEndian) { Data($0) })
        data.replaceSubrange(
            (mainHeader + 24)..<(mainHeader + 28),
            with: withUnsafeBytes(of: UInt32(10).littleEndian) { Data($0) }
        )
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("opendml-\(UUID().uuidString).avi")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let split = try await AVFoundationMediaInspector().inspectVideo(at: url)
        let plain = try await AVFoundationMediaInspector().inspectVideo(at: fixture)

        XCTAssertEqual(split.duration ?? 0, 1.0, accuracy: 0.05)
        XCTAssertEqual(plain.duration ?? 0, 1.0, accuracy: 0.05)
    }

    /// MPEG-4 Visual with sound used to stop for good after about two seconds of sound, and once past that the
    /// output check looked for a picture in the middle of the file, where a much longer sound leaves none.
    /// The fixture is 3 s of picture with 8 s of sound.
    func testFFmpegDecodeBridgeFinishesASourceWithMuchLongerSound() async throws {
        let sourceURL = try XCTUnwrap(
            Bundle(for: Self.self).url(forResource: "MPEG4 long sound", withExtension: "avi")
        )
        let outputURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: outputURL) }
        let finished = expectation(description: "conversion ends")
        let conversion = Task {
            defer { finished.fulfill() }
            return try await SW_FFmpegDecodeBridgeCommandRunner(preserveAudioWhenPossible: true).run(
                commandPlan: SW_FFmpegCommandPlan(
                    sourceURL: sourceURL,
                    outputURL: outputURL,
                    routeSummary: "MPEG-4 Visual to HEVC",
                    arguments: []
                )
            )
        }
        await fulfillment(of: [finished], timeout: 60)
        conversion.cancel()
        _ = try await conversion.value

        let asset = AVURLAsset(url: outputURL)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let audioRange = try await XCTUnwrap(audioTracks.first).load(.timeRange)
        XCTAssertEqual(audioRange.duration.seconds, 8, accuracy: 0.2)
        _ = try await AVFoundationSourcePreservingVisualQualityVerifier()
            .visualSample(at: outputURL, preferredDuration: 8)
    }

    func testBridgeRejectsAliasedVC1BeforeProbingOrRemovingOutput() async throws {
        let directory = try temporaryDirectory()
        let source = directory.appendingPathComponent("input.vc1")
        let output = directory.appendingPathComponent("output.mov")
        let original = Data("preserve source".utf8)
        try original.write(to: source)
        try FileManager.default.linkItem(at: source, to: output)
        do {
            _ = try await SW_FFmpegDecodeBridgeCommandRunner().run(commandPlan: SW_FFmpegCommandPlan(
                sourceURL: source, outputURL: output, routeSummary: "VC-1 to HEVC", arguments: []
            ))
            XCTFail("Aliased output accepted")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("separate local file"))
        }
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertEqual(try Data(contentsOf: output), original)
    }

    func testBridgeRejectsPartialBGRACopies() throws {
        var storage: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 8, kCVPixelFormatType_32BGRA, nil, &storage)
        let buffer = try XCTUnwrap(storage)
        let source = (0..<(80 * 8)).map { UInt8(truncatingIfNeeded: $0) }
        try source.withUnsafeBufferPointer { bytes in
            let base = try XCTUnwrap(bytes.baseAddress)
            func copy(_ width: Int, _ height: Int, _ stride: Int) -> Bool {
                SW_FFmpegDecodeBridgeWriterMetadata.copyBGRA(
                    from: base, width: width, height: height, bytesPerRow: stride, to: buffer
                )
            }
            XCTAssertFalse(copy(8, 8, 64))
            XCTAssertFalse(copy(16, 4, 64))
            XCTAssertFalse(copy(16, 8, 60))
            for stride in [80, 64] {
                XCTAssertTrue(copy(16, 8, stride))
                XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, .readOnly), kCVReturnSuccess)
                defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
                let pixels = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
                for row in 0..<8 {
                    let start = pixels.advanced(by: row * CVPixelBufferGetBytesPerRow(buffer))
                    XCTAssertTrue(UnsafeBufferPointer(start: start, count: 64).elementsEqual(
                        source[(row * stride)..<(row * stride + 64)]
                    ))
                }
            }
        }
    }

    func testProgressCallbackDoesNotCountWrittenFrameAsStillPending() throws {
        let output = try temporaryDirectory().appendingPathComponent("limit.mov")
        let writer = try AVAssetWriter(outputURL: output, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 96
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        let firstWritten = DispatchSemaphore(value: 0)
        let resumeWriter = DispatchSemaphore(value: 0)
        let context = SW_AV1FrameWriterContext(
            writer: writer, videoInput: input, adaptor: adaptor, targetSize: CGSize(width: 160, height: 96),
            decodeSize: nil, scaleMode: .fit, frameDuration: CMTime(value: 1, timescale: 30),
            expectedFrameCount: 2, limitsToExpectedFrameCount: true, allowsLegacyFrameHoldToPreserveDuration: false,
            maximumPendingFrameCount: 2
        ) { progress in
            if progress < 1 {
                firstWritten.signal()
                _ = resumeWriter.wait(timeout: .now() + .seconds(5))
            }
        }
        XCTAssertTrue(writer.startWriting())
        defer {
            context.requestCancellation()
            writer.abandonUnfinishedOutput()
        }
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 160, 96, kCVPixelFormatType_32BGRA, nil, &buffer)
        let frame = try XCTUnwrap(buffer)
        context.appendDecodedPixelBuffer(frame)
        XCTAssertEqual(firstWritten.wait(timeout: .now() + .seconds(5)), .success)
        XCTAssertFalse(context.didReachExpectedFrameCount)
        context.appendDecodedPixelBuffer(frame)
        resumeWriter.signal()
        try context.finishVideoInput()
        XCTAssertEqual(context.currentFrameCount, 2)
    }

    func testOggVideoLengthIncludesLastPageAndEmptyRepeatSlots() throws {
        let source = try XCTUnwrap(
            Bundle(for: Self.self).url(forResource: "Theora Vorbis last page", withExtension: "ogv")
        )
        // The 3 s fixture contains 28 coded pictures and two intentional repeats.
        XCTAssertEqual(try SW_OggFrameAudit.sourceCount(source, codec: .theora), 30)
        let asset = TaptionVideoAsset(
            displayName: source.lastPathComponent, location: .init(kind: .file, url: source),
            container: .ogg, duration: 2.9,
            videoTrack: .init(codec: .theora, naturalSize: .init(width: 160, height: 120),
                              displaySize: .init(width: 160, height: 120), nominalFrameRate: .init(numerator: 10))
        )
        let configuration = try SW_AV1HEVCTranscodeConfiguration.make(
            asset: asset, outputURL: temporaryDirectory().appendingPathComponent("out.mov")
        )
        XCTAssertEqual(configuration.expectedFrameCount, 30)
        XCTAssertEqual(configuration.duration.seconds, 3, accuracy: 0.001)
    }

    func testOggVP8CountsOnlyDisplayedPacketsAcrossPageBoundaries() throws {
        func page(_ flags: UInt8, _ sequence: UInt8, _ sizes: [UInt8], _ body: [UInt8]) -> Data {
            var bytes = Array("OggS".utf8) + [0, flags] + Array(repeating: UInt8(0), count: 12)
            bytes += [sequence, 0, 0, 0, 0, 0, 0, 0, UInt8(sizes.count)]
            return Data(bytes + sizes + body)
        }
        let file = try temporaryDirectory().appendingPathComponent("sample.ogg")
        var data = page(2, 0, [6], Array("OVP80".utf8) + [1])
        data += page(0, 1, [1, 255], [0, 0x10] + Array(repeating: 0, count: 254))
        try data.write(to: file)
        XCTAssertNil(try SW_OggFrameAudit.sourceCount(file, codec: .vp8))
        data += page(5, 2, [1, 1], [0, 0x10])
        try data.write(to: file)
        XCTAssertEqual(try SW_OggFrameAudit.sourceCount(file, codec: .vp8), 2)

        // A second video stream invalidates the count even when its codec changes.
        var anotherStream = page(2, 0, [7], [0x80] + Array("theora".utf8))
        anotherStream[14] = 1
        try (data + anotherStream).write(to: file)
        XCTAssertNil(try SW_OggFrameAudit.sourceCount(file, codec: .vp8))

        // An EOS page can carry no packets. A zero-length packet has one zero lace.
        let header = page(2, 0, [6], Array("OVP80".utf8) + [1])
        let emptyEnd = header + page(0, 1, [1], [0x10]) + page(4, 2, [], [])
        try emptyEnd.write(to: file)
        XCTAssertEqual(try SW_OggFrameAudit.sourceCount(file, codec: .vp8), 1)
    }

    /// libvlc's own Ogg reader never handed over the last audio page, about a second of sound, and the picture's
    /// length hid it from the output check. The fixture is 3 s of picture and sound with FFmpeg's default pages.
    func testOggImportKeepsTheLastAudioPage() async throws {
        let sourceURL = try XCTUnwrap(
            Bundle(for: Self.self).url(forResource: "Theora Vorbis last page", withExtension: "ogv")
        )
        let outputURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: outputURL) }
        let core = TaptionVideoCore(
            services: TaptionVideoCoreServices(
                inspector: AVFoundationMediaInspector(),
                encoder: AVFoundationHEVCEncoderService(),
                storageChecker: FakeStorageChecker(),
                pendingSaveStore: FakePendingSaveStore(),
                saveGateAuthorizer: FakeAdGate()
            )
        )
        let job = try await core.prepareSingleAssetJob(
            sourceURL: sourceURL,
            temporaryOutputURL: outputURL,
            outputPolicy: TaptionVideoOutputPolicy(videoCodec: .hevc, audioCodec: .aac, container: .mp4),
            savePolicy: TaptionSavePolicy(destination: .temporaryOnly, saveGate: .none)
        )
        let result = try await core.encodePreparedJob(job, progress: { _ in })

        let asset = AVURLAsset(url: result.temporaryOutputURL)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let audioRange = try await XCTUnwrap(audioTracks.first).load(.timeRange)
        XCTAssertEqual(audioRange.duration.seconds, 3, accuracy: 0.1)
    }

    /// An AVI's parsed length follows its picture. Sound that outlasts it was written past that length and the
    /// output check rejected the file.
    func testMalformedAVIHeaderCannotProveThatAClipHasNoAudio() throws {
        func chunk(_ id: String, _ body: Data) -> Data {
            var size = UInt32(body.count).littleEndian
            return Data(id.utf8) + Data(bytes: &size, count: 4) + body
        }
        let file = try temporaryDirectory().appendingPathComponent("damaged.avi")
        let video = chunk("strh", Data("vids".utf8) + Data(count: 52))
        let audio = chunk("strh", Data("auds".utf8) + Data(count: 52))
        // The outer header list is complete. An oversized interior chunk hides the following audio stream.
        let broken = Data("JUNK".utf8) + Data([255, 255, 255, 127])
        let header = chunk("LIST", Data("hdrl".utf8) + video + broken + audio)
        try chunk("RIFF", Data("AVI ".utf8) + header).write(to: file)
        XCTAssertFalse(AVIOpenDMLHeader.declaresNoAudioStream(sourceURL: file))
    }

    func testAVIDurationReachesTheEndOfLongerSound() throws {
        func little(_ value: Int) -> Data { withUnsafeBytes(of: UInt32(value).littleEndian) { Data($0) } }
        func chunk(_ id: String, _ body: Data) -> Data { Data(id.utf8) + little(body.count) + body }
        /// 16-bit stereo PCM at 48 kHz, with `payload` bytes standing for the stored samples.
        func aviFile(audioTracksSeconds: [Int], payload: Int) throws -> URL {
            let streamLists = audioTracksSeconds.reduce(Data()) { partial, audioSeconds in
                let streamHeader = Data("auds".utf8) + Data(count: 16)
                    + little(1) + little(48_000) + little(0) + little(audioSeconds * 48_000) + Data(count: 20)
                let format = Data(count: 8) + little(192_000) + Data(count: 6)
                return partial + chunk("LIST", Data("strl".utf8) + chunk("strh", streamHeader) + chunk("strf", format))
            }
            let headerList = chunk("LIST", Data("hdrl".utf8) + streamLists)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).avi")
            try chunk("RIFF", Data("AVI ".utf8) + headerList + chunk("JUNK", Data(count: payload))).write(to: url)
            return url
        }
        let long = try aviFile(audioTracksSeconds: [4], payload: 4 * 192_000)
        let truncated = try aviFile(audioTracksSeconds: [4], payload: 192_000)
        let secondTrackLonger = try aviFile(audioTracksSeconds: [1, 10], payload: 10 * 192_000)
        defer { [long, truncated, secondTrackLonger].forEach { try? FileManager.default.removeItem(at: $0) } }

        XCTAssertEqual(AVIOpenDMLHeader.durationIncludingAudio(1, sourceURL: long), 4)
        // Within the margin the picture's length stays.
        XCTAssertEqual(AVIOpenDMLHeader.durationIncludingAudio(3.6, sourceURL: long), 3.6)
        XCTAssertEqual(AVIOpenDMLHeader.durationIncludingAudio(5, sourceURL: long), 5)
        XCTAssertNil(AVIOpenDMLHeader.durationIncludingAudio(nil, sourceURL: long))
        XCTAssertEqual(AVIOpenDMLHeader.durationIncludingAudio(1, sourceURL: truncated), 1)
        // Conversion keeps the first audio stream; a longer second audio stream must not inflate expected duration.
        XCTAssertEqual(AVIOpenDMLHeader.durationIncludingAudio(1, sourceURL: secondTrackLonger), 1)
    }

    func testDebugQueueSeedLaunchOptionParsesClipsAndHidesAds() {
        let samples = URL(fileURLWithPath: "/tmp/test video", isDirectory: true)
        XCTAssertNil(DebugQueueSeedLaunchOption.parse(arguments: ["app"], sampleFolderURL: samples))
        XCTAssertEqual(
            DebugQueueSeedLaunchOption.parse(arguments: ["app", "--taption-seed-queue"], sampleFolderURL: samples),
            .sampleLibrary
        )
        XCTAssertEqual(
            DebugQueueSeedLaunchOption.parse(
                arguments: ["app", "--taption-seed-queue=AV1.mp4, /tmp/custom.mov"],
                sampleFolderURL: samples
            ),
            .urls([
                samples.appendingPathComponent("AV1.mp4"),
                URL(fileURLWithPath: "/tmp/custom.mov")
            ])
        )
        XCTAssertFalse(AdAvailability.isAllowed(isiOSAppOnMac: false, arguments: ["app", "--taption-seed-queue"]))
        XCTAssertFalse(AdAvailability.isAllowed(isiOSAppOnMac: false, arguments: ["app", "--taption-seed-queue=AV1.mp4"]))
        XCTAssertTrue(AdAvailability.isAllowed(isiOSAppOnMac: false, arguments: ["app"]))
    }

    func testBridgeProgressGateOnlyMovesForward() {
        let gate = SW_MonotonicFractionGate()
        XCTAssertEqual(gate.advance(to: 0.2), 0.2)
        XCTAssertNil(gate.advance(to: 0.1))
        XCTAssertNil(gate.advance(to: 0.2))
        XCTAssertNil(gate.advance(to: .nan))
        XCTAssertEqual(gate.advance(to: 0.3), 0.3)
    }

    func testNonfiniteProgressDoesNotBreakBackgroundOrCardUpdates() {
        let progress = TaptionEncodingProgress(stage: .encoding, fractionCompleted: .nan)
        XCTAssertEqual(progress.fractionCompleted, 0)
        let background = TaptionBackgroundEncodingSnapshot(title: "", subtitle: "", fractionCompleted: .nan)
        XCTAssertEqual(background.fractionCompleted, 0)
        let card = EncodingProgressSnapshot(stage: .encoding, fractionCompleted: .nan,
            elapsedTime: 1, estimatedRemainingTime: nil, backendLabel: "")
        XCTAssertEqual(card.percentText, "0%")
    }
}

private actor RejectingPendingSaveStore: TaptionPendingSavePersisting {
    func savePendingState(_ state: TaptionPendingSaveState) async throws {}
    func loadPendingStates() async throws -> [TaptionPendingSaveState] { [] }
    func removePendingState(id: UUID) async throws { throw CocoaError(.fileWriteNoPermission) }
}

private actor UnavailableStarEarningService: StarEarningServing {
    private var calls = 0
    func currentAdState() async -> AdLoadState { calls += 1; return .unavailable }
    func numberOfCalls() -> Int { calls }
    func watchAdAndEarnStar() async throws -> StarEarningResult { throw CocoaError(.fileReadUnknown) }
}

final class LifecycleWorstCaseTests: XCTestCase {
    private func activitySnapshot(fraction: Double, status: String = "Encoding", index: Int = 1) -> TaptionEncodingActivitySnapshot {
        TaptionEncodingActivitySnapshot(
            sessionID: "session", statusText: status, sourceName: "clip.mov", mode: .single,
            currentIndex: index, totalCount: 3, fractionCompleted: fraction,
            elapsedSeconds: 0, remainingSeconds: nil, codecPathText: "HW", outputText: "HEVC"
        )
    }

    func testLiveActivityHandlesUnknownProgressAndOutOfRangeTimes() {
        var snapshot = activitySnapshot(fraction: .nan)
        snapshot.elapsedSeconds = .infinity
        snapshot.remainingSeconds = .greatestFiniteMagnitude
        XCTAssertEqual(snapshot.contentState.percentText, "0%")
        XCTAssertEqual(snapshot.contentState.elapsedText, "--:--")
        XCTAssertEqual(snapshot.contentState.remainingText, "--:--")
    }

    func testLiveActivityThrottleSendsAtMostOncePerSecondAndOnlyOnOnePercentSteps() {
        var throttle = EncodingLiveActivityUpdateThrottle()
        let start = Date(timeIntervalSince1970: 1_000)

        XCTAssertNotNil(throttle.admit(activitySnapshot(fraction: 0.10), now: start))
        XCTAssertNil(throttle.admit(activitySnapshot(fraction: 0.30), now: start.addingTimeInterval(0.5)))
        XCTAssertNil(throttle.admit(activitySnapshot(fraction: 0.105), now: start.addingTimeInterval(2)))
        XCTAssertNotNil(throttle.admit(activitySnapshot(fraction: 0.12), now: start.addingTimeInterval(2)))
        // The heartbeat keeps the stale date fresh while progress barely moves.
        XCTAssertNotNil(throttle.admit(activitySnapshot(fraction: 0.12), now: start.addingTimeInterval(17)))
    }

    func testLiveActivityThrottleNeverLetsProgressGoBackwardsWithinOnePhase() {
        var throttle = EncodingLiveActivityUpdateThrottle()
        let start = Date(timeIntervalSince1970: 1_000)

        _ = throttle.admit(activitySnapshot(fraction: 0.42), now: start)
        let late = throttle.admit(activitySnapshot(fraction: 0.30), now: start.addingTimeInterval(20))

        XCTAssertEqual(late?.fractionCompleted, 0.42)
        XCTAssertEqual(throttle.lastSent?.fractionCompleted, 0.42)
    }

    func testLiveActivityThrottlePassesStatusAndItemChangesImmediately() {
        var throttle = EncodingLiveActivityUpdateThrottle()
        let start = Date(timeIntervalSince1970: 1_000)

        _ = throttle.admit(activitySnapshot(fraction: 0.90), now: start)
        let saving = throttle.admit(activitySnapshot(fraction: 0.90, status: "Saving"), now: start)
        let nextItem = throttle.admit(activitySnapshot(fraction: 0, status: "Saving", index: 2), now: start)

        XCTAssertEqual(saving?.statusText, "Saving")
        XCTAssertEqual(nextItem?.fractionCompleted, 0.0, "A new item starts its own progress")

        throttle.reset()
        XCTAssertNil(throttle.lastSent)
    }

    func testStaleContinuedTaskIsNotAdoptedAndExpiryNotifiesOwnerOnlyWithoutOne() {
        let planID = UUID()
        typealias Policy = BackgroundEncodingLeasePolicy

        XCTAssertTrue(Policy.shouldAdoptLaunchedContinuedTask(planID: planID, activePlanIDs: [planID]))
        XCTAssertFalse(Policy.shouldAdoptLaunchedContinuedTask(planID: planID, activePlanIDs: [UUID()]))
        XCTAssertTrue(Policy.shouldNotifyOwnerOnBackgroundTimeExpiry(hasContinuedTask: false))
        XCTAssertFalse(Policy.shouldNotifyOwnerOnBackgroundTimeExpiry(hasContinuedTask: true))
    }

    /// The launch handler needs one fixed identifier that the Info.plist wildcard permits.
    func testContinuedTaskIdentifierIsFixedAndPermittedByInfoPlist() throws {
        let identifier = UIApplicationBackgroundEncodingCoordinator.continuedTaskIdentifier
        XCTAssertEqual(identifier, "com.taption.encoder.encoding.task")
        let plist = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String]
        let patterns = try XCTUnwrap(plist)
        XCTAssertTrue(patterns.contains { pattern in
            pattern.hasSuffix(".*") ? identifier.hasPrefix(String(pattern.dropLast())) : pattern == identifier
        })
    }

    func testLogsLiveInCachesAndLegacyDocumentsFolderIsRemovedOnce() throws {
        XCTAssertTrue(AppLogger.logDirectoryURL.path.hasSuffix("/Library/Caches/TaptionEncoderLogs"))
        let documentsURL = FileManager.default.temporaryDirectory.appendingPathComponent("BOKKI-Logs-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: documentsURL) }
        let legacyURL = documentsURL.appendingPathComponent("TaptionEncoderLogs", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyURL, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: legacyURL.appendingPathComponent("taption-encoder.log"))

        XCTAssertTrue(AppLogger.removeLegacyDocumentsLogs(documentsURL: documentsURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyURL.path))
        XCTAssertFalse(AppLogger.removeLegacyDocumentsLogs(documentsURL: documentsURL))
        XCTAssertFalse(AppLogger.removeLegacyDocumentsLogs(documentsURL: nil))
    }

    func testMemoryWarningsMeasureAgainstTheTerminationLimitNotPhysicalMemory() {
        let megabyte: UInt64 = 1_024 * 1_024
        let snapshot = EncodingResourceUsageSnapshot(
            timestamp: Date(timeIntervalSince1970: 0),
            cpuCores: [],
            appMemoryBytes: 1_900 * megabyte,
            totalPhysicalMemoryBytes: 8_192 * megabyte,
            availableMemoryBytes: 100 * megabyte,
            thermalState: .serious,
            isLowPowerModeEnabled: true
        )

        XCTAssertEqual(snapshot.memoryLimitBytes, 2_000 * megabyte)
        XCTAssertEqual(snapshot.memoryPercentText, "95%")
        XCTAssertTrue(snapshot.isThermalPressureHigh)
        XCTAssertTrue(snapshot.isLowPowerModeEnabled)
        XCTAssertTrue(EncodingRuntimeWarningEvaluator.warnings(resourceUsage: snapshot).contains {
            $0.kind == .memory && $0.severity == .critical
        })
    }

    func testAppSourceSeedsTestVideosOnlyInDebugAndEndsLeftoverActivities() throws {
        let appURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("TaptionEncoder/TaptionEncoderApp.swift")
        let appSource = try String(contentsOf: appURL, encoding: .utf8)
        let seedRange = try XCTUnwrap(appSource.range(of: "TaptionTestVideoSeeder.seedBundledSamplesIntoDocuments()"))
        let guardRange = try XCTUnwrap(appSource.range(of: "#if DEBUG"))

        XCTAssertLessThan(guardRange.lowerBound, seedRange.lowerBound)
        XCTAssertFalse(appSource[guardRange.upperBound..<seedRange.lowerBound].contains("#endif"))
        XCTAssertTrue(appSource.contains("endActivitiesLeftByPreviousLaunch()"))
    }
}
