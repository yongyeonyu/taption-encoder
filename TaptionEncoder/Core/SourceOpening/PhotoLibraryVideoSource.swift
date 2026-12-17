import Foundation
import Photos

struct PhotoLibraryVideo: Identifiable, Equatable, Sendable {
    let id: String
    let fileName: String
    let duration: TimeInterval
    var allowsNetworkAccess = true
}

struct PhotoLibrarySelection: Sendable {
    let albumName: String
    let videos: [PhotoLibraryVideo]
    let selectedID: String
    /// Videos chosen together in the album browser, in album order. Fewer than two means a plain
    /// single choice: the video opens in the preview and others can be added from the player.
    var queuedIDs: [String] = []
}

protocol PhotoVideoLoading {
    func loadVideo(_ video: PhotoLibraryVideo, to destination: URL) async throws
}

enum PhotoLibraryVideoError: LocalizedError {
    case unavailable, changed
    var errorDescription: String? {
        switch self {
        case .unavailable: return String(localized: "This video is no longer available in Photos. Open Album and choose another video.")
        case .changed: return String(localized: "This video changed in Photos. Open Album again to refresh it.")
        }
    }
}

enum PhotoLibraryVideoResource {
    static func currentResource(for asset: PHAsset) -> PHAssetResource? {
        let resources = PHAssetResource.assetResources(for: asset)
        return resources.first { $0.type == .fullSizeVideo } ?? resources.first { $0.type == .video }
    }
}

/// Copies only videos that are opened, preserving the current full-size resource.
/// Duplicate requests share a writer, so rapid swipes cannot race on one file.
actor PhotoKitVideoLoader: PhotoVideoLoading {
    private var requests: [URL: (id: UUID, task: Task<Void, Error>)] = [:]

    func loadVideo(_ video: PhotoLibraryVideo, to destination: URL) async throws {
        try Task.checkCancellation()
        let request: (id: UUID, task: Task<Void, Error>)
        if let pending = requests[destination] { request = pending }
        else {
            if FileManager.default.isReadableFile(atPath: destination.path) { return }
            request = (UUID(), Task { try await Self.export(video, to: destination) })
            requests[destination] = request
            Task { [weak self] in
                _ = await request.task.result
                await self?.finishRequest(destination, id: request.id)
            }
        }
        try await PhotoVideoLoadWaiter.wait(for: request.task)
        try Task.checkCancellation()
    }

    private func finishRequest(_ url: URL, id: UUID) {
        if requests[url]?.id == id { requests[url] = nil }
    }

    private static func export(_ video: PhotoLibraryVideo, to destination: URL) async throws {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [video.id], options: nil).firstObject,
              let resource = PhotoLibraryVideoResource.currentResource(for: asset) else { throw PhotoLibraryVideoError.unavailable }
        guard resource.originalFilename == video.fileName else { throw PhotoLibraryVideoError.changed }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let bytes = PhotoImportStorage.reportedSize(of: resource) {
            try PhotoImportStorage.ensureSpace(forBytes: bytes, at: destination.deletingLastPathComponent())
        }
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = video.allowsNetworkAccess
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                PHAssetResourceManager.default().writeData(for: resource, toFile: destination, options: options) { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }
}

/// Temporary copies of Photos videos: free-space checks, partial-file cleanup and sweeping.
enum PhotoImportStorage {
    static let photoImportsFolderName = "TaptionPhotoImports"
    static let albumImportsFolderName = "TaptionAlbumImports"
    /// Headroom kept free beyond the video itself so an import cannot fill the device.
    static let headroomBytes: Int64 = 64 * 1024 * 1024

    static func importRoots(in temporaryDirectory: URL = FileManager.default.temporaryDirectory) -> [URL] {
        [photoImportsFolderName, albumImportsFolderName].map {
            temporaryDirectory.appendingPathComponent($0, isDirectory: true)
        }
    }

    /// PhotoKit has no public size property; read it only when the getter exists so KVC cannot raise.
    static func reportedSize(of resource: PHAssetResource) -> Int64? {
        guard resource.responds(to: Selector(("fileSize"))),
              let size = (resource.value(forKey: "fileSize") as? NSNumber)?.int64Value, size > 0 else { return nil }
        return size
    }

    static func availableCapacity(at url: URL) -> Int64? {
        let probe = FileSystemStorageChecker.existingAncestor(of: url)
        guard let values = try? probe.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey
        ]) else { return nil }
        return values.volumeAvailableCapacityForImportantUsage ?? values.volumeAvailableCapacity.map(Int64.init)
    }

    /// Unknown capacity is not treated as full; the write itself still fails cleanly.
    static func ensureSpace(forBytes bytes: Int64, at directory: URL,
                            available: (URL) -> Int64? = PhotoImportStorage.availableCapacity(at:)) throws {
        let (sum, overflow) = max(0, bytes).addingReportingOverflow(headroomBytes)
        let needed = overflow ? Int64.max : sum
        guard let free = available(directory), free < needed else { return }
        throw TaptionVideoCoreError.insufficientStorage(requiredBytes: needed, availableBytes: free)
    }

    /// Takes over a file the system already copied; copies only when a move is impossible.
    static func adopt(_ source: URL, to destination: URL, fileManager: FileManager = .default) throws {
        try? fileManager.removeItem(at: destination)
        do {
            try fileManager.moveItem(at: source, to: destination)
        } catch {
            do {
                let size = (try? source.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init) ?? 0
                try ensureSpace(forBytes: size, at: destination.deletingLastPathComponent())
                try fileManager.copyItem(at: source, to: destination)
            } catch {
                try? fileManager.removeItem(at: destination)
                throw error
            }
        }
    }

    /// Deletes every entry under the import folders that holds none of `keeping`.
    /// Call it only while no import is being written: an in-flight file is not in the set.
    @discardableResult
    static func sweepStaleImports(keeping: Set<URL>,
                                  temporaryDirectory: URL = FileManager.default.temporaryDirectory,
                                  fileManager: FileManager = .default) -> [URL] {
        let kept = keeping.filter(\.isFileURL).map(MediaFileIdentity.canonicalURL)
        var removed: [URL] = []
        for root in importRoots(in: temporaryDirectory) {
            if kept.contains(MediaFileIdentity.canonicalURL(root)) { continue }
            guard let children = try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { continue }
            for child in children {
                let entry = MediaFileIdentity.canonicalURL(child)
                let inUse = kept.contains { $0 == entry || MediaFileIdentity.folder(entry, contains: $0) }
                if !inUse, (try? fileManager.removeItem(at: child)) != nil { removed.append(child) }
            }
        }
        return removed
    }
}

/// Cancelling a view's wait does not cancel a shared resource writer or resurrect the view.
final class PhotoVideoLoadWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Void, Error>?
    private var continuation: CheckedContinuation<Void, Error>?

    static func wait(for task: Task<Void, Error>) async throws {
        let waiter = PhotoVideoLoadWaiter()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                waiter.install(continuation)
                Task { waiter.finish(await task.result) }
            }
        } onCancel: { waiter.finish(.failure(CancellationError())) }
    }
    private func install(_ value: CheckedContinuation<Void, Error>) {
        lock.lock()
        if let result { lock.unlock(); value.resume(with: result) }
        else { continuation = value; lock.unlock() }
    }
    private func finish(_ value: Result<Void, Error>) {
        lock.lock()
        guard result == nil else { lock.unlock(); return }
        result = value
        let pending = continuation; continuation = nil
        lock.unlock()
        pending?.resume(with: value)
    }
}
