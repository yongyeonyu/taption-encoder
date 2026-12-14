import Foundation
import UniformTypeIdentifiers

@MainActor
extension HomeViewModel {
    func consumeInitialVideoFolderAccessRequest() -> Bool {
        guard case .idle = state, activePreview == nil, miniPlayerPreview == nil,
              folderPreviewContext == nil, fileCardSnapshots.isEmpty else { return false }
        guard !hasRequestedInitialFolderAccess, previewFolderBookmarks.authorizedFolders().isEmpty else { return false }
        hasRequestedInitialFolderAccess = true
        return true
    }

    /// The selected parent grant covers its descendants without importing them.
    func connectVideoFolder(_ folderURL: URL) -> String? {
        connectVideoFolders([folderURL])
    }

    var connectedVideoFolders: [URL] { previewFolderBookmarks.authorizedFolders() }

    /// A selection grants its descendants; it never grants unrelated device locations.
    func connectVideoFolders(_ folderURLs: [URL]) -> String? {
        guard !folderURLs.isEmpty else { return nil }
        guard folderURLs.allSatisfy(\.isFileURL) else { return "Choose folders containing your videos." }
        var seen: Set<URL> = []
        let folders = folderURLs.filter { seen.insert(MediaFileIdentity.canonicalURL($0)).inserted }
        let scoped = folders.filter { $0.startAccessingSecurityScopedResource() }
        defer { for folder in scoped { folder.stopAccessingSecurityScopedResource() } }
        do {
            for folder in folders {
                guard try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                    return String(localized: "Choose folders containing your videos. No new folder access was saved.")
                }
                _ = try videoFileURLs(in: folder)
            }
            guard previewFolderBookmarks.remember(folders) else {
                return String(localized: "Folder access could not be saved. Try selecting the folders again.")
            }
            return nil
        } catch {
            return String(localized: "A selected folder could not be read. No new folder access was saved. Select your video folders again.")
        }
    }

    /// Ask once per source flow, including when controls are initially hidden.
    /// Declining the request keeps playback and the manual information-menu action.
    func consumePreviewFolderAccessRequest(for previewID: String) -> Bool {
        guard let preview = activePreview, preview.id == previewID, preview.folderAccessURL != nil,
              let context = singleFilePreviewContext, context.sourceKind != .photos,
              context.initialURL == preview.sourceURL, context.needsFolderAccess,
              !context.hasRequestedFolderAccess else { return false }
        singleFilePreviewContext?.hasRequestedFolderAccess = true
        hasRequestedInitialFolderAccess = true
        return true
    }

    /// Retry a failed folder read using grants already held or explicitly saved.
    /// This never presents UI or obtains access to an unapproved directory.
    func restoreSingleFilePreviewNavigation(offset: Int) -> Bool {
        guard offset == -1 || offset == 1,
              let context = singleFilePreviewContext, context.needsFolderAccess,
              let currentURL = activePreview?.sourceURL, currentURL == context.initialURL else { return false }
        let folders = storedPreviewFolderAccess(for: currentURL)
        for folder in folders { securityScopedAccess.acquire(folder) }
        securityScopedAccess.acquire(currentURL.deletingLastPathComponent())
        do {
            let urls = try singleFilePreviewURLs(around: currentURL)
            singleFilePreviewContext?.fileURLs = urls
            singleFilePreviewContext?.needsFolderAccess = false
            activePreview?.playlist = singleFilePreviewContext?.playlist(for: currentURL)
            activePreview?.folderAccessURL = nil
            AppLogger.info("Preview folder navigation restored automatically", category: .fileImport,
                metadata: ["count": "\(urls.count)", "savedGrants": "\(folders.count)"])
            openAdjacentPreview(offset: offset)
            return true
        } catch {
            let failure = error as NSError
            AppLogger.warning("Preview folder navigation restore failed", category: .fileImport,
                metadata: ["domain": failure.domain, "code": "\(failure.code)", "savedGrants": "\(folders.count)"])
            return false
        }
    }

    func previewFolder(_ folderURL: URL, contains fileURL: URL) -> Bool {
        MediaFileIdentity.folder(folderURL, contains: fileURL)
    }

    func storedPreviewFolderAccess(for fileURL: URL) -> [URL] {
        previewFolderBookmarks.folders(containing: fileURL)
    }

    func rememberPreviewFolderAccess(_ folderURL: URL) {
        previewFolderBookmarks.remember(folderURL)
    }

    func singleFilePreviewURLs(around selectedURL: URL) throws -> [URL] {
        let selectedPath = selectedURL.standardizedFileURL.path
        var urls = try videoFileURLs(in: selectedURL.deletingLastPathComponent()).filter { url in
            guard let type = UTType(filenameExtension: url.pathExtension) else { return true }
            return !type.conforms(to: .audio) || type.conforms(to: .movie)
        }.map { url in
            url.standardizedFileURL.path == selectedPath ? selectedURL : url
        }
        if !urls.contains(selectedURL) { urls.append(selectedURL) }
        return urls.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// A Files URL can grant one document without granting its enclosing folder.
    /// Remember an explicitly connected folder without replacing playback.
    func authorizeSingleFilePreviewFolder(_ folderURL: URL, navigationOffset: Int) -> String? {
        guard let context = singleFilePreviewContext, context.needsFolderAccess,
              activePreview?.sourceURL == context.initialURL else { return nil }
        guard previewFolder(folderURL, contains: context.initialURL) else {
            return String(localized: "Choose the folder containing this video.")
        }
        securityScopedAccess.acquire(folderURL)
        do {
            let urls = try singleFilePreviewURLs(around: context.initialURL)
            singleFilePreviewContext?.fileURLs = urls
            singleFilePreviewContext?.needsFolderAccess = false
            activePreview?.playlist = singleFilePreviewContext?.playlist(for: context.initialURL)
            activePreview?.folderAccessURL = nil
            rememberPreviewFolderAccess(folderURL)
            if navigationOffset != 0 { openAdjacentPreview(offset: navigationOffset) }
            return nil
        } catch {
            return String(localized: "This folder could not be read. Select the video's folder again.")
        }
    }
}
