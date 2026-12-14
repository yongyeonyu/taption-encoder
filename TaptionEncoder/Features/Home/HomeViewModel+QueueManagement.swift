import Foundation

@MainActor
extension HomeViewModel {
    func toggleQueueFileSelection(id: String) {
        guard !state.isBusy else {
            AppLogger.info("Queue selection ignored because encoder is busy", category: .ui)
            return
        }

        if var batch = folderBatch,
           let selectedURL = queueURL(for: id, in: batch) {
            if batch.multiSelectedURLs.contains(selectedURL) {
                batch.multiSelectedURLs.remove(selectedURL)
            } else {
                batch.multiSelectedURLs.insert(selectedURL)
            }
            folderBatch = batch
            objectWillChange.send()
            AppLogger.info(
                "Queue item selection toggled",
                category: .ui,
                metadata: [
                    "name": selectedURL.lastPathComponent,
                    "selectedCount": "\(batch.multiSelectedURLs.count)"
                ]
            )
            return
        }

        if case .completed = state, folderBatch == nil,
           let index = lastBatchFileCards.firstIndex(where: { $0.id == id }) {
            lastBatchFileCards[index].isMultiSelected.toggle()
            objectWillChange.send()
            AppLogger.info("Finished list row selection toggled", category: .ui, metadata: [
                "selectedCount": "\(lastBatchFileCards.filter(\.isMultiSelected).count)"
            ])
            return
        }

        guard standaloneQueueMatches(id: id) else {
            AppLogger.warning("Queue selection ignored because item was not found", category: .ui)
            return
        }
        if standaloneSelectedQueueIDs.contains(id) {
            standaloneSelectedQueueIDs.remove(id)
        } else {
            standaloneSelectedQueueIDs.insert(id)
        }
        objectWillChange.send()
        AppLogger.info(
            "Standalone queue item selection toggled",
            category: .ui,
            metadata: ["id": id, "selectedCount": "\(standaloneSelectedQueueIDs.count)"]
        )
    }

    func moveQueueFiles(draggedID: String, before targetID: String) {
        // A finished video that is not saved yet belongs to the current queue position, so the queue holds still.
        guard !state.isBusy, pendingSaveQueue.isEmpty else {
            return
        }
        guard var batch = folderBatch,
              let draggedURL = queueURL(for: draggedID, in: batch),
              let targetURL = queueURL(for: targetID, in: batch),
              draggedURL != targetURL else {
            return
        }

        let movingURLs: [URL]
        if batch.multiSelectedURLs.contains(draggedURL) {
            movingURLs = batch.fileURLs.filter { batch.multiSelectedURLs.contains($0) }
        } else {
            movingURLs = [draggedURL]
        }
        guard !movingURLs.contains(targetURL) else {
            return
        }

        let originalMovingIndices = movingURLs.compactMap { batch.fileURLs.firstIndex(of: $0) }
        guard let firstMovingIndex = originalMovingIndices.min(),
              let targetOriginalIndex = batch.fileURLs.firstIndex(of: targetURL) else {
            return
        }

        var reorderedURLs = batch.fileURLs.filter { !movingURLs.contains($0) }
        guard let targetIndex = reorderedURLs.firstIndex(of: targetURL) else {
            return
        }
        let insertionIndex = targetOriginalIndex > firstMovingIndex ? targetIndex + 1 : targetIndex
        reorderedURLs.insert(contentsOf: movingURLs, at: insertionIndex)
        batch.fileURLs = reorderedURLs
        if singleFilePreviewContext != nil {
            singleFilePreviewContext?.queuedURLs = reorderedURLs
        }
        batch = applyFolderStarBudget(to: batch)
        batch.currentIndex = queueCurrentIndex(for: batch)
        folderBatch = batch
        objectWillChange.send()
    }

    func finishQueueMove() {
        guard !state.isBusy,
              pendingSaveQueue.isEmpty,
              var batch = folderBatch else {
            return
        }
        batch = applyFolderStarBudget(to: batch)
        batch.currentIndex = firstQueueIndex(for: batch)
        folderBatch = batch

        guard let currentURL = batch.currentFileURL,
              currentReview?.source.url != currentURL else {
            return
        }

        AppLogger.info(
            "Queue order committed",
            category: .ui,
            metadata: ["next": currentURL.lastPathComponent]
        )
        dismissPreview()
        currentReview = nil
        activeTask?.cancel()
        activeTask = nil
        prepareCurrentFolderItem(autoStartAfterPrepare: false, allowsBusyState: true)
    }

