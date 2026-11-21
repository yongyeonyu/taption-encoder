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
        job.plan.sourceTrim = TaptionTimeRange(start: 1.0, duration: 1.5)

        let result = try await core.encodePreparedJob(job, progress: { _ in })

        XCTAssertEqual(result.planID, job.plan.id)
        XCTAssertEqual(result.temporaryOutputURL, outputURL)
        XCTAssertEqual(result.finalOutputURL, untrimmedFinalURL, "The trimmed output keeps the source's name")
        XCTAssertEqual(result.finalOutputURL?.lastPathComponent.hasPrefix("holiday"), true)
        let intermediateURL = TaptionSourceTrim.intermediateURL(planID: job.plan.id, temporaryOutputURL: outputURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: intermediateURL.path), "The cut-out copy is removed")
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
        plan.sourceTrim = TaptionTimeRange(start: 1, duration: 2)
        let job = TaptionPreparedEncodingJob(
            asset: asset,
            plan: plan,
            routeSelection: TaptionCodecRoutePlanner.selectRoute(for: asset, outputCodec: .hevc, requestedMode: .automatic),
            storageRequirement: TaptionStorageRequirement(estimatedOutputBytes: 0, requiredWorkingBytes: 0)
        )

        do {
            _ = try await core.encodePreparedJob(job, progress: { _ in })
            XCTFail("A failed trim must fail the encode")
        } catch {
            XCTAssertEqual(error.localizedDescription, FailingSourceTrimExporter.message)
        }
        let intermediateURL = TaptionSourceTrim.intermediateURL(planID: plan.id, temporaryOutputURL: outputURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: intermediateURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceURL.path))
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

private struct FailingSourceTrimExporter: TaptionSourceTrimExporting {
    static let message = "trim failed for the test"

    func exportTrimmedSource(
        from sourceURL: URL,
        range: TaptionTimeRange,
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

    func cancelEncoding(planID: UUID) async {}
}
