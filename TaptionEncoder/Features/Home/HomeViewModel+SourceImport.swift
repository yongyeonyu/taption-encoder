import Foundation
import Photos
import UniformTypeIdentifiers

@MainActor
extension HomeViewModel {
    func handleFolderPickerSelection(urls: [URL]) {
        let selectedURLs = urls.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        guard !selectedURLs.isEmpty else {
            return
        }

        let folderURLs = selectedURLs.filter(selectedURLIsDirectory)
        let fileURLs = supportedVideoFileURLs(from: selectedURLs)
        let skippedFileCount = selectedURLs.count - folderURLs.count - fileURLs.count
        if skippedFileCount > 0 {
            AppLogger.info(
                "Unsupported files skipped from picker selection",
                category: .fileImport,
                metadata: ["count": "\(skippedFileCount)"]
            )
        }
        if !fileURLs.isEmpty {
            if fileURLs.count == 1 {
                startFilesFlow(url: fileURLs[0])
            } else {
                startFilesFlow(urls: fileURLs)
            }
            return
        }

        guard let folderURL = folderURLs.first else {
            AppLogger.warning(
                "Picker selection ignored because it contains no supported videos or folders",
                category: .fileImport
            )
            return
        }
        startFolderFlow(url: folderURL)
    }

    func openFilesPreviewBrowser(urls: [URL]) {
        openFilesPreviewBrowser(urls: urls, securityScopedRootURL: nil)
    }

    func openFilesPreviewBrowser(urls: [URL], securityScopedRootURL: URL?) {
        AppLogger.info(
            "Files preview browser requested",
            category: .fileImport,
            metadata: [
                "count": "\(urls.count)",
                "names": urls.map(\.lastPathComponent).joined(separator: "|")
            ]
        )
        guard canStartNewSourceFlow() else {
            return
        }
        guard state.canSelectSource else {
            AppLogger.warning(
                "Files preview browser ignored because source selection is disabled",
                category: .fileImport,
                metadata: ["state": "\(state)"]
            )
            return
        }

        let selectedURLs = supportedVideoFileURLs(from: urls)
        guard !selectedURLs.isEmpty else {
            AppLogger.warning("Files preview browser ignored because no files were selected", category: .fileImport)
            return
        }

        let title = filesPreviewBrowserTitle(for: selectedURLs)
        dismissPreview()
        activeTask?.cancel()
        selectionInspectionTask?.cancel()
        previewInspectionTask?.cancel()
        currentReview = nil
        standaloneSelectedQueueIDs.removeAll()
        resetMultiFileEncodingDecision()
        lastBatchFileCards = []
        folderPreviewContext = nil
        folderBatch = FolderEncodingBatch(
            folderName: title,
            sourceKind: .files,
            fileURLs: selectedURLs
        )
        let scopedURLs = ([securityScopedRootURL].compactMap { $0 } + selectedURLs)
        beginSecurityScopedAccessIfNeeded(for: scopedURLs)
        folderPreviewContext = FolderPreviewContext(
            id: "selected-files-\(UUID().uuidString)",
            folderName: title,
            fileCount: selectedURLs.count
        )
        state = .idle
    }

    func openFolderSelectionPreviewBrowser(
        folderURL: URL,
        fileURLs: [URL],
        securityScopedRootURL: URL?
    ) {
        AppLogger.info(
            "Folder selection preview browser requested",
            category: .folderImport,
            metadata: [
                "folder": folderURL.lastPathComponent,
                "count": "\(fileURLs.count)",
                "names": fileURLs.map(\.lastPathComponent).joined(separator: "|")
            ]
        )
        guard canStartNewSourceFlow() else {
            return
        }
        guard state.canSelectSource else {
            AppLogger.warning(
                "Folder selection preview browser ignored because source selection is disabled",
                category: .folderImport,
                metadata: ["state": "\(state)"]
            )
            return
        }

        let selectedURLs = fileURLs.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        guard !selectedURLs.isEmpty else {
            AppLogger.warning("Folder selection preview browser ignored because no files were selected", category: .folderImport)
            return
        }

        dismissPreview()
        activeTask?.cancel()
        selectionInspectionTask?.cancel()
        previewInspectionTask?.cancel()
        currentReview = nil
        standaloneSelectedQueueIDs.removeAll()
        resetMultiFileEncodingDecision()
        lastBatchFileCards = []
        folderPreviewContext = nil
        folderBatch = FolderEncodingBatch(
            folderURL: folderURL,
            folderName: folderURL.lastPathComponent,
            sourceKind: .folder,
            fileURLs: selectedURLs
        )
        let scopedURLs = ([securityScopedRootURL].compactMap { $0 } + [folderURL] + selectedURLs)
        beginSecurityScopedAccessIfNeeded(for: scopedURLs)
        folderPreviewContext = FolderPreviewContext(
            id: "\(folderURL.standardizedFileURL.absoluteString)-selected-\(UUID().uuidString)",
            folderName: folderURL.lastPathComponent,
            fileCount: selectedURLs.count
        )
        state = .idle
    }

