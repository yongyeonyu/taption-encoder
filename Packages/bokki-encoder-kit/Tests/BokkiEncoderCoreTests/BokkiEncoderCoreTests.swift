import XCTest
import AVFoundation
import VideoToolbox
@testable import BokkiEncoderCore

final class BokkiEncoderCoreTests: XCTestCase {
    func testTheVersionIsThreeTwoDigitFields() {
        let fields = EncoderCoreVersion.current.split(separator: ".")
        XCTAssertEqual(fields.count, 3)
        XCTAssertTrue(fields.allSatisfy { $0.count == 2 && Int($0) != nil })
    }

    func testHintsAreTheOfflineHardwareSettings() {
        var compression: [String: Any] = ["kept": 1]
        EncoderPerformanceHints.apply(to: &compression, sourceFrameCount: 240)
        XCTAssertEqual(compression[kVTCompressionPropertyKey_RealTime as String] as? Bool, false)
        XCTAssertEqual(compression[kVTCompressionPropertyKey_MaximizePowerEfficiency as String] as? Bool, false)
        XCTAssertEqual(compression[kVTCompressionPropertyKey_SourceFrameCount as String] as? Int, 240)
        XCTAssertEqual(compression[kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality as String] as? Bool,
                       EncoderPerformanceHints.canPrioritizeSpeed ? true : nil)
        XCTAssertEqual(compression["kept"] as? Int, 1, "what the caller set stays")
    }

    func testAnUnknownFrameCountIsNotSent() {
        var compression: [String: Any] = [:]
        EncoderPerformanceHints.apply(to: &compression, sourceFrameCount: nil)
        XCTAssertNil(compression[kVTCompressionPropertyKey_SourceFrameCount as String])
        EncoderPerformanceHints.apply(to: &compression, sourceFrameCount: 0)
        XCTAssertNil(compression[kVTCompressionPropertyKey_SourceFrameCount as String])
    }

    func testProfiles() {
        XCTAssertEqual(EncoderProfile.profileLevel(codec: .hevc, tenBit: false), kVTProfileLevel_HEVC_Main_AutoLevel as String)
        XCTAssertEqual(EncoderProfile.profileLevel(codec: .hevc, tenBit: true), kVTProfileLevel_HEVC_Main10_AutoLevel as String)
        XCTAssertEqual(EncoderProfile.profileLevel(codec: .h264, tenBit: true), kVTProfileLevel_H264_High_AutoLevel as String)
        XCTAssertTrue(EncoderProfile.needsTenBit(bitsPerComponent: 10, transferFunction: nil))
        XCTAssertTrue(EncoderProfile.needsTenBit(bitsPerComponent: nil, transferFunction: "ITU_R_2100_HLG"))
        XCTAssertTrue(EncoderProfile.needsTenBit(bitsPerComponent: 8, transferFunction: "SMPTE_ST_2084_PQ"))
        XCTAssertFalse(EncoderProfile.needsTenBit(bitsPerComponent: 8, transferFunction: "ITU_R_709_2"))
    }

    // MARK: lossless copy

