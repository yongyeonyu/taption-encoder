import Foundation

@MainActor
extension HomeViewModel {
    func folderContents(in folderURL: URL) throws -> FolderContentsScanResult {
        let result = try FolderContentsScanner.scan(folderURL: folderURL)
        AppLogger.info(
            "Folder contents scanned",
            category: .folderImport,
            metadata: [
                "folder": folderURL.lastPathComponent,
                "videoCount": "\(result.videoURLs.count)",
                "folderCount": "\(result.folderURLs.count)",
                "skippedNonVideoFileCount": "\(result.skippedNonVideoFileCount)"
            ]
        )
        return result
    }

    func videoFileURLs(in folderURL: URL) throws -> [URL] {
        try folderContents(in: folderURL).videoURLs
    }

    func refreshImportBrowser() {
        guard let mode = importBrowserMode else {
            clearImportBrowserState(stoppingAccess: false)
            return
        }

        guard let rootURL = importBrowserRootURL?.standardizedFileURL,
              var currentURL = importBrowserCurrentURL?.standardizedFileURL else {
            let roots = importBrowserRootFolders()
            importBrowserFolders = roots
            importBrowserFiles = []
            importBrowserContext = HomeImportBrowserContext(
                id: "locations-\(mode.rawValue)-\(roots.count)",
                mode: mode,
                rootFolderName: nil,
                currentFolderName: nil,
                pathText: mode.emptyTitle,
                folderCount: roots.count,
                fileCount: 0,
                selectedFileCount: 0,
                canGoBack: false,
                canGoUp: false
            )
            return
        }

        if !importBrowserURL(currentURL, isInsideRoot: rootURL) {
            currentURL = rootURL
            importBrowserCurrentURL = rootURL
            importBrowserHistory = []
        }

        do {
            let contents = try folderContents(in: currentURL)
            let folders = contents.folderURLs
            let files = contents.videoURLs
            importBrowserSelectedFileURLs = importBrowserSelectedFileURLs.filter { selectedURL in
                importBrowserURL(selectedURL, isInsideRoot: rootURL)
                    && FileManager.default.fileExists(atPath: selectedURL.path)
            }
            let selectedPaths = Set(importBrowserSelectedFileURLs.map { $0.standardizedFileURL.path })

            importBrowserFolders = folders.map { folderURL in
                HomeImportBrowserFolderSnapshot(
                    id: folderURL.standardizedFileURL.path,
                    folderName: folderURL.lastPathComponent,
                    detailText: String(localized: "Folder")
                )
            }
            importBrowserFiles = files.map { fileURL in
                let standardizedURL = fileURL.standardizedFileURL
                return HomeImportBrowserFileSnapshot(
                    id: standardizedURL.path,
                    fileName: fileURL.lastPathComponent,
                    detailText: fileSizeText(fileSizeInBytes(at: fileURL)),
                    thumbnailSourceURL: fileURL,
                    isSelected: selectedPaths.contains(standardizedURL.path)
                )
            }
            let rootDisplayName = importBrowserRootDisplayName ?? rootURL.lastPathComponent
            importBrowserContext = HomeImportBrowserContext(
                id: "\(mode.rawValue)-\(currentURL.path)-\(importBrowserSelectedFileURLs.count)",
                mode: mode,
                rootFolderName: rootDisplayName,
                currentFolderName: currentURL.lastPathComponent,
                pathText: relativeImportBrowserPath(
                    root: rootURL,
                    current: currentURL,
                    rootDisplayName: rootDisplayName
                ),
                folderCount: folders.count,
                fileCount: files.count,
                selectedFileCount: importBrowserSelectedFileURLs.count,
                canGoBack: true,
                canGoUp: true
            )
        } catch {
            AppLogger.error(
                "Import browser refresh failed",
                category: .fileImport,
                metadata: [
                    "mode": mode.rawValue,
                    "folder": currentURL.lastPathComponent,
                    "error": error.localizedDescription
                ]
            )
            importBrowserFolders = []
            importBrowserFiles = []
            let rootDisplayName = importBrowserRootDisplayName ?? rootURL.lastPathComponent
            importBrowserContext = HomeImportBrowserContext(
                id: "\(mode.rawValue)-\(currentURL.path)-error",
                mode: mode,
                rootFolderName: rootDisplayName,
                currentFolderName: currentURL.lastPathComponent,
                pathText: relativeImportBrowserPath(
                    root: rootURL,
                    current: currentURL,
                    rootDisplayName: rootDisplayName
                ),
                folderCount: 0,
                fileCount: 0,
                selectedFileCount: importBrowserSelectedFileURLs.count,
                canGoBack: true,
                canGoUp: true
            )
        }
    }

