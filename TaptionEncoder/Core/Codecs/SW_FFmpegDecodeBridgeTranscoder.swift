import BokkiEncoderCore
@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import Darwin
import Foundation

#if canImport(TaptionFFmpegDecodeBridge)
import TaptionFFmpegDecodeBridge
#endif

#if canImport(TaptionFFmpegDecodeBridge)
enum SW_FFmpegDecodeBridgeRunnerError: LocalizedError, Equatable {
    case unsupportedOutput(URL)
    case probeFailed(status: Int32, message: String)
    case invalidProbeSize(width: Int32, height: Int32)
    case writerStartFailed(String)
    case decodeFailed(status: Int32, message: String)
    case writerFinishFailed(String)
    case outputMissing(URL)

    var errorDescription: String? {
        switch self {
        case .unsupportedOutput(let url):
            return "FFmpeg decode bridge output must be MP4 or MOV: \(url.lastPathComponent)."
        case .probeFailed(let status, let message):
            return "FFmpeg decode bridge probe failed with status \(status). \(message)"
        case .invalidProbeSize(let width, let height):
            return "FFmpeg decode bridge reported an invalid video size: \(width)x\(height)."
        case .writerStartFailed(let message):
            return "FFmpeg decode bridge HEVC writer failed to start. \(message)"
        case .decodeFailed(let status, let message):
            return "FFmpeg decode bridge failed with status \(status). \(message)"
        case .writerFinishFailed(let message):
            return "FFmpeg decode bridge HEVC writer failed to finish. \(message)"
        case .outputMissing(let url):
            return "FFmpeg decode bridge completed but did not create output at \(url.path)."
        }
    }
}

struct SW_FFmpegDecodeBridgeRunReport: Codable, Equatable {
    var frameCount: Int
    var width: Int
    var height: Int
    var averageFrameRate: Double
    var codecName: String
    var pixelFormatName: String
    var outputPixelFormatName: String
    var outputAudioTrackCount: Int
    var outputURL: URL
}

enum SW_FFmpegDecodeBridgeWriterMetadata {
    static func expectedFrameCount(
        durationSeconds: Double,
        frameRate: Double,
        maximumFrameCount: Int32
    ) -> Int {
        if maximumFrameCount > 0 {
            return Int(maximumFrameCount)
        }
        guard durationSeconds.isFinite,
              durationSeconds > 0,
              frameRate.isFinite,
              frameRate > 0 else {
            return 1
        }
        return max(1, Int((durationSeconds * frameRate).rounded()))
    }

    // The BGRA path decodes at the probed size, then the writer performs any requested resize.
    // A partial copy would leave pixels from a previous use of this pool buffer visible.
    nonisolated static func copyBGRA(
        from source: UnsafePointer<UInt8>, width: Int, height: Int, bytesPerRow: Int, to buffer: CVPixelBuffer
    ) -> Bool {
        guard width == CVPixelBufferGetWidth(buffer), height == CVPixelBufferGetHeight(buffer),
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              bytesPerRow >= width * 4,
              CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let rowLength = width * 4
        guard stride >= rowLength, let destination = CVPixelBufferGetBaseAddress(buffer) else { return false }
        if bytesPerRow == rowLength, stride == rowLength {
            memcpy(destination, source, rowLength * height)
        } else {
            for row in 0..<height {
                memcpy(destination.advanced(by: row * stride), source.advanced(by: row * bytesPerRow), rowLength)
            }
        }
        return true
    }

    static func pixelAspectRatio(
        horizontalSpacing: Int,
        verticalSpacing: Int
    ) -> [String: Any]? {
        guard horizontalSpacing > 0,
              verticalSpacing > 0,
              horizontalSpacing != verticalSpacing else {
            return nil
        }
        return [
            AVVideoPixelAspectRatioHorizontalSpacingKey: horizontalSpacing,
            AVVideoPixelAspectRatioVerticalSpacingKey: verticalSpacing
        ]
    }

    static func sessionEndTime(
        videoDurationSeconds: Double,
        audioDurationSeconds: Double?
    ) -> CMTime? {
        let durations = [videoDurationSeconds, audioDurationSeconds]
            .compactMap { duration -> Double? in
                guard let duration,
                      duration.isFinite,
                      duration > 0 else {
                    return nil
                }
                return duration
            }
        guard let durationSeconds = durations.max() else {
            return nil
        }
        return CMTime(seconds: durationSeconds, preferredTimescale: 600_000)
    }
}

private final class SW_FFmpegDecodeBridgeAssetWriterBox: @unchecked Sendable {
    private let writer: AVAssetWriter

    init(_ writer: AVAssetWriter) {
        self.writer = writer
    }

    func finish() async throws {
        try await withCheckedThrowingContinuation { continuation in
            writer.finishWriting {
                if self.writer.status == .completed {
                    continuation.resume()
                } else {
                    continuation.resume(
                        throwing: SW_FFmpegDecodeBridgeRunnerError.writerFinishFailed(
                            self.writer.error?.localizedDescription
                            ?? "Writer ended with status \(self.writer.status.rawValue)."
                        )
                    )
                }
            }
        }
    }
}

struct SW_FFmpegDecodeBridgeCommandRunner: SW_FFmpegCommandRunning {
    var maximumFrameCount: Int32
    var targetBitrate: Int?
    var preserveAudioWhenPossible: Bool
    var outputAudioCodec: TaptionAudioCodec
    var optimizationProfile: TaptionEncodingOptimizationProfile
    var color: TaptionColorDescription
    /// The frame the output should have. The bridge never runs an FFmpeg filter chain, so the command plan's
    /// `-vf` argument is inert here and the frame has to be described to the writer directly.
    var resizeTo: TaptionPixelSize?
    /// A frame-rate ceiling. Only rates below the source's can be honoured: the bridge decodes the source's
    /// frames and has none to spare for a higher rate.
    var frameRate: TaptionRationalFrameRate?
    var scaleMode: TaptionVideoScaleMode
    /// Written frames over expected frames, 0...1, reported from the writer queue.
    var progressHandler: @Sendable (Double) -> Void

