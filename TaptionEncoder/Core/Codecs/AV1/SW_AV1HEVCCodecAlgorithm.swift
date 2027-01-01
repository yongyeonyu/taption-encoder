import BokkiEncoderCore
import AudioToolbox
import CLibVLC
@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import Darwin
import Foundation

struct SW_AV1HEVCTranscodeConfiguration {
    /// The frame that is written to the file.
    let targetSize: CGSize
    /// The size the decoder is asked to fill. It always keeps the source's shape, so the placement decision is ours
    /// and not libvlc's; `nil` means "the decoder output already is the target frame".
    let decodeSize: CGSize?
    let clockwiseRotation: Int
    let scaleMode: TaptionVideoScaleMode
    let targetBitrate: Int
    let frameDuration: CMTime
    /// The time between two frames of the source, which differs from `frameDuration` when another rate is asked for.
    let sourceFrameDurationSeconds: Double
    var preservesFrameRate: Bool {
        abs(sourceFrameDurationSeconds - frameDuration.seconds) < 0.000001
    }
    let expectedFrameCount: Int
    let oggPictureCount: Int?
    let limitsToExpectedFrameCount: Bool
    let allowsLegacyFrameHoldToPreserveDuration: Bool
    let sourceCodec: TaptionVideoCodec
    let sourceHasAudio: Bool
    let duration: CMTime
    let silentVideoEnd: Double?
    let outputURL: URL
    let outputFileType: AVFileType
    let optimizationProfile: TaptionEncodingOptimizationProfile
    let color: TaptionColorDescription

    /// True when the decoded picture has to be placed in the target frame instead of being written as it is.
    var needsFrameComposition: Bool {
        decodeSize != nil || clockwiseRotation != 0
    }

    static func make(
        asset: TaptionVideoAsset,
        outputURL: URL,
        options: TaptionCodecTranscodeOptions = .preservingSource()
    ) throws -> SW_AV1HEVCTranscodeConfiguration {
        guard let videoTrack = asset.videoTrack else {
            throw TaptionVideoCoreError.noVideoTrack
        }

        let requestedSize = options.outputPolicy.advancedOptions.resizeTo.map {
            CGSize(width: $0.width, height: $0.height)
        }
        let displaySize = CGSize(
            width: CGFloat(max(videoTrack.displaySize.width, 2)),
            height: CGFloat(max(videoTrack.displaySize.height, 2))
        )
        let targetSize = evenSize(requestedSize ?? displaySize)
        let scaleMode = options.outputPolicy.advancedOptions.resolvedScaleMode
        let decodeSize = decodeSize(
            sourceSize: evenSize(displaySize),
            targetSize: targetSize,
            scaleMode: scaleMode
        )
        let fps = normalizedFPS(
            options.outputPolicy.advancedOptions.frameRate?.value
                ?? videoTrack.nominalFrameRate?.value
                ?? 30
        )
        let targetBitrate = normalizedBitrate(
            options.outputPolicy.advancedOptions.targetBitrate,
            targetSize: targetSize
        )
        // Ogg's parsed length can stop at the last keyframe. A progress estimate must never
        // stop the decoder before the remaining pictures on the final page have been written.
        let oggPictures: Int?
        if asset.container == .ogg, let url = asset.location.url, url.isFileURL {
            oggPictures = try SW_OggFrameAudit.sourceCount(url, codec: videoTrack.codec)
        } else {
            oggPictures = nil
        }
        let sourceFPS = normalizedFPS(videoTrack.nominalFrameRate?.value ?? fps)
        let videoDuration = oggPictures.map { Double($0) / sourceFPS } ?? asset.duration
        let hasKnownDuration = videoDuration.map { $0.isFinite && $0 > 0 } ?? false
        let durationSeconds = hasKnownDuration ? max(videoDuration ?? 0, 0) : 0
        let duration = CMTime(seconds: durationSeconds, preferredTimescale: 600)
        let progressDurationSeconds = hasKnownDuration ? durationSeconds : 1
        let expectedFrameCount = max(1, Int((progressDurationSeconds * fps).rounded()))
        let allowsLegacyFrameHoldToPreserveDuration = videoTrack.codec == .quickTimeVideo

        return SW_AV1HEVCTranscodeConfiguration(
            targetSize: targetSize,
            decodeSize: decodeSize,
            clockwiseRotation: asset.container == .mkv || asset.container == .webm ? videoTrack.rotationDegrees : 0,
            scaleMode: scaleMode,
            targetBitrate: targetBitrate,
            frameDuration: SW_FrameTiming.frameDuration(framesPerSecond: fps),
            sourceFrameDurationSeconds: SW_FrameTiming.frameDuration(
                framesPerSecond: sourceFPS
            ).seconds,
            expectedFrameCount: expectedFrameCount,
            oggPictureCount: oggPictures,
            limitsToExpectedFrameCount: hasKnownDuration,
            allowsLegacyFrameHoldToPreserveDuration: allowsLegacyFrameHoldToPreserveDuration,
            sourceCodec: videoTrack.codec,
            sourceHasAudio: !asset.audioTracks.isEmpty,
            duration: duration,
            silentVideoEnd: asset.silentVideoEnd,
            outputURL: outputURL,
            outputFileType: avFileType(for: options.outputPolicy.container),
            optimizationProfile: options.outputPolicy.advancedOptions.optimizationProfile ?? .balanced,
            color: options.outputPolicy.advancedOptions.color ?? videoTrack.color
        )
    }

    /// The buffer libvlc draws into, or `nil` when it can draw straight into the target frame.
    ///
    /// libvlc decides on its own whether to letterbox or stretch whatever buffer it is handed, and that choice is
    /// not exposed by the API this app links against. Asking for a buffer that already has the source's shape takes
    /// the decision away from libvlc: whatever it does inside that buffer is correct, and the placement in the
    /// target frame becomes ours.
    private static func decodeSize(
        sourceSize: CGSize,
        targetSize: CGSize,
        scaleMode: TaptionVideoScaleMode
    ) -> CGSize? {
        guard !sizesAreEquivalent(sourceSize, targetSize) else {
            return nil
        }

        let scaled: CGSize
        switch scaleMode {
        case .fit:
            scaled = aspectPreservingSize(sourceSize, fittingInto: targetSize)
        case .fill:
            scaled = aspectPreservingSize(sourceSize, covering: targetSize)
        case .stretch:
            // Stretch is applied when the picture is placed, so the decode buffer only has to keep the shape.
            scaled = aspectPreservingSize(sourceSize, fittingInto: targetSize)
        }
        let capped = CGSize(
            width: min(scaled.width, sourceSize.width),
            height: min(scaled.height, sourceSize.height)
        )
        let result = evenSize(capped)
        guard result.width >= 2, result.height >= 2 else {
            return nil
        }
        return sizesAreEquivalent(result, targetSize) ? nil : result
    }

