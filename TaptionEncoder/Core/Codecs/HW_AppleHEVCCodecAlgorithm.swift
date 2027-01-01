@preconcurrency import AVFoundation
import BokkiEncoderCore
import AudioToolbox
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import VideoToolbox

/// The offline hardware-encode speed settings. They are the shared encoder core's now
/// (`BokkiEncoderCore.EncoderPerformanceHints`, the one copy BOKKI Editor and FINALiER also read); what stays here is
/// this app's rule for when to use them: only the performance profile.
enum TaptionHEVCWriterPerformanceHints {
    static let prioritizeEncodingSpeedKey = EncoderPerformanceHints.prioritizeEncodingSpeedKey
    static let realTimeKey = EncoderPerformanceHints.realTimeKey
    static let maximizePowerEfficiencyKey = EncoderPerformanceHints.maximizePowerEfficiencyKey
    static let sourceFrameCountKey = EncoderPerformanceHints.sourceFrameCountKey

    static func apply(
        to compressionProperties: inout [String: Any],
        optimizationProfile: TaptionEncodingOptimizationProfile,
        sourceFrameCount: Int? = nil
    ) {
        guard optimizationProfile == .performance else { return }
        EncoderPerformanceHints.apply(to: &compressionProperties, sourceFrameCount: sourceFrameCount)
    }
}

enum EncoderMovieMetadata {
    /// Software decoders can open files AVFoundation cannot inspect. Carry only the
    /// three handoff tags on routes which previously wrote no movie metadata.
    static func handoff(from url: URL) async -> [AVMetadataItem] {
        guard let items = try? await AVURLAsset(url: url).load(.metadata) else { return [] }
        let keys = [VideoEncoding.captureIdentifier, VideoEncoding.lookIdentifier, VideoEncoding.referenceIdentifier]
        return await VideoEncoding.renderedCameraMetadata(items.filter { item in
            item.identifier.map(keys.contains) ?? false
        })
    }
}

enum HW_AppleHEVCCodecAlgorithm {
    static func shouldRetryProResInSoftware(_ codec: TaptionVideoCodec, error: NSError) -> Bool {
        codec == .proRes && error.domain == AVFoundationErrorDomain
            && error.code == AVError.Code.operationNotSupportedForAsset.rawValue
    }

    struct Selection {
        var mode: TaptionEncoderMode
        var backend: TaptionEncodingBackend
    }

    static var nativeSourceCodecs: [TaptionVideoCodec] {
        TaptionCodecRegistry.appleNativeHEVCHardwareSourceCodecs
            + TaptionCodecRegistry.appleNativeHEVCSoftwareSourceCodecs
    }

    static var nativeDescriptors: [TaptionCodecAlgorithmDescriptor] {
        TaptionCodecRegistry.appleNativeHEVCHardwareAlgorithmDescriptors
            + TaptionCodecRegistry.appleNativeHEVCSoftwareAlgorithmDescriptors
    }

    static func selectedMode(for requestedMode: TaptionEncoderMode) -> Selection {
        if hasHardwareHEVCEncoder {
            return Selection(mode: .hardware, backend: .appleVideoToolbox)
        }

        switch requestedMode {
        case .automatic, .hardware, .software:
            return Selection(mode: .software, backend: .appleAVAssetExport)
        }
    }

    static var hasHardwareHEVCEncoder: Bool {
        var encoderList: CFArray?
        guard VTCopyVideoEncoderList(nil, &encoderList) == noErr,
              let encoders = encoderList as? [[CFString: Any]] else {
            return false
        }

        return encoders.contains { encoder in
            guard let codecNumber = encoder[kVTVideoEncoderList_CodecType] as? NSNumber,
                  UInt32(truncating: codecNumber) == kCMVideoCodecType_HEVC else {
                return false
            }
            return (encoder[kVTVideoEncoderList_IsHardwareAccelerated] as? Bool) == true
        }
    }

