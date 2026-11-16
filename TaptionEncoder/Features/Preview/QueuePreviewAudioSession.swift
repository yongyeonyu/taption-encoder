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

@MainActor
enum QueuePreviewAudioSessionController {
    private static let lifetime = QueuePreviewAudioSessionLifetime(
        activate: { await QueuePreviewAudioSessionWorker.activate() },
        deactivate: { await QueuePreviewAudioSessionWorker.deactivate() }
    )

    static func activateForPreview(id: String) async throws {
        try await lifetime.activate(id: id)
    }

    static func deactivateAfterPreview(id: String) {
        lifetime.deactivate(id: id)
    }
}

// Session requests are serialized across full/mini and native/VLC transitions.
// An old player's delayed shutdown must not deactivate a newer player's audio.
@MainActor
final class QueuePreviewAudioSessionLifetime {
    private(set) var ownerID: String?
    private var requestID = UUID()
    private var lastOperation: Task<Void, Never>?
    private let activateBody: @MainActor () async -> Void
    private let deactivateBody: @MainActor () async -> Void

    init(activate: @escaping @MainActor () async -> Void, deactivate: @escaping @MainActor () async -> Void) {
        activateBody = activate
        deactivateBody = deactivate
    }

    func activate(id: String) async throws {
        try Task.checkCancellation()
        let request = UUID()
        requestID = request
        ownerID = id
        let previous = lastOperation
        let operation = Task { @MainActor in
            await previous?.value
            guard self.requestID == request, self.ownerID == id else { return }
            await self.activateBody()
        }
        lastOperation = operation
        await operation.value
        try Task.checkCancellation()
        guard requestID == request, ownerID == id else { throw CancellationError() }
    }

    func deactivate(id: String) {
        guard ownerID == id else { return }
        ownerID = nil
        let request = UUID()
        requestID = request
        let previous = lastOperation
        lastOperation = Task { @MainActor in
            await previous?.value
            guard self.requestID == request, self.ownerID == nil else { return }
            await self.deactivateBody()
        }
    }

    func waitForPendingOperations() async { await lastOperation?.value }
}

private enum QueuePreviewAudioSessionWorker {
    private static let queue = DispatchQueue(label: "com.taption.encoder.preview-audio", qos: .userInitiated)

    static func activate() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                let session = AVAudioSession.sharedInstance()
                do {
                    // Output-only playback already supports AirPlay and Bluetooth A2DP.
                    // allowAirPlay is only valid with playAndRecord (SDK category contract).
                    try session.setCategory(.playback, mode: .moviePlayback, options: [])
                    if #available(iOS 27.0, *) {
                        session.activate(options: []) { activated, error in
                            logActivation(session, activated: activated, error: error, api: "asynchronous")
                            continuation.resume()
                        }
                    } else {
                        try session.setActive(true)
                        logActivation(session, activated: true, error: nil, api: "background")
                        continuation.resume()
                    }
                } catch {
                    logActivation(session, activated: false, error: error, api: "configuration")
                    continuation.resume()
                }
            }
        }
    }

    static func deactivate() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                let session = AVAudioSession.sharedInstance()
                if #available(iOS 27.0, *) {
                    session.deactivate(options: .notifyOthersOnDeactivation) { deactivated, error in
                        logDeactivation(deactivated: deactivated, error: error)
                        continuation.resume()
                    }
                } else {
                    do {
                        try session.setActive(false, options: .notifyOthersOnDeactivation)
                        logDeactivation(deactivated: true, error: nil)
                    } catch {
                        logDeactivation(deactivated: false, error: error)
                    }
                    continuation.resume()
                }
            }
        }
    }

    private static func logActivation(_ session: AVAudioSession, activated: Bool, error: Error?, api: String) {
        if !activated || error != nil {
            AppLogger.error("Queue preview audio session activation failed", category: .ui, metadata: [
                "error": error?.localizedDescription ?? "Session did not activate", "api": api
            ])
            return
        }
        AppLogger.info("Queue preview audio session activated", category: .ui, metadata: [
            "category": session.category.rawValue, "mode": session.mode.rawValue,
            "outputVolume": String(format: "%.2f", session.outputVolume),
            "api": api, "fallback": "false"
        ])
    }

    private static func logDeactivation(deactivated: Bool, error: Error?) {
        if !deactivated || error != nil {
            AppLogger.warning("Queue preview audio session deactivation failed", category: .ui, metadata: [
                "error": error?.localizedDescription ?? "Session did not deactivate"
            ])
        } else {
            AppLogger.info("Queue preview audio session deactivated", category: .ui)
        }
    }
}
