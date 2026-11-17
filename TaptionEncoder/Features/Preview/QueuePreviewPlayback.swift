import AVFoundation
import Foundation
import MediaPlayer
import SwiftUI
import UIKit
import UniformTypeIdentifiers
#if DEBUG
@_spi(ValidationHarness) import SwiftVLC
#else
import SwiftVLC
#endif

enum QueuePreviewDemuxMode: Equatable {
    case automatic
    case avformat

    var logValue: String {
        switch self {
        case .automatic:
            return "automatic"
        case .avformat:
            return "avformat"
        }
    }
}

@MainActor
final class QueuePreviewPlaybackLifetime {
    private var operationID: UUID?

    func begin() -> UUID {
        let id = UUID()
        operationID = id
        return id
    }

    func isCurrent(_ id: UUID) -> Bool { operationID == id }
    func invalidate() { operationID = nil }

    func check(_ id: UUID) throws {
        try Task.checkCancellation()
        guard isCurrent(id) else { throw CancellationError() }
    }
}

@MainActor
enum QueuePreviewPlaybackAttempts {
    static func run(
        demuxModes: [QueuePreviewDemuxMode],
        validate: () throws -> Void,
        stop: () -> Void,
        play: (Int, QueuePreviewDemuxMode) throws -> Void,
        waitForOutput: () async throws -> Bool,
        didFinishAttempt: (Int, QueuePreviewDemuxMode, Bool) -> Void
    ) async throws -> Bool {
        for (index, mode) in demuxModes.enumerated() {
            try validate()
            stop()
            try await Task.sleep(nanoseconds: index == 0 ? 80_000_000 : 180_000_000)
            try validate()
            try play(index, mode)
            let ready = try await waitForOutput()
            try validate()
            didFinishAttempt(index, mode, ready)
            if ready { return true }
        }
        return false
    }
}

enum QueuePreviewPlaybackResumeError: LocalizedError {
    case notSeekable
    case seekNotCompleted

    var errorDescription: String? {
        "Playback position could not be restored. Close and open the video again."
    }
}

@MainActor
enum QueuePreviewSeekCompletion {
    static func confirmPausedSeek(
        validate: () throws -> Void,
        waitForOutput: () async throws -> Void,
        retryWhilePlaying: () async throws -> Void
    ) async throws {
        try validate()
        do {
            try await waitForOutput()
        } catch QueuePreviewPlaybackResumeError.seekNotCompleted {
            try validate()
            try await retryWhilePlaying()
        }
        try validate()
    }

