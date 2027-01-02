import BokkiEncoderCore
import Accelerate
import AudioToolbox
import CLibVLC
@preconcurrency import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import Darwin
import Foundation

/// Bound one uninterrupted wait for a sample, never the duration of the conversion.
/// A codec service can stop accepting frames while AVAssetWriter still reports .writing.
enum WriterReadiness {
    nonisolated static func failure(stopped: Error?, deadline: DispatchTime, now: DispatchTime = .now()) -> Error? {
        if let stopped { return stopped }
        guard now >= deadline else { return nil }
        return NSError(domain: "TaptionEncoder", code: -123, userInfo: [
            NSLocalizedDescriptionKey: "The media writer did not accept the next sample for two minutes."
        ])
    }
}

extension AVAssetWriter {
    /// Why no input of this writer will be ready again, or nil while it is still writing.
    nonisolated var errorIfNoLongerWriting: Error? {
        guard status != .writing else { return nil }
        return error ?? NSError(
            domain: "TaptionEncoder",
            code: -122,
            userInfo: [NSLocalizedDescriptionKey: "The video file writer stopped before the conversion finished."]
        )
    }

    /// Stops a writer that a failed conversion leaves behind and removes the half-written file. A writer that
    /// completed is left alone: its file is the conversion's output.
    nonisolated func abandonUnfinishedOutput() {
        guard status != .completed else { return }
        if status == .writing {
            cancelWriting()
        }
        do {
            try MediaFileIdentity.removeTemporaryFileIfPresent(outputURL)
        } catch {
            AppLogger.warning(
                "A half-written conversion output could not be removed",
                category: .encoding,
                metadata: ["output": outputURL.lastPathComponent, "error": error.localizedDescription]
            )
        }
    }
}

private final class SW_SendableSampleBufferBox: @unchecked Sendable {
    let sampleBuffer: CMSampleBuffer

    init(_ sampleBuffer: CMSampleBuffer) {
        self.sampleBuffer = sampleBuffer
    }
}

final class SW_AV1AudioWriterContext: @unchecked Sendable {
    private let writer: AVAssetWriter
    private let audioInput: AVAssetWriterInput
    private let isAMR: Bool
    let sampleRate: Int
    let channelCount: Int
    private let bytesPerFrame: Int
    private let backpressureSleepMicroseconds: UInt32
    private let formatDescription: CMAudioFormatDescription
    private let stateLock = NSLock()
    private let writerQueue = DispatchQueue(label: "com.taption.encoder.av1-software.audio")
    private let sampleQueueSlots: DispatchSemaphore

    nonisolated(unsafe) private var currentSampleCountStorage: Int64 = 0
    nonisolated(unsafe) private var scheduledSampleCountStorage: Int64 = 0
    nonisolated(unsafe) private var pendingSampleBufferCountStorage = 0
    nonisolated(unsafe) private var sampleBufferCountStorage = 0
    nonisolated(unsafe) private var backpressureWaitCountStorage = 0
    nonisolated(unsafe) private var backpressureWaitMicrosecondsStorage: Int64 = 0
    nonisolated(unsafe) private var firstPTSMicrosecondsStorage: Int64?
    private let preserveTrackStart: Bool
    nonisolated var audioStartSeconds: Double {
        stateLock.lock()
        defer { stateLock.unlock() }
        return preserveTrackStart ? Double(firstPTSMicrosecondsStorage ?? 0) / 1_000_000 : 0
    }
    nonisolated(unsafe) private var soundStartSettledStorage = false
    nonisolated(unsafe) private var heldSoundStorage: [(bytes: [UInt8], sampleCount: UInt32, pts: Int64)] = []
    nonisolated(unsafe) private var heldSampleCountStorage = 0
    nonisolated(unsafe) private var startLeadMicrosecondsStorage: Int64?
    nonisolated(unsafe) private var leadingSilenceSamplesStorage = 0
    /// Where the output's time 0 is, on the clock of the sound's time stamps: on the clocked decode when the
    /// source's time 0 plays, once the playback clock has settled; without the clock the first picture's time
    /// stamp. The first sound's distance from it is silence written before the sound. Until it is known the sound
    /// is held back.
    nonisolated(unsafe) var playbackOrigin: (() -> Int64?)?
    nonisolated(unsafe) private var didWriteAnySamplesStorage = false
    nonisolated(unsafe) private var didDrainStorage = false
    nonisolated(unsafe) private var pendingError: Error?
    nonisolated(unsafe) private var cancellationRequested = false

    init(
        writer: AVAssetWriter,
        audioInput: AVAssetWriterInput,
        configuration: SW_AV1NativeAudioEncodingConfiguration,
        preserveTrackStart: Bool = false,
        maximumPendingSampleBufferCount: Int = 1,
        backpressureSleepMicroseconds: UInt32 = 2_000
    ) throws {
        self.writer = writer
        self.audioInput = audioInput
        self.isAMR = configuration.sourceTrack.codec == .amr
        self.preserveTrackStart = preserveTrackStart
        self.sampleRate = max(Int(configuration.sampleRate.rounded()), 8_000)
        self.channelCount = max(configuration.channelCount, 1)
        self.bytesPerFrame = self.channelCount * MemoryLayout<Int16>.size
        self.backpressureSleepMicroseconds = max(backpressureSleepMicroseconds, 100)
        self.sampleQueueSlots = DispatchSemaphore(value: max(maximumPendingSampleBufferCount, 1))
        self.formatDescription = try Self.makeFormatDescription(
            sampleRate: self.sampleRate,
            channelCount: self.channelCount,
            bytesPerFrame: self.bytesPerFrame
        )
    }

    nonisolated var didWriteAnySamples: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return didWriteAnySamplesStorage
    }

    nonisolated var didDrain: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return didDrainStorage
    }

    nonisolated var shouldAbort: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cancellationRequested || pendingError != nil
    }

    nonisolated func snapshotError() -> Error? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return pendingError
    }

    nonisolated func metricsSnapshot() -> (
        sampleBufferCount: Int,
        sampleCount: Int64,
        backpressureWaitCount: Int,
        backpressureWaitMicroseconds: Int64
    ) {
        stateLock.lock()
        defer { stateLock.unlock() }
        return (
            sampleBufferCount: sampleBufferCountStorage,
            sampleCount: currentSampleCountStorage,
            backpressureWaitCount: backpressureWaitCountStorage,
            backpressureWaitMicroseconds: backpressureWaitMicrosecondsStorage
        )
    }

    nonisolated func requestCancellation() {
        stateLock.lock()
        cancellationRequested = true
        stateLock.unlock()
    }

    nonisolated func appendAudioSamples(
        _ samples: UnsafeRawPointer,
        sampleCount: UInt32,
        ptsMicroseconds: Int64
    ) {
        guard sampleCount > 0 else {
            return
        }
        if holdsUntilTheSoundStartIsKnown(samples, sampleCount: sampleCount, ptsMicroseconds: ptsMicroseconds) {
            return
        }

        let byteCount = Int(sampleCount) * bytesPerFrame

        while sampleQueueSlots.wait(timeout: .now() + .milliseconds(50)) != .success {
            stateLock.lock()
            let shouldAbort = cancellationRequested || pendingError != nil
            stateLock.unlock()
            if shouldAbort {
                return
            }
        }

        stateLock.lock()
        let shouldAbort = cancellationRequested || pendingError != nil
        if !shouldAbort {
            if firstPTSMicrosecondsStorage == nil {
                firstPTSMicrosecondsStorage = ptsMicroseconds
            }
            let baseline = firstPTSMicrosecondsStorage ?? ptsMicroseconds
            let fallbackMicroseconds = (scheduledSampleCountStorage * 1_000_000)
                / Int64(max(sampleRate, 1))
            let normalizedMicroseconds = max(ptsMicroseconds - baseline, fallbackMicroseconds)
                + (preserveTrackStart ? baseline : 0)
            scheduledSampleCountStorage += Int64(sampleCount)
            pendingSampleBufferCountStorage += 1
            didDrainStorage = false
            stateLock.unlock()

            do {
                let sampleBuffer = try makeSampleBuffer(
                    samples: samples,
                    byteCount: byteCount,
                    sampleCount: Int(sampleCount),
                    presentationTime: CMTime(value: normalizedMicroseconds, timescale: 1_000_000)
                )
                enqueueSampleBuffer(sampleBuffer, sampleCount: Int(sampleCount))
            } catch {
                finishPendingSampleBuffer(error: error)
            }
        } else {
            stateLock.unlock()
            sampleQueueSlots.signal()
        }
    }

    /// What was found about where the sound starts on the clocked decode, for the log.
    nonisolated var startLeadDescription: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let lead = startLeadMicrosecondsStorage else {
            return "none"
        }
        return String(format: "%+.3f s, silence %d samples", Double(lead) / 1_000_000, leadingSilenceSamplesStorage)
    }

    /// Keeps the sound back while the playback clock is too new to say where the sound starts, at most
    /// `SW_StreamStart.longestHeldSoundSeconds`. Returns false once the sound can be written.
    private func holdsUntilTheSoundStartIsKnown(
        _ samples: UnsafeRawPointer,
        sampleCount: UInt32,
        ptsMicroseconds: Int64
    ) -> Bool {
        guard let playbackOrigin else {
            return false
        }
        stateLock.lock()
        let settled = soundStartSettledStorage
        stateLock.unlock()
        guard !settled else {
            return false
        }
        let origin = playbackOrigin()
        stateLock.lock()
        let heldLimit = Int(SW_StreamStart.longestHeldSoundSeconds * Double(sampleRate))
        if origin == nil, heldSampleCountStorage < heldLimit {
            let bytes = [UInt8](UnsafeRawBufferPointer(start: samples, count: Int(sampleCount) * bytesPerFrame))
            heldSoundStorage.append((bytes: bytes, sampleCount: sampleCount, pts: ptsMicroseconds))
            heldSampleCountStorage += Int(sampleCount)
            stateLock.unlock()
            return true
        }
        stateLock.unlock()
        releaseHeldSound(origin: origin, nextSoundMicroseconds: ptsMicroseconds)
        return false
    }

    /// Writes silence for the part of the source before the first sound, then the sound held back. Runs once.
    private func releaseHeldSound(origin: Int64?, nextSoundMicroseconds: Int64?) {
        stateLock.lock()
        // A drain or flush before any sound came (a player that reports stopped before it starts) decides nothing.
        guard playbackOrigin != nil, !soundStartSettledStorage,
              nextSoundMicroseconds != nil || !heldSoundStorage.isEmpty else {
            stateLock.unlock()
            return
        }
        soundStartSettledStorage = true
        let held = heldSoundStorage
        heldSoundStorage = []
        heldSampleCountStorage = 0
        stateLock.unlock()

        if let origin, let firstSound = held.first?.pts ?? nextSoundMicroseconds {
            let silence = SW_StreamStart.silenceBeforeSound(
                firstSoundMicroseconds: firstSound,
                playbackOriginMicroseconds: origin,
                sampleRate: sampleRate,
                isAMR: isAMR
            )
            stateLock.lock()
            startLeadMicrosecondsStorage = firstSound &- origin
            leadingSilenceSamplesStorage = silence
            stateLock.unlock()
            if silence > 0 {
                let chunk = 4_096
                let zeros = [UInt8](repeating: 0, count: chunk * bytesPerFrame)
                zeros.withUnsafeBytes { buffer in
                    guard let base = buffer.baseAddress else { return }
                    var written = 0
                    while written < silence {
                        let count = min(chunk, silence - written)
                        let pts = origin + Int64(written) * 1_000_000 / Int64(sampleRate)
                        appendAudioSamples(base, sampleCount: UInt32(count), ptsMicroseconds: pts)
                        written += count
                    }
                }
            }
        }
        for part in held {
            part.bytes.withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress else { return }
                appendAudioSamples(base, sampleCount: part.sampleCount, ptsMicroseconds: part.pts)
            }
        }
    }

    private func enqueueSampleBuffer(
        _ sampleBuffer: CMSampleBuffer,
        sampleCount: Int
    ) {
        let sampleBufferBox = SW_SendableSampleBufferBox(sampleBuffer)
        writerQueue.async { [self, sampleBufferBox] in
            defer { finishPendingSampleBuffer(error: nil) }

            stateLock.lock()
            let shouldAbort = cancellationRequested || pendingError != nil
            stateLock.unlock()
            guard !shouldAbort else { return }

            let deadline = DispatchTime.now() + .seconds(120)
            while !audioInput.isReadyForMoreMediaData {
                stateLock.lock()
                let cancelled = cancellationRequested || pendingError != nil
                backpressureWaitCountStorage += 1
                backpressureWaitMicrosecondsStorage += Int64(backpressureSleepMicroseconds)
                stateLock.unlock()
                if cancelled {
                    return
                }
                if let stopped = WriterReadiness.failure(stopped: writer.errorIfNoLongerWriting, deadline: deadline) {
                    stateLock.lock()
                    pendingError = pendingError ?? stopped
                    stateLock.unlock()
                    return
                }
                usleep(backpressureSleepMicroseconds)
            }

            guard audioInput.append(sampleBufferBox.sampleBuffer) else {
                stateLock.lock()
                pendingError = NSError(
                    domain: "TaptionEncoder",
                    code: -113,
                    userInfo: [NSLocalizedDescriptionKey: "Failed to append bundled software audio samples."]
                )
                stateLock.unlock()
                return
            }

            stateLock.lock()
            currentSampleCountStorage += Int64(sampleCount)
            sampleBufferCountStorage += 1
            didWriteAnySamplesStorage = true
            stateLock.unlock()
        }
    }

    private func finishPendingSampleBuffer(error: Error?) {
        stateLock.lock()
        if pendingError == nil, let error {
            pendingError = error
        }
        pendingSampleBufferCountStorage = max(pendingSampleBufferCountStorage - 1, 0)
        stateLock.unlock()
        sampleQueueSlots.signal()
    }

    nonisolated func flush() {
        releaseHeldSound(origin: playbackOrigin?(), nextSoundMicroseconds: nil)
        stateLock.lock()
        didDrainStorage = true
        stateLock.unlock()
    }

    nonisolated func markDrained() {
        releaseHeldSound(origin: playbackOrigin?(), nextSoundMicroseconds: nil)
        stateLock.lock()
        didDrainStorage = true
        stateLock.unlock()
    }

    nonisolated func finishAudioInput() throws {
        releaseHeldSound(origin: playbackOrigin?(), nextSoundMicroseconds: nil)
        let finishError: Error? = writerQueue.sync {
            stateLock.lock()
            let pending = pendingError
            let wroteAnySamples = didWriteAnySamplesStorage
            stateLock.unlock()

            if let pending {
                return pending
            }
            guard wroteAnySamples else {
                return NSError(
                    domain: "TaptionEncoder",
                    code: -114,
                    userInfo: [NSLocalizedDescriptionKey: "Bundled software audio decoding did not produce samples."]
                )
            }
            audioInput.markAsFinished()
            return nil
        }

        if let finishError {
            throw finishError
        }
    }

    private func makeSampleBuffer(
        samples: UnsafeRawPointer,
        byteCount: Int,
        sampleCount: Int,
        presentationTime: CMTime
    ) throws -> CMSampleBuffer {
        let blockBuffer = try Self.makeBlockBuffer(
            copying: samples,
            byteCount: byteCount
        )
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
            presentationTimeStamp: presentationTime,
            decodeTimeStamp: .invalid
        )
        var sampleSize = bytesPerFrame
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: sampleCount,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )

        guard status == noErr, let sampleBuffer else {
            throw NSError(
                domain: "TaptionEncoder",
                code: -115,
                userInfo: [NSLocalizedDescriptionKey: "Failed to create bundled software audio sample buffer."]
            )
        }
        return sampleBuffer
    }

    private static func makeFormatDescription(
        sampleRate: Int,
        channelCount: Int,
        bytesPerFrame: Int
    ) throws -> CMAudioFormatDescription {
        var streamDescription = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(bytesPerFrame),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(bytesPerFrame),
            mChannelsPerFrame: UInt32(channelCount),
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var description: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &streamDescription,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &description
        )

        guard status == noErr, let description else {
            throw NSError(
                domain: "TaptionEncoder",
                code: -116,
                userInfo: [NSLocalizedDescriptionKey: "Failed to create bundled software audio format description."]
            )
        }
        return description
    }

    private static func makeBlockBuffer(
        copying samples: UnsafeRawPointer,
        byteCount: Int
    ) throws -> CMBlockBuffer {
        var blockBuffer: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: 0,
            blockBufferOut: &blockBuffer
        )

        guard createStatus == kCMBlockBufferNoErr,
              let blockBuffer else {
            throw NSError(
                domain: "TaptionEncoder",
                code: -117,
                userInfo: [NSLocalizedDescriptionKey: "Failed to allocate bundled software audio block buffer."]
            )
        }

        let replaceStatus = CMBlockBufferReplaceDataBytes(
            with: samples,
            blockBuffer: blockBuffer,
            offsetIntoDestination: 0,
            dataLength: byteCount
        )

        guard replaceStatus == kCMBlockBufferNoErr else {
            throw NSError(
                domain: "TaptionEncoder",
                code: -118,
                userInfo: [NSLocalizedDescriptionKey: "Failed to copy bundled software audio bytes into the block buffer."]
            )
        }

        return blockBuffer
    }
}