    private static func aspectPreservingSize(_ size: CGSize, fittingInto bounds: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else {
            return bounds
        }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    private static func aspectPreservingSize(_ size: CGSize, covering bounds: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else {
            return bounds
        }
        let scale = max(bounds.width / size.width, bounds.height / size.height)
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    private static func sizesAreEquivalent(_ lhs: CGSize, _ rhs: CGSize) -> Bool {
        abs(lhs.width.rounded() - rhs.width.rounded()) < 1
            && abs(lhs.height.rounded() - rhs.height.rounded()) < 1
    }

    private static func avFileType(for container: TaptionVideoContainer) -> AVFileType {
        switch container {
        case .mov:
            return .mov
        case .m4v:
            return .m4v
        default:
            return .mp4
        }
    }

    private static func evenSize(_ size: CGSize) -> CGSize {
        CGSize(
            width: CGFloat(evenDimension(size.width)),
            height: CGFloat(evenDimension(size.height))
        )
    }

    private static func evenDimension(_ value: CGFloat) -> Int {
        let rounded = max(2, Int(value.rounded()))
        return rounded.isMultiple(of: 2) ? rounded : rounded + 1
    }

    private static func normalizedFPS(_ value: Double) -> Double {
        guard value.isFinite, value > 0 else {
            return 30
        }
        return min(max(value, 1), 240)
    }

    private static func normalizedBitrate(
        _ requestedBitrate: Int?,
        targetSize: CGSize
    ) -> Int {
        if let requestedBitrate, requestedBitrate > 0 {
            return max(requestedBitrate, 300_000)
        }
        return max(Int(targetSize.width * targetSize.height * 6), 2_000_000)
    }
}

enum SW_AV1HEVCWriterColorProperties {
    static func make(for color: TaptionColorDescription) -> [String: String]? {
        guard let primaries = primariesValue(for: color.primaries),
              let transfer = transferValue(for: color.transfer) else {
            return nil
        }
        let matrix = matrixValue(for: color.matrix)
            ?? inferredMatrixValue(for: color.primaries)
        guard let matrix else { return nil }
        return [
            AVVideoColorPrimariesKey: primaries,
            AVVideoTransferFunctionKey: transfer,
            AVVideoYCbCrMatrixKey: matrix
        ]
    }

    private static func primariesValue(for primaries: TaptionColorPrimaries) -> String? {
        switch primaries {
        case .bt709:
            return AVVideoColorPrimaries_ITU_R_709_2
        case .bt2020:
            return AVVideoColorPrimaries_ITU_R_2020
        case .p3D65:
            return AVVideoColorPrimaries_P3_D65
        case .smpteC:
            return AVVideoColorPrimaries_SMPTE_C
        case .unknown:
            return nil
        }
    }

    private static func transferValue(for transfer: TaptionColorTransfer) -> String? {
        switch transfer {
        case .bt709:
            return AVVideoTransferFunction_ITU_R_709_2
        case .sRGB:
            return AVVideoTransferFunction_IEC_sRGB
        case .pq:
            return AVVideoTransferFunction_SMPTE_ST_2084_PQ
        case .hlg:
            return AVVideoTransferFunction_ITU_R_2100_HLG
        case .linear:
            return AVVideoTransferFunction_Linear
        case .unknown:
            return nil
        }
    }

    private static func matrixValue(for matrix: TaptionColorMatrix) -> String? {
        switch matrix {
        case .bt709:
            return AVVideoYCbCrMatrix_ITU_R_709_2
        case .bt2020NonConstantLuminance:
            return AVVideoYCbCrMatrix_ITU_R_2020
        case .bt601, .smpte240M:
            return AVVideoYCbCrMatrix_ITU_R_601_4
        case .identity, .unknown:
            return nil
        }
    }

    private static func inferredMatrixValue(for primaries: TaptionColorPrimaries) -> String? {
        switch primaries {
        case .bt709, .p3D65:
            return AVVideoYCbCrMatrix_ITU_R_709_2
        case .bt2020:
            return AVVideoYCbCrMatrix_ITU_R_2020
        case .smpteC:
            return AVVideoYCbCrMatrix_ITU_R_601_4
        case .unknown:
            return nil
        }
    }
}

struct SW_AV1NativeAudioEncodingConfiguration {
    let sourceTrack: TaptionAudioTrackInfo
    let outputCodec: TaptionAudioCodec
    let sampleRate: Double
    let channelCount: Int
    let targetBitrate: Int

    /// `AVAssetWriterInput` raises an Objective-C exception, which ends the app, for more than two channels
    /// without a channel layout. These settings carry none, so such audio has to be refused before the input is made.
    func validateWriterChannelCount() throws {
        guard channelCount <= 2 else {
            throw NSError(
                domain: "TaptionEncoder",
                code: -116,
                userInfo: [
                    NSLocalizedDescriptionKey: "Audio with \(channelCount) channels is not supported for this video format yet. Only mono and stereo are."
                ]
            )
        }
    }

    var writerOutputSettings: [String: Any] {
        switch outputCodec {
        case .pcm:
            return [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channelCount,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
        case .alac:
            return [
                AVFormatIDKey: kAudioFormatAppleLossless,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channelCount,
                AVEncoderBitDepthHintKey: 16
            ]
        default:
            return TaptionAACWriterSettings.outputSettings(
                sourceSampleRate: sampleRate,
                channelCount: channelCount,
                requestedBitrate: targetBitrate
            )
        }
    }

    /// The requested bitrate, moved into what the AAC encoder accepts for this sample rate and channel count.
    /// The request follows the source, and a PCM source (or any low sample rate) can be far outside that range,
    /// which makes the writer fail.
    static func encodableAACBitrate(_ requested: Int, sampleRate: Double, channelCount: Int) -> Int {
        guard let input = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: sampleRate,
            channels: AVAudioChannelCount(max(channelCount, 1)),
            interleaved: true
        ), let output = AVAudioFormat(settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channelCount
        ]), let rates = AVAudioConverter(from: input, to: output)?.applicableEncodeBitRates?.map(\.intValue),
              let lowest = rates.min() else {
            return requested
        }
        return rates.filter { $0 <= requested }.max() ?? lowest
    }

    static func make(
        asset: TaptionVideoAsset,
        request: TaptionCodecTranscodeRequest
    ) -> SW_AV1NativeAudioEncodingConfiguration? {
        guard request.options.preserveAudioWhenPossible,
              let sourceTrack = asset.audioTracks.first,
              SW_AudioCodecSupportCatalog.currentBuildBundledDecodeBackend(
                for: sourceTrack.codec,
                outputCodec: request.options.outputPolicy.audioCodec,
                outputContainer: request.options.outputPolicy.container
              ) == .softwareVLCDecoder else {
            return nil
        }

        let resolvedOptions = TaptionSourcePreservingAudioOptionsResolver.resolvedOptions(
            for: sourceTrack,
            requestedOptions: .preservingSource(
                outputCodec: request.options.outputPolicy.audioCodec,
                outputContainer: request.options.outputPolicy.container
            )
        )
        let sampleRate = normalizedSampleRate(
            resolvedOptions.sampleRate ?? sourceTrack.sampleRate ?? 48_000,
            sourceCodec: sourceTrack.codec
        )
        let channelCount = normalizedChannelCount(
            resolvedOptions.channelCount ?? sourceTrack.channelCount ?? 2
        )
        let targetBitrate = normalizedBitrate(
            resolvedOptions.targetBitrate ?? sourceTrack.estimatedBitrate,
            sampleRate: sampleRate,
            channelCount: channelCount
        )

        return SW_AV1NativeAudioEncodingConfiguration(
            sourceTrack: sourceTrack,
            outputCodec: request.options.outputPolicy.audioCodec,
            sampleRate: sampleRate,
            channelCount: channelCount,
            targetBitrate: targetBitrate
        )
    }

    private static func normalizedSampleRate(
        _ value: Double,
        sourceCodec: TaptionAudioCodec
    ) -> Double {
        guard value.isFinite, value > 0 else {
            return 48_000
        }
        let minimumSampleRate: Double = sourceCodec == .amr ? 48_000 : 8_000
        return min(max(value.rounded(), minimumSampleRate), 96_000)
    }

    private static func normalizedChannelCount(_ value: Int) -> Int {
        min(max(value, 1), 8)
    }

    private static func normalizedBitrate(
        _ value: Int?,
        sampleRate: Double,
        channelCount: Int
    ) -> Int {
        if let value, value > 0 {
            return min(max(value, 64_000), 768_000)
        }

        let perChannelBudget = sampleRate >= 48_000 ? 96_000 : 80_000
        return min(max(channelCount * perChannelBudget, 96_000), 512_000)
    }
}

struct SW_AV1SoftwareTranscodeRunStats {
    var outputAudioTrackCount: Int
    var frameCount: Int
    var videoBackpressureWaitCount: Int
    var videoBackpressureWaitMicroseconds: Int64
    var audioSampleBufferCount: Int
    var audioSampleCount: Int64
    var audioBackpressureWaitCount: Int
    var audioBackpressureWaitMicroseconds: Int64
    var finishDurationMilliseconds: String
    var totalDurationMilliseconds: String
}

enum SW_AV1HEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .av1,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "AV1 to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try validate(request: request, sourceCodec: .av1)
        return try await transcodeToHEVC(
            request: request,
            sourceCodecLabel: "AV1",
            progress: progress
        )
    }
}

extension SW_AV1HEVCTranscoder {
    static let bundledDecodeBridgePreferredSourceCodecs: Set<TaptionVideoCodec> = [
        .dv,
        .dvcPro,
        .losslessJPEG,
        .mpeg4Visual,
        .microsoftMPEG4V3,
        .microsoftRLE,
        .quickTimeGraphics,
        .r10k,
        .r210,
        .realVideo1,
        .realVideo,
        .snow,
        .utVideo,
        .wmv
    ]

    static func requestedDecoderPlaybackRate(
        optimizationProfile: TaptionEncodingOptimizationProfile,
        hasAudioOutput: Bool,
        isProgramStream: Bool = false
    ) -> Float {
        // A silent program stream stopped delivering pictures part way through when played faster than real time.
        hasAudioOutput || isProgramStream ? 1 : optimizationProfile.softwareVideoOnlyDecoderPlaybackRate
    }

    /// The speeds to try, in order, after a conversion at `rate` came out cut short. A slow decode loses frames
    /// because pictures are taken at the playback clock. With sound there is no retry: a slowed player also
    /// stretches the output past the source's length.
    static func slowerDecoderPlaybackRates(below rate: Float, hasAudioOutput: Bool) -> [Float] {
        hasAudioOutput ? [] : [1, 0.5].filter { $0 < rate }
    }

    static func validate(
        request: TaptionCodecTranscodeRequest,
        sourceCodec: TaptionVideoCodec
    ) throws {
        let actualRoute = TaptionCodecRoute(
            sourceCodec: sourceCodec,
            outputCodec: request.options.outputPolicy.videoCodec
        )
        guard request.route == TaptionCodecRoute(sourceCodec: sourceCodec, outputCodec: .hevc),
              request.options.outputPolicy.videoCodec == .hevc else {
            throw TaptionCodecTranscodingRegistryError.requestRouteMismatch(
                expected: TaptionCodecRoute(sourceCodec: sourceCodec, outputCodec: .hevc),
                actual: actualRoute
            )
        }
    }

