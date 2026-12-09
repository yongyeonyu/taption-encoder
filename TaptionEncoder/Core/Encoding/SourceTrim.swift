@preconcurrency import AVFoundation
import Foundation

/// The part of a source the person kept with the trim handles. Times are seconds on the source's own timeline.
///
/// A trim is cut out of the source first, as a stream copy into a temporary MOV, and that file is then encoded
/// like any other source. The copy keeps every compressed sample and marks the kept range with an edit list, so
/// the cut lands on the exact frame without re-encoding, and every encode route after it (export session,
/// reader/writer, lossless copy, the FFmpeg decode bridge) reads the shorter file without knowing it was trimmed.
enum TaptionSourceTrim {
    /// The shortest stretch the handles leave.
    static let minimumDuration: TimeInterval = 0.5
    /// An edge this close to the source's own start or end counts as untouched.
    static let edgeTolerance: TimeInterval = 0.05

    /// The handles clamped to the source: inside it, start before end, at least `minimumDuration` apart.
    static func clamped(start: TimeInterval, end: TimeInterval, sourceDuration: TimeInterval) -> (start: TimeInterval, end: TimeInterval) {
        guard sourceDuration.isFinite, sourceDuration > 0 else { return (0, 0) }
        let minimum = min(minimumDuration, sourceDuration)
        let safeStart = start.isFinite ? start : 0
        let safeEnd = end.isFinite ? end : sourceDuration
        let clampedEnd = min(max(safeEnd, minimum), sourceDuration)
        let clampedStart = min(max(safeStart, 0), clampedEnd - minimum)
        return (clampedStart, clampedEnd)
    }

    /// The range to encode, or `nil` when the handles still cover the whole source and there is nothing to cut.
    static func effectiveRange(start: TimeInterval, end: TimeInterval, sourceDuration: TimeInterval) -> TaptionTimeRange? {
        let clamped = clamped(start: start, end: end, sourceDuration: sourceDuration)
        guard clamped.end > clamped.start else { return nil }
        let trimsStart = clamped.start > edgeTolerance
        let trimsEnd = clamped.end < sourceDuration - edgeTolerance
        guard trimsStart || trimsEnd else { return nil }
        return TaptionTimeRange(start: clamped.start, duration: clamped.end - clamped.start)
    }

    /// Where the trimmed copy of a plan's source goes: beside the temporary output, named after the plan.
    static func intermediateURL(planID: UUID, temporaryOutputURL: URL) -> URL {
        temporaryOutputURL.deletingLastPathComponent()
            .appendingPathComponent("trim-\(planID.uuidString).mov")
    }
}

/// The cuts a person made on one source: the kept stretch (the trim handles) divided into segments, each of which
/// can be deleted. Everything outside the handles and every deleted segment is dropped from the encode.
struct TaptionCutList: Codable, Equatable, Sendable {
    struct Segment: Codable, Equatable, Sendable {
        var start: TimeInterval
        var end: TimeInterval
        var isDeleted: Bool

        var duration: TimeInterval { end - start }
        var range: TaptionTimeRange { TaptionTimeRange(start: start, duration: end - start) }
    }

    /// The shortest segment a split or a handle may leave.
    static let minimumSegment = TaptionSourceTrim.minimumDuration

    private(set) var duration: TimeInterval
    /// Contiguous from the start handle to the end handle, never empty.
    private(set) var segments: [Segment]

    init(duration: TimeInterval) {
        let safe = duration.isFinite ? max(0, duration) : 0
        self.duration = safe
        self.segments = [Segment(start: 0, end: safe, isDeleted: false)]
    }

    /// A cut list holding only a trim, as the free tier edits.
    init(duration: TimeInterval, trim: TaptionTimeRange?) {
        self.init(duration: duration)
        if let trim {
            moveStart(to: trim.start)
            moveEnd(to: trim.end)
        }
    }

