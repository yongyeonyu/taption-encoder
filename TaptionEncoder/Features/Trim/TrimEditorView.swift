@preconcurrency import AVFoundation
import SwiftUI
import UIKit

/// The cut editor's trim screen: a preview, a filmstrip and two handles that keep the start and end of the video,
/// like trimming a video in Photos. Only the kept stretch is encoded (see `TaptionSourceTrim`).
struct TrimEditorView: View {
    let target: TrimEditorTarget
    var onCancel: () -> Void
    var onDone: (TaptionTimeRange?) -> Void

    @StateObject private var model: TrimEditorModel

    init(
        target: TrimEditorTarget,
        onCancel: @escaping () -> Void,
        onDone: @escaping (TaptionTimeRange?) -> Void
    ) {
        self.target = target
        self.onCancel = onCancel
        self.onDone = onDone
        _model = StateObject(wrappedValue: TrimEditorModel(target: target))
    }

    var body: some View {
        VStack(spacing: 16) {
            header
            switch model.loadState {
            case .loading:
                Spacer()
                ProgressView()
                    .tint(TaptionTheme.mutedText)
                Spacer()
            case .unavailable(let message):
                Spacer()
                unavailableMessage(message)
                Spacer()
            case .ready:
                editor
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(TaptionTheme.appBackground.ignoresSafeArea())
        .task { await model.load() }
        .onDisappear { model.tearDown() }
        .accessibilityIdentifier("trimEditor")
    }

    private var header: some View {
        HStack {
            Button("Cancel", action: onCancel)
                .accessibilityIdentifier("trimEditor.cancel")
            Spacer()
            Text("Trim")
                .font(.headline)
                .foregroundStyle(TaptionTheme.primaryText)
            Spacer()
            Button("Done") { onDone(model.resultRange) }
                .fontWeight(.semibold)
                .disabled(model.loadState != .ready)
                .accessibilityIdentifier("trimEditor.done")
        }
        .foregroundStyle(TaptionTheme.accent)
        .frame(minHeight: 44)
    }

    private var editor: some View {
        VStack(spacing: 16) {
            TrimPlayerView(player: model.player)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .onTapGesture { model.togglePlayback() }
                .accessibilityLabel(target.displayName)

            HStack {
                Text(TrimTimeText.string(model.start, total: model.duration))
                Spacer()
                Text("Keeps \(TrimTimeText.string(model.keptDuration, total: model.duration))")
                    .foregroundStyle(TaptionTheme.primaryText)
                    .accessibilityIdentifier("trimEditor.kept")
                Spacer()
                Text(TrimTimeText.string(model.end, total: model.duration))
            }
            .font(.footnote.monospacedDigit())
            .foregroundStyle(TaptionTheme.mutedText)

            HStack(spacing: 12) {
                Button(action: model.togglePlayback) {
                    Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(TaptionTheme.primaryText)
                        .frame(width: 44, height: 56)
                }
                .accessibilityLabel(model.isPlaying ? "Pause" : "Play")
                .accessibilityIdentifier("trimEditor.play")

                TrimTimelineView(model: model)
                    .frame(height: 56)
            }

            HStack {
                Text("Drag the yellow handles. Only the part between them is encoded.")
                    .font(.footnote)
                    .foregroundStyle(TaptionTheme.mutedText)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("Reset") { model.resetTrim() }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(TaptionTheme.accent)
                    .disabled(model.resultRange == nil)
                    .accessibilityIdentifier("trimEditor.reset")
            }
        }
    }

    private func unavailableMessage(_ message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "film")
                .font(.system(size: 34))
                .foregroundStyle(TaptionTheme.mutedText)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(TaptionTheme.mutedText)
                .multilineTextAlignment(.center)
            Button("Close", action: onCancel)
                .foregroundStyle(TaptionTheme.accent)
                .frame(minHeight: 44)
        }
        .padding(.horizontal, 24)
        .accessibilityIdentifier("trimEditor.unavailable")
    }
}

// MARK: - Model

@MainActor
final class TrimEditorModel: ObservableObject {
    enum LoadState: Equatable {
        case loading
        case ready
        case unavailable(String)
    }

    static let thumbnailCount = 12

    @Published private(set) var loadState: LoadState = .loading
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var start: TimeInterval = 0
    @Published private(set) var end: TimeInterval = 0
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var thumbnails: [UIImage?] = []

    let player = AVPlayer()

    private let target: TrimEditorTarget
    private var timeObserver: Any?
    private var thumbnailTask: Task<Void, Never>?
    private var isSeeking = false
    private var pendingSeek: TimeInterval?
    private var audioSessionActive = false
    private var audioSessionID: String { "trim-\(target.id)" }

    init(target: TrimEditorTarget) {
        self.target = target
    }

    var keptDuration: TimeInterval { max(0, end - start) }

    /// What Done stores: `nil` when the handles still cover the whole video.
    var resultRange: TaptionTimeRange? {
        TaptionSourceTrim.effectiveRange(start: start, end: end, sourceDuration: duration)
    }