    static func transcodeToHEVC(
        request: TaptionCodecTranscodeRequest,
        sourceCodecLabel: String,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        // AVI MJPEG is independently decodable. Avoid the playback clock dropping the final picture.
        if request.route.sourceCodec == .motionJPEG,
           TaptionVideoContainer.inferred(from: request.sourceURL) == .avi,
           let asset = try? await AVFoundationMediaInspector().inspectVideo(at: request.sourceURL),
           asset.audioTracks.allSatisfy({ $0.codec == .pcm }) {
            return try await SW_FFmpegDecodeBridgeFallbackTranscoder.transcode(request: request, progress: progress)
        }
        if bundledDecodeBridgePreferredSourceCodecs.contains(request.route.sourceCodec) {
            AppLogger.info(
                "Using bundled decode bridge for validated legacy input",
                category: .encoding,
                metadata: [
                    "source": request.sourceURL.lastPathComponent,
                    "codec": request.route.sourceCodec.rawValue
                ]
            )
            return try await SW_FFmpegDecodeBridgeFallbackTranscoder.transcode(
                request: request,
                progress: progress
            )
        }

        let startedAt = Date()
        let trace = TaptionEncodingPerformanceTrace(
            name: "software_hevc_transcode",
            category: .encoding,
            metadata: [
                "source": request.sourceURL.lastPathComponent,
                "route": request.route.displayName,
                "codec": sourceCodecLabel,
                "output": request.outputURL.lastPathComponent
            ]
        )
        let progressEmitter = EncodingProgressEmitter(progress: progress)
        do {
            let asset = try await AVFoundationMediaInspector().inspectVideo(at: request.sourceURL)
            trace.mark(
                "inspection_complete",
                metadata: [
                    "duration": asset.duration.map { String(format: "%.3f", $0) } ?? "unknown",
                    "audioTracks": "\(asset.audioTracks.count)"
                ]
            )
            let configuration = try SW_AV1HEVCTranscodeConfiguration.make(
                asset: asset,
                outputURL: request.outputURL,
                options: request.options
            )
            let audioConfiguration = SW_AV1NativeAudioEncodingConfiguration.make(
                asset: asset,
                request: request
            )

            progressEmitter.submit(TaptionEncodingProgress(
                stage: .preparing,
                fractionCompleted: 0.02,
                elapsedTime: 0,
                estimatedRemainingTime: nil
            ), force: true)

            let runStats = try await transcodeRetrying(
                sourceURL: request.sourceURL,
                configuration: configuration,
                audioConfiguration: audioConfiguration,
                sourceCodecLabel: sourceCodecLabel,
                startedAt: startedAt,
                progressEmitter: progressEmitter
            )

            progressEmitter.submit(TaptionEncodingProgress(
                stage: .waitingForSaveGate,
                fractionCompleted: 1,
                elapsedTime: Date().timeIntervalSince(startedAt),
                estimatedRemainingTime: 0,
                currentFrame: Int64(configuration.expectedFrameCount),
                totalFrames: Int64(configuration.expectedFrameCount)
            ), force: true)
            let progressStats = progressEmitter.stats
            trace.finish(
                "completed",
                metadata: [
                    "frames": "\(runStats.frameCount)",
                    "progressObserved": "\(progressStats.observedCount)",
                    "progressEmitted": "\(progressStats.emittedCount)",
                    "videoBackpressureWaits": "\(runStats.videoBackpressureWaitCount)",
                    "videoBackpressureMs": TaptionEncodingPerformanceTrace.milliseconds(
                        Double(runStats.videoBackpressureWaitMicroseconds) / 1_000_000.0
                    ),
                    "audioSampleBuffers": "\(runStats.audioSampleBufferCount)",
                    "audioSamples": "\(runStats.audioSampleCount)",
                    "audioBackpressureWaits": "\(runStats.audioBackpressureWaitCount)",
                    "audioBackpressureMs": TaptionEncodingPerformanceTrace.milliseconds(
                        Double(runStats.audioBackpressureWaitMicroseconds) / 1_000_000.0
                    ),
                    "finishMs": runStats.finishDurationMilliseconds,
                    "totalMs": runStats.totalDurationMilliseconds
                ]
            )

            return TaptionCodecTranscodeOutput(
                outputURL: request.outputURL,
                route: request.route,
                usedMode: .software,
                usedBackend: .softwareVLCDecoder,
                outputVideoCodec: request.options.outputPolicy.videoCodec,
                outputAudioTrackCount: runStats.outputAudioTrackCount
            )
        } catch is CancellationError {
            trace.finish("cancelled")
            throw CancellationError()
        } catch {
            trace.finish("failed", metadata: ["error": error.localizedDescription])
            throw error
        }
    }

    /// Runs the conversion again with a fresh decoder when it produced no frames, and more slowly when a source
    /// without sound came out cut short.
    private static let stoppedSettleSeconds: TimeInterval = 0.1

    private static func transcodeRetrying(
        sourceURL: URL,
        configuration: SW_AV1HEVCTranscodeConfiguration,
        audioConfiguration: SW_AV1NativeAudioEncodingConfiguration?,
        sourceCodecLabel: String,
        startedAt: Date,
        progressEmitter: EncodingProgressEmitter
    ) async throws -> SW_AV1SoftwareTranscodeRunStats {
        let sameRate = configuration.preservesFrameRate
        let auditWebM = sameRate && ["webm", "mkv"].contains(sourceURL.pathExtension.lowercased())
        let requiredPictures: Int?
        if sameRate, let count = configuration.oggPictureCount {
            requiredPictures = count
        } else if auditWebM && configuration.sourceCodec == .vp8 {
            requiredPictures = try SW_VP8FrameAudit.sourceCount(sourceURL)
        } else {
            #if os(macOS)
            if auditWebM && configuration.sourceCodec == .vp9 {
                requiredPictures = try SW_VP8FrameAudit.visibleVP9Blocks(sourceURL)
            } else {
                requiredPictures = nil
            }
            #else
            requiredPictures = nil
            #endif
        }
        var minimumPictures = 0
        return try await transcodeRetrying(
            sourceURL: sourceURL,
            optimizationProfile: configuration.optimizationProfile,
            hasAudioOutput: audioConfiguration != nil,
            expectedFrameCount: configuration.expectedFrameCount,
            sourceCodecLabel: sourceCodecLabel,
            startedAt: startedAt,
            progressEmitter: progressEmitter,
            retryIncompleteAudioRun: requiredPictures != nil || (sameRate && configuration.sourceCodec == .mpeg2)
        ) { playbackRate, usesClockFreeDecode, onProgress in
            let stats = try await transcode(
                sourceURL: sourceURL,
                configuration: configuration,
                audioConfiguration: audioConfiguration,
                sourceCodecLabel: sourceCodecLabel,
                playbackRate: playbackRate,
                usesClockFreeDecode: usesClockFreeDecode,
                minimumPictures: &minimumPictures,
                progressHandler: onProgress
            )
            if let requiredPictures {
                do {
                    try await SW_VP8FrameAudit.verify(configuration.outputURL, expected: requiredPictures)
                } catch {
                    try? FileManager.default.removeItem(at: configuration.outputURL)
                    throw error
                }
            }
            return stats
        }
    }

