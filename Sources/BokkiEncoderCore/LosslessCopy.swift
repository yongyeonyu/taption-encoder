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
        public init(copiesMetadataTracks: Bool = false) { self.copiesMetadataTracks = copiesMetadataTracks }
    }

    /// - Parameter progress: the presentation time, in seconds, of the video sample just copied. It is called from
    ///   the copy's own queue, as often as there are samples; the caller throttles.
    /// - Throws: `Failure`, or `CancellationError` when the task is cancelled (the partial file is removed).
    public static func copy(
        source: URL, destination: URL, fileType: AVFileType, options: Options = Options(),
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws {
        let asset = AVURLAsset(url: source)
        let tracks = try await asset.load(.tracks)
        let assetDuration = try await asset.load(.duration)
        let isQuickTime = fileType == .mov

        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: destination, fileType: fileType)
        writer.shouldOptimizeForNetworkUse = false
        if assetDuration.timescale > 0 { writer.movieTimeScale = assetDuration.timescale }
        if isQuickTime { writer.metadata = try await asset.load(.metadata) }

        var pipes: [Pipe] = []
        for track in tracks {
            let type = track.mediaType
            guard type == .video || type == .audio || (type == .metadata && isQuickTime && options.copiesMetadataTracks) else { continue }

            let formats = try await track.load(.formatDescriptions)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { continue }

            let input = AVAssetWriterInput(mediaType: type, outputSettings: nil, sourceFormatHint: formats.first)
            input.expectsMediaDataInRealTime = false
            if type == .video {
                let timescale = try await track.load(.naturalTimeScale)
                if timescale > 0 { input.mediaTimeScale = timescale }
                input.transform = try await track.load(.preferredTransform)
            }
            if let tag = try? await track.load(.extendedLanguageTag) { input.extendedLanguageTag = tag }
            guard writer.canAdd(input) else { continue }

            reader.add(output)
            writer.add(input)
            pipes.append(Pipe(output: output, input: input, isVideo: type == .video))
        }
        guard !pipes.isEmpty else { throw Failure.nothingToCopy }

        guard reader.startReading() else { throw Failure.cannotStartReading(reader.error?.localizedDescription) }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw Failure.cannotStartWriting(writer.error?.localizedDescription)
        }
        writer.startSession(atSourceTime: .zero)

        await withTaskCancellationHandler {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                let group = DispatchGroup()
                for pipe in pipes {
                    group.enter()
                    let queue = DispatchQueue(label: "bokki.encoder-core.copy.\(pipe.input.mediaType.rawValue)")
                    pipe.input.requestMediaDataWhenReady(on: queue) {
                        while pipe.input.isReadyForMoreMediaData {
                            guard let sample = pipe.output.copyNextSampleBuffer() else {
                                pipe.input.markAsFinished()
                                group.leave()
                                return
                            }
                            if pipe.isVideo { progress(CMSampleBufferGetPresentationTimeStamp(sample).seconds) }
                            if !pipe.input.append(sample) {
                                pipe.input.markAsFinished()
                                group.leave()
                                return
                            }
                        }
                    }
                }
                group.notify(queue: .global()) { done.resume() }
            }
        } onCancel: {
            reader.cancelReading()
        }

        if reader.status == .cancelled || Task.isCancelled {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: destination)
            throw CancellationError()
        }
        if reader.status == .failed {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: destination)
            throw Failure.readFailed(reader.error?.localizedDescription)
        }

        await writer.finishWriting()
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: destination)
            throw Failure.writeFailed(writer.error?.localizedDescription)
        }
    }

    private struct Pipe: @unchecked Sendable {
        let output: AVAssetReaderTrackOutput
        let input: AVAssetWriterInput
        let isVideo: Bool
    }
}
