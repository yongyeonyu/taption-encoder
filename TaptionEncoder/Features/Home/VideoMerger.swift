import AVFoundation
import CoreGraphics
import Darwin

/// "Merge into One": joins several videos end to end into one temporary file, which then goes through the
/// normal single-video convert. The output frame is the first clip's displayed size and frame rate; every
/// other clip is scaled to fit inside it, centred, with black bars where the shapes differ.
///
/// Only formats AVFoundation can read can be merged (MP4, MOV, M4V and the like). Files that only the VLC
/// path can open (MKV, WebM, AVI) fail with `MergeError.unreadable`.
enum VideoMerger {
    enum MergeError: LocalizedError, Equatable {
        case tooFewClips
        case unreadable(String)
        case exportUnavailable
        case audioUnmergeable(String)

        var errorDescription: String? {
            switch self {
            case .tooFewClips:
                return String(localized: "Choose at least two videos to merge.")
            case .unreadable(let name):
                return "\(name) has no video track the merger can read."
            case .exportUnavailable:
                return String(localized: "This iPhone cannot write the merged video.")
            case .audioUnmergeable(let name):
                return String(localized: "The sound of \(name) could not be merged, so the merge was stopped instead of dropping it.")
            }
        }
    }

    /// Each run owns a separate subdirectory so an older export can still be saving.
    static var workingDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("MergedInputs", isDirectory: true)
    }

    /// Only remove a per-run directory, and only if it is still empty.
    static func removeEmptyRunDirectory(for file: URL) {
        let directory = file.deletingLastPathComponent()
        guard UUID(uuidString: directory.lastPathComponent) != nil,
              MediaFileIdentity.refersToSameFile(directory.deletingLastPathComponent(), workingDirectory) else { return }
        _ = directory.withUnsafeFileSystemRepresentation { path in path.map { rmdir($0) } }
    }

    static func outputURL(firstClip: URL, directory: URL = workingDirectory) -> URL {
        let stem = firstClip.deletingPathExtension().lastPathComponent
        return directory.appendingPathComponent("\(stem)_merged.mov")
    }

    /// The size a track shows at once its rotation is applied, rounded to even numbers for the encoder.
    static func displaySize(naturalSize: CGSize, preferredTransform: CGAffineTransform) -> CGSize {
        let rect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        func even(_ value: CGFloat) -> CGFloat {
            let rounded = Int(abs(value).rounded())
            return CGFloat(max(2, rounded - rounded % 2))
        }
        return CGSize(width: even(rect.width), height: even(rect.height))
    }

    /// The transform that turns a track upright and fits it, centred, inside `renderSize`.
    static func aspectFitTransform(
        naturalSize: CGSize,
        preferredTransform: CGAffineTransform,
        renderSize: CGSize
    ) -> CGAffineTransform {
        let displayed = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let width = abs(displayed.width)
        let height = abs(displayed.height)
        guard width > 0, height > 0 else { return preferredTransform }
        let scale = min(renderSize.width / width, renderSize.height / height)
        return preferredTransform
            .concatenating(CGAffineTransform(translationX: -displayed.minX, y: -displayed.minY))
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(
                translationX: (renderSize.width - width * scale) / 2,
                y: (renderSize.height - height * scale) / 2
            ))
    }

    /// The colour description of a clip, as AVVideoComposition wants it. Nil unless all three are tagged.
    struct ColorTags: Equatable {
        var primaries: String
        var transfer: String
        var matrix: String

        init?(formatDescriptions: [CMFormatDescription]) {
            guard let description = formatDescriptions.first,
                  let primaries = CMFormatDescriptionGetExtension(
                      description, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries) as? String,
                  let transfer = CMFormatDescriptionGetExtension(
                      description, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String,
                  let matrix = CMFormatDescriptionGetExtension(
                      description, extensionKey: kCMFormatDescriptionExtension_YCbCrMatrix) as? String else {
                return nil
            }
            self.primaries = primaries
            self.transfer = transfer
            self.matrix = matrix
        }

        var isHDR: Bool {
            transfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
                || transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
        }
    }

    /// Merges `urls` in order into `outputURL`. `progress` gets the export's fraction (0...1).
    /// Cancelling the calling task stops the export and throws `CancellationError`.
    static func merge(
        urls: [URL],
        to outputURL: URL,
        displayName: (URL) -> String = { $0.lastPathComponent },
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        guard urls.count > 1 else { throw MergeError.tooFewClips }
        for url in urls {
            try MediaFileIdentity.validateEncodingOutput(source: url, temporary: outputURL)
        }
        let composition = AVMutableComposition()
        guard let videoTrack = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw MergeError.exportUnavailable
        }
        var audioTrack: AVMutableCompositionTrack?
        var instructions: [AVMutableVideoCompositionInstruction] = []
        var cursor = CMTime.zero
        var renderSize: CGSize?
        var frameDuration = CMTime(value: 1, timescale: 30)
        var color: ColorTags?

        for url in urls {
            try Task.checkCancellation()
            let asset = AVURLAsset(url: url)
            let source: AVAssetTrack
            let naturalSize: CGSize
            let transform: CGAffineTransform
            let frameRate: Float
            let videoRange: CMTimeRange
            do {
                guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                    throw MergeError.unreadable(displayName(url))
                }
                source = track
                (naturalSize, transform, frameRate, videoRange) = try await track.load(
                    .naturalSize, .preferredTransform, .nominalFrameRate, .timeRange
                )
            } catch let error as MergeError {
                throw error
            } catch {
                throw MergeError.unreadable(displayName(url))
            }
            guard videoRange.duration.seconds > 0, naturalSize.width > 0, naturalSize.height > 0 else {
                throw MergeError.unreadable(displayName(url))
            }
            try videoTrack.insertTimeRange(videoRange, of: source, at: cursor)

            let audioSources = try await asset.loadTracks(withMediaType: .audio)
            guard audioSources.count <= 1 else { throw MergeError.audioUnmergeable(displayName(url)) }
            if let audio = audioSources.first {
                let range = try await audio.load(.timeRange)
                guard let placement = ClipTiming.audioPlacement(audio: range, video: videoRange, cursor: cursor) else {
                    throw MergeError.audioUnmergeable(displayName(url))
                }
                if audioTrack == nil {
                    audioTrack = composition.addMutableTrack(
                        withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid
                    )
                }
                guard let audioTrack else { throw MergeError.audioUnmergeable(displayName(url)) }
                let audioEnd = audioTrack.timeRange.end
                if audioEnd < placement.start {
                    audioTrack.insertEmptyTimeRange(CMTimeRange(start: audioEnd, end: placement.start))
                }
                do {
                    try audioTrack.insertTimeRange(placement.range, of: audio, at: placement.start)
                } catch {
                    throw MergeError.audioUnmergeable(displayName(url))
                }
            }

            if renderSize == nil {
                color = ColorTags(formatDescriptions: (try? await source.load(.formatDescriptions)) ?? [])
                renderSize = displaySize(naturalSize: naturalSize, preferredTransform: transform)
                frameDuration = HW_AppleHEVCCodecAlgorithm.sourceFrameDuration(
                    nominalFrameRate: frameRate, minFrameDuration: try? await source.load(.minFrameDuration)
                )
            }
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: videoTrack)
            layer.setTransform(
                aspectFitTransform(
                    naturalSize: naturalSize,
                    preferredTransform: transform,
                    renderSize: renderSize ?? naturalSize
                ),
                at: cursor
            )
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: cursor, duration: videoRange.duration)
            instruction.layerInstructions = [layer]
            instructions.append(instruction)
            cursor = cursor + videoRange.duration
        }

        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = renderSize ?? CGSize(width: 1920, height: 1080)
        videoComposition.frameDuration = frameDuration
        videoComposition.instructions = instructions
        // Without the first clip's colour tags the composition renders in SDR (BT.709), so an HDR recording
        // would come out flattened. With them, the HEVC preset writes the merged file in the same HDR format.
        if let color {
            videoComposition.colorPrimaries = color.primaries
            videoComposition.colorTransferFunction = color.transfer
            videoComposition.colorYCbCrMatrix = color.matrix
        }

        guard let session = AVAssetExportSession(
            asset: composition,
            presetName: AVAssetExportPresetHEVCHighestQuality
        ) else {
            throw MergeError.exportUnavailable
        }
        // A single clip's look, lens correction or capture role cannot describe a montage.
        session.metadata = []
        session.videoComposition = videoComposition
        guard !FileManager.default.fileExists(atPath: outputURL.path) else { throw CocoaError(.fileWriteFileExists) }
        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let monitor = session.progressPollingTask(progress)
        defer { monitor.cancel() }
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await session.export(to: outputURL, as: .mov)
        } onCancel: {
            session.cancelExport()
        }
        try Task.checkCancellation()
        progress(1)
    }
}
