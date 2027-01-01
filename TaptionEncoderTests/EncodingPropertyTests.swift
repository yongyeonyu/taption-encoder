import AVFoundation
import XCTest
@testable import Taption_Encoder

/// Properties behind bugs fixed in timing, AAC settings, AVI headers and the cut list.
final class EncodingPropertyTests: XCTestCase {
    // MARK: AAC

    /// Whatever rate a source has, the settings the app builds are taken by `AVAssetWriter`, the samples are written,
    /// and the sound keeps its length. A rate AAC does not have used to end the app.
    func testAnySourceSampleRateCanBeWrittenAsAAC() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AACProperty-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let usual: [Double] = [
            6_000, 7_350, 8_000, 11_000, 11_025, 12_000, 16_000, 22_050, 24_000, 32_000, 37_800, 44_100, 48_000,
            64_000, 88_200, 96_000, 176_400, 192_000
        ]
        var random = PropertyRandom(seed: 0xAAC)
        let rates = usual + (0..<30).map { _ in Double(random.int(4_000...384_000)) }

        for (index, rate) in rates.enumerated() {
            let channels = 1 + index % 2
            let requested = random.element(of: [8_000, 64_000, 96_000, 160_000, 192_000, 512_000])
            let url = directory.appendingPathComponent("\(index).m4a")
            let writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: TaptionAACWriterSettings.outputSettings(
                sourceSampleRate: rate,
                channelCount: channels,
                requestedBitrate: requested
            ))
            input.expectsMediaDataInRealTime = false
            writer.add(input)
            XCTAssertTrue(writer.startWriting(), "\(rate) Hz, \(channels) ch")
            writer.startSession(atSourceTime: .zero)
            let frames = max(Int(rate / 4), 1)
            let sample = try Self.silence(frames: frames, sampleRate: rate, channels: channels)
            while !input.isReadyForMoreMediaData, writer.status == .writing {
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            let appended = input.append(sample)
            input.markAsFinished()
            await writer.finishWriting()
            guard appended, writer.status == .completed else {
                return XCTFail("\(rate) Hz, \(channels) ch, \(requested) bps: \(String(describing: writer.error))")
            }
            let seconds = try await AVURLAsset(url: url).load(.duration).seconds
            XCTAssertEqual(seconds, Double(frames) / rate, accuracy: 0.01, "\(rate) Hz")
        }
    }

    func testAACSampleRateIsSupportedAndKeepsSupportedRates() {
        checkProperty { random in
            let source = random.hostileDouble(ordinary: 1...400_000)
            let rate = TaptionAACWriterSettings.sampleRate(for: source)
            guard TaptionAACWriterSettings.sampleRates.contains(rate) else { return "\(source) gave \(rate)" }
            if TaptionAACWriterSettings.sampleRates.contains(source), rate != source { return "\(source) changed" }
            return TaptionAACWriterSettings.sampleRate(for: rate) == rate ? nil : "not stable at \(source)"
        }
    }

    private static func silence(frames: Int, sampleRate: Double, channels: Int) throws -> CMSampleBuffer {
        var stream = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(2 * channels),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(2 * channels),
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: nil, asbd: &stream, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
            extensions: nil, formatDescriptionOut: &format
        )
        let length = frames * 2 * channels
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: length, blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: length, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
        )
        CMBlockBufferFillDataBytes(with: 0, blockBuffer: try XCTUnwrap(block), offsetIntoDestination: 0, dataLength: length)
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: try XCTUnwrap(block), formatDescription: try XCTUnwrap(format),
            sampleCount: frames, presentationTimeStamp: .zero, packetDescriptions: nil, sampleBufferOut: &sample
        )
        return try XCTUnwrap(sample)
    }

    /// A writer that stops (the disk fills, the system takes it away) leaves its inputs never ready again. The
    /// conversion has to hear about it instead of waiting for them.
    func testAStoppedWriterNeverLeavesAConversionWaiting() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("StoppedWriter-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let audioWriter = try AVAssetWriter(outputURL: directory.appendingPathComponent("a.m4a"), fileType: .m4a)
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: TaptionAACWriterSettings.outputSettings(
            sourceSampleRate: 44_100, channelCount: 2, requestedBitrate: 128_000
        ))
        audioInput.expectsMediaDataInRealTime = true
        audioWriter.add(audioInput)
        let audio = try SW_AV1AudioWriterContext(
            writer: audioWriter,
            audioInput: audioInput,
            configuration: SW_AV1NativeAudioEncodingConfiguration(
                sourceTrack: TaptionAudioTrackInfo(codec: .aac),
                outputCodec: .aac, sampleRate: 44_100, channelCount: 2, targetBitrate: 128_000
            )
        )
        defer { audio.requestCancellation() }

        let size = CGSize(width: 160, height: 96)
        let videoWriter = try AVAssetWriter(outputURL: directory.appendingPathComponent("v.mov"), fileType: .mov)
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: 160, AVVideoHeightKey: 96
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: nil)
        videoWriter.add(videoInput)
        let video = SW_AV1FrameWriterContext(
            writer: videoWriter, videoInput: videoInput, adaptor: adaptor, targetSize: size, decodeSize: nil, scaleMode: .fit,
            frameDuration: CMTime(value: 1, timescale: 30), expectedFrameCount: 30,
            limitsToExpectedFrameCount: true, allowsLegacyFrameHoldToPreserveDuration: false,
            progressHandler: { _ in }
        )
        defer { video.requestCancellation() }

        for writer in [audioWriter, videoWriter] {
            XCTAssertTrue(writer.startWriting())
            writer.startSession(atSourceTime: .zero)
            writer.cancelWriting()
        }
        var pixelBuffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 160, 96, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
        let samples = [Int16](repeating: 0, count: 2_048)
        samples.withUnsafeBytes {
            audio.appendAudioSamples($0.baseAddress!, sampleCount: 1_024, ptsMicroseconds: 0)
        }
        video.appendDecodedPixelBuffer(try XCTUnwrap(pixelBuffer))

        for _ in 0..<500 where audio.snapshotError() == nil || video.snapshotError() == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNotNil(audio.snapshotError(), "the sound is still waiting")
        XCTAssertNotNil(video.snapshotError(), "the picture is still waiting")
    }

    /// A software conversion that throws after its writer started leaves no writer running and no half-written
    /// file (`development.md` §4.4), while a finished output is never touched.
    func testAnAbandonedWriterStopsAndLeavesNoHalfWrittenFile() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AbandonedWriter-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        func startedWriter(_ name: String) async throws -> AVAssetWriter {
            // Plain PCM: no encoder to start, so the test stays quick under load.
            let writer = try AVAssetWriter(outputURL: directory.appendingPathComponent(name), fileType: .mov)
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ])
            writer.add(input)
            XCTAssertTrue(writer.startWriting())
            writer.startSession(atSourceTime: .zero)
            for _ in 0..<200 where !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            XCTAssertTrue(input.append(try Self.silence(frames: 44_100, sampleRate: 44_100, channels: 2)))
            return writer
        }

        let abandoned = try await startedWriter("abandoned.mov")
        XCTAssertTrue(FileManager.default.fileExists(atPath: abandoned.outputURL.path), "nothing was written yet")
        abandoned.abandonUnfinishedOutput()
        XCTAssertEqual(abandoned.status, .cancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.outputURL.path))

        let finished = try await startedWriter("finished.mov")
        await finished.finishWriting()
        XCTAssertEqual(finished.status, .completed)
        finished.abandonUnfinishedOutput()
        XCTAssertEqual(finished.status, .completed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: finished.outputURL.path), "a finished output was removed")
    }

    /// A reader that fails to start, or a cut join that fails or is cancelled, needs a broken media file to
    /// reproduce; pin the cleanup in the source the way the neighbouring review tests do.
    func testEveryFailedReaderPathStopsTheWriterAndRemovesTheHalfWrittenFile() throws {
        func sourceText(_ relativePath: String) throws -> String {
            let rootURL = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
            return try String(contentsOf: rootURL.appendingPathComponent(relativePath), encoding: .utf8)
        }
        let hw = try sourceText("TaptionEncoder/Core/Codecs/HW_AppleHEVCCodecAlgorithm.swift")
        XCTAssertTrue(hw.contains("guard reader.startReading() else {\n            // The writer has already created the output file; remove it with the writer.\n            writer.abandonUnfinishedOutput()"))
        XCTAssertTrue(hw.contains("!reader.startReading() {\n            writer.abandonUnfinishedOutput()"))
        let trim = try sourceText("TaptionEncoder/Core/Encoding/SourceTrim.swift")
        XCTAssertTrue(trim.contains("try await LosslessCopy.finishTransfer("))
        XCTAssertTrue(trim.contains("defer { try? FileManager.default.removeItem(at: staging) }"))
        let transfer = try sourceText("Packages/bokki-encoder-kit/Sources/BokkiEncoderCore/LosslessCopy.swift")
        XCTAssertTrue(transfer.contains("if reader.status == .reading { reader.cancelReading() }"))
        XCTAssertTrue(transfer.contains("if writer.status == .writing { writer.cancelWriting() }"))
    }

    // MARK: Frame timing

    func testFrameDurationStaysWithinTwoTenthsOfAPercentAndKeepsNTSCExact() {
        for base: Int32 in [24, 30, 48, 60, 120, 240] {
            let duration = SW_FrameTiming.frameDuration(framesPerSecond: Double(base) * 1_000 / 1_001)
            XCTAssertEqual(duration.value, 1_001)
            XCTAssertEqual(duration.timescale, base * 1_000)
        }
        checkProperty { random in
            let rate = random.double(1...240)
            let seconds = SW_FrameTiming.frameDuration(framesPerSecond: rate).seconds
            return abs(seconds * rate - 1) < 0.002 ? nil : "\(rate) fps gave \(seconds) s"
        }
        checkProperty { random in
            let rate = random.element(of: [Double.nan, .infinity, -.infinity, 0, -1, 29.97, 1e6])
            let duration = SW_FrameTiming.frameDuration(framesPerSecond: rate)
            return duration.isValid && duration.seconds > 0 ? nil : "\(rate) gave \(duration)"
        }
    }

    func testFrameTimesRiseByExactlyOneFrame() {
        checkProperty { random in
            let duration = SW_FrameTiming.frameDuration(framesPerSecond: random.double(1...240))
            let index = random.int(0...10_000_000)
            let step = SW_FrameTiming.presentationTime(frameIndex: index + 1, frameDuration: duration)
                - SW_FrameTiming.presentationTime(frameIndex: index, frameDuration: duration)
            return step == duration ? nil : "frame \(index) of \(duration.seconds) s stepped \(step.seconds)"
        }
    }

    func testACompletePictureIsNeverCutShortAndLongerOutputNeverBecomesSo() {
        checkProperty { random in
            let source = random.hostileDouble(ordinary: 0.1...100_000)
            if SW_FrameTiming.isVideoCutShort(writtenSeconds: source, sourceSeconds: source), source.isFinite {
                return "complete \(source) s called cut short"
            }
            let shorter = random.double(0...100_000)
            let longer = shorter + random.double(0...1_000)
            if !SW_FrameTiming.isVideoCutShort(writtenSeconds: shorter, sourceSeconds: source),
               SW_FrameTiming.isVideoCutShort(writtenSeconds: longer, sourceSeconds: source) {
                return "\(shorter) s passed but \(longer) s did not, source \(source)"
            }
            return nil
        }
    }

    func testTheSourcePictureNeverOutlastsItsContainer() {
        checkProperty { random in
            let container = random.double(0...100_000)
            let result = SW_FrameTiming.sourceVideoSeconds(
                containerSeconds: container,
                videoTrackSeconds: random.bool() ? random.hostileDouble(ordinary: 0...200_000) : nil,
                sourceHasAudio: random.bool(),
                latestNewPictureEndSeconds: random.double(0...200_000)
            )
            return result <= container && result >= 0 ? nil : "\(result) of \(container)"
        }
    }

    func testFrameHoldIsBounded() {
        checkProperty { random in
            let decoded = random.hostileInt(ordinary: 0...10_000_000)
            let duration = SW_FrameTiming.frameDuration(framesPerSecond: random.double(1...240))
            let held = SW_FrameTiming.maximumHeldFrameCount(decodedFrameCount: decoded, frameDuration: duration)
            let limit = max(Int((2 / duration.seconds).rounded()), max(decoded, 0) / 10)
            return held == limit ? nil : "\(held) frames held after \(decoded)"
        }
    }

    func testDecimationKeepsExactlyOneFramePerOutputSlot() {
        checkProperty(runs: 500) { random in
            let ratio = random.double(0.01...1)
            let count = random.int(1...2_000)
            let kept = (0..<count).filter { SW_AV1FrameWriterContext.keepsDecodedFrame(index: $0, ratio: ratio) }.count
            let slots = Int((Double(count - 1) * ratio).rounded(.down)) + 1
            return kept == slots ? nil : "\(kept) kept of \(count) at \(ratio), \(slots) slots"
        }
    }

    // MARK: Decoding without the playback clock

    /// Every picture is written exactly once, a picture whose time stamp skips slots is preceded by that many
    /// repeats of the one before it, and the written count is the slot of the last picture plus one.
    func testEveryPictureDecodedWithoutTheClockTakesOneSlotAndGapsAreFilled() {
        checkProperty { random in
            let frame = 1 / random.double(1...120)
            var slots = SW_ClockFreeFrameSlots(frameDurationSeconds: frame)
            let first = Int64(random.int(0...10_000_000))
            let maximumHold = Int((SW_ClockFreeFrameSlots.maximumHoldSeconds / frame).rounded(.up))
            var slot = 0
            var written = 0
            for index in 0..<random.int(1...400) {
                // A picture comes one to five frames after the one before it, a little early or late.
                let step = index == 0 ? 0 : random.int(1...5)
                slot += step
                let jitter = random.double(-0.3...0.3) * frame
                let pts = first + Int64(((Double(slot) * frame + (index == 0 ? 0 : jitter)) * 1_000_000).rounded())
                let held = slots.heldFramesBeforePicture(ptsMicroseconds: pts)
                guard held == step - (index == 0 ? 0 : 1), held <= maximumHold else {
                    return "\(held) held before a picture \(step) frames on, frame \(frame)"
                }
                written += held + 1
            }
            guard written == slot + 1, slots.nextSlot == written else {
                return "\(written) written for slot \(slot)"
            }
            return nil
        }
    }

    /// Time stamps from a damaged file never make the hold negative, endless or a crash, and every picture still
    /// takes a slot.
    func testHostileTimeStampsNeverBreakTheSlots() {
        checkProperty { random in
            var slots = SW_ClockFreeFrameSlots(frameDurationSeconds: random.hostileDouble(ordinary: 0.001...1))
            let maximumHold = Int((SW_ClockFreeFrameSlots.maximumHoldSeconds / slots.frameDurationSeconds).rounded(.up))
            var written = 0
            for _ in 0..<random.int(1...50) {
                let pts = Int64(clamping: random.hostileInt(ordinary: -1_000_000...100_000_000))
                let held = slots.heldFramesBeforePicture(ptsMicroseconds: pts)
                guard held >= 0, held <= maximumHold else {
                    return "\(held) held"
                }
                written += held + 1
            }
            return slots.nextSlot == written ? nil : "\(slots.nextSlot) slots for \(written) written"
        }
    }

    /// A Theora file stores a repeated frame as an empty packet; its slots are covered by holding the picture
    /// before, so a file with many of them is accepted, and a file that really ends early is not.
    func testFramesHeldForEmptyPacketsCountAsDecoded() throws {
        func validate(_ covered: Int) throws {
            try SW_ClockFreeDecode.validate(
                decodedPictureCount: covered, expectedFrameCount: 600, frameDurationSeconds: 0.1,
                sourceFrameDurationSeconds: 0.1, audioSampleCount: nil, audioSampleRate: nil, durationSeconds: 60
            )
        }
        // 567 pictures and 33 held frames, as the 64x48 Theora sample decodes on an iPhone 11 Pro.
        XCTAssertNoThrow(try validate(567 + 33))
        XCTAssertThrowsError(try validate(400))
    }

    /// A black or grey first picture matches BT.601 and BT.709 alike; then the stream's default is taken, never
    /// whichever noise favours. A conversion clearly closer still wins, and none is taken when all are too far.
    func testColourConversionTiesGoToTheStreamDefault() {
        let all = SW_ClockFreeDecode.ColorConversion.all
        checkProperty { random in
            let preferred = SW_ClockFreeDecode.defaultColorConversion(height: random.int(1...4_320))
            let base = random.double(0...6)
            let candidates = all.map { ($0, base + random.double(0...1.5)) }
            let closest = candidates.map(\.1).min() ?? .infinity
            let picked = SW_ClockFreeDecode.pickColorConversion(candidates, preferred: preferred)
            guard let picked else {
                return closest > SW_ClockFreeDecode.maximumFirstPictureDifference
                    ? nil : "nothing taken although \(closest) is close enough"
            }
            if picked.difference > SW_ClockFreeDecode.maximumFirstPictureDifference
                || picked.difference > closest + SW_ClockFreeDecode.colorTieMargin {
                return "took \(picked.color) at \(picked.difference), closest \(closest)"
            }
            if let preferredDifference = candidates.first(where: { $0.0 == preferred })?.1,
               preferredDifference <= min(closest + SW_ClockFreeDecode.colorTieMargin,
                                          SW_ClockFreeDecode.maximumFirstPictureDifference),
               picked.color != preferred {
                return "took \(picked.color) over the default \(preferred) in a tie"
            }
            return nil
        }
        // A neutral picture: the matrices tie exactly, the range does not.
        let neutral = all.map { ($0, $0.isFullRange ? 3.0 : 0.4) }
        XCTAssertEqual(
            SW_ClockFreeDecode.pickColorConversion(neutral, preferred: .init(usesBT709: true, isFullRange: false))?.color,
            .init(usesBT709: true, isFullRange: false)
        )
        XCTAssertEqual(
            SW_ClockFreeDecode.pickColorConversion(neutral, preferred: .init(usesBT709: false, isFullRange: false))?.color,
            .init(usesBT709: false, isFullRange: false)
        )
        XCTAssertEqual(SW_ClockFreeDecode.defaultColorConversion(height: 576).usesBT709, false)
        XCTAssertEqual(SW_ClockFreeDecode.defaultColorConversion(height: 720).usesBT709, true)
    }

    /// A clocked conversion that spends any time in the background is told to keep the app open, and only that one:
    /// a run kept in the foreground keeps the old message, and the notice ends with the last run.
    func testOnlyAClockedRunThatWentToTheBackgroundAsksToKeepTheAppOpen() {
        PlaybackClockKeepOpenNotice.appMoved(toBackground: false)
        XCTAssertFalse(PlaybackClockKeepOpenNotice.isActive)

        PlaybackClockKeepOpenNotice.begin()
        XCTAssertTrue(PlaybackClockKeepOpenNotice.isActive)
        XCTAssertFalse(PlaybackClockKeepOpenNotice.wentToBackground)
        PlaybackClockKeepOpenNotice.appMoved(toBackground: true)
        PlaybackClockKeepOpenNotice.appMoved(toBackground: false)
        XCTAssertTrue(PlaybackClockKeepOpenNotice.wentToBackground, "coming back does not undo the slowed run")
        PlaybackClockKeepOpenNotice.end()
        XCTAssertFalse(PlaybackClockKeepOpenNotice.isActive)

        PlaybackClockKeepOpenNotice.begin()
        XCTAssertFalse(PlaybackClockKeepOpenNotice.wentToBackground, "a new run starts clean")
        PlaybackClockKeepOpenNotice.end()

        PlaybackClockKeepOpenNotice.appMoved(toBackground: true)
        PlaybackClockKeepOpenNotice.begin()
        XCTAssertTrue(PlaybackClockKeepOpenNotice.wentToBackground, "a run started in the background")
        PlaybackClockKeepOpenNotice.end()
        PlaybackClockKeepOpenNotice.end()
        XCTAssertFalse(PlaybackClockKeepOpenNotice.isActive, "an extra end does not go below zero")
        PlaybackClockKeepOpenNotice.appMoved(toBackground: false)

        let foreground = PlaybackClockKeepOpenNotice.cutShortMessage(written: "16.7", expected: "20.0", inBackground: false)
        let background = PlaybackClockKeepOpenNotice.cutShortMessage(written: "16.7", expected: "20.0", inBackground: true)
        XCTAssertNotEqual(foreground, background)
        for message in [foreground, background] {
            XCTAssertTrue(message.contains("16.7") && message.contains("20.0"), message)
        }
        XCTAssertFalse(PlaybackClockKeepOpenNotice.backgroundSubtitle.isEmpty)
    }

    /// A cut-short clocked run is tried again slower only when it stayed in the foreground: in the background the
    /// slower run is cut short too, so the user gets the keep-open message at once.
    func testACutShortRunThatWentToTheBackgroundIsNotRetriedSlower() {
        XCTAssertTrue(PlaybackClockKeepOpenNotice.retriesCutShortRun(slowerRateLeft: true, wentToBackground: false))
        XCTAssertFalse(PlaybackClockKeepOpenNotice.retriesCutShortRun(slowerRateLeft: true, wentToBackground: true))
        XCTAssertFalse(PlaybackClockKeepOpenNotice.retriesCutShortRun(slowerRateLeft: false, wentToBackground: false))
        XCTAssertFalse(PlaybackClockKeepOpenNotice.retriesCutShortRun(slowerRateLeft: false, wentToBackground: true))
    }

    func testVLCRetryLoopFallsBackFromClockFreeAndRetriesNoFramesAndCutShort() async throws {
        PlaybackClockKeepOpenNotice.appMoved(toBackground: false)
        defer { PlaybackClockKeepOpenNotice.appMoved(toBackground: false) }

        let sourceURL = URL(fileURLWithPath: "/tmp/sample.mkv")
        let dummyStats = SW_AV1SoftwareTranscodeRunStats(
            outputAudioTrackCount: 0,
            frameCount: 30,
            videoBackpressureWaitCount: 0,
            videoBackpressureWaitMicroseconds: 0,
            audioSampleBufferCount: 0,
            audioSampleCount: 0,
            audioBackpressureWaitCount: 0,
            audioBackpressureWaitMicroseconds: 0,
            finishDurationMilliseconds: "1",
            totalDurationMilliseconds: "2"
        )
        let emitter = EncodingProgressEmitter(progress: { _ in })
        let noFrameError = NSError(domain: "TaptionEncoder", code: -105)
        let cutShortError = NSError(domain: "TaptionEncoder", code: -120)
        let outOfSpaceError = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        let genericClockFreeError = NSError(domain: "TaptionEncoder", code: -999)

        // 1. Clock-free failure -> clocked fallback -> no-frame retry -> cut-short slower rate -> success.
        var trace: [(rate: Float, clockFree: Bool, noticeActive: Bool)] = []
        let stats = try await SW_AV1HEVCTranscoder.transcodeRetrying(
            sourceURL: sourceURL,
            optimizationProfile: .balanced,
            hasAudioOutput: false,
            expectedFrameCount: 30,
            sourceCodecLabel: "VP9",
            startedAt: Date(),
            progressEmitter: emitter,
            initialClockFreeDecode: true,
            retryDelayNanoseconds: 0
        ) { rate, usesClockFree, _ in
            trace.append((rate, usesClockFree, PlaybackClockKeepOpenNotice.isActive))
            switch trace.count {
            case 1: throw genericClockFreeError
            case 2: throw noFrameError
            case 3: throw cutShortError
            default: return dummyStats
            }
        }
        XCTAssertEqual(stats.frameCount, 30)
        XCTAssertEqual(trace.map(\.clockFree), [true, false, false, false])
        XCTAssertEqual(trace.map(\.noticeActive), [false, true, true, true])
        XCTAssertEqual(trace[1].rate, trace[2].rate, "no-frame retry keeps the same rate")
        XCTAssertLessThan(trace[3].rate, trace[2].rate, "cut-short retry steps down to a slower rate")
        XCTAssertFalse(PlaybackClockKeepOpenNotice.isActive, "notice ends when transcodeRetrying exits")

        // 2. Out-of-storage on clock-free does not fall back to clocked decode.
        var storageAttempts = 0
        do {
            _ = try await SW_AV1HEVCTranscoder.transcodeRetrying(
                sourceURL: sourceURL,
                optimizationProfile: .balanced,
                hasAudioOutput: false,
                expectedFrameCount: 30,
                sourceCodecLabel: "VP9",
                startedAt: Date(),
                progressEmitter: emitter,
                initialClockFreeDecode: true,
                retryDelayNanoseconds: 0
            ) { _, _, _ in
                storageAttempts += 1
                throw outOfSpaceError
            }
            XCTFail("Expected out-of-space error to be rethrown")
        } catch let error as NSError {
            XCTAssertEqual(error.code, Int(ENOSPC))
            XCTAssertEqual(storageAttempts, 1)
        }

        // 3. Cut-short after moving to background is not retried slower.
        var backgroundAttempts = 0
        do {
            _ = try await SW_AV1HEVCTranscoder.transcodeRetrying(
                sourceURL: sourceURL,
                optimizationProfile: .balanced,
                hasAudioOutput: false,
                expectedFrameCount: 30,
                sourceCodecLabel: "VP9",
                startedAt: Date(),
                progressEmitter: emitter,
                initialClockFreeDecode: false,
                retryDelayNanoseconds: 0
            ) { _, _, _ in
                backgroundAttempts += 1
                PlaybackClockKeepOpenNotice.appMoved(toBackground: true)
                throw cutShortError
            }
            XCTFail("Expected cut-short error in background to fail immediately")
        } catch let error as NSError {
            XCTAssertEqual(error.code, -120)
            XCTAssertEqual(backgroundAttempts, 1)
        }
        XCTAssertFalse(PlaybackClockKeepOpenNotice.isActive)

        // 4. CancellationError propagates without retry.
        var cancelAttempts = 0
        do {
            _ = try await SW_AV1HEVCTranscoder.transcodeRetrying(
                sourceURL: sourceURL,
                optimizationProfile: .balanced,
                hasAudioOutput: false,
                expectedFrameCount: 30,
                sourceCodecLabel: "VP9",
                startedAt: Date(),
                progressEmitter: emitter,
                initialClockFreeDecode: true,
                retryDelayNanoseconds: 0
            ) { _, _, _ in
                cancelAttempts += 1
                throw CancellationError()
            }
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            XCTAssertEqual(cancelAttempts, 1)
        }
    }

    /// A full disk fails the clocked decode just the same, so it ends the conversion instead of starting it again.
    func testRunningOutOfStorageIsNotRetriedAtTheClock() {
        let full: [NSError] = [
            NSError(domain: NSCocoaErrorDomain, code: CocoaError.Code.fileWriteOutOfSpace.rawValue),
            NSError(domain: AVFoundationErrorDomain, code: AVError.Code.diskFull.rawValue),
            NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        ]
        for error in full {
            XCTAssertTrue(SW_ClockFreeDecode.isOutOfStorage(error), "\(error)")
            let wrapped = NSError(domain: AVFoundationErrorDomain, code: -11800, userInfo: [NSUnderlyingErrorKey: error])
            XCTAssertTrue(SW_ClockFreeDecode.isOutOfStorage(wrapped), "\(wrapped)")
        }
        XCTAssertFalse(SW_ClockFreeDecode.isOutOfStorage(SW_ClockFreeDecode.failure("Only 3 of about 300 frames")))
        XCTAssertFalse(SW_ClockFreeDecode.isOutOfStorage(NSError(domain: AVFoundationErrorDomain, code: -11800)))
        XCTAssertFalse(SW_ClockFreeDecode.isOutOfStorage(CancellationError()))
    }

    /// However attempts fail and restart, the bar only moves forward, stays within 0...1 and ends full when the
    /// last attempt finishes.
    func testProgressNeverMovesBackAcrossAttempts() {
        checkProperty { random in
            let progress = SW_ProgressAcrossAttempts()
            var last = 0.0
            for _ in 0..<random.int(1...5) {
                for _ in 0..<random.int(0...30) {
                    let shown = progress.overall(random.hostileDouble(ordinary: 0...1))
                    guard shown >= last, shown <= 1 else {
                        return "went from \(last) to \(shown)"
                    }
                    last = shown
                }
                let restart = progress.startNextAttempt()
                guard restart == last else {
                    return "restarted at \(restart), not \(last)"
                }
            }
            let end = progress.overall(1)
            return end == 1 ? nil : "finished at \(end)"
        }
    }

    /// When one stream starts later, only that one is moved, by the gap: the picture by whole frames, the sound by
    /// samples. A stream that does not start later, an unknown start or an unbelievable gap moves nothing.
    func testTheLaterStreamIsMovedByTheGap() {
        checkProperty { random in
            let base = Int64(random.int(-1_000_000_000...1_000_000_000))
            let gapMicroseconds = Int64(random.int(-12_000_000...12_000_000))
            let picture = base + gapMicroseconds
            let frameDuration = random.element(of: [1.0 / 24, 1.0 / 25, 1.0 / 30, 1.0 / 60, 1.001 / 30])
            let rate = random.element(of: [8_000, 22_050, 44_100, 48_000, 96_000])
            let slots = SW_StreamStart.leadingPictureSlots(
                firstPictureMicroseconds: picture, firstSoundMicroseconds: base, frameDurationSeconds: frameDuration
            )
            let silence = SW_StreamStart.leadingSilenceSamples(
                firstSoundMicroseconds: base, firstPictureMicroseconds: picture, sampleRate: rate
            )
            let gap = Double(gapMicroseconds) / 1_000_000
            if slots > 0 && silence > 0 {
                return "both moved for gap \(gap)"
            }
            if gap > 0, gap <= SW_StreamStart.maximumLeadSeconds {
                guard abs(Double(slots) * frameDuration - gap) <= frameDuration / 2 + 1e-9, silence == 0 else {
                    return "picture \(gap) s late got \(slots) frames, \(silence) samples"
                }
            } else if -gap > 0, -gap <= SW_StreamStart.maximumLeadSeconds {
                guard abs(Double(silence) / Double(rate) + gap) <= 1 / Double(rate), slots == 0 else {
                    return "sound \(-gap) s late got \(silence) samples, \(slots) frames"
                }
            } else if slots != 0 || silence != 0 {
                return "gap \(gap) moved \(slots) frames, \(silence) samples"
            }
            // An unknown other start, or hostile numbers, move nothing and never trap.
            guard SW_StreamStart.leadingPictureSlots(
                      firstPictureMicroseconds: picture, firstSoundMicroseconds: nil, frameDurationSeconds: frameDuration
                  ) == 0,
                  SW_StreamStart.leadingSilenceSamples(
                      firstSoundMicroseconds: base, firstPictureMicroseconds: nil, sampleRate: rate
                  ) == 0 else {
                return "moved without the other start"
            }
            let hostile = SW_StreamStart.leadingPictureSlots(
                firstPictureMicroseconds: random.element(of: [Int64.max, Int64.min, 0]),
                firstSoundMicroseconds: random.element(of: [Int64.max, Int64.min, 0]),
                frameDurationSeconds: random.hostileDouble(ordinary: 0.001...1)
            ) + SW_StreamStart.leadingSilenceSamples(
                firstSoundMicroseconds: random.element(of: [Int64.max, Int64.min, 0]),
                firstPictureMicroseconds: random.element(of: [Int64.max, Int64.min, 0]),
                sampleRate: random.hostileInt(ordinary: 1...192_000)
            )
            return hostile >= 0 ? nil : "negative move \(hostile)"
        }
    }

    /// Sound is moved by where it starts after the output's time 0, unless that is measuring noise.
    func testAMRStartAtThreePacketsIsStableAcrossClockRounding() {
        func silence(_ gap: Int64, amr: Bool = true) -> Int {
            SW_StreamStart.silenceBeforeSound(
                firstSoundMicroseconds: gap, playbackOriginMicroseconds: 0, sampleRate: 48_000, isAMR: amr
            )
        }
        XCTAssertEqual(silence(59_499), 0)
        XCTAssertEqual(silence(59_750), 2_868)
        XCTAssertEqual(silence(60_250), 2_892)
        XCTAssertEqual(silence(59_750, amr: false), 0)
        XCTAssertEqual(silence(52_000), 0)
    }

    func testSoundIsMovedByWhereItStarts() {
        checkProperty { random in
            let origin = Int64(random.int(-1_000_000_000...1_000_000_000))
            let gapMicroseconds = Int64(random.int(-1_000_000...12_000_000))
            let rate = random.element(of: [8_000, 22_050, 44_100, 48_000, 96_000])
            let silence = SW_StreamStart.silenceBeforeSound(
                firstSoundMicroseconds: origin + gapMicroseconds, playbackOriginMicroseconds: origin, sampleRate: rate
            )
            let gap = Double(gapMicroseconds) / 1_000_000
            if gap >= SW_StreamStart.soundNoiseSeconds, gap <= SW_StreamStart.maximumLeadSeconds {
                return abs(Double(silence) / Double(rate) - gap) <= 1 / Double(rate)
                    ? nil : "sound \(gap) s into the source got \(silence) samples"
            }
            let unknown = SW_StreamStart.silenceBeforeSound(
                firstSoundMicroseconds: origin + gapMicroseconds, playbackOriginMicroseconds: nil, sampleRate: rate
            )
            return silence == 0 && unknown == 0 ? nil : "gap \(gap) moved \(silence) samples"
        }
    }

    /// An interlaced source is recognised by the deinterlace filter the clocked output loads for it.
    func testTheDeinterlaceFilterIsReadFromLibvlcLog() {
        XCTAssertEqual(SW_VLCModuleLog.videoFilterName(inLogLine: "using video filter module \"deinterlace\""), "deinterlace")
        XCTAssertNil(SW_VLCModuleLog.videoFilterName(inLogLine: "using video packetizer module \"deinterlace\""))
        XCTAssertNil(SW_VLCModuleLog.videoFilterName(inLogLine: "using video filter module \"\""))
        XCTAssertNil(SW_VLCModuleLog.videoFilterName(inLogLine: "deinterlace"))
        checkProperty(runs: 500) { random in
            let line = String(decoding: random.bytes(count: random.int(0...80)), as: UTF8.self)
            _ = SW_VLCModuleLog.videoFilterName(inLogLine: line)
            return nil
        }
    }

    func testTheVideoPacketizerIsReadFromLibvlcLog() {
        XCTAssertEqual(
            SW_ClockFreeDecodeFeed.videoPacketizerName(inLogLine: "using video packetizer module \"copy\""),
            "copy"
        )
        XCTAssertEqual(
            SW_ClockFreeDecodeFeed.videoPacketizerName(inLogLine: "using video packetizer module \"theora\""),
            "theora"
        )
        XCTAssertNil(SW_ClockFreeDecodeFeed.videoPacketizerName(inLogLine: "using audio packetizer module \"copy\""))
        XCTAssertNil(SW_ClockFreeDecodeFeed.videoPacketizerName(inLogLine: "using video decoder module \"avcodec\""))
        XCTAssertNil(SW_ClockFreeDecodeFeed.videoPacketizerName(inLogLine: "using video packetizer module \"\""))
        checkProperty(runs: 500) { random in
            let line = String(decoding: random.bytes(count: random.int(0...80)), as: UTF8.self)
            _ = SW_ClockFreeDecodeFeed.videoPacketizerName(inLogLine: line)
            return nil
        }
    }

    /// Sound that stops clearly before the picture is not taken for complete, whatever the numbers are.
    func testSoundShortOfThePictureIsNotTakenForComplete() {
        checkProperty { random in
            let rate = random.int(8_000...192_000)
            let duration = random.double(0.5...7_200)
            let short = Int64((duration - random.double(0.2...0.5)) * Double(rate))
            let full = Int64((duration * Double(rate)).rounded(.up))
            guard !SW_ClockFreeDecode.soundCoversThePicture(
                audioSampleCount: short, audioSampleRate: rate, durationSeconds: duration
            ) else {
                return "\(short) samples at \(rate) taken for \(duration) s"
            }
            guard SW_ClockFreeDecode.soundCoversThePicture(
                audioSampleCount: full, audioSampleRate: rate, durationSeconds: duration
            ) else {
                return "\(full) samples at \(rate) not taken for \(duration) s"
            }
            return SW_ClockFreeDecode.soundCoversThePicture(
                audioSampleCount: 0,
                audioSampleRate: random.int(0...192_000),
                durationSeconds: random.element(of: [.nan, .infinity, -.infinity, -1, 0])
            ) ? nil : "unknown length kept waiting"
        }
    }

    // MARK: libvlc's repeated pictures

    func testRepeatedPicturesNeverAddMoreFramesThanTimePassed() {
        checkProperty { random in
            let frame = 1 / random.double(1...120)
            var filter = SW_VLCRepeatedPictureFilter(frameDurationSeconds: frame)
            let first = Int64(random.int(300...100_000))
            var clock = first
            var written = filter.frameCount(isSamePictureAsBefore: false, mediaTimeMilliseconds: clock)
            if written != 1 { return "a new picture counted \(written)" }
            let mostAtOnce = max(Int((1 / frame).rounded(.up)), 1)
            for _ in 0..<random.int(0...60) {
                // Mostly the pace of a held picture, sometimes a jump of the clock.
                clock += Int64(random.int(0...9) == 0 ? random.int(1_000...600_000) : random.int(0...200))
                let reading = random.int(0...9) == 0 ? Int64(random.element(of: [0, -1])) : clock
                let added = filter.frameCount(isSamePictureAsBefore: true, mediaTimeMilliseconds: reading)
                if added < 0 || added > mostAtOnce { return "one delivery added \(added)" }
                written += added
            }
            let due = Int((Double(clock - first) / 1_000 + 0.02) / frame) + 1
            return written <= due ? nil : "\(written) frames for \(due) frame times"
        }
    }

    // MARK: AVI headers

    func testAnAVIHeaderNeverGivesAnUnusableDuration() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AVIProperty-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let avi = directory.appendingPathComponent("a.avi")
        let divx = directory.appendingPathComponent("a.divx")

        try checkProperty(runs: 600) { random in
            let field: (inout PropertyRandom) -> UInt32 = { random in
                random.bool() ? UInt32(random.int(0...100_000)) : random.element(of: [0, 1, 0x7FFF_FFFF, 0xFFFF_FFFF])
            }
            var data = Self.aviHeader(scale: field(&random), rate: field(&random), totalFrames: field(&random))
            if random.int(0...3) == 0 {
                for _ in 0..<random.int(1...8) {
                    data[random.int(0...(data.count - 1))] = random.bytes(count: 1)[0]
                }
            }
            if random.int(0...5) == 0 {
                data = data.prefix(random.int(0...data.count))
            }
            try data.write(to: avi)
            try data.write(to: divx)
            let parsed: Double? = random.bool() ? nil : random.double(0...10_000)
            let video = AVIOpenDMLHeader.correctedDuration(parsed, sourceURL: avi)
            let both = AVIOpenDMLHeader.durationIncludingAudio(video, sourceURL: avi)
            for value in [video, both].compactMap({ $0 }) where !(value >= 0 && value <= 7 * 24 * 3_600) {
                return "duration \(value)"
            }
            let sameAsDivX = AVIOpenDMLHeader.correctedDuration(parsed, sourceURL: divx)
            return video == sameAsDivX ? nil : "\(String(describing: video)) as .avi, \(String(describing: sameAsDivX)) as .divx"
        }
    }

    private static func aviHeader(scale: UInt32, rate: UInt32, totalFrames: UInt32) -> Data {
        func word(_ value: UInt32) -> Data {
            Data((0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) })
        }
        func chunk(_ id: String, _ body: Data) -> Data {
            Data(id.utf8) + word(UInt32(body.count)) + body
        }
        var stream = Data("vids".utf8) + Data(count: 16)
        stream += word(scale) + word(rate) + Data(count: 28)
        let list = chunk("LIST", Data("strl".utf8) + chunk("strh", stream))
            + chunk("LIST", Data("odml".utf8) + chunk("dmlh", word(totalFrames)))
        let header = chunk("LIST", Data("hdrl".utf8) + list)
        return chunk("RIFF", Data("AVI ".utf8) + header)
    }

    // MARK: Cut list

    func testAnyEditSequenceLeavesAContiguousCutListWithSomethingKept() {
        checkProperty(runs: 3_000) { random in
            let duration = random.double(0...600)
            var cuts = TaptionCutList(duration: duration)
            var history: [String] = ["duration \(duration)"]
            for _ in 0..<random.int(1...40) {
                let time = random.hostileDouble(ordinary: -10...(duration + 10))
                let index = random.int(-1...(cuts.segments.count))
                switch random.int(0...6) {
                case 0: cuts.moveStart(to: time); history.append("start \(time)")
                case 1: cuts.moveEnd(to: time); history.append("end \(time)")
                case 2: cuts.moveBoundary(at: index, to: time); history.append("boundary \(index) \(time)")
                case 3: cuts.split(at: time); history.append("split \(time)")
                case 4: cuts.setDeleted(true, at: index); history.append("delete \(index)")
                case 5: cuts.setDeleted(false, at: index); history.append("restore \(index)")
                default: cuts.reset(); history.append("reset")
                }
                let segments = cuts.segments
                if segments.isEmpty { return "no segments: \(history)" }
                if cuts.keptSegmentCount < 1 { return "nothing kept: \(history)" }
                if cuts.start < 0 || cuts.end > duration { return "outside the video: \(history)" }
                if segments.contains(where: { !($0.end >= $0.start) }) { return "reversed segment: \(history)" }
                if zip(segments, segments.dropFirst()).contains(where: { $0.end != $1.start }) {
                    return "gap or overlap: \(history)"
                }
                let joined = cuts.joinedRanges()
                if !joined.isEmpty, abs(joined.reduce(0) { $0 + $1.duration } - cuts.keptDuration) > 1e-6 {
                    return "joined output differs from what is kept: \(history)"
                }
                if cuts.separateRanges().count != cuts.keptSegmentCount { return "separate count: \(history)" }
                if cuts.collapsedToTrim().needsCutEditing { return "free edit still cuts: \(history)" }
            }
            return nil
        }
    }
}
