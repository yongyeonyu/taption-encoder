import AVFoundation

/// Re-wraps a movie's compressed samples into a new file without decoding or re-encoding them: the reader output and
/// the writer input both have `nil` settings, so every sample passes through byte for byte.
///
/// BOKKI Editor (`Remuxer`) and BOKKI Encoder (`TaptionLosslessCopyExecutor`) carried this routine twice. What both
/// did, and this keeps:
/// - the movie timescale is carried over, so edit-list offsets (the A/V start offsets) are not rounded;
/// - the video track keeps its own timescale, so frame times like 1001/30000 s stay exact (the writer's default is 600);
/// - the video track keeps its rotation, and every track its language tag;
/// - QuickTime metadata is carried only into a QuickTime file, where it is valid.
///
/// It is a copy of whole files as the camera wrote them. A file that already has an edit list (a passthrough cut)
/// does not survive it exactly: BOKKI Editor's `MP4OutputTests` records a sound packet 23 ms out of place.
public enum LosslessCopy {
    public enum Failure: Error, Equatable {
        /// The source has no video or audio track that can be copied.
        case nothingToCopy
        case cannotStartReading(String?)
        case cannotStartWriting(String?)
        case readFailed(String?)
        case writeFailed(String?)
    }

    public struct Options: Sendable {
        /// Timed metadata tracks are copied too (QuickTime only).
        public var copiesMetadataTracks: Bool
        /// Opt in only for an unchanged whole file. This preserves all tracks, edit lists and tags.
        public var preservesOriginalContainer: Bool
        public init(copiesMetadataTracks: Bool = false, preservesOriginalContainer: Bool = false) {
            self.copiesMetadataTracks = copiesMetadataTracks
            self.preservesOriginalContainer = preservesOriginalContainer
        }
    }

    /// - Parameter progress: seconds copied (estimated by byte fraction for an intact file). It is called from
    ///   the copy's own queue, as often as there are samples; the caller throttles.
    /// - Throws: `Failure`, or `CancellationError` when the task is cancelled (the partial file is removed).
    public static func copy(
        source: URL, destination: URL, fileType: AVFileType, options: Options = Options(),
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws {
        try Task.checkCancellation()
        let files = FileManager.default
        guard !files.fileExists(atPath: destination.path) else {
            throw CocoaError(.fileWriteFileExists)
        }
        // Publish only a completed file. A failed/cancelled attempt owns only its unique staging URL.
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(UUID().uuidString).appendingPathExtension(destination.pathExtension)
        defer { try? files.removeItem(at: staging) }
        let asset = AVURLAsset(url: source)
        let (tracks, assetDuration) = try await asset.load(.tracks, .duration)
        let isQuickTime = fileType == .mov

        guard tracks.contains(where: { $0.mediaType == .video || $0.mediaType == .audio }) else {
            throw Failure.nothingToCopy
        }
        if options.preservesOriginalContainer, source.isFileURL,
           try copyIntactIfCompatible(source, staging, fileType, assetDuration.seconds, progress) {
            try Task.checkCancellation()
            try files.moveItem(at: staging, to: destination)
            return
        }

        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: staging, fileType: fileType)
        writer.shouldOptimizeForNetworkUse = false
        if assetDuration.timescale > 0 { writer.movieTimeScale = assetDuration.timescale }
        if isQuickTime { writer.metadata = try await asset.load(.metadata) }

        var tracksToCopy: [(output: AVAssetReaderOutput, input: AVAssetWriterInput)] = []
        for track in tracks {
            let type = track.mediaType
            guard type == .video || type == .audio || (type == .metadata && isQuickTime && options.copiesMetadataTracks) else { continue }

            let formats = try await track.load(.formatDescriptions)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw Failure.cannotStartReading(reader.error?.localizedDescription) }

            let input = AVAssetWriterInput(mediaType: type, outputSettings: nil, sourceFormatHint: formats.first)
            input.expectsMediaDataInRealTime = false
            if type == .video {
                let (timescale, transform) = try await track.load(.naturalTimeScale, .preferredTransform)
                if timescale > 0 { input.mediaTimeScale = timescale }
                input.transform = transform
            }
            if let tag = try? await track.load(.extendedLanguageTag) { input.extendedLanguageTag = tag }
            guard writer.canAdd(input) else { throw Failure.cannotStartWriting(writer.error?.localizedDescription) }

            reader.add(output)
            writer.add(input)
            tracksToCopy.append((output, input))
        }
        guard !tracksToCopy.isEmpty else { throw Failure.nothingToCopy }