    static func transcodeRetrying(
        sourceURL: URL,
        optimizationProfile: TaptionEncodingOptimizationProfile,
        hasAudioOutput: Bool,
        expectedFrameCount: Int,
        sourceCodecLabel: String,
        startedAt: Date,
        progressEmitter: EncodingProgressEmitter,
        retryIncompleteAudioRun: Bool = false,
        initialClockFreeDecode: Bool = SW_ClockFreeDecode.isEnabled,
        retryDelayNanoseconds: UInt64 = 500_000_000,
        attempt: (
            _ playbackRate: Float,
            _ usesClockFreeDecode: Bool,
            _ onProgress: @escaping @Sendable (Double) -> Void
        ) async throws -> SW_AV1SoftwareTranscodeRunStats
    ) async throws -> SW_AV1SoftwareTranscodeRunStats {
        var playbackRate = requestedDecoderPlaybackRate(
            optimizationProfile: optimizationProfile,
            hasAudioOutput: hasAudioOutput,
            isProgramStream: TaptionVideoContainer.inferred(from: sourceURL) == .mpegProgramStream
        )
        var slowerRates = slowerDecoderPlaybackRates(below: playbackRate, hasAudioOutput: hasAudioOutput)
        // Slower playback distorts audio. Give a short paced run one fresh attempt at normal speed.
        if retryIncompleteAudioRun && hasAudioOutput { slowerRates = [1] }
        var canRetryWithoutFrames = true
        var usesClockFreeDecode = initialClockFreeDecode
        let progressAcrossAttempts = SW_ProgressAcrossAttempts()
        var keepOpenNoticeBegun = false
        defer {
            if keepOpenNoticeBegun {
                PlaybackClockKeepOpenNotice.end()
            }
        }

        while true {
            let attemptStartedAt = Date()
            if !usesClockFreeDecode, !keepOpenNoticeBegun {
                PlaybackClockKeepOpenNotice.begin()
                keepOpenNoticeBegun = true
            }
            do {
                return try await attempt(playbackRate, usesClockFreeDecode) { fraction in
                    let attemptFraction = min(max(fraction, 0.02), 0.99)
                    let normalizedFraction = min(max(progressAcrossAttempts.overall(attemptFraction), 0.02), 0.99)
                    let attemptElapsed = Date().timeIntervalSince(attemptStartedAt)
                    let remaining = attemptFraction > 0.02
                        ? max(0, attemptElapsed * (1 - attemptFraction) / attemptFraction)
                        : nil
                    progressEmitter.submit(TaptionEncodingProgress(
                        stage: .encoding,
                        fractionCompleted: normalizedFraction,
                        elapsedTime: Date().timeIntervalSince(startedAt),
                        estimatedRemainingTime: remaining,
                        currentFrame: Int64((Double(expectedFrameCount) * attemptFraction).rounded()),
                        totalFrames: Int64(expectedFrameCount)
                    ))
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch where usesClockFreeDecode && !SW_ClockFreeDecode.isOutOfStorage(error) {
                // The paced fallback must pass the same output checks.
                usesClockFreeDecode = false
                AppLogger.warning(
                    "Software \(sourceCodecLabel) clock-free decode failed; converting at the playback clock",
                    category: .encoding,
                    metadata: [
                        "source": sourceURL.lastPathComponent,
                        "error": error.localizedDescription
                    ]
                )
            } catch let error as NSError where canRetryWithoutFrames && isNoFrameDecodeTimeout(error) {
                canRetryWithoutFrames = false
                AppLogger.warning(
                    "Software \(sourceCodecLabel) decoder produced no frames; retrying with a fresh decoder",
                    category: .encoding,
                    metadata: ["source": sourceURL.lastPathComponent]
                )
            } catch let error as NSError where isCutShortVideo(error) && PlaybackClockKeepOpenNotice.retriesCutShortRun(
                slowerRateLeft: !slowerRates.isEmpty,
                wentToBackground: PlaybackClockKeepOpenNotice.wentToBackground
            ) {
                playbackRate = slowerRates.removeFirst()
                AppLogger.warning(
                    "Software \(sourceCodecLabel) video came out cut short; retrying with a fresh player",
                    category: .encoding,
                    metadata: [
                        "source": sourceURL.lastPathComponent,
                        "rate": String(format: "%.2f", playbackRate)
                    ]
                )
            }
            progressEmitter.submit(TaptionEncodingProgress(
                stage: .preparing,
                fractionCompleted: min(max(progressAcrossAttempts.startNextAttempt(), 0.02), 0.99),
                elapsedTime: Date().timeIntervalSince(startedAt),
                estimatedRemainingTime: nil
            ), force: true)
            if retryDelayNanoseconds > 0 {
                try await Task.sleep(nanoseconds: retryDelayNanoseconds)
            }
        }
    }

    private static func transcode(
        sourceURL: URL,
        configuration: SW_AV1HEVCTranscodeConfiguration,
        audioConfiguration: SW_AV1NativeAudioEncodingConfiguration?,
        sourceCodecLabel: String,
        playbackRate requestedPlaybackRate: Float,
        usesClockFreeDecode: Bool = false,
        minimumPictures: inout Int,
        progressHandler: @escaping (Double) -> Void
    ) async throws -> SW_AV1SoftwareTranscodeRunStats {
        let pipelineStartedAt = Date()
        AppLogger.info(
            "Software \(sourceCodecLabel) transcode pipeline starting",
            category: .encoding,
            metadata: ["source": sourceURL.lastPathComponent]
        )
        try FileManager.default.createDirectory(
            at: configuration.outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? FileManager.default.removeItem(at: configuration.outputURL)

        let writer = try AVAssetWriter(
            outputURL: configuration.outputURL,
            fileType: configuration.outputFileType
        )
        if writer.outputFileType == .mov {
            writer.metadata = await EncoderMovieMetadata.handoff(from: sourceURL)
        }
        let videoInput = VideoEncoding.offlineInput(
            settings: writerVideoOutputSettings(
                targetSize: configuration.targetSize,
                targetBitrate: configuration.targetBitrate,
                frameDuration: configuration.frameDuration,
                optimizationProfile: configuration.optimizationProfile,
                color: configuration.color
            ),
            transform: .identity,
            timescale: configuration.frameDuration.timescale
        )
        if configuration.optimizationProfile == .performance {
            videoInput.performsMultiPassEncodingIfSupported = false
        }

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: pixelBufferAttributes(size: configuration.targetSize)
        )
        let audioContext: SW_AV1AudioWriterContext?

        guard writer.canAdd(videoInput) else {
            AppLogger.error("Software \(sourceCodecLabel) writer could not add video input", category: .encoding)
            throw NSError(
                domain: "TaptionEncoder",
                code: -100,
                userInfo: [NSLocalizedDescriptionKey: "Failed to add the software \(sourceCodecLabel) H.265 video input."]
            )
        }
        writer.add(videoInput)

        if let audioConfiguration {
            try audioConfiguration.validateWriterChannelCount()
            let audioInput = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: audioConfiguration.writerOutputSettings
            )
            audioInput.expectsMediaDataInRealTime = true

            guard writer.canAdd(audioInput) else {
                AppLogger.error(
                    "Software \(sourceCodecLabel) writer could not add audio input",
                    category: .encoding
                )
                throw NSError(
                    domain: "TaptionEncoder",
                    code: -111,
                    userInfo: [NSLocalizedDescriptionKey: "Failed to add the bundled software audio input."]
                )
            }

            writer.add(audioInput)
            audioContext = try SW_AV1AudioWriterContext(
                writer: writer,
                audioInput: audioInput,
                configuration: audioConfiguration,
                maximumPendingSampleBufferCount: configuration.optimizationProfile
                    .softwareAudioPipelineDepth,
                backpressureSleepMicroseconds: configuration.optimizationProfile
                    .writerBackpressureSleepMicroseconds
            )
        } else {
            audioContext = nil
        }

        guard writer.startWriting() else {
            AppLogger.error(
                "Software \(sourceCodecLabel) writer failed to start",
                category: .encoding,
                metadata: ["error": writer.error?.localizedDescription ?? "unknown"]
            )
            throw writer.error ?? NSError(
                domain: "TaptionEncoder",
                code: -101,
                userInfo: [NSLocalizedDescriptionKey: "Failed to start the software \(sourceCodecLabel) H.265 writer."]
            )
        }
        writer.startSession(atSourceTime: .zero)
        // A throw from here on would leave the writer running on a half-written file. This defer runs after the
        // one below that stops the player, so nothing appends while the writer is cancelled.
        var didFinishWriting = false
        defer {
            if !didFinishWriting {
                writer.abandonUnfinishedOutput()
            }
        }

        let context = SW_AV1FrameWriterContext(
            writer: writer,
            videoInput: videoInput,
            adaptor: adaptor,
            targetSize: configuration.targetSize,
            decodeSize: configuration.decodeSize,
            clockwiseRotation: configuration.clockwiseRotation,
            scaleMode: configuration.scaleMode,
            frameDuration: configuration.frameDuration,
            expectedFrameCount: configuration.expectedFrameCount,
            // MPEG program stream timestamps may stop before the last reordered picture.
            limitsToExpectedFrameCount: configuration.limitsToExpectedFrameCount && configuration.sourceCodec != .mpeg2,
            allowsLegacyFrameHoldToPreserveDuration: configuration.allowsLegacyFrameHoldToPreserveDuration,
            sourceFrameDurationSeconds: configuration.sourceFrameDurationSeconds,
            progressFrameStride: configuration.optimizationProfile == .performance
                ? max(
                    1,
                    Int((0.5 / max(configuration.frameDuration.seconds, 0.001)).rounded())
                )
                : 1,
            maximumPendingFrameCount: configuration.optimizationProfile.softwareFramePipelineDepth,
            backpressureSleepMicroseconds: configuration.optimizationProfile.writerBackpressureSleepMicroseconds,
            progressHandler: progressHandler
        )
        let videoOpaque = Unmanaged.passRetained(context).toOpaque()
        let audioOpaque = audioContext.map { Unmanaged.passRetained($0).toOpaque() }
        defer {
            if let audioOpaque {
                Unmanaged<SW_AV1AudioWriterContext>.fromOpaque(audioOpaque).release()
            }
            Unmanaged<SW_AV1FrameWriterContext>.fromOpaque(videoOpaque).release()
        }
        let instance = try makeInstance()
        defer { libvlc_release(instance) }
        let media = try makeMedia(sourceURL: sourceURL, allowsAudio: audioContext != nil)
        defer { libvlc_media_release(media) }
        var preparedFeed: SW_ClockFreeDecodeFeed?
        if usesClockFreeDecode {
            let moduleLog = SW_VLCModuleLog()
            moduleLog.startReading(of: instance)
            defer { withExtendedLifetime(moduleLog) { libvlc_log_unset(instance) } }
            guard let firstPicture = try await pictureAtThePlaybackClock(
                .first,
                instance: instance,
                sourceURL: sourceURL,
                context: context,
                videoOpaque: videoOpaque,
                durationSeconds: configuration.duration.seconds
            ) else {
                throw SW_ClockFreeDecode.failure("No first picture at the playback clock.")
            }
            preparedFeed = SW_ClockFreeDecodeFeed(
                video: context,
                audio: audioContext,
                sourceFrameDurationSeconds: configuration.sourceFrameDurationSeconds,
                referenceFirstPicture: firstPicture,
                deinterlaces: SW_ClockFreeDecode.needsDeinterlacing(
                    configuration.sourceCodec, detected: moduleLog.deinterlaced
                ),
                sourceCodec: configuration.sourceCodec
            )
            guard preparedFeed != nil else {
                throw SW_ClockFreeDecode.failure("The first picture does not fit the output size.")
            }
        }
        let clockFreeFeed = preparedFeed
        if let clockFreeFeed {
            clockFreeFeed.startReadingLog(of: instance)
            libvlc_media_add_option(media, clockFreeFeed.streamOutputOption())
            libvlc_media_add_option(media, ":no-sout-spu")
        }
        defer {
            if let clockFreeFeed {
                withExtendedLifetime(clockFreeFeed) { libvlc_log_unset(instance) }
            }
        }
        guard let player = libvlc_media_player_new_from_media(instance, media) else {
            AppLogger.error("Software \(sourceCodecLabel) decoder player creation failed", category: .encoding)
            throw NSError(
                domain: "TaptionEncoder",
                code: -102,
                userInfo: [NSLocalizedDescriptionKey: "Failed to create the software \(sourceCodecLabel) decoder."]
            )
        }

        // `SW_VLCRepeatedPictureFilter` needs the playback clock, and asking for it on the video output thread could
        // wait on a player lock whose holder is waiting for that thread.
        let clockQueue = DispatchQueue(label: "com.taption.encoder.av1-software.clock")
        let clockTimer = usesClockFreeDecode ? nil : DispatchSource.makeTimerSource(queue: clockQueue)
        clockTimer?.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
        clockTimer?.setEventHandler {
            context.noteMediaTime(milliseconds: libvlc_media_player_get_time(player))
        }
        clockTimer?.resume()

        defer {
            context.requestCancellation()
            audioContext?.requestCancellation()
            clockTimer?.cancel()
            clockQueue.sync {}
            _ = libvlc_media_player_stop_async(player)
            waitForVLCQuiescence(player)
            libvlc_video_set_callbacks(player, nil, nil, nil, nil)
            libvlc_video_set_format_callbacks(player, nil, nil)
            clockFreeFeed?.releasePictures()
            context.clearDecodePool()
            libvlc_media_player_release(player)
        }

        if usesClockFreeDecode {
            guard clockFreeFeed != nil else {
                throw NSError(
                    domain: "TaptionEncoder",
                    code: SW_ClockFreeDecodeFeed.errorCode,
                    userInfo: [NSLocalizedDescriptionKey: "The clock-free decoder could not be set up."]
                )
            }
        } else {
            if configuration.sourceCodec == .mpeg2, SW_ClockFreeDecode.startsInterlaced(sourceURL) {
                _ = libvlc_video_set_deinterlace(player, 1, "blend")
            }
            libvlc_video_set_callbacks(
                player,
                av1SoftwareVLCLockCallback,
                av1SoftwareVLCUnlockCallback,
                av1SoftwareVLCDisplayCallback,
                videoOpaque
            )
            libvlc_video_set_format_callbacks(
                player,
                av1SoftwareVLCFormatCallback,
                av1SoftwareVLCCleanupCallback
            )
            if let audioContext, let audioOpaque {
                audioContext.playbackOrigin = { [weak context] in context?.playbackOriginMicroseconds }
                libvlc_audio_set_callbacks(
                    player,
                    av1SoftwareVLCAudioPlayCallback,
                    nil,
                    nil,
                    av1SoftwareVLCAudioFlushCallback,
                    av1SoftwareVLCAudioDrainCallback,
                    audioOpaque
                )
                "S16N".withCString { format in
                    libvlc_audio_set_format(
                        player,
                        format,
                        UInt32(audioContext.sampleRate),
                        UInt32(audioContext.channelCount)
                    )
                }
            }
        }

        guard libvlc_media_player_play(player) == 0 else {
            AppLogger.error("Software \(sourceCodecLabel) decoder failed to start playback", category: .encoding)
            throw NSError(
                domain: "TaptionEncoder",
                code: -103,
                userInfo: [NSLocalizedDescriptionKey: "Failed to start the software \(sourceCodecLabel) decoder."]
            )
        }

        let profilePlaybackRate = configuration.optimizationProfile.softwareVideoOnlyDecoderPlaybackRate
        let playbackRateStatus = requestedPlaybackRate != 1 && !usesClockFreeDecode
            ? libvlc_media_player_set_rate(player, requestedPlaybackRate)
            : 0
        let reportedPlaybackRate = libvlc_media_player_get_rate(player)
        AppLogger.info(
            "Software \(sourceCodecLabel) decoder playback rate configured",
            category: .encoding,
            metadata: [
                "profileRate": String(format: "%.2f", profilePlaybackRate),
                "requestedRate": String(format: "%.2f", requestedPlaybackRate),
                "reportedRate": String(format: "%.2f", reportedPlaybackRate),
                "accepted": "\(playbackRateStatus == 0)",
                "limitedByAudioPreservation": "\(audioContext != nil && profilePlaybackRate > 1)",
                "clockFree": "\(usesClockFreeDecode)"
            ]
        )

        let startUptime = ProcessInfo.processInfo.systemUptime
        var stopRequested = false
        var sawAnyFrame = false
        var lastObservedFrameCount = 0
        var lastObservedAudioSampleCount: Int64 = 0
        var lastFrameProgressUptime = startUptime
        var expectedFrameReachedUptime: TimeInterval?

        while true {
            try throwIfCancelled()

            if let error = context.snapshotError() {
                throw error
            }
            if let error = audioContext?.snapshotError() {
                throw error
            }
            if let error = clockFreeFeed?.snapshotError() {
                throw error
            }

            let frameCount = context.currentFrameCount
            if frameCount > 0 {
                sawAnyFrame = true
            }
            if frameCount != lastObservedFrameCount {
                lastObservedFrameCount = frameCount
                lastFrameProgressUptime = ProcessInfo.processInfo.systemUptime
            }
            // Without the clock the sound is decoded on its own thread and may still be behind the picture, so
            // sound still arriving is progress too, and the sound must cover the picture before it counts as done.
            let audioSampleCountNow = audioContext?.metricsSnapshot().sampleCount ?? 0
            if usesClockFreeDecode, audioSampleCountNow != lastObservedAudioSampleCount {
                lastObservedAudioSampleCount = audioSampleCountNow
                lastFrameProgressUptime = ProcessInfo.processInfo.systemUptime
            }
            let clockFreeSoundCoversThePicture = usesClockFreeDecode
                && SW_ClockFreeDecode.soundCoversThePicture(
                    audioSampleCount: audioSampleCountNow,
                    audioSampleRate: audioContext?.sampleRate ?? 0,
                    durationSeconds: configuration.duration.seconds
                )

            let audioDidDrainNow = audioContext?.didDrain ?? true
            let audioDidWriteSamplesNow = audioContext?.didWriteAnySamples ?? true
            if configuration.limitsToExpectedFrameCount,
               context.didReachExpectedFrameCount {
                let now = ProcessInfo.processInfo.systemUptime
                if expectedFrameReachedUptime == nil {
                    expectedFrameReachedUptime = now
                }
                let waitedForAudio = now - (expectedFrameReachedUptime ?? now)
                // Without the clock there is no wall-time wait: a sound shorter than the picture is waited out to
                // the end of the stream, which comes quickly.
                let audioReadyForStop = usesClockFreeDecode
                    ? audioContext == nil || audioDidDrainNow || clockFreeSoundCoversThePicture
                    : audioContext == nil
                        || audioDidWriteSamplesNow
                        || audioDidDrainNow
                        || waitedForAudio > max(2.0, configuration.frameDuration.seconds * 12)
                if audioReadyForStop,
                   !stopRequested {
                    stopRequested = true
                    _ = libvlc_media_player_stop_async(player)
                }
            }

            let state = libvlc_media_player_get_state(player)
            if usesClockFreeDecode, state == libvlc_Stopped {
                // The stream output has handed over everything it will; no audio output reports the drain.
                audioContext?.markDrained()
            }
            if sawAnyFrame {
                let audioDidDrain = audioDidDrainNow
                let audioDidWriteSamples = audioDidWriteSamplesNow
                let playbackPosition = libvlc_media_player_get_position(player)
                let playbackTimeMilliseconds = libvlc_media_player_get_time(player)
                let playbackTimeSeconds = playbackTimeMilliseconds > 0
                    ? Double(playbackTimeMilliseconds) / 1000.0
                    : 0
                let idleDuration = ProcessInfo.processInfo.systemUptime - lastFrameProgressUptime
                let settleDuration = max(1.0, configuration.frameDuration.seconds * 12)
                let stallDuration = max(8.0, configuration.frameDuration.seconds * 180)
                let audioNoSampleWaitExceeded = audioContext != nil
                    && !audioDidWriteSamples
                    && idleDuration > max(2.0, settleDuration)
                let audioReadyToFinish = usesClockFreeDecode
                    ? audioDidDrain || clockFreeSoundCoversThePicture
                    : audioDidDrain || (audioDidWriteSamples && idleDuration > settleDuration)
                // A stopped player hands nothing more over, so only what is already on its way is waited for.
                if state == libvlc_Stopped, idleDuration > stoppedSettleSeconds {
                    break
                }
                if (state == libvlc_Stopped || state == libvlc_Stopping),
                   (audioReadyToFinish || audioNoSampleWaitExceeded),
                   idleDuration > max(0.5, configuration.frameDuration.seconds * 6) {
                    break
                }
                if stopRequested,
                   (audioReadyToFinish || audioNoSampleWaitExceeded),
                   idleDuration > settleDuration {
                    break
                }
                if configuration.limitsToExpectedFrameCount {
                    let isNearPlaybackEnd = playbackPosition >= 0.995
                        || playbackTimeSeconds >= max(configuration.duration.seconds - 0.25, 0)
                    if isNearPlaybackEnd,
                       (audioReadyToFinish || audioNoSampleWaitExceeded),
                       idleDuration > max(0.5, configuration.frameDuration.seconds * 6) {
                        break
                    }
                }
                if idleDuration > stallDuration {
                    if !stopRequested {
                        AppLogger.warning(
                            "Software \(sourceCodecLabel) decoder stopped producing frames; finalizing partial decoded stream",
                            category: .encoding,
                            metadata: [
                                "source": sourceURL.lastPathComponent,
                                "frames": "\(frameCount)",
                                "idleSeconds": String(format: "%.2f", idleDuration)
                            ]
                        )
                        stopRequested = true
                        _ = libvlc_media_player_stop_async(player)
                    } else {
                        break
                    }
                }
            }

            if state == libvlc_Error {
                AppLogger.error(
                    "Software \(sourceCodecLabel) decoder entered error state",
                    category: .encoding,
                    metadata: ["source": sourceURL.lastPathComponent]
                )
                throw NSError(
                    domain: "TaptionEncoder",
                    code: -104,
                    userInfo: [NSLocalizedDescriptionKey: "Software \(sourceCodecLabel) decoding failed."]
                )
            }

            if !sawAnyFrame,
               ProcessInfo.processInfo.systemUptime - startUptime > 12 {
                AppLogger.error(
                    "Software \(sourceCodecLabel) decoder produced no frames before timeout",
                    category: .encoding,
                    metadata: ["source": sourceURL.lastPathComponent]
                )
                throw NSError(
                    domain: "TaptionEncoder",
                    code: -105,
                    userInfo: [NSLocalizedDescriptionKey: "Software \(sourceCodecLabel) decoding did not produce frames."]
                )
            }

            try await Task.sleep(
                nanoseconds: configuration.optimizationProfile
                    .softwareDecodePollingIntervalNanoseconds
            )
        }

        if let error = context.snapshotError() {
            AppLogger.error(
                "Software \(sourceCodecLabel) writer context reported error",
                category: .encoding,
                metadata: ["error": error.localizedDescription]
            )
            throw error
        }
        if let error = audioContext?.snapshotError() {
            AppLogger.error(
                "Software audio writer context reported error",
                category: .encoding,
                metadata: ["error": error.localizedDescription]
            )
            throw error
        }

        if usesClockFreeDecode, let clockFreeFeed {
            clockFreeFeed.flushLastMPEGPicture()
            // Stopped early at the frame limit, the end of the file was never asked for.
            let reachedTheEndOfTheFile = !stopRequested
            switch clockFreeFeed.videoPacketizer {
            case nil:
                throw SW_ClockFreeDecode.failure("libvlc did not say how the video is packetized.")
            case "copy" where reachedTheEndOfTheFile:
                guard libvlc_media_player_get_state(player) == libvlc_Stopped,
                      let lastPicture = try await pictureAtThePlaybackClock(
                          .last,
                          instance: instance,
                          sourceURL: sourceURL,
                          context: context,
                          videoOpaque: videoOpaque,
                          durationSeconds: configuration.duration.seconds
                      ) else {
                    throw SW_ClockFreeDecode.failure("The last picture could not be fetched.")
                }
                context.appendDecodedPixelBuffer(lastPicture)
            default:
                break
            }
        }
        if usesClockFreeDecode {
            // libvlc reports a dropped deinterlaced picture only at end-of-stream. The writer has already
            // committed later pictures, so a lost first picture cannot be inserted in order here. Retry the
            // whole file at the playback clock; interlaced files with no loss retain the fast path.
            if let clockFreeFeed, clockFreeFeed.deinterlaces, clockFreeFeed.lostPictureCount > 0 {
                // Single-rate deinterlacing reports the missing first picture at EOF.
                // Carry only real pictures into the paced retry, never held timeline slots.
                if configuration.sourceCodec == .mpeg2, configuration.preservesFrameRate {
                    // A filter startup loss can also be the extra display of the first
                    // picture. Never demand a synthetic frame beyond the source estimate.
                    let decoded = clockFreeFeed.decodedPictureCount
                    minimumPictures = decoded + (configuration.expectedFrameCount > decoded ? 1 : 0)
                }
                throw SW_ClockFreeDecode.failure("The stream output dropped a deinterlaced picture.")
            }
            try SW_ClockFreeDecode.validate(
                // A Theora file marks a repeated frame with an empty packet, which decodes to no picture; the
                // picture before it is held over that slot, so the held frames count as covered.
                decodedPictureCount: (clockFreeFeed?.decodedPictureCount ?? 0) + (clockFreeFeed?.heldFrameCount ?? 0),
                expectedFrameCount: configuration.expectedFrameCount,
                frameDurationSeconds: configuration.frameDuration.seconds,
                sourceFrameDurationSeconds: configuration.sourceFrameDurationSeconds,
                audioSampleCount: audioContext?.metricsSnapshot().sampleCount,
                audioSampleRate: audioContext?.sampleRate,
                durationSeconds: configuration.duration.seconds
            )
            SW_ClockFreeDecode.noteCompletedRun()
            AppLogger.info(
                "Software \(sourceCodecLabel) decoded without the playback clock",
                category: .encoding,
                metadata: [
                    "source": sourceURL.lastPathComponent,
                    "pictures": "\(clockFreeFeed?.decodedPictureCount ?? 0)",
                    "heldFrames": "\(clockFreeFeed?.heldFrameCount ?? 0)",
                    "deinterlaced": "\(clockFreeFeed?.deinterlaces ?? false)",
                    "lostPictures": "\(clockFreeFeed?.lostPictureCount ?? 0)",
                    "stoppedAtFrameLimit": "\(stopRequested)",
                    "color": clockFreeFeed?.colorConversionDescription ?? "none",
                    "packetizer": clockFreeFeed?.videoPacketizer ?? "unknown",
                    "startLead": clockFreeFeed?.startLeadDescription ?? "none",
                    "expectedFrames": "\(configuration.expectedFrameCount)"
                ]
            )
        }
        if !usesClockFreeDecode, let audioContext {
            AppLogger.info(
                "Software \(sourceCodecLabel) clocked decode sound start",
                category: .encoding,
                metadata: ["source": sourceURL.lastPathComponent, "startLead": audioContext.startLeadDescription]
            )
        }
        try context.finishVideoInput()
        try audioContext?.finishAudioInput()
        let finishStartedAt = Date()
        try await finishWriter(writer)
        didFinishWriting = true
        let finishDuration = Date().timeIntervalSince(finishStartedAt)
        let videoMetrics = context.metricsSnapshot()
        let audioMetrics = audioContext?.metricsSnapshot()
        try checkPictureFloor(written: videoMetrics.frameCount, minimum: minimumPictures, output: configuration.outputURL)
        if configuration.limitsToExpectedFrameCount {
            try await rejectCutShortVideo(
                sourceURL: sourceURL,
                configuration: configuration,
                writtenFrameCount: videoMetrics.frameCount,
                latestNewPictureSeconds: context.latestNewPictureSeconds
            )
        }
        AppLogger.info(
            "Software \(sourceCodecLabel) transcode pipeline completed",
            category: .encoding,
            metadata: [
                "source": sourceURL.lastPathComponent,
                "output": configuration.outputURL.lastPathComponent,
                "frames": "\(videoMetrics.frameCount)",
                "videoBackpressureWaits": "\(videoMetrics.backpressureWaitCount)",
                "audioSampleBuffers": "\(audioMetrics?.sampleBufferCount ?? 0)"
            ]
        )
        return SW_AV1SoftwareTranscodeRunStats(
            outputAudioTrackCount: audioContext?.didWriteAnySamples == true ? 1 : 0,
            frameCount: videoMetrics.frameCount,
            videoBackpressureWaitCount: videoMetrics.backpressureWaitCount,
            videoBackpressureWaitMicroseconds: videoMetrics.backpressureWaitMicroseconds,
            audioSampleBufferCount: audioMetrics?.sampleBufferCount ?? 0,
            audioSampleCount: audioMetrics?.sampleCount ?? 0,
            audioBackpressureWaitCount: audioMetrics?.backpressureWaitCount ?? 0,
            audioBackpressureWaitMicroseconds: audioMetrics?.backpressureWaitMicroseconds ?? 0,
            finishDurationMilliseconds: TaptionEncodingPerformanceTrace.milliseconds(finishDuration),
            totalDurationMilliseconds: TaptionEncodingPerformanceTrace.milliseconds(
                Date().timeIntervalSince(pipelineStartedAt)
            )
        )
    }

    /// Fails the conversion, and removes the file, when the picture is missing its end or much of its middle.
    static func checkPictureFloor(written: Int, minimum: Int, output: URL) throws {
        guard written < minimum else { return }
        try? FileManager.default.removeItem(at: output)
        throw NSError(domain: "TaptionEncoder", code: -120, userInfo: [
            NSLocalizedDescriptionKey: "Incomplete video (\(written) frames, expected at least \(minimum))."
        ])
    }

    private static func rejectCutShortVideo(
        sourceURL: URL,
        configuration: SW_AV1HEVCTranscodeConfiguration,
        writtenFrameCount: Int,
        latestNewPictureSeconds: Double
    ) async throws {
        var videoTrackSeconds: Double?
        do {
            let tracks = try await AVURLAsset(url: sourceURL).loadTracks(withMediaType: .video)
            if let track = tracks.first {
                videoTrackSeconds = AVIOpenDMLHeader.correctedDuration(
                    try await track.load(.timeRange).duration.seconds,
                    sourceURL: sourceURL
                )
            }
        } catch {
            // AVFoundation cannot open most containers on this path.
            AppLogger.info(
                "Source video track length unavailable",
                category: .encoding,
                metadata: ["source": sourceURL.lastPathComponent, "error": error.localizedDescription]
            )
        }
        try throwIfCancelled()

        let sourceSeconds = SW_FrameTiming.sourceVideoSeconds(
            containerSeconds: configuration.duration.seconds,
            videoTrackSeconds: videoTrackSeconds ?? configuration.silentVideoEnd,
            sourceHasAudio: configuration.sourceHasAudio,
            latestNewPictureEndSeconds: latestNewPictureSeconds + configuration.sourceFrameDurationSeconds
        )
        let writtenSeconds = Double(writtenFrameCount) * configuration.frameDuration.seconds
        guard SW_FrameTiming.isVideoCutShort(writtenSeconds: writtenSeconds, sourceSeconds: sourceSeconds) else {
            return
        }

        let written = String(format: "%.1f", writtenSeconds)
        let expected = String(format: "%.1f", sourceSeconds)
        AppLogger.error(
            "Software video came out shorter than its source",
            category: .encoding,
            metadata: [
                "source": sourceURL.lastPathComponent,
                "frames": "\(writtenFrameCount)",
                "writtenSeconds": written,
                "sourceSeconds": expected
            ]
        )
        try? FileManager.default.removeItem(at: configuration.outputURL)
        throw NSError(
            domain: "TaptionEncoder",
            code: -120,
            userInfo: [
                NSLocalizedDescriptionKey: PlaybackClockKeepOpenNotice.cutShortMessage(
                    written: written,
                    expected: expected,
                    inBackground: PlaybackClockKeepOpenNotice.isActive && PlaybackClockKeepOpenNotice.wentToBackground
                )
            ]
        )
    }

    /// The first or the last picture of the file as the clocked decode shows it, from a short playback.
    ///
    /// The first one is what the clock-free decode is checked against before it is trusted. The last one is the
    /// picture that decode cannot give when the video goes through libvlc's `copy` packetizer; playing the last
    /// second at the clock gives exactly that picture.
    private static func pictureAtThePlaybackClock(
        _ which: SW_ClockFreeDecode.CapturedPicture,
        instance: OpaquePointer,
        sourceURL: URL,
        context: SW_AV1FrameWriterContext,
        videoOpaque: UnsafeMutableRawPointer,
        durationSeconds: Double
    ) async throws -> CVPixelBuffer? {
        let media = try makeMedia(sourceURL: sourceURL, allowsAudio: false)
        defer { libvlc_media_release(media) }
        if which == .last {
            guard durationSeconds.isFinite, durationSeconds > 0 else {
                return nil
            }
            let startSeconds = max(durationSeconds - SW_ClockFreeDecode.lastPicturePlaybackSeconds, 0)
            libvlc_media_add_option(media, String(format: ":start-time=%.3f", startSeconds))
        }
        guard let player = libvlc_media_player_new_from_media(instance, media) else {
            return nil
        }
        context.setPictureCapture(which)
        libvlc_video_set_callbacks(
            player,
            av1SoftwareVLCLockCallback,
            av1SoftwareVLCUnlockCallback,
            av1SoftwareVLCDisplayCallback,
            videoOpaque
        )
        libvlc_video_set_format_callbacks(player, av1SoftwareVLCFormatCallback, av1SoftwareVLCCleanupCallback)
        defer {
            _ = libvlc_media_player_stop_async(player)
            waitForVLCQuiescence(player)
            libvlc_video_set_callbacks(player, nil, nil, nil, nil)
            libvlc_video_set_format_callbacks(player, nil, nil)
            libvlc_media_player_release(player)
            context.setPictureCapture(nil)
        }
        guard libvlc_media_player_play(player) == 0 else {
            return nil
        }

        let startedAt = ProcessInfo.processInfo.systemUptime
        let timeoutSeconds = SW_ClockFreeDecode.capturedPictureTimeoutSeconds(for: which)
        var wasActive = false
        defer {
            if ProcessInfo.processInfo.systemUptime - startedAt >= timeoutSeconds {
                AppLogger.warning(
                    "No \(which) picture at the playback clock within \(Int(timeoutSeconds)) s",
                    category: .encoding,
                    metadata: ["source": sourceURL.lastPathComponent]
                )
            }
        }
        while ProcessInfo.processInfo.systemUptime - startedAt < timeoutSeconds {
            try throwIfCancelled()
            let state = libvlc_media_player_get_state(player)
            if state == libvlc_Error {
                return nil
            }
            if which == .first, let picture = context.capturedPicture {
                return picture
            }
            if state == libvlc_Playing {
                wasActive = true
                // A file that cannot be sought plays from its start, which is the clocked decode all over.
                if which == .last, !libvlc_media_player_is_seekable(player) {
                    return nil
                }
            }
            if state == libvlc_Stopped, wasActive {
                return context.capturedPicture
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        return nil
    }

    private static func throwIfCancelled() throws {
        if Task.isCancelled {
            throw CancellationError()
        }
    }

    static func isCutShortVideo(_ error: NSError) -> Bool {
        error.domain == "TaptionEncoder" && error.code == -120
    }

    private static func isNoFrameDecodeTimeout(_ error: NSError) -> Bool {
        error.domain == "TaptionEncoder" && error.code == -105
    }

    private static func writerVideoOutputSettings(
        targetSize: CGSize,
        targetBitrate: Int,
        frameDuration: CMTime,
        optimizationProfile: TaptionEncodingOptimizationProfile,
        color: TaptionColorDescription
    ) -> [String: Any] {
        let width = Int(max(targetSize.width.rounded(), 2))
        let height = Int(max(targetSize.height.rounded(), 2))
        var compressionProperties = VideoEncoding.compression(
            codec: .hevc, tenBit: false, bitrate: targetBitrate, includeProfile: false
        )
        if optimizationProfile == .performance {
            let fps = frameDuration.seconds > 0 ? Int((1.0 / frameDuration.seconds).rounded()) : 30
            compressionProperties[AVVideoExpectedSourceFrameRateKey] = min(max(fps, 1), 240)
            compressionProperties[AVVideoAllowFrameReorderingKey] = false
            compressionProperties[AVVideoMaxKeyFrameIntervalKey] = min(max(fps, 1), 240)
        }
        TaptionHEVCWriterPerformanceHints.apply(
            to: &compressionProperties,
            optimizationProfile: optimizationProfile
        )
        var outputSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compressionProperties
        ]
        if let colorProperties = SW_AV1HEVCWriterColorProperties.make(for: color) {
            outputSettings[AVVideoColorPropertiesKey] = colorProperties
        }
        return outputSettings
    }

    private static func pixelBufferAttributes(size: CGSize) -> [String: Any] {
        [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(max(size.width.rounded(), 2)),
            kCVPixelBufferHeightKey as String: Int(max(size.height.rounded(), 2)),
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ]
    }

    private static func finishWriter(_ writer: AVAssetWriter) async throws {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting {
                continuation.resume()
            }
        }

        guard writer.status == .completed,
              FileManager.default.fileExists(atPath: writer.outputURL.path) else {
            throw writer.error ?? NSError(
                domain: "TaptionEncoder",
                code: -110,
                userInfo: [NSLocalizedDescriptionKey: "Software AV1 H.265 output was not finalized."]
            )
        }
    }

    /// A transcode has to receive every frame, however long the writer takes. VLC plays against a clock and
    /// drops what arrives late; the video output reads that choice from the instance, not from the media, so the
    /// two `no-…` flags have to be here.
    static let decoderInstanceArguments = [
        "--no-video-title-show",
        "--no-snapshot-preview",
        "--avcodec-hw=none",
        "--no-drop-late-frames",
        "--no-skip-frames"
    ]

    private static func makeInstance() throws -> OpaquePointer {
        let cArguments = decoderInstanceArguments.map { strdup($0) }
        defer {
            for pointer in cArguments {
                free(pointer)
            }
        }

        let opaqueArguments = cArguments.map { UnsafePointer<CChar>($0) }
        let instance = opaqueArguments.withUnsafeBufferPointer { buffer -> OpaquePointer? in
            libvlc_new(Int32(buffer.count), buffer.baseAddress)
        }
        guard let instance else {
            throw NSError(
                domain: "TaptionEncoder",
                code: -106,
                userInfo: [NSLocalizedDescriptionKey: "Failed to initialize the software AV1 decoder."]
            )
        }
        return instance
    }

    private static func makeMedia(sourceURL: URL, allowsAudio: Bool) throws -> OpaquePointer {
        let media: OpaquePointer?
        if sourceURL.isFileURL {
            media = sourceURL.path.withCString { libvlc_media_new_path($0) }
        } else {
            media = sourceURL.absoluteString.withCString { libvlc_media_new_location($0) }
        }

        guard let media else {
            throw NSError(
                domain: "TaptionEncoder",
                code: -107,
                userInfo: [NSLocalizedDescriptionKey: "Failed to open the AV1 source in the software decoder."]
            )
        }

        if !allowsAudio {
            libvlc_media_add_option(media, ":no-audio")
        }
        switch sourceURL.pathExtension.lowercased() {
        case "h261":
            libvlc_media_add_option(media, ":demux=avformat")
            libvlc_media_add_option(media, ":avformat-format=h261")
        case "vc1":
            libvlc_media_add_option(media, ":demux=avformat")
            libvlc_media_add_option(media, ":avformat-format=vc1")
        default:
            // libvlc's own Ogg demuxer never hands over the last audio page, about a second of sound.
            if [.mpegProgramStream, .ogg].contains(TaptionVideoContainer.inferred(from: sourceURL)) {
                libvlc_media_add_option(media, ":demux=avformat")
            }
        }
        libvlc_media_add_option(media, ":no-sub-autodetect-file")
        libvlc_media_add_option(media, ":no-snapshot-preview")
        libvlc_media_add_option(media, ":avcodec-hw=none")
        libvlc_media_add_option(media, ":no-drop-late-frames")
        libvlc_media_add_option(media, ":no-skip-frames")
        return media
    }

    private static func waitForVLCQuiescence(_ player: OpaquePointer) {
        let deadline = ProcessInfo.processInfo.systemUptime + 2.5
        while ProcessInfo.processInfo.systemUptime < deadline {
            let state = libvlc_media_player_get_state(player)
            if state == libvlc_Stopped || state == libvlc_Error {
                return
            }
            usleep(20_000)
        }
    }
}

/// Count displayed VP8 pictures independently of playback speed and audio duration.
/// Read block headers only. An invisible alternate reference is not a displayed frame.
enum SW_VP8FrameAudit {
    private enum Invalid: Error { case unsupported }

