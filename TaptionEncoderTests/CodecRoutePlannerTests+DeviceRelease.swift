//
//  CodecRoutePlannerTests+DeviceRelease.swift
//  The real-device checks from docs/roadmap.md §2 that a test can make without a person: they need the
//  device's HEVC encoder, so they are skipped in the simulator. Run them on a phone with
//    xcodebuild test-without-building -destination 'platform=iOS,id=<UDID>' \
//      -only-testing:TaptionEncoderTests/CodecRoutePlannerTests/testDevice2997SourceResizedKeepsItsFrameRateAndSync
//

import AVFoundation
import CoreMedia
import XCTest
@testable import Taption_Encoder

extension CodecRoutePlannerTests {
    private func hevcTranscode(
        _ sourceURL: URL,
        to outputURL: URL,
        resizeTo: TaptionPixelSize? = nil,
        keepAudio: Bool,
        container: TaptionVideoContainer = .mp4
    ) async throws {
        _ = try await HW_AppleHEVCCodecAlgorithm.transcode(
            request: TaptionCodecTranscodeRequest(
                sourceURL: sourceURL,
                outputURL: outputURL,
                route: TaptionCodecRoute(sourceCodec: .h264, outputCodec: .hevc),
                options: TaptionCodecTranscodeOptions(
                    outputPolicy: TaptionVideoOutputPolicy(
                        videoCodec: .hevc,
                        container: container,
                        advancedOptions: TaptionAdvancedOutputOptions(
                            resizeTo: resizeTo,
                            targetBitrate: 2_000_000
                        )
                    ),
                    preserveAudioWhenPossible: keepAudio
                )
            ),
            progress: { _ in }
        )
    }

    func testSourceFrameDurationUsesTheExactIntervalOnlyForConstantRateSources() {
        let ntsc = CMTime(value: 1001, timescale: 30000)
        // A one-second 29.97 clip averages 29.95: the exact interval wins.
        XCTAssertEqual(HW_AppleHEVCCodecAlgorithm.sourceFrameDuration(nominalFrameRate: 29.948, minFrameDuration: ntsc),
                       ntsc)
        XCTAssertEqual(HW_AppleHEVCCodecAlgorithm.sourceFrameDuration(nominalFrameRate: 29.97, minFrameDuration: nil),
                       ntsc)
        // A phone clip averaging 29.5 fps with a 240 fps passage keeps its average, so frames are not duplicated.
        let vfr = HW_AppleHEVCCodecAlgorithm.sourceFrameDuration(
            nominalFrameRate: 29.5, minFrameDuration: CMTime(value: 1, timescale: 240))
        XCTAssertEqual(1 / vfr.seconds, 29.5, accuracy: 0.05)
        let thirty = HW_AppleHEVCCodecAlgorithm.sourceFrameDuration(
            nominalFrameRate: 30, minFrameDuration: CMTime(value: 1, timescale: 30))
        XCTAssertEqual(thirty.seconds, 1.0 / 30, accuracy: 0.000_001)
    }

    /// 29.97 fps (30000/1001) is what most cameras and TV material use, and the iPhone camera cannot record
    /// it. Changing the size must not round the frame rate to 30, drop or repeat frames, or let the sound drift.
    func testDevice2997SourceResizedKeepsItsFrameRateAndSync() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a device HEVC encoder.")
        #else
        let directory = try makeEvidenceDirectory(named: "ntsc-resize")
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceURL = directory.appendingPathComponent("ntsc.mov")
        try await writeEvidenceVideo(
            size: CGSize(width: 1280, height: 720),
            // One second: writeEvidenceVideo writes all frames before the sound, and AVAssetWriter stops
            // accepting frames once picture runs about a second ahead of sound.
            seconds: 1,
            fill: .white,
            to: sourceURL,
            withPCMAudio: true,
            frameDuration: CMTime(value: 1001, timescale: 30000)
        )
        let sourceTracks = try await AVURLAsset(url: sourceURL).loadTracks(withMediaType: .video)
        let sourceVideo = try XCTUnwrap(sourceTracks.first)
        let sourceDuration = try await sourceVideo.load(.timeRange).duration.seconds

