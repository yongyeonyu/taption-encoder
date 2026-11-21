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

protocol TaptionSourceTrimExporting: Sendable {
    /// Writes `range` of `sourceURL` to `outputURL` without re-encoding.
    func exportTrimmedSource(
        from sourceURL: URL,
        range: TaptionTimeRange,
        to outputURL: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws
}

struct AVFoundationSourceTrimExporter: TaptionSourceTrimExporting {
    /// Fine enough to land between frames at any common rate, 29.97 and 59.94 included.
    private static let timescale: CMTimeScale = 90_000

    func exportTrimmedSource(
        from sourceURL: URL,
        range: TaptionTimeRange,
        to outputURL: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? FileManager.default.removeItem(at: outputURL)

        let asset = AVURLAsset(url: sourceURL)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw TaptionVideoCoreError.exportFailed("This video can't be trimmed: its format can't be copied.")
        }
        session.timeRange = CMTimeRange(
            start: CMTime(seconds: range.start, preferredTimescale: Self.timescale),
            duration: CMTime(seconds: range.duration, preferredTimescale: Self.timescale)
        )
        session.shouldOptimizeForNetworkUse = false

        let progressTask = Task {
            for await state in session.states(updateInterval: 0.25) {
                if case .exporting(let exportProgress) = state {
                    progress(exportProgress.fractionCompleted)
                }
            }
        }
        defer { progressTask.cancel() }
        do {
            try await session.export(to: outputURL, as: .mov)
        } catch is CancellationError {
            try? FileManager.default.removeItem(at: outputURL)
            throw CancellationError()
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            throw TaptionVideoCoreError.exportFailed("The trimmed part could not be cut out: \(error.localizedDescription)")
        }
        guard FileManager.default.fileExists(atPath: outputURL.path) else {
            throw TaptionVideoCoreError.exportFailed("The trimmed part could not be cut out.")
        }
        progress(1)
    }
}
