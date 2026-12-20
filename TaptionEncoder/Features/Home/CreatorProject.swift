import Foundation
import CryptoKit
import Photos
import SwiftUI
import UniformTypeIdentifiers

struct CreatorProject: Decodable, Identifiable, Sendable {
    struct Asset: Decodable, Sendable, Equatable {
        enum Kind: String, Decodable, Sendable { case video, photo }
        enum Role: String, Decodable, Sendable { case original, processed, primary }
        let localIdentifier: String
        let kind: Kind
        let capturedAt: Double
        let duration: Double
        let role: Role
    }
    let version: Int
    let id: UUID
    let name: String
    let updatedAt: Double
    let assets: [Asset]

    private var videoGroups: [[String]] {
        var seen = Set<String>()
        let unique = assets.filter { $0.kind == .video && seen.insert($0.localIdentifier).inserted }
        return Dictionary(grouping: unique, by: { ($0.capturedAt * 1000).rounded() }).sorted { $0.key < $1.key }.flatMap { _, group -> [[String]] in
            if group.count == 2, let processed = group.first(where: { $0.role == .processed }),
               let original = group.first(where: { $0.role == .original }) {
                return [[processed.localIdentifier, original.localIdentifier]]
            }
            return group.map { [$0.localIdentifier] }
        }
    }

    var videoIDs: [String] { videoGroups.compactMap(\.first) }
    func preferredVideos(_ available: [String: PhotoLibraryVideo]) -> [PhotoLibraryVideo] {
        videoGroups.compactMap { group in group.lazy.compactMap { available[$0] }.first }
    }

    static let fileType = UTType(importedAs: "com.bokki.creator.project", conformingTo: .json)
    static let folderName = "BOKKI Creator"
    static let bookmarkKey = "BokkiCreatorFolder.v1"

    static func isFile(_ url: URL) -> Bool {
        url.isFileURL && !url.hasDirectoryPath && url.pathExtension.lowercased() == "bokkicreator"
    }

    struct Clip: Sendable {
        let project: UUID
        let digest: Data

        init?(_ url: URL) {
            let parts = url.pathComponents
            guard parts.count == 3, let id = UUID(uuidString: parts[1]),
                  parts[2].utf8.count == 64,
                  parts[2].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  url.absoluteString == "bokkiencoder://clip/\(parts[1])/\(parts[2])" else { return nil }
            project = id
            digest = Data(stride(from: 0, to: 64, by: 2).compactMap {
                UInt8(parts[2].dropFirst($0).prefix(2), radix: 16)
            })
        }
    }

    static func linkID(_ url: URL) -> UUID? {
        if let clip = Clip(url) { return clip.project }
        guard url.scheme?.lowercased() == "bokkiencoder", url.host?.lowercased() == "creator",
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
              url.pathComponents.count == 2, let id = UUID(uuidString: url.lastPathComponent),
              url.path == "/" + url.lastPathComponent else { return nil }
        return id
    }

    static func accepts(_ url: URL) -> Bool { isFile(url) || linkID(url) != nil }

    enum Issue: Error { case invalid, reconnect, missing, denied }

    static func decode(_ data: Data, expected: UUID? = nil) throws -> Self {
        let timestampLimit: Double = 253_402_300_800
        guard data.count <= 16_777_216, let project = try? JSONDecoder().decode(Self.self, from: data),
              project.version == 1, expected == nil || expected == project.id,
              abs(project.updatedAt) < timestampLimit,
              !project.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              project.name.count <= 100, project.assets.count <= 50_000 else { throw Issue.invalid }
        var references: [String: Asset] = [:]
        for asset in project.assets {
            let id = asset.localIdentifier
            guard !id.isEmpty, id.utf8.count <= 512, !id.hasPrefix("bokki-"), !id.contains(":"),
                  !id.contains(where: { $0.isWhitespace }), id.rangeOfCharacter(from: .controlCharacters) == nil,
                  abs(asset.capturedAt) < timestampLimit, (0..<864_000).contains(asset.duration) else {
                throw Issue.invalid
            }
            if let existing = references[id], existing != asset { throw Issue.invalid }
            references[id] = asset
        }
        return project
    }

    private static func read(_ file: URL, expected: UUID?) throws -> Self {
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isUbiquitousItemKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true, info.isUbiquitousItem != true,
              let bytes = info.fileSize, bytes <= 16_777_216 else { throw Issue.invalid }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        return try decode(handle.read(upToCount: 16_777_217) ?? Data(), expected: expected)
    }