private final class SW_SendablePixelBufferBox: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer

    init(_ pixelBuffer: CVPixelBuffer) {
        self.pixelBuffer = pixelBuffer
    }
}

/// Frame timing shared by the bundled FFmpeg bridge and the libvlc path, so both stamp frames the same way.
///
/// A duration rounded to a 1/600 tick turns 29.97 into 30 fps, and the picture then runs ahead of the sound by
/// about 3.6 s an hour. An NTSC rate is kept as its exact 1001/(N×1000) ratio; any other rate uses a 90 kHz tick,
/// which divides every common integer rate exactly.
enum SW_FrameTiming {
    /// Uncapped RAW can have variable intervals even when its nominal rate
    /// is integral. Keep the camera clock and normalize only its origin.
    struct CameraTimeline {
        private var first: CMTime?
        private(set) var last: CMTime?

        mutating func next(seconds: Double, start: CMTime, duration: CMTime) -> CMTime {
            let stamp = seconds.isFinite && seconds >= 0
                ? CMTime(seconds: seconds, preferredTimescale: duration.timescale) : .invalid
            guard let first, let last else {
                self.first = stamp.isNumeric ? stamp : .zero
                self.last = start
                return start
            }
            let candidate = CMTimeAdd(start, CMTimeSubtract(stamp, first))
            let next = candidate.isNumeric && candidate > last ? candidate : CMTimeAdd(last, duration)
            self.last = next
            return next
        }
    }

    /// Match rounded metadata (23.976, 29.97, 59.94) without conflating it with integral rates.
    static func ratesMatch(_ a: Double, _ b: Double) -> Bool {
        a.isFinite && b.isFinite && a > 0 && b > 0 && abs(a - b) < 0.0015
    }

    static func frameDuration(framesPerSecond: Double) -> CMTime {
        EncoderOutputPolicy.frameDuration(framesPerSecond: framesPerSecond)
    }

    static func presentationTime(frameIndex: Int, frameDuration: CMTime) -> CMTime {
        CMTimeMultiply(frameDuration, multiplier: Int32(clamping: max(frameIndex, 0)))
    }

    /// How many copies of the last frame may be appended to reach the probed duration. Holding covers a decoder
    /// that stops a little early; a corrupt stream that reports a day-long duration must not fill the disk.
    static func maximumHeldFrameCount(decodedFrameCount: Int, frameDuration: CMTime) -> Int {
        let seconds = frameDuration.seconds
        let twoSecondsOfFrames = seconds.isFinite && seconds > 0 ? Int((2.0 / seconds).rounded()) : 60
        return max(twoSecondsOfFrames, max(decodedFrameCount, 0) / 10)
    }

    /// Whether the written picture ends clearly before the source's does. A decoder that falls behind the playback
    /// clock loses frames, and with a full-length sound track the file's own duration does not show it. The margin
    /// leaves room for a probed length or frame rate that is a little off.
    static func isVideoCutShort(writtenSeconds: Double, sourceSeconds: Double) -> Bool {
        guard sourceSeconds.isFinite, sourceSeconds > 0 else { return false }
        return writtenSeconds < sourceSeconds - max(0.5, sourceSeconds * 0.05)
    }

    /// How long the source's picture is. The container's duration is that of its longest track, so a readable video
    /// track that is shorter wins. Without one, sound may outlast the picture, so a source with sound is only taken
    /// to reach as far as the last new picture that was shown.
    static func sourceVideoSeconds(
        containerSeconds: Double,
        videoTrackSeconds: Double?,
        sourceHasAudio: Bool,
        latestNewPictureEndSeconds: Double
    ) -> Double {
        if let videoTrackSeconds, videoTrackSeconds.isFinite, videoTrackSeconds > 0 {
            return min(containerSeconds, videoTrackSeconds)
        }
        return sourceHasAudio ? min(containerSeconds, latestNewPictureEndSeconds) : containerSeconds
    }
}

/// Decides how many output frames one picture from libvlc's video output is worth.
///
/// The video output hands the last picture over again whenever nothing new has been shown for 80 ms: while playback
/// is starting, between the frames of a low frame rate source, and when it stops. Written as frames, those copies
/// delay the picture behind the sound and push the same number of real frames off the end. A repeat looks exactly like
/// a source that holds still, so the playback clock tells them apart: a picture that has not changed is only written
/// for the source frame times that have passed since it first appeared.
struct SW_VLCRepeatedPictureFilter {
    /// The jumps measured on a device with a 4K source reached 175 ms.
    private static let unsettledClockMilliseconds: Int64 = 300
    /// A held picture is handed over again every 80 ms, so one delivery never stands for much time. A longer step is
    /// a jump of the clock, and writing it out would fill the output with copies.
    private static let longestCatchUpSeconds = 1.0
    private let frameDurationSeconds: Double
    private var firstShownMilliseconds: Int64 = 0
    private var framesOfCurrentPicture = 0
    /// The latest playback time at which a new picture appeared: how far into the source the picture reached.
    private(set) var latestNewPictureMilliseconds: Int64 = 0

    init(frameDurationSeconds: Double) {
        self.frameDurationSeconds = frameDurationSeconds.isFinite && frameDurationSeconds > 0
            ? frameDurationSeconds
            : 1.0 / 30.0
    }

    mutating func frameCount(isSamePictureAsBefore: Bool, mediaTimeMilliseconds: Int64) -> Int {
        guard isSamePictureAsBefore, framesOfCurrentPicture > 0 else {
            firstShownMilliseconds = max(mediaTimeMilliseconds, 0)
            latestNewPictureMilliseconds = max(latestNewPictureMilliseconds, firstShownMilliseconds)
            framesOfCurrentPicture = 1
            return 1
        }
        // The first readings of a starting clock jump ahead and can step back again, so on a picture that appeared
        // before the clock started they say nothing about how long it has been up. A picture still there after that
        // is one the source holds, and it is then timed from the start, which makes up the copies held back.
        if firstShownMilliseconds == 0, mediaTimeMilliseconds < Self.unsettledClockMilliseconds {
            return 0
        }
        // libvlc reports 0 or -1 before the clock starts and after it stops, which counts as no time passed.
        let elapsed = Double(max(mediaTimeMilliseconds - firstShownMilliseconds, 0)) / 1000
        // The clock is read a few milliseconds around the frame time, never a large part of a frame early.
        let tolerance = min(frameDurationSeconds / 2, 0.02)
        let due = Int((elapsed + tolerance) / frameDurationSeconds) + 1
        let missing = max(due - framesOfCurrentPicture, 0)
        // The frames past the limit count as handled, so the next delivery does not write them either.
        framesOfCurrentPicture += missing
        return min(missing, max(Int((Self.longestCatchUpSeconds / frameDurationSeconds).rounded(.up)), 1))
    }