    /// A short H.264 movie written here, so the package needs no fixture file.
    private func makeMovie(frames: Int = 30, codec: AVVideoCodecType = .h264) async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("encoder-core-\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let compression = VideoEncoding.compression(codec: codec == .hevc ? .hevc : .h264,
                                                    tenBit: false, bitrate: 500_000, allowReordering: false)
        let input = VideoEncoding.offlineInput(settings: [
            AVVideoCodecKey: codec, AVVideoWidthKey: 320, AVVideoHeightKey: 180,
            AVVideoCompressionPropertiesKey: compression
        ], transform: .identity, timescale: 30000)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 180,
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for n in 0..<frames {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_32BGRA, nil, &buffer)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            memset(CVPixelBufferGetBaseAddress(pixels), Int32(n * 8 % 255), CVPixelBufferGetDataSize(pixels))
            CVPixelBufferUnlockBaseAddress(pixels, [])
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(n * 1001), timescale: 30000)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return url
    }

    /// Every compressed sample of the video track: its bytes and its presentation time.
    private func samples(of url: URL) async throws -> [(Data, CMTime)] {
        let asset = AVURLAsset(url: url)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(videoTracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var all: [(Data, CMTime)] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            var data = Data(count: CMBlockBufferGetDataLength(block))
            let length = data.count
            data.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
            all.append((data, CMSampleBufferGetPresentationTimeStamp(sample)))
        }
        return all
    }

    func testACopyCarriesEverySampleAndItsTimeIntoMOVAndMP4() async throws {
        let movie = try await makeMovie()
        defer { try? FileManager.default.removeItem(at: movie) }
        let original = try await samples(of: movie)
        XCTAssertEqual(original.count, 30)
        for (type, ext) in [(AVFileType.mov, "mov"), (.mp4, "mp4")] {
            let out = FileManager.default.temporaryDirectory.appendingPathComponent("encoder-core-copy-\(UUID().uuidString).\(ext)")
            defer { try? FileManager.default.removeItem(at: out) }
            try await LosslessCopy.copy(source: movie, destination: out, fileType: type)
            let copied = try await samples(of: out)
            XCTAssertEqual(copied.count, original.count, ext)
            // The media times may all move by one constant (a container states where the picture starts in its own
            // way, with an edit list); what must not change is the distance between any two samples.
            let shift = CMTimeSubtract(copied[0].1, original[0].1)
            for (a, b) in zip(original, copied) {
                XCTAssertEqual(a.0, b.0, "\(ext): the compressed bytes are the same")
                XCTAssertEqual(CMTimeCompare(CMTimeSubtract(b.1, a.1), shift), 0, "\(ext): the samples keep their distances, as rationals")
            }
            let track = try await AVURLAsset(url: out).loadTracks(withMediaType: .video).first
            let timescale = try await track?.load(.naturalTimeScale)
            XCTAssertEqual(timescale, 30000, "\(ext): the video timescale is kept, not the writer's 600")
        }
    }

    func testAFileWithNothingToCopyIsRefused() async throws {
        let text = FileManager.default.temporaryDirectory.appendingPathComponent("encoder-core-\(UUID().uuidString).mov")
        try Data("not a movie".utf8).write(to: text)
        defer { try? FileManager.default.removeItem(at: text) }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("encoder-core-out-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: out) }
        do {
            try await LosslessCopy.copy(source: text, destination: out, fileType: .mov)
            XCTFail("a file that is not a movie must not be copied")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: out.path) && ((try? Data(contentsOf: out).count) ?? 0) > 0)
    }
}

