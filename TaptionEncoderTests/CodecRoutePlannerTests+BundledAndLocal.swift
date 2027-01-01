//
//  CodecRoutePlannerTests+BundledAndLocal.swift
//  Tests 5950-7867 of the original CodecRoutePlannerTests.swift, moved here
//  unchanged. The name is the two leading subjects of the tests in this
//  range, counted from the test names.
//

import AVFoundation
import AudioToolbox
import CoreImage
import CoreMedia
import SwiftUI
import SwiftVLC
import UIKit
import XCTest
@testable import Taption_Encoder

extension CodecRoutePlannerTests {
    private var downloadedSamplesPath: String {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Samples/Downloaded").path
    }

    func testSingleAssetPlanOmitsAudioPlanWhenSourceHasNoAudio() {
        let asset = TaptionVideoAsset(
            displayName: "silent-av1.mp4",
            location: TaptionVideoAssetLocation(kind: .file),
            container: .mp4,
            duration: 1,
            videoTrack: TaptionVideoTrackInfo(
                codec: .av1,
                naturalSize: TaptionPixelSize(width: 1920, height: 1080),
                displaySize: TaptionPixelSize(width: 1920, height: 1080),
                nominalFrameRate: TaptionRationalFrameRate(numerator: 30)
            ),
            audioTracks: []
        )

        let plan = TaptionEncodingPlanner.makeSingleAssetHEVCPlan(
            asset: asset,
            sourceURL: URL(fileURLWithPath: "/tmp/silent-av1.mp4"),
            temporaryOutputURL: URL(fileURLWithPath: "/tmp/silent-av1_taption.mp4")
        )

        XCTAssertNil(plan.audioPlan)
    }

    func testSingleAssetSoftwareCommandPlanDisablesAudioWhenSourceHasNoAudio() throws {
        let asset = TaptionVideoAsset(
            displayName: "silent-vp9.webm",
            location: TaptionVideoAssetLocation(kind: .file),
            container: .webm,
            duration: 1,
            videoTrack: TaptionVideoTrackInfo(
                codec: .vp9,
                naturalSize: TaptionPixelSize(width: 1920, height: 1080),
                displaySize: TaptionPixelSize(width: 1920, height: 1080),
                nominalFrameRate: TaptionRationalFrameRate(numerator: 30)
            ),
            audioTracks: []
        )
        let plan = TaptionEncodingPlanner.makeSingleAssetPlan(
            asset: asset,
            sourceURL: URL(fileURLWithPath: "/tmp/silent-vp9.webm"),
            temporaryOutputURL: URL(fileURLWithPath: "/tmp/silent-vp9_taption.mp4"),
            outputPolicy: TaptionVideoOutputPolicy(videoCodec: .hevc, container: .mp4)
        )

        let commandPlan = try SW_FFmpegCodecCommandPlanner.makeSingleAssetCommandPlan(plan: plan)

        XCTAssertTrue(commandPlan.arguments.contains("-an"))
        XCTAssertFalse(commandPlan.arguments.contains("0:a?"))
        XCTAssertNil(plan.audioPlan)
    }

    func testEncodingStateDetailUsesSelectedOutputSummary() {
        let progress = EncodingProgressSnapshot(
            stage: .encoding,
            fractionCompleted: 0.4,
            elapsedTime: 3,
            estimatedRemainingTime: 4,
            backendLabel: "Path SW",
            outputSummary: "H.264 / AVI"
        )

        let detail = HomeScreenState.encoding(progress).detail

        XCTAssertEqual(detail, "Path SW is converting the source to H.264 / AVI.")
        XCTAssertFalse(detail.contains("H.265"))
    }

    func testUnsupportedSourceCodecErrorSeparatesCurrentBuildFromUniversalRoadmap() {
        let message = TaptionVideoCoreError.unsupportedSourceCodec(.h264).localizedDescription
        let executableSummary = TaptionLaunchSupportCatalog.executableNowInputVideoCodecs
            .map(\.displayName)
            .joined(separator: ", ")

        XCTAssertTrue(message.contains("H.265 / MP4 or MOV output"))
        XCTAssertTrue(message.contains(executableSummary))
        XCTAssertTrue(message.contains("Hardware-gated inputs: Apple ProRes"))
        XCTAssertTrue(message.contains("Snow"))
        XCTAssertTrue(message.contains("Raw Video"))
        XCTAssertTrue(message.contains("H.264 / AVC"))
        XCTAssertTrue(message.contains("universal codec roadmap"))
        XCTAssertTrue(message.contains("not executable on the selected device/output path yet"))
    }

    func testLocalRealVP8WebMSampleCanPrepareHEVCJob() async throws {
        try requireLocalRealSampleProofs()

        let sampleURL = URL(fileURLWithPath: "\(downloadedSamplesPath)/real_samples/Demo_Video_Tutorial_8s.webm")
        guard FileManager.default.fileExists(atPath: sampleURL.path) else {
            throw XCTSkip("Local real-sample proof requires Demo_Video_Tutorial_8s.webm.")
        }

        let outputURL = temporaryTestURL(fileName: "Demo_Video_Tutorial_8s_hevc.mp4")
        let media = try Media(url: sampleURL)
        _ = try await media.parse(timeout: .seconds(10))
        let parsedTracks = media.tracks()
        let trackSummary = parsedTracks.map { track in
            "\(track.type):codec=\(track.codec):name=\(track.name):desc=\(track.trackDescription ?? "-")"
        }.joined(separator: " | ")
        let inspectedAsset = try await AVFoundationMediaInspector().inspectVideo(at: sampleURL)
        let core = TaptionVideoCore(
            services: TaptionVideoCoreServices(
                inspector: AVFoundationMediaInspector(),
                encoder: FakeEncoderService(),
                storageChecker: FakeStorageChecker(),
                pendingSaveStore: FakePendingSaveStore(),
                saveGateAuthorizer: FakeAdGate()
            )
        )

        XCTAssertEqual(inspectedAsset.container, .webm)
        XCTAssertEqual(inspectedAsset.videoTrack?.codec, .vp8, trackSummary)
        XCTAssertEqual(inspectedAsset.audioTracks.first?.codec, .vorbis, trackSummary)

        let job = try await core.prepareSingleAssetHEVCJob(
            sourceURL: sampleURL,
            temporaryOutputURL: outputURL
        )

        XCTAssertEqual(job.asset.displayName, inspectedAsset.displayName)
        XCTAssertEqual(job.asset.location, inspectedAsset.location)
        XCTAssertEqual(job.asset.container, inspectedAsset.container)
        XCTAssertEqual(job.asset.duration, inspectedAsset.duration)
        XCTAssertEqual(job.asset.videoTrack, inspectedAsset.videoTrack)
        XCTAssertEqual(job.asset.audioTracks, inspectedAsset.audioTracks)
        XCTAssertEqual(job.asset.fingerprint, inspectedAsset.fingerprint)
        XCTAssertEqual(job.routeSelection.route, TaptionCodecRoute(sourceCodec: .vp8, outputCodec: .hevc))
        XCTAssertEqual(job.routeSelection.executionKind, .mixed)
        XCTAssertEqual(job.routeSelection.selectedMode, .software)
        XCTAssertEqual(job.routeSelection.decodeBackend, .softwareVLCDecoder)
        XCTAssertEqual(job.routeSelection.encodeBackend, .appleVideoToolbox)
        XCTAssertTrue(job.routeSelection.isEncodableNow)
        XCTAssertEqual(job.plan.outputPolicy.videoCodec, .hevc)
        XCTAssertEqual(job.plan.outputPolicy.container, .mp4)
        XCTAssertEqual(job.plan.outputPolicy.audioCodec, .aac)
        XCTAssertEqual(job.plan.audioPlan?.route, TaptionAudioCodecRoute(sourceCodec: .vorbis, outputCodec: .aac))
        XCTAssertEqual(job.plan.audioPlan?.routeSelection.support, .softwareTranscode)
        XCTAssertEqual(job.plan.audioPlan?.routeSelection.decodeBackend, .softwareVLCDecoder)
        XCTAssertEqual(job.plan.audioPlan?.readiness.readiness, .softwareBackendExecutable)
        XCTAssertEqual(job.plan.audioPlan?.readiness.commandBackend, .softwareVLCDecoder)
        XCTAssertTrue(job.plan.audioPlan?.isRunnableInCurrentBuild ?? false)
        XCTAssertNil(job.plan.audioPlan?.commandPlan)
    }

    func testBundledVLCAudioDecodeFeedsAppleWriterForRepresentativeCurrentBuildCodecs() {
        XCTAssertEqual(
            SW_AudioCodecSupportCatalog.currentBuildBundledDecodeBackend(
                for: .aac,
                outputCodec: .aac,
                outputContainer: .mp4
            ),
            .softwareVLCDecoder
        )
        XCTAssertEqual(
            SW_AudioCodecSupportCatalog.currentBuildBundledDecodeBackend(
                for: .mp3,
                outputCodec: .aac,
                outputContainer: .mp4
            ),
            .softwareVLCDecoder
        )
        XCTAssertEqual(
            SW_AudioCodecSupportCatalog.currentBuildBundledDecodeBackend(
                for: .opus,
                outputCodec: .pcm,
                outputContainer: .mov
            ),
            .softwareVLCDecoder
        )
        XCTAssertEqual(
            SW_AudioCodecSupportCatalog.currentBuildBundledDecodeBackend(
                for: .opus,
                outputCodec: .alac,
                outputContainer: .mov
            ),
            .softwareVLCDecoder
        )
        XCTAssertEqual(
            SW_AudioCodecSupportCatalog.currentBuildBundledDecodeBackend(
                for: .amr,
                outputCodec: .pcm,
                outputContainer: .mov
            ),
            .softwareVLCDecoder
        )
        XCTAssertEqual(
            SW_AudioCodecSupportCatalog.currentBuildBundledDecodeBackend(
                for: .amr,
                outputCodec: .alac,
                outputContainer: .mov
            ),
            .softwareVLCDecoder
        )
        XCTAssertEqual(
            SW_AudioCodecSupportCatalog.currentBuildBundledDecodeBackend(
                for: .ac3,
                outputCodec: .pcm,
                outputContainer: .mov
            ),
            .softwareVLCDecoder
        )
        XCTAssertEqual(
            SW_AudioCodecSupportCatalog.currentBuildBundledDecodeBackend(
                for: .ac3,
                outputCodec: .alac,
                outputContainer: .mov
            ),
            .softwareVLCDecoder
        )
        XCTAssertEqual(
            SW_AudioCodecSupportCatalog.currentBuildBundledDecodeBackend(
                for: .eac3,
                outputCodec: .pcm,
                outputContainer: .mov
            ),
            .softwareVLCDecoder
        )
        XCTAssertEqual(
            SW_AudioCodecSupportCatalog.currentBuildBundledDecodeBackend(
                for: .eac3,
                outputCodec: .alac,
                outputContainer: .mov
            ),
            .softwareVLCDecoder
        )
        XCTAssertNil(
            SW_AudioCodecSupportCatalog.currentBuildBundledDecodeBackend(
                for: .opus,
                outputCodec: .pcm,
                outputContainer: .mp4
            )
        )
        XCTAssertNil(
            SW_AudioCodecSupportCatalog.currentBuildBundledDecodeBackend(
                for: .opus,
                outputCodec: .alac,
                outputContainer: .mp4
            )
        )

        for sourceCodec in [TaptionAudioCodec.opus, .vorbis, .amr] {
            let route = TaptionAudioCodecRoute(sourceCodec: sourceCodec, outputCodec: .aac)
            let selection = TaptionAudioCodecRoutePlanner.selectRoute(
                sourceCodec: sourceCodec,
                outputCodec: .aac,
                outputContainer: .mp4,
                preserveWhenPossible: false
            )
            let readiness = TaptionAudioCodecExecutionReadinessReporter.item(
                for: route,
                outputContainer: .mp4
            )
            let preferredDescriptor = TaptionAudioCodecDescriptorRegistry(
                outputContainer: .mp4
            ).preferredDescriptor(for: route)

            XCTAssertEqual(selection.support, .softwareTranscode, sourceCodec.displayName)
            XCTAssertEqual(selection.decodeBackend, .softwareVLCDecoder, sourceCodec.displayName)
            XCTAssertEqual(selection.encodeBackend, .appleAVAssetExport, sourceCodec.displayName)
            XCTAssertEqual(readiness.readiness, .softwareBackendExecutable, sourceCodec.displayName)
            XCTAssertTrue(readiness.isRunnableInCurrentBuild, sourceCodec.displayName)
            XCTAssertFalse(readiness.hasCommandPlan, sourceCodec.displayName)
            XCTAssertEqual(readiness.commandBackend, .softwareVLCDecoder, sourceCodec.displayName)
            XCTAssertEqual(preferredDescriptor?.backend, .softwareVLCDecoder, sourceCodec.displayName)
        }

        for sourceCodec in [TaptionAudioCodec.opus, .vorbis, .amr, .ac3, .eac3] {
            for outputCodec in [TaptionAudioCodec.pcm, .alac] {
                let route = TaptionAudioCodecRoute(sourceCodec: sourceCodec, outputCodec: outputCodec)
                let selection = TaptionAudioCodecRoutePlanner.selectRoute(
                    sourceCodec: sourceCodec,
                    outputCodec: outputCodec,
                    outputContainer: .mov,
                    preserveWhenPossible: false
                )
                let readiness = TaptionAudioCodecExecutionReadinessReporter.item(
                    for: route,
                    outputContainer: .mov
                )
                let preferredDescriptor = TaptionAudioCodecDescriptorRegistry(
                    outputContainer: .mov
                ).preferredDescriptor(for: route)
                let message = "\(sourceCodec.displayName) to \(outputCodec.displayName)"

                XCTAssertEqual(selection.support, .softwareTranscode, message)
                XCTAssertEqual(selection.decodeBackend, .softwareVLCDecoder, message)
                XCTAssertEqual(selection.encodeBackend, .appleAVAssetExport, message)
                XCTAssertEqual(readiness.readiness, .softwareBackendExecutable, message)
                XCTAssertTrue(readiness.isRunnableInCurrentBuild, message)
                XCTAssertFalse(readiness.hasCommandPlan, message)
                XCTAssertEqual(readiness.commandBackend, .softwareVLCDecoder, message)
                XCTAssertEqual(preferredDescriptor?.backend, .softwareVLCDecoder, message)
            }
        }
    }

    func testBundledH264AC3SampleEncodesHEVCMOVWithPCMAudioOnSoftwarePath() async throws {
        try await assertBundledH264DolbySampleEncodesHEVCMOVOnSoftwarePath(
            sampleFileName: "H.264 AC3.mp4",
            expectedSourceAudioCodec: .ac3,
            outputAudioCodec: .pcm,
            outputFileName: "h264-ac3-hevc-pcm.mov"
        )
    }

    func testBundledH264AC3SampleEncodesHEVCMOVWithALACAudioOnSoftwarePath() async throws {
        try await assertBundledH264DolbySampleEncodesHEVCMOVOnSoftwarePath(
            sampleFileName: "H.264 AC3.mp4",
            expectedSourceAudioCodec: .ac3,
            outputAudioCodec: .alac,
            outputFileName: "h264-ac3-hevc-alac.mov"
        )
    }

    func testBundledH264EAC3SampleEncodesHEVCMOVWithPCMAudioOnSoftwarePath() async throws {
        try await assertBundledH264DolbySampleEncodesHEVCMOVOnSoftwarePath(
            sampleFileName: "H.264 EAC3.mp4",
            expectedSourceAudioCodec: .eac3,
            outputAudioCodec: .pcm,
            outputFileName: "h264-eac3-hevc-pcm.mov"
        )
    }

    func testBundledH264EAC3SampleEncodesHEVCMOVWithALACAudioOnSoftwarePath() async throws {
        try await assertBundledH264DolbySampleEncodesHEVCMOVOnSoftwarePath(
            sampleFileName: "H.264 EAC3.mp4",
            expectedSourceAudioCodec: .eac3,
            outputAudioCodec: .alac,
            outputFileName: "h264-eac3-hevc-alac.mov"
        )
    }