    /// Compares the visible pixels of two BGRA buffers; the padding at the end of a row is not part of the picture.
    static func showsSamePicture(_ first: CVPixelBuffer, _ second: CVPixelBuffer) -> Bool {
        let width = CVPixelBufferGetWidth(first)
        let height = CVPixelBufferGetHeight(first)
        guard width == CVPixelBufferGetWidth(second),
              height == CVPixelBufferGetHeight(second) else {
            return false
        }
        CVPixelBufferLockBaseAddress(first, .readOnly)
        CVPixelBufferLockBaseAddress(second, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(second, .readOnly)
            CVPixelBufferUnlockBaseAddress(first, .readOnly)
        }
        guard let firstBase = CVPixelBufferGetBaseAddress(first),
              let secondBase = CVPixelBufferGetBaseAddress(second) else {
            return false
        }
        let firstStride = CVPixelBufferGetBytesPerRow(first)
        let secondStride = CVPixelBufferGetBytesPerRow(second)
        return (0..<height).allSatisfy { row in
            memcmp(firstBase + row * firstStride, secondBase + row * secondStride, width * 4) == 0
        }
    }
}

final class SW_AV1FrameWriterContext: @unchecked Sendable {
    nonisolated(unsafe) private let writer: AVAssetWriter
    nonisolated(unsafe) private let videoInput: AVAssetWriterInput
    nonisolated(unsafe) private let adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private let compressedSample: ((CVPixelBuffer, CMTime) throws -> CMSampleBuffer)?
    private let targetSize: CGSize
    private let decodeSize: CGSize
    private let clockwiseRotation: Int
    /// The shape the decoded picture is meant to be shown with, which differs from `decodeSize` when the source
    /// has a sample aspect ratio other than 1:1 (anamorphic DV and VC-1, for example).
    private let sourceDisplaySize: CGSize
    private let needsFrameComposition: Bool
    private let scaleMode: TaptionVideoScaleMode
    private let decimationRatio: Double
    private let frameDuration: CMTime
    private let expectedFrameCount: Int
    private let limitsToExpectedFrameCount: Bool
    private let allowsLegacyFrameHoldToPreserveDuration: Bool
    private let progressFrameStride: Int
    private let backpressureSleepMicroseconds: UInt32
    nonisolated(unsafe) private let progressHandler: (Double) -> Void
    private let stateLock = NSLock()
    #if os(iOS)
    private var heatStart: TimeInterval?
    private var lastSoftwarePictureStart: TimeInterval?
    #endif
    private let coolingCancellation: DispatchSemaphore?
    private let writerQueue = DispatchQueue(label: "com.taption.encoder.av1-software.writer",
                                            autoreleaseFrequency: .workItem)
    private let frameQueueSlots: DispatchSemaphore

    nonisolated(unsafe) private var decodePool: CVPixelBufferPool?
    nonisolated(unsafe) private var lastPixelBufferStorage: CVPixelBuffer?
    nonisolated(unsafe) private var currentFrameCountStorage = 0
    private let preserveTrackStart: Bool
    nonisolated(unsafe) private var videoStartStorage = CMTime.zero
    // Mutated only by the serial writer. Read after finishVideoInput drains it.
    private var cameraTimeline = SW_FrameTiming.CameraTimeline()
    nonisolated var writtenVideoEndSeconds: Double {
        stateLock.lock()
        defer { stateLock.unlock() }
        if let last = cameraTimeline.last { return CMTimeAdd(last, frameDuration).seconds }
        return videoStartStorage.seconds + Double(currentFrameCountStorage) * frameDuration.seconds
    }
    // Count each accepted frame once. A completed append may still be delivering its progress callback
    // when the decoder offers the next frame. Cancellation and writer failures end the run.
    nonisolated(unsafe) private var acceptedFrameCountStorage = 0
    nonisolated(unsafe) private var backpressureWaitCountStorage = 0
    nonisolated(unsafe) private var backpressureWaitMicrosecondsStorage: Int64 = 0
    nonisolated(unsafe) private var didWriteAnyFrame = false
    nonisolated(unsafe) private var pendingError: Error?
    nonisolated(unsafe) private var cancellationRequested = false
    nonisolated(unsafe) private var compositionContext: CIContext?
    nonisolated(unsafe) private var receivedFrameCountStorage = 0
    nonisolated(unsafe) private var mediaTimeMillisecondsStorage: Int64 = 0
    nonisolated(unsafe) private var lastDisplayedPictureStorage: CVPixelBuffer?
    nonisolated(unsafe) private var pictureCaptureStorage: SW_ClockFreeDecode.CapturedPicture?
    nonisolated(unsafe) private var capturedPictureStorage: CVPixelBuffer?
    nonisolated(unsafe) private var repeatedPictureFilter: SW_VLCRepeatedPictureFilter
    nonisolated(unsafe) private var playbackOriginStorage: Int64?