    var start: TimeInterval { segments.first?.start ?? 0 }
    var end: TimeInterval { segments.last?.end ?? 0 }

    var keptDuration: TimeInterval {
        segments.filter { !$0.isDeleted }.reduce(0) { $0 + $1.duration }
    }

    var keptSegmentCount: Int { segments.filter { !$0.isDeleted }.count }

    /// True when the edit changes nothing: one kept segment that still covers the whole video.
    var isUntouched: Bool {
        guard segments.count == 1, let only = segments.first, !only.isDeleted else { return false }
        return only.start <= TaptionSourceTrim.edgeTolerance
            && only.end >= duration - TaptionSourceTrim.edgeTolerance
    }

    /// Whether the edit goes beyond a trim of the start and the end, which is what the free tier may do.
    var needsCutEditing: Bool {
        segments.count > 1
    }

    // MARK: Editing

    /// Index of the segment the time falls in. A time on a boundary belongs to the segment that starts there.
    func segmentIndex(at time: TimeInterval) -> Int? {
        guard let first = segments.first, let last = segments.last,
              time >= first.start, time <= last.end else { return nil }
        for (index, segment) in segments.enumerated() where time < segment.end {
            return index
        }
        return segments.count - 1
    }

    mutating func moveStart(to time: TimeInterval) {
        guard let first = segments.first else { return }
        let limit = max(0, first.end - min(Self.minimumSegment, first.duration))
        segments[0].start = min(max(time.isFinite ? time : 0, 0), limit)
    }

    mutating func moveEnd(to time: TimeInterval) {
        guard let last = segments.last else { return }
        let index = segments.count - 1
        let limit = min(duration, last.start + min(Self.minimumSegment, last.duration))
        segments[index].end = min(max(time.isFinite ? time : duration, limit), duration)
    }

    /// Moves the boundary between segment `index - 1` and `index`, so one gets longer and the other shorter. Neither
    /// may end up shorter than the minimum. Returns the boundary's new time, or `nil` for an index that has none.
    @discardableResult
    mutating func moveBoundary(at index: Int, to time: TimeInterval) -> TimeInterval? {
        guard index >= 1, segments.indices.contains(index) else { return nil }
        let before = segments[index - 1]
        let after = segments[index]
        let low = before.start + min(Self.minimumSegment, before.duration)
        let high = after.end - min(Self.minimumSegment, after.duration)
        guard low <= high else { return nil }
        let clamped = min(max(time.isFinite ? time : before.end, low), high)
        segments[index - 1].end = clamped
        segments[index].start = clamped
        return clamped
    }

    func canSplit(at time: TimeInterval) -> Bool {
        guard let index = segmentIndex(at: time) else { return false }
        let segment = segments[index]
        return time - segment.start >= Self.minimumSegment && segment.end - time >= Self.minimumSegment
    }

    /// Splits the segment under `time` in two. Refused when either side would be shorter than the minimum.
    @discardableResult
    mutating func split(at time: TimeInterval) -> Bool {
        guard canSplit(at: time), let index = segmentIndex(at: time) else { return false }
        let segment = segments[index]
        segments[index].end = time
        segments.insert(Segment(start: time, end: segment.end, isDeleted: segment.isDeleted), at: index + 1)
        return true
    }

    /// Whether `setDeleted(true, at:)` would be accepted.
    func canDelete(at index: Int) -> Bool {
        guard segments.indices.contains(index) else { return false }
        return segments[index].isDeleted || keptSegmentCount > 1
    }

    /// Deletes or restores a segment. The last kept segment can't be deleted: there would be nothing to encode.
    @discardableResult
    mutating func setDeleted(_ deleted: Bool, at index: Int) -> Bool {
        guard segments.indices.contains(index) else { return false }
        if deleted, !segments[index].isDeleted, keptSegmentCount <= 1 { return false }
        segments[index].isDeleted = deleted
        return true
    }