    internal func assertBundledH264DolbySampleEncodesHEVCMOVOnSoftwarePath(
        sampleFileName: String,
        expectedSourceAudioCodec: TaptionAudioCodec,
        outputAudioCodec: TaptionAudioCodec,
        outputFileName: String
    ) async throws {
        let sampleURL = bundledTestVideosURL().appendingPathComponent(sampleFileName)
        guard FileManager.default.fileExists(atPath: sampleURL.path) else {
            XCTFail("Missing bundled Dolby proof sample at \(sampleURL.path)")
            return
        }

        let outputURL = temporaryTestURL(fileName: outputFileName)
        try? FileManager.default.removeItem(at: outputURL)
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
        let outputPolicy = TaptionVideoOutputPolicy(
            videoCodec: .hevc,
            audioCodec: outputAudioCodec,
            container: .mov
        )
        let job = try await core.prepareSingleAssetJob(
            sourceURL: sampleURL,
            temporaryOutputURL: outputURL,
            outputPolicy: outputPolicy,
            preferredMode: .software,
            savePolicy: TaptionSavePolicy(destination: .temporaryOnly, saveGate: .none)
        )
        let actualSourceAudioCodec = try XCTUnwrap(job.asset.audioTracks.first?.codec)

        XCTAssertEqual(job.asset.container, .mp4)
        XCTAssertEqual(job.asset.videoTrack?.codec, .h264)
        XCTAssertEqual(actualSourceAudioCodec, expectedSourceAudioCodec)
        XCTAssertEqual(job.asset.audioTracks.first?.sampleRate ?? 0, 44_100, accuracy: 1)
        XCTAssertEqual(job.asset.audioTracks.first?.channelCount, 2)
        XCTAssertEqual(job.plan.outputPolicy.videoCodec, .hevc)
        XCTAssertEqual(job.plan.outputPolicy.audioCodec, outputAudioCodec)
        XCTAssertEqual(job.plan.outputPolicy.container, .mov)
        XCTAssertEqual(job.routeSelection.route, TaptionCodecRoute(sourceCodec: .h264, outputCodec: .hevc))
        XCTAssertTrue(job.routeSelection.isEncodableNow)
        XCTAssertEqual(job.routeSelection.decodeBackend, .softwareVLCDecoder)
        XCTAssertEqual(job.plan.audioPlan?.route, TaptionAudioCodecRoute(sourceCodec: expectedSourceAudioCodec, outputCodec: outputAudioCodec))
        XCTAssertEqual(job.plan.audioPlan?.routeSelection.support, .softwareTranscode)
        XCTAssertEqual(job.plan.audioPlan?.routeSelection.decodeBackend, .softwareVLCDecoder)
        XCTAssertEqual(job.plan.audioPlan?.routeSelection.encodeBackend, .appleAVAssetExport)
        XCTAssertEqual(job.plan.audioPlan?.readiness.readiness, .softwareBackendExecutable)
        XCTAssertEqual(job.plan.audioPlan?.readiness.commandBackend, .softwareVLCDecoder)
        XCTAssertEqual(
            SW_AudioCodecSupportCatalog.currentBuildBundledDecodeBackend(
                for: expectedSourceAudioCodec,
                outputCodec: outputAudioCodec,
                outputContainer: .mov
            ),
            .softwareVLCDecoder
        )
        XCTAssertTrue(job.plan.audioPlan?.isRunnableInCurrentBuild ?? false)
        XCTAssertNil(job.plan.audioPlan?.commandPlan)
        XCTAssertEqual(job.plan.audioPlan?.options.sampleRate, 44_100)
        XCTAssertEqual(job.plan.audioPlan?.options.channelCount, 2)

        let result = try await core.encodePreparedJob(job, progress: { _ in })
        let outputAsset = try await AVFoundationMediaInspector().inspectVideo(at: result.temporaryOutputURL)

        XCTAssertTrue(FileManager.default.fileExists(atPath: result.temporaryOutputURL.path))
        XCTAssertEqual(result.usedBackend, .softwareVLCDecoder)
        XCTAssertEqual(result.usedMode, .software)
        XCTAssertEqual(outputAsset.container, .mov)
        XCTAssertEqual(outputAsset.videoTrack?.codec, .hevc)
        XCTAssertEqual(outputAsset.audioTracks.first?.codec, outputAudioCodec)
        XCTAssertEqual(outputAsset.audioTracks.first?.sampleRate ?? 0, 44_100, accuracy: 1)
        XCTAssertEqual(outputAsset.audioTracks.first?.channelCount, 2)
        XCTAssertFalse(outputAsset.audioTracks.isEmpty)
    }

    // MARK: Decoding without the playback clock

    struct DecodeComparisonOutput {
        let frameCount: Int
        let videoSeconds: Double
        let audioSeconds: Double
        let elapsedSeconds: Double
        let decodedWithoutClock: Bool
        let url: URL
    }

    /// Converts one file through the app's own path with the clock-free decode on or off.
    func convertForDecodeComparison(sourceURL: URL, clockFree: Bool) async throws -> DecodeComparisonOutput {
        let outputURL = temporaryTestURL(fileName: clockFree ? "clock-free.mov" : "clocked.mov")
        try? FileManager.default.removeItem(at: outputURL)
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
            outputPolicy: TaptionVideoOutputPolicy(videoCodec: .hevc, audioCodec: .pcm, container: .mov),
            savePolicy: TaptionSavePolicy(destination: .temporaryOnly, saveGate: .none)
        )
        XCTAssertEqual(job.routeSelection.decodeBackend, .softwareVLCDecoder, sourceURL.lastPathComponent)

        let wasEnabled = SW_ClockFreeDecode.isEnabled
        SW_ClockFreeDecode.isEnabled = clockFree
        defer { SW_ClockFreeDecode.isEnabled = wasEnabled }
        let completedBefore = SW_ClockFreeDecode.completedRunCount
        let startedAt = Date()
        let result = try await core.encodePreparedJob(job, progress: { _ in })
        let elapsed = Date().timeIntervalSince(startedAt)