    /// When the source's time 0 plays, on libvlc's clock in microseconds, read once the playback position has
    /// passed `SW_StreamStart.settledPlaybackMilliseconds`.
    nonisolated var playbackOriginMicroseconds: Int64? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return playbackOriginStorage
    }

    init(
        writer: AVAssetWriter,
        videoInput: AVAssetWriterInput,
        adaptor: AVAssetWriterInputPixelBufferAdaptor?,
        compressedSample: ((CVPixelBuffer, CMTime) throws -> CMSampleBuffer)? = nil,
        preserveTrackStart: Bool = false,
        targetSize: CGSize,
        decodeSize: CGSize?,
        displaySize: CGSize? = nil,
        clockwiseRotation: Int = 0,
        scaleMode: TaptionVideoScaleMode,
        frameDuration: CMTime,
        expectedFrameCount: Int,
        limitsToExpectedFrameCount: Bool,
        allowsLegacyFrameHoldToPreserveDuration: Bool,
        decimationRatio: Double = 1,
        sourceFrameDurationSeconds: Double? = nil,
        progressFrameStride: Int = 1,
        maximumPendingFrameCount: Int = 1,
        backpressureSleepMicroseconds: UInt32 = 2_000,
        progressHandler: @escaping (Double) -> Void
    ) {
        self.writer = writer
        self.videoInput = videoInput
        precondition((adaptor == nil) != (compressedSample == nil))
        self.adaptor = adaptor
        self.compressedSample = compressedSample
        self.coolingCancellation = compressedSample == nil ? nil : DispatchSemaphore(value: 0)
        self.preserveTrackStart = preserveTrackStart
        self.targetSize = targetSize
        // LibVLC fills the callbacks in coded orientation. Request the unrotated
        // buffer shape, then orient its pixels before applying fit/fill/stretch.
        let orientedSize = decodeSize ?? targetSize
        self.clockwiseRotation = clockwiseRotation
        self.decodeSize = clockwiseRotation == 90 || clockwiseRotation == 270
            ? CGSize(width: orientedSize.height, height: orientedSize.width) : orientedSize
        self.sourceDisplaySize = displaySize ?? decodeSize ?? targetSize
        self.needsFrameComposition = decodeSize != nil || clockwiseRotation != 0
        self.scaleMode = scaleMode
        self.decimationRatio = decimationRatio.isFinite
            ? min(max(decimationRatio, 0.01), 1)
            : 1
        self.frameDuration = frameDuration
        self.expectedFrameCount = expectedFrameCount
        self.limitsToExpectedFrameCount = limitsToExpectedFrameCount
        self.allowsLegacyFrameHoldToPreserveDuration = allowsLegacyFrameHoldToPreserveDuration
        self.progressFrameStride = max(progressFrameStride, 1)
        self.backpressureSleepMicroseconds = max(backpressureSleepMicroseconds, 100)
        self.progressHandler = progressHandler
        self.repeatedPictureFilter = SW_VLCRepeatedPictureFilter(
            frameDurationSeconds: sourceFrameDurationSeconds ?? frameDuration.seconds
        )
        self.frameQueueSlots = DispatchSemaphore(value: max(maximumPendingFrameCount, 1))
    }

    nonisolated var currentFrameCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return currentFrameCountStorage
    }

    nonisolated var didReachExpectedFrameCount: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return limitsToExpectedFrameCount && acceptedFrameCountStorage >= expectedFrameCount
    }

    nonisolated var shouldAbort: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cancellationRequested || pendingError != nil
    }

    nonisolated func snapshotError() -> Error? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return pendingError
    }

    nonisolated var latestNewPictureSeconds: Double {
        stateLock.lock()
        defer { stateLock.unlock() }
        return Double(repeatedPictureFilter.latestNewPictureMilliseconds) / 1000
    }

    nonisolated func metricsSnapshot() -> (
        frameCount: Int,
        backpressureWaitCount: Int,
        backpressureWaitMicroseconds: Int64
    ) {
        stateLock.lock()
        defer { stateLock.unlock() }
        return (
            frameCount: currentFrameCountStorage,
            backpressureWaitCount: backpressureWaitCountStorage,
            backpressureWaitMicroseconds: backpressureWaitMicrosecondsStorage
        )
    }

    nonisolated func requestCancellation() {
        stateLock.lock()
        let firstRequest = !cancellationRequested
        cancellationRequested = true
        stateLock.unlock()
        if firstRequest, let coolingCancellation {
            coolingCancellation.signal()
            // Cancellation is terminal. A woken producer rechecks the flag
            // under stateLock before accepting another picture.
            frameQueueSlots.signal()
        }
    }

    nonisolated func clearDecodePool() {
        stateLock.lock()
        decodePool = nil
        lastPixelBufferStorage = nil
        lastDisplayedPictureStorage = nil
        stateLock.unlock()
    }

    nonisolated func prepareDecodePoolFormat() -> (width: UInt32, height: UInt32, pitch: UInt32)? {
        let width = Int(max(decodeSize.width.rounded(), 2))
        let height = Int(max(decodeSize.height.rounded(), 2))

        let pool: CVPixelBufferPool? = {
            stateLock.lock()
            defer { stateLock.unlock() }
            if let decodePool {
                return decodePool
            }
            let poolAttributes: [String: Any] = [
                kCVPixelBufferPoolMinimumBufferCountKey as String: 6
            ]
            let pixelBufferAttributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferCGImageCompatibilityKey as String: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
            ]

            var newPool: CVPixelBufferPool?
            let status = CVPixelBufferPoolCreate(
                kCFAllocatorDefault,
                poolAttributes as CFDictionary,
                pixelBufferAttributes as CFDictionary,
                &newPool
            )
            guard status == kCVReturnSuccess else {
                return nil
            }
            decodePool = newPool
            return newPool
        }()

        guard let pool else { return nil }
        var pixelBuffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer) == kCVReturnSuccess,
              let pixelBuffer else {
            return nil
        }
        let pitch = UInt32(CVPixelBufferGetBytesPerRow(pixelBuffer))
        return (width: UInt32(width), height: UInt32(height), pitch: pitch)
    }

    nonisolated func makeDecodePixelBuffer() -> CVPixelBuffer? {
        stateLock.lock()
        let pool = decodePool
        stateLock.unlock()
        guard let pool else { return nil }

        var pixelBuffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer) == kCVReturnSuccess else {
            return nil
        }
        return pixelBuffer
    }

    /// Places a decoded picture in the target frame.
    ///
    /// The decoder fills a buffer that already has the source's own shape, so the three placements are decided
    /// here: `fit` keeps the whole picture and blacks out the rest of the frame, `fill` scales until the frame is
    /// covered and lets the overflow fall outside it, `stretch` maps the picture onto the frame without keeping
    /// its shape.
    nonisolated private func frameForWriting(from decoded: CVPixelBuffer) -> CVPixelBuffer? {
        guard needsFrameComposition else {
            return decoded
        }
        guard let pool = adaptor?.pixelBufferPool else {
            return nil
        }
        var output: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &output) == kCVReturnSuccess,
              let output else {
            return nil
        }

        let bounds = CGRect(origin: .zero, size: targetSize)
        // The placement is decided on the shape the picture is *shown* with, not on the decoded buffer's shape:
        // an anamorphic source carries its width in the sample aspect ratio rather than in its coded pixels.
        let widthRatio = targetSize.width / max(sourceDisplaySize.width, 1)
        let heightRatio = targetSize.height / max(sourceDisplaySize.height, 1)
        let displayScaleX: CGFloat
        let displayScaleY: CGFloat
        switch scaleMode {
        case .fit:
            let scale = min(widthRatio, heightRatio)
            displayScaleX = scale
            displayScaleY = scale
        case .fill:
            let scale = max(widthRatio, heightRatio)
            displayScaleX = scale
            displayScaleY = scale
        case .stretch:
            displayScaleX = widthRatio
            displayScaleY = heightRatio
        }
        let displayedSize = CGSize(
            width: sourceDisplaySize.width * displayScaleX,
            height: sourceDisplaySize.height * displayScaleY
        )
        // Folding the sample aspect ratio into the scale lets the output declare square pixels, which is what
        // the frame it was asked for promises.
        var image = CIImage(cvPixelBuffer: decoded)
        switch clockwiseRotation {
        case 90: image = image.oriented(.right)
        case 180: image = image.oriented(.down)
        case 270: image = image.oriented(.left)
        default: break
        }
        let scaleX = displayScaleX * (sourceDisplaySize.width / max(image.extent.width, 1))
        let scaleY = displayScaleY * (sourceDisplaySize.height / max(image.extent.height, 1))
        let transform = CGAffineTransform(scaleX: scaleX, y: scaleY)
            .concatenating(CGAffineTransform(
                translationX: (targetSize.width - displayedSize.width) / 2,
                y: (targetSize.height - displayedSize.height) / 2
            ))
        let placed = image.transformed(by: transform)
        // The backdrop is what shows through the bars, and what the `fill` overflow is cropped against.
        let backdrop = CIImage(color: .black).cropped(to: bounds)
        compositionContextForRendering().render(
            placed.composited(over: backdrop),
            to: output,
            bounds: bounds,
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        return output
    }

    /// Created on first use: a `CIContext` is expensive and must not be rebuilt per frame.
    nonisolated private func compositionContextForRendering() -> CIContext {
        stateLock.lock()
        defer { stateLock.unlock() }
        if let compositionContext {
            return compositionContext
        }
        let created = CIContext(options: [.cacheIntermediates: false])
        compositionContext = created
        return created
    }

    /// Whether a decoded frame lands in a new output time slot, and so should be written.
    ///
    /// An integer stride cannot express a rate that is not a whole divisor of the source's (50 → 30, 48 → 30), so
    /// the slots are counted in time instead: the ratio maps decode time onto output time, and every frame that
    /// starts a new slot is kept. The written rate is then exact for any ratio, because the writer spaces the
    /// kept frames at 1 / output rate.
    nonisolated static func keepsDecodedFrame(index: Int, ratio: Double) -> Bool {
        guard index > 0 else { return true }
        let slot = Int((Double(index) * ratio).rounded(.down))
        let previousSlot = Int((Double(index - 1) * ratio).rounded(.down))
        return slot != previousSlot
    }

    /// While a capture is set, a displayed picture is only remembered, not written: the clock-free decode writes
    /// the file, and single pictures are fetched at the playback clock to check and complete it.
    nonisolated func setPictureCapture(_ capture: SW_ClockFreeDecode.CapturedPicture?) {
        stateLock.lock()
        pictureCaptureStorage = capture
        capturedPictureStorage = nil
        stateLock.unlock()
    }

    nonisolated var capturedPicture: CVPixelBuffer? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return capturedPictureStorage
    }

    /// The playback clock of the libvlc player. It is sampled off the video output thread, which must not wait for
    /// the player's lock.
    nonisolated func noteMediaTime(milliseconds: Int64) {
        let now = libvlc_clock()
        stateLock.lock()
        mediaTimeMillisecondsStorage = milliseconds
        if playbackOriginStorage == nil, milliseconds >= SW_StreamStart.settledPlaybackMilliseconds {
            playbackOriginStorage = now - milliseconds * 1_000
        }
        stateLock.unlock()
    }

    /// Takes a picture from libvlc's video output, which repeats pictures; a decoder that hands over each frame once
    /// uses `appendDecodedPixelBuffer` directly.
    nonisolated func appendDisplayedPicture(_ pixelBuffer: CVPixelBuffer) {
        stateLock.lock()
        if let capture = pictureCaptureStorage {
            if capture == .last || capturedPictureStorage == nil {
                capturedPictureStorage = pixelBuffer
            }
            stateLock.unlock()
            return
        }
        let previous = lastDisplayedPictureStorage
        let mediaTime = mediaTimeMillisecondsStorage
        stateLock.unlock()

        let isSame = previous.map { SW_VLCRepeatedPictureFilter.showsSamePicture($0, pixelBuffer) } ?? false

        stateLock.lock()
        lastDisplayedPictureStorage = pixelBuffer
        let frameCount = repeatedPictureFilter.frameCount(
            isSamePictureAsBefore: isSame,
            mediaTimeMilliseconds: mediaTime
        )
        stateLock.unlock()

        for _ in 0..<frameCount {
            appendDecodedPixelBuffer(pixelBuffer)
        }
    }

    nonisolated func appendDecodedPixelBuffer(_ pixelBuffer: CVPixelBuffer, sourcePTS: Double = 0) {
        // A frame-rate cap is reached by dropping frames before they take a queue slot, so a 60 fps decode feeding
        // a 30 fps output does not double the duration.
        if decimationRatio < 1 {
            stateLock.lock()
            let receivedIndex = receivedFrameCountStorage
            receivedFrameCountStorage += 1
            stateLock.unlock()
            guard Self.keepsDecodedFrame(index: receivedIndex, ratio: decimationRatio) else {
                return
            }
        }

        if coolingCancellation != nil {
            frameQueueSlots.wait()
        } else {
            while frameQueueSlots.wait(timeout: .now() + .milliseconds(50)) != .success {
                stateLock.lock()
                let shouldAbort = cancellationRequested || pendingError != nil
                stateLock.unlock()
                if shouldAbort { return }
            }
        }

        stateLock.lock()
        let reachedFrameLimit = limitsToExpectedFrameCount && acceptedFrameCountStorage >= expectedFrameCount
        let shouldAbort = cancellationRequested || pendingError != nil || reachedFrameLimit
        if !shouldAbort {
            if preserveTrackStart, acceptedFrameCountStorage == 0, sourcePTS.isFinite, sourcePTS > 0 {
                // Anchor the output cadence once. Decimation must not rebase the first picture.
                videoStartStorage = CMTime(seconds: sourcePTS, preferredTimescale: frameDuration.timescale)
            }
            acceptedFrameCountStorage += 1
        }
        stateLock.unlock()
        guard !shouldAbort else {
            frameQueueSlots.signal()
            return
        }

        let pixelBufferBox = SW_SendablePixelBufferBox(pixelBuffer)
        writerQueue.async { [self, pixelBufferBox] in
            defer { frameQueueSlots.signal() }

            stateLock.lock()
            let shouldAbort = cancellationRequested || pendingError != nil
            stateLock.unlock()
            guard !shouldAbort else { return }

            #if os(iOS)
            // The oversized RAW software encoder has a single queue slot. Keep it
            // occupied during cooling so decoding slows too, without skipping frames.
            if let coolingCancellation {
                let state = ProcessInfo.processInfo.thermalState
                let now = ProcessInfo.processInfo.systemUptime
                if state == .serious || state == .critical {
                    heatStart = heatStart ?? now
                } else {
                    heatStart = nil
                }
                let cooling = SoftwareHEVC.Cooling.policy(
                    state, seconds: now - (heatStart ?? now),
                    sinceLastStart: lastSoftwarePictureStart.map { now - $0 }
                )
                guard cooling.waitUnlessCancelled(wait: { milliseconds in
                    coolingCancellation.wait(timeout: .now() + .milliseconds(milliseconds)) == .timedOut
                }, state: { ProcessInfo.processInfo.thermalState }) else { return }
                if cooling == .recover { heatStart = nil }
                lastSoftwarePictureStart = ProcessInfo.processInfo.systemUptime
            }
            #endif

            let deadline = DispatchTime.now() + .seconds(120)
            while !videoInput.isReadyForMoreMediaData {
                stateLock.lock()
                let cancelled = cancellationRequested || pendingError != nil
                backpressureWaitCountStorage += 1
                backpressureWaitMicrosecondsStorage += Int64(backpressureSleepMicroseconds)
                stateLock.unlock()
                if cancelled {
                    return
                }
                if let stopped = WriterReadiness.failure(stopped: writer.errorIfNoLongerWriting, deadline: deadline) {
                    stateLock.lock()
                    pendingError = pendingError ?? stopped
                    stateLock.unlock()
                    return
                }
                usleep(backpressureSleepMicroseconds)
            }

            stateLock.lock()
            let frameIndex = currentFrameCountStorage
            let start = videoStartStorage
            let presentationTime: CMTime
            if compressedSample != nil, decimationRatio == 1 {
                presentationTime = cameraTimeline.next(seconds: sourcePTS, start: start, duration: frameDuration)
            } else {
                presentationTime = CMTimeAdd(start, SW_FrameTiming.presentationTime(frameIndex: frameIndex, frameDuration: frameDuration))
            }
            stateLock.unlock()

            let (frame, appendError): (CVPixelBuffer?, Error?) = autoreleasepool {
                guard let frame = frameForWriting(from: pixelBufferBox.pixelBuffer) else {
                    return (
                        nil,
                        NSError(
                            domain: "TaptionEncoder",
                            code: -112,
                            userInfo: [
                                NSLocalizedDescriptionKey:
                                    "Failed to place a software-decoded frame in the output frame."
                            ]
                        )
                    )
                }
                do {
                    let appended: Bool
                    if let compressedSample {
                        let sample = try compressedSample(frame, presentationTime)
                        appended = videoInput.append(sample)
                    } else {
                        appended = adaptor?.append(frame, withPresentationTime: presentationTime) == true
                    }
                    if appended {
                        return (frame, nil)
                    }
                    return (
                        nil,
                        writer.error ?? NSError(
                            domain: "TaptionEncoder",
                            code: -108,
                            userInfo: [NSLocalizedDescriptionKey: "Failed to append a software-decoded frame."]
                        )
                    )
                } catch {
                    return (nil, error)
                }
            }
            if let appendError {
                stateLock.lock()
                pendingError = appendError
                stateLock.unlock()
                return
            }
            guard let frame else { return }

            stateLock.lock()
            currentFrameCountStorage += 1
            didWriteAnyFrame = true
            // A full-size RAW picture can occupy over 18 MiB. Only legacy
            // duration padding needs a previous picture after append.
            if allowsLegacyFrameHoldToPreserveDuration && limitsToExpectedFrameCount {
                lastPixelBufferStorage = frame
            }
            let progress = Double(currentFrameCountStorage) / Double(max(expectedFrameCount, 1))
            let shouldReportProgress = currentFrameCountStorage == 1
                || currentFrameCountStorage % progressFrameStride == 0
            stateLock.unlock()
            if shouldReportProgress {
                progressHandler(min(max(progress, 0), 1))
            }
        }
    }

    nonisolated func finishVideoInput() throws {
        let finishError: Error? = writerQueue.sync {
            stateLock.lock()
            let pending = pendingError
            let wroteAnyFrame = didWriteAnyFrame
            stateLock.unlock()

            if let pending {
                return pending
            }
            guard wroteAnyFrame else {
                return NSError(
                    domain: "TaptionEncoder",
                    code: -109,
                    userInfo: [NSLocalizedDescriptionKey: "Software AV1 decoding did not produce frames."]
                )
            }
            if let holdError = appendHeldFramesToExpectedDurationIfNeeded() {
                return holdError
            }
            videoInput.markAsFinished()
            return nil
        }

        if let finishError {
            throw finishError
        }
    }

    private func appendHeldFramesToExpectedDurationIfNeeded() -> Error? {
        stateLock.lock()
        let shouldHoldFrames = allowsLegacyFrameHoldToPreserveDuration
            && limitsToExpectedFrameCount
            && didWriteAnyFrame
            && currentFrameCountStorage < expectedFrameCount
            && pendingError == nil
            && !cancellationRequested
        let pixelBuffer = lastPixelBufferStorage
        let decodedFrameCount = currentFrameCountStorage
        stateLock.unlock()

        guard shouldHoldFrames,
              let pixelBuffer else {
            return nil
        }

        let heldFrameLimit = SW_FrameTiming.maximumHeldFrameCount(
            decodedFrameCount: decodedFrameCount,
            frameDuration: frameDuration
        )
        let holdTargetFrameCount = min(expectedFrameCount, decodedFrameCount + heldFrameLimit)
        if holdTargetFrameCount < expectedFrameCount {
            AppLogger.warning(
                "Software frame hold capped; the probed duration is far longer than the decoded video",
                category: .encoding,
                metadata: [
                    "decodedFrames": "\(decodedFrameCount)",
                    "expectedFrames": "\(expectedFrameCount)",
                    "heldFrames": "\(heldFrameLimit)"
                ]
            )
        }
        let holdStartedAt = ProcessInfo.processInfo.systemUptime
        let frameHoldTimeout = max(
            20.0,
            frameDuration.seconds * Double(max(holdTargetFrameCount - decodedFrameCount, 1)) * 4
        )
        while true {
            stateLock.lock()
            let shouldStop = cancellationRequested
                || pendingError != nil
                || currentFrameCountStorage >= holdTargetFrameCount
            stateLock.unlock()

            if shouldStop {
                stateLock.lock()
                let pending = pendingError
                stateLock.unlock()
                return pending
            }

            while !videoInput.isReadyForMoreMediaData {
                stateLock.lock()
                let cancelled = cancellationRequested || pendingError != nil
                backpressureWaitCountStorage += 1
                backpressureWaitMicrosecondsStorage += Int64(backpressureSleepMicroseconds)
                stateLock.unlock()
                if cancelled {
                    stateLock.lock()
                    let pending = pendingError
                    stateLock.unlock()
                    return pending
                }
                if let stopped = writer.errorIfNoLongerWriting {
                    stateLock.lock()
                    pendingError = pendingError ?? stopped
                    stateLock.unlock()
                    return stopped
                }
                if ProcessInfo.processInfo.systemUptime - holdStartedAt > frameHoldTimeout {
                    return nil
                }
                usleep(backpressureSleepMicroseconds)
            }

            stateLock.lock()
            let frameIndex = currentFrameCountStorage
            stateLock.unlock()

            let presentationTime = SW_FrameTiming.presentationTime(frameIndex: frameIndex, frameDuration: frameDuration)
            guard adaptor?.append(pixelBuffer, withPresentationTime: presentationTime) == true else {
                let error = writer.error ?? NSError(
                    domain: "TaptionEncoder",
                    code: -119,
                    userInfo: [NSLocalizedDescriptionKey: "Failed to append a held legacy software-decoded frame."]
                )
                stateLock.lock()
                pendingError = error
                stateLock.unlock()
                return error
            }

            stateLock.lock()
            currentFrameCountStorage += 1
            let progress = Double(currentFrameCountStorage) / Double(max(expectedFrameCount, 1))
            let shouldReportProgress = currentFrameCountStorage == 1
                || currentFrameCountStorage % progressFrameStride == 0
            stateLock.unlock()
            if shouldReportProgress {
                progressHandler(min(max(progress, 0), 1))
            }
        }
    }
}