    // WebM VP9 puts invisible references in invisible blocks or in the same
    // superframe as one displayed picture. Do not use the VP8 show_frame bit.
    static func visibleVP9Blocks(_ url: URL) throws -> Int? {
        do { return try sourceCount(url, vp9: true) }
        catch Invalid.unsupported { return nil }
    }

    static func sourceCount(_ url: URL, vp9: Bool = false) throws -> Int {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let end = try file.seekToEnd()
        var position: UInt64 = 0
        var start: UInt64 = 0
        var buffer = Data()
        func byte(_ limit: UInt64) throws -> Int {
            guard position < limit else { throw Invalid.unsupported }
            if position - start >= UInt64(buffer.count) {
                try Task.checkCancellation()
                try file.seek(toOffset: position)
                start = position
                buffer = try file.read(upToCount: 65536) ?? Data()
                guard !buffer.isEmpty else { throw Invalid.unsupported }
            }
            defer { position += 1 }
            return Int(buffer[Int(position - start)])
        }
        func vint(_ limit: UInt64, id: Bool = false) throws -> Int {
            let first = try byte(limit)
            guard first > 0 else { throw Invalid.unsupported }
            let extra = UInt8(first).leadingZeroBitCount
            guard !id || extra < 4 else { throw Invalid.unsupported }
            var value = id ? first : first ^ (128 >> extra)
            for _ in 0..<extra { value = value << 8 | (try byte(limit)) }
            return !id && value == (1 << (7 * (extra + 1))) - 1 ? -1 : value
        }
        var video: Int?
        var count = 0
        func scan(_ parent: Int, _ limit: UInt64) throws {
            var track = 0
            var matchesCodec = false
            while position < limit {
                let id = try vint(limit, id: true)
                let size = try vint(limit)
                guard size >= 0 || (parent == 0 && id == 0x18538067) else { throw Invalid.unsupported }
                guard size < 0 || UInt64(size) <= limit - position else { throw Invalid.unsupported }
                let next = size < 0 ? limit : position + UInt64(size)
                switch (parent, id) {
                case (0, 0x18538067), (0x18538067, 0x1654AE6B), (0x1654AE6B, 0xAE),
                     (0x18538067, 0x1F43B675), (0x1F43B675, 0xA0):
                    try scan(id, next)
                case (0xAE, 0xD7):
                    guard size <= 7 else { throw Invalid.unsupported }
                    while position < next { track = track << 8 | (try byte(next)) }
                case (0xAE, 0x86) where size == 5:
                    matchesCodec = try (0..<5).map { _ in UInt8(try byte(next)) } == Array((vp9 ? "V_VP9" : "V_VP8").utf8)
                case (0x1F43B675, 0xA3), (0xA0, 0xA1):
                    guard let video else { throw Invalid.unsupported }
                    if try vint(next) == video {
                        _ = try byte(next)
                        _ = try byte(next)
                        let flags = try byte(next)
                        guard flags & 6 == 0 else { throw Invalid.unsupported }
                        if flags & 8 == 0 {
                            let header = try byte(next)
                            if vp9 || header & 16 != 0 { count += 1 }
                        }
                    }
                default: break
                }
                position = next
            }
            if matchesCodec {
                guard video == nil, track > 0 else { throw Invalid.unsupported }
                video = track
            }
        }
        try scan(0, end)
        guard count > 0 else { throw Invalid.unsupported }
        return count
    }