    init(
        maximumFrameCount: Int32 = 0,
        targetBitrate: Int? = nil,
        preserveAudioWhenPossible: Bool = false,
        outputAudioCodec: TaptionAudioCodec = .aac,
        optimizationProfile: TaptionEncodingOptimizationProfile = .balanced,
        color: TaptionColorDescription = TaptionColorDescription(),
        resizeTo: TaptionPixelSize? = nil,
        frameRate: TaptionRationalFrameRate? = nil,
        scaleMode: TaptionVideoScaleMode = .default,
        progressHandler: @escaping @Sendable (Double) -> Void = { _ in }
    ) {
        self.maximumFrameCount = maximumFrameCount
        self.targetBitrate = targetBitrate
        self.preserveAudioWhenPossible = preserveAudioWhenPossible
        self.outputAudioCodec = outputAudioCodec
        self.optimizationProfile = optimizationProfile
        self.color = color
        self.resizeTo = resizeTo
        self.frameRate = frameRate
        self.scaleMode = scaleMode
        self.progressHandler = progressHandler
    }

    func run(commandPlan: SW_FFmpegCommandPlan) async throws -> SW_FFmpegCommandRunResult {
        let report = try await SW_FFmpegDecodeBridgeHEVCTranscoder.transcode(
            commandPlan: commandPlan,
            maximumFrameCount: maximumFrameCount,
            targetBitrate: targetBitrate,
            preserveAudioWhenPossible: preserveAudioWhenPossible,
            outputAudioCodec: outputAudioCodec,
            optimizationProfile: optimizationProfile,
            color: color,
            resizeTo: resizeTo,
            frameRate: frameRate,
            scaleMode: scaleMode,
            progressHandler: progressHandler
        )
        return SW_FFmpegCommandRunResult(
            exitCode: 0,
            stdout: [
                "backend=TaptionFFmpegDecodeBridge",
                "frames=\(report.frameCount)",
                "size=\(report.width)x\(report.height)",
                "fps=\(String(format: "%.3f", report.averageFrameRate))",
                "codec=\(report.codecName)",
                "pixelFormat=\(report.pixelFormatName)",
                "outputPixelFormat=\(report.outputPixelFormatName)",
                "audioTracks=\(report.outputAudioTrackCount)",
                "output=\(report.outputURL.lastPathComponent)"
            ].joined(separator: "\n")
        )
    }
}

enum SW_FFmpegDecodeBridgeFallbackTranscoder {
    /// Turns the bridge's decode fraction into encoding progress. The bridge reports once per written frame, so
    /// this throttles like the other paths do.
    static func makeProgressHandler(
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) -> @Sendable (Double) -> Void {
        let progressEmitter = EncodingProgressEmitter(progress: progress)
        let progressGate = SW_MonotonicFractionGate()
        return { fraction in
            guard let reported = progressGate.advance(to: 0.01 + 0.98 * min(max(fraction, 0), 1)) else {
                return
            }
            progressEmitter.submit(TaptionEncodingProgress(stage: .encoding, fractionCompleted: reported))
        }
    }

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        let commandPlan = try SW_FFmpegCodecCommandPlanner.makeVideoCommandPlan(
            request: request
        )
        let inspectedAsset = try? await AVFoundationMediaInspector()
            .inspectVideo(at: request.sourceURL)
        let outputColor = request.options.outputPolicy.advancedOptions.color
            ?? inspectedAsset?.videoTrack?.color
            ?? TaptionColorDescription()
        progress(TaptionEncodingProgress(stage: .preparing, fractionCompleted: 0))
        progress(TaptionEncodingProgress(stage: .encoding, fractionCompleted: 0.01))
        let advancedOptions = request.options.outputPolicy.advancedOptions
        let result = try await SW_FFmpegDecodeBridgeCommandRunner(
            targetBitrate: advancedOptions.targetBitrate,
            preserveAudioWhenPossible: request.options.preserveAudioWhenPossible,
            outputAudioCodec: request.options.outputPolicy.audioCodec,
            optimizationProfile: advancedOptions.optimizationProfile
                ?? .balanced,
            color: outputColor,
            resizeTo: advancedOptions.resizeTo,
            frameRate: advancedOptions.frameRate,
            scaleMode: advancedOptions.resolvedScaleMode,
            progressHandler: makeProgressHandler(progress: progress)
        ).run(commandPlan: commandPlan)
        guard result.exitCode == 0 else {
            throw SW_FFmpegCommandExecutionError.commandFailed(
                exitCode: result.exitCode,
                stderrTail: result.stderr
            )
        }
        guard FileManager.default.fileExists(atPath: request.outputURL.path) else {
            throw SW_FFmpegCommandExecutionError.outputFileMissing(request.outputURL)
        }
        let outputAudioTrackCount = await (
            (try? AVURLAsset(url: request.outputURL).loadTracks(withMediaType: .audio))?.count ?? 0
        )
        progress(TaptionEncodingProgress(stage: .waitingForSaveGate, fractionCompleted: 1))
        return TaptionCodecTranscodeOutput(
            outputURL: request.outputURL,
            route: request.route,
            usedMode: .software,
            usedBackend: .ffmpegFamily,
            outputVideoCodec: .hevc,
            outputAudioTrackCount: outputAudioTrackCount
        )
    }
}

/// Lets a fraction through only when it moves forward, so a caller's progress bar never steps back.
final class SW_MonotonicFractionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var lastFraction = -Double.infinity

    func advance(to fraction: Double) -> Double? {
        guard fraction.isFinite else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard fraction > lastFraction else { return nil }
        lastFraction = fraction
        return fraction
    }
}

private final class SW_FFmpegNV12FrameOutputContext: @unchecked Sendable {
    private let writerContext: SW_AV1FrameWriterContext
    private let targetWidth: Int
    private let targetHeight: Int
    private let stateLock = NSLock()
    private var pixelBufferPool: CVPixelBufferPool?
    private var pendingPixelBuffer: CVPixelBuffer?

    init(writerContext: SW_AV1FrameWriterContext, targetSize: CGSize) {
        self.writerContext = writerContext
        self.targetWidth = max(2, Int(targetSize.width.rounded()))
        self.targetHeight = max(2, Int(targetSize.height.rounded()))
    }