    /// Back to one kept segment over the whole video.
    mutating func reset() {
        segments = [Segment(start: 0, end: duration, isDeleted: false)]
    }

    /// The same edit as a plain trim: the start and end handles only. What a free person keeps when the unlock is
    /// gone (a refund), so an old Pro edit never silently drops stretches from a free encode.
    func collapsedToTrim() -> TaptionCutList {
        var collapsed = TaptionCutList(duration: duration)
        collapsed.moveStart(to: start)
        collapsed.moveEnd(to: end)
        return collapsed
    }

    // MARK: Output

    /// What to encode as one file: kept segments in order, touching ones merged so a split nobody deleted is not
    /// a seam. Empty when the edit leaves the whole video.
    func joinedRanges() -> [TaptionTimeRange] {
        guard !isUntouched else { return [] }
        var ranges: [TaptionTimeRange] = []
        var current: (start: TimeInterval, end: TimeInterval)?
        for segment in segments {
            if segment.isDeleted {
                if let open = current {
                    ranges.append(TaptionTimeRange(start: open.start, duration: open.end - open.start))
                    current = nil
                }
            } else if let open = current {
                current = (open.start, segment.end)
            } else {
                current = (segment.start, segment.end)
            }
        }
        if let open = current {
            ranges.append(TaptionTimeRange(start: open.start, duration: open.end - open.start))
        }
        return ranges
    }

    /// What to encode as separate files: every kept segment on its own, so a split nobody deleted still yields
    /// two files.
    func separateRanges() -> [TaptionTimeRange] {
        segments.filter { !$0.isDeleted }.map(\.range)
    }
}

/// How the kept cuts leave the editor.
enum TaptionCutOutputMode: String, Codable, Equatable, Sendable {
    case joined
    case separate
}

protocol TaptionSourceTrimExporting: Sendable {
    /// Writes `ranges` of `sourceURL` to `outputURL`, joined in order, without re-encoding the video.
    func exportTrimmedSource(
        from sourceURL: URL,
        ranges: [TaptionTimeRange],
        to outputURL: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws
}

struct AVFoundationSourceTrimExporter: TaptionSourceTrimExporting {
    /// Fine enough to land between frames at any common rate, 29.97 and 59.94 included.
    private static let timescale: CMTimeScale = 90_000
    /// The audio dips to silence over this long on each side of a join, so two cuts never click against each other.
    static let seamFade: TimeInterval = 0.010

    func exportTrimmedSource(
        from sourceURL: URL,
        ranges: [TaptionTimeRange],
        to outputURL: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        guard !ranges.isEmpty else {
            throw TaptionVideoCoreError.exportFailed("There is nothing to cut out.")
        }
        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? FileManager.default.removeItem(at: outputURL)
        do {
            if ranges.count == 1 {
                try await exportSingleRange(from: sourceURL, range: ranges[0], to: outputURL, progress: progress)
            } else {
                try await exportJoinedRanges(from: sourceURL, ranges: ranges, to: outputURL, progress: progress)
            }
        } catch is CancellationError {
            try? FileManager.default.removeItem(at: outputURL)
            throw CancellationError()
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            throw error
        }
        guard FileManager.default.fileExists(atPath: outputURL.path) else {
            throw TaptionVideoCoreError.exportFailed("The kept parts could not be cut out.")
        }
        progress(1)
    }

