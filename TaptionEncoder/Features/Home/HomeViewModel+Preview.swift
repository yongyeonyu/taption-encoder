import Foundation
import UniformTypeIdentifiers

@MainActor
extension HomeViewModel {
    func openPreviewForFileCard(id: String) {
        if let url = singleFilePreviewContext?.fileURLs.first(where: { $0.absoluteString == id }),
           openSingleFileSiblingPreview(url: url) { return }
        if openBatchPreviewForFileCard(id: id) {
            return
        }
        if openFinishedBatchPreview(id: id) {
            return
        }

        guard !state.isBusy else {
            AppLogger.info(
                "Preview ignored because the encoder is busy",
                category: .ui,
                metadata: ["id": id]
            )
            return
        }

        guard let preview = currentReviewPreview(for: id) else {
            AppLogger.warning("File card preview ignored because item was not found", category: .ui)
            return
        }

        presentPreview(preview)
    }

    /// A finished list keeps its rows on screen; tapping one plays the source again. The queue is gone by
    /// then, so the preview context saved at the end of the batch is put back and file access re-acquired.
    func openFinishedBatchPreview(id: String) -> Bool {
        guard case .completed = state, !lastBatchFileCards.isEmpty,
              let finished = finishedBatchPreview,
              let url = finished.context.fileURLs.first(where: { $0.absoluteString == id }) else {
            return false
        }
        securityScopedAccess.replace(with: finished.scopeURLs)
        singleFilePreviewContext = finished.context
        AppLogger.info("Finished list row opened for preview", category: .ui,
                       metadata: ["name": finished.context.displayName(for: url)])
        return openSingleFileSiblingPreview(url: url)
    }

    func openConnectedFilesFolder(_ folderURL: URL) {
        startFolderFlow(url: folderURL)
        guard folderPreviewContext != nil else { return }
        folderPreviewContext?.selectsSingleFile = true
        folderBatch?.sourceKind = .files
    }

    func selectFolderPreviewFile(id: String) {
        if folderPreviewContext?.selectsSingleFile == true,
           let batch = folderBatch, let folder = batch.folderURL,
           let url = batch.fileURLs.first(where: { $0.absoluteString == id }) {
            startFilesFlow(url: url, autoStartAfterPrepare: false,
                           autoOpenPreviewAfterPrepare: true, presentsPreviewAfterPrepare: false,
                           securityScopedRootURL: folder, knownPreviewURLs: batch.fileURLs)
            return
        }
        _ = openBatchPreviewForFileCard(id: id)
    }

    func importFolderPreviewBatch() {
        guard let context = folderPreviewContext,
              folderBatch != nil else {
            AppLogger.warning("Folder preview import ignored because no preview batch exists", category: .folderImport)
            return
        }
        AppLogger.info(
            "Folder preview import accepted",
            category: .folderImport,
            metadata: [
                "name": context.folderName,
                "count": "\(context.fileCount)"
            ]
        )
        folderPreviewContext = nil
        preflightCurrentBatchThenPrepareFirst(displayName: context.folderName)
    }

    func dismissFolderPreviewBrowser() {
        guard let context = folderPreviewContext else {
            return
        }
        AppLogger.info(
            "Folder preview browser dismissed",
            category: .folderImport,
            metadata: ["name": context.folderName]
        )
        folderPreviewContext = nil
        folderBatch = nil
        selectionInspectionTask?.cancel()
        selectionInspectionTask = nil
        stopSecurityScopedAccess()
        if !state.isBusy {
            state = .idle
        }
    }

    func dismissPreview() {
        previewInspectionTask?.cancel()
        previewInspectionTask = nil
        if let activePreview {
            AppLogger.info(
                "Queue preview dismissed",
                category: .ui,
                metadata: ["name": activePreview.displayName]
            )
        }
        activePreview = nil
        setMiniPlayerPreview(nil)
    }

    func isPreviewAddedToList(_ preview: QueueVideoPreview) -> Bool {
        if let context = singleFilePreviewContext, context.fileURLs.contains(preview.sourceURL) {
            return context.queuedURLs.contains(preview.sourceURL)
        }
        if folderPreviewContext != nil {
            return previewAddedToListURLs.contains(preview.sourceURL)
        }
        if let batch = folderBatch {
            return batch.fileURLs.contains(preview.sourceURL)
        }
        return (currentReview ?? state.preparedEncodingReview)?.source.url == preview.sourceURL
    }