        let outputURL = directory.appendingPathComponent("ntsc-640.mp4")
        try await hevcTranscode(sourceURL, to: outputURL, resizeTo: TaptionPixelSize(width: 640, height: 360),
                                keepAudio: true)

        let output = AVURLAsset(url: outputURL)
        let videoTracks = try await output.loadTracks(withMediaType: .video)
        let audioTracks = try await output.loadTracks(withMediaType: .audio)
        let video = try XCTUnwrap(videoTracks.first)
        let audio = try XCTUnwrap(audioTracks.first)
        // nominalFrameRate is frames / track length, which a one-second clip cannot pin to 29.97; the frame
        // duration itself can.
        let frameDuration = try await video.load(.minFrameDuration).seconds
        let size = try await video.load(.naturalSize)
        let videoDuration = try await video.load(.timeRange).duration.seconds
        let audioDuration = try await audio.load(.timeRange).duration.seconds
        let sourceFrames = try await encodedVideoSampleData(at: sourceURL).count
        let outputFrames = try await encodedVideoSampleData(at: outputURL).count
        print("NTSC EVIDENCE frame=\(frameDuration)s size=\(size) source=\(sourceDuration)s video=\(videoDuration)s audio=\(audioDuration)s frames=\(sourceFrames)->\(outputFrames)")

        XCTAssertEqual(frameDuration, 1001.0 / 30000.0, accuracy: 0.000_01, "the frame rate was rounded")
        XCTAssertEqual(size, CGSize(width: 640, height: 360))
        XCTAssertEqual(outputFrames, sourceFrames, "frames were dropped or repeated")
        XCTAssertEqual(videoDuration, sourceDuration, accuracy: 0.005, "the picture got longer or shorter")
        XCTAssertEqual(videoDuration, audioDuration, accuracy: 0.02, "sound and picture lengths drifted apart")
        #endif
    }

    /// A phone records portrait video as landscape pixels plus a 90° rotation tag. The converted file has to
    /// show upright: either the tag is kept or the pixels are turned, but the displayed shape stays portrait.
    func testDeviceRotatedPortraitRecordingStaysUpright() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a device HEVC encoder.")
        #else
        let directory = try makeEvidenceDirectory(named: "portrait-3gp")
        defer { try? FileManager.default.removeItem(at: directory) }
        let rotate90 = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 360, ty: 0)
        for name in ["portrait.3gp", "portrait.mov"] {
            let sourceURL = directory.appendingPathComponent(name)
            try await writeEvidenceVideo(
                size: CGSize(width: 640, height: 360),
                seconds: 1,
                fill: .white,
                to: sourceURL,
                transform: rotate90
            )
            let source = try await AVFoundationMediaInspector().inspectVideo(at: sourceURL)
            XCTAssertEqual(source.videoTrack?.displaySize, TaptionPixelSize(width: 360, height: 640), name)

            let outputURL = directory.appendingPathComponent("\(name)-out.mp4")
            try await hevcTranscode(sourceURL, to: outputURL, keepAudio: false)
            let output = try await AVFoundationMediaInspector().inspectVideo(at: outputURL)
            print("ROTATION EVIDENCE \(name) display=\(String(describing: output.videoTrack?.displaySize))")
            XCTAssertEqual(output.videoTrack?.displaySize, TaptionPixelSize(width: 360, height: 640),
                           "\(name) lost its rotation")
        }
        #endif
    }

    /// Merging two HDR (HLG) recordings has to give an HDR file, not a flattened SDR one.
    func testDeviceMergeOfHDRClipsStaysHDR() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a device HEVC 10-bit encoder.")
        #else
        let directory = try makeEvidenceDirectory(named: "merge-hdr")
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = directory.appendingPathComponent("hlg-1.mp4")
        let second = directory.appendingPathComponent("hlg-2.mp4")
        try await writeHLGEvidenceVideo(size: CGSize(width: 640, height: 360), seconds: 1, to: first)
        try await writeHLGEvidenceVideo(size: CGSize(width: 640, height: 360), seconds: 1, to: second)
        let merged = VideoMerger.outputURL(firstClip: first, directory: directory)

        try await VideoMerger.merge(urls: [first, second], to: merged, progress: { _ in })

        let asset = try await AVFoundationMediaInspector().inspectVideo(at: merged)
        let color = try XCTUnwrap(asset.videoTrack?.color)
        print("MERGE HDR EVIDENCE transfer=\(color.transfer) primaries=\(color.primaries) bits=\(String(describing: color.bitDepth))")
        XCTAssertEqual(color.transfer, .hlg)
        XCTAssertEqual(color.primaries, .bt2020)
        XCTAssertTrue(color.isHDR)
        XCTAssertEqual(asset.duration ?? 0, 2, accuracy: 0.15)
        #endif
    }

    /// Two ordinary phone clips of different shapes merge on the device's own encoder.
    func testDeviceMergeOfLandscapeAndPortraitClips() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Covered on the simulator by testVideoMergerJoinsClipsInOrderAtTheFirstClipsSize.")
        #else
        let directory = try makeEvidenceDirectory(named: "merge-shapes")
        defer { try? FileManager.default.removeItem(at: directory) }
        let landscape = directory.appendingPathComponent("landscape.mov")
        let portrait = directory.appendingPathComponent("portrait.mov")
        try await writeEvidenceVideo(size: CGSize(width: 1920, height: 1080), seconds: 1, fill: .white,
                                     to: landscape, withPCMAudio: true,
                                     frameDuration: CMTime(value: 1001, timescale: 30000))
        try await writeEvidenceVideo(size: CGSize(width: 1920, height: 1080), seconds: 1, fill: .noise,
                                     to: portrait, withPCMAudio: true,
                                     transform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 1080, ty: 0))
        let merged = VideoMerger.outputURL(firstClip: landscape, directory: directory)
        try await VideoMerger.merge(urls: [landscape, portrait], to: merged, progress: { _ in })

        let asset = AVURLAsset(url: merged)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let video = try XCTUnwrap(videoTracks.first)
        let size = try await video.load(.naturalSize)
        let fps = try await video.load(.nominalFrameRate)
        let duration = try await asset.load(.duration).seconds
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        print("MERGE SHAPES EVIDENCE size=\(size) fps=\(fps) duration=\(duration) audio=\(audioTracks.count)")
        XCTAssertEqual(size, CGSize(width: 1920, height: 1080))
        XCTAssertEqual(duration, 2, accuracy: 0.15)
        XCTAssertEqual(Double(fps), 29.97, accuracy: 0.1)
        XCTAssertEqual(audioTracks.count, 1)
        #endif
    }
}