    func prepare() -> Bool {
        let poolAttributes: [String: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey as String: 6
        ]
        let pixelBufferAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: targetWidth,
            kCVPixelBufferHeightKey as String: targetHeight,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ]
        var pool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(
            kCFAllocatorDefault,
            poolAttributes as CFDictionary,
            pixelBufferAttributes as CFDictionary,
            &pool
        ) == kCVReturnSuccess,
              let pool else {
            return false
        }
        stateLock.lock()
        pixelBufferPool = pool
        stateLock.unlock()
        return true
    }

    func acquire(_ frame: UnsafeMutablePointer<TaptionFFmpegDecodeBridgeWritableNV12Frame>) -> Int32 {
        guard !writerContext.shouldAbort else {
            return -3
        }
        stateLock.lock()
        guard pendingPixelBuffer == nil,
              let pixelBufferPool else {
            stateLock.unlock()
            return -1
        }
        stateLock.unlock()

        var pixelBuffer: CVPixelBuffer?
        guard frame.pointee.width == targetWidth,
              frame.pointee.height == targetHeight,
              CVPixelBufferPoolCreatePixelBuffer(
                kCFAllocatorDefault,
                pixelBufferPool,
                &pixelBuffer
              ) == kCVReturnSuccess,
              let pixelBuffer,
              CVPixelBufferIsPlanar(pixelBuffer),
              CVPixelBufferGetPlaneCount(pixelBuffer) >= 2 else {
            return -2
        }
        guard CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess else {
            return -3
        }
        guard let yBytes = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
              let uvBytes = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) else {
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            return -4
        }

        frame.pointee.yBytes = yBytes.assumingMemoryBound(to: UInt8.self)
        frame.pointee.uvBytes = uvBytes.assumingMemoryBound(to: UInt8.self)
        frame.pointee.yBytesPerRow = Int32(CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0))
        frame.pointee.uvBytesPerRow = Int32(CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1))

        stateLock.lock()
        pendingPixelBuffer = pixelBuffer
        stateLock.unlock()
        return 0
    }

    func commit(_ frame: UnsafeMutablePointer<TaptionFFmpegDecodeBridgeWritableNV12Frame>) -> Int32 {
        stateLock.lock()
        let pixelBuffer = pendingPixelBuffer
        pendingPixelBuffer = nil
        stateLock.unlock()
        guard let pixelBuffer else {
            return -1
        }

        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
        guard !writerContext.shouldAbort else {
            return -3
        }
        writerContext.appendDecodedPixelBuffer(pixelBuffer, sourcePTS: frame.pointee.ptsSeconds)
        return 0
    }

    func cancelPendingFrame() {
        stateLock.lock()
        let pixelBuffer = pendingPixelBuffer
        pendingPixelBuffer = nil
        pixelBufferPool = nil
        stateLock.unlock()
        if let pixelBuffer {
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
        }
    }
}

private enum SW_FFmpegDecodeBridgeHEVCTranscoder {
    // A second sequential demux of a high-bitrate RAW file just for sound
    // is expensive. Read camera PCM and stereo AAC by track, including edits.
    private final class CameraAudio: @unchecked Sendable {
        private let writer: AVAssetWriter
        let reader: AVAssetReader
        let output: AVAssetReaderTrackOutput
        let input: AVAssetWriterInput
        let end: Double