    func load() async {
        guard loadState == .loading else { return }
        let asset = AVURLAsset(url: target.sourceURL)
        do {
            let (isPlayable, isExportable, assetDuration) = try await asset.load(.isPlayable, .isExportable, .duration)
            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            let seconds = assetDuration.seconds
            guard isPlayable, isExportable, !videoTracks.isEmpty, seconds.isFinite, seconds > 0 else {
                loadState = .unavailable(Self.unsupportedMessage)
                return
            }
            duration = seconds
            let range = target.initialRange
            let clamped = TaptionSourceTrim.clamped(
                start: range?.start ?? 0,
                end: range?.end ?? seconds,
                sourceDuration: seconds
            )
            start = clamped.start
            end = clamped.end
            player.replaceCurrentItem(with: AVPlayerItem(asset: asset))
            player.actionAtItemEnd = .pause
            addTimeObserver()
            seek(to: start)
            loadState = .ready
            loadThumbnails(from: asset)
        } catch {
            AppLogger.warning(
                "Trim editor could not open the video",
                category: .ui,
                metadata: ["name": target.displayName, "error": error.localizedDescription]
            )
            loadState = .unavailable(Self.unsupportedMessage)
        }
    }

    private static let unsupportedMessage =
        "This video can't be trimmed here. Trimming works with videos iOS can play, such as MOV and MP4."

    func tearDown() {
        thumbnailTask?.cancel()
        thumbnailTask = nil
        player.pause()
        isPlaying = false
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        player.replaceCurrentItem(with: nil)
        if audioSessionActive {
            QueuePreviewAudioSessionController.deactivateAfterPreview(id: audioSessionID)
            audioSessionActive = false
        }
    }

    func togglePlayback() {
        guard loadState == .ready else { return }
        if isPlaying {
            player.pause()
            isPlaying = false
            return
        }
        if currentTime < start || currentTime >= end - 0.05 {
            seek(to: start)
        }
        isPlaying = true
        Task {
            if !audioSessionActive {
                try? await QueuePreviewAudioSessionController.activateForPreview(id: audioSessionID)
                audioSessionActive = true
            }
            guard isPlaying else { return }
            player.play()
        }
    }

    // MARK: Handles and scrubbing

    func moveStart(to seconds: TimeInterval) {
        pauseForEditing()
        start = TaptionSourceTrim.clamped(start: seconds, end: end, sourceDuration: duration).start
        seek(to: start)
    }

    func moveEnd(to seconds: TimeInterval) {
        pauseForEditing()
        end = TaptionSourceTrim.clamped(start: start, end: seconds, sourceDuration: duration).end
        seek(to: end)
    }

    /// Moves the playhead inside the kept stretch.
    func scrub(to seconds: TimeInterval) {
        pauseForEditing()
        seek(to: min(max(seconds, start), end))
    }

    func resetTrim() {
        pauseForEditing()
        start = 0
        end = duration
        seek(to: 0)
    }

    private func pauseForEditing() {
        if isPlaying {
            player.pause()
            isPlaying = false
        }
    }

    /// Exact seeks, chased: while one is running only the latest request is kept, so dragging a handle never
    /// queues up a backlog of seeks behind the finger.
    private func seek(to seconds: TimeInterval) {
        currentTime = seconds
        guard !isSeeking else {
            pendingSeek = seconds
            return
        }
        isSeeking = true
        player.seek(
            to: CMTime(seconds: seconds, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.isSeeking = false
                if let next = self.pendingSeek {
                    self.pendingSeek = nil
                    self.seek(to: next)
                }
            }
        }
    }

    private func addTimeObserver() {
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 30),
            queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                self?.playerTimeChanged(time.seconds)
            }
        }
    }

    private func playerTimeChanged(_ seconds: TimeInterval) {
        guard isPlaying, seconds.isFinite else { return }
        currentTime = seconds
        // Playback stops at the end handle, as in Photos, so what plays is what is kept.
        if seconds >= end - 0.01 {
            player.pause()
            isPlaying = false
            seek(to: end)
        }
    }

    private func loadThumbnails(from asset: AVURLAsset) {
        let count = Self.thumbnailCount
        thumbnails = Array(repeating: nil, count: count)
        let duration = duration
        thumbnailTask = Task { [weak self] in
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 180, height: 180)
            let step = duration / Double(count)
            let times = (0..<count).map { CMTime(seconds: (Double($0) + 0.5) * step, preferredTimescale: 600) }
            for await result in generator.images(for: times) {
                guard !Task.isCancelled else { return }
                guard let image = try? result.image,
                      let index = times.firstIndex(of: result.requestedTime) else { continue }
                self?.thumbnails[index] = UIImage(cgImage: image)
            }
        }
    }
}

// MARK: - Timeline

/// The filmstrip with the trim frame. The handles sit outside the kept stretch, so a handle at the very start or
/// end of the video still has room; the strip is inset by one handle width on each side.
private struct TrimTimelineView: View {
    @ObservedObject var model: TrimEditorModel

    private let handleWidth: CGFloat = 16
    private let trimColor = Color(red: 0.96, green: 0.77, blue: 0.26)
    @State private var dragOrigin: TimeInterval?