    struct ListResult: Sendable {
        let projects: [CreatorProject]
        let skipped: Int
    }

    static func load(_ source: URL, requested: UUID? = nil, defaults: UserDefaults = .standard,
                     reconnecting clipRequest: Clip? = nil) throws -> ListResult {
        let clip = Clip(source) ?? clipRequest
        let target = clip?.project ?? requested ?? linkID(source)
        guard source.isFileURL || linkID(source) != nil else { throw Issue.invalid }
        var stale = false
        var url: URL
        if !source.isFileURL {
            guard target != nil, let data = defaults.data(forKey: bookmarkKey),
                  let saved = try? URL(resolvingBookmarkData: data, options: [.withoutUI], relativeTo: nil,
                                       bookmarkDataIsStale: &stale), !stale else { throw Issue.reconnect }
            url = saved
        } else { url = source }
        let root = url
        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        if isFile(url) {
            guard clip == nil else { throw Issue.invalid }
            return try ListResult(projects: [read(url, expected: target)], skipped: 0)
        }
        if url.lastPathComponent != folderName { url = url.appendingPathComponent(folderName, isDirectory: true) }
        guard url.isFileURL, url.lastPathComponent == folderName,
              let info = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isUbiquitousItemKey]),
              info.isDirectory == true, info.isSymbolicLink != true, info.isUbiquitousItem != true,
              let files = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil,
                                                                       options: [.skipsHiddenFiles]) else { throw Issue.reconnect }
        var projects: [UUID: CreatorProject] = [:]
        var skipped = 0
        var total = 0
        for file in files.filter(isFile).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            try Task.checkCancellation()
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { skipped += 1; continue }
            if let target, target != id { continue }
            guard total < 100_000, let project = try? read(file, expected: id) else { skipped += 1; continue }
            total += project.assets.count
            if let prior = projects[id], prior.updatedAt >= project.updatedAt { continue }
            projects[id] = project
        }
        if target != nil && projects.isEmpty { throw Issue.missing }
        // Match before querying Photos. Never substitute another take or the paired rendition.
        if let clip {
            guard let item = projects[clip.project] else { throw Issue.missing }
            let prefix = item.id.uuidString.lowercased() + "|"
            guard let asset = item.assets.first(where: {
                $0.kind == .video && SHA256.hash(data: Data((prefix + $0.localIdentifier).utf8))
                    .elementsEqual(clip.digest)
            }) else { throw Issue.missing }
            projects[item.id] = Self(version: item.version, id: item.id, name: item.name,
                                     updatedAt: item.updatedAt, assets: [asset])
        }
        // A failed link must not replace a working connection with a different folder.
        if source.isFileURL {
            let bookmark = try root.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
            defaults.set(bookmark, forKey: bookmarkKey)
        }
        return ListResult(projects: projects.values.sorted { $0.updatedAt > $1.updatedAt }, skipped: skipped)
    }

    func resolveVideos() async throws -> [PhotoLibraryVideo] {
        let ids = videoGroups.flatMap { $0 }
        guard !ids.isEmpty else { return [] }
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else { throw Issue.denied }
        var videos: [String: PhotoLibraryVideo] = [:]
        for start in stride(from: 0, to: ids.count, by: 250) {
            try Task.checkCancellation()
            let batch = Array(ids[start..<min(start + 250, ids.count)])
            let results = PHAsset.fetchAssets(withLocalIdentifiers: batch, options: nil)
            for index in 0..<results.count {
                let asset = results.object(at: index)
                guard asset.mediaType == .video, let resource = PhotoLibraryVideoResource.currentResource(for: asset) else { continue }
                videos[asset.localIdentifier] = PhotoLibraryVideo(id: asset.localIdentifier,
                    fileName: resource.originalFilename, duration: asset.duration, allowsNetworkAccess: false)
            }
        }
        return preferredVideos(videos)
    }
}

struct CreatorRequest: Identifiable {
    let id = UUID()
    let source: URL
    var mixedSelection = false
}

struct CreatorProjectSheet: View {
    let request: CreatorRequest
    @ObservedObject var model: HomeViewModel
    let select: (PhotoLibrarySelection) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var connection: CreatorRequest?
    @State private var chooseFolder = false
    @State private var listing: CreatorProject.ListResult?
    @State private var project: CreatorProject?
    @State private var videos: [PhotoLibraryVideo]?
    @State private var selected: Set<String> = []
    @State private var missing = 0
    @State private var message: String?