        guard reader.startReading() else { throw Failure.cannotStartReading(reader.error?.localizedDescription) }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw Failure.cannotStartWriting(writer.error?.localizedDescription)
        }
        writer.startSession(atSourceTime: .zero)
        try await finishTransfer(reader: reader, writer: writer, tracks: tracksToCopy, progress: progress)
        try Task.checkCancellation()
        try files.moveItem(at: staging, to: destination)
    }

    /// Drain all configured tracks of a started writer session. A cut can pair
    /// passthrough video with an audio mix. The caller owns its staging file.
    public static func finishTransfer(
        reader: AVAssetReader, writer: AVAssetWriter,
        tracks: [(output: AVAssetReaderOutput, input: AVAssetWriterInput)],
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let pipes = tracks.map { Pipe(output: $0.output, input: $0.input, isVideo: $0.input.mediaType == .video) }

        do {
            guard !pipes.isEmpty else { throw Failure.nothingToCopy }
            // Each track drains independently. A failed writer may never deliver another
            // readiness callback, so every wait must observe cancellation and terminal states.
            try await withThrowingTaskGroup(of: Void.self) { group in
                for pipe in pipes {
                    group.addTask {
                        while true {
                            try Task.checkCancellation()
                            if reader.status == .failed { throw Failure.readFailed(reader.error?.localizedDescription) }
                            guard writer.status == .writing else { throw Failure.writeFailed(writer.error?.localizedDescription) }
                            guard pipe.input.isReadyForMoreMediaData else {
                                try await Task.sleep(nanoseconds: 1_000_000)
                                continue
                            }
                            guard let sample = pipe.output.copyNextSampleBuffer() else {
                                pipe.input.markAsFinished()
                                return
                            }
                            guard pipe.input.append(sample) else { throw Failure.writeFailed(writer.error?.localizedDescription) }
                            if pipe.isVideo { progress(CMSampleBufferGetPresentationTimeStamp(sample).seconds) }
                        }
                    }
                }
                while try await group.next() != nil {}
            }
            try Task.checkCancellation()
            guard reader.status == .completed else { throw Failure.readFailed(reader.error?.localizedDescription) }
            await writer.finishWriting()
            try Task.checkCancellation()
            guard writer.status == .completed else { throw Failure.writeFailed(writer.error?.localizedDescription) }
        } catch {
            if reader.status == .reading { reader.cancelReading() }
            if writer.status == .writing { writer.cancelWriting() }
            throw error
        }
    }

    // Trust the container brand, never a renamed extension. Unknown brands use the track writer.
    private static func copyIntactIfCompatible(_ source: URL, _ staging: URL, _ type: AVFileType,
                                               _ seconds: Double, _ progress: (Double) -> Void) throws -> Bool {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        guard let header = try input.read(upToCount: 12), header.count == 12,
              String(decoding: header[4..<8], as: UTF8.self) == "ftyp" else { return false }
        let brand = String(decoding: header[8..<12], as: UTF8.self)
        guard (type == .mov && brand == "qt  ") ||
              (type == .mp4 && ["isom", "mp41", "mp42"].contains(brand)) else { return false }
        let length = try input.seekToEnd()
        try input.seek(toOffset: 0)
        guard FileManager.default.createFile(atPath: staging.path, contents: nil) else {
            throw Failure.cannotStartWriting(nil)
        }
        let output = try FileHandle(forWritingTo: staging)
        defer { try? output.close() }
        var copied: UInt64 = 0
        while copied < length {
            try Task.checkCancellation()
            // FileHandle may autorelease each read buffer until this synchronous loop returns.
            let count = try autoreleasepool {
                guard let chunk = try input.read(upToCount: 2 * 1024 * 1024), !chunk.isEmpty else {
                    throw Failure.readFailed(nil)
                }
                try output.write(contentsOf: chunk)
                return chunk.count
            }
            copied += UInt64(count)
            if seconds.isFinite { progress(seconds * Double(copied) / Double(length)) }
        }
        guard copied == length, try input.seekToEnd() == length else { throw Failure.readFailed(nil) }
        try output.close()
        return true
    }

    private struct Pipe: @unchecked Sendable {
        let output: AVAssetReaderOutput
        let input: AVAssetWriterInput
        let isVideo: Bool
    }
}