        let asset = AVURLAsset(url: result.temporaryOutputURL)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let videoTrack = try XCTUnwrap(videoTracks.first)
        let videoRange = try await videoTrack.load(.timeRange)
        var audioSeconds = 0.0
        if let audioTrack = try await asset.loadTracks(withMediaType: .audio).first {
            audioSeconds = try await audioTrack.load(.timeRange).duration.seconds
        }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: nil)
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var frameCount = 0
        // Counted by samples: the reader also hands over buffers that carry none.
        while let sampleBuffer = output.copyNextSampleBuffer() {
            frameCount += CMSampleBufferGetNumSamples(sampleBuffer)
        }
        return DecodeComparisonOutput(
            frameCount: frameCount,
            videoSeconds: videoRange.duration.seconds,
            audioSeconds: audioSeconds,
            elapsedSeconds: elapsed,
            decodedWithoutClock: SW_ClockFreeDecode.completedRunCount > completedBefore,
            url: result.temporaryOutputURL
        )
    }

    /// The largest mean difference, 0...255, between the same frames of two files, over frames spread across them
    /// and the last one.
    func largestPictureDifference(_ first: URL, _ second: URL, frameStride: Int) async throws -> Double {
        func frames(_ url: URL) async throws -> [[UInt8]] {
            let asset = AVURLAsset(url: url)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            let track = try XCTUnwrap(tracks.first)
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(
                track: track,
                outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            )
            reader.add(output)
            XCTAssertTrue(reader.startReading())
            var result: [[UInt8]] = []
            var last: [UInt8]?
            var index = 0
            while let sample = output.copyNextSampleBuffer() {
                defer { index += 1 }
                guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
                CVPixelBufferLockBaseAddress(buffer, .readOnly)
                defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
                guard let base = CVPixelBufferGetBaseAddress(buffer) else { continue }
                let width = CVPixelBufferGetWidth(buffer)
                let height = CVPixelBufferGetHeight(buffer)
                let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
                var picked: [UInt8] = []
                // A 32 by 32 grid of pixels is enough to tell a shifted, flipped or recoloured frame.
                for gridY in 0..<32 {
                    for gridX in 0..<32 {
                        let x = (gridX * 2 + 1) * width / 64
                        let y = (gridY * 2 + 1) * height / 64
                        let pixel = base.advanced(by: y * rowBytes + x * 4).assumingMemoryBound(to: UInt8.self)
                        picked.append(pixel[0])
                        picked.append(pixel[1])
                        picked.append(pixel[2])
                    }
                }
                if index % frameStride == 0 {
                    result.append(picked)
                    last = nil
                } else {
                    last = picked
                }
            }
            if let last {
                result.append(last)
            }
            return result
        }
        let firstFrames = try await frames(first)
        let secondFrames = try await frames(second)
        XCTAssertEqual(firstFrames.count, secondFrames.count)
        var largest = 0.0
        for (one, other) in zip(firstFrames, secondFrames) where one.count == other.count && !one.isEmpty {
            var sum = 0
            for index in one.indices {
                sum += abs(Int(one[index]) - Int(other[index]))
            }
            largest = max(largest, Double(sum) / Double(one.count))
        }
        return largest
    }

    /// Decoding without the clock is only a faster way to the same file: as many frames, the same pictures in the
    /// same order, and sound of the same length as the clocked decode gives.
    func testDecodingWithoutTheClockGivesWhatTheClockedDecodeGives() async throws {
        // Theora goes through a packetizer of its own and is where libvlc's own colour conversion went wrong;
        // HuffYUV and VP8 go through the `copy` packetizer, which keeps the last picture back.
        var sources = ["Theora.ogv", "HuffYUV.avi", "VP8.webm"]
            .map { bundledTestVideosURL().appendingPathComponent($0) }
        // Interlaced: the stream output can lose its first picture, then the attempted fast run retries clocked.
        if let interlaced = Bundle(for: Self.self).url(forResource: "Interlaced MPEG-2", withExtension: "mpg") {
            sources.append(interlaced)
        }
        // More files, for measuring: TEST_RUNNER_TAPTION_CLOCK_FREE_SAMPLES=<folder>, and
        // TEST_RUNNER_TAPTION_CLOCK_FREE_KEEP=<folder> to keep both outputs. On a device, where the app's folder is
        // not known beforehand, a relative folder is looked for in the app's Documents.
        func folderURL(_ folder: String) -> URL {
            folder.hasPrefix("/")
                ? URL(fileURLWithPath: folder)
                : FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent(folder, isDirectory: true)
        }
        if let folder = ProcessInfo.processInfo.environment["TAPTION_CLOCK_FREE_SAMPLES"] {
            let samplesURL = folderURL(folder)
            let extra = try FileManager.default.contentsOfDirectory(
                at: samplesURL, includingPropertiesForKeys: nil
            )
            sources = extra.sorted { $0.lastPathComponent < $1.lastPathComponent }
        } else if !sources.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) {
            // The bundled samples live in the source tree, which only the simulator can read; a device run is given
            // its files with TAPTION_CLOCK_FREE_SAMPLES.
            throw XCTSkip("The bundled samples are not reachable here.")
        }

        for source in sources {
            let name = source.lastPathComponent
            XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), name)
            let fast = try await convertForDecodeComparison(sourceURL: source, clockFree: true)
            if let keep = ProcessInfo.processInfo.environment["TAPTION_CLOCK_FREE_KEEP"] {
                let kept = folderURL(keep).appendingPathComponent("\(name).fast.mov")
                try? FileManager.default.removeItem(at: kept)
                try? FileManager.default.copyItem(at: fast.url, to: kept)
            }
            let clocked: DecodeComparisonOutput
            do {
                clocked = try await convertForDecodeComparison(sourceURL: source, clockFree: false)
            } catch {
                // Under load the clocked decode can fall behind and refuse its own result.
                print("CLOCKFREE \(name) fast=\(fast.elapsedSeconds)s frames=\(fast.frameCount) clocked failed: \(error)")
                try? FileManager.default.removeItem(at: fast.url)
                continue
            }
            if let keep = ProcessInfo.processInfo.environment["TAPTION_CLOCK_FREE_KEEP"] {
                let kept = folderURL(keep).appendingPathComponent("\(name).clocked.mov")
                try? FileManager.default.removeItem(at: kept)
                try? FileManager.default.copyItem(at: clocked.url, to: kept)
            }
            defer {
                try? FileManager.default.removeItem(at: fast.url)
                try? FileManager.default.removeItem(at: clocked.url)
            }
            let difference = try await largestPictureDifference(fast.url, clocked.url, frameStride: 7)
            print(String(
                format: "CLOCKFREE %@ fast=%.2fs clocked=%.2fs x%.1f frames=%d/%d video=%.3f/%.3f audio=%.3f/%.3f "
                    + "diff=%.2f usedFast=%@",
                name, fast.elapsedSeconds, clocked.elapsedSeconds,
                clocked.elapsedSeconds / max(fast.elapsedSeconds, 0.001),
                fast.frameCount, clocked.frameCount, fast.videoSeconds, clocked.videoSeconds,
                fast.audioSeconds, clocked.audioSeconds, difference, "\(fast.decodedWithoutClock)"
            ))
            if name == "Interlaced MPEG-2.mpg" {
                XCTAssertFalse(fast.decodedWithoutClock, "\(name) must preserve every interlaced picture")
            } else {
                XCTAssertTrue(fast.decodedWithoutClock, "\(name) fell back to the clocked decode")
            }
            XCTAssertFalse(clocked.decodedWithoutClock, name)
            XCTAssertEqual(fast.frameCount, clocked.frameCount, name)
            XCTAssertEqual(fast.videoSeconds, clocked.videoSeconds, accuracy: 0.001, name)
            XCTAssertEqual(fast.audioSeconds, clocked.audioSeconds, accuracy: 0.05, name)
            XCTAssertLessThan(difference, 2.5, "\(name): the pictures differ")
        }
    }

    func testMPEGPictureFlagRequiresCompleteCodingExtension() {
        let prefix = Data([0, 0, 1, 0xb3, 0x2d, 0x01, 0xe0, 0x14,
                           0, 0, 1, 0xb5, 0x8f, 0xff, 0xf3, 0x84])
        XCTAssertFalse(SW_ClockFreeDecode.interlacedPictureHeader(prefix))
        XCTAssertFalse(SW_ClockFreeDecode.interlacedPictureHeader(prefix + Data([0x80])))
        XCTAssertTrue(SW_ClockFreeDecode.interlacedPictureHeader(prefix + Data([0])))
    }

    /// The PS decoder must drain delayed pictures and blend both fields without a playback deadline.
    func testAnInterlacedSourceKeepsEveryDeinterlacedPicture() async throws {
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Interlaced MPEG-2", withExtension: "mpg"))
        let fast = try await convertForDecodeComparison(sourceURL: source, clockFree: true)
        defer { try? FileManager.default.removeItem(at: fast.url) }

        XCTAssertTrue(SW_MPEG2HEVCTranscoder.usesFieldBlend(source))
        XCTAssertFalse(fast.decodedWithoutClock, "PS does not use VLC stream output")
        // The elementary stream has 45 picture start codes. VLC auto mode
        // previously displayed picture zero twice while enabling its filter.
        XCTAssertEqual(fast.frameCount, 45)
        // The PS starts with audio at 0.523344 s and video at 0.533367 s.
        // AVFoundation includes the leading empty edit in the video track duration.
        let asset = AVURLAsset(url: fast.url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let video = try XCTUnwrap(tracks.first)
        let segments = try await video.load(.segments)
        let pictures = segments.filter { !$0.isEmpty }.map { $0.timeMapping.target }
        let first = try XCTUnwrap(pictures.first)
        let lead = 0.533367 - 0.523344
        let duration = 45 * 1001.0 / 30000
        XCTAssertEqual(first.start.seconds, lead, accuracy: 0.002)
        XCTAssertEqual(pictures.reduce(0.0) { $0 + $1.duration.seconds }, duration, accuracy: 0.005)
        XCTAssertEqual(fast.videoSeconds, lead + duration, accuracy: 0.005)
        XCTAssertGreaterThan(fast.audioSeconds, 1.3)
        let combing = try await combingRatio(fast.url, frameIndex: 22)
        // About 1.2 for the source's own woven fields, about 0.93 once deinterlaced.
        XCTAssertLessThan(combing, 1.05, "the pictures are still combed")
    }

    /// How much neighbouring lines differ compared with lines two apart, on the green channel of one frame. Woven
    /// fields of a moving picture make neighbouring lines differ more.
    func combingRatio(_ url: URL, frameIndex: Int) async throws -> Double {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var index = 0
        while let sample = output.copyNextSampleBuffer() {
            defer { index += 1 }
            guard index == frameIndex, let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            let width = CVPixelBufferGetWidth(buffer)
            let height = CVPixelBufferGetHeight(buffer)
            let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
            var adjacent = 0
            var twoApart = 0
            for y in 0..<(height - 2) {
                for x in stride(from: 0, to: width, by: 2) {
                    let green = Int(base[y * rowBytes + x * 4 + 1])
                    adjacent += abs(green - Int(base[(y + 1) * rowBytes + x * 4 + 1]))
                    twoApart += abs(green - Int(base[(y + 2) * rowBytes + x * 4 + 1]))
                }
            }
            reader.cancelReading()
            return Double(adjacent) / Double(max(twoApart, 1))
        }
        XCTFail("No frame \(frameIndex) in \(url.lastPathComponent)")
        return 0
    }

    func testBundledTheoraOpusSampleEncodesHEVCMOVWithPCMAudio() async throws {
        try await assertBundledTheoraSampleEncodesHEVCMOV(
            sampleFileName: "Theora.ogv",
            expectedSourceAudioCodec: .opus,
            outputAudioCodec: .pcm,
            outputFileName: "theora-opus-hevc-pcm.mov"
        )
    }

    func testBundledTheoraOpusSampleEncodesHEVCMOVWithALACAudio() async throws {
        try await assertBundledTheoraSampleEncodesHEVCMOV(
            sampleFileName: "Theora.ogv",
            expectedSourceAudioCodec: .opus,
            outputAudioCodec: .alac,
            outputFileName: "theora-opus-hevc-alac.mov"
        )
    }

    func testBundledTheoraVorbisSampleEncodesHEVCMOVWithPCMAudio() async throws {
        try await assertBundledTheoraSampleEncodesHEVCMOV(
            sampleFileName: "Theora Vorbis.ogv",
            expectedSourceAudioCodec: .vorbis,
            outputAudioCodec: .pcm,
            outputFileName: "theora-vorbis-hevc-pcm.mov"
        )
    }

    func testBundledTheoraVorbisSampleEncodesHEVCMOVWithALACAudio() async throws {
        try await assertBundledTheoraSampleEncodesHEVCMOV(
            sampleFileName: "Theora Vorbis.ogv",
            expectedSourceAudioCodec: .vorbis,
            outputAudioCodec: .alac,
            outputFileName: "theora-vorbis-hevc-alac.mov"
        )
    }

    internal func assertBundledTheoraSampleEncodesHEVCMOV(
        sampleFileName: String,
        expectedSourceAudioCodec: TaptionAudioCodec,
        outputAudioCodec: TaptionAudioCodec,
        outputFileName: String
    ) async throws {
        let sampleURL = bundledTestVideosURL().appendingPathComponent(sampleFileName)
        guard FileManager.default.fileExists(atPath: sampleURL.path) else {
            XCTFail("Missing bundled Theora proof sample at \(sampleURL.path)")
            return
        }

        let outputURL = temporaryTestURL(fileName: outputFileName)
        try? FileManager.default.removeItem(at: outputURL)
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
        let outputPolicy = TaptionVideoOutputPolicy(
            videoCodec: .hevc,
            audioCodec: outputAudioCodec,
            container: .mov
        )
        let job = try await core.prepareSingleAssetJob(
            sourceURL: sampleURL,
            temporaryOutputURL: outputURL,
            outputPolicy: outputPolicy,
            savePolicy: TaptionSavePolicy(destination: .temporaryOnly, saveGate: .none)
        )
        let sourceAudioCodec = try XCTUnwrap(job.asset.audioTracks.first?.codec)

        XCTAssertEqual(job.asset.container, .ogg)
        XCTAssertEqual(job.asset.videoTrack?.codec, .theora)
        XCTAssertEqual(sourceAudioCodec, expectedSourceAudioCodec)
        XCTAssertEqual(job.asset.audioTracks.first?.sampleRate ?? 0, 48_000, accuracy: 1)
        XCTAssertEqual(job.asset.audioTracks.first?.channelCount, 2)
        XCTAssertEqual(job.plan.outputPolicy.videoCodec, .hevc)
        XCTAssertEqual(job.plan.outputPolicy.audioCodec, outputAudioCodec)
        XCTAssertEqual(job.plan.outputPolicy.container, .mov)
        XCTAssertEqual(job.routeSelection.route, TaptionCodecRoute(sourceCodec: .theora, outputCodec: .hevc))
        XCTAssertTrue(job.routeSelection.isEncodableNow)
        XCTAssertEqual(job.routeSelection.decodeBackend, .softwareVLCDecoder)
        XCTAssertEqual(job.plan.audioPlan?.route, TaptionAudioCodecRoute(sourceCodec: expectedSourceAudioCodec, outputCodec: outputAudioCodec))
        XCTAssertEqual(job.plan.audioPlan?.routeSelection.support, .softwareTranscode)
        XCTAssertEqual(job.plan.audioPlan?.routeSelection.decodeBackend, .softwareVLCDecoder)
        XCTAssertEqual(job.plan.audioPlan?.routeSelection.encodeBackend, .appleAVAssetExport)
        XCTAssertEqual(job.plan.audioPlan?.readiness.readiness, .softwareBackendExecutable)
        XCTAssertEqual(job.plan.audioPlan?.readiness.commandBackend, .softwareVLCDecoder)
        XCTAssertEqual(
            SW_AudioCodecSupportCatalog.currentBuildBundledDecodeBackend(
                for: expectedSourceAudioCodec,
                outputCodec: outputAudioCodec,
                outputContainer: .mov
            ),
            .softwareVLCDecoder
        )
        XCTAssertTrue(job.plan.audioPlan?.isRunnableInCurrentBuild ?? false)
        XCTAssertNil(job.plan.audioPlan?.commandPlan)
        XCTAssertEqual(job.plan.audioPlan?.options.sampleRate, 48_000)
        XCTAssertEqual(job.plan.audioPlan?.options.channelCount, 2)

        let result = try await core.encodePreparedJob(job, progress: { _ in })
        let outputAsset = try await AVFoundationMediaInspector().inspectVideo(at: result.temporaryOutputURL)

        XCTAssertTrue(FileManager.default.fileExists(atPath: result.temporaryOutputURL.path))
        XCTAssertEqual(result.usedBackend, .softwareVLCDecoder)
        XCTAssertEqual(result.usedMode, .software)
        XCTAssertEqual(outputAsset.container, .mov)
        XCTAssertEqual(outputAsset.videoTrack?.codec, .hevc)
        XCTAssertEqual(outputAsset.audioTracks.first?.codec, outputAudioCodec)
        XCTAssertEqual(outputAsset.audioTracks.first?.sampleRate ?? 0, 48_000, accuracy: 1)
        XCTAssertEqual(outputAsset.audioTracks.first?.channelCount, 2)
        XCTAssertFalse(outputAsset.audioTracks.isEmpty)
    }

    func testBundledFlashVideoMP3SampleEncodesHEVCMOVWithPCMAudio() async throws {
        try await assertBundledFlashVideoMP3SampleEncodesHEVCMOV(
            outputAudioCodec: .pcm,
            outputFileName: "flash-video-mp3-hevc-pcm.mov"
        )
    }

    func testBundledFlashVideoMP3SampleEncodesHEVCMOVWithALACAudio() async throws {
        try await assertBundledFlashVideoMP3SampleEncodesHEVCMOV(
            outputAudioCodec: .alac,
            outputFileName: "flash-video-mp3-hevc-alac.mov"
        )
    }

    internal func assertBundledFlashVideoMP3SampleEncodesHEVCMOV(
        outputAudioCodec: TaptionAudioCodec,
        outputFileName: String
    ) async throws {
        let sampleURL = bundledTestVideosURL().appendingPathComponent("Flash Video.flv")
        guard FileManager.default.fileExists(atPath: sampleURL.path) else {
            XCTFail("Missing bundled MP3 proof sample at \(sampleURL.path)")
            return
        }

        let outputURL = temporaryTestURL(fileName: outputFileName)
        try? FileManager.default.removeItem(at: outputURL)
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
        let outputPolicy = TaptionVideoOutputPolicy(
            videoCodec: .hevc,
            audioCodec: outputAudioCodec,
            container: .mov
        )
        let job = try await core.prepareSingleAssetJob(
            sourceURL: sampleURL,
            temporaryOutputURL: outputURL,
            outputPolicy: outputPolicy,
            savePolicy: TaptionSavePolicy(destination: .temporaryOnly, saveGate: .none)
        )
        let sourceAudioCodec = try XCTUnwrap(job.asset.audioTracks.first?.codec)

        XCTAssertEqual(job.asset.container, .flv)
        XCTAssertEqual(job.asset.videoTrack?.codec, .flashVideo)
        XCTAssertEqual(sourceAudioCodec, .mp3)
        XCTAssertEqual(job.asset.audioTracks.first?.sampleRate ?? 0, 44_100, accuracy: 1)
        XCTAssertEqual(job.asset.audioTracks.first?.channelCount, 2)
        XCTAssertEqual(job.plan.outputPolicy.videoCodec, .hevc)
        XCTAssertEqual(job.plan.outputPolicy.audioCodec, outputAudioCodec)
        XCTAssertEqual(job.plan.outputPolicy.container, .mov)
        XCTAssertEqual(job.routeSelection.route, TaptionCodecRoute(sourceCodec: .flashVideo, outputCodec: .hevc))
        XCTAssertTrue(job.routeSelection.isEncodableNow)
        XCTAssertEqual(job.routeSelection.decodeBackend, .softwareVLCDecoder)
        XCTAssertEqual(job.plan.audioPlan?.route, TaptionAudioCodecRoute(sourceCodec: .mp3, outputCodec: outputAudioCodec))
        XCTAssertEqual(job.plan.audioPlan?.routeSelection.support, .nativeTranscode)
        XCTAssertEqual(job.plan.audioPlan?.routeSelection.decodeBackend, .appleAVAssetExport)
        XCTAssertEqual(job.plan.audioPlan?.routeSelection.encodeBackend, .appleAVAssetExport)
        XCTAssertEqual(job.plan.audioPlan?.readiness.readiness, .nativeTranscodeInCurrentBuild)
        XCTAssertNil(job.plan.audioPlan?.readiness.commandBackend)
        XCTAssertTrue(job.plan.audioPlan?.isRunnableInCurrentBuild ?? false)
        XCTAssertNil(job.plan.audioPlan?.commandPlan)
        XCTAssertEqual(job.plan.audioPlan?.options.sampleRate, 44_100)
        XCTAssertEqual(job.plan.audioPlan?.options.channelCount, 2)

        let result = try await core.encodePreparedJob(job, progress: { _ in })
        let outputAsset = try await AVFoundationMediaInspector().inspectVideo(at: result.temporaryOutputURL)

        XCTAssertTrue(FileManager.default.fileExists(atPath: result.temporaryOutputURL.path))
        XCTAssertEqual(result.usedBackend, .softwareVLCDecoder)
        XCTAssertEqual(result.usedMode, .software)
        XCTAssertEqual(outputAsset.container, .mov)
        XCTAssertEqual(outputAsset.videoTrack?.codec, .hevc)
        XCTAssertEqual(outputAsset.audioTracks.first?.codec, outputAudioCodec)
        XCTAssertEqual(outputAsset.audioTracks.first?.sampleRate ?? 0, 44_100, accuracy: 1)
        XCTAssertEqual(outputAsset.audioTracks.first?.channelCount, 2)
        XCTAssertFalse(outputAsset.audioTracks.isEmpty)
    }

    func testBundledQuickTimeVideoAACSampleEncodesHEVCMOVWithPCMAudio() async throws {
        try await assertBundledQuickTimeVideoAACSampleEncodesHEVCMOV(
            outputAudioCodec: .pcm,
            outputFileName: "quicktime-video-aac-hevc-pcm.mov"
        )
    }

    func testBundledQuickTimeVideoAACSampleEncodesHEVCMOVWithALACAudio() async throws {
        try await assertBundledQuickTimeVideoAACSampleEncodesHEVCMOV(
            outputAudioCodec: .alac,
            outputFileName: "quicktime-video-aac-hevc-alac.mov"
        )
    }

    internal func assertBundledQuickTimeVideoAACSampleEncodesHEVCMOV(
        outputAudioCodec: TaptionAudioCodec,
        outputFileName: String
    ) async throws {
        let sampleURL = bundledTestVideosURL().appendingPathComponent("QuickTime Video.mov")
        guard FileManager.default.fileExists(atPath: sampleURL.path) else {
            XCTFail("Missing bundled AAC proof sample at \(sampleURL.path)")
            return
        }

        let outputURL = temporaryTestURL(fileName: outputFileName)
        try? FileManager.default.removeItem(at: outputURL)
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
        let outputPolicy = TaptionVideoOutputPolicy(
            videoCodec: .hevc,
            audioCodec: outputAudioCodec,
            container: .mov
        )
        let job = try await core.prepareSingleAssetJob(
            sourceURL: sampleURL,
            temporaryOutputURL: outputURL,
            outputPolicy: outputPolicy,
            savePolicy: TaptionSavePolicy(destination: .temporaryOnly, saveGate: .none)
        )
        let sourceAudioCodec = try XCTUnwrap(job.asset.audioTracks.first?.codec)

        XCTAssertEqual(job.asset.container, .mov)
        XCTAssertEqual(job.asset.videoTrack?.codec, .quickTimeVideo)
        XCTAssertEqual(sourceAudioCodec, .aac)
        XCTAssertEqual(job.asset.audioTracks.first?.sampleRate ?? 0, 48_000, accuracy: 1)
        XCTAssertEqual(job.asset.audioTracks.first?.channelCount, 2)
        XCTAssertEqual(job.plan.outputPolicy.videoCodec, .hevc)
        XCTAssertEqual(job.plan.outputPolicy.audioCodec, outputAudioCodec)
        XCTAssertEqual(job.plan.outputPolicy.container, .mov)
        XCTAssertEqual(job.routeSelection.route, TaptionCodecRoute(sourceCodec: .quickTimeVideo, outputCodec: .hevc))
        XCTAssertTrue(job.routeSelection.isEncodableNow)
        XCTAssertEqual(job.routeSelection.decodeBackend, .softwareVLCDecoder)
        XCTAssertEqual(job.plan.audioPlan?.route, TaptionAudioCodecRoute(sourceCodec: .aac, outputCodec: outputAudioCodec))
        XCTAssertEqual(job.plan.audioPlan?.routeSelection.support, .nativeTranscode)
        XCTAssertEqual(job.plan.audioPlan?.routeSelection.decodeBackend, .appleAVAssetExport)
        XCTAssertEqual(job.plan.audioPlan?.routeSelection.encodeBackend, .appleAVAssetExport)
        XCTAssertEqual(job.plan.audioPlan?.readiness.readiness, .nativeTranscodeInCurrentBuild)
        XCTAssertNil(job.plan.audioPlan?.readiness.commandBackend)
        XCTAssertTrue(job.plan.audioPlan?.isRunnableInCurrentBuild ?? false)
        XCTAssertNil(job.plan.audioPlan?.commandPlan)
        XCTAssertEqual(job.plan.audioPlan?.options.sampleRate, 48_000)
        XCTAssertEqual(job.plan.audioPlan?.options.channelCount, 2)

        let result = try await core.encodePreparedJob(job, progress: { _ in })
        let outputAsset = try await AVFoundationMediaInspector().inspectVideo(at: result.temporaryOutputURL)

        XCTAssertTrue(FileManager.default.fileExists(atPath: result.temporaryOutputURL.path))
        XCTAssertEqual(result.usedBackend, .softwareVLCDecoder)
        XCTAssertEqual(result.usedMode, .software)
        XCTAssertEqual(outputAsset.container, .mov)
        XCTAssertEqual(outputAsset.videoTrack?.codec, .hevc)
        XCTAssertEqual(outputAsset.audioTracks.first?.codec, outputAudioCodec)
        XCTAssertEqual(outputAsset.audioTracks.first?.sampleRate ?? 0, 48_000, accuracy: 1)
        XCTAssertEqual(outputAsset.audioTracks.first?.channelCount, 2)
        XCTAssertFalse(outputAsset.audioTracks.isEmpty)
    }

    func testBundledAMRWBH263SampleEncodesHEVCMOVWithPCMAudio() async throws {
        try await assertBundledAMRWBH263SampleEncodesHEVCMOV(
            outputAudioCodec: .pcm,
            outputFileName: "amr-wb-h263-hevc-pcm.mov"
        )
    }

    func testBundledAMRWBH263SampleEncodesHEVCMOVWithALACAudio() async throws {
        try await assertBundledAMRWBH263SampleEncodesHEVCMOV(
            outputAudioCodec: .alac,
            outputFileName: "amr-wb-h263-hevc-alac.mov"
        )
    }

    internal func assertBundledAMRWBH263SampleEncodesHEVCMOV(
        outputAudioCodec: TaptionAudioCodec,
        outputFileName: String
    ) async throws {
        let sampleURL = bundledTestVideosURL().appendingPathComponent("AMR-WB H.263.3gp")
        guard FileManager.default.fileExists(atPath: sampleURL.path) else {
            XCTFail("Missing bundled AMR-WB proof sample at \(sampleURL.path)")
            return
        }

        let outputURL = temporaryTestURL(fileName: outputFileName)
        try? FileManager.default.removeItem(at: outputURL)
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
        let outputPolicy = TaptionVideoOutputPolicy(
            videoCodec: .hevc,
            audioCodec: outputAudioCodec,
            container: .mov
        )
        let job = try await core.prepareSingleAssetJob(
            sourceURL: sampleURL,
            temporaryOutputURL: outputURL,
            outputPolicy: outputPolicy,
            savePolicy: TaptionSavePolicy(destination: .temporaryOnly, saveGate: .none)
        )
        let sourceAudioCodec = try XCTUnwrap(job.asset.audioTracks.first?.codec)

        XCTAssertEqual(job.asset.container, .threeGP)
        XCTAssertEqual(job.asset.videoTrack?.codec, .h263)
        XCTAssertEqual(sourceAudioCodec, .amr)
        XCTAssertEqual(job.asset.audioTracks.first?.sampleRate ?? 0, 16_000, accuracy: 1)
        XCTAssertEqual(job.asset.audioTracks.first?.channelCount, 1)
        XCTAssertEqual(job.plan.outputPolicy.videoCodec, .hevc)
        XCTAssertEqual(job.plan.outputPolicy.audioCodec, outputAudioCodec)
        XCTAssertEqual(job.plan.outputPolicy.container, .mov)
        XCTAssertEqual(job.routeSelection.route, TaptionCodecRoute(sourceCodec: .h263, outputCodec: .hevc))
        XCTAssertTrue(job.routeSelection.isEncodableNow)
        XCTAssertEqual(job.routeSelection.decodeBackend, .softwareVLCDecoder)
        XCTAssertEqual(job.plan.audioPlan?.route, TaptionAudioCodecRoute(sourceCodec: .amr, outputCodec: outputAudioCodec))
        XCTAssertEqual(job.plan.audioPlan?.routeSelection.decodeBackend, .softwareVLCDecoder)
        XCTAssertEqual(job.plan.audioPlan?.routeSelection.encodeBackend, .appleAVAssetExport)
        XCTAssertEqual(job.plan.audioPlan?.readiness.readiness, .softwareBackendExecutable)
        XCTAssertEqual(job.plan.audioPlan?.readiness.commandBackend, .softwareVLCDecoder)
        XCTAssertTrue(job.plan.audioPlan?.isRunnableInCurrentBuild ?? false)
        XCTAssertNil(job.plan.audioPlan?.commandPlan)
        XCTAssertEqual(job.plan.audioPlan?.options.sampleRate, 48_000)
        XCTAssertEqual(job.plan.audioPlan?.options.channelCount, 1)

        let result = try await core.encodePreparedJob(job, progress: { _ in })
        let outputAsset = try await AVFoundationMediaInspector().inspectVideo(at: result.temporaryOutputURL)

        XCTAssertTrue(FileManager.default.fileExists(atPath: result.temporaryOutputURL.path))
        XCTAssertEqual(result.usedBackend, .softwareVLCDecoder)
        XCTAssertEqual(result.usedMode, .software)
        XCTAssertEqual(outputAsset.container, .mov)
        XCTAssertEqual(outputAsset.videoTrack?.codec, .hevc)
        XCTAssertEqual(outputAsset.audioTracks.first?.codec, outputAudioCodec)
        XCTAssertEqual(outputAsset.audioTracks.first?.sampleRate ?? 0, 48_000, accuracy: 1)
        XCTAssertEqual(outputAsset.audioTracks.first?.channelCount, 1)
        XCTAssertFalse(outputAsset.audioTracks.isEmpty)
    }

    func testLocalRealVP8WebMSampleCanEncodeHEVCWithAACAudio() async throws {
        try requireLocalRealSampleProofs()

        let sampleURL = URL(fileURLWithPath: "\(downloadedSamplesPath)/real_samples/Demo_Video_Tutorial_8s.webm")
        guard FileManager.default.fileExists(atPath: sampleURL.path) else {
            throw XCTSkip("Local real-sample proof requires Demo_Video_Tutorial_8s.webm.")
        }

        let outputURL = temporaryTestURL(fileName: "Demo_Video_Tutorial_8s_actual_app_hevc.mp4")
        try? FileManager.default.removeItem(at: outputURL)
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
        let job = try await core.prepareSingleAssetHEVCJob(
            sourceURL: sampleURL,
            temporaryOutputURL: outputURL,
            savePolicy: TaptionSavePolicy(destination: .temporaryOnly, saveGate: .none)
        )

        let result = try await core.encodePreparedJob(job, progress: { _ in })
        let outputAsset = try await AVFoundationMediaInspector().inspectVideo(at: result.temporaryOutputURL)

        XCTAssertTrue(FileManager.default.fileExists(atPath: result.temporaryOutputURL.path))
        XCTAssertEqual(result.usedBackend, .softwareVLCDecoder)
        XCTAssertEqual(result.usedMode, .software)
        XCTAssertEqual(outputAsset.container, .mp4)
        XCTAssertEqual(outputAsset.videoTrack?.codec, .hevc)
        XCTAssertEqual(outputAsset.audioTracks.first?.codec, .aac)
        XCTAssertFalse(outputAsset.audioTracks.isEmpty)
    }

    func testLocalRealVC1RawSampleUsesBundledFFmpegDecodeBridgeRoute() async throws {
        try requireLocalRealSampleProofs()

        let samplePath = ProcessInfo.processInfo.environment["TAPTION_VC1_SAMPLE_PATH"]
            ?? "\(downloadedSamplesPath)/internet_supported_missing_2026-07-06/sample_videos/vc1_advanced_profile_2.vc1"
        let sampleURL = URL(fileURLWithPath: samplePath)
        guard FileManager.default.fileExists(atPath: sampleURL.path) else {
            throw XCTSkip("Local VC-1 real-sample proof requires \(sampleURL.path).")
        }

        let outputURL = temporaryTestURL(fileName: "vc1-raw-actual-app-hevc.mp4")
        try? FileManager.default.removeItem(at: outputURL)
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
            sourceURL: sampleURL,
            temporaryOutputURL: outputURL,
            outputPolicy: TaptionVideoOutputPolicy(videoCodec: .hevc, container: .mp4),
            savePolicy: TaptionSavePolicy(destination: .temporaryOnly, saveGate: .none)
        )

        XCTAssertEqual(job.asset.container, .rawElementaryStream)
        XCTAssertEqual(job.asset.videoTrack?.codec, .vc1)
        XCTAssertEqual(job.routeSelection.route, TaptionCodecRoute(sourceCodec: .vc1, outputCodec: .hevc))
        XCTAssertEqual(job.routeSelection.support, .implemented)
        XCTAssertTrue(job.routeSelection.isEncodableNow)
        XCTAssertNotEqual(job.routeSelection.executionKind, .planned)
        XCTAssertEqual(job.routeSelection.decodeBackend, .ffmpegFamily)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outputURL.path) == false)

        XCTAssertTrue(TaptionCodecTranscodingRegistry.live.plannedDescriptors(for: job.routeSelection.route).isEmpty)
        XCTAssertTrue(
            TaptionCodecTranscodingRegistry.live.descriptors(for: job.routeSelection.route)
                .contains { $0.backend == .ffmpegFamily && $0.mode == .software }
        )
    }

    func testLocalRealVC1WrappedPCMSamplePreservesAudioInMP4AndMOV() async throws {
        let bundledSamplePath = Bundle(for: type(of: self))
            .url(forResource: "vc1-pcm", withExtension: "avi")?
            .path
        let samplePath = ProcessInfo.processInfo.environment["TAPTION_VC1_AUDIO_SAMPLE_PATH"]
            ?? bundledSamplePath
            ?? "/tmp/taption-audio-review/vc1-pcm.avi"
        let sampleURL = URL(fileURLWithPath: samplePath)
        guard FileManager.default.fileExists(atPath: sampleURL.path) else {
            throw XCTSkip("Local VC-1/PCM sample proof requires \(sampleURL.path).")
        }

        let core = TaptionVideoCore(
            services: TaptionVideoCoreServices(
                inspector: AVFoundationMediaInspector(),
                encoder: AVFoundationHEVCEncoderService(),
                storageChecker: FakeStorageChecker(),
                pendingSaveStore: FakePendingSaveStore(),
                saveGateAuthorizer: FakeAdGate()
            )
        )

        for container in [TaptionVideoContainer.mp4, .mov] {
            let outputURL = temporaryTestURL(
                fileName: "vc1-pcm-actual-app-hevc.\(container.defaultFileExtension)"
            )
            try? FileManager.default.removeItem(at: outputURL)
            defer { try? FileManager.default.removeItem(at: outputURL) }

            let job = try await core.prepareSingleAssetJob(
                sourceURL: sampleURL,
                temporaryOutputURL: outputURL,
                outputPolicy: TaptionVideoOutputPolicy(
                    videoCodec: .hevc,
                    audioCodec: .aac,
                    container: container
                ),
                savePolicy: TaptionSavePolicy(destination: .temporaryOnly, saveGate: .none)
            )

            XCTAssertEqual(job.asset.container, .avi, container.rawValue)
            XCTAssertEqual(job.asset.videoTrack?.codec, .vc1, container.rawValue)
            XCTAssertEqual(job.asset.audioTracks.first?.codec, .pcm, container.rawValue)
            XCTAssertEqual(job.routeSelection.decodeBackend, .ffmpegFamily, container.rawValue)
            XCTAssertEqual(
                job.plan.audioPlan?.route,
                TaptionAudioCodecRoute(sourceCodec: .pcm, outputCodec: .aac),
                container.rawValue
            )

            let result = try await core.encodePreparedJob(job, progress: { _ in })
            let outputAsset = try await AVFoundationMediaInspector().inspectVideo(
                at: result.temporaryOutputURL
            )

            XCTAssertEqual(result.usedBackend, .ffmpegFamily, container.rawValue)
            XCTAssertEqual(outputAsset.container, container, container.rawValue)
            XCTAssertEqual(outputAsset.videoTrack?.codec, .hevc, container.rawValue)
            XCTAssertEqual(outputAsset.audioTracks.first?.codec, .aac, container.rawValue)
            XCTAssertEqual(outputAsset.audioTracks.first?.sampleRate ?? 0, 44_100, accuracy: 1)
            XCTAssertEqual(outputAsset.audioTracks.first?.channelCount, 1, container.rawValue)
            try await assertDecodedVideoSignalPresent(at: result.temporaryOutputURL)
            try await assertDecodedAudioSignalPresent(at: result.temporaryOutputURL)
        }
    }

    func testLocalRealQuickTimeRPZASampleEncodesWithLegacyFrameHoldDuration() async throws {
        try requireLocalRealSampleProofs()

        let samplePath = ProcessInfo.processInfo.environment["TAPTION_RPZA_SAMPLE_PATH"]
            ?? "\(downloadedSamplesPath)/internet_supported_missing_2026-07-06/sample_videos/rpza_1701-D.mov"
        let sampleURL = URL(fileURLWithPath: samplePath)
        guard FileManager.default.fileExists(atPath: sampleURL.path) else {
            throw XCTSkip("Local QuickTime RPZA real-sample proof requires \(sampleURL.path).")
        }

        let outputURL = temporaryTestURL(fileName: "rpza-actual-app-hevc.mp4")
        try? FileManager.default.removeItem(at: outputURL)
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
        let job = try await core.prepareSingleAssetHEVCJob(
            sourceURL: sampleURL,
            temporaryOutputURL: outputURL,
            savePolicy: TaptionSavePolicy(destination: .temporaryOnly, saveGate: .none)
        )
        XCTAssertEqual(job.asset.container, .mov)
        XCTAssertEqual(job.asset.videoTrack?.codec, .quickTimeVideo)
        XCTAssertEqual(job.routeSelection.route, TaptionCodecRoute(sourceCodec: .quickTimeVideo, outputCodec: .hevc))
        XCTAssertTrue(job.routeSelection.isEncodableNow)
        XCTAssertEqual(job.routeSelection.decodeBackend, .softwareVLCDecoder)

        let result = try await core.encodePreparedJob(job, progress: { _ in })
        let outputAsset = try await AVFoundationMediaInspector().inspectVideo(at: result.temporaryOutputURL)

        XCTAssertTrue(FileManager.default.fileExists(atPath: result.temporaryOutputURL.path))
        XCTAssertEqual(result.usedBackend, .softwareVLCDecoder)
        XCTAssertEqual(result.usedMode, .software)
        XCTAssertEqual(outputAsset.container, .mp4)
        XCTAssertEqual(outputAsset.videoTrack?.codec, .hevc)
        XCTAssertEqual(outputAsset.duration ?? 0, job.asset.duration ?? 0, accuracy: 0.55)
    }

    func testLocalRealY41PSampleUsesBundledFFmpegDecodeBridgeRoute() async throws {
        try requireLocalRealSampleProofs()

        let samplePath = ProcessInfo.processInfo.environment["TAPTION_Y41P_SAMPLE_PATH"]
            ?? "\(downloadedSamplesPath)/internet_supported_missing_2026-07-06/sample_videos/y41p_from_internet_image.avi"
        let sampleURL = URL(fileURLWithPath: samplePath)
        guard FileManager.default.fileExists(atPath: sampleURL.path) else {
            throw XCTSkip("Local Y41P real-sample proof requires \(sampleURL.path).")
        }

        let outputURL = temporaryTestURL(fileName: "y41p-actual-app-hevc.mp4")
        try? FileManager.default.removeItem(at: outputURL)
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
            sourceURL: sampleURL,
            temporaryOutputURL: outputURL,
            outputPolicy: TaptionVideoOutputPolicy(videoCodec: .hevc, container: .mp4),
            savePolicy: TaptionSavePolicy(destination: .temporaryOnly, saveGate: .none)
        )
        XCTAssertEqual(job.asset.container, .avi)
        XCTAssertEqual(job.asset.videoTrack?.codec, .y41p)
        XCTAssertEqual(job.asset.audioTracks.first?.codec, .pcm)
        XCTAssertEqual(job.routeSelection.route, TaptionCodecRoute(sourceCodec: .y41p, outputCodec: .hevc))
        XCTAssertEqual(job.routeSelection.support, .implemented)
        XCTAssertTrue(job.routeSelection.isEncodableNow)
        XCTAssertNotEqual(job.routeSelection.executionKind, .planned)
        XCTAssertEqual(job.routeSelection.decodeBackend, .ffmpegFamily)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outputURL.path) == false)

        XCTAssertTrue(TaptionCodecTranscodingRegistry.live.plannedDescriptors(for: job.routeSelection.route).isEmpty)
        XCTAssertTrue(
            TaptionCodecTranscodingRegistry.live.descriptors(for: job.routeSelection.route)
                .contains { $0.backend == .ffmpegFamily && $0.mode == .software }
        )
    }

    func testLocalRealAMRNBH263SampleEncodesHEVCWithAACAudio() async throws {
        try requireLocalRealSampleProofs()

        let samplePath = ProcessInfo.processInfo.environment["TAPTION_AMR_NB_SAMPLE_PATH"]
            ?? "\(downloadedSamplesPath)/internet_supported_missing_2026-07-06/sample_videos/amr_nb_h263_video.3gp"
        let sampleURL = URL(fileURLWithPath: samplePath)
        guard FileManager.default.fileExists(atPath: sampleURL.path) else {
            throw XCTSkip("Local AMR-NB real-sample proof requires \(sampleURL.path).")
        }

        let outputURL = temporaryTestURL(fileName: "amr-nb-h263-actual-app-hevc.mp4")
        try? FileManager.default.removeItem(at: outputURL)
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
        let job = try await core.prepareSingleAssetHEVCJob(
            sourceURL: sampleURL,
            temporaryOutputURL: outputURL,
            savePolicy: TaptionSavePolicy(destination: .temporaryOnly, saveGate: .none)
        )
        XCTAssertEqual(job.asset.container, .threeGP)
        XCTAssertEqual(job.asset.videoTrack?.codec, .h263)
        XCTAssertEqual(job.asset.audioTracks.first?.codec, .amr)
        XCTAssertEqual(job.routeSelection.route, TaptionCodecRoute(sourceCodec: .h263, outputCodec: .hevc))
        XCTAssertTrue(job.routeSelection.isEncodableNow)
        XCTAssertEqual(job.routeSelection.decodeBackend, .softwareVLCDecoder)
        XCTAssertEqual(job.plan.audioPlan?.route, TaptionAudioCodecRoute(sourceCodec: .amr, outputCodec: .aac))
        XCTAssertEqual(job.plan.audioPlan?.routeSelection.decodeBackend, .softwareVLCDecoder)
        XCTAssertEqual(job.plan.audioPlan?.readiness.readiness, .softwareBackendExecutable)
        XCTAssertEqual(job.plan.audioPlan?.readiness.commandBackend, .softwareVLCDecoder)
        XCTAssertTrue(job.plan.audioPlan?.isRunnableInCurrentBuild ?? false)
        XCTAssertNil(job.plan.audioPlan?.commandPlan)
        XCTAssertEqual(job.plan.audioPlan?.options.sampleRate, 48_000)
        XCTAssertEqual(job.plan.sourcePreservationRequirements?.audioSampleRate, 48_000)

        let result = try await core.encodePreparedJob(job, progress: { _ in })
        let outputAsset = try await AVFoundationMediaInspector().inspectVideo(at: result.temporaryOutputURL)

        XCTAssertTrue(FileManager.default.fileExists(atPath: result.temporaryOutputURL.path))
        XCTAssertEqual(result.usedBackend, .softwareVLCDecoder)
        XCTAssertEqual(result.usedMode, .software)
        XCTAssertEqual(outputAsset.container, .mp4)
        XCTAssertEqual(outputAsset.videoTrack?.codec, .hevc)
        XCTAssertEqual(outputAsset.audioTracks.first?.codec, .aac)
        XCTAssertEqual(outputAsset.audioTracks.first?.sampleRate ?? 0, 48_000, accuracy: 1)
        XCTAssertFalse(outputAsset.audioTracks.isEmpty)
    }

    func testLocalRealAMRWBH263SampleEncodesHEVCWithAACAudio() async throws {
        try requireLocalRealSampleProofs()

        let samplePath = ProcessInfo.processInfo.environment["TAPTION_AMR_WB_SAMPLE_PATH"]
            ?? "\(downloadedSamplesPath)/internet_supported_missing_2026-07-07/sample_videos/amr_wb_h263_video.3gp"
        let sampleURL = URL(fileURLWithPath: samplePath)
        guard FileManager.default.fileExists(atPath: sampleURL.path) else {
            throw XCTSkip("Local AMR-WB real-sample proof requires \(sampleURL.path).")
        }

        let outputURL = temporaryTestURL(fileName: "amr-wb-h263-current-app-block.mp4")
        try? FileManager.default.removeItem(at: outputURL)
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
        let job = try await core.prepareSingleAssetHEVCJob(
            sourceURL: sampleURL,
            temporaryOutputURL: outputURL,
            savePolicy: TaptionSavePolicy(destination: .temporaryOnly, saveGate: .none)
        )
        let sourceAudioCodec = try XCTUnwrap(job.asset.audioTracks.first?.codec)

        XCTAssertEqual(job.asset.container, .threeGP)
        XCTAssertEqual(job.asset.videoTrack?.codec, .h263)
        XCTAssertEqual(sourceAudioCodec, .amr)
        XCTAssertEqual(job.asset.audioTracks.first?.sampleRate ?? 0, 16_000, accuracy: 1)
        XCTAssertEqual(job.asset.audioTracks.first?.channelCount, 1)
        XCTAssertEqual(job.routeSelection.route, TaptionCodecRoute(sourceCodec: .h263, outputCodec: .hevc))
        XCTAssertTrue(job.routeSelection.isEncodableNow)
        XCTAssertEqual(job.routeSelection.decodeBackend, .softwareVLCDecoder)
        XCTAssertEqual(job.plan.audioPlan?.route, TaptionAudioCodecRoute(sourceCodec: .amr, outputCodec: .aac))
        XCTAssertEqual(job.plan.audioPlan?.routeSelection.decodeBackend, .softwareVLCDecoder)
        XCTAssertEqual(job.plan.audioPlan?.readiness.readiness, .softwareBackendExecutable)
        XCTAssertEqual(job.plan.audioPlan?.readiness.commandBackend, .softwareVLCDecoder)
        XCTAssertTrue(job.plan.audioPlan?.isRunnableInCurrentBuild ?? false)
        XCTAssertNil(job.plan.audioPlan?.commandPlan)
        XCTAssertEqual(job.plan.audioPlan?.options.sampleRate, 48_000)
        XCTAssertEqual(job.plan.audioPlan?.options.channelCount, 1)
        XCTAssertEqual(job.plan.sourcePreservationRequirements?.audioSampleRate, 48_000)
        XCTAssertEqual(job.plan.sourcePreservationRequirements?.audioChannelCount, 1)

        let result = try await core.encodePreparedJob(job, progress: { _ in })
        let outputAsset = try await AVFoundationMediaInspector().inspectVideo(at: result.temporaryOutputURL)

        XCTAssertTrue(FileManager.default.fileExists(atPath: result.temporaryOutputURL.path))
        XCTAssertEqual(result.usedBackend, .softwareVLCDecoder)
        XCTAssertEqual(result.usedMode, .software)
        XCTAssertEqual(outputAsset.container, .mp4)
        XCTAssertEqual(outputAsset.videoTrack?.codec, .hevc)
        XCTAssertEqual(outputAsset.audioTracks.first?.codec, .aac)
        XCTAssertEqual(outputAsset.audioTracks.first?.sampleRate ?? 0, 48_000, accuracy: 1)
        XCTAssertEqual(outputAsset.audioTracks.first?.channelCount, 1)
        XCTAssertFalse(outputAsset.audioTracks.isEmpty)
    }

    func testLocalRealXHEAACSampleEncodesHEVCWithNativeAACAudio() async throws {
        let bundledSamplePath = Bundle(for: type(of: self))
            .url(forResource: "xhe-aac-hevc-video", withExtension: "mp4")?
            .path
        let samplePath = ProcessInfo.processInfo.environment["TAPTION_XHE_AAC_SAMPLE_PATH"]
            ?? bundledSamplePath
            ?? "\(downloadedSamplesPath)/internet_supported_missing_2026-07-06/sample_videos/xhe_aac_hevc_video.mp4"
        let sampleURL = URL(fileURLWithPath: samplePath)
        guard FileManager.default.fileExists(atPath: sampleURL.path) else {
            throw XCTSkip("Local xHE-AAC real-sample proof requires \(sampleURL.path).")
        }

        let core = TaptionVideoCore(
            services: TaptionVideoCoreServices(
                inspector: AVFoundationMediaInspector(),
                encoder: AVFoundationHEVCEncoderService(),
                storageChecker: FakeStorageChecker(),
                pendingSaveStore: FakePendingSaveStore(),
                saveGateAuthorizer: FakeAdGate()
            )
        )

        for container in [TaptionVideoContainer.mp4, .mov] {
            let outputURL = temporaryTestURL(
                fileName: "xhe-aac-hevc-actual-app-hevc.\(container.defaultFileExtension)"
            )
            try? FileManager.default.removeItem(at: outputURL)
            defer { try? FileManager.default.removeItem(at: outputURL) }

            let job = try await core.prepareSingleAssetJob(
                sourceURL: sampleURL,
                temporaryOutputURL: outputURL,
                outputPolicy: TaptionVideoOutputPolicy(
                    videoCodec: .hevc,
                    audioCodec: .aac,
                    container: container
                ),
                savePolicy: TaptionSavePolicy(destination: .temporaryOnly, saveGate: .none)
            )
            XCTAssertEqual(job.asset.container, .mp4, container.rawValue)
            XCTAssertEqual(job.asset.videoTrack?.codec, .hevc, container.rawValue)
            XCTAssertEqual(job.asset.audioTracks.first?.codec, .xheAAC, container.rawValue)
            XCTAssertEqual(job.asset.audioTracks.first?.sampleRate ?? 0, 48_000, accuracy: 1)
            XCTAssertEqual(job.asset.audioTracks.first?.channelCount, 2, container.rawValue)
            XCTAssertEqual(
                job.routeSelection.route,
                TaptionCodecRoute(sourceCodec: .hevc, outputCodec: .hevc),
                container.rawValue
            )
            XCTAssertTrue(job.routeSelection.isEncodableNow, container.rawValue)
            XCTAssertEqual(
                job.plan.audioPlan?.route,
                TaptionAudioCodecRoute(sourceCodec: .xheAAC, outputCodec: .aac),
                container.rawValue
            )
            XCTAssertEqual(job.plan.audioPlan?.routeSelection.support, .nativeTranscode, container.rawValue)
            XCTAssertEqual(
                job.plan.audioPlan?.readiness.readiness,
                .nativeTranscodeInCurrentBuild,
                container.rawValue
            )
            XCTAssertTrue(job.plan.audioPlan?.isRunnableInCurrentBuild ?? false, container.rawValue)
            XCTAssertNil(job.plan.audioPlan?.commandPlan, container.rawValue)
            XCTAssertEqual(job.plan.audioPlan?.options.sampleRate, 44_100, container.rawValue)
            XCTAssertEqual(
                job.plan.sourcePreservationRequirements?.audioSampleRate,
                44_100,
                container.rawValue
            )

            let result = try await core.encodePreparedJob(job, progress: { _ in })
            let outputAsset = try await AVFoundationMediaInspector().inspectVideo(
                at: result.temporaryOutputURL
            )

            XCTAssertTrue(FileManager.default.fileExists(atPath: result.temporaryOutputURL.path))
            XCTAssertEqual(result.usedBackend, .appleVideoToolbox, container.rawValue)
            XCTAssertEqual(result.usedMode, .hardware, container.rawValue)
            XCTAssertEqual(outputAsset.container, container, container.rawValue)
            XCTAssertEqual(outputAsset.videoTrack?.codec, .hevc, container.rawValue)
            XCTAssertEqual(outputAsset.audioTracks.first?.codec, .aac, container.rawValue)
            XCTAssertEqual(outputAsset.audioTracks.first?.sampleRate ?? 0, 44_100, accuracy: 1)
            XCTAssertEqual(outputAsset.audioTracks.first?.channelCount, 2, container.rawValue)
            try await assertDecodedAudioSignalPresent(
                at: result.temporaryOutputURL,
                minimumPeakAmplitude: 1
            )
        }
    }

    func testEncodePreparedJobCreatesPendingSaveStateWithoutSaveAdWhenSaveGateIsNone() async throws {
        let outputURL = temporaryTestURL(fileName: "encoded.mp4")
        let core = TaptionVideoCore(
            services: TaptionVideoCoreServices(
                inspector: FakeMediaInspector(),
                encoder: FakeEncoderService(),
                storageChecker: FakeStorageChecker(),
                pendingSaveStore: FakePendingSaveStore(),
                saveGateAuthorizer: FakeAdGate()
            )
        )
        let job = try await core.prepareSingleAssetHEVCJob(
            sourceURL: URL(fileURLWithPath: "/tmp/input.mp4"),
            temporaryOutputURL: outputURL,
            savePolicy: TaptionSavePolicy(destination: .sourceFolder, saveGate: .none)
        )

        let result = try await core.encodePreparedJob(job, progress: { _ in })

        XCTAssertEqual(result.pendingSaveState?.temporaryOutputURL, outputURL)
        XCTAssertEqual(result.pendingSaveState?.saveDestination, .sourceFolder)
        XCTAssertEqual(result.pendingSaveState?.requiresRewardedAd, false)
    }

    func testCallerManagedBackgroundTaskStaysActiveUntilExplicitCompletion() async throws {
        let outputURL = temporaryTestURL(fileName: "caller-managed-background.mp4")
        defer { try? FileManager.default.removeItem(at: outputURL) }
        let backgroundCoordinator = RecordingBackgroundEncodingCoordinator()
        let core = TaptionVideoCore(
            services: TaptionVideoCoreServices(
                inspector: FakeMediaInspector(),
                encoder: ImmediateEncoderService(outputData: Data("encoded".utf8)),
                storageChecker: FakeStorageChecker(),
                pendingSaveStore: FakePendingSaveStore(),
                saveGateAuthorizer: FakeAdGate(),
                backgroundCoordinator: backgroundCoordinator
            )
        )
        let job = try await core.prepareSingleAssetHEVCJob(
            sourceURL: URL(fileURLWithPath: "/tmp/input.mp4"),
            temporaryOutputURL: outputURL,
            savePolicy: TaptionSavePolicy(destination: .temporaryOnly, saveGate: .none)
        )

        let result = try await core.encodePreparedJob(
            job,
            backgroundTaskCompletionPolicy: .callerManaged,
            progress: { _ in }
        )
        let beganBeforeCompletion = await backgroundCoordinator.recordedBeginPlanIDs()
        let endedBeforeCompletion = await backgroundCoordinator.recordedEndPlanIDs()

        XCTAssertEqual(beganBeforeCompletion, [result.planID])
        XCTAssertTrue(endedBeforeCompletion.isEmpty)

        await core.completeBackgroundEncoding(planID: result.planID)

        let endedAfterCompletion = await backgroundCoordinator.recordedEndPlanIDs()
        XCTAssertEqual(endedAfterCompletion, [result.planID])
    }

    func testAudioCodecRoutesCoverEveryPlannedSourceToAAC() {
        for sourceCodec in TaptionAudioCodecRoutePlanner.universalAudioCodecs {
            let selection = TaptionAudioCodecRoutePlanner.selectRoute(
                sourceCodec: sourceCodec,
                outputCodec: .aac,
                outputContainer: .mp4
            )

            XCTAssertNotEqual(selection.support, .unsupported, sourceCodec.rawValue)
            XCTAssertTrue(selection.isSupportedNow, sourceCodec.rawValue)
        }
    }

    func testUniversalAudioCodecMatrixCoversEverySourceAndOutputPair() {
        let expectedRouteCount = TaptionAudioCodecRoutePlanner.universalAudioCodecs.count
            * TaptionAudioCodecRoutePlanner.universalAudioCodecs.count

        XCTAssertEqual(TaptionAudioCodecRoutePlanner.plannedUniversalRoutes.count, expectedRouteCount)

        for sourceCodec in TaptionAudioCodecRoutePlanner.universalAudioCodecs {
            for outputCodec in TaptionAudioCodecRoutePlanner.universalAudioCodecs {
                let selection = TaptionAudioCodecRoutePlanner.selectRoute(
                    sourceCodec: sourceCodec,
                    outputCodec: outputCodec,
                    outputContainer: .mp4
                )
                XCTAssertNotEqual(
                    selection.support,
                    .unsupported,
                    "\(sourceCodec.rawValue) -> \(outputCodec.rawValue)"
                )
            }
        }
    }

    func testUniversalAudioSoftwareAlgorithmCatalogCoversEveryPlannedRoute() {
        let descriptors = SW_UniversalAudioCodecTranscodeAlgorithm.plannedDescriptors
        let descriptorRoutes = Set(descriptors.map(\.route))

        XCTAssertEqual(descriptorRoutes, TaptionAudioCodecRoutePlanner.plannedUniversalRoutes)
        XCTAssertTrue(descriptors.allSatisfy { $0.mode == .software })
        XCTAssertTrue(descriptors.allSatisfy { $0.backend == .ffmpegFamily })
    }

    func testAudioDescriptorRegistrySeparatesHardwareSoftwareAndBlockedRoutes() {
        let registry = TaptionAudioCodecDescriptorRegistry.live
        let copyRoute = TaptionAudioCodecRoute(sourceCodec: .aac, outputCodec: .aac)
        let nativeRoute = TaptionAudioCodecRoute(sourceCodec: .mp3, outputCodec: .aac)
        let softwareRoute = TaptionAudioCodecRoute(sourceCodec: .opus, outputCodec: .flac)
        let blockedRoute = TaptionAudioCodecRoute(sourceCodec: .aac, outputCodec: .xheAAC)

        XCTAssertTrue(registry.hardwareDescriptors.allSatisfy { $0.mode == .hardware })
        XCTAssertTrue(registry.hardwareDescriptors.allSatisfy { $0.backend == .appleAVAssetExport })
        XCTAssertTrue(registry.softwareDescriptors.allSatisfy { $0.mode == .software })
        XCTAssertTrue(registry.softwareDescriptors.allSatisfy { $0.backend == .ffmpegFamily })

        let copyDescriptor = registry.preferredDescriptor(for: copyRoute)
        XCTAssertEqual(copyDescriptor?.mode, .hardware)
        XCTAssertEqual(copyDescriptor?.backend, .appleAVAssetExport)
        XCTAssertEqual(copyDescriptor?.displayName, "AAC Copy")

        let nativeDescriptor = registry.preferredDescriptor(for: nativeRoute)
        XCTAssertEqual(nativeDescriptor?.mode, .hardware)
        XCTAssertEqual(nativeDescriptor?.backend, .appleAVAssetExport)
        XCTAssertTrue(nativeDescriptor?.displayName.contains("Apple Native") == true)

        let softwareDescriptor = registry.preferredDescriptor(for: softwareRoute)
        XCTAssertEqual(softwareDescriptor?.mode, .software)
        XCTAssertEqual(softwareDescriptor?.backend, .ffmpegFamily)

        XCTAssertNil(registry.preferredDescriptor(for: blockedRoute))
        XCTAssertTrue(registry.descriptors(for: copyRoute).contains { $0.mode == .hardware })
        XCTAssertTrue(registry.descriptors(for: copyRoute).contains { $0.mode == .software })
    }

    func testLoadedAudioPathInfoSummarizesFileCardAudioRoutes() {
        let noAudio = LoadedAudioPathInfo.make(
            firstAudioTrack: nil,
            trackCount: 0,
            outputContainer: .mp4
        )
        let copy = LoadedAudioPathInfo.make(
            firstAudioTrack: TaptionAudioTrackInfo(codec: .aac),
            trackCount: 1,
            outputContainer: .mp4
        )
        let native = LoadedAudioPathInfo.make(
            firstAudioTrack: TaptionAudioTrackInfo(codec: .xheAAC),
            trackCount: 1,
            outputContainer: .mp4
        )
        let software = LoadedAudioPathInfo.make(
            firstAudioTrack: TaptionAudioTrackInfo(codec: .opus),
            trackCount: 2,
            outputContainer: .mp4
        )
        let selectedSoftware = LoadedAudioPathInfo.make(
            firstAudioTrack: TaptionAudioTrackInfo(codec: .opus),
            trackCount: 1,
            outputCodec: .flac,
            outputContainer: .mp4
        )
        let unsupported = LoadedAudioPathInfo.make(
            firstAudioTrack: TaptionAudioTrackInfo(codec: .unknown),
            trackCount: 1,
            outputContainer: .mp4
        )

        XCTAssertEqual(noAudio.title, "No Audio")
        XCTAssertEqual(noAudio.outputSummary, "None")

        XCTAssertEqual(copy.title, "Audio Copy")
        XCTAssertEqual(copy.outputSummary, "AAC")
        XCTAssertTrue(copy.detail.contains("AAC to AAC"))

        XCTAssertEqual(native.title, "Audio HW")
        XCTAssertEqual(native.outputSummary, "AAC")
        XCTAssertTrue(native.detail.contains("xHE-AAC to AAC"))

        XCTAssertEqual(software.title, "Audio SW")
        XCTAssertEqual(software.outputSummary, "AAC")
        XCTAssertTrue(software.detail.contains("Opus to AAC"))
        XCTAssertTrue(software.detail.contains("first of 2 audio tracks"))

        XCTAssertEqual(selectedSoftware.title, "Audio SW")
        XCTAssertEqual(selectedSoftware.outputSummary, "FLAC")
        XCTAssertTrue(selectedSoftware.detail.contains("Opus to FLAC"))

        XCTAssertEqual(unsupported.title, "Audio Unsupported")
        XCTAssertEqual(unsupported.outputSummary, "AAC")
    }

    func testLoadedVideoPathInfoSummarizesCurrentAndBlockedRoutes() {
        let implemented = LoadedVideoPathInfo.make(
            sourceCodec: .av1,
            routeSelection: selectRoute(
                sourceCodec: .av1,
                outputCodec: .hevc,
                profile: .softwareOnly
            ),
            outputSelection: TaptionOutputSelection(videoCodec: .hevc, container: .mp4)
        )
        let bundledBridge = LoadedVideoPathInfo.make(
            sourceCodec: .vc1,
            routeSelection: selectRoute(
                sourceCodec: .vc1,
                outputCodec: .hevc,
                profile: .softwareOnly
            ),
            outputSelection: TaptionOutputSelection(videoCodec: .hevc, container: .mp4)
        )
        let unsupported = LoadedVideoPathInfo.make(
            sourceCodec: .h264,
            routeSelection: selectRoute(
                sourceCodec: .h264,
                outputCodec: .proResRaw,
                profile: .h264HEVCHardware
            ),
            outputSelection: TaptionOutputSelection(videoCodec: .proResRaw, container: .mkv)
        )

        XCTAssertEqual(implemented.title, "Path SW")
        XCTAssertEqual(implemented.outputSummary, "H.265 / HEVC")
        XCTAssertTrue(implemented.isRouteEncodable, "\(implemented)")
        XCTAssertTrue(implemented.detail.contains("software fallback"), implemented.detail)

        XCTAssertEqual(bundledBridge.title, "Path SW")
        XCTAssertEqual(bundledBridge.outputSummary, "H.265 / HEVC")
        XCTAssertTrue(bundledBridge.isRouteEncodable)
        XCTAssertTrue(bundledBridge.detail.contains("software fallback"))

        XCTAssertEqual(unsupported.title, "Path Unsupported")
        XCTAssertEqual(unsupported.outputSummary, "Apple ProRes RAW")
        XCTAssertFalse(unsupported.isRouteEncodable)
        XCTAssertTrue(unsupported.detail.contains("Apple ProRes RAW / MKV output is not in the current codec roadmap"))
    }

    func testLoadedVideoPathInfoMarksProResRawAppleNativeRouteReady() {
        let readyRoute = selectRoute(
            sourceCodec: .proResRaw,
            outputCodec: .hevc,
            profile: appleProfile("apple_a19pro_av1_decode_prores_raw")
        )
        let ready = LoadedVideoPathInfo.make(
            sourceCodec: .proResRaw,
            routeSelection: readyRoute,
            outputSelection: TaptionOutputSelection(videoCodec: .hevc, container: .mp4)
        )

        XCTAssertEqual(ready.title, "Path HW/SW")
        XCTAssertEqual(ready.outputSummary, "H.265 / HEVC")
        XCTAssertTrue(ready.isRouteEncodable)
        XCTAssertEqual(readyRoute.decodeBackend, .appleAVAssetExport)
        XCTAssertEqual(readyRoute.encodeBackend, .appleVideoToolbox)
        XCTAssertTrue(
            ready.detail.contains("Apple ProRes RAW to H.265 / HEVC"),
            ready.detail
        )
        XCTAssertTrue(ready.detail.contains("Hardware decode is available"))
        XCTAssertTrue(ready.detail.contains("hardware encoder"))
    }

    func testLoadedVideoPathInfoMarksAppleNativeHEVCHardwareRoutesReady() {
        for sourceCodec in TaptionCodecRegistry.appleNativeHEVCHardwareSourceCodecs {
            let routeSelection = selectRoute(
                sourceCodec: sourceCodec,
                outputCodec: .hevc,
                profile: appleProfile("apple_ipad_m3_m4_av1_prores")
            )
            let info = LoadedVideoPathInfo.make(
                sourceCodec: sourceCodec,
                routeSelection: routeSelection,
                outputSelection: TaptionOutputSelection(videoCodec: .hevc, container: .mp4)
            )

            XCTAssertEqual(routeSelection.support, .implemented, sourceCodec.rawValue)
            XCTAssertEqual(routeSelection.executionKind, .hardware, sourceCodec.rawValue)
            XCTAssertTrue(routeSelection.isEncodableNow, sourceCodec.rawValue)
            XCTAssertEqual(info.title, "Path HW", sourceCodec.rawValue)
            XCTAssertEqual(info.outputSummary, "H.265 / HEVC", sourceCodec.rawValue)
            XCTAssertTrue(info.isRouteEncodable, "\(sourceCodec.rawValue) should be ready in the home queue card.")
        }
    }

    func testLoadedVideoPathInfoKeepsAppleNativeHEVCRouteDisabledWithoutRequiredHardware() {
        let routeSelection = selectRoute(
            sourceCodec: .proRes,
            outputCodec: .hevc,
            profile: .h264HEVCHardware
        )
        let info = LoadedVideoPathInfo.make(
            sourceCodec: .proRes,
            routeSelection: routeSelection,
            outputSelection: TaptionOutputSelection(videoCodec: .hevc, container: .mp4)
        )

        XCTAssertEqual(routeSelection.support, .planned)
        XCTAssertEqual(routeSelection.executionKind, .planned)
        XCTAssertFalse(routeSelection.isEncodableNow)
        XCTAssertEqual(info.title, "Path Planned")
        XCTAssertFalse(info.isRouteEncodable)
        XCTAssertTrue(info.detail.contains("planned"), info.detail)
    }

    func testLoadedVideoInfoReadinessStatusTextDistinguishesPlannedStates() {
        var info = LoadedVideoInfo(
            fileName: "sample.mp4",
            inputSummary: "H.264 / MP4",
            resolution: "1920x1080",
            frameRate: "30 fps",
            duration: "00:01",
            audio: "AAC",
            fileSize: "1 MB",
            inputSupportTitle: "Input Supported",
            inputSupportDetail: "The current launch build can inspect this input and encode it to H.265 MP4 or MOV.",
            isInputSupportedNow: true,
            codecPathTitle: "Path SW Plan Ready",
            codecPathDetail: "Command plan only.",
            outputSummary: "H.265 / MP4",
            outputName: "sample_taption.mp4",
            isRouteEncodable: false
        )

        XCTAssertEqual(info.readinessStatusText, "Not supported yet")
        XCTAssertEqual(info.readinessDetailText, "Not supported yet. Command plan only.")

        info.codecPathTitle = "Path SW Blocked"
        XCTAssertEqual(info.readinessStatusText, "Not supported yet")

        info.codecPathTitle = "Path Unsupported"
        XCTAssertEqual(info.readinessStatusText, "Not supported yet")

        info.isInputSupportedNow = false
        info.inputSupportDetail = "Unknown input codec is not supported in the current launch build."
        XCTAssertEqual(
            info.readinessDetailText,
            "Not supported yet. Unknown input codec is not supported in the current launch build."
        )

        info.isRouteEncodable = true
        XCTAssertEqual(info.readinessStatusText, "Ready")
        XCTAssertEqual(info.readinessDetailText, "Ready to encode.")
    }

    func testUniversalAudioTranscodeRequestDefaultsPreserveSourceQuality() {
        let request = TaptionAudioCodecTranscodeRequest(
            sourceURL: URL(fileURLWithPath: "/tmp/input.mkv"),
            outputURL: URL(fileURLWithPath: "/tmp/output.mp4"),
            route: TaptionAudioCodecRoute(sourceCodec: .opus, outputCodec: .flac),
            options: .preservingSource(outputCodec: .flac, outputContainer: .mp4)
        )

        XCTAssertEqual(request.options.outputCodec, .flac)
        XCTAssertEqual(request.options.outputContainer, .mp4)
        XCTAssertTrue(request.options.preserveSourceQuality)
        XCTAssertTrue(request.options.preserveSampleRate)
        XCTAssertTrue(request.options.preserveChannelLayout)
        XCTAssertNil(request.options.targetBitrate)
        XCTAssertNil(request.options.sampleRate)
        XCTAssertNil(request.options.channelCount)
    }

    func testSourcePreservingAudioOptionsResolverFillsTrackDefaults() {
        let sourceTrack = TaptionAudioTrackInfo(
            codec: .opus,
            channelCount: 6,
            sampleRate: 48_000,
            estimatedBitrate: 512_000
        )
        let options = TaptionSourcePreservingAudioOptionsResolver.resolvedOptions(
            for: sourceTrack,
            requestedOptions: .preservingSource(outputCodec: .aac, outputContainer: .mp4)
        )

        XCTAssertEqual(options.sampleRate, 48_000)
        XCTAssertEqual(options.channelCount, 6)
        XCTAssertEqual(options.targetBitrate, 512_000)
    }

    func testSourcePreservingAudioOptionsResolverRaisesAMRSampleRateForCurrentAppleWriters() {
        let sourceTrack = TaptionAudioTrackInfo(
            codec: .amr,
            channelCount: 1,
            sampleRate: 8_000,
            estimatedBitrate: 12_200
        )
        let cases: [(TaptionAudioCodec, TaptionVideoContainer)] = [
            (.aac, .mp4),
            (.pcm, .mov),
            (.alac, .mov)
        ]

        for (outputCodec, outputContainer) in cases {
            let options = TaptionSourcePreservingAudioOptionsResolver.resolvedOptions(
                for: sourceTrack,
                requestedOptions: .preservingSource(outputCodec: outputCodec, outputContainer: outputContainer)
            )

            XCTAssertEqual(options.sampleRate, 48_000, outputCodec.displayName)
            XCTAssertEqual(options.channelCount, 1, outputCodec.displayName)
            XCTAssertEqual(options.targetBitrate, 12_200, outputCodec.displayName)
        }
    }

    func testSourcePreservingAudioOptionsResolverUsesAppleXHEAACWriterRateForAAC() {
        let sourceTrack = TaptionAudioTrackInfo(
            codec: .xheAAC,
            channelCount: 2,
            sampleRate: 48_000,
            estimatedBitrate: 24_000
        )
        let options = TaptionSourcePreservingAudioOptionsResolver.resolvedOptions(
            for: sourceTrack,
            requestedOptions: .preservingSource(outputCodec: .aac, outputContainer: .mp4)
        )

        XCTAssertEqual(options.sampleRate, 44_100)
        XCTAssertEqual(options.channelCount, 2)
        XCTAssertEqual(options.targetBitrate, 24_000)
    }

    func testSourcePreservingAudioOptionsResolverKeepsExplicitOverrides() {
        let sourceTrack = TaptionAudioTrackInfo(
            codec: .opus,
            channelCount: 6,
            sampleRate: 48_000,
            estimatedBitrate: 512_000
        )
        let explicitOptions = TaptionAudioCodecTranscodeOptions(
            outputCodec: .aac,
            outputContainer: .mp4,
            preserveSourceQuality: true,
            preserveSampleRate: true,
            preserveChannelLayout: true,
            targetBitrate: 192_000,
            sampleRate: 44_100,
            channelCount: 2
        )
        let options = TaptionSourcePreservingAudioOptionsResolver.resolvedOptions(
            for: sourceTrack,
            requestedOptions: explicitOptions
        )

        XCTAssertEqual(options, explicitOptions)
    }

    func testAudioFormatDescriptionParserExtractsCodecSampleRateAndChannels() throws {
        let description = try makeAudioDescription(
            formatID: kAudioFormatMPEG4AAC,
            sampleRate: 48_000,
            channelCount: 6,
            framesPerPacket: 1024
        )

        let info = TaptionAudioFormatDescriptionParser.trackInfo(
            from: [description],
            estimatedBitrate: 512_000
        )

        XCTAssertEqual(info.codec, .aac)
        XCTAssertEqual(info.sampleRate, 48_000)
        XCTAssertEqual(info.channelCount, 6)
        XCTAssertEqual(info.estimatedBitrate, 512_000)
    }

    func testAudioFormatDescriptionParserTreatsHEAACv2AndELDAsAAC() throws {
        for formatID in [kAudioFormatMPEG4AAC_HE_V2, kAudioFormatMPEG4AAC_ELD,
                         kAudioFormatMPEG4AAC_ELD_SBR, kAudioFormatMPEG4AAC_ELD_V2] {
            let description = try makeAudioDescription(
                formatID: formatID,
                sampleRate: 48_000,
                channelCount: 2,
                framesPerPacket: 1024
            )
            let info = TaptionAudioFormatDescriptionParser.trackInfo(from: [description], estimatedBitrate: nil)
            XCTAssertEqual(info.codec, .aac, "format \(formatID)")
        }
    }

    func testAudioFormatDescriptionParserRecognizesUSACAsXHEAAC() throws {
        let description = try makeAudioDescription(
            formatID: kAudioFormatMPEGD_USAC,
            sampleRate: 48_000,
            channelCount: 2,
            framesPerPacket: 2048
        )

        let info = TaptionAudioFormatDescriptionParser.trackInfo(
            from: [description],
            estimatedBitrate: 24_000
        )

        XCTAssertEqual(info.codec, .xheAAC)
        XCTAssertEqual(info.sampleRate, 48_000)
        XCTAssertEqual(info.channelCount, 2)
        XCTAssertEqual(info.estimatedBitrate, 24_000)
    }

    func testSoftwareVideoPathDecodesCommonAVIAudioToAAC() {
        // A codec missing here gets no audio input, and the conversion fails output verification.
        for codec in [TaptionAudioCodec.pcm, .aLaw, .muLaw, .mp2, .mp3, .ac3, .flac] {
            XCTAssertEqual(
                SW_AudioCodecSupportCatalog.currentBuildBundledDecodeBackend(
                    for: codec,
                    outputCodec: .aac,
                    outputContainer: .mp4
                ),
                .softwareVLCDecoder,
                codec.rawValue
            )
        }
    }

    func testAVIWithoutReadableAudioIsProbedAgain() {
        // AVFoundation leaves compressed audio out of an AVI; without a second look the output has no sound.
        XCTAssertTrue(AVFoundationMediaInspector.shouldFallbackForMissingAudio(container: .avi))
    }

    func testAVIWhoseAudioWasNotReadCannotBeKeptAsSilent() throws {
        func chunk(_ id: String, _ body: Data) -> Data {
            var size = UInt32(body.count).littleEndian
            return Data(id.utf8) + Data(bytes: &size, count: 4) + body
        }
        func aviFile(streamTypes: [String]) throws -> URL {
            let streams = streamTypes.reduce(into: Data()) { data, type in
                let header = chunk("strh", Data(type.utf8) + Data(count: 52))
                data += chunk("LIST", Data("strl".utf8) + header)
            }
            let headerList = chunk("LIST", Data("hdrl".utf8) + streams)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).avi")
            try chunk("RIFF", Data("AVI ".utf8) + headerList).write(to: url)
            return url
        }
        func asset(_ url: URL, audioTracks: [TaptionAudioTrackInfo] = []) -> TaptionVideoAsset {
            TaptionVideoAsset(
                displayName: url.lastPathComponent,
                location: TaptionVideoAssetLocation(kind: .file, url: url),
                container: .avi,
                duration: 1,
                videoTrack: nil,
                audioTracks: audioTracks
            )
        }
        let withSound = try aviFile(streamTypes: ["vids", "auds"])
        let silent = try aviFile(streamTypes: ["vids"])
        let damaged = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).avi")
        try Data("not an AVI".utf8).write(to: damaged)
        defer { [withSound, silent, damaged].forEach { try? FileManager.default.removeItem(at: $0) } }

        XCTAssertTrue(AVFoundationMediaInspector.wouldLoseAudio(of: asset(withSound), sourceURL: withSound))
        XCTAssertFalse(AVFoundationMediaInspector.wouldLoseAudio(of: asset(silent), sourceURL: silent))
        XCTAssertTrue(AVFoundationMediaInspector.wouldLoseAudio(of: asset(damaged), sourceURL: damaged))
        let readTrack = TaptionAudioTrackInfo(codec: .pcm, channelCount: 2, sampleRate: 48_000)
        XCTAssertFalse(
            AVFoundationMediaInspector.wouldLoseAudio(
                of: asset(withSound, audioTracks: [readTrack]),
                sourceURL: withSound
            )
        )
    }

    func testSoftwareParserAudioCodesAreRecognized() {
        // The values libvlc reported for generated AVI and MKV files.
        let inspector = SW_VLCMediaInspector()
        let expected: [(Int, TaptionAudioCodec)] = [
            (0x2032_3561, .ac3),
            (0x6167_706D, .mp3),
            (0x2073_7464, .dts),
            (0x7761_6C6D, .muLaw),
            (0x0200_736D, .adpcm),
            (0x1100_736D, .adpcm)
        ]
        for (code, codec) in expected {
            XCTAssertEqual(inspector.audioCodec(from: code), codec, String(code, radix: 16))
        }
    }

    func testAFailedMediaParseIsTriedOnceMore() async throws {
        var attempts = 0
        let value = try await SW_VLCMediaInspector.retryingFailedParse(fileName: "clip.avi") {
            attempts += 1
            if attempts == 1 { throw VLCError.parseFailed(reason: "status: 3") }
            return "parsed"
        }
        XCTAssertEqual(value, "parsed")
        XCTAssertEqual(attempts, 2)
    }

    func testAMediaParseThatKeepsFailingStopsAfterTheSecondTry() async {
        var attempts = 0
        do {
            _ = try await SW_VLCMediaInspector.retryingFailedParse(fileName: "clip.avi") { () -> String in
                attempts += 1
                throw VLCError.parseFailed(reason: "status: 3")
            }
            XCTFail("The failure has to reach the caller")
        } catch {
            XCTAssertEqual(error as? VLCError, .parseFailed(reason: "status: 3"))
        }
        XCTAssertEqual(attempts, 2)
    }

    func testATimedOutMediaParseIsNotTriedAgain() async {
        var attempts = 0
        do {
            _ = try await SW_VLCMediaInspector.retryingFailedParse(fileName: "clip.avi") { () -> String in
                attempts += 1
                throw VLCError.parseTimeout
            }
            XCTFail("The timeout has to reach the caller")
        } catch {
            XCTAssertEqual(error as? VLCError, .parseTimeout)
        }
        XCTAssertEqual(attempts, 1)
    }

    func testACancelledImportDoesNotEndWithTheFallbackAsset() async {
        // A raw .h261 file has a fallback asset, which is what a failed parse otherwise returns.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cancelled-\(UUID().uuidString).h261")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await SW_VLCMediaInspector().inspectVideo(at: url)
        }
        do {
            _ = try await task.value
            XCTFail("A cancelled import must not produce an asset")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    func testAVideoThatEndsBeforeItsSourceIsCutShort() {
        // 470 of 600 frames of a 60 fps source and 98 of 300 at 30 fps, both measured on an iPhone 11 Pro.
        XCTAssertTrue(SW_FrameTiming.isVideoCutShort(writtenSeconds: 470.0 / 60, sourceSeconds: 10))
        XCTAssertTrue(SW_FrameTiming.isVideoCutShort(writtenSeconds: 98.0 / 30, sourceSeconds: 10))
        XCTAssertFalse(SW_FrameTiming.isVideoCutShort(writtenSeconds: 299.0 / 30, sourceSeconds: 10))
        // Short clips keep half a second of room, long ones five percent.
        XCTAssertFalse(SW_FrameTiming.isVideoCutShort(writtenSeconds: 2.5, sourceSeconds: 3))
        XCTAssertTrue(SW_FrameTiming.isVideoCutShort(writtenSeconds: 2.4, sourceSeconds: 3))
        XCTAssertFalse(SW_FrameTiming.isVideoCutShort(writtenSeconds: 571, sourceSeconds: 600))
        XCTAssertTrue(SW_FrameTiming.isVideoCutShort(writtenSeconds: 569, sourceSeconds: 600))
        XCTAssertFalse(SW_FrameTiming.isVideoCutShort(writtenSeconds: 0, sourceSeconds: 0))
    }

    func testSoundLongerThanThePictureDoesNotMakeTheVideoLookCutShort() {
        func seconds(container: Double = 14, track: Double?, audio: Bool = true, lastPicture: Double = 10) -> Double {
            SW_FrameTiming.sourceVideoSeconds(
                containerSeconds: container,
                videoTrackSeconds: track,
                sourceHasAudio: audio,
                latestNewPictureEndSeconds: lastPicture
            )
        }
        XCTAssertEqual(seconds(track: 10), 10)
        XCTAssertEqual(seconds(container: 10, track: 12), 10)
        // No readable video track: sound may outlast the picture, so the last new picture is the evidence.
        XCTAssertEqual(seconds(track: nil), 10)
        XCTAssertEqual(seconds(track: .nan), 10)
        XCTAssertEqual(seconds(container: 10, track: nil, lastPicture: 10.04), 10)
        // Without sound the container is as long as the picture, however early the pictures stopped.
        XCTAssertEqual(seconds(container: 10, track: nil, audio: false, lastPicture: 3.3), 10)
    }

    func testRepeatedPictureFilterRemembersHowFarNewPicturesReached() {
        var filter = SW_VLCRepeatedPictureFilter(frameDurationSeconds: 1.0 / 30.0)
        _ = filter.frameCount(isSamePictureAsBefore: false, mediaTimeMilliseconds: 1_000)
        _ = filter.frameCount(isSamePictureAsBefore: false, mediaTimeMilliseconds: 9_967)
        _ = filter.frameCount(isSamePictureAsBefore: true, mediaTimeMilliseconds: 10_400)
        _ = filter.frameCount(isSamePictureAsBefore: false, mediaTimeMilliseconds: -1)
        XCTAssertEqual(filter.latestNewPictureMilliseconds, 9_967)
    }

    func testAProgramStreamImportKeepsItsSoundAndLength() async throws {
        // 0.4 s of 64x48 MPEG-2 with MP2 sound, made by ffmpeg and raw-deflated.
        let packed = [
            "Y2Bg3KXIwMjAuHBWKQMD424GHiCDRfH/gwfPDhxQAIo8YLzzHwoMGZirNwoyMMdPBIpvZmEwUP7//4EEkL1VpAtoBBAw7mDgYHBg",
            "AHH4//8AyfT//+zYAGQwCkcFTRTX9HKJWaopWDRliQtQjAmLGDMWMQaG8P+/QYZsbZSHmiZUUgAyAEIxQygGhunEKbtOlDJGceKU",
            "Eec2RuLcxkic25iIcxsTUW47wPhLkYG5ZOn/vyJHglOUdP4cTS36J3tMNvXi+6ob20w/x33fvjo53vTNq8pMLdcszrWrN8ebt1hq",
            "7NBvtHmgfjoxb7Mkj882oVczn5zOThQ2qV4zTdsogFFvr+9ki5Zln9jmnlNU4OZre7WUB2x+hpLWipMVp31NVNsXnzzN9elIufsi",
            "HeMw5jUXe3ZwVFxW+Ob2wvvGlQkteYtZy37OKl0j4PVp2fPtu5axO0dzGn3OY29rbI5Y8vGE1zWGj+abmGXC1epmFRS88Frl7cCA",
            "ZP5xX+FnVzo+zfHlK1Rs4q/aoffZ5FvYlyv8rbeC3V5qcLamRXuvfcjnbee3bvM5ppplC3edSTE0KVgH8kOS15Kzcq9Vuy4sZRB6",
            "feWm7SOh2Sekyt0UGRhQ3A/y05sbiy9Mk+tX19E+LXhXrmPD2Qi+zW5GDxQf+zTflF6onxzkJLirR/T2s8xrGxy1T82ed+/VDFne",
            "HJXTZ3fISbHxJk0+rqgdwXzk3gmewpiZv9Dcr3nw8EKtlbr+s4OUTxWaWB5p47B99WD3mcs3oy8H2Iln+kovWaAmOjNXb3uLpc5P",
            "q13nLTg/zWp7bTjhyMVDu1elT9bt1JoMjgqnKQze64NTvnc4oLqfK18h865ESwM8/m8+1bGS3pzU7xRRZTNnw3od95IqpcOmCVZn",
            "JU43tPca8afktezt9eRwe2UQnj9zedRBlvVaedXVqxJKTDdM1jd7UJEhYdrlL9OyNoFfGM0r1gqGR4vSXy5n52tZtWSrXa5Hv+aR",
            "C8+FJBS+r256b+yfmu/r8CN2qUnepIYZYalbdt0TeLL5yavXwLR1Kkt6zTFnYXeudyvn+WxTWeVz8d2miLVcAWhRAUprU/MUNfc0",
            "Li9JEmLY8CLvbJctZ+KLT0WH9myUvfiim+dqw2uTZD0mOZMTthN3CX0zVVGUXnEwdl/a3GwWoT0rd759t7LxwrVDPntuNz5ckHBN",
            "kwHV/TZFQlubZHzfNBwXPTl/2RwZK6FVk6783Kpks1zYeY5HQvO9ddx7ztpO3WvK/LBsysVdXkyJkdMuva5wnnR+8uo1nxvma64A",
            "ZRFfGe1dyyqNbkxaaYwWFey7TiZtkXRg2fXVLHQHOMtc7PBgOrxwt5nGF7JyCVr46yEyDUchaqYJfsYALv+Z4ydDyv8DjO8UGVj1",
            "XMnJPA2o3pJEykup4LwUBstL5GWeBlRvSQDzkqo0cl5ShOWlTLIyD1qyAuWlg9rIeckRnJdSozu8oJmHtByDlqxaQBmoeyUoA03J",
            "Z0PKQO0C1cg5ZiMkxwiAc8yqQ+Ac44Ilx7w4gOp+UAbK6AZnIJZ1yBmILQApx4DinGESMM6blpKQeaBWpSiphOwMed5uVB5RNqXk",
            "NDCuDnLtXZVXVbh0yY5rh7w+ZJm3NTYtmpxpqR3BLVGquPFoYfyyShMroXneottDOj5uZJm+CVTBeLxdnA2sYDyKzZgdF8Z8X5st",
            "HG8CdNc+xiT+/6OAtgAA"
        ].joined()
        let compressed = try XCTUnwrap(Data(base64Encoded: packed))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sound-\(UUID().uuidString).mpg")
        try ((compressed as NSData).decompressed(using: .zlib) as Data).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        XCTAssertTrue(try MPEGProgramStreamAudio.isPresent(in: url))
        let asset = try await AVFoundationMediaInspector().inspectVideo(at: url)
        XCTAssertEqual(asset.audioTracks.count, 1)
        XCTAssertEqual(asset.duration ?? 0, 0.4, accuracy: 0.1)
    }

    func testProgramStreamSoundTheProbeMissedIsNotDroppedSilently() throws {
        func packet(_ streamID: UInt8, _ rest: [UInt8]) -> Data { Data([0, 0, 1, streamID] + rest) }
        let privateHeader: [UInt8] = [0, 16, 0x81, 0x00, 0x02, 0xFF, 0xFF]
        XCTAssertTrue(MPEGProgramStreamAudio.isPresent(in: packet(0xC0, [0, 4, 0, 0])))
        XCTAssertTrue(MPEGProgramStreamAudio.isPresent(in: packet(0xBD, privateHeader + [0x80])))
        XCTAssertTrue(MPEGProgramStreamAudio.isPresent(in: packet(0xBD, privateHeader + [0xA0])))
        // A DVD subtitle shares the private stream; video and padding packets are not sound.
        XCTAssertFalse(MPEGProgramStreamAudio.isPresent(in: packet(0xBD, privateHeader + [0x20])))
        XCTAssertFalse(MPEGProgramStreamAudio.isPresent(in: packet(0xE0, [0, 4, 0x80, 0, 0])))
        XCTAssertFalse(MPEGProgramStreamAudio.isPresent(in: packet(0xBE, [0, 2, 0xFF, 0xFF])))

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("missed-\(UUID().uuidString).mpg")
        try packet(0xC0, [0, 4, 0, 0]).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let asset = TaptionVideoAsset(
            displayName: url.lastPathComponent,
            location: TaptionVideoAssetLocation(kind: .file, url: url),
            container: .mpegProgramStream,
            duration: nil,
            videoTrack: nil,
            audioTracks: []
        )
        XCTAssertThrowsError(try SW_VLCMediaInspector.rejectUnreadProgramStreamAudio(of: asset))
    }

    /// Not knowing whether there is sound is not the same as knowing there is none.
    func testAProgramStreamThatCannotBeReadIsNotTakenAsSilent() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("gone-\(UUID().uuidString).mpg")
        let asset = TaptionVideoAsset(
            displayName: url.lastPathComponent,
            location: TaptionVideoAssetLocation(kind: .file, url: url),
            container: .mpegProgramStream,
            duration: 1,
            videoTrack: nil,
            audioTracks: []
        )
        XCTAssertThrowsError(try SW_VLCMediaInspector.rejectUnreadProgramStreamAudio(of: asset))
    }

    /// `readData(ofLength:)` raises an exception Swift cannot catch when a read fails, which ends the app. A
    /// read that fails after the file opened cannot be set up in a test, so the call itself is kept out.
    func testMediaInspectionDoesNotUseTheUncatchableRead() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("TaptionEncoder/Core/MediaInspection/MediaInspector.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        XCTAssertFalse(text.contains(".readData(ofLength:"))
    }

    func testASilentProgramStreamIsPlayedAtRealTime() {
        XCTAssertEqual(
            SW_AV1HEVCTranscoder.requestedDecoderPlaybackRate(
                optimizationProfile: .performance, hasAudioOutput: false, isProgramStream: true
            ),
            1
        )
    }

    func testSoftwareAudioRefusesMoreThanTwoChannelsBeforeTheWriterInput() {
        func configuration(channels: Int) -> SW_AV1NativeAudioEncodingConfiguration {
            SW_AV1NativeAudioEncodingConfiguration(
                sourceTrack: TaptionAudioTrackInfo(codec: .ac3, channelCount: channels, sampleRate: 48_000),
                outputCodec: .aac,
                sampleRate: 48_000,
                channelCount: channels,
                targetBitrate: 192_000
            )
        }
        XCTAssertNoThrow(try configuration(channels: 1).validateWriterChannelCount())
        XCTAssertNoThrow(try configuration(channels: 2).validateWriterChannelCount())
        // Without this the writer input raises an Objective-C exception and the app ends.
        XCTAssertThrowsError(try configuration(channels: 6).validateWriterChannelCount())
    }

    func testSoftwareAudioKeepsTheAACBitrateInsideTheEncoderRange() {
        let tooHigh = SW_AV1NativeAudioEncodingConfiguration.encodableAACBitrate(
            768_000,
            sampleRate: 44_100,
            channelCount: 2
        )
        XCTAssertLessThanOrEqual(tooHigh, 320_000)
        let lowRate = SW_AV1NativeAudioEncodingConfiguration.encodableAACBitrate(
            96_000,
            sampleRate: 8_000,
            channelCount: 1
        )
        XCTAssertLessThan(lowRate, 96_000)
        XCTAssertEqual(
            SW_AV1NativeAudioEncodingConfiguration.encodableAACBitrate(128_000, sampleRate: 44_100, channelCount: 2),
            128_000
        )
    }

    func testAudioFormatDescriptionParserHandlesLinearPCM() throws {
        let description = try makeAudioDescription(
            formatID: kAudioFormatLinearPCM,
            sampleRate: 44_100,
            channelCount: 2,
            formatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            bytesPerPacket: 4,
            framesPerPacket: 1,
            bytesPerFrame: 4,
            bitsPerChannel: 16
        )

        let info = TaptionAudioFormatDescriptionParser.trackInfo(
            from: [description],
            estimatedBitrate: nil
        )

        XCTAssertEqual(info.codec, .pcm)
        XCTAssertEqual(info.sampleRate, 44_100)
        XCTAssertEqual(info.channelCount, 2)
        XCTAssertNil(info.estimatedBitrate)
    }

    func testAudioFormatDescriptionParserKeepsMissingDescriptionUnknown() {
        let info = TaptionAudioFormatDescriptionParser.trackInfo(
            from: [],
            estimatedBitrate: nil
        )

        XCTAssertEqual(info.codec, .unknown)
        XCTAssertNil(info.sampleRate)
        XCTAssertNil(info.channelCount)
        XCTAssertNil(info.estimatedBitrate)
    }

    func testUniversalAudioSoftwareAlgorithmReportsBundledBackendMissingUntilImplementationLands() async {
        let route = TaptionAudioCodecRoute(sourceCodec: .opus, outputCodec: .flac)
        let request = TaptionAudioCodecTranscodeRequest(
            sourceURL: URL(fileURLWithPath: "/tmp/input.webm"),
            outputURL: URL(fileURLWithPath: "/tmp/output.mp4"),
            route: route,
            options: .preservingSource(outputCodec: .flac, outputContainer: .mp4)
        )

        do {
            _ = try await SW_UniversalAudioCodecTranscodeAlgorithm.transcode(
                request: request,
                progress: { _ in }
            )
            XCTFail("Universal software audio transcode should stay unavailable until the broad backend is bundled.")
        } catch let error as TaptionUniversalAudioCodecError {
            XCTAssertEqual(error, .backendNotBundled(.ffmpegFamily, route))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testFFmpegAudioCodecTranscodeExecutorBlocksUntilReadinessGatesClose() async throws {
        let route = TaptionAudioCodecRoute(sourceCodec: .opus, outputCodec: .flac)
        let request = TaptionAudioCodecTranscodeRequest(
            sourceURL: URL(fileURLWithPath: "/tmp/input.webm"),
            outputURL: URL(fileURLWithPath: "/tmp/output.mp4"),
            route: route,
            options: .preservingSource(outputCodec: .flac, outputContainer: .mp4)
        )
        let audioExecutor = SW_FFmpegAudioCodecTranscodeExecutor(
            executor: SW_FFmpegCommandExecutor(
                readinessReport: SW_SoftwareCodecBackendRegistry.broadBackendReadinessReport(),
                runner: FakeFFmpegCommandRunner { _ in
                    XCTFail("Runner should not execute while broad software backend gates are open.")
                    return SW_FFmpegCommandRunResult(exitCode: 0)
                }
            )
        )

        do {
            _ = try await audioExecutor.transcode(request: request, progress: { _ in })
            XCTFail("Audio executor should block until the broad software backend is executable.")
        } catch let error as SW_FFmpegCommandExecutionError {
            guard case .backendNotExecutable(let openGates) = error else {
                XCTFail("Unexpected execution error: \(error)")
                return
            }
            XCTAssertEqual(Set(openGates), Set(TaptionSoftwareCodecBackendReadinessGate.allCases))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testFFmpegAudioCodecTranscodeExecutorRunsThroughInjectedRunnerWhenReady() async throws {
        let outputURL = temporaryTestURL(fileName: "opus-to-flac.mp4")
        try? FileManager.default.removeItem(at: outputURL)
        let route = TaptionAudioCodecRoute(sourceCodec: .opus, outputCodec: .flac)
        let request = TaptionAudioCodecTranscodeRequest(
            sourceURL: URL(fileURLWithPath: "/tmp/input.webm"),
            outputURL: outputURL,
            route: route,
            options: .preservingSource(outputCodec: .flac, outputContainer: .mp4)
        )
        let audioExecutor = SW_FFmpegAudioCodecTranscodeExecutor(
            executor: SW_FFmpegCommandExecutor(
                readinessReport: readyBroadSoftwareBackendReport(),
                runner: FakeFFmpegCommandRunner { commandPlan in
                    XCTAssertEqual(commandPlan.routeSummary, route.displayName)
                    XCTAssertTrue(commandPlan.arguments.contains("flac"))
                    try FileManager.default.createDirectory(
                        at: commandPlan.outputURL.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    try Data("fake audio output".utf8).write(to: commandPlan.outputURL)
                    return SW_FFmpegCommandRunResult(exitCode: 0, stdout: "audio encoded", stderr: "size=1kB")
                }
            )
        )
        var progressStages: [TaptionEncodingStage] = []

        let output = try await audioExecutor.transcode(request: request) { progress in
            progressStages.append(progress.stage)
        }

        XCTAssertEqual(output.outputURL, outputURL)
        XCTAssertEqual(output.route, route)
        XCTAssertEqual(output.usedMode, .software)
        XCTAssertEqual(output.usedBackend, .ffmpegFamily)
        XCTAssertEqual(output.outputAudioCodec, .flac)
        XCTAssertEqual(output.outputContainer, .mp4)
        XCTAssertEqual(progressStages, [.preparing, .encoding, .completed])
        XCTAssertTrue(FileManager.default.fileExists(atPath: outputURL.path))

        try? FileManager.default.removeItem(at: outputURL)
    }

    func testUniversalAudioCommandPlanBuildsTranscodeAndCopyRoutes() throws {
        let opusToFLAC = TaptionAudioCodecRoute(sourceCodec: .opus, outputCodec: .flac)
        let opusPlan = try SW_FFmpegCodecCommandPlanner.makeAudioCommandPlan(
            request: TaptionAudioCodecTranscodeRequest(
                sourceURL: URL(fileURLWithPath: "/tmp/opus.webm"),
                outputURL: URL(fileURLWithPath: "/tmp/flac.mp4"),
                route: opusToFLAC,
                options: .preservingSource(outputCodec: .flac, outputContainer: .mp4)
            )
        )
        let aacRoute = TaptionAudioCodecRoute(sourceCodec: .aac, outputCodec: .aac)
        let aacPlan = try SW_FFmpegCodecCommandPlanner.makeAudioCommandPlan(
            request: TaptionAudioCodecTranscodeRequest(
                sourceURL: URL(fileURLWithPath: "/tmp/aac.mp4"),
                outputURL: URL(fileURLWithPath: "/tmp/aac-copy.mp4"),
                route: aacRoute,
                options: .preservingSource(outputCodec: .aac, outputContainer: .mp4)
            )
        )

        XCTAssertEqual(opusPlan.routeSummary, opusToFLAC.displayName)
        XCTAssertTrue(opusPlan.arguments.contains("flac"))
        XCTAssertTrue(opusPlan.arguments.contains("/tmp/flac.mp4"))

        XCTAssertEqual(aacPlan.routeSummary, aacRoute.displayName)
        XCTAssertTrue(aacPlan.arguments.contains("copy"))
        XCTAssertTrue(aacPlan.notes.contains("Audio can be copied without transcoding."))
    }

    func testUniversalAudioCommandPlanAppliesSourcePreservingAudioOptions() throws {
        let route = TaptionAudioCodecRoute(sourceCodec: .opus, outputCodec: .aac)
        let sourceTrack = TaptionAudioTrackInfo(
            codec: .opus,
            channelCount: 6,
            sampleRate: 48_000,
            estimatedBitrate: 512_000
        )
        let options = TaptionSourcePreservingAudioOptionsResolver.resolvedOptions(
            for: sourceTrack,
            requestedOptions: .preservingSource(outputCodec: .aac, outputContainer: .mp4)
        )

        let plan = try SW_FFmpegCodecCommandPlanner.makeAudioCommandPlan(
            request: TaptionAudioCodecTranscodeRequest(
                sourceURL: URL(fileURLWithPath: "/tmp/opus.webm"),
                outputURL: URL(fileURLWithPath: "/tmp/aac.mp4"),
                route: route,
                options: options
            )
        )

        XCTAssertTrue(plan.arguments.contains("aac"))
        XCTAssertTrue(plan.arguments.contains("-ar"))
        XCTAssertTrue(plan.arguments.contains("48000"))
        XCTAssertTrue(plan.arguments.contains("-ac"))
        XCTAssertTrue(plan.arguments.contains("6"))
        XCTAssertTrue(plan.arguments.contains("-b:a"))
        XCTAssertTrue(plan.arguments.contains("512000"))
    }


    func testRepeatedPictureFilterDropsTheCopiesShownWhilePlaybackStartsAndStops() {
        var filter = SW_VLCRepeatedPictureFilter(frameDurationSeconds: 1.0 / 30)

        XCTAssertEqual(filter.frameCount(isSamePictureAsBefore: false, mediaTimeMilliseconds: 0), 1)
        for _ in 0..<12 {
            XCTAssertEqual(filter.frameCount(isSamePictureAsBefore: true, mediaTimeMilliseconds: 0), 0)
        }
        XCTAssertEqual(filter.frameCount(isSamePictureAsBefore: false, mediaTimeMilliseconds: 39), 1)
        XCTAssertEqual(filter.frameCount(isSamePictureAsBefore: false, mediaTimeMilliseconds: 72), 1)
        XCTAssertEqual(filter.frameCount(isSamePictureAsBefore: true, mediaTimeMilliseconds: 0), 0)
        XCTAssertEqual(filter.frameCount(isSamePictureAsBefore: true, mediaTimeMilliseconds: -1), 0)
    }

    func testRepeatedPictureFilterDoesNotCountTheClockJumpAtTheStartOfPlayback() {
        // Clock readings of a 4K source on a device: the first picture again before the second one arrives.
        let starts: [[Int64]] = [[0, 0, 148], [0, 0, 73], [0, 0, 148, 116], [0, 0, 143, 133, 148], [0, 0, 175, 117]]

        for times in starts {
            var filter = SW_VLCRepeatedPictureFilter(frameDurationSeconds: 1.0 / 30)
            let written = times.enumerated().map { index, time in
                filter.frameCount(isSamePictureAsBefore: index > 0, mediaTimeMilliseconds: time)
            }
            XCTAssertEqual(written.reduce(0, +), 1, "\(times)")
        }
    }

    func testRepeatedPictureFilterMakesUpTheCopiesOfAFirstPictureTheSourceHolds() {
        var filter = SW_VLCRepeatedPictureFilter(frameDurationSeconds: 1.0 / 30)

        XCTAssertEqual(filter.frameCount(isSamePictureAsBefore: false, mediaTimeMilliseconds: 0), 1)
        XCTAssertEqual(filter.frameCount(isSamePictureAsBefore: true, mediaTimeMilliseconds: 150), 0)
        XCTAssertEqual(filter.frameCount(isSamePictureAsBefore: true, mediaTimeMilliseconds: 299), 0)
        // All eleven frame times from the start up to here are now due, and one was already written.
        XCTAssertEqual(filter.frameCount(isSamePictureAsBefore: true, mediaTimeMilliseconds: 333), 10)
        XCTAssertEqual(filter.frameCount(isSamePictureAsBefore: true, mediaTimeMilliseconds: 367), 1)
    }

    func testRepeatedPictureFilterDoesNotWriteOutAClockJump() {
        var filter = SW_VLCRepeatedPictureFilter(frameDurationSeconds: 1.0 / 30)

        XCTAssertEqual(filter.frameCount(isSamePictureAsBefore: false, mediaTimeMilliseconds: 1_000), 1)
        // An hour at once is not how long the picture was up; at most one second of it is written.
        XCTAssertEqual(filter.frameCount(isSamePictureAsBefore: true, mediaTimeMilliseconds: 3_601_000), 30)
        // And the rest is not made up later.
        XCTAssertEqual(filter.frameCount(isSamePictureAsBefore: true, mediaTimeMilliseconds: 3_601_033), 1)
    }

    func testRepeatedPictureFilterDropsTheCopiesShownBetweenLowFrameRateFrames() {
        var filter = SW_VLCRepeatedPictureFilter(frameDurationSeconds: 0.2)
        // Clock readings of a 5 fps source: each frame once, then the copies libvlc shows while it waits.
        let deliveries: [(isCopy: Bool, time: Int64)] = [
            (false, 0), (true, 0), (false, 163), (true, 201), (false, 287), (true, 373), (true, 405),
            (false, 491), (true, 577), (true, 605), (false, 694), (true, 780), (true, 800), (false, 886)
        ]

        for delivery in deliveries {
            XCTAssertEqual(
                filter.frameCount(isSamePictureAsBefore: delivery.isCopy, mediaTimeMilliseconds: delivery.time),
                delivery.isCopy ? 0 : 1,
                "at \(delivery.time) ms"
            )
        }
    }

    func testRepeatedPictureFilterKeepsEveryFrameOfASourceThatHoldsStill() {
        for framesPerSecond in [5.0, 30.0, 60.0] {
            var filter = SW_VLCRepeatedPictureFilter(frameDurationSeconds: 1 / framesPerSecond)
            var written = filter.frameCount(isSamePictureAsBefore: false, mediaTimeMilliseconds: 0)
            for frame in 1..<150 {
                // A few milliseconds either side of the frame time.
                let jitter = Int64(frame % 5) * 4 - 8
                let time = Int64((Double(frame) * 1_000 / framesPerSecond).rounded()) + jitter
                written += filter.frameCount(isSamePictureAsBefore: true, mediaTimeMilliseconds: max(time, 0))
            }
            XCTAssertEqual(Double(written), 150, accuracy: 1, "\(framesPerSecond) fps")
        }
    }

    func testRepeatedPictureComparisonLooksAtEveryVisiblePixel() throws {
        func makeBuffer(markedPixel: (x: Int, y: Int)?) throws -> CVPixelBuffer {
            var created: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, 18, 4, kCVPixelFormatType_32BGRA, nil, &created)
            let buffer = try XCTUnwrap(created)
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            memset(base, 0, stride * 4)
            if let markedPixel {
                base.storeBytes(of: 1, toByteOffset: markedPixel.y * stride + markedPixel.x * 4, as: UInt8.self)
            }
            return buffer
        }
        let plain = try makeBuffer(markedPixel: nil)

        XCTAssertTrue(SW_VLCRepeatedPictureFilter.showsSamePicture(plain, try makeBuffer(markedPixel: nil)))
        XCTAssertFalse(SW_VLCRepeatedPictureFilter.showsSamePicture(plain, try makeBuffer(markedPixel: (17, 3))))
    }

}

#if canImport(TaptionFFmpegDecodeBridge)
extension CodecRoutePlannerTests {
    // MPEG-4 Visual and 16 kHz PCM, one second each. The late track has a
    // half-second empty edit. Check both the offset and the nonempty tail.
    func testBridgePreservesMovieTrackOffsets() async throws {
        for name in ["Late Video", "Late Audio"] {
            let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "mov"))
            try await checkBridgeTimeline(url, resized: name == "Late Audio")
        }
    }

    func testCameraPCMTimelineWithOffsetFootage() async throws {
        guard let path = ProcessInfo.processInfo.environment["TAPTION_RAW_OFFSET_FIXTURES"] else {
            throw XCTSkip("Set TAPTION_RAW_OFFSET_FIXTURES to the two offset ProRes RAW MOV samples.")
        }
        for name in ["0.mov", "1.mov"] {
            try await checkBridgeTimeline(
                URL(fileURLWithPath: path).appendingPathComponent(name), resized: false, cameraRAW: true
            )
        }
    }

    private func checkBridgeTimeline(_ source: URL, resized: Bool, cameraRAW: Bool = false) async throws {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? MediaFileIdentity.removeTemporaryFileIfPresent(output) }
        if cameraRAW {
            // A direct bridge call misses rejections in the app's route selection.
            let request = TaptionCodecTranscodeRequest(
                sourceURL: source, outputURL: output,
                route: TaptionCodecRoute(sourceCodec: .proResRaw, outputCodec: .hevc),
                options: TaptionCodecTranscodeOptions(
                    outputPolicy: TaptionVideoOutputPolicy(videoCodec: .hevc, audioCodec: .pcm, container: .mov),
                    preserveAudioWhenPossible: true
                )
            )
            _ = try await TaptionCodecTranscodingRegistry.live.transcode(
                request: request, executionKind: .mixed, progress: { _ in }
            )
            let tracks = try await AVURLAsset(url: output).loadTracks(withMediaType: .audio)
            let track = try XCTUnwrap(tracks.first)
            let descriptions = try await track.load(.formatDescriptions)
            XCTAssertEqual(TaptionAudioFormatDescriptionParser.codec(from: descriptions), .pcm)
        } else {
            _ = try await SW_FFmpegDecodeBridgeCommandRunner(
                preserveAudioWhenPossible: true, outputAudioCodec: .pcm,
                resizeTo: resized ? TaptionPixelSize(width: 80, height: 48) : nil
            ).run(commandPlan: SW_FFmpegCommandPlan(
                sourceURL: source, outputURL: output, routeSummary: "Track offset check", arguments: []
            ))
        }
        func range(_ url: URL, _ type: AVMediaType) async throws -> CMTimeRange {
            let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: type)
            let track = try XCTUnwrap(tracks.first)
            let segments = try await track.load(.segments).filter { !$0.isEmpty }
            let first = try XCTUnwrap(segments.first).timeMapping.target.start
            let last = try XCTUnwrap(segments.last).timeMapping.target.end
            return CMTimeRange(start: first, end: last)
        }
        for type in [AVMediaType.video, .audio] {
            let original = try await range(source, type)
            let written = try await range(output, type)
            XCTAssertEqual(written.start.seconds, original.start.seconds, accuracy: 0.003, "\(source.lastPathComponent) \(type)")
            XCTAssertEqual(written.end.seconds, original.end.seconds, accuracy: 0.003, "\(source.lastPathComponent) \(type)")
        }
    }
}
#endif