    private func importBrowserRootFolders() -> [HomeImportBrowserFolderSnapshot] {
        let fileManager = FileManager.default
        guard let documentsURL = fileManager.urls(
            for: .documentDirectory,
            in: .userDomainMask
        ).first else {
            return []
        }

        try? fileManager.createDirectory(at: documentsURL, withIntermediateDirectories: true)

        var roots: [HomeImportBrowserFolderSnapshot] = [
            HomeImportBrowserFolderSnapshot(
                id: documentsURL.standardizedFileURL.path,
                folderName: "BOKKI Encoder Files",
                detailText: String(localized: "On My iPhone")
            )
        ]

        if let samplesURL = try? TaptionTestVideoSeeder.documentsSampleFolderURL(),
           fileManager.fileExists(atPath: samplesURL.path) {
            roots.append(HomeImportBrowserFolderSnapshot(
                id: samplesURL.standardizedFileURL.path,
                folderName: "Samples",
                detailText: "BOKKI Encoder Files"
            ))
        }

        return roots
    }

    func clearImportBrowserState(stoppingAccess: Bool) {
        importBrowserMode = nil
        importBrowserRootURL = nil
        importBrowserRootDisplayName = nil
        importBrowserCurrentURL = nil
        importBrowserHistory = []
        importBrowserSelectedFileURLs = []
        importBrowserContext = nil
        importBrowserFolders = []
        importBrowserFiles = []
        if stoppingAccess {
            stopSecurityScopedAccess()
        }
    }

    func selectAllImportBrowserFilesIfNeeded(in folderURL: URL) {
        guard importBrowserMode == .folder else {
            return
        }

        let selectedURLs = (try? videoFileURLs(in: folderURL)) ?? []
        importBrowserSelectedFileURLs = Set(selectedURLs.map { $0.standardizedFileURL })
    }

    func importBrowserNavigationScope(
        for url: URL,
        authorizedRootURL: URL? = nil
    ) -> (rootURL: URL, displayName: String) {
        let standardizedURL = url.standardizedFileURL
        if let authorizedRootURL = authorizedRootURL?.standardizedFileURL,
           importBrowserURL(standardizedURL, isInsideRoot: authorizedRootURL) {
            return (
                authorizedRootURL,
                importBrowserDisplayName(for: authorizedRootURL, fallback: "Files")
            )
        }

        guard let documentsURL = FileManager.default.urls(
            for: .documentDirectory,
            in: .userDomainMask
        ).first?.standardizedFileURL,
              importBrowserURL(standardizedURL, isInsideRoot: documentsURL) else {
            return (standardizedURL, standardizedURL.lastPathComponent)
        }

        return (documentsURL, "BOKKI Encoder Files")
    }

    func importBrowserDisplayName(for url: URL, fallback: String) -> String {
        let name = url.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? fallback : name
    }

    private func relativeImportBrowserPath(
        root: URL,
        current: URL,
        rootDisplayName: String
    ) -> String {
        let rootPath = root.standardizedFileURL.path
        let currentPath = current.standardizedFileURL.path
        guard currentPath != rootPath,
              currentPath.hasPrefix(rootPath + "/") else {
            return rootDisplayName
        }

        let suffix = currentPath
            .dropFirst(rootPath.count + 1)
            .split(separator: "/")
            .joined(separator: "/")
        guard !suffix.isEmpty else {
            return rootDisplayName
        }
        return "\(rootDisplayName)/\(suffix)"
    }

    func importBrowserURL(_ url: URL, isInsideRoot rootURL: URL) -> Bool {
        let path = url.standardizedFileURL.path
        let rootPath = rootURL.standardizedFileURL.path
        return path == rootPath || path.hasPrefix(rootPath + "/")
    }
}