        init?(url: URL, codec: TaptionAudioCodec, writer: AVAssetWriter) async throws {
            self.writer = writer
            let asset = AVURLAsset(url: url)
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            guard let track = tracks.first,
                  let format = try await track.load(.formatDescriptions).first,
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else { return nil }
            let channels = Int(asbd.mChannelsPerFrame)
            let cameraAAC = asbd.mFormatID == kAudioFormatMPEG4AAC && codec == .aac
                && tracks.count == 1 && (1...2).contains(channels)
            guard cameraAAC || (asbd.mFormatID == kAudioFormatLinearPCM && asbd.mBitsPerChannel == 24) else {
                return nil
            }
            guard tracks.count == 1, (1...4).contains(channels), channels != 3 else {
                throw SW_FFmpegDecodeBridgeRunnerError.writerStartFailed("Unsupported camera PCM track layout.")
            }
            end = try await track.load(.timeRange).end.seconds
            reader = try AVAssetReader(asset: asset)
            // Keep compatible AAC packets and their original trim attachments
            // together. A PCM round trip can apply a second encoder delay to a
            // camera edit and shift the audible signal even when PTS match.
            // Only PCM -> AAC needs the reader to materialize empty edits.
            let pcmSettings: [String: Any]? = codec == .aac && !cameraAAC ? [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 24,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ] : nil
            output = AVAssetReaderTrackOutput(track: track, outputSettings: pcmSettings)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else {
                throw SW_FFmpegDecodeBridgeRunnerError.writerStartFailed("Cannot read camera audio.")
            }
            reader.add(output)
            if cameraAAC || (codec == .pcm && writer.outputFileType == .mov) {
                input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: format)
            } else {
                guard codec == .aac else {
                    throw SW_FFmpegDecodeBridgeRunnerError.writerStartFailed("Unsupported camera audio output.")
                }
                var layoutSize = 0
                let layout = CMAudioFormatDescriptionGetChannelLayout(format, sizeOut: &layoutSize)
                // Preserve the existing four discrete camera feeds when unlabelled.
                // Never reinterpret a labelled center/surround layout as quad.
                let tag = layout?.pointee.mChannelLayoutTag ?? kAudioChannelLayoutTag_Quadraphonic
                guard var settings = TaptionAACWriterSettings.sizedOutputSettings(
                    sourceSampleRate: asbd.mSampleRate, channelCount: channels, sourceLayout: tag
                ) else {
                    throw SW_FFmpegDecodeBridgeRunnerError.writerStartFailed("Unsupported camera AAC layout. Use MOV with PCM.")
                }
                settings[AVEncoderBitRateKey] = channels * 80_000
                guard writer.canApply(outputSettings: settings, forMediaType: .audio) else {
                    throw SW_FFmpegDecodeBridgeRunnerError.writerStartFailed("Cannot encode camera audio as AAC.")
                }
                input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings, sourceFormatHint: format)
            }
            guard writer.canAdd(input) else {
                throw SW_FFmpegDecodeBridgeRunnerError.writerStartFailed("Cannot add camera audio track.")
            }
            writer.add(input)
        }

        func copy() async throws {
            guard reader.startReading() else {
                throw reader.error ?? SW_FFmpegDecodeBridgeRunnerError.writerStartFailed("Cannot start camera audio.")
            }
            defer { if reader.status == .reading { reader.cancelReading() } }
            let count = try await HW_AppleHEVCCodecAlgorithm.appendReaderWriterAudioSamples(
                output: output, input: input, writer: writer,
                // Offline RAW frames can take hundreds of milliseconds. Avoid polling at 4 kHz.
                retryIntervalNanoseconds: 10_000_000
            )
            guard reader.status == .completed, count > 0 else {
                throw reader.error ?? SW_FFmpegDecodeBridgeRunnerError.writerFinishFailed("Incomplete camera audio.")
            }
        }
    }

    private struct DecodedVideoResult: Sendable {
        var frameCount: Int
        var width: Int
        var height: Int
        var averageFrameRate: Double
        var codecName: String
        var pixelFormatName: String
    }

    private final class ConcurrentMediaDecodeState: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<DecodedVideoResult, Error>?
        private var videoResult: DecodedVideoResult?
        private var firstError: Error?
        private var completedTaskCount = 0
        private var didResume = false

        func attach(_ continuation: CheckedContinuation<DecodedVideoResult, Error>) {
            lock.lock()
            self.continuation = continuation
            let completion = completionIfReadyLocked()
            lock.unlock()
            completion?()
        }

        func completeVideo(_ result: Result<DecodedVideoResult, Error>) {
            switch result {
            case let .success(videoResult):
                complete(videoResult: videoResult, error: nil)
            case let .failure(error):
                complete(videoResult: nil, error: error)
            }
        }

        func completeAudio(_ result: Result<Void, Error>) {
            switch result {
            case .success:
                complete(videoResult: nil, error: nil)
            case let .failure(error):
                complete(videoResult: nil, error: error)
            }
        }

        private func complete(
            videoResult: DecodedVideoResult?,
            error: Error?
        ) {
            lock.lock()
            if let videoResult {
                self.videoResult = videoResult
            }
            if firstError == nil, let error {
                firstError = error
            }
            completedTaskCount += 1
            let completion = completionIfReadyLocked()
            lock.unlock()
            completion?()
        }

        private func completionIfReadyLocked() -> (() -> Void)? {
            guard completedTaskCount == 2,
                  !didResume,
                  let continuation else {
                return nil
            }
            didResume = true
            self.continuation = nil
            let outcome: Result<DecodedVideoResult, Error>
            if let firstError {
                outcome = .failure(firstError)
            } else if let videoResult {
                outcome = .success(videoResult)
            } else {
                outcome = .failure(SW_FFmpegDecodeBridgeRunnerError.decodeFailed(
                    status: -1,
                    message: "Concurrent bundled video decoding returned no result."
                ))
            }
            return { continuation.resume(with: outcome) }
        }
    }

    static func transcode(
        commandPlan: SW_FFmpegCommandPlan,
        maximumFrameCount: Int32,
        targetBitrate: Int?,
        preserveAudioWhenPossible: Bool,
        outputAudioCodec: TaptionAudioCodec,
        optimizationProfile: TaptionEncodingOptimizationProfile,
        color: TaptionColorDescription,
        resizeTo: TaptionPixelSize? = nil,
        frameRate requestedFrameRate: TaptionRationalFrameRate? = nil,
        scaleMode: TaptionVideoScaleMode = .default,
        progressHandler: @escaping (Double) -> Void = { _ in }
    ) async throws -> SW_FFmpegDecodeBridgeRunReport {
        guard [.mp4, .mov].contains(TaptionVideoContainer.inferred(from: commandPlan.outputURL)) else {
            throw SW_FFmpegDecodeBridgeRunnerError.unsupportedOutput(commandPlan.outputURL)
        }

        try Task.checkCancellation()
        try MediaFileIdentity.validateEncodingOutput(source: commandPlan.sourceURL, temporary: commandPlan.outputURL)
        let probe = try probe(sourceURL: commandPlan.sourceURL)
        guard probe.width > 0,
              probe.height > 0 else {
            throw SW_FFmpegDecodeBridgeRunnerError.invalidProbeSize(
                width: probe.width,
                height: probe.height
            )
        }

        try FileManager.default.createDirectory(
            at: commandPlan.outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Task.checkCancellation()
        try MediaFileIdentity.removeTemporaryFileIfPresent(commandPlan.outputURL)

        // The bridge decodes at the source's own shape and the writer places the picture in the output frame.
        // Sizing the decode buffer to the source is what makes a resolution change possible at all: the decoder
        // can only fill a buffer that matches the picture it produced, so asking it for the target frame would
        // be rejected outright.
        let sourceSize = CGSize(width: Int(probe.width), height: Int(probe.height))
        // An anamorphic source stores its width in the sample aspect ratio, not in its coded pixels, so the
        // placement has to be decided on the shape the picture is shown with.
        let sourceGeometry = SW_FFmpegDecodeBridgeVideoGeometry(
            codedSize: TaptionPixelSize(width: Int(probe.width), height: Int(probe.height)),
            sampleAspectRatioHorizontalSpacing: Int(probe.sampleAspectRatioNumerator),
            sampleAspectRatioVerticalSpacing: Int(probe.sampleAspectRatioDenominator)
        )
        let sourceDisplaySize = CGSize(
            width: sourceGeometry.displaySize.width,
            height: sourceGeometry.displaySize.height
        )
        let resizedSize = resizedTargetSize(
            resizeTo,
            sourceSize: sourceSize,
            sourceDisplaySize: sourceDisplaySize
        )
        let targetSize = resizedSize ?? sourceSize
        let resizesFrame = resizedSize != nil
        let sourceFrameRate = normalizedFrameRate(probe.averageFrameRate)
        let framePlan = outputFramePlan(
            sourceFrameRate: sourceFrameRate,
            requestedFrameRate: requestedFrameRate
        )
        let frameRate = framePlan.frameRate
        let usesDirectNV12 = !resizesFrame
            && Int(targetSize.width).isMultiple(of: 2)
            && Int(targetSize.height).isMultiple(of: 2)
        let frameDuration = SW_FrameTiming.frameDuration(framesPerSecond: frameRate)
        let expectedFrameCount = SW_FFmpegDecodeBridgeWriterMetadata.expectedFrameCount(
            durationSeconds: probe.durationSeconds,
            frameRate: frameRate,
            maximumFrameCount: maximumFrameCount
        )
        // Container duration includes audio lead/tail. Only an explicit limit may truncate video.
        let limitsToExpectedFrameCount = maximumFrameCount > 0
        let writer = try AVAssetWriter(
            outputURL: commandPlan.outputURL,
            fileType: avFileType(for: commandPlan.outputURL)
        )
        if writer.outputFileType == .mov {
            writer.metadata = await EncoderMovieMetadata.handoff(from: commandPlan.sourceURL)
        }
        var compressedFormat: CMVideoFormatDescription?
        let adaptor: AVAssetWriterInputPixelBufferAdaptor?
        var compressedSample: ((CVPixelBuffer, CMTime) throws -> CMSampleBuffer)?
        #if os(iOS)
        if usesDirectNV12, stringFromCStringBuffer(probe.codecName) == "prores_raw",
           SoftwareHEVC.needsFallback(width: probe.width, height: probe.height) {
            let bitrate = targetBitrate ?? Int(min(200_000_000, Double(probe.width) * Double(probe.height) * frameRate * 0.25))
            let encoder = try SoftwareHEVC(
                width: Int(probe.width), height: Int(probe.height), duration: frameDuration,
                bitrate: min(max(bitrate, 700_000), 200_000_000), color: color,
                sarWidth: Int(probe.sampleAspectRatioNumerator), sarHeight: Int(probe.sampleAspectRatioDenominator)
            )
            compressedSample = encoder.encode
            compressedFormat = encoder.format
        }
        #endif
        let videoInput: AVAssetWriterInput
        if let compressedFormat {
            videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: compressedFormat)
            videoInput.mediaTimeScale = frameDuration.timescale
            // The bridge returns sensor-order pixels. Keep the camera's display
            // matrix without rotating and copying every full-size RAW frame.
            let sourceAsset = AVURLAsset(url: commandPlan.sourceURL)
            if let track = try? await sourceAsset.loadTracks(withMediaType: .video).first,
               let transform = try? await track.load(.preferredTransform) {
                videoInput.transform = transform
            }
            adaptor = nil
            AppLogger.info("Using software HEVC for full-size ProRes RAW", category: .encoding)
        } else {
            videoInput = VideoEncoding.offlineInput(
                settings: writerVideoOutputSettings(
                    targetSize: targetSize,
                    targetBitrate: targetBitrate,
                    frameRate: frameRate,
                    optimizationProfile: optimizationProfile,
                    color: color,
                    // A resized frame is already the exact output frame, so the source's sample aspect ratio must
                    // not stretch it a second time. Only a straight copy keeps the original ratio.
                    pixelAspectRatioHorizontalSpacing: resizesFrame ? 1 : Int(probe.sampleAspectRatioNumerator),
                    pixelAspectRatioVerticalSpacing: resizesFrame ? 1 : Int(probe.sampleAspectRatioDenominator)
                ),
                transform: .identity,
                timescale: frameDuration.timescale
            )
            videoInput.performsMultiPassEncodingIfSupported = false

            adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: videoInput,
                sourcePixelBufferAttributes: pixelBufferAttributes(
                    size: targetSize,
                    pixelFormat: usesDirectNV12
                        ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                        : kCVPixelFormatType_32BGRA
                )
            )
        }
        guard writer.canAdd(videoInput) else {
            throw SW_FFmpegDecodeBridgeRunnerError.writerStartFailed("The HEVC video input could not be added.")
        }
        writer.add(videoInput)
        writer.shouldOptimizeForNetworkUse = false

        let cameraAudio: CameraAudio?
        if preserveAudioWhenPossible, stringFromCStringBuffer(probe.codecName) == "prores_raw" {
            cameraAudio = try await CameraAudio(url: commandPlan.sourceURL, codec: outputAudioCodec, writer: writer)
        } else {
            cameraAudio = nil
        }
        let audioProbe = try probeAudioIfPresent(
            sourceURL: commandPlan.sourceURL,
            preserveAudioWhenPossible: preserveAudioWhenPossible && cameraAudio == nil
        )
        // MOV edit lists place both tracks on the movie timeline. The PCM reader
        // already uses it, so neither FFmpeg stream may independently reset to zero.
        let preserveTrackStart = (cameraAudio != nil || audioProbe != nil)
            && (cameraAudio != nil || [.mov, .mp4, .mpegProgramStream].contains(TaptionVideoContainer.inferred(from: commandPlan.sourceURL)))
        let audioContext: SW_AV1AudioWriterContext?
        if let audioProbe {
            let audioConfiguration = makeAudioConfiguration(
                probe: audioProbe,
                outputCodec: outputAudioCodec
            )
            try audioConfiguration.validateWriterChannelCount()
            let audioInput = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: audioConfiguration.writerOutputSettings
            )
            // Not real time, the writer holds each input back until the other catches up, and with sound it settled
            // with both held back: the conversion never ended. The VLC path sets its sound input the same way.
            audioInput.expectsMediaDataInRealTime = true
            guard writer.canAdd(audioInput) else {
                throw SW_FFmpegDecodeBridgeRunnerError.writerStartFailed("The audio input could not be added.")
            }
            writer.add(audioInput)
            audioContext = try SW_AV1AudioWriterContext(
                writer: writer,
                audioInput: audioInput,
                configuration: audioConfiguration,
                preserveTrackStart: preserveTrackStart,
                maximumPendingSampleBufferCount: optimizationProfile.softwareAudioPipelineDepth,
                backpressureSleepMicroseconds: optimizationProfile.writerBackpressureSleepMicroseconds
            )
        } else {
            audioContext = nil
        }

        guard writer.startWriting() else {
            throw SW_FFmpegDecodeBridgeRunnerError.writerStartFailed(
                writer.error?.localizedDescription ?? "Unknown AVAssetWriter start failure."
            )
        }
        writer.startSession(atSourceTime: .zero)
        // A throw from here on would leave the writer running on a half-written file. This defer runs after the
        // one below that stops the decode contexts, so nothing appends while the writer is cancelled.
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
            compressedSample: compressedSample,
            preserveTrackStart: preserveTrackStart,
            targetSize: targetSize,
            // A resize is placed here rather than by an FFmpeg filter, because this path decodes through the
            // bundled C bridge and never runs the planned command line. Without a resize the decoded frame is
            // already the output frame and there is nothing to place.
            decodeSize: resizesFrame ? sourceSize : nil,
            displaySize: resizesFrame ? sourceDisplaySize : nil,
            scaleMode: scaleMode,
            frameDuration: frameDuration,
            expectedFrameCount: expectedFrameCount,
            limitsToExpectedFrameCount: limitsToExpectedFrameCount,
            allowsLegacyFrameHoldToPreserveDuration: false,
            decimationRatio: framePlan.decimationRatio,
            maximumPendingFrameCount: compressedSample == nil ? optimizationProfile.softwareFramePipelineDepth : 1,
            backpressureSleepMicroseconds: optimizationProfile.writerBackpressureSleepMicroseconds,
            progressHandler: progressHandler
        )
        let nv12Context = usesDirectNV12
            ? SW_FFmpegNV12FrameOutputContext(writerContext: context, targetSize: targetSize)
            : nil
        let preparedDecodeOutput = nv12Context?.prepare() ?? (context.prepareDecodePoolFormat() != nil)
        guard preparedDecodeOutput else {
            throw SW_FFmpegDecodeBridgeRunnerError.writerStartFailed("The decode pixel buffer pool could not be created.")
        }
        defer {
            nv12Context?.cancelPendingFrame()
            context.requestCancellation()
            audioContext?.requestCancellation()
            context.clearDecodePool()
        }

        // Finish the video input before waiting for a longer audio tail.
        // An audio failure also has to unblock the synchronous C decoder.
        async let audioCopy: Void = {
            guard let cameraAudio else { return }
            do {
                try await cameraAudio.copy()
            } catch {
                context.requestCancellation()
                throw error
            }
        }()
        let decodeResult = try await decodeMedia(
            sourceURL: commandPlan.sourceURL,
            maximumFrameCount: maximumFrameCount,
            videoContext: context,
            nv12Context: nv12Context,
            audioContext: audioContext
        )
        // A stop request can end the C decode without an error; a cancelled run must not finish a cut-short file.
        try Task.checkCancellation()

        try context.finishVideoInput()
        try await audioCopy
        if framePlan.decimationRatio == 1, decodeResult.frameCount != context.currentFrameCount {
            throw SW_FFmpegDecodeBridgeRunnerError.writerFinishFailed(
                "Incomplete video (\(context.currentFrameCount)/\(decodeResult.frameCount) frames)."
            )
        }
        try audioContext?.finishAudioInput()
        if let sessionEndTime = SW_FFmpegDecodeBridgeWriterMetadata.sessionEndTime(
            videoDurationSeconds: context.writtenVideoEndSeconds,
            // FFmpeg reports an AVI's sound as long as its picture, and ending the session there cut off the rest.
            audioDurationSeconds: cameraAudio?.end ?? audioProbe.flatMap {
                AVIOpenDMLHeader.durationIncludingAudio($0.durationSeconds, sourceURL: commandPlan.sourceURL)
                    .map { $0 + (audioContext?.audioStartSeconds ?? 0) }
            }
        ) {
            writer.endSession(atSourceTime: sessionEndTime)
        }
        try await finishWriter(writer)
        didFinishWriting = true
        guard FileManager.default.fileExists(atPath: commandPlan.outputURL.path) else {
            throw SW_FFmpegDecodeBridgeRunnerError.outputMissing(commandPlan.outputURL)
        }

        return SW_FFmpegDecodeBridgeRunReport(
            frameCount: max(decodeResult.frameCount, context.currentFrameCount),
            // The written frame, not the decoded one: with a resize the two differ, and this value is what the
            // run log reports as `size=`.
            width: Int(targetSize.width.rounded()),
            height: Int(targetSize.height.rounded()),
            averageFrameRate: normalizedFrameRate(frameRate),
            codecName: decodeResult.codecName,
            pixelFormatName: decodeResult.pixelFormatName,
            outputPixelFormatName: usesDirectNV12 ? "nv12" : "bgra",
            outputAudioTrackCount: cameraAudio != nil || audioContext?.didWriteAnySamples == true ? 1 : 0,
            outputURL: commandPlan.outputURL
        )
    }

    private static func probe(sourceURL: URL) throws -> TaptionFFmpegDecodeBridgeProbeResult {
        var result = TaptionFFmpegDecodeBridgeProbeResult()
        var errorBuffer = [CChar](repeating: 0, count: 2_048)
        let status = sourceURL.path.withCString { sourcePath in
            taption_ffmpeg_decode_bridge_probe_video(
                sourcePath,
                &result,
                &errorBuffer,
                Int32(errorBuffer.count)
            )
        }
        guard status == 0 else {
            throw SW_FFmpegDecodeBridgeRunnerError.probeFailed(
                status: status,
                message: String(cString: errorBuffer)
            )
        }
        return result
    }

    private static func decodeMedia(
        sourceURL: URL,
        maximumFrameCount: Int32,
        videoContext: SW_AV1FrameWriterContext,
        nv12Context: SW_FFmpegNV12FrameOutputContext?,
        audioContext: SW_AV1AudioWriterContext?
    ) async throws -> DecodedVideoResult {
        guard let audioContext else {
            // The C decode blocks until the last frame, so Cancel has to reach it through the context.
            do {
                return try await withTaskCancellationHandler {
                    try decode(
                        sourceURL: sourceURL,
                        maximumFrameCount: maximumFrameCount,
                        context: videoContext,
                        nv12Context: nv12Context
                    )
                } onCancel: {
                    videoContext.requestCancellation()
                }
            } catch {
                if Task.isCancelled {
                    throw CancellationError()
                }
                throw error
            }
        }

        let state = ConcurrentMediaDecodeState()
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    state.attach(continuation)
                    DispatchQueue.global(qos: .userInitiated).async {
                        let result = Result {
                            try decode(
                                sourceURL: sourceURL,
                                maximumFrameCount: maximumFrameCount,
                                context: videoContext,
                                nv12Context: nv12Context
                            )
                        }
                        if case .failure = result {
                            audioContext.requestCancellation()
                        }
                        state.completeVideo(result)
                    }
                    DispatchQueue.global(qos: .userInitiated).async {
                        let result = Result {
                            try decodeAudio(sourceURL: sourceURL, context: audioContext)
                        }
                        if case .failure = result {
                            videoContext.requestCancellation()
                        }
                        state.completeAudio(result)
                    }
                }
            } onCancel: {
                videoContext.requestCancellation()
                audioContext.requestCancellation()
            }
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw error
        }
    }

    private static func decode(
        sourceURL: URL,
        maximumFrameCount: Int32,
        context: SW_AV1FrameWriterContext,
        nv12Context: SW_FFmpegNV12FrameOutputContext?
    ) throws -> DecodedVideoResult {
        var result = TaptionFFmpegDecodeBridgeProbeResult()
        var errorBuffer = [CChar](repeating: 0, count: 2_048)
        let status: Int32 = sourceURL.path.withCString { sourcePath in
            if let nv12Context {
                return taption_ffmpeg_decode_bridge_decode_video_to_nv12(
                    sourcePath,
                    maximumFrameCount,
                    ffmpegDecodeBridgeNV12AcquireCallback,
                    ffmpegDecodeBridgeNV12CommitCallback,
                    Unmanaged.passUnretained(nv12Context).toOpaque(),
                    &result,
                    &errorBuffer,
                    Int32(errorBuffer.count)
                )
            }
            return taption_ffmpeg_decode_bridge_decode_video_to_bgra(
                sourcePath,
                maximumFrameCount,
                ffmpegDecodeBridgeFrameCallback,
                Unmanaged.passUnretained(context).toOpaque(),
                &result,
                &errorBuffer,
                Int32(errorBuffer.count)
            )
        }
        guard status == 0 else {
            // The acquire callback also stops when a previous asynchronous append failed.
            // Preserve that writer error instead of reporting a secondary buffer failure.
            try Task.checkCancellation()
            if let writerError = context.snapshotError() { throw writerError }
            throw SW_FFmpegDecodeBridgeRunnerError.decodeFailed(
                status: status,
                message: String(cString: errorBuffer)
            )
        }
        return DecodedVideoResult(
            frameCount: Int(result.frameCount),
            width: Int(result.width),
            height: Int(result.height),
            averageFrameRate: result.averageFrameRate,
            codecName: stringFromCStringBuffer(result.codecName),
            pixelFormatName: stringFromCStringBuffer(result.pixelFormatName)
        )
    }

    private static func probeAudioIfPresent(
        sourceURL: URL,
        preserveAudioWhenPossible: Bool
    ) throws -> TaptionFFmpegDecodeBridgeAudioProbeResult? {
        guard preserveAudioWhenPossible else { return nil }

        var result = TaptionFFmpegDecodeBridgeAudioProbeResult()
        var errorBuffer = [CChar](repeating: 0, count: 2_048)
        let status = sourceURL.path.withCString { sourcePath in
            taption_ffmpeg_decode_bridge_probe_audio_s16(
                sourcePath,
                &result,
                &errorBuffer,
                Int32(errorBuffer.count)
            )
        }
        if status == -11 {
            return nil
        }
        guard status == 0 else {
            throw SW_FFmpegDecodeBridgeRunnerError.probeFailed(
                status: status,
                message: String(cString: errorBuffer)
            )
        }
        guard result.sampleRate > 0, result.channelCount > 0 else {
            throw SW_FFmpegDecodeBridgeRunnerError.writerStartFailed(
                "The audio probe reported an invalid sample rate or channel count."
            )
        }
        return result
    }

    private static func makeAudioConfiguration(
        probe: TaptionFFmpegDecodeBridgeAudioProbeResult,
        outputCodec: TaptionAudioCodec
    ) -> SW_AV1NativeAudioEncodingConfiguration {
        let sampleRate = Double(probe.sampleRate)
        let channelCount = Int(probe.channelCount)
        return SW_AV1NativeAudioEncodingConfiguration(
            sourceTrack: TaptionAudioTrackInfo(
                codec: .pcm,
                channelCount: channelCount,
                sampleRate: sampleRate
            ),
            outputCodec: outputCodec,
            sampleRate: sampleRate,
            channelCount: channelCount,
            targetBitrate: min(max(channelCount * 96_000, 96_000), 512_000)
        )
    }

    private static func decodeAudio(
        sourceURL: URL,
        context: SW_AV1AudioWriterContext
    ) throws {
        var result = TaptionFFmpegDecodeBridgeAudioProbeResult()
        var errorBuffer = [CChar](repeating: 0, count: 2_048)
        let status = sourceURL.path.withCString { sourcePath in
            taption_ffmpeg_decode_bridge_decode_audio_s16(
                sourcePath,
                ffmpegDecodeBridgeAudioFrameCallback,
                Unmanaged.passUnretained(context).toOpaque(),
                &result,
                &errorBuffer,
                Int32(errorBuffer.count)
            )
        }
        guard status == 0 else {
            throw SW_FFmpegDecodeBridgeRunnerError.decodeFailed(
                status: status,
                message: String(cString: errorBuffer)
            )
        }
        if let error = context.snapshotError() {
            throw error
        }
    }

    private static func writerVideoOutputSettings(
        targetSize: CGSize,
        targetBitrate: Int?,
        frameRate: Double,
        optimizationProfile: TaptionEncodingOptimizationProfile,
        color: TaptionColorDescription,
        pixelAspectRatioHorizontalSpacing: Int,
        pixelAspectRatioVerticalSpacing: Int
    ) -> [String: Any] {
        let width = max(2, Int(targetSize.width.rounded()))
        let height = max(2, Int(targetSize.height.rounded()))
        let estimatedBitrate = min(
            max(
                targetBitrate ?? Int(Double(width * height) * max(frameRate, 1) * 0.25),
                700_000
            ),
            200_000_000
        )
        var compressionProperties = VideoEncoding.compression(
            codec: .hevc, tenBit: false, bitrate: estimatedBitrate, allowReordering: false, includeProfile: false
        )
        compressionProperties[AVVideoExpectedSourceFrameRateKey] = Int(max(frameRate.rounded(), 1))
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
        if let colorProperties = SW_AV1HEVCWriterColorProperties.make(for: color) {
            outputSettings[AVVideoColorPropertiesKey] = colorProperties
        }
        if let pixelAspectRatio = SW_FFmpegDecodeBridgeWriterMetadata.pixelAspectRatio(
            horizontalSpacing: pixelAspectRatioHorizontalSpacing,
            verticalSpacing: pixelAspectRatioVerticalSpacing
        ) {
            outputSettings[AVVideoPixelAspectRatioKey] = pixelAspectRatio
        }
        return outputSettings
    }

    private static func pixelBufferAttributes(
        size: CGSize,
        pixelFormat: OSType
    ) -> [String: Any] {
        var attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferWidthKey as String: max(2, Int(size.width.rounded())),
            kCVPixelBufferHeightKey as String: max(2, Int(size.height.rounded())),
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ]
        if pixelFormat == kCVPixelFormatType_32BGRA {
            attributes[kCVPixelBufferCGImageCompatibilityKey as String] = true
            attributes[kCVPixelBufferCGBitmapContextCompatibilityKey as String] = true
        }
        return attributes
    }

    private static func avFileType(for outputURL: URL) -> AVFileType {
        outputURL.pathExtension.lowercased() == "mov" ? .mov : .mp4
    }

    private static func normalizedFrameRate(_ rawValue: Double) -> Double {
        guard rawValue.isFinite,
              rawValue >= 1,
              rawValue <= 240 else {
            return 30
        }
        return rawValue
    }

    /// The frame to write, or `nil` when the source's own frame is already what was asked for.
    ///
    /// `nil` keeps the fast direct-NV12 path, which can only be used when the decoded picture and the written
    /// frame are the same size. A real resize therefore always goes through the BGRA path and is placed by
    /// `SW_AV1FrameWriterContext`, exactly as the VLC route does.
    private static func resizedTargetSize(
        _ requested: TaptionPixelSize?,
        sourceSize: CGSize,
        sourceDisplaySize: CGSize
    ) -> CGSize? {
        guard let requested,
              requested.isValid else {
            return nil
        }
        // HEVC codes whole 2×2 blocks and the writer pool cannot allocate an odd frame.
        let width = evenDimension(requested.width)
        let height = evenDimension(requested.height)
        // "Keep the source" reaches here as one of two sizes, because the plan fills its target from whichever
        // size the app measured: the coded frame or the shape the picture is shown with. Matching either one
        // means the frame must not change, so an anamorphic source keeps its width in the sample aspect ratio
        // instead of being written out as square pixels.
        for unchanged in [sourceSize, sourceDisplaySize]
        where width == Int(unchanged.width.rounded()) && height == Int(unchanged.height.rounded()) {
            return nil
        }
        return CGSize(width: width, height: height)
    }

    private static func evenDimension(_ value: Int) -> Int {
        let clamped = max(2, value)
        return clamped.isMultiple(of: 2) ? clamped : clamped - 1
    }

    /// The written frame rate and the fraction of decoded frames to keep to reach it.
    ///
    /// Only a ceiling can be honoured: the bridge has no frame to give when a higher rate is requested, and
    /// padding the tail (the legacy hold path) does not raise a rate either. A request at or above the source's
    /// rate therefore leaves the source rate alone.
    private static func outputFramePlan(
        sourceFrameRate: Double,
        requestedFrameRate: TaptionRationalFrameRate?
    ) -> (frameRate: Double, decimationRatio: Double) {
        guard let requestedFrameRate else {
            return (sourceFrameRate, 1)
        }
        let requested = requestedFrameRate.value
        guard requested.isFinite,
              requested >= 1,
              requested < sourceFrameRate,
              CMTimeCompare(SW_FrameTiming.frameDuration(framesPerSecond: requested),
                            SW_FrameTiming.frameDuration(framesPerSecond: sourceFrameRate)) != 0 else {
            return (sourceFrameRate, 1)
        }
        return (requested, requested / sourceFrameRate)
    }

    private static func stringFromCStringBuffer<T>(_ buffer: T) -> String {
        var mutableBuffer = buffer
        let capacity = MemoryLayout<T>.size / MemoryLayout<CChar>.size
        return withUnsafePointer(to: &mutableBuffer) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: capacity) { cStringPointer in
                String(cString: cStringPointer)
            }
        }
    }

    private static func finishWriter(_ writer: AVAssetWriter) async throws {
        try await SW_FFmpegDecodeBridgeAssetWriterBox(writer).finish()
    }
}