    var body: some View {
        GeometryReader { geometry in
            let stripWidth = max(1, geometry.size.width - handleWidth * 2)
            let height = geometry.size.height
            let x: (TimeInterval) -> CGFloat = { seconds in
                guard model.duration > 0 else { return handleWidth }
                return handleWidth + CGFloat(seconds / model.duration) * stripWidth
            }
            let startX = x(model.start)
            let endX = x(model.end)

            ZStack(alignment: .topLeading) {
                filmstrip
                    .frame(width: stripWidth, height: height - 8)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .offset(x: handleWidth, y: 4)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                let fraction = Double((value.location.x) / stripWidth)
                                model.scrub(to: fraction * model.duration)
                            }
                    )

                // What is cut away is dimmed.
                Rectangle()
                    .fill(Color.black.opacity(0.6))
                    .frame(width: max(0, startX - handleWidth), height: height - 8)
                    .offset(x: handleWidth, y: 4)
                    .allowsHitTesting(false)
                Rectangle()
                    .fill(Color.black.opacity(0.6))
                    .frame(width: max(0, handleWidth + stripWidth - endX), height: height - 8)
                    .offset(x: endX, y: 4)
                    .allowsHitTesting(false)

                // The frame around what is kept, top and bottom edges.
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(trimColor, lineWidth: 3)
                    .frame(width: endX - startX + handleWidth * 2, height: height)
                    .offset(x: startX - handleWidth)
                    .allowsHitTesting(false)

                // Playhead
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.white)
                    .frame(width: 3, height: height + 6)
                    .shadow(color: .black.opacity(0.5), radius: 2)
                    .offset(x: x(model.currentTime) - 1.5, y: -3)
                    .allowsHitTesting(false)

                handle(edge: .leading, stripWidth: stripWidth, height: height)
                    .offset(x: startX - handleWidth)
                handle(edge: .trailing, stripWidth: stripWidth, height: height)
                    .offset(x: endX)
            }
        }
    }

    private var filmstrip: some View {
        HStack(spacing: 0) {
            ForEach(Array(model.thumbnails.enumerated()), id: \.offset) { _, image in
                ZStack {
                    TaptionTheme.elevatedSurface
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
            }
        }
        .background(TaptionTheme.elevatedSurface)
    }

    private func handle(edge: HorizontalEdge, stripWidth: CGFloat, height: CGFloat) -> some View {
        let isStart = edge == .leading
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: isStart ? 6 : 0,
            bottomLeadingRadius: isStart ? 6 : 0,
            bottomTrailingRadius: isStart ? 0 : 6,
            topTrailingRadius: isStart ? 0 : 6,
            style: .continuous
        )
        let value = isStart ? model.start : model.end
        return shape
            .fill(trimColor)
            .overlay(
                Image(systemName: isStart ? "chevron.compact.left" : "chevron.compact.right")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(Color.black.opacity(0.75))
            )
            .frame(width: handleWidth, height: height)
            // A wider touch target than the drawn handle.
            .contentShape(Rectangle().inset(by: -14))
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        let origin = dragOrigin ?? value
                        if dragOrigin == nil { dragOrigin = origin }
                        let seconds = origin + Double(drag.translation.width / stripWidth) * model.duration
                        if isStart { model.moveStart(to: seconds) } else { model.moveEnd(to: seconds) }
                    }
                    .onEnded { _ in dragOrigin = nil }
            )
            .accessibilityElement()
            .accessibilityLabel(isStart ? "Start" : "End")
            .accessibilityValue(TrimTimeText.string(value, total: model.duration))
            .accessibilityAdjustableAction { direction in
                let step = max(0.1, model.duration / 100)
                let delta = direction == .increment ? step : -step
                if isStart { model.moveStart(to: model.start + delta) } else { model.moveEnd(to: model.end + delta) }
            }
            .accessibilityIdentifier(isStart ? "trimEditor.startHandle" : "trimEditor.endHandle")
    }
}

// MARK: - Player surface

private struct TrimPlayerView: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        return view
    }

    func updateUIView(_ view: PlayerLayerView, context: Context) {
        if view.playerLayer.player !== player {
            view.playerLayer.player = player
        }
    }

    final class PlayerLayerView: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}

// MARK: - Time text

enum TrimTimeText {
    /// `0:42.5`, or `1:02:03.4` once the video runs an hour or more. Tenths, because a trim is set to the frame.
    static func string(_ seconds: TimeInterval, total: TimeInterval) -> String {
        let value = max(0, seconds.isFinite ? seconds : 0)
        let tenths = Int((value * 10).rounded(.down))
        let wholeSeconds = tenths / 10
        let fraction = tenths % 10
        let hours = wholeSeconds / 3600
        let minutes = (wholeSeconds % 3600) / 60
        let secs = wholeSeconds % 60
        if total >= 3600 {
            return String(format: "%d:%02d:%02d.%d", hours, minutes, secs, fraction)
        }
        return String(format: "%d:%02d.%d", hours * 60 + minutes, secs, fraction)
    }
}