    func deleteQueueFile(id: String) {
        guard !state.isBusy else {
            AppLogger.info("Queue delete ignored because encoder is busy", category: .ui)
            return
        }
        guard pendingSaveQueue.isEmpty else {
            AppLogger.info("Queue delete ignored until the pending save is done", category: .ui)
            return
        }

        if let batch = folderBatch,
           let targetURL = queueURL(for: id, in: batch) {
            // Deleting a checked row deletes every checked row; an unchecked row goes on its own.
            let deleteURLs = batch.multiSelectedURLs.contains(targetURL)
                ? batch.fileURLs.filter { batch.multiSelectedURLs.contains($0) }
                : [targetURL]
            deleteQueueURLs(deleteURLs)
            return
        }

        if removeFinishedListRow(id: id) {
            return
        }

        guard standaloneQueueMatches(id: id) else {
            AppLogger.warning("Queue delete ignored because item was not found", category: .ui)
            return
        }

        AppLogger.info("Standalone queue item deleted", category: .ui, metadata: ["id": id])
        if let url = standaloneTrimSourceURL(forCardID: id) {
            sourceCuts.removeValue(forKey: url)
        }
        trimEditorTarget = nil
        dismissPreview()
        activeTask?.cancel()
        activeTask = nil
        currentReview = nil
        standaloneSelectedQueueIDs.removeAll()
        state = .idle
        stopSecurityScopedAccess()
    }

    /// A finished list is a snapshot of the rows the batch ended with; swiping one away drops it from the
    /// list. Removing the last row returns Home to its empty state.
    func removeFinishedListRow(id: String) -> Bool {
        guard case .completed = state, folderBatch == nil,
              lastBatchFileCards.contains(where: { $0.id == id }) else {
            return false
        }
        let removedIDs: Set<String> = lastBatchFileCards.first { $0.id == id }?.isMultiSelected == true
            ? Set(lastBatchFileCards.filter(\.isMultiSelected).map(\.id))
            : [id]
        AppLogger.info("Finished list rows removed", category: .ui, metadata: ["count": "\(removedIDs.count)"])
        lastBatchFileCards.removeAll { removedIDs.contains($0.id) }
        if var finished = finishedBatchPreview {
            finished.context.fileURLs.removeAll { removedIDs.contains($0.absoluteString) }
            finishedBatchPreview = finished.context.fileURLs.isEmpty ? nil : finished
        }
        if lastBatchFileCards.isEmpty {
            reset()
        } else {
            objectWillChange.send()
        }
        return true
    }

