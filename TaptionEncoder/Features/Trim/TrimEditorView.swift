@preconcurrency import AVFoundation
import SwiftUI
import UIKit

/// The cut editor: a preview, a filmstrip and two handles that keep the start and end of the video, like trimming
/// in Photos. With the lifetime unlock the kept stretch can also be split into cuts, and cuts deleted or restored;
/// deleted cuts and the trimmed-off ends are drawn hatched and skipped in the preview. Only what is kept is
/// encoded (see `TaptionSourceTrim`).
struct TrimEditorView: View {
    let target: TrimEditorTarget
    var makeStoreSheet: () -> AnyView
    var onCancel: () -> Void
    var onDone: (TaptionCutList?, TaptionCutOutputMode) -> Void

    @AppStorage(UserDefaultsLifetimeUnlockStore.key) private var isProUnlocked = false
    @StateObject private var model: TrimEditorModel
    @State private var isStorePresented = false
    @State private var outputMode: TaptionCutOutputMode = .joined

    init(
        target: TrimEditorTarget,
        makeStoreSheet: @escaping () -> AnyView,
        onCancel: @escaping () -> Void,
        onDone: @escaping (TaptionCutList?, TaptionCutOutputMode) -> Void
    ) {
        self.target = target
        self.makeStoreSheet = makeStoreSheet
        self.onCancel = onCancel
        self.onDone = onDone
        _model = StateObject(wrappedValue: TrimEditorModel(target: target))
    }

    var body: some View {
        screenBody.analyticsScreen(.trim, returnsTo: .home)
    }

    @ViewBuilder
    private var screenBody: some View {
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
        .sheet(isPresented: $isStorePresented) {
            makeStoreSheet()
        }
        .accessibilityIdentifier("trimEditor")
    }

    private var header: some View {
        HStack {
            Button("Cancel", action: onCancel)
                .accessibilityIdentifier("trimEditor.cancel")
            Spacer()
            Text(isProUnlocked ? String(localized: "Cut") : String(localized: "Trim"))
                .font(.headline)
                .foregroundStyle(TaptionTheme.primaryText)
            Spacer()
            Button("Done") { onDone(model.resultCuts(isPro: isProUnlocked), effectiveOutputMode) }
                .fontWeight(.semibold)
                .disabled(model.loadState != .ready)
                .accessibilityIdentifier("trimEditor.done")
        }
        .foregroundStyle(TaptionTheme.accent)
        .frame(minHeight: 44)
    }

    private var editor: some View {
        VStack(spacing: 14) {
            TrimPlayerView(player: model.player)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
                .clipShape(RoundedRectangle(cornerRadius: TaptionRadius.card, style: .continuous))
                .onTapGesture { model.togglePlayback() }
                .accessibilityLabel(target.displayName)

            HStack {
                Text("\(TrimTimeText.string(model.currentTime, total: model.duration)) · f\(model.frameNumber)")
                    .accessibilityIdentifier("trimEditor.time")
                Spacer()
                Text("Keeps \(TrimTimeText.string(model.cuts.keptDuration, total: model.duration))")
                    .foregroundStyle(TaptionTheme.primaryText)
                    .accessibilityIdentifier("trimEditor.kept")
                Spacer()
                Text(TrimTimeText.string(model.duration, total: model.duration))
            }
            .font(.footnote.monospacedDigit())
            .foregroundStyle(TaptionTheme.mutedText)

            TrimTimelineView(model: model, showsHatch: isProUnlocked)
                .frame(height: 56)

            zoomControls

            cutTools

            if showsOutputMode {
                outputModePicker
            }

            HStack(alignment: .top) {
                Text(isProUnlocked
                     ? "Split at the playhead, then delete the cuts you don't want. Hatched parts are skipped."
                     : "Drag the yellow handles. Only the part between them is encoded.")
                    .font(.footnote)
                    .foregroundStyle(TaptionTheme.mutedText)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("Reset") { model.resetEdits() }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(TaptionTheme.accent)
                    .disabled(model.resultCuts(isPro: true) == nil)
                    .accessibilityIdentifier("trimEditor.reset")
            }
        }
    }