private nonisolated func ffmpegDecodeBridgeFrameWriterContext(
    from opaque: UnsafeMutableRawPointer?
) -> SW_AV1FrameWriterContext? {
    guard let opaque else { return nil }
    return Unmanaged<SW_AV1FrameWriterContext>.fromOpaque(opaque).takeUnretainedValue()
}

private nonisolated func ffmpegDecodeBridgeNV12OutputContext(
    from opaque: UnsafeMutableRawPointer?
) -> SW_FFmpegNV12FrameOutputContext? {
    guard let opaque else { return nil }
    return Unmanaged<SW_FFmpegNV12FrameOutputContext>.fromOpaque(opaque).takeUnretainedValue()
}

private nonisolated func ffmpegDecodeBridgeNV12AcquireCallback(
    _ frame: UnsafeMutablePointer<TaptionFFmpegDecodeBridgeWritableNV12Frame>?,
    _ opaque: UnsafeMutableRawPointer?
) -> Int32 {
    guard let frame,
          let context = ffmpegDecodeBridgeNV12OutputContext(from: opaque) else {
        return -1
    }
    return context.acquire(frame)
}

private nonisolated func ffmpegDecodeBridgeNV12CommitCallback(
    _ frame: UnsafeMutablePointer<TaptionFFmpegDecodeBridgeWritableNV12Frame>?,
    _ opaque: UnsafeMutableRawPointer?
) -> Int32 {
    guard let frame,
          let context = ffmpegDecodeBridgeNV12OutputContext(from: opaque) else {
        return -1
    }
    return context.commit(frame)
}