    /// `presentsPlayer`: true when another app handed the video over to be played (Files "Open in",
    /// Share). Adding a file with the File button passes false: it only joins the list.
    func openExternalPlayerFile(url: URL, presentsPlayer: Bool = false) {
        AppLogger.info(
            "External player file routed into queue flow",
            category: .fileImport,
            metadata: ["name": url.lastPathComponent, "presentsPlayer": "\(presentsPlayer)"]
        )
        startFilesFlow(
            url: url,
            autoStartAfterPrepare: false,
            autoOpenPreviewAfterPrepare: true,
            presentsPreviewAfterPrepare: presentsPlayer
        )
    }

    #if DEBUG
    func openDebugFileAndStartEncoding(url: URL) {
        AppLogger.info(
            "Debug file routed into auto-start encoding flow",
            category: .fileImport,
            metadata: ["name": url.lastPathComponent]
        )
        startFilesFlow(url: url, autoStartAfterPrepare: true)
    }

    func openDebugFileAndAutoOpenPreview(url: URL) {
        AppLogger.info(
            "Debug file routed into auto-preview flow",
            category: .fileImport,
            metadata: ["name": url.lastPathComponent]
        )
        startFilesFlow(url: url, autoStartAfterPrepare: false, autoOpenPreviewAfterPrepare: true)
    }
    #endif

    func startFilesFlow(url: URL) {
        startFilesFlow(url: url, autoStartAfterPrepare: false)
    }

    func startFilesFlow(
        url: URL,
        autoStartAfterPrepare: Bool,
        autoOpenPreviewAfterPrepare: Bool = false,
        presentsPreviewAfterPrepare: Bool? = nil,
        securityScopedRootURL: URL? = nil,
        knownPreviewURLs: [URL]? = nil
    ) {
        AppLogger.info(
            "Single file flow started",
            category: .fileImport,
            metadata: [
                "name": url.lastPathComponent,
                "autoStart": "\(autoStartAfterPrepare)",
                "autoOpenPreview": "\(autoOpenPreviewAfterPrepare)"
            ]
        )
        guard state.canSelectSource, canStartNewSourceFlow() else {
            return
        }
        dismissPreview()
        selectionInspectionTask?.cancel()
        folderBatch = nil
        folderPreviewContext = nil
        currentReview = nil
        standaloneSelectedQueueIDs.removeAll()
        resetMultiFileEncodingDecision()
        lastBatchFileCards = []
        let source = HomeSelectedSource(
            kind: .files,
            displayName: url.lastPathComponent,
            url: url
        )
        let authorizedFolders = [securityScopedRootURL].compactMap { $0 } + storedPreviewFolderAccess(for: url)
        beginSecurityScopedAccessIfNeeded(for: authorizedFolders + [url, url.deletingLastPathComponent()])
        prepareSingleFilePreviewContext(for: url, knownURLs: knownPreviewURLs)
        prepareEncodingFlow(
            source: source,
            autoStartAfterPrepare: autoStartAfterPrepare,
            autoOpenPreviewAfterPrepare: autoOpenPreviewAfterPrepare,
            presentsPreviewAfterPrepare: presentsPreviewAfterPrepare
        )
    }

    func startFilesFlow(urls: [URL]) {
        AppLogger.info(
            "Multiple file flow requested",
            category: .fileImport,
            metadata: [
                "count": "\(urls.count)",
                "names": urls.map(\.lastPathComponent).joined(separator: "|")
            ]
        )
        guard canStartNewSourceFlow() else {
            return
        }
        let selectedURLs = supportedVideoFileURLs(from: urls)
        guard let firstURL = selectedURLs.first else {
            return
        }
        guard selectedURLs.count > 1 else {
            startFilesFlow(url: firstURL)
            return
        }
        guard state.canSelectSource else {
            AppLogger.warning(
                "Multiple file flow ignored because source selection is disabled",
                category: .fileImport,
                metadata: ["state": "\(state)"]
            )
            return
        }

        dismissPreview()
        activeTask?.cancel()
        selectionInspectionTask?.cancel()
        currentReview = nil
        standaloneSelectedQueueIDs.removeAll()
        resetMultiFileEncodingDecision()
        lastBatchFileCards = []
        folderPreviewContext = nil
        folderBatch = FolderEncodingBatch(
            folderName: "Selected files",
            sourceKind: .files,
            fileURLs: selectedURLs
        )
        beginSecurityScopedAccessIfNeeded(for: selectedURLs)
        preflightCurrentBatchThenPrepareFirst(displayName: "Selected files")
    }