    /// Frame stepping, zoom, and the pan slider that appears once the timeline is magnified.
    private var zoomControls: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                stepButton(model.isPlaying ? "pause.fill" : "play.fill", label: model.isPlaying ? String(localized: "Pause") : String(localized: "Play"), id: "trimEditor.play") {
                    model.togglePlayback()
                }
                stepButton("backward.frame.fill", label: String(localized: "Previous frame"), id: "trimEditor.framePrev") { model.stepFrames(-1) }
                stepButton("forward.frame.fill", label: String(localized: "Next frame"), id: "trimEditor.frameNext") { model.stepFrames(1) }
                Spacer()
                stepButton("minus.magnifyingglass", label: String(localized: "Zoom out"), id: "trimEditor.zoomOut") {
                    model.setZoom(model.zoom / 2)
                }
                .disabled(model.zoom <= 1)
                Text(model.zoom < 10 ? String(format: "%.1f×", model.zoom) : String(format: "%.0f×", model.zoom))
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(TaptionTheme.mutedText)
                    .frame(width: 48)
                    .accessibilityIdentifier("trimEditor.zoomLevel")
                stepButton("plus.magnifyingglass", label: String(localized: "Zoom in"), id: "trimEditor.zoomIn") {
                    model.setZoom(model.zoom * 2)
                }
                .disabled(model.zoom >= model.maxZoom)
            }
        }
    }

    private func stepButton(_ systemImage: String, label: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(TaptionTheme.primaryText)
                .frame(width: 44, height: 36)
                .background(TaptionTheme.elevatedSurface, in: RoundedRectangle(cornerRadius: TaptionRadius.card, style: .continuous))
        }
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }

    /// Only offered when the edit leaves more than one cut to output.
    private var showsOutputMode: Bool {
        isProUnlocked && model.cuts.separateRanges().count >= 2
    }

    private var effectiveOutputMode: TaptionCutOutputMode {
        showsOutputMode ? outputMode : .joined
    }

    private var outputModePicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Output", selection: $outputMode) {
                Text("Join into one").tag(TaptionCutOutputMode.joined)
                Text("Each cut separately").tag(TaptionCutOutputMode.separate)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("trimEditor.outputMode")
            Text(outputMode == .joined
                 ? "The kept cuts are joined and encoded as one video."
                 : "Each kept cut becomes its own card and is encoded as its own video.")
                .font(.footnote)
                .foregroundStyle(TaptionTheme.mutedText)
        }
    }

    /// Split and delete/restore. Free people see them with a Pro badge; a tap opens the store.
    private var cutTools: some View {
        HStack(spacing: 12) {
            toolButton(
                title: String(localized: "Split"),
                systemImage: "scissors",
                identifier: "trimEditor.split",
                isEnabled: !isProUnlocked || model.canSplitAtPlayhead
            ) {
                if isProUnlocked { model.splitAtPlayhead() } else { isStorePresented = true }
            }
            toolButton(
                title: model.isSelectedDeleted ? "Restore" : "Delete",
                systemImage: model.isSelectedDeleted ? "arrow.uturn.backward" : "trash",
                identifier: "trimEditor.delete",
                isEnabled: !isProUnlocked || model.canToggleDeleteSelected
            ) {
                if isProUnlocked { model.toggleDeleteSelected() } else { isStorePresented = true }
            }
        }
    }

    private func toolButton(
        title: String,
        systemImage: String,
        identifier: String,
        isEnabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                Text(title)
                if !isProUnlocked {
                    Text("PRO")
                        .font(.system(size: 10, weight: .heavy))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(TaptionTheme.accent.opacity(0.2), in: Capsule())
                }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(isEnabled ? TaptionTheme.primaryText : TaptionTheme.disabledText)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(TaptionTheme.elevatedSurface, in: RoundedRectangle(cornerRadius: TaptionRadius.card, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .accessibilityIdentifier(identifier)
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
    @Published private(set) var cuts = TaptionCutList(duration: 0)
    @Published private(set) var currentTime: TimeInterval = 0 {
        didSet { recenterWindow() }
    }
    @Published private(set) var isPlaying = false
    @Published private(set) var thumbnails: [UIImage?] = []
    /// How far the timeline is magnified (1 = the whole video fits) and where the visible window starts.
    @Published private(set) var zoom: Double = 1
    @Published private(set) var windowStart: TimeInterval = 0
    /// One frame of the video, the grain every edit snaps to.
    private(set) var frameDuration: TimeInterval = 1.0 / 30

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

    var start: TimeInterval { cuts.start }

    // MARK: Zoom and frames

    var visibleSpan: TimeInterval { duration / zoom }
    /// Magnified until about ten frames fill the timeline.
    var maxZoom: Double { max(1, duration / (frameDuration * 10)) }
    var frameNumber: Int { Int((currentTime / frameDuration).rounded()) }

    /// The nearest frame boundary.
    func snapped(_ seconds: TimeInterval) -> TimeInterval {
        guard seconds.isFinite else { return 0 }
        let frame = (seconds / frameDuration).rounded() * frameDuration
        return min(max(frame, 0), duration)
    }

    func setZoom(_ value: Double) {
        zoom = min(max(value, 1), maxZoom)
        recenterWindow()
    }

    /// Magnified, the playhead stays in the middle and the timeline slides under it (clamped at the ends).
    private func recenterWindow() {
        windowStart = min(max(currentTime - visibleSpan / 2, 0), max(0, duration - visibleSpan))
    }

    /// Slides the timeline by a drag: the playhead moves to `origin` minus what the finger travelled.
    func pan(from origin: TimeInterval, byFraction fraction: Double) {
        scrub(to: origin - fraction * visibleSpan)
    }

    /// Moves the playhead by whole frames, inside the edited stretch.
    func stepFrames(_ count: Int) {
        pauseForEditing()
        let target = snapped(currentTime) + Double(count) * frameDuration
        seek(to: min(max(target, cuts.start), cuts.end))
    }
    var end: TimeInterval { cuts.end }

    /// What Done stores: `nil` when nothing is cut. Without the unlock only the handles count, so a free person
    /// can't keep splits or deletions they could not have made.
    func resultCuts(isPro: Bool) -> TaptionCutList? {
        let list = isPro ? cuts : cuts.collapsedToTrim()
        return list.isUntouched ? nil : list
    }

    // MARK: Selection

    /// The cut under the playhead, which Delete and Restore act on.
    var selectedIndex: Int? { cuts.segmentIndex(at: currentTime) }

    var isSelectedDeleted: Bool {
        selectedIndex.map { cuts.segments[$0].isDeleted } ?? false
    }

    var canSplitAtPlayhead: Bool { cuts.canSplit(at: snapped(currentTime)) }

    var canToggleDeleteSelected: Bool {
        selectedIndex.map { cuts.canDelete(at: $0) } ?? false
    }

    private var firstKeptStart: TimeInterval {
        cuts.segments.first(where: { !$0.isDeleted })?.start ?? cuts.start
    }

    private var lastKeptEnd: TimeInterval {
        cuts.segments.last(where: { !$0.isDeleted })?.end ?? cuts.end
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
            if let rate = try? await videoTracks[0].load(.nominalFrameRate), rate.isFinite, rate >= 1 {
                frameDuration = 1.0 / Double(rate)
            }
            if let initial = target.initialCuts, abs(initial.duration - seconds) < 0.5 {
                cuts = initial
            } else {
                cuts = TaptionCutList(duration: seconds)
            }
            player.replaceCurrentItem(with: AVPlayerItem(asset: asset))
            player.actionAtItemEnd = .pause
            addTimeObserver()
            seek(to: firstKeptStart)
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

    private static let skipLandingSlack: TimeInterval = 0.05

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
        if currentTime < start || currentTime >= lastKeptEnd - 0.05 {
            seek(to: firstKeptStart)
        } else if let index = selectedIndex, cuts.segments[index].isDeleted {
            seek(to: nextKeptStart(after: index) ?? firstKeptStart)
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

    // MARK: Handles, scrubbing and cuts

    func moveStart(to seconds: TimeInterval) {
        pauseForEditing()
        cuts.moveStart(to: snapped(seconds))
        seek(to: cuts.start)
    }

    func moveEnd(to seconds: TimeInterval) {
        pauseForEditing()
        cuts.moveEnd(to: snapped(seconds))
        seek(to: cuts.end)
    }

    /// Drags the boundary between two cuts; the preview shows the frame at the boundary.
    func moveBoundary(at index: Int, to seconds: TimeInterval) {
        pauseForEditing()
        if let moved = cuts.moveBoundary(at: index, to: snapped(seconds)) { seek(to: moved) }
    }

    /// Moves the playhead inside the edited stretch.
    func scrub(to seconds: TimeInterval) {
        pauseForEditing()
        seek(to: min(max(snapped(seconds), cuts.start), cuts.end))
    }

    func splitAtPlayhead() {
        pauseForEditing()
        let time = snapped(currentTime)
        if cuts.split(at: time) { seek(to: time) }
    }

    func toggleDeleteSelected() {
        pauseForEditing()
        guard let index = selectedIndex else { return }
        cuts.setDeleted(!cuts.segments[index].isDeleted, at: index)
    }

    func resetEdits() {
        pauseForEditing()
        cuts.reset()
        seek(to: 0)
    }

    private func nextKeptStart(after index: Int) -> TimeInterval? {
        cuts.segments.dropFirst(index + 1).first(where: { !$0.isDeleted })?.start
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
        // Playback stops after the last kept cut, as in Photos, so what plays is what is kept.
        if seconds >= lastKeptEnd - 0.01 {
            player.pause()
            isPlaying = false
            seek(to: lastKeptEnd)
            return
        }
        // A deleted cut is skipped: jump to where the next kept cut starts. A seek lands a hair before the time it
        // was asked for, so a time right at the end of the deleted cut is the landing, not still inside it;
        // without this slack the player re-seeks forever and freezes on the first frame of the kept cut.
        if let index = cuts.segmentIndex(at: seconds), cuts.segments[index].isDeleted,
           seconds < cuts.segments[index].end - Self.skipLandingSlack,
           let next = nextKeptStart(after: index) {
            seek(to: next)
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
///
/// Cut away parts are dimmed for the free trim. With the unlock they are hatched instead, as deleted cuts are:
/// a veil over the frames, diagonal stripes, a dashed outline and a crossed trash can.
private struct TrimTimelineView: View {
    @ObservedObject var model: TrimEditorModel
    let showsHatch: Bool

    private let handleWidth: CGFloat = 16
    private let trimColor = Color(red: 0.96, green: 0.77, blue: 0.26)
    @State private var dragOrigin: TimeInterval?
    @State private var boundaryOrigin: TimeInterval?
    @State private var pinchBase: Double?
    @State private var panOrigin: TimeInterval?

    var body: some View {
        GeometryReader { geometry in
            let stripWidth = max(1, geometry.size.width - handleWidth * 2)
            let height = geometry.size.height
            let span = max(0.001, model.visibleSpan)
            let x: (TimeInterval) -> CGFloat = { seconds in
                guard model.duration > 0 else { return handleWidth }
                return handleWidth + CGFloat((seconds - model.windowStart) / span) * stripWidth
            }
            let fullWidth = stripWidth * CGFloat(model.zoom)
            let startX = x(model.start)
            let endX = x(model.end)

            ZStack(alignment: .topLeading) {
                // The magnified filmstrip slides behind a window the width of the strip.
                Color.clear
                    .frame(width: stripWidth, height: height - 8)
                    .overlay(alignment: .leading) {
                        filmstrip
                            .frame(width: fullWidth, height: height - 8)
                            .offset(x: -CGFloat(model.windowStart / max(0.001, model.duration)) * fullWidth)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .contentShape(Rectangle())
                    // The gesture sits before the offset, so its x is measured from the strip's own left edge.
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                if model.zoom > 1 {
                                    let origin = panOrigin ?? model.currentTime
                                    if panOrigin == nil { panOrigin = origin }
                                    model.pan(from: origin, byFraction: Double(value.translation.width / stripWidth))
                                } else {
                                    model.scrub(to: Double(value.location.x / stripWidth) * span)
                                }
                            }
                            .onEnded { _ in panOrigin = nil }
                    )
                    .gesture(
                        MagnifyGesture()
                            .onChanged { value in
                                let base = pinchBase ?? model.zoom
                                if pinchBase == nil { pinchBase = base }
                                model.setZoom(base * Double(value.magnification))
                            }
                            .onEnded { _ in pinchBase = nil }
                    )
                    .offset(x: handleWidth, y: 4)

                // Cut away: the ends outside the handles, and every deleted cut.
                cutAway(x: handleWidth, width: max(0, startX - handleWidth), height: height, stripWidth: stripWidth)
                cutAway(x: endX, width: max(0, handleWidth + stripWidth - endX), height: height, stripWidth: stripWidth)
                ForEach(Array(model.cuts.segments.enumerated()), id: \.offset) { _, segment in
                    if segment.isDeleted {
                        cutAway(x: x(segment.start), width: x(segment.end) - x(segment.start), height: height, stripWidth: stripWidth)
                    }
                }

                // Where the cuts meet. Drag one to change the length of the cuts on either side.
                ForEach(Array(model.cuts.segments.enumerated()).dropFirst(), id: \.offset) { index, segment in
                    boundaryGrabber(index: index, at: segment.start, x: x(segment.start), stripWidth: stripWidth, height: height)
                }
                if model.cuts.segments.count > 1, let index = model.selectedIndex {
                    let segment = model.cuts.segments[index]
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .stroke(Color.white, lineWidth: 2)
                        .frame(width: max(0, x(segment.end) - x(segment.start)), height: height - 8)
                        .offset(x: x(segment.start), y: 4)
                        .allowsHitTesting(false)
                }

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
            .frame(width: geometry.size.width, height: height, alignment: .topLeading)
            .mask(Rectangle().padding(.vertical, -8))
        }
    }

    private func boundaryGrabber(index: Int, at time: TimeInterval, x: CGFloat, stripWidth: CGFloat, height: CGFloat) -> some View {
        ZStack {
            Rectangle().fill(Color.white.opacity(0.9)).frame(width: 2, height: height - 8)
            Capsule().fill(Color.white).frame(width: 8, height: 20)
                .overlay(Capsule().stroke(Color.black.opacity(0.45), lineWidth: 1))
        }
        .frame(width: 28, height: height)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { drag in
                    let origin = boundaryOrigin ?? time
                    if boundaryOrigin == nil { boundaryOrigin = origin }
                    model.moveBoundary(at: index, to: origin + Double(drag.translation.width / stripWidth) * model.visibleSpan)
                }
                .onEnded { _ in boundaryOrigin = nil }
        )
        .offset(x: x - 14)
        .accessibilityElement()
        .accessibilityLabel("Cut boundary")
        .accessibilityValue(TrimTimeText.string(time, total: model.duration))
        .accessibilityAdjustableAction { direction in
            let step = max(0.1, model.duration / 100)
            model.moveBoundary(at: index, to: time + (direction == .increment ? step : -step))
        }
        .accessibilityIdentifier("trimEditor.boundary.\(index)")
    }

    @ViewBuilder
    private func cutAway(x rawX: CGFloat, width rawWidth: CGFloat, height: CGFloat, stripWidth: CGFloat) -> some View {
        // Only the part inside the strip is drawn: a magnified cut can be thousands of points wide.
        let x = max(rawX, handleWidth)
        let width = min(rawX + rawWidth, handleWidth + stripWidth) - x
        if width > 0.5 {
            Group {
                if showsHatch {
                    HatchedRegion()
                } else {
                    Rectangle().fill(Color.black.opacity(0.6))
                }
            }
            .frame(width: width, height: height - 8)
            .offset(x: x, y: 4)
            .allowsHitTesting(false)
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
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .onChanged { drag in
                        let origin = dragOrigin ?? value
                        if dragOrigin == nil { dragOrigin = origin }
                        let seconds = origin + Double(drag.translation.width / stripWidth) * model.visibleSpan
                        if isStart { model.moveStart(to: seconds) } else { model.moveEnd(to: seconds) }
                    }
                    .onEnded { _ in dragOrigin = nil }
            )
            .accessibilityElement()
            .accessibilityLabel(isStart ? String(localized: "Start") : String(localized: "End"))
            .accessibilityValue(TrimTimeText.string(value, total: model.duration))
            .accessibilityAdjustableAction { direction in
                let step = max(0.1, model.duration / 100)
                let delta = direction == .increment ? step : -step
                if isStart { model.moveStart(to: model.start + delta) } else { model.moveEnd(to: model.end + delta) }
            }
            .accessibilityIdentifier(isStart ? "trimEditor.startHandle" : "trimEditor.endHandle")
    }
}

/// A cut away stretch of the strip: a veil over the frames, diagonal stripes every 10 points, a dashed outline and
/// a crossed trash can when there is room for it.
private struct HatchedRegion: View {
    var body: some View {
        Canvas { context, size in
            let rect = CGRect(origin: .zero, size: size)
            context.fill(Path(rect), with: .color(TaptionTheme.appBackground.opacity(0.74)))
            var stripes = Path()
            var offset: CGFloat = -size.height
            while offset < size.width {
                stripes.move(to: CGPoint(x: offset, y: size.height))
                stripes.addLine(to: CGPoint(x: offset + size.height, y: 0))
                offset += 10
            }
            context.stroke(stripes, with: .color(TaptionTheme.mutedText.opacity(0.4)), lineWidth: 1)
            context.stroke(
                Path(roundedRect: rect.insetBy(dx: 0.75, dy: 0.75), cornerRadius: 3),
                with: .color(TaptionTheme.mutedText.opacity(0.7)),
                style: StrokeStyle(lineWidth: 1.5, dash: [4, 3])
            )
            if size.width >= 28 {
                var icon = context.resolve(Image(systemName: "trash.slash"))
                icon.shading = .color(TaptionTheme.mutedText)
                context.draw(icon, at: CGPoint(x: size.width / 2, y: size.height / 2))
            }
        }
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
