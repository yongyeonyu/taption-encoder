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
    private func makeMovie(frames: Int = 30) async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("encoder-core-\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 180])
        input.mediaTimeScale = 30000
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
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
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
