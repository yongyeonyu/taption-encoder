import Foundation
import SwiftUI
import XCTest
@testable import Taption_Encoder

/// Preview, import and save review: libVLC player construction and encoded outputs left behind.
final class PreviewAndSavingReviewTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("BOKKI-PreviewSave-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func state(_ output: URL) -> TaptionPendingSaveState {
        TaptionPendingSaveState(planID: UUID(), temporaryOutputURL: output,
                                saveDestination: .temporaryOnly, requiresRewardedAd: false)
    }

    private func backdate(_ url: URL, to date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    // MARK: Encoded outputs no manifest entry points at

    func testPendingStoreRemovesOutputsLeftByAnEarlierLaunch() async throws {
        let root = try temporaryDirectory(), launch = Date(), earlier = launch.addingTimeInterval(-3600)
        let pendingURL = root.appendingPathComponent("pending.mp4")
        let leftOver = root.appendingPathComponent("killed-mid-encode.mp4")
        let running = root.appendingPathComponent("encoding-now.mp4")
        let folder = root.appendingPathComponent("folder", isDirectory: true)
        for url in [pendingURL, leftOver, running] { try Data(url.lastPathComponent.utf8).write(to: url) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let manifest = root.appendingPathComponent("manifest.json")
        let store = FilePendingSaveStore(fileURL: manifest, recoveryDirectoryURL: root,
                                         orphanedOutputCutoff: launch)
        let pending = state(pendingURL)
        try await store.savePendingState(pending)
        for url in [pendingURL, leftOver, folder, manifest] { try backdate(url, to: earlier) }

        let loaded = try await store.loadPendingStates()

        XCTAssertEqual(loaded.map(\.id), [pending.id])
        XCTAssertFalse(exists(leftOver), "An output from an earlier launch with no manifest entry is unreachable")
        XCTAssertTrue(exists(pendingURL), "A pending save keeps its output")
        XCTAssertTrue(exists(running), "A file written by this launch may belong to a running encode")
        XCTAssertTrue(exists(folder))
        XCTAssertTrue(exists(manifest))
    }

    func testPendingStoreKeepsOutputsMatchedByNameFromAnEarlierContainer() async throws {
        let root = try temporaryDirectory(), launch = Date()
        let recovered = root.appendingPathComponent("pending.mp4")
        try Data("encoded".utf8).write(to: recovered)
        try backdate(recovered, to: launch.addingTimeInterval(-3600))
        let store = FilePendingSaveStore(fileURL: root.appendingPathComponent("manifest.json"),
                                         recoveryDirectoryURL: root, orphanedOutputCutoff: launch)
        let pending = state(root.appendingPathComponent("old-container/pending.mp4"))
        try await store.savePendingState(pending)

        let loaded = try await store.loadPendingStates()

        XCTAssertEqual(loaded.first?.temporaryOutputURL, recovered)
        XCTAssertTrue(exists(recovered))
    }

    func testPendingStoreRemovesNothingWhenTheManifestCannotBeRead() async throws {
        let root = try temporaryDirectory(), launch = Date()
        let output = root.appendingPathComponent("pending.mp4"), manifest = root.appendingPathComponent("manifest.json")
        try Data("encoded".utf8).write(to: output)
        try Data("not json".utf8).write(to: manifest)
        try backdate(output, to: launch.addingTimeInterval(-3600))
        let store = FilePendingSaveStore(fileURL: manifest, recoveryDirectoryURL: root, orphanedOutputCutoff: launch)

        do { _ = try await store.loadPendingStates(); XCTFail("A corrupt manifest was read") } catch {}

        XCTAssertTrue(exists(output), "Without a readable manifest no output is known to be unreferenced")
    }

    func testProcessLaunchDateIsBeforeNow() throws {
        let launch = try XCTUnwrap(ProcessLaunchDate.current)
        XCTAssertLessThanOrEqual(launch, Date())
        XCTAssertGreaterThan(launch, Date().addingTimeInterval(-30 * 24 * 3600))
    }

    // MARK: libVLC player construction

    /// HomeView rebuilds the preview overlay on every update it makes. Building the view must not build a
    /// libVLC instance and player only for SwiftUI to throw it away.
    @MainActor
    func testRebuildingThePreviewOverlayDoesNotBuildVLCPlayers() {
        let info = LoadedVideoInfo(
            fileName: "clip.mkv", inputSummary: "H.264", resolution: "1920x1080", frameRate: "30",
            duration: "0:10", audio: "AAC", fileSize: "1 MB", inputSupportTitle: "", inputSupportDetail: "",
            isInputSupportedNow: true, codecPathTitle: "", codecPathDetail: "", outputSummary: "",
            outputName: "", isRouteEncodable: true
        )
        let preview = QueueVideoPreview(id: "clip", displayName: "clip.mkv",
                                        sourceURL: URL(fileURLWithPath: "/nonexistent/clip.mkv"),
                                        videoInfo: info, displaySize: nil)
        XCTAssertEqual(QueuePreviewPlaybackRoutePlanner.route(for: preview), .vlc)
        let clock = ContinuousClock()
        let referencePlayers = 3, rebuilds = 20
        let playerCost = clock.measure {
            for _ in 0..<referencePlayers { _ = QueuePreviewPlayerFactory.makePreviewPlayer() }
        }
        // The fastest of three runs: a busy Mac slows a run down, it never makes one faster than the code.
        let rebuildCost = (0..<3).map { _ in
            clock.measure {
                for _ in 0..<rebuilds {
                    _ = QueueVideoPreviewView(preview: preview, adUnitID: "", isAddedToList: false, canAddToList: true,
                                              onAddToList: {}, onClose: {}, onMinimize: { _ in },
                                              onPictureInPictureActiveChanged: { _ in },
                                              onPrevious: {}, onNext: {}).body
                    _ = QueueMiniPlayerView(preview: preview, onClose: {}, onExpand: { _ in }).body
                }
            }
        }.min() ?? .zero
        print("PERF libVLC player x\(referencePlayers): \(playerCost); full+mini overlay rebuild x\(rebuilds): \(rebuildCost)")
        // The old code built 2 players per rebuild (40 here, about 13 times the reference). Allowing the cost
        // of 6 keeps a wide margin over that while a warm libVLC and a busy Mac cannot flip the result.
        XCTAssertLessThan(rebuildCost, playerCost * 6,
                          "Rebuilding the overlay \(rebuilds) times cost as much as building libVLC players")
    }
}