    static func verify(_ url: URL, expected: Int) async throws {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw Invalid.unsupported }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Invalid.unsupported }
        reader.add(output)
        guard reader.startReading() else { throw Invalid.unsupported }
        defer { reader.cancelReading() }
        var actual = 0
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            actual += CMSampleBufferGetNumSamples(sample)
        }
        guard reader.status == .completed, actual == expected else {
            throw NSError(domain: "TaptionEncoder", code: -120, userInfo: [
                NSLocalizedDescriptionKey: "Incomplete video (\(actual)/\(expected) frames)."
            ])
        }
    }
}

/// Count display packets, including empty Theora repeats, independently of VLC's duration estimate.
/// Only use a complete single video stream. Audio pages can be interleaved with continued packets.
enum SW_OggFrameAudit {
    static func sourceCount(_ url: URL, codec: TaptionVideoCodec) throws -> Int? {
        guard codec == .theora || codec == .vp8 else { return nil }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let theora: [UInt8] = [0x80] + Array("theora".utf8)
        let vp8: [UInt8] = Array("OVP80".utf8) + [1]
        var serial: UInt32?
        var sequence: UInt32 = 0
        var ended = false
        var packet = 0
        var firstByte: UInt8?
        var pictures = 0
        while let page = try file.read(upToCount: 27), !page.isEmpty {
            try Task.checkCancellation()
            guard page.count == 27, page.starts(with: [79, 103, 103, 83, 0]) else { return nil }
            let segments = Int(page[26])
            let lace = segments == 0 ? Data() : (try file.read(upToCount: segments) ?? Data())
            guard lace.count == segments else { return nil }
            let length = lace.reduce(0) { $0 + Int($1) }
            let body = length == 0 ? Data() : (try file.read(upToCount: length) ?? Data())
            guard body.count == length else { return nil }
            let id = page[14..<18].reversed().reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            if page[5] & 2 != 0 {
                // A mixed Theora/VP8 chain has no single frame count for the selected codec.
                let isTheora = body.starts(with: theora)
                if isTheora || body.starts(with: vp8) {
                    guard serial == nil, isTheora == (codec == .theora) else { return nil }
                    serial = id
                }
            }
            guard id == serial else { continue }
            guard !ended, (page[5] & 1 != 0) == (firstByte != nil),
                  page[18..<22].reversed().reduce(UInt32(0), { ($0 << 8) | UInt32($1) }) == sequence else { return nil }
            sequence &+= 1
            var offset = 0
            for size in lace {
                if firstByte == nil, size > 0 { firstByte = body[offset] }
                offset += Int(size)
                guard size < 255 else { continue }
                if codec == .theora {
                    if packet >= 3 { pictures += 1 }
                } else if packet > 0, let firstByte, firstByte & 0x10 != 0 {
                    // The optional OVP80 comment starts with 0x4f and has no show_frame bit.
                    pictures += 1
                }
                firstByte = nil
                packet += 1
            }
            ended = page[5] & 4 != 0
        }
        return ended && firstByte == nil && pictures > 0 ? pictures : nil
    }
}