    func canAddPreviewToList(_ preview: QueueVideoPreview) -> Bool {
        if let context = singleFilePreviewContext, context.fileURLs.contains(preview.sourceURL) {
            return activePreview?.id == preview.id && activePreview?.sourceURL == preview.sourceURL
                && !state.isBusy && state.canSelectSource && !context.queuedURLs.contains(preview.sourceURL)
        }
        guard activePreview?.id == preview.id,
              activePreview?.sourceURL == preview.sourceURL,
              !state.isBusy, state.canSelectSource,
              folderPreviewContext != nil,
              !isPreviewAddedToList(preview) else { return false }
        return folderBatch?.fileURLs.contains(preview.sourceURL) == true
    }

    @discardableResult
    func addPreviewToList(_ preview: QueueVideoPreview) -> Bool {
        guard canAddPreviewToList(preview) else { return false }
        if singleFilePreviewContext?.fileURLs.contains(preview.sourceURL) == true {
            singleFilePreviewContext?.queuedURLs.append(preview.sourceURL)
            return true
        }
        // Keep the browser and player alive. Membership changes must never
        // replace the current preview, seek, pause or prepare an encoding job.
        previewAddedToListURLs.append(preview.sourceURL)
        AppLogger.info("Preview added to conversion list", category: .ui,
                       metadata: ["name": preview.displayName])
        return true
    }

    func closePreviewFromPlayer() {
        guard activePreview != nil else { return }
        if let context = singleFilePreviewContext {
            dismissPreview()
            // Playing a row of a finished list changes nothing: the saved video's source is still the
            // current review, which would otherwise look like a queue edit and rebuild an empty queue.
            if case .completed = state, folderBatch == nil, context.queuedURLs.isEmpty,
               !lastBatchFileCards.isEmpty {
                return
            }
            let existing = folderBatch?.fileURLs ?? [(currentReview ?? state.preparedEncodingReview)?.source.url].compactMap { $0 }
            guard existing != context.queuedURLs else { return }
            var batch = FolderEncodingBatch(folderURL: context.sourceKind == .photos ? nil : context.initialURL.deletingLastPathComponent(),
                folderName: context.sourceName ?? context.initialURL.deletingLastPathComponent().lastPathComponent,
                sourceKind: context.sourceKind, fileURLs: context.queuedURLs)
            for url in context.queuedURLs { batch.itemStates[url] = context.items[url] }
            folderBatch = batch
            currentReview = nil
            guard let first = batch.currentFileURL else { return }
            prepareEncodingFlow(source: HomeSelectedSource(kind: context.sourceKind, displayName: context.displayName(for: first), url: first),
                deferEncodingPreparationUntilStart: true, preinspectedAsset: context.items[first]?.asset)
            return
        }
        let browserBatch = folderPreviewContext == nil ? nil : folderBatch
        let addedURLs = previewAddedToListURLs
        dismissPreview()
        guard let batch = browserBatch, !addedURLs.isEmpty else { return }
        if let initial = addedURLs.first {
            var context = SingleFilePreviewContext(initialURL: initial, fileURLs: batch.fileURLs, queuedURLs: addedURLs)
            context.sourceKind = batch.sourceKind
            context.sourceName = batch.folderName
            context.items = batch.itemStates
            singleFilePreviewContext = context
        }

        var queuedBatch = FolderEncodingBatch(
            folderURL: batch.folderURL,
            folderName: batch.folderName,
            sourceKind: batch.sourceKind,
            fileURLs: addedURLs
        )
        for url in addedURLs { queuedBatch.itemStates[url] = batch.itemStates[url] }
        selectionInspectionTask?.cancel()
        selectionInspectionTask = nil
        folderBatch = queuedBatch
        folderPreviewContext = nil
        currentReview = nil
        resetMultiFileEncodingDecision()
        guard let firstURL = queuedBatch.currentFileURL else { return }
        prepareEncodingFlow(
            source: HomeSelectedSource(kind: batch.sourceKind,
                                       displayName: firstURL.lastPathComponent, url: firstURL),
            deferEncodingPreparationUntilStart: true,
            preinspectedAsset: queuedBatch.itemStates[firstURL]?.asset
        )
    }

    func minimizePreview(_ preview: QueueVideoPreview, snapshot: QueuePreviewPlaybackSnapshot? = nil) {
        guard activePreview?.id == preview.id else { return }
        previewInspectionTask?.cancel()
        previewInspectionTask = nil
        var handoffPreview = preview
        handoffPreview.playbackSnapshot = snapshot ?? preview.playbackSnapshot
        activePreview = nil
        setMiniPlayerPreview(handoffPreview)
    }

    func dismissMiniPreview() {
        if let preview = miniPlayerPreview {
            AppLogger.info("Queue mini player closed", category: .ui,
                           metadata: ["name": preview.displayName])
        }
        setMiniPlayerPreview(nil)
    }