nonisolated func av1SoftwareFrameWriterContext(
    from opaque: UnsafeMutableRawPointer?
) -> SW_AV1FrameWriterContext? {
    guard let opaque else { return nil }
    return Unmanaged<SW_AV1FrameWriterContext>.fromOpaque(opaque).takeUnretainedValue()
}

nonisolated func av1SoftwareVLCFormatCallback(
    opaque: UnsafeMutablePointer<UnsafeMutableRawPointer?>?,
    chroma: UnsafeMutablePointer<CChar>?,
    width: UnsafeMutablePointer<UInt32>?,
    height: UnsafeMutablePointer<UInt32>?,
    pitches: UnsafeMutablePointer<UInt32>?,
    lines: UnsafeMutablePointer<UInt32>?
) -> UInt32 {
    guard let opaque,
          let contextOpaque = opaque.pointee,
          let context = av1SoftwareFrameWriterContext(from: contextOpaque),
          let chroma,
          let width,
          let height,
          let pitches,
          let lines,
          let format = context.prepareDecodePoolFormat() else {
        return 0
    }

    width.pointee = format.width
    height.pointee = format.height
    pitches.pointee = format.pitch
    lines.pointee = format.height

    let bgra: (CChar, CChar, CChar, CChar) = (0x42, 0x47, 0x52, 0x41)
    chroma[0] = bgra.0
    chroma[1] = bgra.1
    chroma[2] = bgra.2
    chroma[3] = bgra.3
    return 6
}

nonisolated func av1SoftwareVLCCleanupCallback(opaque: UnsafeMutableRawPointer?) {
    av1SoftwareFrameWriterContext(from: opaque)?.clearDecodePool()
}

nonisolated func av1SoftwareVLCLockCallback(
    opaque: UnsafeMutableRawPointer?,
    planes: UnsafeMutablePointer<UnsafeMutableRawPointer?>?
) -> UnsafeMutableRawPointer? {
    guard let context = av1SoftwareFrameWriterContext(from: opaque),
          let planes,
          let pixelBuffer = context.makeDecodePixelBuffer() else {
        return nil
    }

    CVPixelBufferLockBaseAddress(pixelBuffer, [])
    planes[0] = CVPixelBufferGetBaseAddress(pixelBuffer)
    return Unmanaged.passRetained(pixelBuffer).toOpaque()
}

nonisolated func av1SoftwareVLCUnlockCallback(
    opaque _: UnsafeMutableRawPointer?,
    picture: UnsafeMutableRawPointer?,
    planes _: UnsafePointer<UnsafeMutableRawPointer?>?
) {
    guard let picture else { return }
    // The lock callback hands VLC a retained CVPixelBuffer, so the pointer is always one.
    let pixelBuffer = Unmanaged<CVPixelBuffer>.fromOpaque(picture).takeUnretainedValue()
    CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
}

nonisolated func av1SoftwareVLCDisplayCallback(
    opaque: UnsafeMutableRawPointer?,
    picture: UnsafeMutableRawPointer?
) {
    guard let picture,
          let context = av1SoftwareFrameWriterContext(from: opaque) else {
        return
    }
    let pixelBuffer = Unmanaged<CVPixelBuffer>.fromOpaque(picture).takeRetainedValue()
    context.appendDisplayedPicture(pixelBuffer)
}

nonisolated func av1SoftwareAudioWriterContext(
    from opaque: UnsafeMutableRawPointer?
) -> SW_AV1AudioWriterContext? {
    guard let opaque else { return nil }
    return Unmanaged<SW_AV1AudioWriterContext>.fromOpaque(opaque).takeUnretainedValue()
}

nonisolated func av1SoftwareVLCAudioPlayCallback(
    opaque: UnsafeMutableRawPointer?,
    samples: UnsafeRawPointer?,
    count: UInt32,
    pts: Int64
) {
    guard let context = av1SoftwareAudioWriterContext(from: opaque),
          let samples else {
        return
    }
    context.appendAudioSamples(samples, sampleCount: count, ptsMicroseconds: pts)
}

nonisolated func av1SoftwareVLCAudioFlushCallback(
    opaque: UnsafeMutableRawPointer?,
    pts _: Int64
) {
    av1SoftwareAudioWriterContext(from: opaque)?.flush()
}

nonisolated func av1SoftwareVLCAudioDrainCallback(
    opaque: UnsafeMutableRawPointer?
) {
    av1SoftwareAudioWriterContext(from: opaque)?.markDrained()
}

// MARK: - Decoding without the playback clock

/// Decoding at the playback clock takes as long as the video plays. Without the clock the same decoder runs as fast
/// as the device allows. The clocked path stays as the fallback for anything this one gets wrong.
enum SW_ClockFreeDecode {
    // VLC auto mode can display the first picture twice when it installs its
    // deinterlacer. Only preselect the filter for confirmed interlaced MPEG-2.
    nonisolated static func startsInterlaced(_ url: URL) -> Bool {
        guard url.isFileURL, let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        guard let header = try? file.read(upToCount: 128 * 1024) else { return false }
        return interlacedPictureHeader(header)
    }

    nonisolated static func interlacedPictureHeader(_ header: Data) -> Bool {
        guard let sequence = header.range(of: Data([0, 0, 1, 0xb3])) else { return false }
        let marker = Data([0, 0, 1, 0xb5])
        var cursor = sequence.upperBound
        while let range = header.range(of: marker, in: cursor..<header.endIndex) {
            cursor = range.upperBound
            guard header.endIndex - cursor >= 5 else { return false }
            if header[cursor] >> 4 == 8 {
                // ISO/IEC 13818-2 picture coding extension, progressive_frame bit.
                return header[cursor + 4] & 0x80 == 0
            }
        }
        return false
    }

    // A PNG sample is a complete image. Adam7 passes are not interlaced video fields.
    nonisolated static func needsDeinterlacing(_ codec: TaptionVideoCodec, detected: Bool) -> Bool {
        codec != .pngVideo && detected
    }

    nonisolated static func deferSingleGap(_ codec: TaptionVideoCodec, slots: Int) -> Bool {
        slots == 1 && (codec == .mpeg1 || codec == .mpeg2)
    }

    #if DEBUG
    /// `TAPTION_CLOCK_FREE_DECODE=0` converts at the clock, for comparing the two paths.
    nonisolated(unsafe) static var isEnabled = ProcessInfo.processInfo.environment["TAPTION_CLOCK_FREE_DECODE"] != "0"
    #else
    static let isEnabled = true
    #endif

    private static let countLock = NSLock()
    nonisolated(unsafe) private static var completedRunCountStorage = 0

    /// How many conversions were decoded without the clock from start to end, for logs and tests.
    static var completedRunCount: Int {
        countLock.lock()
        defer { countLock.unlock() }
        return completedRunCountStorage
    }

    static func noteCompletedRun() {
        countLock.lock()
        completedRunCountStorage += 1
        countLock.unlock()
    }

    /// Whether the sound decoded so far reaches the end of the picture, less the last packet a decoder may hold.
    static func soundCoversThePicture(audioSampleCount: Int64, audioSampleRate: Int, durationSeconds: Double) -> Bool {
        guard audioSampleRate > 0, durationSeconds.isFinite, durationSeconds > 0 else {
            return true
        }
        return Double(audioSampleCount) >= (durationSeconds - 0.1) * Double(audioSampleRate)
    }

    /// The share of the expected pictures and sound below which the result is not trusted.
    static let minimumShare = 0.97

    /// Throws when the decode ended with clearly less than the source holds, so the caller converts at the clock.
    static func validate(
        decodedPictureCount: Int,
        expectedFrameCount: Int,
        frameDurationSeconds: Double,
        sourceFrameDurationSeconds: Double?,
        audioSampleCount: Int64?,
        audioSampleRate: Int?,
        durationSeconds: Double
    ) throws {
        // `expectedFrameCount` counts output frames; the decoder hands over source pictures.
        let sourceShare = frameDurationSeconds / max(sourceFrameDurationSeconds ?? frameDurationSeconds, 0.000_1)
        let expectedPictures = Double(expectedFrameCount) * sourceShare
        if expectedFrameCount > 0, Double(decodedPictureCount) < expectedPictures * minimumShare - 2 {
            throw failure("Only \(decodedPictureCount) of about \(Int(expectedPictures)) frames were covered.")
        }
        if let audioSampleCount, let audioSampleRate, durationSeconds.isFinite, durationSeconds > 0 {
            let expectedSamples = durationSeconds * Double(audioSampleRate)
            // Sound may be shorter than the picture in the source; a clocked decode shows the same.
            if audioSampleCount == 0, expectedSamples > 0 {
                throw failure("No sound was decoded.")
            }
        }
    }

    /// A picture fetched at the playback clock.
    enum CapturedPicture {
        case first
        case last
    }