    private var hasWork: Bool {
        !model.canAcceptExternalVideo || model.currentReview != nil || model.folderBatch != nil
            || !model.lastBatchFileCards.isEmpty || model.activePreview != nil || model.miniPlayerPreview != nil
    }

    var body: some View {
        NavigationStack {
            List {
                if hasWork {
                    Text("Finish or clear the current queue before opening a Creator project.")
                } else if request.mixedSelection {
                    Text("Choose one BOKKI Creator project at a time, separately from videos.")
                } else if let message {
                    Text(message)
                    if !CreatorProject.isFile(request.source) {
                        Button("Connect BOKKI Creator folder") { chooseFolder = true }
                    }
                } else if let project, let videos {
                    Section {
                        if missing > 0 { Text("Unavailable videos: \(missing). Check Photos access and local downloads.") }
                        if project.videoIDs.isEmpty { Text("This project has no videos.") }
                        if !videos.isEmpty {
                            Button(selected.count == videos.count ? String(localized: "Deselect All") : String(localized: "Select All")) {
                                selected = selected.count == videos.count ? [] : Set(videos.map(\.id))
                            }
                        }
                        ForEach(videos) { video in
                            Button {
                                if !selected.insert(video.id).inserted { selected.remove(video.id) }
                            } label: {
                                Label(video.fileName, systemImage: selected.contains(video.id) ? "checkmark.circle.fill" : "circle")
                            }
                        }
                    } header: { Text(project.name) } footer: {
                        Text("Only selected local videos are prepared for encoding. The project stays unchanged.")
                    }
                } else if project == nil, let listing {
                    if listing.skipped > 0 { Text("Unreadable projects: \(listing.skipped)") }
                    if listing.projects.isEmpty { Text("No projects found in BOKKI Creator.") }
                    ForEach(listing.projects) { item in
                        Button { project = item } label: {
                            Label(item.name, systemImage: "film.stack")
                        }
                    }
                } else {
                    ProgressView()
                }
            }
            .navigationTitle("BOKKI Creator")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                if let project, let videos, !selected.isEmpty, !hasWork {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Open") {
                            let chosen = videos.filter { selected.contains($0.id) }
                            guard let first = chosen.first, !hasWork else { return }
                            select(PhotoLibrarySelection(albumName: project.name, videos: chosen,
                                selectedID: first.id, queuedIDs: chosen.map(\.id)))
                            dismiss()
                        }
                    }
                }
            }
            .sheet(isPresented: $chooseFolder) {
                VideoDocumentPicker(contentTypes: [.folder], allowsMultipleSelection: false,
                    directoryURL: nil, accessibilityIdentifier: "picker.creator.folder",
                    onPick: { urls in
                        chooseFolder = false
                        if let url = urls.first { connection = CreatorRequest(source: url) }
                    }, onCancel: { chooseFolder = false })
                    .ignoresSafeArea()
            }
            .task(id: connection?.id) {
                guard !request.mixedSelection, !hasWork else { return }
                message = nil
                let url = connection?.source ?? request.source
                let target = CreatorProject.linkID(request.source)
                let clip = CreatorProject.Clip(request.source)
                do {
                    let list = try await Task.detached(priority: .userInitiated) {
                        try CreatorProject.load(url, requested: target, reconnecting: clip)
                    }.value
                    guard !Task.isCancelled else { return }
                    listing = list
                    if clip != nil { project = list.projects.first }
                } catch CreatorProject.Issue.missing {
                    message = String(localized: "This project is missing or unreadable. Check the BOKKI Creator folder.")
                } catch {
                    message = CreatorProject.isFile(url)
                        ? String(localized: "Cannot read this local BOKKI Creator project. Check the file and version.")
                        : String(localized: "In Files, choose On My iPhone or iPad → BOKKI CAM → BOKKI Creator, or open a .bokkicreator file.")
                }
            }
            .task(id: project?.id) {
                guard let project, !hasWork else { return }
                do {
                    let available = try await project.resolveVideos()
                    guard !Task.isCancelled else { return }
                    if CreatorProject.Clip(request.source) != nil, let video = available.first {
                        selected = [video.id]
                    }
                    missing = project.videoIDs.count - available.count
                    videos = available
                }
                catch is CancellationError { return }
                catch { message = String(localized: "Allow access to the project videos in Settings → Photos.") }
            }
        }
    }
}