    func restorePreview(_ preview: QueueVideoPreview, snapshot: QueuePreviewPlaybackSnapshot? = nil) {
        guard var handoffPreview = miniPlayerPreview, handoffPreview.id == preview.id else { return }
        handoffPreview.playbackSnapshot = snapshot ?? handoffPreview.playbackSnapshot
        AppLogger.info(
            "Queue mini player restored to full preview",
            category: .ui,
            metadata: ["name": preview.displayName]
        )
        presentPreview(handoffPreview)
    }

    func openPreviousPreview() {
        openAdjacentPreview(offset: -1)
    }

    func openNextPreview() {
        openAdjacentPreview(offset: 1)
    }

    func prepareSingleFilePreviewContext(for url: URL, knownURLs: [URL]? = nil) {
        guard url.isFileURL else { return }
        var context = SingleFilePreviewContext(initialURL: url, fileURLs: [url], queuedURLs: [url])
        if let knownURLs, knownURLs.contains(where: { $0.standardizedFileURL == url.standardizedFileURL }) {
            context.fileURLs = MediaFileIdentity.uniqueURLs(knownURLs).map {
                $0.standardizedFileURL == url.standardizedFileURL ? url : $0
            }
            singleFilePreviewContext = context
            return
        }
        do {
            context.fileURLs = try singleFilePreviewURLs(around: url)
        } catch {
            context.needsFolderAccess = true
            AppLogger.info("Single file preview needs folder access", category: .fileImport)
        }
        singleFilePreviewContext = context
    }

    func cacheSingleFilePreviewItem(url: URL, asset: TaptionVideoAsset, info: LoadedVideoInfo) {
        guard singleFilePreviewContext?.fileURLs.contains(url) == true else { return }
        var item = BatchItemRuntime.queued
        item.asset = asset
        item.videoInfo = info
        item.isRouteEncodable = info.isRouteEncodable
        item.isEnabled = info.isRouteEncodable
        item.isPreviewable = isPreviewableInCurrentBuild(asset: asset)
        singleFilePreviewContext?.items[url] = item
    }