    /// How much of the end of a file is played at the clock to fetch its last picture.
    static let lastPicturePlaybackSeconds = 1.0
    /// A full disk fails the clocked decode the same way, so it is not a reason to convert all over again.
    static func isOutOfStorage(_ error: Error) -> Bool {
        var current: NSError? = error as NSError
        var depth = 0
        while let error = current, depth < 8 {
            switch (error.domain, error.code) {
            case (NSCocoaErrorDomain, CocoaError.Code.fileWriteOutOfSpace.rawValue),
                 (AVFoundationErrorDomain, AVError.Code.diskFull.rawValue),
                 (NSPOSIXErrorDomain, Int(ENOSPC)):
                return true
            default:
                current = error.userInfo[NSUnderlyingErrorKey] as? NSError
                depth += 1
            }
        }
        return false
    }

    /// The first picture comes within moments of the start; past this a clock-free run is not worth waiting for,
    /// and the clocked decode starts at once. The last picture needs a seek and a second of playback.
    static func capturedPictureTimeoutSeconds(for which: CapturedPicture) -> Double {
        which == .first ? 8.0 : 20.0
    }

    /// The largest mean difference, 0...255, at which the first picture decoded without the clock still counts as
    /// the picture the clocked decode shows.
    static let maximumFirstPictureDifference = 5.0

    /// Conversions this close to the best match count as a tie: a black or grey picture looks the same under BT.601
    /// and BT.709, so noise must not decide the matrix for the whole video.
    static let colorTieMargin = 0.5

    /// libvlc's own choice for a stream that does not say (`video_format_AdjustColorSpace`): BT.709 above 576
    /// lines, BT.601 otherwise, video range.
    static func defaultColorConversion(height: Int) -> ColorConversion {
        ColorConversion(usesBT709: height > 576, isFullRange: false)
    }

    /// The conversion to use, given how far each candidate's first picture is from the clocked one: among those
    /// within `colorTieMargin` of the closest, the one nearest `preferred` (matrix first, then range); nil when
    /// none is close enough.
    static func pickColorConversion(
        _ candidates: [(color: ColorConversion, difference: Double)],
        preferred: ColorConversion
    ) -> (color: ColorConversion, difference: Double)? {
        guard let closest = candidates.map(\.difference).min(), closest <= maximumFirstPictureDifference else {
            return nil
        }
        func rank(_ color: ColorConversion) -> Int {
            (color.usesBT709 == preferred.usesBT709 ? 0 : 2) + (color.isFullRange == preferred.isFullRange ? 0 : 1)
        }
        return candidates
            .filter { $0.difference <= min(closest + colorTieMargin, maximumFirstPictureDifference) }
            .min { (rank($0.color), $0.difference) < (rank($1.color), $1.difference) }
    }

    /// How a decoded YUV picture becomes RGB. libvlc's stream output does not say which a stream needs, and its own
    /// conversion gets the range wrong for some decoders, so the one that reproduces the clocked picture is taken.
    struct ColorConversion: Equatable {
        let usesBT709: Bool
        let isFullRange: Bool

        static let all = [
            ColorConversion(usesBT709: false, isFullRange: false),
            ColorConversion(usesBT709: true, isFullRange: false),
            ColorConversion(usesBT709: false, isFullRange: true),
            ColorConversion(usesBT709: true, isFullRange: true)
        ]

        func makeConversion() -> vImage_YpCbCrToARGB? {
            var range = isFullRange
                ? vImage_YpCbCrPixelRange(
                    Yp_bias: 0, CbCr_bias: 128, YpRangeMax: 255, CbCrRangeMax: 255,
                    YpMax: 255, YpMin: 0, CbCrMax: 255, CbCrMin: 0
                )
                : vImage_YpCbCrPixelRange(
                    Yp_bias: 16, CbCr_bias: 128, YpRangeMax: 235, CbCrRangeMax: 240,
                    YpMax: 235, YpMin: 16, CbCrMax: 240, CbCrMin: 16
                )
            var conversion = vImage_YpCbCrToARGB()
            guard let matrix = usesBT709
                ? kvImage_YpCbCrToARGBMatrix_ITU_R_709_2
                : kvImage_YpCbCrToARGBMatrix_ITU_R_601_4 else {
                return nil
            }
            let status = vImageConvert_YpCbCrToARGB_GenerateConversion(
                matrix, &range, &conversion, kvImage420Yp8_Cb8_Cr8, kvImageARGB8888, vImage_Flags(kvImageNoFlags)
            )
            return status == kvImageNoError ? conversion : nil
        }
    }

    /// The mean difference, 0...255, between two BGRA pictures of one size over a grid of their pixels.
    static func meanDifference(_ first: CVPixelBuffer, _ second: CVPixelBuffer) -> Double {
        let width = CVPixelBufferGetWidth(first)
        let height = CVPixelBufferGetHeight(first)
        guard width == CVPixelBufferGetWidth(second), height == CVPixelBufferGetHeight(second),
              width > 0, height > 0 else {
            return 255
        }
        CVPixelBufferLockBaseAddress(first, .readOnly)
        CVPixelBufferLockBaseAddress(second, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(first, .readOnly)
            CVPixelBufferUnlockBaseAddress(second, .readOnly)
        }
        guard let firstBase = CVPixelBufferGetBaseAddress(first),
              let secondBase = CVPixelBufferGetBaseAddress(second) else {
            return 255
        }
        let firstRowBytes = CVPixelBufferGetBytesPerRow(first)
        let secondRowBytes = CVPixelBufferGetBytesPerRow(second)
        let columns = min(width, 64)
        let rows = min(height, 64)
        var sum = 0
        for row in 0..<rows {
            let y = (row * 2 + 1) * height / (rows * 2)
            for column in 0..<columns {
                let x = (column * 2 + 1) * width / (columns * 2)
                let one = firstBase.advanced(by: y * firstRowBytes + x * 4).assumingMemoryBound(to: UInt8.self)
                let other = secondBase.advanced(by: y * secondRowBytes + x * 4).assumingMemoryBound(to: UInt8.self)
                sum += abs(Int(one[0]) - Int(other[0])) + abs(Int(one[1]) - Int(other[1]))
                    + abs(Int(one[2]) - Int(other[2]))
            }
        }
        return Double(sum) / Double(rows * columns * 3)
    }

    static func failure(_ message: String) -> NSError {
        NSError(
            domain: "TaptionEncoder",
            code: SW_ClockFreeDecodeFeed.errorCode,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }
}

/// Which output frame each decoded picture belongs to, from its time stamp alone.
///
/// Where the picture and the sound start in the output when one of them starts later in the source. Both are
/// written from zero, so without this the later one would be moved to the start and the two would drift apart by
/// the gap for the whole video.
enum SW_StreamStart {
    /// A gap longer than this is taken for a broken time stamp, not a real start.
    static let maximumLeadSeconds = 10.0

    /// The seconds by which `later` starts after `earlier`, or 0 when it does not or the gap is not believable.
    static func leadSeconds(of later: Int64, after earlier: Int64?) -> Double {
        guard let earlier else {
            return 0
        }
        let gap = (Double(later) - Double(earlier)) / 1_000_000
        guard gap.isFinite, gap > 0, gap <= maximumLeadSeconds else {
            return 0
        }
        return gap
    }

    /// Copies of the first picture shown before it, for a picture that starts after the sound.
    static func leadingPictureSlots(
        firstPictureMicroseconds: Int64,
        firstSoundMicroseconds: Int64?,
        frameDurationSeconds: Double
    ) -> Int {
        let gap = leadSeconds(of: firstPictureMicroseconds, after: firstSoundMicroseconds)
        guard gap > 0, frameDurationSeconds.isFinite, frameDurationSeconds > 0 else {
            return 0
        }
        return wholeCount((gap / frameDurationSeconds).rounded())
    }

    /// Samples of silence written before the first sound, for sound that starts after the picture.
    static func leadingSilenceSamples(
        firstSoundMicroseconds: Int64,
        firstPictureMicroseconds: Int64?,
        sampleRate: Int
    ) -> Int {
        let gap = leadSeconds(of: firstSoundMicroseconds, after: firstPictureMicroseconds)
        guard gap > 0, sampleRate > 0 else {
            return 0
        }
        return wholeCount((gap * Double(sampleRate)).rounded())
    }

    /// The longest sound is held back while where it starts is not known yet.
    static let longestHeldSoundSeconds = 3.0
    /// The playback position read once it has passed this, which is past the jumps of a starting clock.
    static let settledPlaybackMilliseconds: Int64 = 1_000
    /// A file whose streams start together can still measure its sound after the picture: 2-3 ms for Vorbis in
    /// WebM, and 52 ms for MP3, whose decoder dates its first output after the frames it needs to start, though
    /// the sound itself is not late (a generated AVI with MP3 came out 0.052 s late when that was filled). A
    /// smaller gap than this is taken for that.
    static let soundNoiseSeconds = 0.06

    /// Samples of silence for sound that starts after the output's time 0, where gaps below `soundNoiseSeconds`
    /// are measuring noise.
    static func silenceBeforeSound(
        firstSoundMicroseconds: Int64,
        playbackOriginMicroseconds: Int64?,
        sampleRate: Int,
        isAMR: Bool = false
    ) -> Int {
        let lead = leadSeconds(of: firstSoundMicroseconds, after: playbackOriginMicroseconds)
        // VLC measures the playback position in milliseconds. A three-packet AMR
        // lead can straddle 60 ms by a fraction of a tick. Compare at clock
        // precision, but still write the sample count from the measured PTS.
        let measured = isAMR ? (lead * 1_000).rounded() / 1_000 : lead
        guard measured >= soundNoiseSeconds else {
            return 0
        }
        return leadingSilenceSamples(
            firstSoundMicroseconds: firstSoundMicroseconds,
            firstPictureMicroseconds: playbackOriginMicroseconds,
            sampleRate: sampleRate
        )
    }

    /// A count that cannot trap: anything not a believable whole number of frames or samples is 0.
    private static func wholeCount(_ value: Double) -> Int {
        guard value.isFinite, value > 0, value < 100_000_000 else {
            return 0
        }
        return Int(value)
    }
}

/// Progress over several attempts at one conversion. A new attempt continues from what the failed one showed
/// instead of starting the bar again at the beginning, so the bar never moves backwards.
final class SW_ProgressAcrossAttempts: @unchecked Sendable {
    private let lock = NSLock()
    private var base = 0.0
    private var reached = 0.0

    /// The overall fraction for `fraction` of the current attempt.
    func overall(_ fraction: Double) -> Double {
        let clamped = fraction.isFinite ? min(max(fraction, 0), 1) : 0
        lock.lock()
        defer { lock.unlock() }
        reached = max(reached, clamped >= 1 ? 1 : min(base + (1 - base) * clamped, 1))
        return reached
    }

    /// Starts the next attempt where the bar stands now.
    func startNextAttempt() -> Double {
        lock.lock()
        defer { lock.unlock() }
        base = reached
        return reached
    }
}

/// A decoder that is not paced by a clock hands over every picture once, as fast as it can. The frame rate of the
/// output is constant, so a picture that comes later than one frame after the one before it leaves slots that the
/// earlier picture fills. No picture is dropped: one that comes early takes the next free slot, and the gap after
/// it is shorter by as much.
struct SW_ClockFreeFrameSlots {
    /// The longest hold, so one wrong time stamp cannot fill the file with a still picture.
    static let maximumHoldSeconds = 10.0

    let frameDurationSeconds: Double
    private var firstMicroseconds: Int64?
    private(set) var nextSlot = 0

    init(frameDurationSeconds: Double) {
        // A rate read from a damaged file can be anything.
        self.frameDurationSeconds = frameDurationSeconds.isFinite && frameDurationSeconds > 0
            ? min(max(frameDurationSeconds, 0.000_1), 10)
            : 1.0 / 30.0
    }