extension CodecRoutePlannerTests {
    func testCameraSDRMatrixSurvivesResize() async throws {
        let directory = try makeEvidenceDirectory(named: "CameraMatrix")
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.mov")
        let output = directory.appendingPathComponent("small.mov")
        let tags = [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_601_4
        ]
        try await writeEvidenceVideo(size: CGSize(width: 640, height: 360), seconds: 0.5,
                                     fill: .white, to: source, colorProperties: tags)
        try await hevcTranscode(source, to: output, resizeTo: TaptionPixelSize(width: 320, height: 180),
                                keepAudio: false, container: .mov)
        for url in [source, output] {
            let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)
            let descriptions = try await XCTUnwrap(tracks.first).load(.formatDescriptions)
            let color = TaptionVideoColorDescriptionProbe.colorDescription(from: descriptions)
            XCTAssertEqual(color.matrix, .bt601, url.lastPathComponent)
            XCTAssertEqual(SW_AV1HEVCWriterColorProperties.make(for: color), tags, url.lastPathComponent)
        }
    }

    func testCameraHandoffThroughCutRenderAndMerge() async throws {
        let dir = try makeEvidenceDirectory(named: "CameraHandoff")
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("take.mov")
        let capture = "mdta/com.taption.shotguide.capture"
        let look = "mdta/com.bokki.look.applied"
        let reference = "mdta/com.bokki.colorreference"
        let raw = #"{"lutRecipeVersion":"1","lutIdentifier":"shotguide-golden_years_film","lutIntensity":"0.8","lutScope":"full_frame","lutApplied":"0","outputRole":"original","nativeOriginalPreserved":"1","camera":"wide"}"#
        let lens = #"{"version":1,"matrix":[1,0,0,0,1,0,0,0,1],"appliedToPixels":true}"#
        func tag(_ key: String, _ value: String) -> AVMetadataItem {
            let item = AVMutableMetadataItem()
            item.identifier = AVMetadataIdentifier(rawValue: key)
            item.dataType = kCMMetadataBaseDataType_UTF8 as String
            item.value = value as NSString
            return item
        }
        func read(_ url: URL) async throws -> [String: String] {
            var tags: [String: String] = [:]
            for item in try await AVURLAsset(url: url).load(.metadata) {
                guard let key = item.identifier?.rawValue, [capture, look, reference].contains(key) else { continue }
                XCTAssertNil(tags[key])
                tags[key] = try await item.load(.stringValue)
            }
            return tags
        }
        let rate = CMTime(value: 1001, timescale: 30000)
        try await writeEvidenceVideo(size: CGSize(width: 320, height: 180), seconds: 3, fill: .white,
                                     to: source, frameDuration: rate, metadata: [tag(capture, raw), tag(reference, lens)])
        let expected = [capture: raw, reference: lens]
        let ranges = [TaptionTimeRange(start: 0, duration: 1.001), TaptionTimeRange(start: 2.002, duration: 1.001)]
        let joined = dir.appendingPathComponent("joined.mov")
        for n in 1...2 {
            let url = n == 1 ? dir.appendingPathComponent("cut.mov") : joined
            try await AVFoundationSourceTrimExporter().exportTrimmedSource(
                from: source, ranges: Array(ranges.prefix(n)), to: url, progress: { _ in })
            let tags = try await read(url)
            XCTAssertEqual(tags, expected)
            let video = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)
            let clock = try await XCTUnwrap(video.first).load(.naturalTimeScale)
            XCTAssertEqual(clock % 30000, 0)
        }
        let rendered = dir.appendingPathComponent("rendered.mov")
        try await hevcTranscode(joined, to: rendered, keepAudio: false, container: .mov)
        let tags = try await read(rendered)
        XCTAssertEqual(tags[reference], lens)
        let fields = try JSONDecoder().decode([String: String].self, from: Data(XCTUnwrap(tags[capture]).utf8))
        XCTAssertEqual(fields["camera"], "wide")
        for key in ["lutApplied", "lutRecipeVersion", "outputRole", "nativeOriginalPreserved"] {
            XCTAssertNil(fields[key])
        }
        let qr = dir.appendingPathComponent("qr.mov")
        try await writeEvidenceVideo(size: CGSize(width: 320, height: 180), seconds: 0.6, fill: .white,
                                     to: qr, frameDuration: rate, metadata: [tag(look, "1"), tag(reference, lens)])
        let graded = dir.appendingPathComponent("graded.mov")
        try await hevcTranscode(qr, to: graded, keepAudio: false, container: .mov)
        let gradedTags = try await read(graded)
        XCTAssertEqual(gradedTags, [look: "1", reference: lens])
        let merged = dir.appendingPathComponent("mixed.mov")
        try await VideoMerger.merge(urls: [graded, source], to: merged, progress: { _ in })
        let mixedTags = try await read(merged)
        XCTAssertTrue(mixedTags.isEmpty)
    }

    func testMergeRetainsAudioOffsetAndClipsAtPictureEnd() throws {
        func range(_ start: Int64, _ duration: Int64) -> CMTimeRange {
            CMTimeRange(start: CMTime(value: start, timescale: 1000), duration: CMTime(value: duration, timescale: 1000))
        }
        let video = range(200, 1000)
        let cursor = CMTime(value: 3, timescale: 1)
        let late = try XCTUnwrap(ClipTiming.audioPlacement(audio: range(275, 1100), video: video, cursor: cursor))
        XCTAssertEqual(late.start.seconds, 3.075, accuracy: 0.0001)
        XCTAssertEqual(late.range.duration.seconds, 0.925, accuracy: 0.0001)
        let early = try XCTUnwrap(ClipTiming.audioPlacement(audio: range(10, 800), video: video, cursor: cursor))
        XCTAssertEqual(early.start, cursor)
        XCTAssertEqual(early.range.start, video.start)
        XCTAssertNil(ClipTiming.audioPlacement(audio: range(1400, 100), video: video, cursor: cursor))
    }
}