    func startFolderFlow(url: URL) {
        startFolderFlow(url: url, securityScopedRootURL: nil)
    }

    func startFolderFlow(url: URL, securityScopedRootURL: URL?) {
        guard canStartNewSourceFlow() else {
            return
        }
        guard state.canSelectSource else {
            AppLogger.warning(
                "Folder flow ignored because source selection is disabled",
                category: .folderImport,
                metadata: ["name": url.lastPathComponent]
            )
            return
        }

        AppLogger.info(
            "Folder flow started",
            category: .folderImport,
            metadata: ["name": url.lastPathComponent]
        )
        dismissPreview()
        activeTask?.cancel()
        selectionInspectionTask?.cancel()
        currentReview = nil
        resetMultiFileEncodingDecision()
        lastBatchFileCards = []
        folderPreviewContext = nil
        folderBatch = nil
        let scopedURLs = ([securityScopedRootURL].compactMap { $0 } + [url])
        beginSecurityScopedAccessIfNeeded(for: scopedURLs)

        do {
            let fileURLs = try videoFileURLs(in: url)
            rememberPreviewFolderAccess(securityScopedRootURL ?? url)
            AppLogger.info(
                "Folder video scan completed",
                category: .folderImport,
                metadata: [
                    "folder": url.lastPathComponent,
                    "count": "\(fileURLs.count)",
                    "names": fileURLs.map(\.lastPathComponent).joined(separator: "|")
                ]
            )
            guard !fileURLs.isEmpty else {
                throw TaptionVideoCoreError.finalSaveFailed("This folder does not contain supported video files.")
            }

            folderBatch = FolderEncodingBatch(
                folderURL: url,
                folderName: url.lastPathComponent,
                sourceKind: .folder,
                fileURLs: fileURLs
            )
            folderPreviewContext = FolderPreviewContext(
                id: url.standardizedFileURL.absoluteString,
                folderName: url.lastPathComponent,
                fileCount: fileURLs.count
            )
            state = .idle
        } catch {
            AppLogger.error(
                "Folder flow failed",
                category: .folderImport,
                metadata: [
                    "name": url.lastPathComponent,
                    "error": error.localizedDescription
                ]
            )
            stopSecurityScopedAccess()
            state = .failed(HomeErrorPresenter.error(
                title: String(localized: "Folder failed"),
                summary: String(localized: "The selected folder could not be opened."),
                recovery: String(localized: "Choose the folder again from Files and keep BOKKI Encoder open until the queue appears."),
                error: error
            ))
            requestSessionEndAd(reason: .failedEncoding)
        }
    }

    func openSampleLibrary(fileManager: FileManager = .default) {
        guard canStartNewSourceFlow() else {
            return
        }
        guard state.canSelectSource else {
            AppLogger.warning(
                "Sample library ignored because source selection is disabled",
                category: .folderImport,
                metadata: ["state": "\(state)"]
            )
            return
        }

        do {
            var sampleFolderURL = try TaptionTestVideoSeeder.documentsSampleFolderURL(fileManager: fileManager)
            var isDirectory: ObjCBool = false
            if !fileManager.fileExists(atPath: sampleFolderURL.path, isDirectory: &isDirectory) || !isDirectory.boolValue {
                TaptionTestVideoSeeder.seedBundledSamplesIntoDocuments(fileManager: fileManager)
                sampleFolderURL = try TaptionTestVideoSeeder.documentsSampleFolderURL(fileManager: fileManager)
            }

            AppLogger.info(
                "Sample library opened without Files picker",
                category: .folderImport,
                metadata: ["path": sampleFolderURL.path]
            )
            startFolderFlow(url: sampleFolderURL)
        } catch {
            AppLogger.error(
                "Sample library failed",
                category: .folderImport,
                metadata: ["error": error.localizedDescription]
            )
            state = .failed(HomeErrorPresenter.error(
                title: String(localized: "Samples failed"),
                summary: String(localized: "The sample library could not be prepared."),
                recovery: String(localized: "Reset the samples and try opening the sample library again."),
                error: error
            ))
            requestSessionEndAd(reason: .failedEncoding)
        }
    }