    static func waitUntilReady(
        isPlaying: () -> Bool,
        reportedSeconds: () -> Double?,
        validate: () throws -> Void,
        maxPolls: Int = 100
    ) async throws {
        // A vout and seekable flag can precede a stable input/audio clock.
        // Seeking during that opening window may be accepted but ignored.
        for _ in 0..<maxPolls {
            try validate()
            if isPlaying(), let seconds = reportedSeconds(), seconds.isFinite, seconds > 0 { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        try validate()
        throw QueuePreviewPlaybackResumeError.seekNotCompleted
    }

    static func wait(
        targetSeconds: Double,
        reportedSeconds: () -> Double?,
        validate: () throws -> Void,
        didDisplayFrame: () -> Bool = { false },
        maxPolls: Int = 250
    ) async throws {
        // SwiftVLC's currentTime is optimistic after seek(). Only a native
        // time/position event can confirm that the asynchronous seek landed.
        var closestNativeSeconds: Double?
        for _ in 0..<maxPolls {
            try validate()
            if let seconds = reportedSeconds(), seconds.isFinite {
                if closestNativeSeconds.map({ abs(seconds - targetSeconds) < abs($0 - targetSeconds) }) ?? true {
                    closestNativeSeconds = seconds
                }
                // Native time events can arrive about 400 ms after a playing
                // seek. Confirm that bounded delay instead of treating it as
                // a failed seek, while rejecting unrelated timeline positions.
                if abs(seconds - targetSeconds) <= 0.5 { return }
            }
            // Paused libVLC seeks do not always emit timeline events.
            // A new displayed video frame is an independent output ack.
            if didDisplayFrame() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        try validate()
        AppLogger.warning("Queue preview seek confirmation timed out", category: .ui, metadata: [
            "targetSeconds": String(targetSeconds),
            "closestNativeSeconds": closestNativeSeconds.map(String.init(describing:)) ?? "none"
        ])
        throw QueuePreviewPlaybackResumeError.seekNotCompleted
    }
}

@MainActor
enum QueuePreviewVLCSeek {
    private final class NativeClock { var seconds: Double? }

    static func seek(
        _ player: Player, to seconds: Double, pauseBeforeSeeking: Bool, validate: () throws -> Void
    ) async throws {
        try validate()
        let clock = NativeClock()
        let events = player.events(policy: .newest(8), filter: {
            if case .timeChanged = $0 { return true }
            if case .positionChanged = $0 { return true }
            return false
        })
        let observer = Task { @MainActor in
            for await event in events {
                guard !Task.isCancelled else { return }
                if case .timeChanged(let time) = event {
                    clock.seconds = QueuePreviewPlaybackMath.seconds(from: time)
                } else if case .positionChanged(let position) = event,
                          let duration = QueuePreviewPlaybackMath.seconds(from: player.duration), duration > 0 {
                    // A paused seek may only publish a native position event.
                    clock.seconds = position * duration
                }
            }
        }
        defer { observer.cancel() }
        // Warm the input clock before pausing or seeking. For paused handoffs,
        // seek only after pause is acknowledged to avoid timeline drift.
        player.resume()
        try await QueuePreviewSeekCompletion.waitUntilReady(
            isPlaying: { player.state == .playing }, reportedSeconds: { clock.seconds }, validate: validate
        )
        AppLogger.info("Queue preview seek ready", category: .ui, metadata: [
            "targetSeconds": "\(seconds)", "nativeSeconds": "\(clock.seconds ?? 0)"
        ])
        if pauseBeforeSeeking {
            player.pause()
            try await waitForPause(player, validate: validate)
            try await Task.sleep(for: .milliseconds(50))
            try validate()
        }
        let displayedPictures = pauseBeforeSeeking ? player.statistics?.displayedPictures : nil
        clock.seconds = nil
        try player.seek(to: .seconds(seconds))
        if pauseBeforeSeeking {
            try await QueuePreviewSeekCompletion.confirmPausedSeek(
                validate: validate,
                waitForOutput: {
                    #if DEBUG
                    if ProcessInfo.processInfo.environment["TAPTION_FORCE_PAUSED_SEEK_RETRY"] == "1" {
                        throw QueuePreviewPlaybackResumeError.seekNotCompleted
                    }
                    #endif
                    try await QueuePreviewSeekCompletion.wait(
                        targetSeconds: seconds, reportedSeconds: { clock.seconds }, validate: validate,
                        didDisplayFrame: {
                            guard let displayedPictures, let current = player.statistics?.displayedPictures else { return false }
                            return current > displayedPictures
                        }, maxPolls: 25
                    )
                },
                retryWhilePlaying: {
                    AppLogger.info("Queue preview paused seek retried while muted", category: .ui, metadata: [
                        "targetSeconds": "\(seconds)"
                    ])
                    let wasMuted = player.isMuted
                    player.isMuted = true
                    defer {
                        if (try? validate()) != nil { player.isMuted = wasMuted }
                    }
                    clock.seconds = nil
                    player.resume()
                    // Resume is asynchronous too. A seek sent while the input
                    // is still paused can repeat the original ignored seek.
                    try await QueuePreviewSeekCompletion.waitUntilReady(
                        isPlaying: { player.state == .playing }, reportedSeconds: { clock.seconds },
                        validate: validate
                    )
                    clock.seconds = nil
                    try player.seek(to: .seconds(seconds))
                    try await QueuePreviewSeekCompletion.wait(
                        targetSeconds: seconds, reportedSeconds: { clock.seconds }, validate: validate
                    )
                    try validate()
                    player.pause()
                    try await waitForPause(player, validate: validate)
                }
            )
        } else {
            try await QueuePreviewSeekCompletion.wait(
                targetSeconds: seconds, reportedSeconds: { clock.seconds }, validate: validate
            )
        }
        AppLogger.info("Queue preview seek completed", category: .ui, metadata: [
            "targetSeconds": "\(seconds)", "nativeSeconds": clock.seconds.map(String.init(describing:)) ?? "none",
            "paused": "\(pauseBeforeSeeking)",
            "displayedPictures": player.statistics.map { "\($0.displayedPictures)" } ?? "unavailable"
        ])
    }

    private static func waitForPause(_ player: Player, validate: () throws -> Void) async throws {
        for _ in 0..<100 {
            try validate()
            if player.state == .paused { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        try validate()
        throw QueuePreviewPlaybackResumeError.seekNotCompleted
    }
}

@MainActor
enum QueuePreviewPlaybackRestorer {
    static func restore(
        snapshot: QueuePreviewPlaybackSnapshot,
        validate: () throws -> Void,
        isSeekable: () -> Bool,
        durationSeconds: () -> Double?,
        seek: (Double) async throws -> Void,
        setPlaying: (Bool) -> Void
    ) async throws {
        try validate()
        if snapshot.seconds > 0 {
            for _ in 0..<100 {
                try validate()
                if isSeekable() { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            try validate()
            guard isSeekable() else { throw QueuePreviewPlaybackResumeError.notSeekable }
            try await seek(snapshot.clampedSeconds(durationSeconds: durationSeconds()))
        }
        try validate()
        setPlaying(snapshot.isPlaying)
    }
}

#if DEBUG
enum QueuePreviewDebugHandoff {
    static var automaticallyRestoresFullPreview: Bool {
        ProcessInfo.processInfo.environment["TAPTION_AUTO_RESTORE_PREVIEW"] == "1"
    }

    static var requestedSnapshot: QueuePreviewPlaybackSnapshot? {
        guard let rawSeconds = ProcessInfo.processInfo.environment["TAPTION_HANDOFF_SEEK_SECONDS"],
              let seconds = Double(rawSeconds), seconds.isFinite, seconds >= 0 else { return nil }
        return QueuePreviewPlaybackSnapshot(
            seconds: seconds,
            isPlaying: ProcessInfo.processInfo.environment["TAPTION_HANDOFF_PAUSED"] != "1"
        )
    }
}
#endif

/// Which engine presents the queue preview.
///
/// Two engines, and neither covers everything:
///
/// - `.vlc` — libVLC. Reads every container the encoder reads, which is why it is the default.
///   On iOS it renders through its sample-buffer output, and its VideoToolbox session rejects
///   tracks that carry more than one sample description with differing parameter sets. Dolby
///   Vision profile 8 keeps a second `hvc1` entry for the base layer, so the decoder reports
///   `kVTVideoDecoderBadDataErr`, restarts, and discards every frame. The video output still
///   exists, so `hasVideoOutput` reports `true` while the screen stays black — a track-level
///   probe cannot detect this.
/// - `.native` — `AVPlayerViewController`. Parses those tracks the way Photos and Files do, and
///   presents HDR with the system's own tone mapping.
///
/// So the split follows *what the system understands better*, not preference: HDR, more than
/// eight bits per component, and alpha composition go native; everything else keeps libVLC's far
/// wider container support.
enum QueuePreviewPlaybackRoute: Equatable {
    case native
    case vlc
}

enum QueuePreviewPlaybackRoutePlanner {
    /// Containers `AVFoundation` opens. Outside this set the native engine has nothing to read,
    /// so libVLC stays the only option even for HDR sources.
    static let nativeReadableContainers: Set<TaptionVideoContainer> = [.mp4, .mov, .m4v]

    static func route(
        for track: TaptionVideoTrackInfo?,
        container: TaptionVideoContainer
    ) -> QueuePreviewPlaybackRoute {
        guard let track else { return .vlc }

        // Unchanged behaviour: only Apple's compositor renders HEVC Alpha correctly, and only in
        // QuickTime files.
        if track.codec == .hevcWithAlpha {
            return container == .mov ? .native : .vlc
        }

        guard nativeReadableContainers.contains(container) else { return .vlc }

        if track.codec == .dolbyVisionHEVC {
            return .native
        }

        if track.color.isHDR || (track.color.bitDepth ?? 8) > 8 {
            return .native
        }

        return .vlc
    }

    static func route(for preview: QueueVideoPreview) -> QueuePreviewPlaybackRoute {
        preview.usesNativePlayback ? .native : .vlc
    }
}

/// Owns one libVLC player per view identity. SwiftUI re-runs a view struct's initializer on every parent update, so
/// a `@State` initial value would build (and discard) a libVLC instance and player each time; `@StateObject`
/// evaluates its autoclosure once.
@MainActor
final class QueuePreviewPlayerHolder: ObservableObject {
    let player: Player

    init() {
        player = QueuePreviewPlayerFactory.makePreviewPlayer()
    }
}

enum QueuePreviewPlayerFactory {
    static let softwareDecodeInstance = makeSoftwareDecodeInstance(applicationName: "BOKKI Encoder Preview")
    static let thumbnailDecodeInstance = makeSoftwareDecodeInstance(applicationName: "BOKKI Encoder Thumbnail")

    @MainActor
    static func makePreviewPlayer() -> Player {
        Player(
            instance: makeSoftwareDecodeInstance(
                applicationName: "BOKKI Encoder Preview \(UUID().uuidString)"
            )
        )
    }

    @discardableResult
    static func configureSoftwareDecodeOptions(
        on media: Media,
        sourceURL: URL,
        allowsAudio: Bool = true,
        demuxMode: QueuePreviewDemuxMode = .automatic
    ) -> [String] {
        let options = softwareDecodeOptions(
            for: sourceURL,
            allowsAudio: allowsAudio,
            demuxMode: demuxMode
        )
        for option in options {
            media.addOption(option)
        }
        return options
    }

    static func previewDemuxModes(for sourceURL: URL) -> [QueuePreviewDemuxMode] {
        switch sourceURL.pathExtension.lowercased() {
        case "mov", "qt":
            return [.automatic, .avformat]
        case "avi", "divx":
            return [.avformat, .automatic]
        default:
            return [.automatic]
        }
    }

    static func softwareDecodeOptions(
        for sourceURL: URL,
        allowsAudio: Bool = true,
        demuxMode: QueuePreviewDemuxMode = .automatic
    ) -> [String] {
        var options = [
            ":no-sub-autodetect-file",
            ":no-drop-late-frames",
            ":no-skip-frames"
        ]
        if !allowsAudio {
            options.append(":no-audio")
        }
        if shouldUseAVFormatDemux(for: sourceURL, demuxMode: demuxMode) {
            options.append(":demux=avformat")
        }
        if sourceURL.pathExtension.lowercased() == "h261" {
            options.append(":avformat-format=h261")
        }
        if sourceURL.pathExtension.lowercased() == "vc1" {
            options.append(":avformat-format=vc1")
        }
        return options
    }

    private static func shouldUseAVFormatDemux(
        for sourceURL: URL,
        demuxMode: QueuePreviewDemuxMode
    ) -> Bool {
        switch demuxMode {
        case .avformat:
            return true
        case .automatic:
            switch sourceURL.pathExtension.lowercased() {
            case "avi", "divx", "h261", "h263", "m1v", "m2v", "vc1":
                return true
            default:
                return false
            }
        }
    }

    private static func makeSoftwareDecodeInstance(applicationName: String) -> VLCInstance {
        do {
            return try VLCInstance(
                arguments: VLCInstance.defaultArguments,
                applicationName: applicationName,
                httpUserAgent: "TaptionEncoder/1.0"
            )
        } catch {
            AppLogger.warning(
                "Falling back to the shared VLC instance for queue preview",
                category: .ui,
                metadata: ["error": String(describing: error)]
            )
            return .shared
        }
    }
}