    func selectFileCard(id: String) {
        guard var batch = folderBatch,
              let selectedURL = batch.fileURLs.first(where: { $0.absoluteString == id }) else {
            // A finished list has nothing left to prepare: a tap clears the checks, or plays the row.
            if case .completed = state, lastBatchFileCards.contains(where: { $0.id == id }) {
                if lastBatchFileCards.contains(where: \.isMultiSelected) {
                    for index in lastBatchFileCards.indices { lastBatchFileCards[index].isMultiSelected = false }
                    objectWillChange.send()
                } else {
                    openPreviewForFileCard(id: id)
                }
                return
            }
            if !standaloneSelectedQueueIDs.isEmpty {
                standaloneSelectedQueueIDs.removeAll()
                objectWillChange.send()
                AppLogger.info("Standalone queue selections cleared by card tap", category: .ui)
                return
            }
            AppLogger.warning("File card selection ignored because item was not found", category: .ui)
            return
        }

        let item = batch.itemStates[selectedURL] ?? .queued
        if item.isStarLimited, !batch.multiSelectedURLs.isEmpty, !state.isBusy {
            // Keep the checks the user made; ask whether to earn a Star for this one instead.
            offerAdForStarLimitedSelection(url: selectedURL)
            return
        }
        let clearedSelectionCount = batch.multiSelectedURLs.count
        if clearedSelectionCount > 0 {
            batch.multiSelectedURLs.removeAll()
        }
        if !item.isEnabled {
            AppLogger.info(
                "Disabled file card selected",
                category: .ui,
                metadata: [
                    "name": selectedURL.lastPathComponent,
                    "status": item.statusText
                ]
            )
        }

        AppLogger.info(
            "File card selected",
            category: .ui,
            metadata: [
                "name": selectedURL.lastPathComponent,
                "clearedSelectionCount": "\(clearedSelectionCount)"
            ]
        )
        batch.selectedURL = selectedURL
        folderBatch = batch
        objectWillChange.send()

        guard item.videoInfo == nil,
              item.detailText == nil,
              !state.isBusy else {
            return
        }

        selectionInspectionTask?.cancel()
        selectionInspectionTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            await self.inspectSelectedBatchItemInfo(url: selectedURL)
        }
    }

    func markBatchItem(
        _ url: URL,
        asset: TaptionVideoAsset? = nil,
        videoInfo: LoadedVideoInfo? = nil,
        statusText: String,
        detailText: String?,
        progress: EncodingProgressSnapshot?,
        isActive: Bool,
        isEnabled: Bool? = nil,
        isPreviewable: Bool? = nil
    ) {
        guard var batch = folderBatch else {
            return
        }
        var item = batch.itemStates[url] ?? .queued
        if let asset {
            item.asset = asset
        }
        if let videoInfo {
            item.videoInfo = videoInfo
        }
        item.progress = progress
        item.statusText = statusText
        item.detailText = detailText
        item.isActive = isActive
        if let isEnabled {
            item.isEnabled = isEnabled
            item.isRouteEncodable = isEnabled
            item.isStarLimited = false
        }
        if let isPreviewable {
            item.isPreviewable = isPreviewable
        }
        if isActive {
            for otherURL in batch.fileURLs where otherURL != url {
                guard var otherItem = batch.itemStates[otherURL],
                      otherItem.isActive else {
                    continue
                }
                otherItem.isActive = false
                if otherItem.statusText == otherItem.videoInfo?.readinessStatusText {
                    otherItem.statusText = otherItem.isEnabled ? String(localized: "Queued") : otherItem.statusText
                    otherItem.detailText = otherItem.isEnabled
                        ? folderQueuedDetailText(for: otherItem)
                        : otherItem.detailText
                }
                batch.itemStates[otherURL] = otherItem
            }
            batch.selectedURL = url
        }
        batch.itemStates[url] = item
        folderBatch = batch
        objectWillChange.send()
    }

    func markCurrentSaveItem(
        statusText: String,
        detailText: String?,
        progress: EncodingProgressSnapshot?,
        isActive: Bool
    ) {
        if let url = folderBatch?.currentFileURL {
            markBatchItem(
                url,
                videoInfo: currentReview?.videoInfo,
                statusText: statusText,
                detailText: detailText,
                progress: progress,
                isActive: isActive
            )
        }
    }

    func queueURL(for id: String, in batch: FolderEncodingBatch) -> URL? {
        batch.fileURLs.first { url in
            url.absoluteString == id || url.lastPathComponent == id
        }
    }

    func queueCurrentIndex(for batch: FolderEncodingBatch) -> Int {
        if let reviewURL = currentReview?.source.url,
           let reviewIndex = batch.fileURLs.firstIndex(of: reviewURL),
           batch.isQueueable(reviewURL) {
            return reviewIndex
        }
        if let selectedURL = batch.selectedURL,
           let selectedIndex = batch.fileURLs.firstIndex(of: selectedURL),
           batch.isQueueable(selectedURL) {
            return selectedIndex
        }
        return firstQueueIndex(for: batch)
    }

    /// The first item still to encode. When everything left is done, points past the end so the
    /// batch finishes instead of starting over at item 0.
    func firstQueueIndex(for batch: FolderEncodingBatch) -> Int {
        if let index = batch.fileURLs.firstIndex(where: batch.isQueueable) {
            return index
        }
        let hasFinishedItems = batch.fileURLs.contains { batch.itemStates[$0]?.isFinished == true }
        return hasFinishedItems ? batch.fileURLs.count : 0
    }

    func standaloneQueueMatches(id: String) -> Bool {
        // A single saved video's card is named after the saved file; nothing is left to prepare.
        if case .completed(let output) = state, folderBatch == nil, lastBatchFileCards.isEmpty {
            return id == output.displayName
        }
        guard let review = currentReview ?? state.preparedEncodingReview else {
            return false
        }
        return id == review.source.displayName
            || id == review.source.url.absoluteString
            || id == review.source.id.uuidString
    }

    func deleteQueueURLs(_ urls: [URL]) {
        guard var batch = folderBatch else {
            return
        }
        let deletingURLs = Set(urls)
        guard !deletingURLs.isEmpty else {
            return
        }

        AppLogger.info(
            "Queue items deleted",
            category: .ui,
            metadata: [
                "count": "\(deletingURLs.count)",
                "names": batch.fileURLs
                    .filter { deletingURLs.contains($0) }
                    .map(\.lastPathComponent)
                    .joined(separator: "|")
            ]
        )

        let removedActivePreview = activePreview.map { deletingURLs.contains($0.sourceURL) } ?? false
        batch.fileURLs.removeAll { deletingURLs.contains($0) }
        singleFilePreviewContext?.queuedURLs.removeAll { deletingURLs.contains($0) }
        for url in deletingURLs {
            sourceCuts.removeValue(forKey: url)
        }
        removeCutCopies(of: Array(deletingURLs))
        for url in deletingURLs {
            batch.itemStates.removeValue(forKey: url)
        }
        batch.multiSelectedURLs.subtract(deletingURLs)

        if let selectedURL = batch.selectedURL,
           deletingURLs.contains(selectedURL) {
            batch.selectedURL = queueSelectableURL(in: batch)
        }

        guard !batch.fileURLs.isEmpty else {
            dismissPreview()
            activeTask?.cancel()
            activeTask = nil
            selectionInspectionTask?.cancel()
            selectionInspectionTask = nil
            previewInspectionTask?.cancel()
            previewInspectionTask = nil
            currentReview = nil
            folderBatch = nil
            state = .idle
            stopSecurityScopedAccess()
            objectWillChange.send()
            return
        }

        batch = applyFolderStarBudget(to: batch)
        batch.currentIndex = queueCurrentIndex(for: batch)
        folderBatch = batch
        if removedActivePreview {
            dismissPreview()
        }

        guard let currentURL = batch.currentFileURL,
              currentReview?.source.url != currentURL else {
            objectWillChange.send()
            return
        }

        dismissPreview()
        activeTask?.cancel()
        activeTask = nil
        currentReview = nil
        prepareCurrentFolderItem(autoStartAfterPrepare: false, allowsBusyState: true)
    }
}