    /// How often the picture before this one is written again before this one is written.
    mutating func heldFramesBeforePicture(ptsMicroseconds: Int64) -> Int {
        let first = firstMicroseconds ?? ptsMicroseconds
        firstMicroseconds = first
        let seconds = (Double(ptsMicroseconds) - Double(first)) / 1_000_000
        let slot = Int(min(max((seconds / frameDurationSeconds).rounded(), -1), 1_000_000_000))
        let maximumHold = Int((Self.maximumHoldSeconds / frameDurationSeconds).rounded(.up))
        let held = nextSlot == 0 ? 0 : min(max(slot - nextSlot, 0), maximumHold)
        nextSlot += held + 1
        return held
    }
}

/// Receives what libvlc's stream output decodes (`transcode` into raw pictures and PCM, handed over by `smem`) and
/// passes it to the same writers the clocked path uses. Nothing here waits for a clock, so a file is decoded as
/// fast as the device can decode it.
final class SW_ClockFreeDecodeFeed: @unchecked Sendable {
    private let video: SW_AV1FrameWriterContext
    private let audio: SW_AV1AudioWriterContext?
    private let lock = NSLock()
    nonisolated(unsafe) private var slots: SW_ClockFreeFrameSlots
    nonisolated(unsafe) private var previousPicture: CVPixelBuffer?
    nonisolated(unsafe) private var videoScratch: UnsafeMutablePointer<UInt8>?
    nonisolated(unsafe) private var videoScratchSize = 0
    nonisolated(unsafe) private var audioScratch: UnsafeMutablePointer<UInt8>?
    nonisolated(unsafe) private var audioScratchSize = 0
    nonisolated(unsafe) private var errorStorage: Error?
    nonisolated(unsafe) private var decodedPictureCountStorage = 0
    nonisolated(unsafe) private var heldFrameCountStorage = 0
    nonisolated(unsafe) private var videoPacketizerStorage: String?
    nonisolated(unsafe) private var conversionStorage: vImage_YpCbCrToARGB?
    nonisolated(unsafe) private var colorConversionStorage: SW_ClockFreeDecode.ColorConversion?
    nonisolated(unsafe) private var firstPictureDifferenceStorage = 0.0
    private let startLock = NSLock()
    nonisolated(unsafe) private var firstPictureMicrosecondsStorage: Int64?
    nonisolated(unsafe) private var firstSoundMicrosecondsStorage: Int64?
    nonisolated(unsafe) private var soundStartedStorage = false
    nonisolated(unsafe) private var leadingPictureSlotsStorage = 0
    nonisolated(unsafe) private var lostPictureCountStorage = 0
    private let frameDurationSeconds: Double
    private let referenceFirstPicture: CVPixelBuffer
    /// Whether the stream output deinterlaces, as the clocked video output does for an interlaced source.
    let deinterlaces: Bool
    private let sourceCodec: TaptionVideoCodec
    nonisolated(unsafe) private var pendingMPEGHold: CVPixelBuffer?
    let width: Int
    let height: Int

    /// `referenceFirstPicture` is the first picture as the clocked decode shows it. `deinterlaces` is set when the
    /// clocked decode deinterlaced it.
    init?(
        video: SW_AV1FrameWriterContext,
        audio: SW_AV1AudioWriterContext?,
        sourceFrameDurationSeconds: Double,
        referenceFirstPicture: CVPixelBuffer,
        deinterlaces: Bool = false,
        sourceCodec: TaptionVideoCodec
    ) {
        guard let format = video.prepareDecodePoolFormat(),
              Int(format.width) == CVPixelBufferGetWidth(referenceFirstPicture),
              Int(format.height) == CVPixelBufferGetHeight(referenceFirstPicture) else {
            return nil
        }
        self.referenceFirstPicture = referenceFirstPicture
        self.deinterlaces = deinterlaces
        self.sourceCodec = sourceCodec
        self.video = video
        self.audio = audio
        width = Int(format.width)
        height = Int(format.height)
        slots = SW_ClockFreeFrameSlots(frameDurationSeconds: sourceFrameDurationSeconds)
        frameDurationSeconds = sourceFrameDurationSeconds
        audio?.playbackOrigin = { [weak self] in self?.firstPictureMicroseconds }
    }

    /// The first picture's time stamp, once it has come.
    nonisolated var firstPictureMicroseconds: Int64? {
        startLock.lock()
        defer { startLock.unlock() }
        return firstPictureMicrosecondsStorage
    }

    /// Notes where one stream starts and returns both starts known so far. Picture and sound come on the same
    /// thread, so neither may wait for the other: sound that comes first is held back by the audio writer until
    /// the picture says where the output starts, and a picture that comes first is not moved.
    private nonisolated func noteStart(pictureMicroseconds: Int64? = nil, soundMicroseconds: Int64? = nil)
        -> (picture: Int64?, sound: Int64?) {
        startLock.lock()
        defer { startLock.unlock() }
        if let pictureMicroseconds {
            firstPictureMicrosecondsStorage = firstPictureMicrosecondsStorage ?? pictureMicroseconds
        }
        if let soundMicroseconds {
            firstSoundMicrosecondsStorage = firstSoundMicrosecondsStorage ?? soundMicroseconds
        }
        return (firstPictureMicrosecondsStorage, firstSoundMicrosecondsStorage)
    }

    /// How the later stream was moved: "picture +N frames", "sound +N samples" or "none".
    nonisolated var startLeadDescription: String {
        lock.lock()
        defer { lock.unlock() }
        startLock.lock()
        let starts = "picture at \(firstPictureMicrosecondsStorage.map(String.init) ?? "-") us, sound at "
            + "\(firstSoundMicrosecondsStorage.map(String.init) ?? "-") us"
        startLock.unlock()
        if leadingPictureSlotsStorage > 0 {
            return "picture +\(leadingPictureSlotsStorage) frames (\(starts))"
        }
        return "sound \(audio?.startLeadDescription ?? "none") (\(starts))"
    }

    deinit {
        videoScratch?.deallocate()
        audioScratch?.deallocate()
    }

    nonisolated var decodedPictureCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return decodedPictureCountStorage
    }

    /// The module libvlc packetizes the video with, once it has said so in its log.
    ///
    /// For stream output every stream goes through a packetizer. The `copy` packetizer, which takes the codecs that
    /// have none of their own, hands a packet on when the next one arrives and has no way to hand over the last one,
    /// so the last picture of such a file never reaches the decoder.
    nonisolated var videoPacketizer: String? {
        lock.lock()
        defer { lock.unlock() }
        return videoPacketizerStorage
    }

    /// Reads "using video packetizer module "copy"" out of libvlc's log.
    nonisolated static func videoPacketizerName(inLogLine line: String) -> String? {
        guard let range = line.range(of: "using video packetizer module \"") else {
            return nil
        }
        let name = line[range.upperBound...].prefix { $0 != "\"" }
        return name.isEmpty ? nil : String(name)
    }

    /// libvlc's transcode logs this when its encoder drops a picture. With the deinterlace filter it drops the
    /// first one, though the line only comes when the stream ends: a source whose fields step in brightness came
    /// out starting at its second picture, and the rest one slot early. A 4K source did not drop any.
    nonisolated static let lostPictureLogLine = "cannot encode one frame"

