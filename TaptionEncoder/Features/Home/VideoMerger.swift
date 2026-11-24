import AVFoundation
import CoreGraphics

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

    /// Where the merged file for a run goes. The folder is emptied before every merge, so at most one
    /// merged file is ever kept.
    static var workingDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("MergedInputs", isDirectory: true)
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

            if let audio = try? await asset.loadTracks(withMediaType: .audio).first,
               let audioRange = try? await audio.load(.timeRange) {
                if audioTrack == nil {
                    audioTrack = composition.addMutableTrack(
                        withMediaType: .audio,
                        preferredTrackID: kCMPersistentTrackID_Invalid
                    )
                }
                if let audioTrack {
                    // A clip without sound before this one leaves a silent gap to keep the sound in sync.
                    let audioEnd = audioTrack.timeRange.end
                    if audioEnd < cursor {
                        audioTrack.insertEmptyTimeRange(CMTimeRange(start: audioEnd, end: cursor))
                    }
                    // Never longer than the picture, or the next clip's sound would land inside this one.
                    let clipped = CMTimeRange(
                        start: audioRange.start,
                        duration: CMTimeMinimum(audioRange.duration, videoRange.duration)
                    )
                    do {
                        try audioTrack.insertTimeRange(clipped, of: audio, at: cursor)
                    } catch {
                        AppLogger.error(
                            "Merge stopped because a clip's audio could not be inserted",
                            category: .encoding,
                            metadata: ["error": error.localizedDescription]
                        )
                        throw MergeError.audioUnmergeable(displayName(url))
                    }
                }
            }

            if renderSize == nil {
                color = ColorTags(formatDescriptions: (try? await source.load(.formatDescriptions)) ?? [])
                renderSize = displaySize(naturalSize: naturalSize, preferredTransform: transform)
                if frameRate > 0 {
                    frameDuration = CMTime(seconds: 1.0 / Double(frameRate), preferredTimescale: 600_000)
                }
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
        session.videoComposition = videoComposition
        try? FileManager.default.removeItem(at: outputURL)
        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let monitor = Task {
            for await state in session.states(updateInterval: 0.25) {
                if case .exporting(let exportProgress) = state {
                    progress(exportProgress.fractionCompleted)
                }
            }
        }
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