    private func cmTime(_ seconds: TimeInterval) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: Self.timescale)
    }

    // MARK: One range: a stream copy

    private func exportSingleRange(
        from sourceURL: URL,
        range: TaptionTimeRange,
        to outputURL: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let asset = AVURLAsset(url: sourceURL)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw TaptionVideoCoreError.exportFailed("This video can't be trimmed: its format can't be copied.")
        }
        session.timeRange = CMTimeRange(start: cmTime(range.start), duration: cmTime(range.duration))
        session.shouldOptimizeForNetworkUse = false

        let progressTask = session.progressPollingTask(progress)
        defer { progressTask.cancel() }
        do {
            try await session.export(to: outputURL, as: .mov)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw TaptionVideoCoreError.exportFailed("The trimmed part could not be cut out: \(error.localizedDescription)")
        }
    }

    // MARK: Several ranges: a join

    /// The ranges are laid end to end in a composition and read back. The video is copied as it is, sample for
    /// sample, so no frame is re-encoded; the audio is decoded, dipped for `seamFade` on each side of every join,
    /// and written as AAC. Cutting inside a group of pictures works: the copy keeps the frames the cut needs for
    /// decoding and marks them as skipped.
    private func exportJoinedRanges(
        from sourceURL: URL,
        ranges: [TaptionTimeRange],
        to outputURL: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let asset = AVURLAsset(url: sourceURL)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let sourceVideo = videoTracks.first else {
            throw TaptionVideoCoreError.noVideoTrack
        }
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        // The join writes one audio track. Refuse instead of silently dropping the others.
        guard audioTracks.count <= 1 else {
            throw TaptionVideoCoreError.exportFailed(
                "Cutting out parts is not supported for videos with several audio tracks."
            )
        }
        let sourceAudio = audioTracks.first

        let composition = AVMutableComposition()
        guard let video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw TaptionVideoCoreError.exportFailed("The kept parts could not be joined.")
        }
        video.preferredTransform = try await sourceVideo.load(.preferredTransform)
        let audio = sourceAudio == nil
            ? nil
            : composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)

        var cursor = CMTime.zero
        var seams: [CMTime] = []
        for (index, range) in ranges.enumerated() {
            let sourceRange = CMTimeRange(start: cmTime(range.start), duration: cmTime(range.duration))
            try video.insertTimeRange(sourceRange, of: sourceVideo, at: cursor)
            if let audio, let sourceAudio {
                try audio.insertTimeRange(sourceRange, of: sourceAudio, at: cursor)
            }
            if index > 0 { seams.append(cursor) }
            cursor = cursor + sourceRange.duration
        }
        let totalSeconds = max(cursor.seconds, 0.001)

        var audioMix: AVAudioMix?
        if let audio {
            let parameters = AVMutableAudioMixInputParameters(track: audio)
            let fade = cmTime(Self.seamFade)
            for seam in seams {
                parameters.setVolumeRamp(fromStartVolume: 1, toEndVolume: 0, timeRange: CMTimeRange(start: seam - fade, duration: fade))
                parameters.setVolumeRamp(fromStartVolume: 0, toEndVolume: 1, timeRange: CMTimeRange(start: seam, duration: fade))
            }
            let mix = AVMutableAudioMix()
            mix.inputParameters = [parameters]
            audioMix = mix
        }

        let reader = try AVAssetReader(asset: composition)
        let videoOutput = AVAssetReaderTrackOutput(track: video, outputSettings: nil)
        videoOutput.alwaysCopiesSampleData = false
        reader.add(videoOutput)

        var audioOutput: AVAssetReaderAudioMixOutput?
        var audioInput: AVAssetWriterInput?
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mov)
        let videoFormats = try await sourceVideo.load(.formatDescriptions)
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoFormats.first)
        videoInput.transform = try await sourceVideo.load(.preferredTransform)
        videoInput.expectsMediaDataInRealTime = false
        writer.add(videoInput)

        if let audio, let sourceAudio {
            let (sampleRate, channels) = try await Self.audioFormat(of: sourceAudio)
            let output = AVAssetReaderAudioMixOutput(audioTracks: [audio], audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels
            ])
            output.audioMix = audioMix
            reader.add(output)
            audioOutput = output
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: TaptionAACWriterSettings.outputSettings(
                sourceSampleRate: Double(sampleRate),
                channelCount: Int(channels),
                requestedBitrate: channels == 1 ? 96_000 : 160_000
            ))
            input.expectsMediaDataInRealTime = false
            writer.add(input)
            audioInput = input
        }

        guard reader.startReading() else {
            throw TaptionVideoCoreError.exportFailed("The kept parts could not be read: \(reader.error?.localizedDescription ?? "unknown error")")
        }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw TaptionVideoCoreError.exportFailed("The joined copy could not be written: \(writer.error?.localizedDescription ?? "unknown error")")
        }
        writer.startSession(atSourceTime: .zero)

        let pump = SamplePump(reader: reader, writer: writer)
        await withTaskCancellationHandler {
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    await pump.run(output: videoOutput, input: videoInput, label: "video") { sample in
                        progress(min(1, CMSampleBufferGetPresentationTimeStamp(sample).seconds / totalSeconds) * 0.99)
                    }
                }
                if let audioOutput, let audioInput {
                    group.addTask {
                        await pump.run(output: audioOutput, input: audioInput, label: "audio") { _ in }
                    }
                }
            }
        } onCancel: {
            pump.cancel()
        }
        if Task.isCancelled {
            // The caller removes the file; stop the reader and writer first so the writer is not left running.
            reader.cancelReading()
            writer.abandonUnfinishedOutput()
        }
        try Task.checkCancellation()
        if reader.status == .failed || writer.status == .failed {
            let reason = reader.error ?? writer.error
            // A failed reader leaves the writer running; stop it before the caller removes the file.
            reader.cancelReading()
            writer.abandonUnfinishedOutput()
            throw TaptionVideoCoreError.exportFailed("The kept parts could not be joined: \(reason?.localizedDescription ?? "unknown error")")
        }
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw TaptionVideoCoreError.exportFailed("The joined copy could not be finished: \(writer.error?.localizedDescription ?? "unknown error")")
        }
    }

    private static func audioFormat(of track: AVAssetTrack) async throws -> (sampleRate: Double, channels: Int) {
        let formats = try await track.load(.formatDescriptions)
        guard let description = formats.first,
              let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee else {
            return (44_100, 2)
        }
        let rate = stream.mSampleRate > 0 ? stream.mSampleRate : 44_100
        let channels = min(max(Int(stream.mChannelsPerFrame), 1), 2)
        return (rate, channels)
    }
}