private nonisolated func ffmpegDecodeBridgeFrameCallback(
    _ frame: UnsafePointer<TaptionFFmpegDecodeBridgeFrame>?,
    _ opaque: UnsafeMutableRawPointer?
) -> Int32 {
    guard let frame,
          let context = ffmpegDecodeBridgeFrameWriterContext(from: opaque),
          !context.shouldAbort,
          let pixelBuffer = context.makeDecodePixelBuffer(),
          frame.pointee.width > 0,
          frame.pointee.height > 0,
          frame.pointee.bytesPerRow > 0,
          let sourceBaseAddress = frame.pointee.bgraBytes else {
        return -1
    }

    guard SW_FFmpegDecodeBridgeWriterMetadata.copyBGRA(
        from: sourceBaseAddress,
        width: Int(frame.pointee.width),
        height: Int(frame.pointee.height),
        bytesPerRow: Int(frame.pointee.bytesPerRow),
        to: pixelBuffer
    ) else { return -2 }

    context.appendDecodedPixelBuffer(pixelBuffer, sourcePTS: frame.pointee.ptsSeconds)
    return 0
}

private nonisolated func ffmpegDecodeBridgeAudioFrameCallback(
    _ frame: UnsafePointer<TaptionFFmpegDecodeBridgeAudioFrame>?,
    _ opaque: UnsafeMutableRawPointer?
) -> Int32 {
    guard let frame,
          let opaque,
          let samples = frame.pointee.interleavedS16Samples,
          frame.pointee.sampleCount > 0 else {
        return -1
    }
    let context = Unmanaged<SW_AV1AudioWriterContext>.fromOpaque(opaque).takeUnretainedValue()
    guard !context.shouldAbort,
          frame.pointee.sampleRate == context.sampleRate,
          frame.pointee.channelCount == context.channelCount else {
        return -2
    }
    let ptsMicroseconds = Int64(max(frame.pointee.ptsSeconds, 0) * 1_000_000)
    context.appendAudioSamples(
        samples,
        sampleCount: UInt32(frame.pointee.sampleCount),
        ptsMicroseconds: ptsMicroseconds
    )
    return context.shouldAbort ? -3 : 0
}
#endif