    func openSingleFileSiblingPreview(url: URL, navigationOffset: Int? = nil) -> Bool {
        guard let context = singleFilePreviewContext, context.fileURLs.contains(url) else { return false }
        guard canOpenFolderPreviewInCurrentState else { return true }
        previewInspectionTask?.cancel()
        if let review = currentReview ?? state.preparedEncodingReview, review.source.url == url,
           let preview = currentReviewPreview(for: url.absoluteString) {
            cacheSingleFilePreviewItem(url: url, asset: review.job.asset, info: review.videoInfo)
            presentPreview(preview)
            return true
        }
        previewInspectionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if let video = context.photoVideos[url] { try await self.photoVideoLoader.loadVideo(video, to: url) }
                try Task.checkCancellation()
                let inspected = try await self.inspectVideoReusingCache(at: url)
                guard !Task.isCancelled, self.singleFilePreviewContext?.id == context.id else { return }
                let asset = inspected.asset
                guard self.isPreviewableInCurrentBuild(asset: asset) else {
                    self.singleFilePreviewContext?.unavailableURLs.insert(url)
                    self.refreshSingleFilePlaylistAfterUnavailableItem(navigationOffset: navigationOffset)
                    return
                }
                let source = HomeSelectedSource(kind: context.sourceKind, displayName: context.displayName(for: url), url: url)
                let route = TaptionCodecRoutePlanner.selectRoute(for: asset,
                    outputCodec: self.selectedOutput.videoCodec, requestedMode: .automatic)
                let info = self.makeLoadedVideoInfo(source: source, asset: asset,
                    outputName: self.outputName(for: source), routeSelection: route)
                self.cacheSingleFilePreviewItem(url: url, asset: asset, info: info)
                self.presentPreview(QueueVideoPreview(id: url.absoluteString,
                    displayName: context.displayName(for: url), sourceURL: url, videoInfo: info,
                    displaySize: asset.videoTrack?.displaySize,
                    playlist: self.singleFilePreviewContext?.playlist(for: url),
                    usesNativePlayback: usesNativePlayback(for: asset)))
            } catch {
                guard !Task.isCancelled, self.singleFilePreviewContext?.id == context.id else { return }
                self.singleFilePreviewContext?.unavailableURLs.insert(url)
                self.refreshSingleFilePlaylistAfterUnavailableItem(navigationOffset: navigationOffset)
            }
        }
        return true
    }

    func refreshSingleFilePlaylistAfterUnavailableItem(navigationOffset: Int?) {
        if let url = activePreview?.sourceURL {
            activePreview?.playlist = singleFilePreviewContext?.playlist(for: url)
        }
        if let navigationOffset { openAdjacentPreview(offset: navigationOffset) }
    }

    func openBatchPreviewForFileCard(id: String, navigationOffset: Int? = nil) -> Bool {
        guard var batch = folderBatch,
              let selectedURL = batch.fileURLs.first(where: { $0.absoluteString == id }) else {
            return false
        }

        guard canOpenFolderPreviewInCurrentState else {
            AppLogger.info(
                "Folder preview ignored because the encoder is processing output",
                category: .ui,
                metadata: ["id": id]
            )
            return true
        }

        let item = batch.itemStates[selectedURL] ?? .queued
        guard item.isEnabled || item.isPreviewable else {
            AppLogger.info(
                "Disabled file card preview ignored",
                category: .ui,
                metadata: [
                    "name": selectedURL.lastPathComponent,
                    "status": item.statusText
                ]
            )
            return true
        }

        batch.selectedURL = selectedURL
        folderBatch = batch
        objectWillChange.send()

        if let preview = batchPreview(for: selectedURL) {
            presentPreview(preview)
            return true
        }

        guard item.videoInfo == nil else {
            AppLogger.info(
                "Queue preview ignored because route is not encodable",
                category: .ui,
                metadata: [
                    "name": selectedURL.lastPathComponent,
                    "status": item.statusText
                ]
            )
            return true
        }

        previewInspectionTask?.cancel()
        previewInspectionTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            await self.inspectSelectedBatchItemInfo(url: selectedURL)
            guard !Task.isCancelled else { return }
            if let preview = self.batchPreview(for: selectedURL) {
                self.presentPreview(preview)
            } else if let navigationOffset {
                // Uninspected browser files are candidates. If one cannot play,
                // keep the current player and advance past the failed candidate.
                if var current = self.activePreview, let batch = self.folderBatch {
                    current.playlist = self.batchPreviewPlaylist(for: current.sourceURL, in: batch)
                    self.activePreview = current
                }
                self.openAdjacentPreview(offset: navigationOffset)
            }
        }
        return true
    }

    func openAdjacentPreview(offset: Int) {
        if let context = singleFilePreviewContext, let preview = activePreview,
           let index = context.candidates.firstIndex(of: preview.sourceURL), offset != 0 {
            let targetIndex = index + offset
            guard context.candidates.indices.contains(targetIndex) else { return }
            _ = openSingleFileSiblingPreview(url: context.candidates[targetIndex], navigationOffset: offset)
            return
        }
        guard offset != 0,
              let activePreview,
              let batch = folderBatch,
              let currentIndex = batch.fileURLs.firstIndex(of: activePreview.sourceURL),
              let targetURL = adjacentPreviewURL(in: batch, currentIndex: currentIndex, offset: offset) else {
            AppLogger.info(
                "Queue preview adjacent navigation ignored",
                category: .ui,
                metadata: ["direction": offset < 0 ? "previous" : "next"]
            )
            return
        }

        AppLogger.info(
            "Queue preview adjacent navigation requested",
            category: .ui,
            metadata: [
                "direction": offset < 0 ? "previous" : "next",
                "from": activePreview.displayName,
                "to": targetURL.lastPathComponent
            ]
        )
        _ = openBatchPreviewForFileCard(id: targetURL.absoluteString, navigationOffset: offset)
    }

    func currentReviewPreview(for id: String) -> QueueVideoPreview? {
        guard let review = currentReview ?? state.preparedEncodingReview,
              isPreviewableInCurrentBuild(asset: review.job.asset),
              id == review.source.displayName
                || id == review.source.url.absoluteString
                || id == review.source.id.uuidString else {
            return nil
        }

        return QueueVideoPreview(
            id: review.source.url.absoluteString,
            displayName: review.source.displayName,
            sourceURL: review.source.url,
            videoInfo: review.videoInfo,
            displaySize: review.job.asset.videoTrack?.displaySize,
            playlist: singleFilePreviewContext?.playlist(for: review.source.url),
            folderAccessURL: singleFilePreviewContext?.sourceKind != .photos
                && singleFilePreviewContext?.initialURL == review.source.url
                && singleFilePreviewContext?.needsFolderAccess == true ? review.source.url.deletingLastPathComponent() : nil,
            usesNativePlayback: usesNativePlayback(for: review.job.asset)
        )
    }

    func batchPreview(for url: URL) -> QueueVideoPreview? {
        guard let batch = folderBatch,
              let item = batch.itemStates[url],
              item.isPreviewable,
              let videoInfo = item.videoInfo,
              item.asset?.videoTrack != nil else {
            return nil
        }

        return QueueVideoPreview(
            id: url.absoluteString,
            displayName: videoInfo.fileName,
            sourceURL: url,
            videoInfo: videoInfo,
            displaySize: item.asset?.videoTrack?.displaySize,
            playlist: batchPreviewPlaylist(for: url, in: batch),
            usesNativePlayback: item.asset.map(usesNativePlayback(for:)) ?? false
        )
    }

    /// The preview has two engines and the choice is not cosmetic: libVLC's iOS video output cannot
    /// decode tracks that carry a second sample description (Dolby Vision profile 8), and it does
    /// not carry HDR through, so those files go to `AVPlayer`. See
    /// `QueuePreviewPlaybackRoutePlanner` for the full rule.
    func usesNativePlayback(for asset: TaptionVideoAsset) -> Bool {
        QueuePreviewPlaybackRoutePlanner.route(for: asset.videoTrack, container: asset.container) == .native
    }

    func batchPreviewPlaylist(
        for url: URL,
        in batch: FolderEncodingBatch
    ) -> QueueVideoPreviewPlaylist? {
        guard let currentIndex = batch.fileURLs.firstIndex(of: url) else {
            return nil
        }

        let previewCandidateURLs = batch.fileURLs.filter { candidateURL in
            isQueuePreviewNavigationCandidate(batch.itemStates[candidateURL] ?? .queued)
        }
        guard let candidateIndex = previewCandidateURLs.firstIndex(of: url),
              previewCandidateURLs.count > 1 else {
            return nil
        }

        let previousURL = adjacentPreviewURL(in: batch, currentIndex: currentIndex, offset: -1)
        let nextURL = adjacentPreviewURL(in: batch, currentIndex: currentIndex, offset: 1)
        return QueueVideoPreviewPlaylist(
            currentIndex: candidateIndex,
            totalCount: previewCandidateURLs.count,
            previousID: previousURL?.absoluteString,
            previousName: previousURL?.lastPathComponent,
            nextID: nextURL?.absoluteString,
            nextName: nextURL?.lastPathComponent
        )
    }

    func adjacentPreviewURL(
        in batch: FolderEncodingBatch,
        currentIndex: Int,
        offset: Int
    ) -> URL? {
        guard offset != 0 else {
            return nil
        }

        var index = currentIndex + offset
        while batch.fileURLs.indices.contains(index) {
            let url = batch.fileURLs[index]
            if isQueuePreviewNavigationCandidate(batch.itemStates[url] ?? .queued) {
                return url
            }
            index += offset
        }
        return nil
    }

    func isQueuePreviewNavigationCandidate(_ item: BatchItemRuntime) -> Bool {
        if folderPreviewContext != nil, item.videoInfo == nil, item.isEnabled {
            return true
        }
        return item.isPreviewable
            && item.videoInfo != nil
            && item.asset?.videoTrack != nil
    }

    var canOpenFolderPreviewInCurrentState: Bool {
        switch state {
        case .encoding, .cancelling, .saving:
            return false
        case .idle, .importing, .inspecting, .storageChecking, .storageBlocked, .readyToStart,
                .waitingForReward, .pendingSave, .completed, .failed, .cancelled:
            return true
        }
    }

    func presentPreview(_ preview: QueueVideoPreview) {
        if let review = currentReview ?? state.preparedEncodingReview, review.source.url == preview.sourceURL {
            cacheSingleFilePreviewItem(url: preview.sourceURL, asset: review.job.asset, info: preview.videoInfo)
        }
        dismissMiniPreview()
        activePreview = preview
        AppLogger.info(
            "Queue preview opened",
            category: .ui,
            metadata: [
                "name": preview.displayName,
                "codec": preview.codecBadge,
                "path": preview.pathBadge,
                "position": preview.playlist?.positionText ?? "single"
            ]
        )
    }

    func openPreviewAfterImportIfAvailable(for review: PreparedEncodingReview) {
        guard activePreview == nil else {
            return
        }

        if let batch = folderBatch {
            if let preview = batchPreview(for: review.source.url) {
                presentPreview(preview)
                return
            }

            if let firstPreviewURL = batch.fileURLs.first(where: { url in
                isQueuePreviewNavigationCandidate(batch.itemStates[url] ?? .queued)
            }),
               let preview = batchPreview(for: firstPreviewURL) {
                presentPreview(preview)
            }
            return
        }

        if let preview = currentReviewPreview(for: review.source.url.absoluteString) {
            presentPreview(preview)
        }
    }
}