/// Moves samples from reader outputs to writer inputs, each on its own queue, and stops them all when cancelled.
private final class SamplePump: @unchecked Sendable {
    private let reader: AVAssetReader
    private let writer: AVAssetWriter

    init(reader: AVAssetReader, writer: AVAssetWriter) {
        self.reader = reader
        self.writer = writer
    }

    func run(
        output: AVAssetReaderOutput,
        input: AVAssetWriterInput,
        label: String,
        onSample: @escaping @Sendable (CMSampleBuffer) -> Void
    ) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let queue = DispatchQueue(label: "taption.trim.join.\(label)")
            nonisolated(unsafe) var finished = false
            input.requestMediaDataWhenReady(on: queue) {
                while input.isReadyForMoreMediaData, !finished {
                    guard let sample = output.copyNextSampleBuffer() else {
                        finished = true
                        input.markAsFinished()
                        continuation.resume()
                        return
                    }
                    onSample(sample)
                    if !input.append(sample) {
                        finished = true
                        input.markAsFinished()
                        continuation.resume()
                        return
                    }
                }
            }
        }
    }

    func cancel() {
        reader.cancelReading()
        writer.cancelWriting()
    }
}

extension AVAssetExportSession {
    /// Reports `progress` four times a second until the returned task is cancelled. The session's state sequence is
    /// deliberately unused: AVFoundation reads the status twice while building the first exporting state and stops
    /// the app (SIGTRAP) when the export finishes between the two reads.
    func progressPollingTask(_ report: @escaping @Sendable (Double) -> Void) -> Task<Void, Never> {
        Task {
            while !Task.isCancelled {
                report(Double(self.progress))
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }
}