extension BokkiEncoderCoreTests {
    func testSharedOfflineSettings() {
        let settings = VideoEncoding.compression(codec: .hevc, tenBit: true, bitrate: 8_000_000,
                                                 keyFrameInterval: 600, allowReordering: false)
        XCTAssertEqual(settings[AVVideoProfileLevelKey] as? String, kVTProfileLevel_HEVC_Main10_AutoLevel as String)
        XCTAssertEqual(settings[AVVideoAverageBitRateKey] as? Int, 8_000_000)
        XCTAssertEqual(settings[AVVideoMaxKeyFrameIntervalKey] as? Int, 600)
        XCTAssertEqual(settings[AVVideoAllowFrameReorderingKey] as? Bool, false)
        let fallback = VideoEncoding.compression(codec: .h264, tenBit: false, bitrate: 1000, includeProfile: false)
        XCTAssertEqual(fallback.count, 1)
        let turn = CGAffineTransform(rotationAngle: .pi / 2)
        let input = VideoEncoding.offlineInput(settings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 180
        ], transform: turn, timescale: 30000)
        XCTAssertEqual(input.mediaTimeScale, 30000)
        XCTAssertEqual(input.transform, turn)
        XCTAssertFalse(input.expectsMediaDataInRealTime)
    }

    func testRenderedMovieRetainsIndependentMarkersAndClearsUnrenderedRecipe() async throws {
        func tag(_ key: String, _ value: String) -> AVMetadataItem {
            let item = AVMutableMetadataItem()
            item.identifier = AVMetadataIdentifier(rawValue: "mdta/" + key)
            item.dataType = kCMMetadataBaseDataType_UTF8 as String
            item.value = value as NSString
            return item
        }
        let capture = "com.taption.shotguide.capture"
        let look = tag("com.bokki.look.applied", "1")
        let lens = tag("com.bokki.colorreference", #"{"appliedToPixels":true}"#)
        let raw = tag(capture, #"{"lutApplied":"0","lutRecipeVersion":"1","city":"Rome"}"#)
        let baked = tag(capture, #"{"lutApplied":"1"}"#)
        let items = await VideoEncoding.renderedMetadata([raw, look, lens, baked, tag(capture, "invalid")])
        XCTAssertEqual(items.count, 4)
        guard items.count == 4 else { return }
        let value = try await items[0].load(.stringValue)
        XCTAssertEqual(value, #"{"city":"Rome"}"#)
        XCTAssertTrue(items[1] === look && items[2] === lens && items[3] === baked)
    }

    func testCopyProtectsExistingDestinationAndSource() async throws {
        let movie = try await makeMovie(frames: 3)
        defer { try? FileManager.default.removeItem(at: movie) }
        let before = try Data(contentsOf: movie)
        do {
            try await LosslessCopy.copy(source: movie, destination: movie, fileType: .mov)
            XCTFail("must refuse an existing destination")
        } catch let error as CocoaError { XCTAssertEqual(error.code, .fileWriteFileExists) }
        XCTAssertEqual(try Data(contentsOf: movie), before)
    }

    func testCancellationDuringCopyLeavesNoStagingFile() async throws {
        let movie = try await makeMovie()
        defer { try? FileManager.default.removeItem(at: movie) }
        let folder = movie.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try await LosslessCopy.copy(source: movie, destination: folder.appendingPathComponent("output.mov"), fileType: .mov) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
            XCTFail("expected cancellation")
        } catch is CancellationError {}
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }
}

extension BokkiEncoderCoreTests {
    func testMultiChunkOriginalCopyAndCancellation() async throws {
        let movie = try await makeMovie()
        let files = FileManager.default
        defer { try? files.removeItem(at: movie) }
        // A valid 5 MiB free atom spans multiple reads and leaves a partial final chunk.
        var original = try Data(contentsOf: movie)
        original.append(contentsOf: [0, 0x50, 0, 0, 0x66, 0x72, 0x65, 0x65])
        original.append(Data(repeating: 0xa5, count: 5 * 1024 * 1024 - 8))
        try original.write(to: movie)
        let folder = movie.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        let output = folder.appendingPathComponent("output.mov")
        let options = LosslessCopy.Options(preservesOriginalContainer: true)
        try await LosslessCopy.copy(source: movie, destination: output, fileType: .mov, options: options)
        XCTAssertEqual(try Data(contentsOf: output), original)
        try files.removeItem(at: output)
        do {
            try await LosslessCopy.copy(source: movie, destination: output, fileType: .mov, options: options) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertTrue(try files.contentsOfDirectory(atPath: folder.path).isEmpty)
        XCTAssertEqual(try Data(contentsOf: movie), original)
    }

    func testOriginalContainerChecksBrandAndNotFileExtension() async throws {
        let movie = try await makeMovie()
        defer { try? FileManager.default.removeItem(at: movie) }
        let data = try Data(contentsOf: movie)
        let sourceIsMOV = String(decoding: data[8..<12], as: UTF8.self) == "qt  "
        for type in [AVFileType.mov, .mp4] {
            let output = movie.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(type == .mov ? "mov" : "mp4")
            defer { try? FileManager.default.removeItem(at: output) }
            try await LosslessCopy.copy(source: movie, destination: output, fileType: type,
                                        options: .init(preservesOriginalContainer: true))
            let bytes = try Data(contentsOf: output)
            XCTAssertEqual(String(decoding: bytes[8..<12], as: UTF8.self) == "qt  ", type == .mov)
            if sourceIsMOV == (type == .mov) { XCTAssertEqual(bytes, data) }
        }
    }
}

extension BokkiEncoderCoreTests {
    func testHEVCEncodeThenOriginalAndRewrap() async throws {
        let source = try await makeMovie(codec: .hevc)
        defer { try? FileManager.default.removeItem(at: source) }
        let original = try await samples(of: source)
        XCTAssertEqual(original.count, 30)
        for type in [AVFileType.mov, .mp4] {
            let output = source.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(type == .mov ? "mov" : "mp4")
            defer { try? FileManager.default.removeItem(at: output) }
            try await LosslessCopy.copy(source: source, destination: output, fileType: type,
                                        options: .init(copiesMetadataTracks: true, preservesOriginalContainer: true))
            let copied = try await samples(of: output)
            XCTAssertEqual(copied.map { $0.0 }, original.map { $0.0 })
            for (a, b) in zip(copied, original) {
                XCTAssertEqual(CMTimeCompare(a.1, b.1), 0)
            }
        }
    }
}