    /// How many pictures the stream output said it dropped.
    nonisolated var lostPictureCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return lostPictureCountStorage
    }

    fileprivate nonisolated func noteLogLine(_ line: String) {
        if line.contains(Self.lostPictureLogLine) {
            lock.lock()
            lostPictureCountStorage += 1
            let lostPictures = lostPictureCountStorage
            lock.unlock()
            // A deinterlaced run puts back only the first picture; others keep relying on the frame count checked
            // at the end.
            if deinterlaces, lostPictures > 1 {
                fail("The stream output dropped \(lostPictures) deinterlaced pictures.")
            }
            return
        }
        guard let name = Self.videoPacketizerName(inLogLine: line) else {
            return
        }
        lock.lock()
        videoPacketizerStorage = videoPacketizerStorage ?? name
        lock.unlock()
    }

    nonisolated func startReadingLog(of instance: OpaquePointer) {
        libvlc_log_set(instance, swClockFreeLogCallback, Unmanaged.passUnretained(self).toOpaque())
    }

    nonisolated var heldFrameCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return heldFrameCountStorage
    }

    nonisolated func snapshotError() -> Error? {
        lock.lock()
        defer { lock.unlock() }
        return errorStorage
    }

    private nonisolated func fail(_ message: String) {
        lock.lock()
        errorStorage = errorStorage ?? NSError(
            domain: "TaptionEncoder",
            code: SW_ClockFreeDecodeFeed.errorCode,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
        lock.unlock()
    }

    static let errorCode = -123

    /// The media option that sends the decoded streams here instead of to a video and an audio output.
    nonisolated func streamOutputOption() -> String {
        let videoPre: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?, Int) -> Void
            = swClockFreeVideoPrerender
        let videoPost: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UInt8>?, Int32, Int32, Int32, Int, Int64) -> Void
            = swClockFreeVideoPostrender
        let audioPre: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?, Int) -> Void
            = swClockFreeAudioPrerender
        let audioPost: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UInt8>?, UInt32, UInt32, UInt32, UInt32, Int, Int64) -> Void
            = swClockFreeAudioPostrender
        let data = Int(bitPattern: Unmanaged.passUnretained(self).toOpaque())
        func address<Function>(_ function: Function) -> Int {
            Int(bitPattern: unsafeBitCast(function, to: UnsafeRawPointer.self))
        }

        var transcode = "vcodec=I420,width=\(width),height=\(height)"
        if sourceCodec == .pngVideo, frameDurationSeconds.isFinite, frameDurationSeconds > 0 {
            // The PNG decoder can omit the stream rate. Preserve the input cadence before
            // the writer performs any requested frame-rate conversion.
            transcode += ",fps=\(1.0 / frameDurationSeconds)"
        }
        if deinterlaces {
            // `x`, the method the clocked video output picked for interlaced sources. libvlc's own `deinterlace`
            // flag on transcode takes `blend`, and `yadif` hands the encoder two pictures with one time stamp.
            transcode += ",vfilter=deinterlace{mode=x}"
        }
        var memory = "video-prerender-callback=\(address(videoPre)),video-postrender-callback=\(address(videoPost))"
            + ",video-data=\(data)"
        if let audio {
            transcode += ",acodec=s16l,samplerate=\(audio.sampleRate),channels=\(audio.channelCount)"
            memory += ",audio-prerender-callback=\(address(audioPre)),audio-postrender-callback=\(address(audioPost))"
                + ",audio-data=\(data)"
        }
        // With `forward-pcr`, its default, libvlc's transcode ends the app on some files (a null pointer in
        // `vlc_pcr_sync_SignalFrameOutput`, seen with a 64x48 Theora file at 10 frames a second).
        return ":sout=#transcode{\(transcode),no-forward-pcr}:smem{\(memory),no-time-sync}"
    }

    fileprivate nonisolated func videoBuffer(size: Int) -> UnsafeMutablePointer<UInt8>? {
        if size > videoScratchSize {
            videoScratch?.deallocate()
            videoScratch = .allocate(capacity: size)
            videoScratchSize = size
        }
        return videoScratch
    }

    fileprivate nonisolated func audioBuffer(size: Int) -> UnsafeMutablePointer<UInt8>? {
        if size > audioScratchSize {
            audioScratch?.deallocate()
            audioScratch = .allocate(capacity: size)
            audioScratchSize = size
        }
        return audioScratch
    }

    fileprivate nonisolated func receivePicture(
        _ bytes: UnsafeMutablePointer<UInt8>,
        width pictureWidth: Int,
        height pictureHeight: Int,
        size: Int,
        ptsMicroseconds: Int64
    ) {
        let chromaWidth = (width + 1) / 2
        let chromaHeight = (height + 1) / 2
        guard pictureWidth == width, pictureHeight == height,
              size == width * height + 2 * chromaWidth * chromaHeight else {
            fail("The decoder handed over a \(pictureWidth)x\(pictureHeight) picture of \(size) bytes, not \(width)x\(height).")
            return
        }
        lock.lock()
        let heldFrames = slots.heldFramesBeforePicture(ptsMicroseconds: ptsMicroseconds)
        let previous = previousPicture
        // MPEG-1/2 can timestamp a reordered picture at the stream end. A hold here
        // would displace the final picture recovered from the copy packetizer.
        // Defer a one-slot gap until a following picture proves it is internal.
        let deferredHold = pendingMPEGHold
        pendingMPEGHold = nil
        let deferGap = previous != nil && SW_ClockFreeDecode.deferSingleGap(sourceCodec, slots: heldFrames)
        let isFirstPicture = decodedPictureCountStorage == 0
        decodedPictureCountStorage += 1
        heldFrameCountStorage += (deferGap ? 0 : heldFrames) + (deferredHold == nil ? 0 : 1)
        var conversion = conversionStorage
        lock.unlock()
        var leadingSlots = 0
        if isFirstPicture {
            let start = noteStart(pictureMicroseconds: ptsMicroseconds)
            leadingSlots = SW_StreamStart.leadingPictureSlots(
                firstPictureMicroseconds: ptsMicroseconds,
                firstSoundMicroseconds: start.sound,
                frameDurationSeconds: frameDurationSeconds
            )
            // A one-tick AV1 decoder delay is not an extra picture.
            if sourceCodec == .av1, leadingSlots == 1,
               abs(Double(ptsMicroseconds) - frameDurationSeconds * 1_000_000) < 2,
               let firstSound = start.sound, (0...1).contains(firstSound) {
                leadingSlots = 0
            }
            conversion = chooseConversion(forFirstPicture: bytes)
        }
        guard var conversion else {
            return
        }
        if let deferredHold, let previous {
            video.appendDecodedPixelBuffer(deferredHold)
            video.appendDecodedPixelBuffer(previous)
        }
        if let previous, !deferGap {
            for _ in 0..<heldFrames {
                video.appendDecodedPixelBuffer(previous)
            }
        }
        guard let pixelBuffer = convert(bytes, with: &conversion) else {
            fail("No buffer for a decoded picture.")
            return
        }
        // A deinterlacer may deliver the first picture normally. Only replace
        // a leading hold that the timeline actually needs. Prepending a frame
        // unconditionally shifts every picture and extends the output.
        if deinterlaces && leadingSlots > 0 {
            video.appendDecodedPixelBuffer(referenceFirstPicture)
            // It fills the first of the slots the late picture would otherwise hold before the sound.
            leadingSlots = max(leadingSlots - 1, 0)
        }
        if leadingSlots > 0 {
            // The picture starts after the sound: its first picture covers the gap, as a player shows it.
            lock.lock()
            heldFrameCountStorage += leadingSlots
            leadingPictureSlotsStorage = leadingSlots
            lock.unlock()
            for _ in 0..<leadingSlots {
                video.appendDecodedPixelBuffer(pixelBuffer)
            }
        }

        lock.lock()
        previousPicture = pixelBuffer
        if deferGap { pendingMPEGHold = previous }
        lock.unlock()
        if !deferGap { video.appendDecodedPixelBuffer(pixelBuffer) }
    }

    nonisolated func flushLastMPEGPicture() {
        lock.lock()
        let last = pendingMPEGHold == nil ? nil : previousPicture
        pendingMPEGHold = nil
        lock.unlock()
        if let last { video.appendDecodedPixelBuffer(last) }
    }

    /// Fills a BGRA buffer from the three planes libvlc hands over one after the other.
    private nonisolated func convert(
        _ bytes: UnsafeMutablePointer<UInt8>,
        with conversion: inout vImage_YpCbCrToARGB
    ) -> CVPixelBuffer? {
        guard let pixelBuffer = video.makeDecodePixelBuffer() else {
            return nil
        }
        let chromaWidth = (width + 1) / 2
        let chromaHeight = (height + 1) / 2
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let destinationBase = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return nil
        }
        var luma = vImage_Buffer(
            data: bytes, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width
        )
        var chromaBlue = vImage_Buffer(
            data: bytes + width * height,
            height: vImagePixelCount(chromaHeight), width: vImagePixelCount(chromaWidth), rowBytes: chromaWidth
        )
        var chromaRed = vImage_Buffer(
            data: bytes + width * height + chromaWidth * chromaHeight,
            height: vImagePixelCount(chromaHeight), width: vImagePixelCount(chromaWidth), rowBytes: chromaWidth
        )
        var destination = vImage_Buffer(
            data: destinationBase, height: vImagePixelCount(height), width: vImagePixelCount(width),
            rowBytes: CVPixelBufferGetBytesPerRow(pixelBuffer)
        )
        // ARGB to the BGRA the writer takes.
        let permuteMap: [UInt8] = [3, 2, 1, 0]
        let status = vImageConvert_420Yp8_Cb8_Cr8ToARGB8888(
            &luma, &chromaBlue, &chromaRed, &destination, &conversion, permuteMap, 255,
            vImage_Flags(kvImageNoFlags)
        )
        return status == kvImageNoError ? pixelBuffer : nil
    }

    /// Takes the conversion under which the first picture is the one the clocked decode shows, and fails when none
    /// is: then the two decodes do not show the same picture and this one must not be used.
    private nonisolated func chooseConversion(forFirstPicture bytes: UnsafeMutablePointer<UInt8>) -> vImage_YpCbCrToARGB? {
        var candidates: [(color: SW_ClockFreeDecode.ColorConversion, conversion: vImage_YpCbCrToARGB, difference: Double)] = []
        for color in SW_ClockFreeDecode.ColorConversion.all {
            guard var conversion = color.makeConversion(),
                  let picture = convert(bytes, with: &conversion) else {
                continue
            }
            candidates.append((color, conversion, SW_ClockFreeDecode.meanDifference(picture, referenceFirstPicture)))
        }
        guard let picked = SW_ClockFreeDecode.pickColorConversion(
                  candidates.map { ($0.color, $0.difference) },
                  preferred: SW_ClockFreeDecode.defaultColorConversion(height: height)
              ),
              let best = candidates.first(where: { $0.color == picked.color }) else {
            fail(String(
                format: "The first picture differs from the clocked decode by %.1f.",
                candidates.map(\.difference).min() ?? 255
            ))
            return nil
        }
        lock.lock()
        conversionStorage = best.conversion
        colorConversionStorage = best.color
        firstPictureDifferenceStorage = best.difference
        lock.unlock()
        return best.conversion
    }

    nonisolated var colorConversionDescription: String {
        lock.lock()
        defer { lock.unlock() }
        guard let color = colorConversionStorage else {
            return "none"
        }
        return (color.usesBT709 ? "709" : "601") + (color.isFullRange ? " full" : " video")
            + String(format: " diff %.2f", firstPictureDifferenceStorage)
    }

    fileprivate nonisolated func receiveSamples(
        _ bytes: UnsafeMutablePointer<UInt8>,
        channels: Int,
        rate: Int,
        sampleCount: UInt32,
        bitsPerSample: Int,
        ptsMicroseconds: Int64
    ) {
        guard let audio else {
            return
        }
        guard channels == audio.channelCount, rate == audio.sampleRate, bitsPerSample == 16 else {
            fail("The decoder handed over \(channels) channels at \(rate) Hz and \(bitsPerSample) bits.")
            return
        }
        lock.lock()
        let isFirstSound = !soundStartedStorage
        soundStartedStorage = true
        lock.unlock()
        if isFirstSound {
            _ = noteStart(soundMicroseconds: ptsMicroseconds)
        }
        audio.appendAudioSamples(UnsafeRawPointer(bytes), sampleCount: sampleCount, ptsMicroseconds: ptsMicroseconds)
    }

    nonisolated func releasePictures() {
        lock.lock()
        previousPicture = nil
        lock.unlock()
    }
}

private nonisolated func swClockFreeFeed(_ data: UnsafeMutableRawPointer?) -> SW_ClockFreeDecodeFeed? {
    guard let data else { return nil }
    return Unmanaged<SW_ClockFreeDecodeFeed>.fromOpaque(data).takeUnretainedValue()
}

/// Notes which modules libvlc loads while the first picture is played at the clock. The clocked video output
/// deinterlaces an interlaced source on its own and the stream output does not, so the stream output is given the
/// deinterlace filter only for a source the clocked output deinterlaced: for every file it changed progressive
/// pictures and lost the last one.
final class SW_VLCModuleLog: @unchecked Sendable {
    private let lock = NSLock()
    private var videoFilters: [String] = []

    /// Reads "using video filter module "deinterlace"" out of libvlc's log.
    nonisolated static func videoFilterName(inLogLine line: String) -> String? {
        guard let range = line.range(of: "using video filter module \"") else {
            return nil
        }
        let name = line[range.upperBound...].prefix { $0 != "\"" }
        return name.isEmpty ? nil : String(name)
    }

    fileprivate nonisolated func noteLogLine(_ line: String) {
        guard let name = Self.videoFilterName(inLogLine: line) else {
            return
        }
        lock.lock()
        videoFilters.append(name)
        lock.unlock()
    }

    nonisolated var deinterlaced: Bool {
        lock.lock()
        defer { lock.unlock() }
        return videoFilters.contains("deinterlace")
    }

    /// The caller keeps this object alive until it calls `libvlc_log_unset`.
    nonisolated func startReading(of instance: OpaquePointer) {
        libvlc_log_set(instance, swVLCModuleLogCallback, Unmanaged.passUnretained(self).toOpaque())
    }
}

private nonisolated func swVLCModuleLogCallback(
    data: UnsafeMutableRawPointer?,
    level _: Int32,
    context _: OpaquePointer?,
    format: UnsafePointer<CChar>?,
    arguments: CVaListPointer?
) {
    guard let data, let format, let arguments, strstr(format, "module") != nil else {
        return
    }
    var buffer = [CChar](repeating: 0, count: 256)
    vsnprintf(&buffer, buffer.count, format, arguments)
    Unmanaged<SW_VLCModuleLog>.fromOpaque(data).takeUnretainedValue().noteLogLine(String(cString: buffer))
}

private nonisolated func swClockFreeLogCallback(
    data: UnsafeMutableRawPointer?,
    level _: Int32,
    context _: OpaquePointer?,
    format: UnsafePointer<CChar>?,
    arguments: CVaListPointer?
) {
    // Only the lines that name a module or a dropped picture are formatted; libvlc logs a great deal.
    guard let format, let arguments,
          strstr(format, "module") != nil || strstr(format, SW_ClockFreeDecodeFeed.lostPictureLogLine) != nil,
          let feed = swClockFreeFeed(data) else {
        return
    }
    var buffer = [CChar](repeating: 0, count: 256)
    vsnprintf(&buffer, buffer.count, format, arguments)
    feed.noteLogLine(String(cString: buffer))
}

private nonisolated func swClockFreeVideoPrerender(
    data: UnsafeMutableRawPointer?,
    buffer: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?,
    size: Int
) {
    buffer?.pointee = swClockFreeFeed(data)?.videoBuffer(size: size)
}

private nonisolated func swClockFreeVideoPostrender(
    data: UnsafeMutableRawPointer?,
    buffer: UnsafeMutablePointer<UInt8>?,
    width: Int32,
    height: Int32,
    bitsPerPixel _: Int32,
    size: Int,
    pts: Int64
) {
    guard let buffer else { return }
    swClockFreeFeed(data)?.receivePicture(
        buffer, width: Int(width), height: Int(height), size: size, ptsMicroseconds: pts
    )
}

private nonisolated func swClockFreeAudioPrerender(
    data: UnsafeMutableRawPointer?,
    buffer: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?,
    size: Int
) {
    buffer?.pointee = swClockFreeFeed(data)?.audioBuffer(size: size)
}

private nonisolated func swClockFreeAudioPostrender(
    data: UnsafeMutableRawPointer?,
    buffer: UnsafeMutablePointer<UInt8>?,
    channels: UInt32,
    rate: UInt32,
    sampleCount: UInt32,
    bitsPerSample: UInt32,
    size _: Int,
    pts: Int64
) {
    guard let buffer else { return }
    swClockFreeFeed(data)?.receiveSamples(
        buffer, channels: Int(channels), rate: Int(rate), sampleCount: sampleCount,
        bitsPerSample: Int(bitsPerSample), ptsMicroseconds: pts
    )
}