    static func selectHEVCPreset(for asset: AVAsset) throws -> String {
        let compatiblePresets = AVAssetExportSession.exportPresets(compatibleWith: asset)
        let candidates = [
            AVAssetExportPresetHEVCHighestQuality,
            AVAssetExportPresetHEVC3840x2160,
            AVAssetExportPresetHEVC1920x1080
        ]

        guard let preset = candidates.first(where: { compatiblePresets.contains($0) }) else {
            throw TaptionVideoCoreError.compatibleHEVCPresetUnavailable
        }
        return preset
    }

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try validate(request: request)
        if [.jpeg, .jpegXL].contains(request.route.sourceCodec) {
            return try await transcodeAppleNativeStillImageVideo(
                request: request,
                progress: progress
            )
        }
        let optimizationProfile = request.options.outputPolicy.advancedOptions.optimizationProfile
            ?? .balanced
        if optimizationProfile == .performance,
           [.h264, .hevc, .proRes].contains(request.route.sourceCodec) {
            do {
                if let output = try await transcodeCompressedVideoWithReaderWriterIfEligible(
                    request: request,
                    progress: progress
                ) {
                    return output
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                AppLogger.warning(
                    "Apple native Max Performance reader/writer path failed; using export fallback",
                    category: .encoding,
                    metadata: [
                        "source": request.sourceURL.lastPathComponent,
                        "error": error.localizedDescription
                    ]
                )
                try? FileManager.default.removeItem(at: request.outputURL)
            }
        }
        let policy = request.options.outputPolicy
        let needsLosslessAudio = request.options.preserveAudioWhenPossible &&
            policy.container == .mov && [.pcm, .alac].contains(policy.audioCodec)
        // The export session below cannot be told a bitrate, so it is only the fallback now. This path writes the
        // bitrate the plan asked for, which is what makes a resolution or file-size choice actually matter.
        do {
            if let output = try await transcodeWithSizedWriterIfEligible(
                request: request,
                progress: progress
            ) {
                return output
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Some runtimes reject AMR in 3GP before AVAssetReader can open
            // the tracks. An export preset uses the same reader. Only retry
            // when the software inspector can identify both expected tracks.
            let failure = error as NSError
            if request.route.sourceCodec == .h264, request.route.outputCodec == .hevc,
               request.options.preserveAudioWhenPossible, policy.audioCodec == .aac,
               TaptionVideoContainer.inferred(from: request.sourceURL) == .threeGP,
               failure.domain == AVFoundationErrorDomain,
               failure.code == AVError.unknown.rawValue,
               let underlying = failure.userInfo[NSUnderlyingErrorKey] as? NSError,
               underlying.domain == NSOSStatusErrorDomain, underlying.code == -9405,
               let source = try? await SW_VLCMediaInspector().inspectVideo(at: request.sourceURL),
               source.videoTrack?.codec == .h264, source.audioTracks.count == 1,
               source.audioTracks.first?.codec == .amr {
                try Task.checkCancellation()
                return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
                    request: request, sourceCodecLabel: "H.264 / AMR", progress: progress
                )
            }
            if needsLosslessAudio { throw error }
            AppLogger.warning(
                "Apple native sized writer path failed; using export fallback",
                category: .encoding,
                metadata: [
                    "source": request.sourceURL.lastPathComponent,
                    "error": error.localizedDescription
                ]
            )
            try? FileManager.default.removeItem(at: request.outputURL)
        }
        // A preset cannot express a PCM or ALAC requirement. Never silently substitute AAC.
        if needsLosslessAudio {
            // RAW is ineligible for the sized writer. Waiting for export to fail
            // would never reach the bridge's camera PCM path past this guard.
            if request.route.sourceCodec == .proResRaw, policy.audioCodec == .pcm {
                try Task.checkCancellation()
                return try await SW_FFmpegDecodeBridgeFallbackTranscoder.transcode(
                    request: request, progress: progress
                )
            }
            let tracks = try await AVURLAsset(url: request.sourceURL).loadTracks(withMediaType: .audio)
            guard tracks.isEmpty else {
                throw TaptionVideoCoreError.exportFailed("Cannot preserve the selected MOV audio format with these video settings.")
            }
        }
        let startedAt = Date()
        let trace = TaptionEncodingPerformanceTrace(
            name: "hw_hevc_transcode",
            category: .encoding,
            metadata: [
                "source": request.sourceURL.lastPathComponent,
                "route": request.route.displayName,
                "output": request.outputURL.lastPathComponent
            ]
        )
        let progressEmitter = EncodingProgressEmitter(progress: progress)
        do {
            let asset = AVURLAsset(url: request.sourceURL)
            let presetName = try selectHEVCPreset(for: asset)
            trace.mark(
                "preset_selected",
                metadata: [
                    "preset": presetName,
                    "optimizationProfile": optimizationProfile.rawValue
                ]
            )

            progressEmitter.submit(TaptionEncodingProgress(
                stage: .preparing,
                fractionCompleted: 0,
                elapsedTime: 0,
                estimatedRemainingTime: nil
            ), force: true)

            guard let exportSession = AVAssetExportSession(asset: asset, presetName: presetName) else {
                throw TaptionVideoCoreError.compatibleHEVCPresetUnavailable
            }

            let outputFileType = avFileType(
                for: request.options.outputPolicy.container,
                supportedFileTypes: exportSession.supportedFileTypes
            )
            exportSession.outputURL = request.outputURL
            exportSession.outputFileType = outputFileType
            if outputFileType == .mov {
                exportSession.metadata = try await VideoEncoding.renderedCameraMetadata(asset.load(.metadata))
            }
            exportSession.shouldOptimizeForNetworkUse = optimizationProfile != .performance
            exportSession.canPerformMultiplePassesOverSourceMediaData = false
            let resolvedTargetSize = try await resolvedTargetSize(
                for: request,
                asset: asset
            )
            exportSession.videoComposition = try await videoCompositionIfNeeded(
                for: asset,
                targetSize: resolvedTargetSize,
                targetFrameRate: request.options.outputPolicy.advancedOptions.frameRate,
                scaleMode: request.options.outputPolicy.advancedOptions.resolvedScaleMode
            )
            trace.mark(
                "export_session_configured",
                metadata: [
                    "fileType": outputFileType.rawValue,
                    "networkOptimized": "\(exportSession.shouldOptimizeForNetworkUse)"
                ]
            )

            let exportSessionBox = HW_AppleHEVCExportSessionBox(exportSession)
            let progressTask = Task { [exportSessionBox] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    let rawProgress = Double(exportSessionBox.progress)
                    let fraction = min(max(rawProgress, 0.01), 0.99)
                    let elapsed = Date().timeIntervalSince(startedAt)
                    let remaining = fraction > 0.02
                        ? max(0, elapsed * (1 - fraction) / fraction)
                        : nil
                    progressEmitter.submit(TaptionEncodingProgress(
                        stage: .encoding,
                        fractionCompleted: fraction,
                        elapsedTime: elapsed,
                        estimatedRemainingTime: remaining
                    ))

                    if exportSessionBox.status == .completed
                        || exportSessionBox.status == .failed
                        || exportSessionBox.status == .cancelled {
                        return
                    }
                }
            }
            defer {
                progressTask.cancel()
            }
            try await export(exportSessionBox)
            trace.mark("export_completed")

            progressEmitter.submit(TaptionEncodingProgress(
                stage: .waitingForSaveGate,
                fractionCompleted: 1,
                elapsedTime: Date().timeIntervalSince(startedAt),
                estimatedRemainingTime: 0
            ), force: true)
            let progressStats = progressEmitter.stats
            trace.finish(
                "completed",
                metadata: [
                    "progressObserved": "\(progressStats.observedCount)",
                    "progressEmitted": "\(progressStats.emittedCount)"
                ]
            )

            let usesAppleNativeSoftwareDecode = TaptionCodecRegistry
                .appleNativeHEVCSoftwareSourceCodecs
                .contains(request.route.sourceCodec)
            return TaptionCodecTranscodeOutput(
                outputURL: request.outputURL,
                route: request.route,
                usedMode: usesAppleNativeSoftwareDecode ? .software : .hardware,
                usedBackend: usesAppleNativeSoftwareDecode ? .appleAVAssetExport : .appleVideoToolbox,
                outputVideoCodec: request.options.outputPolicy.videoCodec,
                outputAudioTrackCount: 1
            )
        } catch is CancellationError {
            trace.finish("cancelled")
            throw CancellationError()
        } catch {
            // Some devices accept the export preset but reject ProRes during export.
            if shouldRetryProResInSoftware(request.route.sourceCodec, error: error as NSError) {
                try Task.checkCancellation()
                trace.finish("unsupported_prores_retrying_software")
                return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
                    request: request,
                    sourceCodecLabel: "ProRes",
                    progress: progress
                )
            }
            if request.route.sourceCodec == .proResRaw {
                trace.mark(
                    "apple_export_failed_using_bundled_decode_bridge",
                    metadata: ["error": error.localizedDescription]
                )
                do {
                    let output = try await SW_FFmpegDecodeBridgeFallbackTranscoder.transcode(
                        request: request,
                        progress: progress
                    )
                    trace.finish("completed_with_bundled_decode_bridge")
                    return output
                } catch {
                    trace.finish(
                        "failed",
                        metadata: ["bridgeError": error.localizedDescription]
                    )
                    throw error
                }
            }
            trace.finish("failed", metadata: ["error": error.localizedDescription])
            throw error
        }
    }

    private static func validate(request: TaptionCodecTranscodeRequest) throws {
        guard request.route.outputCodec == .hevc,
              request.options.outputPolicy.videoCodec == .hevc else {
            throw TaptionCodecTranscodingRegistryError.requestRouteMismatch(
                expected: request.route,
                actual: TaptionCodecRoute(
                    sourceCodec: request.route.sourceCodec,
                    outputCodec: request.options.outputPolicy.videoCodec
                )
            )
        }
        guard request.route.sourceCodec == .av1
                || nativeSourceCodecs.contains(request.route.sourceCodec) else {
            throw TaptionCodecTranscodingRegistryError.routeNotImplemented(request.route)
        }
    }

    private static func transcodeCompressedVideoWithReaderWriterIfEligible(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput? {
        let outputPolicy = request.options.outputPolicy
        guard requestsCompressedVideoReaderWriterFastPath(request) else {
            return nil
        }

        let asset = AVURLAsset(url: request.sourceURL)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard videoTracks.count == 1,
              let videoTrack = videoTracks.first else {
            return nil
        }
        let naturalSize = try await videoTrack.load(.naturalSize)
        let preferredTransform = try await videoTrack.load(.preferredTransform)
        let nominalFrameRate = try await videoTrack.load(.nominalFrameRate)
        let timeRange = try await videoTrack.load(.timeRange)
        let formatDescriptions = try await videoTrack.load(.formatDescriptions)
        guard !formatDescriptions.contains(where: formatDescriptionIsHDR) else {
            return nil
        }
        let displayedRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let displayedSize = CGSize(width: abs(displayedRect.width), height: abs(displayedRect.height))
        let width = Int(naturalSize.width.rounded())
        let height = Int(naturalSize.height.rounded())
        guard width >= 2,
              height >= 2,
              width.isMultiple(of: 2),
              height.isMultiple(of: 2),
              displayedSize.width > 0,
              displayedSize.height > 0 else {
            return nil
        }

        if let requestedSize = outputPolicy.advancedOptions.resizeTo {
            let requestedCGSize = CGSize(width: requestedSize.width, height: requestedSize.height)
            guard sizesAreEquivalent(requestedCGSize, displayedSize) else {
                return nil
            }
        }
        if let requestedFrameRate = outputPolicy.advancedOptions.frameRate?.value,
           requestedFrameRate.isFinite,
           requestedFrameRate > 0,
           !SW_FrameTiming.ratesMatch(requestedFrameRate, Double(nominalFrameRate)) {
            return nil
        }
        if let requestedRotation = outputPolicy.advancedOptions.rotationDegrees,
           normalizedRotationDegrees(requestedRotation) != rotationDegrees(from: preferredTransform) {
            return nil
        }
        let allAudioTracks = try await asset.loadTracks(withMediaType: .audio)
        let audioTrack: AVAssetTrack?
        let audioFormatHint: CMFormatDescription?
        if request.options.preserveAudioWhenPossible {
            guard allAudioTracks.count <= 1 else { return nil }
            audioTrack = allAudioTracks.first
            if let audioTrack {
                let formatDescriptions = try await audioTrack.load(.formatDescriptions)
                guard let formatDescription = formatDescriptions.first,
                      CMFormatDescriptionGetMediaSubType(formatDescription) == kAudioFormatMPEG4AAC else {
                    return nil
                }
                audioFormatHint = formatDescription
            } else {
                audioFormatHint = nil
            }
        } else {
            audioTrack = nil
            audioFormatHint = nil
        }

        let startedAt = Date()
        let trace = TaptionEncodingPerformanceTrace(
            name: "hw_compressed_hevc_reader_writer",
            category: .encoding,
            metadata: [
                "source": request.sourceURL.lastPathComponent,
                "output": request.outputURL.lastPathComponent,
                "size": "\(width)x\(height)",
                "audioPassthrough": "\(audioTrack != nil)"
            ]
        )
        let progressEmitter = EncodingProgressEmitter(progress: progress)
        progressEmitter.submit(TaptionEncodingProgress(
            stage: .preparing,
            fractionCompleted: 0,
            elapsedTime: 0,
            estimatedRemainingTime: nil
        ), force: true)

        try FileManager.default.createDirectory(
            at: request.outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? FileManager.default.removeItem(at: request.outputURL)

        let reader = try AVAssetReader(asset: asset)
        let videoOutput = AVAssetReaderTrackOutput(
            track: videoTrack,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String:
                    kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
            ]
        )
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else {
            throw TaptionVideoCoreError.exportFailed("Apple native fast-path video reader output could not be added.")
        }
        reader.add(videoOutput)

        let audioOutput = audioTrack.map { track in
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            return output
        }
        if let audioOutput {
            guard reader.canAdd(audioOutput) else {
                throw TaptionVideoCoreError.exportFailed("Apple native fast-path audio reader output could not be added.")
            }
            reader.add(audioOutput)
        }

        let writer = try AVAssetWriter(
            outputURL: request.outputURL,
            fileType: avFileType(for: outputPolicy.container, supportedFileTypes: [.mp4, .mov])
        )
        if writer.outputFileType == .mov {
            writer.metadata = await EncoderMovieMetadata.handoff(from: request.sourceURL)
        }
        let frameRate = normalizedFrameRate(Double(nominalFrameRate))
        let targetBitrate = outputPolicy.advancedOptions.targetBitrate
            ?? max(2_000_000, Int(Double(width * height) * frameRate * 0.25))
        let sourceFrameCount = max(
            1,
            Int((timeRange.duration.seconds * frameRate).rounded())
        )
        var compressionProperties = VideoEncoding.compression(
            codec: .hevc, tenBit: false, bitrate: targetBitrate,
            keyFrameInterval: Int(frameRate.rounded()), allowReordering: false
        )
        compressionProperties[AVVideoExpectedSourceFrameRateKey] = Int(frameRate.rounded())
        TaptionHEVCWriterPerformanceHints.apply(
            to: &compressionProperties,
            optimizationProfile: .performance,
            sourceFrameCount: sourceFrameCount
        )
        var videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compressionProperties
        ]
        let sourceColor = TaptionVideoColorDescriptionProbe.colorDescription(from: formatDescriptions)
        if sourceColor.matrix != .unknown, let properties = SW_AV1HEVCWriterColorProperties.make(for: sourceColor) {
            videoSettings[AVVideoColorPropertiesKey] = properties
        }
        let videoInput = VideoEncoding.offlineInput(
            settings: videoSettings,
            transform: preferredTransform,
            timescale: try await videoTrack.load(.naturalTimeScale)
        )
        videoInput.performsMultiPassEncodingIfSupported = false
        guard writer.canAdd(videoInput) else {
            throw TaptionVideoCoreError.exportFailed("Apple native fast-path HEVC writer input could not be added.")
        }
        writer.add(videoInput)

        let audioInput = audioFormatHint.map { formatHint in
            AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: nil,
                sourceFormatHint: formatHint
            )
        }
        if let audioInput {
            audioInput.expectsMediaDataInRealTime = false
            guard writer.canAdd(audioInput) else {
                throw TaptionVideoCoreError.exportFailed("Apple native fast-path AAC passthrough input could not be added.")
            }
            writer.add(audioInput)
        }
        writer.shouldOptimizeForNetworkUse = false

        guard writer.startWriting() else {
            throw writer.error ?? TaptionVideoCoreError.exportFailed("Apple native fast-path writer could not start.")
        }
        writer.startSession(atSourceTime: timeRange.start)
        guard reader.startReading() else {
            // The writer has already created the output file; remove it with the writer.
            writer.abandonUnfinishedOutput()
            throw reader.error ?? TaptionVideoCoreError.exportFailed("Apple native fast-path reader could not start.")
        }

        do {
            async let videoFrameCount = appendReaderWriterVideoSamples(
                output: videoOutput,
                input: videoInput,
                writer: writer,
                timeRange: timeRange,
                progressFrameStride: max(1, Int((frameRate / 2).rounded())),
                startedAt: startedAt,
                progressEmitter: progressEmitter
            )
            async let audioSampleBufferCount = appendReaderWriterAudioSamples(
                output: audioOutput,
                input: audioInput,
                writer: writer
            )
            let counts = try await (videoFrameCount, audioSampleBufferCount)
            guard reader.status == .completed else {
                throw reader.error ?? TaptionVideoCoreError.exportFailed("Apple native fast-path reader did not complete.")
            }
            guard counts.0 > 0 else {
                throw TaptionVideoCoreError.exportFailed("Apple native fast-path reader produced no video frames.")
            }

            await writer.finishWriting()
            guard writer.status == .completed,
                  FileManager.default.fileExists(atPath: request.outputURL.path) else {
                throw writer.error ?? TaptionVideoCoreError.exportFailed("Apple native fast-path writer did not finish.")
            }

            progressEmitter.submit(TaptionEncodingProgress(
                stage: .waitingForSaveGate,
                fractionCompleted: 1,
                elapsedTime: Date().timeIntervalSince(startedAt),
                estimatedRemainingTime: 0,
                currentFrame: Int64(counts.0),
                totalFrames: Int64(counts.0)
            ), force: true)
            trace.finish(
                "completed",
                metadata: [
                    "videoFrames": "\(counts.0)",
                    "audioSampleBuffers": "\(counts.1)",
                    "bitrate": "\(targetBitrate)"
                ]
            )
            return TaptionCodecTranscodeOutput(
                outputURL: request.outputURL,
                route: request.route,
                usedMode: .hardware,
                usedBackend: .appleVideoToolbox,
                outputVideoCodec: .hevc,
                outputAudioTrackCount: audioInput == nil ? 0 : 1
            )
        } catch {
            reader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: request.outputURL)
            trace.finish("failed", metadata: ["error": error.localizedDescription])
            throw error
        }
    }

    static func requestsCompressedVideoReaderWriterFastPath(_ request: TaptionCodecTranscodeRequest) -> Bool {
        let policy = request.options.outputPolicy
        let profile = policy.advancedOptions.optimizationProfile ?? .balanced
        let color = policy.advancedOptions.color
        return [.h264, .hevc, .proRes].contains(request.route.sourceCodec)
            && profile == .performance
            && [.mp4, .mov].contains(policy.container)
            && policy.audioCodec == .aac
            && policy.profile != .main10
            && color?.isHDR != true
            && (color?.bitDepth ?? 8) <= 8
    }

    /// Source codecs this path can read.
    ///
    /// AV1 is here because it reaches this algorithm through `HW_AV1HEVCCodecAlgorithm`, and leaving it out meant an
    /// AV1 file on a device with hardware AV1 decode still went back to the preset's fixed bitrate. A device without
    /// that decoder makes the reader fail, which falls back to the export session below.
    ///
    /// VP9 is listed for the same reason but cannot reach this path, and there is nothing to add to change that:
    /// VideoToolbox ships no VP9 decoder at all, so the registry registers VP9 to H.265 as a software route only and
    /// `validate` rejects it before the sized writer is considered. The entry keeps the guard correct if a hardware
    /// route ever appears and costs nothing while there is none. `testVP9NeverReachesTheSizedWriterBecauseTheRouteIsRejected`
    /// holds that arrangement in place.
    static let explicitBitrateSourceCodecs: Set<TaptionVideoCodec> = [.h264, .hevc, .proRes, .av1, .vp9]

    /// True when this source can be written by `AVAssetWriter` with an explicit bitrate.
    ///
    /// A source whose audio is not AAC is still eligible: the writer decodes it to PCM and encodes it to AAC, so
    /// the bitrate the plan derived is kept.
    ///
    /// The colour of the request is deliberately *not* checked here. `TaptionSourcePreservingOutputPolicyResolver`
    /// fills the request's colour from the source, so an HDR file looks like an HDR request even when the user asked
    /// for nothing — testing it here turned every HDR source away and handed its bitrate back to a preset. The
    /// writer can write HDR and 10-bit as HEVC Main 10 with the source's own tags, but only while the picture is not
    /// resized, so that decision needs the source and the composition and is made in
    /// `transcodeWithSizedWriterIfEligible`. What remains here is what is knowable from the request alone. What is
    /// left to `AVAssetExportSession` for AAC is a resize combined with HDR or
    /// 10-bit, a 10-bit output requested from an 8-bit source, and containers beyond MP4/MOV.
    static func requestsSizedWriterEncode(_ request: TaptionCodecTranscodeRequest) -> Bool {
        let policy = request.options.outputPolicy
        return explicitBitrateSourceCodecs.contains(request.route.sourceCodec)
            && [.mp4, .mov].contains(policy.container)
            && (policy.audioCodec == .aac || (policy.container == .mov && [.pcm, .alac].contains(policy.audioCodec)))
            && policy.profile != .main10
    }

    /// Encodes at the bitrate the plan asked for, applying the requested frame and scale mode.
    ///
    /// `AVAssetExportSession` takes its bitrate from a fixed preset table. That made the resolution choice cosmetic:
    /// a 4K output was rendered at 3840×2160 and then squeezed into the preset's bitrate, while a 720p output still
    /// paid for the 1080p one. The app already derives a bitrate from the requested frame, the frame rate and the
    /// quality preset, so this path hands that number to the encoder instead of letting the preset guess.
    ///
    /// Returns `nil` when the source cannot use this path; the caller then falls back to the export session.
    static func transcodeWithSizedWriterIfEligible(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput? {
        let codec = request.options.outputPolicy.videoCodec
        guard codec == request.route.outputCodec, codec == .hevc || codec == .h264,
              requestsSizedWriterEncode(request) else {
            return nil
        }

        let outputPolicy = request.options.outputPolicy
        let options = outputPolicy.advancedOptions
        let asset = AVURLAsset(url: request.sourceURL)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard videoTracks.count == 1,
              let videoTrack = videoTracks.first else {
            return nil
        }

        let naturalSize = try await videoTrack.load(.naturalSize)
        let preferredTransform = try await videoTrack.load(.preferredTransform)
        let nominalFrameRate = try await videoTrack.load(.nominalFrameRate)
        let timeRange = try await videoTrack.load(.timeRange)
        let sourceTimeScale = (try? await videoTrack.load(.naturalTimeScale)) ?? 0
        let formatDescriptions = try await videoTrack.load(.formatDescriptions)
        let sourceColor = TaptionVideoColorDescriptionProbe.colorDescription(from: formatDescriptions)

        let displayedRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let displayedSize = CGSize(width: abs(displayedRect.width), height: abs(displayedRect.height))
        guard displayedSize.width >= 2,
              displayedSize.height >= 2 else {
            return nil
        }

        let targetSize = try await resolvedTargetSize(for: request, asset: asset)
        let composition = try await videoCompositionIfNeeded(
            for: asset,
            targetSize: targetSize,
            targetFrameRate: options.frameRate,
            scaleMode: options.resolvedScaleMode
        )
        // HDR and 10-bit sources used to be turned away here, which handed the bitrate back to a preset table.
        // They are written as HEVC Main 10 with the source's own colour tags instead — but only while the picture
        // is not resized. A resize goes through `AVMutableVideoComposition`, whose render pipeline in this path is
        // 8-bit SDR, so an HDR source sent through it would be tone-mapped without saying so. Those keep going to
        // the export session, which applies Apple's tone mapping deliberately.
        let writesHighBitDepth = sourceColor.isHDR || (sourceColor.bitDepth ?? 8) > 8
        guard !writesHighBitDepth || (codec == .hevc && composition == nil) else {
            return nil
        }
        // A request for a deeper picture than the source has cannot be honoured by re-encoding it — the precision
        // is not there to begin with — so that stays the export session's job as well.
        let requestedHighBitDepth = options.color?.isHDR == true || (options.color?.bitDepth ?? 8) > 8
        guard !requestedHighBitDepth || writesHighBitDepth else {
            return nil
        }
        let renderSize = composition?.renderSize ?? evenSize(naturalSize)
        guard renderSize.width >= 2,
              renderSize.height >= 2 else {
            return nil
        }
        // Without a composition the encoder receives the track's own (unrotated) frames, so an odd natural size
        // would not fit an even frame. Leave those to the export session.
        if composition == nil {
            let naturalWidth = Int(naturalSize.width.rounded())
            let naturalHeight = Int(naturalSize.height.rounded())
            guard naturalWidth.isMultiple(of: 2), naturalHeight.isMultiple(of: 2) else {
                return nil
            }
        }
        let width = Int(renderSize.width.rounded())
        let height = Int(renderSize.height.rounded())

        let requestedFrameRate = options.frameRate?.value
        let frameRate = requestedFrameRate.map(normalizedFrameRate)
            ?? normalizedFrameRate(Double(nominalFrameRate))
        guard frameRate.isFinite, frameRate > 0 else {
            return nil
        }

        // Copy matching audio samples or encode the selected format from decoded PCM.
        let audioPlan = try await sizedWriterAudioPlan(for: request, asset: asset)
        guard let audioPlan else {
            return nil
        }

        let startedAt = Date()
        let trace = TaptionEncodingPerformanceTrace(
            name: codec == .h264 ? "hw_sized_h264_writer" : "hw_sized_hevc_writer",
            category: .encoding,
            metadata: [
                "source": request.sourceURL.lastPathComponent,
                "output": request.outputURL.lastPathComponent,
                "size": "\(width)x\(height)",
                "frameRate": String(format: "%.3f", frameRate),
                "scaleMode": composition == nil ? "unchanged" : options.resolvedScaleMode.rawValue
            ]
        )
        let progressEmitter = EncodingProgressEmitter(progress: progress)
        progressEmitter.submit(TaptionEncodingProgress(
            stage: .preparing,
            fractionCompleted: 0,
            elapsedTime: 0,
            estimatedRemainingTime: nil
        ), force: true)

        try FileManager.default.createDirectory(
            at: request.outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? FileManager.default.removeItem(at: request.outputURL)

        let reader = try AVAssetReader(asset: asset)
        // A 10-bit source must reach the encoder in 10 bits, otherwise the extra precision is thrown away before
        // the encoder ever sees it and `Main10` would be a label on 8-bit data.
        let readerPixelFormat = writesHighBitDepth
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let videoSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: readerPixelFormat,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ]
        let videoOutput: AVAssetReaderOutput
        if let composition {
            let compositionOutput = AVAssetReaderVideoCompositionOutput(
                videoTracks: [videoTrack],
                videoSettings: videoSettings
            )
            compositionOutput.videoComposition = composition
            compositionOutput.alwaysCopiesSampleData = false
            videoOutput = compositionOutput
        } else {
            let trackOutput = AVAssetReaderTrackOutput(
                track: videoTrack,
                outputSettings: videoSettings
            )
            trackOutput.alwaysCopiesSampleData = false
            videoOutput = trackOutput
        }
        guard reader.canAdd(videoOutput) else {
            throw TaptionVideoCoreError.exportFailed("Sized-encode video reader output could not be added.")
        }
        reader.add(videoOutput)

        let audioOutput = try attachAudioOutput(audioPlan, reader: reader)

        let writer = try AVAssetWriter(
            outputURL: request.outputURL,
            fileType: avFileType(for: outputPolicy.container, supportedFileTypes: [.mp4, .mov])
        )
        writer.shouldOptimizeForNetworkUse = (options.optimizationProfile ?? .balanced) != .performance
        writer.metadata = try await VideoEncoding.renderedCameraMetadata(asset.load(.metadata))

        let targetBitrate = options.targetBitrate
            ?? max(2_000_000, Int(Double(width * height) * frameRate * 0.25))
        let sourceFrameCount = max(1, Int((timeRange.duration.seconds * frameRate).rounded()))
        var compressionProperties = VideoEncoding.compression(
            codec: codec == .h264 ? .h264 : .hevc, tenBit: writesHighBitDepth, bitrate: targetBitrate,
            keyFrameInterval: Int(frameRate.rounded())
        )
        compressionProperties[AVVideoExpectedSourceFrameRateKey] = Int(frameRate.rounded())
        TaptionHEVCWriterPerformanceHints.apply(
            to: &compressionProperties,
            optimizationProfile: options.optimizationProfile ?? .balanced,
            sourceFrameCount: sourceFrameCount
        )
        var videoOutputSettings: [String: Any] = [
            AVVideoCodecKey: codec == .h264 ? AVVideoCodecType.h264 : AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compressionProperties
        ]
        // Without these the encoder would tag the output BT.709 and a player would read HDR values as SDR, which
        // looks washed out rather than broken. The tags come from the source, not from the request, because the
        // pixels going in are the source's own.
        if writesHighBitDepth || sourceColor.matrix != .unknown,
           let colorProperties = SW_AV1HEVCWriterColorProperties.make(for: sourceColor) {
            videoOutputSettings[AVVideoColorPropertiesKey] = colorProperties
        }
        // A composition already rotates the picture and supplies its own frame clock.
        let videoInput = VideoEncoding.offlineInput(
            settings: videoOutputSettings,
            transform: composition == nil ? preferredTransform : .identity,
            timescale: composition?.frameDuration.timescale ?? sourceTimeScale
        )
        videoInput.performsMultiPassEncodingIfSupported = false
        guard writer.canAdd(videoInput) else {
            throw TaptionVideoCoreError.exportFailed("Sized-encode video writer input could not be added.")
        }
        writer.add(videoInput)

        let audioInput = try attachAudioInput(audioPlan, writer: writer)

        // Reading starts before the writer commits to the file. A 10-bit reader can refuse a source the 8-bit one
        // accepted, and that should hand the job back to the export session instead of failing the encode.
        guard reader.startReading() else {
            if writesHighBitDepth {
                try? FileManager.default.removeItem(at: request.outputURL)
                return nil
            }
            throw reader.error ?? TaptionVideoCoreError.exportFailed("Sized-encode reader could not start.")
        }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw writer.error ?? TaptionVideoCoreError.exportFailed("Sized-encode writer could not start.")
        }
        // Composition output restarts the timeline at zero; a plain track output keeps the source's start time.
        let sessionStart = composition == nil ? timeRange.start : .zero
        writer.startSession(atSourceTime: sessionStart)
        let progressTimeRange = composition == nil
            ? timeRange
            : CMTimeRange(start: .zero, duration: timeRange.duration)
        // Where the file ends: the source's picture, or its sound when that runs longer. Without an explicit end the
        // writer guesses the last frame's length, which made a resized 29.97 fps file about two frames longer than
        // its source and than its own sound.
        var sourceEnd = timeRange.end
        if audioInput != nil,
           let audioTrack = try? await asset.loadTracks(withMediaType: .audio).first,
           let audioRange = try? await audioTrack.load(.timeRange),
           audioRange.end > sourceEnd {
            sourceEnd = audioRange.end
        }
        let sessionEnd = composition == nil ? sourceEnd : sourceEnd - timeRange.start

        do {
            async let videoFrameCount = appendReaderWriterVideoSamples(
                output: videoOutput,
                input: videoInput,
                writer: writer,
                timeRange: progressTimeRange,
                progressFrameStride: max(1, Int((frameRate / 2).rounded())),
                startedAt: startedAt,
                progressEmitter: progressEmitter
            )
            async let audioSampleBufferCount = appendReaderWriterAudioSamples(
                output: audioOutput,
                input: audioInput,
                writer: writer
            )
            let counts = try await (videoFrameCount, audioSampleBufferCount)
            guard reader.status == .completed else {
                throw reader.error ?? TaptionVideoCoreError.exportFailed("Sized-encode reader did not complete.")
            }
            guard counts.0 > 0 else {
                throw TaptionVideoCoreError.exportFailed("Sized-encode reader produced no video frames.")
            }
            if audioInput != nil && counts.1 == 0 {
                throw TaptionVideoCoreError.exportFailed("No audio samples were written.")
            }

            writer.endSession(atSourceTime: sessionEnd)
            await writer.finishWriting()
            guard writer.status == .completed,
                  FileManager.default.fileExists(atPath: request.outputURL.path) else {
                throw writer.error ?? TaptionVideoCoreError.exportFailed("Sized-encode writer did not finish.")
            }

            progressEmitter.submit(TaptionEncodingProgress(
                stage: .waitingForSaveGate,
                fractionCompleted: 1,
                elapsedTime: Date().timeIntervalSince(startedAt),
                estimatedRemainingTime: 0,
                currentFrame: Int64(counts.0),
                totalFrames: Int64(counts.0)
            ), force: true)
            trace.finish(
                "completed",
                metadata: [
                    "videoFrames": "\(counts.0)",
                    "audioSampleBuffers": "\(counts.1)",
                    "bitrate": "\(targetBitrate)"
                ]
            )
            return TaptionCodecTranscodeOutput(
                outputURL: request.outputURL,
                route: request.route,
                usedMode: .hardware,
                usedBackend: .appleVideoToolbox,
                outputVideoCodec: codec,
                outputAudioTrackCount: audioInput == nil ? 0 : 1
            )
        } catch {
            reader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: request.outputURL)
            trace.finish("failed", metadata: ["error": error.localizedDescription])
            throw error
        }
    }

    /// How the audio track travels through the sized writer.
    ///
    /// The no-audio case is deliberately *not* called `none`. This enum is returned as `SizedWriterAudioPlan?`, where
    /// a bare `.none` resolves to `Optional.none` — `nil` — and not to the case. That silently meant "give up, use
    /// the export session" for every source without an audio track, which is exactly the bitrate defect this path
    /// exists to fix.
    enum SizedWriterAudioPlan {
        case noAudio
        /// The source already carries the requested codec, so its samples can be copied without being touched.
        case passthrough(track: AVAssetTrack, formatHint: CMFormatDescription)
        /// Decode to PCM before writing the requested format.
        case reencode(track: AVAssetTrack, settings: [String: Any])
    }

    /// Resolves the audio plan, or `nil` when the writer cannot produce the requested audio faithfully.
    static func sizedWriterAudioPlan(
        for request: TaptionCodecTranscodeRequest,
        asset: AVURLAsset
    ) async throws -> SizedWriterAudioPlan? {
        guard request.options.preserveAudioWhenPossible else {
            return .noAudio
        }
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard tracks.count <= 1 else {
            return nil
        }
        guard let track = tracks.first else {
            return .noAudio
        }
        let descriptions = try await track.load(.formatDescriptions)
        guard let formatHint = descriptions.first else {
            return nil
        }
        let policy = request.options.outputPolicy
        let codec = policy.audioCodec
        guard codec == .aac || (policy.container == .mov && [.pcm, .alac].contains(codec)) else { return nil }
        if TaptionAudioFormatDescriptionParser.codec(from: descriptions) == codec {
            return .passthrough(track: track, formatHint: formatHint)
        }
        let info = TaptionAudioFormatDescriptionParser.trackInfo(
            from: descriptions,
            estimatedBitrate: nil
        )
        let resolved = TaptionSourcePreservingAudioOptionsResolver.resolvedOptions(
            for: info, requestedOptions: .preservingSource(outputCodec: codec, outputContainer: policy.container)
        )
        guard let channelCount = info.channelCount, let sampleRate = resolved.sampleRate else {
            return nil
        }
        if codec == .pcm || codec == .alac {
            guard sampleRate.isFinite, sampleRate > 0, (1...2).contains(channelCount) else { return nil }
            let audio = SW_AV1NativeAudioEncodingConfiguration(
                sourceTrack: info, outputCodec: codec, sampleRate: sampleRate,
                channelCount: channelCount, targetBitrate: 0
            )
            return .reencode(track: track, settings: audio.writerOutputSettings)
        }
        var layoutSize = 0
        let layout = CMAudioFormatDescriptionGetChannelLayout(formatHint, sizeOut: &layoutSize)
        let tag = layoutSize >= MemoryLayout<AudioChannelLayoutTag>.size ? layout?.pointee.mChannelLayoutTag : nil
        let bitmap = layoutSize >= MemoryLayout<AudioChannelLayoutTag>.size + MemoryLayout<AudioChannelBitmap>.size
            ? layout?.pointee.mChannelBitmap.rawValue : nil
        guard let settings = TaptionAACWriterSettings.sizedOutputSettings(
            sourceSampleRate: sampleRate, channelCount: channelCount, sourceLayout: tag, channelBitmap: bitmap
        ) else { return nil }
        return .reencode(track: track, settings: settings)
    }

    private static func appendReaderWriterVideoSamples(
        output: AVAssetReaderOutput,
        input: AVAssetWriterInput,
        writer: AVAssetWriter,
        timeRange: CMTimeRange,
        progressFrameStride: Int,
        startedAt: Date,
        progressEmitter: EncodingProgressEmitter
    ) async throws -> Int {
        var frameCount = 0
        let durationSeconds = timeRange.duration.seconds
        while let sampleBuffer = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            while !input.isReadyForMoreMediaData {
                try Task.checkCancellation()
                if writer.status == .failed || writer.status == .cancelled {
                    throw writer.error ?? TaptionVideoCoreError.exportFailed("Apple native fast-path video writer stopped.")
                }
                try await Task.sleep(nanoseconds: 100_000)
            }
            guard input.append(sampleBuffer) else {
                throw writer.error ?? TaptionVideoCoreError.exportFailed("Apple native fast-path video frame append failed.")
            }
            frameCount += 1
            guard frameCount == 1 || frameCount % progressFrameStride == 0 else {
                continue
            }
            let presentationSeconds = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
                - timeRange.start.seconds
            let fraction = durationSeconds.isFinite && durationSeconds > 0
                ? min(max(presentationSeconds / durationSeconds, 0.01), 0.99)
                : min(Double(frameCount) / 1_000.0, 0.99)
            let elapsed = Date().timeIntervalSince(startedAt)
            let remaining = fraction > 0.02 ? max(0, elapsed * (1 - fraction) / fraction) : nil
            progressEmitter.submit(TaptionEncodingProgress(
                stage: .encoding,
                fractionCompleted: fraction,
                elapsedTime: elapsed,
                estimatedRemainingTime: remaining,
                currentFrame: Int64(frameCount),
                totalFrames: nil
            ))
        }
        input.markAsFinished()
        return frameCount
    }

    static func appendReaderWriterAudioSamples(
        output: AVAssetReaderOutput?,
        input: AVAssetWriterInput?,
        writer: AVAssetWriter,
        retryIntervalNanoseconds: UInt64 = 250_000
    ) async throws -> Int {
        guard let output, let input else { return 0 }
        var sampleBufferCount = 0
        while let sampleBuffer = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            while !input.isReadyForMoreMediaData {
                try Task.checkCancellation()
                if writer.status == .failed || writer.status == .cancelled {
                    throw writer.error ?? TaptionVideoCoreError.exportFailed("Apple native fast-path audio writer stopped.")
                }
                try await Task.sleep(nanoseconds: retryIntervalNanoseconds)
            }
            guard input.append(sampleBuffer) else {
                throw writer.error ?? TaptionVideoCoreError.exportFailed("Apple native fast-path audio append failed.")
            }
            sampleBufferCount += 1
        }
        input.markAsFinished()
        return sampleBufferCount
    }

    private static func normalizedFrameRate(_ value: Double) -> Double {
        guard value.isFinite, value >= 1, value <= 240 else { return 30 }
        return value
    }

    private static func normalizedRotationDegrees(_ value: Int) -> Int {
        ((value % 360) + 360) % 360
    }

    private static func rotationDegrees(from transform: CGAffineTransform) -> Int {
        let radians = atan2(transform.b, transform.a)
        return normalizedRotationDegrees(Int((radians * 180 / .pi).rounded()))
    }

    private static func formatDescriptionIsHDR(_ description: CMFormatDescription) -> Bool {
        guard let rawExtensions = CMFormatDescriptionGetExtensions(description) else {
            return false
        }
        let extensions = rawExtensions as NSDictionary
        guard let transferFunction = extensions[
            kCMFormatDescriptionExtension_TransferFunction
        ] as? String else {
            return false
        }
        return transferFunction == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
            || transferFunction == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String)
    }

    private static func attachAudioOutput(
        _ audioPlan: SizedWriterAudioPlan, reader: AVAssetReader
    ) throws -> AVAssetReaderOutput? {
        let audioOutput: AVAssetReaderOutput?
        switch audioPlan {
        case .noAudio:
            audioOutput = nil
        case let .passthrough(track, _):
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            audioOutput = output
        case let .reencode(track, _):
            // Preserve the source rate and channel order. AVAssetWriter handles AAC conversion.
            let output = AVAssetReaderTrackOutput(
                track: track,
                outputSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false
                ]
            )
            output.alwaysCopiesSampleData = false
            audioOutput = output
        }
        if let audioOutput {
            guard reader.canAdd(audioOutput) else {
                throw TaptionVideoCoreError.exportFailed("Sized-encode audio reader output could not be added.")
            }
            reader.add(audioOutput)
        }

        return audioOutput
    }

    private static func attachAudioInput(
        _ audioPlan: SizedWriterAudioPlan, writer: AVAssetWriter
    ) throws -> AVAssetWriterInput? {
        let audioInput: AVAssetWriterInput?
        switch audioPlan {
        case .noAudio:
            audioInput = nil
        case let .passthrough(_, formatHint):
            audioInput = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: nil,
                sourceFormatHint: formatHint
            )
        case let .reencode(_, settings):
            guard writer.canApply(outputSettings: settings, forMediaType: .audio) else {
                throw TaptionVideoCoreError.exportFailed("Sized-encode audio settings are unsupported.")
            }
            audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        }
        if let audioInput {
            audioInput.expectsMediaDataInRealTime = false
            guard writer.canAdd(audioInput) else {
                throw TaptionVideoCoreError.exportFailed("Sized-encode audio input could not be added.")
            }
            writer.add(audioInput)
        }

        return audioInput
    }

    static func transcodeAppleNativeStillImageVideo(
        request: TaptionCodecTranscodeRequest,
        avi: AVIOpenDMLHeader.PNGCursor? = nil,
        audioSource: (asset: AVURLAsset, plan: SizedWriterAudioPlan)? = nil,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        let startedAt = Date()
        // Reader outputs must use tracks belonging to this exact asset instance.
        let asset = audioSource?.asset ?? AVURLAsset(url: request.sourceURL)
        let audioPlan = audioSource?.plan ?? .noAudio
        let videoTrack: AVAssetTrack?
        let naturalSize: CGSize
        let preferredTransform: CGAffineTransform
        if let avi {
            videoTrack = nil
            naturalSize = avi.size
            preferredTransform = .identity
        } else {
            guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                throw TaptionVideoCoreError.exportFailed("The Apple native still-image video has no video track.")
            }
            videoTrack = track
            naturalSize = try await track.load(.naturalSize)
            preferredTransform = try await track.load(.preferredTransform)
        }
        guard naturalSize.width > 0,
              naturalSize.height > 0 else {
            throw TaptionVideoCoreError.exportFailed("The Apple native still-image video has invalid dimensions.")
        }

        try FileManager.default.createDirectory(
            at: request.outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? FileManager.default.removeItem(at: request.outputURL)

        let usesCompressedStillImageSamples = [.jpegXL, .pngVideo].contains(request.route.sourceCodec)
        let reader: AVAssetReader?
        let readerOutput: AVAssetReaderTrackOutput?
        if !usesCompressedStillImageSamples, let videoTrack {
            do {
                reader = try AVAssetReader(asset: asset)
            } catch {
                throw TaptionVideoCoreError.exportFailed(
                    "The Apple native still-image reader could not be created: \(error.localizedDescription)"
                )
            }
            let trackOutput = AVAssetReaderTrackOutput(
                track: videoTrack,
                outputSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
                ]
            )
            trackOutput.alwaysCopiesSampleData = false
            readerOutput = trackOutput
            guard reader?.canAdd(trackOutput) == true else {
                throw TaptionVideoCoreError.exportFailed("The Apple native still-image decoder could not be attached.")
            }
            reader?.add(trackOutput)
        } else {
            if case .noAudio = audioPlan {
                reader = nil
            } else {
                reader = try AVAssetReader(asset: asset)
            }
            readerOutput = nil
        }

        let audioOutput = try reader.flatMap { try attachAudioOutput(audioPlan, reader: $0) }
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(
                outputURL: request.outputURL,
                fileType: avFileType(
                    for: request.options.outputPolicy.container,
                    supportedFileTypes: [.mp4, .mov]
                )
            )
        } catch {
            throw TaptionVideoCoreError.exportFailed(
                "The Apple native still-image H.265 writer could not be created: \(error.localizedDescription)"
            )
        }
        let width = max(2, Int(naturalSize.width.rounded()))
        let height = max(2, Int(naturalSize.height.rounded()))
        let targetBitrate = request.options.outputPolicy.advancedOptions.targetBitrate
            ?? max(1_000_000, width * height * 5)
        let optimizationProfile = request.options.outputPolicy.advancedOptions.optimizationProfile
            ?? .balanced
        let writerInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: writerVideoOutputSettings(
                width: width,
                height: height,
                targetBitrate: targetBitrate,
                optimizationProfile: optimizationProfile
            )
        )
        writerInput.expectsMediaDataInRealTime = false
        writerInput.transform = preferredTransform
        let writerAdaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: writerInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
        )
        guard writer.canAdd(writerInput) else {
            throw TaptionVideoCoreError.exportFailed("The H.265 writer could not accept Apple native decoded frames.")
        }
        writer.add(writerInput)
        let audioInput = try attachAudioInput(audioPlan, writer: writer)
        writer.shouldOptimizeForNetworkUse = optimizationProfile != .performance

        // One frame per loop pass: unthrottled, this reported hundreds of times a second.
        let progressEmitter = EncodingProgressEmitter(progress: progress)
        progressEmitter.submit(TaptionEncodingProgress(
            stage: .preparing,
            fractionCompleted: 0,
            elapsedTime: 0,
            estimatedRemainingTime: nil
        ), force: true)
        guard writer.startWriting() else {
            throw writer.error ?? TaptionVideoCoreError.exportFailed("The H.265 writer could not start.")
        }
        writer.startSession(atSourceTime: .zero)
        if let reader,
           !reader.startReading() {
            writer.abandonUnfinishedOutput()
            throw reader.error ?? TaptionVideoCoreError.exportFailed("The Apple native still-image decoder could not start.")
        }

        do {
            async let audioCount = appendReaderWriterAudioSamples(output: audioOutput, input: audioInput, writer: writer)
            let duration: Double
            if let avi { duration = avi.duration } else { duration = try await asset.load(.duration).seconds }
            var frameCount = 0
            if usesCompressedStillImageSamples {
                var png = avi
                if let videoTrack, try await videoTrack.load(.canProvideSampleCursors) == false {
                    throw TaptionVideoCoreError.exportFailed("The track does not support image sample cursors.")
                }
                let cursor = videoTrack?.makeSampleCursorAtFirstSampleInDecodeOrder()
                guard png != nil || cursor != nil else {
                    throw TaptionVideoCoreError.exportFailed("The compressed image track cannot provide sample locations.")
                }
                while true {
                    try Task.checkCancellation()
                    while !writerInput.isReadyForMoreMediaData {
                        try Task.checkCancellation()
                        if let stopped = writer.errorIfNoLongerWriting { throw stopped }
                        try await Task.sleep(nanoseconds: 5_000_000)
                    }
                    guard let pixelBufferPool = writerAdaptor.pixelBufferPool else {
                        throw TaptionVideoCoreError.exportFailed("The H.265 writer pixel buffer pool is unavailable.")
                    }
                    let data: Data
                    let presentationTime: CMTime
                    if let cursor {
                        let range = cursor.currentSampleStorageRange
                        guard range.offset >= 0, range.length > 0 else {
                            throw TaptionVideoCoreError.exportFailed("The compressed image sample is not stored contiguously.")
                        }
                        data = try readCompressedStillImageData(
                            at: cursor.currentChunkStorageURL ?? request.sourceURL,
                            offset: UInt64(range.offset), length: Int(range.length)
                        )
                        presentationTime = cursor.presentationTimeStamp
                    } else if let sample = try png?.next() {
                        (data, presentationTime) = sample
                    } else {
                        break
                    }
                    let pixelBuffer = try decodeCompressedStillImageData(
                        data,
                        pixelBufferPool: pixelBufferPool,
                        width: width,
                        height: height
                    )
                    guard writerAdaptor.append(pixelBuffer, withPresentationTime: presentationTime) else {
                        throw writer.error ?? TaptionVideoCoreError.exportFailed("A decoded image frame could not be appended.")
                    }
                    frameCount += 1
                    submitStillImageProgress(
                        presentationTime: presentationTime,
                        duration: duration,
                        frameCount: frameCount,
                        startedAt: startedAt,
                        progressEmitter: progressEmitter
                    )
                    if let cursor, cursor.stepInDecodeOrder(byCount: 1) != 1 {
                        break
                    }
                }
            } else {
                while let sampleBuffer = readerOutput?.copyNextSampleBuffer() {
                    try Task.checkCancellation()
                    while !writerInput.isReadyForMoreMediaData {
                        try Task.checkCancellation()
                        if let stopped = writer.errorIfNoLongerWriting { throw stopped }
                        try await Task.sleep(nanoseconds: 5_000_000)
                    }
                    guard let pixelBufferPool = writerAdaptor.pixelBufferPool else {
                        throw TaptionVideoCoreError.exportFailed("The H.265 writer pixel buffer pool is unavailable.")
                    }
                    let pixelBuffer = try decodeStillImageSample(
                        sampleBuffer,
                        pixelBufferPool: pixelBufferPool,
                        width: width,
                        height: height
                    )
                    let presentationTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                    guard writerAdaptor.append(pixelBuffer, withPresentationTime: presentationTime) else {
                        throw writer.error ?? TaptionVideoCoreError.exportFailed("A decoded still-image frame could not be appended.")
                    }
                    frameCount += 1
                    submitStillImageProgress(
                        presentationTime: presentationTime,
                        duration: duration,
                        frameCount: frameCount,
                        startedAt: startedAt,
                        progressEmitter: progressEmitter
                    )
                }
            }
            writerInput.markAsFinished()
            let writtenAudio = try await audioCount
            if audioInput != nil && writtenAudio == 0 {
                throw TaptionVideoCoreError.exportFailed("No audio samples were written.")
            }
            if let reader,
               reader.status != .completed {
                throw reader.error ?? TaptionVideoCoreError.exportFailed("Apple native still-image decoding did not complete.")
            }
            guard frameCount > 0 else {
                throw TaptionVideoCoreError.exportFailed("Apple native still-image decoding produced no frames.")
            }

            await writer.finishWriting()
            guard writer.status == .completed else {
                throw writer.error ?? TaptionVideoCoreError.exportFailed("H.265 still-image video writing did not complete.")
            }
            progressEmitter.submit(TaptionEncodingProgress(
                stage: .waitingForSaveGate,
                fractionCompleted: 1,
                elapsedTime: Date().timeIntervalSince(startedAt),
                estimatedRemainingTime: 0,
                currentFrame: Int64(frameCount),
                totalFrames: Int64(frameCount)
            ), force: true)
        } catch {
            reader?.cancelReading()
            writerInput.markAsFinished()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: request.outputURL)
            throw error
        }

        return TaptionCodecTranscodeOutput(
            outputURL: request.outputURL,
            route: request.route,
            usedMode: .software,
            usedBackend: .appleAVAssetExport,
            outputVideoCodec: .hevc,
            outputAudioTrackCount: audioInput == nil ? 0 : 1
        )
    }

    private static func writerVideoOutputSettings(
        width: Int,
        height: Int,
        targetBitrate: Int,
        optimizationProfile: TaptionEncodingOptimizationProfile
    ) -> [String: Any] {
        var compressionProperties = VideoEncoding.compression(
            codec: .hevc, tenBit: false, bitrate: targetBitrate
        )
        TaptionHEVCWriterPerformanceHints.apply(
            to: &compressionProperties,
            optimizationProfile: optimizationProfile
        )
        var outputSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ]
        outputSettings[AVVideoCompressionPropertiesKey] = compressionProperties
        return outputSettings
    }

    private static func submitStillImageProgress(
        presentationTime: CMTime,
        duration: Double,
        frameCount: Int,
        startedAt: Date,
        progressEmitter: EncodingProgressEmitter
    ) {
        let presentationSeconds = presentationTime.seconds
        let fraction = duration.isFinite && duration > 0
            ? min(max(presentationSeconds / duration, 0.01), 0.99)
            : min(0.99, Double(frameCount) / 100.0)
        progressEmitter.submit(TaptionEncodingProgress(
            stage: .encoding,
            fractionCompleted: fraction,
            elapsedTime: Date().timeIntervalSince(startedAt),
            estimatedRemainingTime: nil,
            currentFrame: Int64(frameCount),
            totalFrames: nil
        ))
    }

    private static func decodeStillImageSample(
        _ sampleBuffer: CMSampleBuffer,
        pixelBufferPool: CVPixelBufferPool,
        width: Int,
        height: Int
    ) throws -> CVPixelBuffer {
        if let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
            return imageBuffer
        }
        let data = try compressedStillImageData(from: sampleBuffer)
        return try decodeCompressedStillImageData(
            data,
            pixelBufferPool: pixelBufferPool,
            width: width,
            height: height
        )
    }

    private static func decodeCompressedStillImageData(
        _ data: Data,
        pixelBufferPool: CVPixelBufferPool,
        width: Int,
        height: Int
    ) throws -> CVPixelBuffer {
        guard let imageSource = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) else {
            throw TaptionVideoCoreError.exportFailed("ImageIO could not decode the still-image video sample.")
        }

        var optionalPixelBuffer: CVPixelBuffer?
        let pixelBufferStatus = CVPixelBufferPoolCreatePixelBuffer(
            kCFAllocatorDefault,
            pixelBufferPool,
            &optionalPixelBuffer
        )
        guard pixelBufferStatus == kCVReturnSuccess,
              let pixelBuffer = optionalPixelBuffer else {
            throw TaptionVideoCoreError.exportFailed("A still-image decode pixel buffer could not be created.")
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer),
              let context = CGContext(
                data: baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
                    | CGImageAlphaInfo.premultipliedFirst.rawValue
              ) else {
            throw TaptionVideoCoreError.exportFailed("The still-image decode drawing context could not be created.")
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pixelBuffer
    }

    private static func readCompressedStillImageData(
        at url: URL,
        offset: UInt64,
        length: Int
    ) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        guard let data = try handle.read(upToCount: length),
              data.count == length else {
            throw TaptionVideoCoreError.exportFailed("The compressed still-image sample could not be read completely.")
        }
        return data
    }

    private static func compressedStillImageData(
        from sampleBuffer: CMSampleBuffer
    ) throws -> Data {
        if let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) {
            let dataLength = CMBlockBufferGetDataLength(dataBuffer)
            guard dataLength > 0 else {
                throw TaptionVideoCoreError.exportFailed("The compressed still-image sample has no data.")
            }
            var data = Data(count: dataLength)
            let copyStatus: OSStatus? = data.withUnsafeMutableBytes { bytes in
                guard let base = bytes.baseAddress else { return nil }
                return CMBlockBufferCopyDataBytes(
                    dataBuffer,
                    atOffset: 0,
                    dataLength: dataLength,
                    destination: base
                )
            }
            guard copyStatus == kCMBlockBufferNoErr else {
                throw TaptionVideoCoreError.exportFailed("The compressed still-image sample could not be copied.")
            }
            return data
        }

        var attachmentMode = kCMAttachmentMode_ShouldNotPropagate
        guard let referenceURLAttachment = CMGetAttachment(
            sampleBuffer,
            key: kCMSampleBufferAttachmentKey_SampleReferenceURL,
            attachmentModeOut: &attachmentMode
        ),
        let byteOffsetAttachment = CMGetAttachment(
            sampleBuffer,
            key: kCMSampleBufferAttachmentKey_SampleReferenceByteOffset,
            attachmentModeOut: &attachmentMode
        ) else {
            let attachments = CMCopyDictionaryOfAttachments(
                allocator: kCFAllocatorDefault,
                target: sampleBuffer,
                attachmentMode: kCMAttachmentMode_ShouldNotPropagate
            )
            throw TaptionVideoCoreError.exportFailed(
                "The still-image video sample has no compressed data or sample reference. Attachments: \(String(describing: attachments))"
            )
        }
        guard let referenceURL = referenceURLAttachment as? URL,
              let byteOffset = byteOffsetAttachment as? NSNumber else {
            throw TaptionVideoCoreError.exportFailed(
                "The still-image sample reference has an unexpected URL or byte-offset type."
            )
        }
        let dataLength = CMSampleBufferGetTotalSampleSize(sampleBuffer)
        guard dataLength > 0 else {
            throw TaptionVideoCoreError.exportFailed("The still-image sample reference has no byte length.")
        }

        let handle = try FileHandle(forReadingFrom: referenceURL)
        defer { try? handle.close() }
        try handle.seek(toOffset: byteOffset.uint64Value)
        guard let data = try handle.read(upToCount: dataLength),
              data.count == dataLength else {
            throw TaptionVideoCoreError.exportFailed("The still-image sample reference could not be read completely.")
        }
        return data
    }

    private static func videoCompositionIfNeeded(
        for asset: AVAsset,
        targetSize: TaptionPixelSize?,
        targetFrameRate: TaptionRationalFrameRate?,
        scaleMode: TaptionVideoScaleMode = .default
    ) async throws -> AVMutableVideoComposition? {
        guard targetSize?.isValid == true || targetFrameRate != nil else {
            return nil
        }

        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = tracks.first else {
            return nil
        }

        let naturalSize = try await videoTrack.load(.naturalSize)
        let preferredTransform = try await videoTrack.load(.preferredTransform)
        let nominalFrameRate = try await videoTrack.load(.nominalFrameRate)
        let minFrameDuration = try? await videoTrack.load(.minFrameDuration)
        let duration = try await asset.load(.duration)
        let displayedRect = CGRect(origin: .zero, size: naturalSize)
            .applying(preferredTransform)
        let displayedSize = CGSize(
            width: abs(displayedRect.width),
            height: abs(displayedRect.height)
        )
        guard displayedSize.width > 0,
              displayedSize.height > 0 else {
            return nil
        }

        let renderSize: CGSize
        if let targetSize,
           targetSize.isValid {
            renderSize = evenSize(CGSize(
                width: CGFloat(targetSize.width),
                height: CGFloat(targetSize.height)
            ))
        } else {
            renderSize = evenSize(displayedSize)
        }

        let targetFrameRateValue = targetFrameRate?.value
        let frameRateShouldChange = targetFrameRateValue.map { target in
            target.isFinite
                && target > 0
                && !SW_FrameTiming.ratesMatch(Double(nominalFrameRate), target)
        } ?? false
        let sizeShouldChange = !sizesAreEquivalent(displayedSize, renderSize)

        guard renderSize.width > 0,
              renderSize.height > 0,
              sizeShouldChange || frameRateShouldChange else {
            return nil
        }

        let widthRatio = renderSize.width / displayedSize.width
        let heightRatio = renderSize.height / displayedSize.height
        let scaleX: CGFloat
        let scaleY: CGFloat
        switch scaleMode {
        case .fit:
            let scale = min(widthRatio, heightRatio)
            scaleX = scale
            scaleY = scale
        case .fill:
            let scale = max(widthRatio, heightRatio)
            scaleX = scale
            scaleY = scale
        case .stretch:
            scaleX = widthRatio
            scaleY = heightRatio
        }
        let scaledSize = CGSize(
            width: displayedSize.width * scaleX,
            height: displayedSize.height * scaleY
        )
        let originTransform = preferredTransform.concatenating(
            CGAffineTransform(translationX: -displayedRect.minX, y: -displayedRect.minY)
        )
        let scaleTransform = CGAffineTransform(scaleX: scaleX, y: scaleY)
        // Centred for all three modes: a `fill` picture is larger than the frame and the composition crops the
        // overflow evenly on both sides.
        let centeringTransform = CGAffineTransform(
            translationX: (renderSize.width - scaledSize.width) / 2,
            y: (renderSize.height - scaledSize.height) / 2
        )

        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: videoTrack)
        layerInstruction.setTransform(
            originTransform
                .concatenating(scaleTransform)
                .concatenating(centeringTransform),
            at: .zero
        )

        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        instruction.layerInstructions = [layerInstruction]

        let composition = AVMutableVideoComposition()
        // CAM SDR may carry 709 primaries and transfer with a 601 matrix.
        let descriptions = try await videoTrack.load(.formatDescriptions)
        let color = TaptionVideoColorDescriptionProbe.colorDescription(from: descriptions)
        if color.matrix != .unknown, let tags = SW_AV1HEVCWriterColorProperties.make(for: color) {
            composition.colorPrimaries = tags[AVVideoColorPrimariesKey]
            composition.colorTransferFunction = tags[AVVideoTransferFunctionKey]
            composition.colorYCbCrMatrix = tags[AVVideoYCbCrMatrixKey]
        }
        composition.renderSize = renderSize
        composition.frameDuration = targetFrameRateValue.map { frameDuration(for: $0) }
            ?? sourceFrameDuration(nominalFrameRate: nominalFrameRate, minFrameDuration: minFrameDuration)
        composition.instructions = [instruction]
        return composition
    }

    private static func resolvedTargetSize(
        for request: TaptionCodecTranscodeRequest,
        asset: AVAsset
    ) async throws -> TaptionPixelSize? {
        if let requestedSize = request.options.outputPolicy.advancedOptions.resizeTo {
            return requestedSize
        }
        guard request.route.sourceCodec == .proResRaw,
              let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            return nil
        }

        let naturalSize = try await videoTrack.load(.naturalSize)
        let preferredTransform = try await videoTrack.load(.preferredTransform)
        let displayedRect = CGRect(origin: .zero, size: naturalSize)
            .applying(preferredTransform)
        let width = abs(displayedRect.width)
        let height = abs(displayedRect.height)
        guard width > 0,
              height > 0,
              (width > 3_840 || height > 2_160) else {
            return nil
        }

        let scale = min(3_840 / width, 2_160 / height)
        let targetWidth = max(2, Int((width * scale).rounded(.down)) / 2 * 2)
        let targetHeight = max(2, Int((height * scale).rounded(.down)) / 2 * 2)
        return TaptionPixelSize(width: targetWidth, height: targetHeight)
    }

    private static func evenSize(_ size: CGSize) -> CGSize {
        CGSize(
            width: CGFloat(evenDimension(size.width)),
            height: CGFloat(evenDimension(size.height))
        )
    }

    private static func evenDimension(_ value: CGFloat) -> Int {
        let rounded = max(2, Int(value.rounded()))
        return rounded.isMultiple(of: 2) ? rounded : rounded - 1
    }

    private static func sizesAreEquivalent(_ lhs: CGSize, _ rhs: CGSize) -> Bool {
        abs(lhs.width.rounded() - rhs.width.rounded()) < 1
            && abs(lhs.height.rounded() - rhs.height.rounded()) < 1
    }

    /// The source's own frame interval when it is constant. `nominalFrameRate` is frames divided by track length,
    /// which for a short 29.97 fps clip reads 29.95 and misses the exact NTSC timing; the shortest interval is exact,
    /// and trusted when it agrees with the average within 1%. A variable-rate source (a phone clip with a slow
    /// passage) has a much shorter shortest interval and keeps the average, so no frames are duplicated.
    static func sourceFrameDuration(nominalFrameRate: Float, minFrameDuration: CMTime?) -> CMTime {
        let average = Double(nominalFrameRate)
        if let minFrameDuration, minFrameDuration.isValid, minFrameDuration.seconds > 0,
           average.isFinite, average > 0,
           abs(1 / minFrameDuration.seconds - average) / average < 0.01 {
            return frameDuration(for: 1 / minFrameDuration.seconds)
        }
        return frameDuration(for: average)
    }

    private static func frameDuration(for nominalFrameRate: Double) -> CMTime {
        guard nominalFrameRate.isFinite,
              nominalFrameRate > 0 else {
            return CMTime(value: 1, timescale: 30)
        }
        // A 1/600 tick turns 29.97 into 30 fps and 240 into 200 fps; reuse the exact NTSC / 90 kHz timing.
        return SW_FrameTiming.frameDuration(framesPerSecond: nominalFrameRate)
    }

    private static func export(_ exportSessionBox: HW_AppleHEVCExportSessionBox) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                exportSessionBox.exportAsynchronously {
                    switch exportSessionBox.status {
                    case .completed:
                        continuation.resume()
                    case .cancelled:
                        continuation.resume(throwing: CancellationError())
                    case .failed:
                        continuation.resume(throwing: exportSessionBox.error ?? TaptionVideoCoreError.exportFailed("H.265 export failed."))
                    default:
                        continuation.resume(throwing: TaptionVideoCoreError.exportFailed("H.265 export ended with status \(exportSessionBox.status.rawValue)."))
                    }
                }
            }
        } onCancel: {
            exportSessionBox.cancelExport()
        }
    }

    private static func avFileType(
        for container: TaptionVideoContainer,
        supportedFileTypes: [AVFileType]
    ) -> AVFileType {
        let preferred: AVFileType
        switch container {
        case .mov:
            preferred = .mov
        case .m4v:
            preferred = .m4v
        default:
            preferred = .mp4
        }
        if supportedFileTypes.contains(preferred) {
            return preferred
        }
        if supportedFileTypes.contains(.mp4) {
            return .mp4
        }
        return supportedFileTypes.first ?? .mov
    }
}

private final class HW_AppleHEVCExportSessionBox: @unchecked Sendable {
    let session: AVAssetExportSession

    init(_ session: AVAssetExportSession) {
        self.session = session
    }

    var progress: Float {
        session.progress
    }

    var status: AVAssetExportSession.Status {
        session.status
    }

    var error: Error? {
        session.error
    }

    func exportAsynchronously(completionHandler: @escaping () -> Void) {
        session.exportAsynchronously(completionHandler: completionHandler)
    }

    func cancelExport() {
        session.cancelExport()
    }
}