    func startPhotosFlow(url: URL, displayName: String) {
        AppLogger.info(
            "Photos flow started",
            category: .photosImport,
            metadata: ["name": displayName]
        )
        // A picker import can finish after a conversion has started, and must not take its place.
        guard state.canSelectSource else {
            AppLogger.info("Photos video ignored because another job is running", category: .photosImport)
            return
        }
        guard canStartNewSourceFlow() else {
            return
        }
        // The previous import is replaced now, so its copy can go.
        PhotoImportStorage.sweepStaleImports(keeping: [url])
        dismissPreview()
        beginSecurityScopedAccessIfNeeded(for: [])
        selectionInspectionTask?.cancel()
        folderBatch = nil
        folderPreviewContext = nil
        currentReview = nil
        standaloneSelectedQueueIDs.removeAll()
        resetMultiFileEncodingDecision()
        lastBatchFileCards = []
        let source = HomeSelectedSource(
            kind: .photos,
            displayName: displayName,
            url: url
        )
        prepareEncodingFlow(source: source, autoOpenPreviewAfterPrepare: false)
    }

    func startPhotoLibraryFlow(_ selection: PhotoLibrarySelection) {
        guard state.canSelectSource, canStartNewSourceFlow() else { return }
        var seen: Set<String> = []
        let videos = selection.videos.filter { seen.insert($0.id).inserted }
        guard let selected = videos.first(where: { $0.id == selection.selectedID }) else { return }
        dismissPreview()
        activeTask?.cancel()
        selectionInspectionTask?.cancel()
        folderBatch = nil
        folderPreviewContext = nil
        currentReview = nil
        standaloneSelectedQueueIDs.removeAll()
        resetMultiFileEncodingDecision()
        lastBatchFileCards = []
        beginSecurityScopedAccessIfNeeded(for: [])
        PhotoImportStorage.sweepStaleImports(keeping: [])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("TaptionAlbumImports", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let entries = videos.map { video in
            (directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                .appendingPathComponent(URL(fileURLWithPath: video.fileName).lastPathComponent), video)
        }
        guard let selectedURL = entries.first(where: { $0.1.id == selected.id })?.0 else { return }
        // Several videos chosen together are all queued; a single tap queues only the tapped one.
        let chosenIDs = Set(selection.queuedIDs)
        let queuedURLs = chosenIDs.count > 1
            ? entries.filter { chosenIDs.contains($0.1.id) }.map { $0.0 }
            : [selectedURL]
        var context = SingleFilePreviewContext(initialURL: selectedURL, fileURLs: entries.map { $0.0 }, queuedURLs: queuedURLs)
        context.sourceKind = .photos
        context.sourceName = selection.albumName
        context.photoVideos = Dictionary(uniqueKeysWithValues: entries)
        singleFilePreviewContext = context
        let source = HomeSelectedSource(kind: .photos, displayName: selected.fileName, url: selectedURL)
        state = .importing(source)
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.photoVideoLoader.loadVideo(selected, to: selectedURL)
                guard self.singleFilePreviewContext?.id == context.id else { return }
                guard !Task.isCancelled else {
                    self.finishPhotoImportCancellation()
                    return
                }
                if queuedURLs.count > 1 {
                    // Every chosen video has to be on disk before the queue is inspected and priced.
                    for url in queuedURLs where url != selectedURL {
                        guard let video = context.photoVideos[url] else { continue }
                        try await self.photoVideoLoader.loadVideo(video, to: url)
                        guard self.singleFilePreviewContext?.id == context.id else { return }
                        try Task.checkCancellation()
                    }
                    self.folderBatch = FolderEncodingBatch(
                        folderURL: nil, folderName: selection.albumName,
                        sourceKind: .photos, fileURLs: queuedURLs)
                    self.preflightCurrentBatchThenPrepareFirst(displayName: selection.albumName)
                    return
                }
                self.prepareEncodingFlow(source: source, autoOpenPreviewAfterPrepare: true,
                                         presentsPreviewAfterPrepare: false,
                                         deferEncodingPreparationUntilStart: true, allowsBusyState: true)
            } catch is CancellationError {
                if self.singleFilePreviewContext?.id == context.id { self.finishPhotoImportCancellation() }
            } catch {
                guard self.singleFilePreviewContext?.id == context.id else { return }
                // The export can fail with its own error while a cancel is in flight. Leaving it
                // unhandled would keep the screen in "Cancelling" with nothing left to finish it.
                guard !Task.isCancelled else {
                    self.finishPhotoImportCancellation()
                    return
                }
                self.fail(message: error.localizedDescription)
            }
        }
    }

    func finishPhotoImportCancellation() {
        if state == .cancelling { state = .cancelled }
    }

    func sourceDisplayName(for url: URL) -> String {
        singleFilePreviewContext?.displayName(for: url) ?? url.lastPathComponent
    }
}
