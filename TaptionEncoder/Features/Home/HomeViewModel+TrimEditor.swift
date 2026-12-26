import Foundation

@MainActor
extension HomeViewModel {
    /// Opens the cut editor for a queued card. Ignored for a card that is encoding or already finished.
    func openTrimEditor(forFileCard id: String) {
        guard let card = fileCardSnapshots.first(where: { $0.id == id }), card.canTrim,
              let url = trimSourceURL(forCardID: id) else {
            AppLogger.info("Trim editor ignored because the card can't be trimmed", category: .ui, metadata: ["id": id])
            return
        }
        AppLogger.info("Trim editor opened", category: .ui, metadata: ["name": card.fileName])
        trimEditorTarget = TrimEditorTarget(
            id: id,
            sourceURL: url,
            displayName: card.fileName,
            initialCuts: sourceCuts[url]
        )
    }

    /// Stores the editor's result for the card's source. `nil` (nothing cut) removes the edit.
    func finishTrimEditor(_ target: TrimEditorTarget, cuts: TaptionCutList?, mode: TaptionCutOutputMode = .joined) {
        if trimEditorTarget?.id == target.id {
            trimEditorTarget = nil
        }
        if mode == .separate, let cuts, LifetimeUnlock.isActive, cuts.separateRanges().count >= 2 {
            splitIntoCutCards(target, ranges: cuts.separateRanges())
            return
        }
        if let cuts {
            sourceCuts[target.sourceURL] = cuts
        } else {
            sourceCuts.removeValue(forKey: target.sourceURL)
        }
        AppLogger.info(
            cuts == nil ? "Cuts cleared" : "Cuts set",
            category: .ui,
            metadata: [
                "name": target.displayName,
                "segments": cuts.map { String($0.segments.count) } ?? "-",
                "kept": cuts.map { String(format: "%.3f", $0.keptDuration) } ?? "-"
            ]
        )
    }

    /// "Each cut as its own file": every kept cut is copied out of the source (a stream copy, as a trim is) and
    /// the source's card is replaced by one card per copy, in order. The copies are ordinary files from then on:
    /// each can be trimmed again, deleted, reordered and encoded like any other card.
    private func splitIntoCutCards(_ target: TrimEditorTarget, ranges: [TaptionTimeRange]) {
        guard !state.isBusy, !isStartingEncoding, cutPreparation == nil else { return }
        cutPreparation = CutPreparationProgress(done: 0, total: ranges.count)
        let exporter = environment.videoCoreServices.trimExporter
        let baseName = target.sourceURL.deletingPathExtension().lastPathComponent
        let directory = Self.cutCopiesRootDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        AppLogger.info("Cut cards requested", category: .ui, metadata: ["name": target.displayName, "cuts": "\(ranges.count)"])
        cutPreparationDirectory = directory
        cutPreparationTask = Task { @MainActor [weak self] in
            var urls: [URL] = []
            do {
                for (index, range) in ranges.enumerated() {
                    try Task.checkCancellation()
                    let url = directory.appendingPathComponent("\(baseName) \(index + 1).mov")
                    try await exporter.exportTrimmedSource(from: target.sourceURL, ranges: [range], to: url, progress: { _ in })
                    // A completed export can resume on the main actor after Cancel or a retry.
                    try Task.checkCancellation()
                    guard self?.cutPreparationDirectory == directory else { throw CancellationError() }
                    urls.append(url)
                    self?.cutPreparation = CutPreparationProgress(done: index + 1, total: ranges.count)
                }
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: directory)
                if let self, self.cutPreparationDirectory == directory {
                    self.clearCutPreparation()
                }
                return
            } catch {
                try? FileManager.default.removeItem(at: directory)
                guard let self, self.cutPreparationDirectory == directory else { return }
                self.clearCutPreparation()
                guard !Task.isCancelled else { return }
                AppLogger.error("Cut cards failed", category: .ui, metadata: ["error": error.localizedDescription])
                self.batteryEncodingAlert = BatteryEncodingAlert(
                    title: String(localized: "Couldn't cut the video"),
                    message: String(localized: "The cuts could not be made, so the video was left as it was. \(error.localizedDescription)")
                )
                return
            }
            self?.applyCutCards(replacing: target.sourceURL, with: urls, directory: directory)
        }
    }

    /// Stops copying the cuts out and removes what was copied. The queue is left as it was.
    func cancelCutPreparation() {
        guard cutPreparation != nil else { return }
        cutPreparationTask?.cancel()
        // The task removes its own directory once the exporter stops writing.
        clearCutPreparation()
        AppLogger.info("Cut cards cancelled", category: .ui)
    }

    private func clearCutPreparation() {
        cutPreparationTask = nil
        cutPreparationDirectory = nil
        cutPreparation = nil
    }

    private func applyCutCards(replacing sourceURL: URL, with cutURLs: [URL], directory: URL) {
        clearCutPreparation()
        // The queue may have changed while the copies were cut.
        guard !state.isBusy, cutCardSourceStillQueued(sourceURL) else {
            try? FileManager.default.removeItem(at: directory)
            return
        }
        cutCopyDirectories.insert(directory)
        sourceCuts.removeValue(forKey: sourceURL)
        dismissPreview()
        if var batch = folderBatch, let index = batch.fileURLs.firstIndex(of: sourceURL) {
            batch.fileURLs.replaceSubrange(index...index, with: cutURLs)
            batch.itemStates.removeValue(forKey: sourceURL)
            for url in cutURLs { batch.itemStates[url] = .queued }
            batch.multiSelectedURLs.remove(sourceURL)
            if batch.selectedURL == sourceURL { batch.selectedURL = cutURLs.first }
            if let context = singleFilePreviewContext, let queued = context.queuedURLs.firstIndex(of: sourceURL) {
                var updated = context
                updated.queuedURLs.replaceSubrange(queued...queued, with: cutURLs)
                singleFilePreviewContext = updated
            }
            folderBatch = batch
        } else {
            // A single file becomes a queue of its cuts, as when several files are picked together.
            standaloneSelectedQueueIDs.removeAll()
            currentReview = nil
            folderPreviewContext = nil
            lastBatchFileCards = []
            folderBatch = FolderEncodingBatch(folderName: "Selected files", sourceKind: .files, fileURLs: cutURLs)
        }
        preflightCurrentBatchThenPrepareFirst(displayName: folderBatch?.folderName ?? "Selected files")
    }

    private func cutCardSourceStillQueued(_ url: URL) -> Bool {
        if let batch = folderBatch { return batch.fileURLs.contains(url) }
        return standaloneTrimSourceURL(forCardID: url.absoluteString) == url
    }

    static var cutCopiesRootDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("taption-cuts", isDirectory: true)
    }

    /// Whether the app may delete the folder this file is in without being asked.
    static func isInDisposableFolder(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        return [cutCopiesRootDirectory, VideoMerger.workingDirectory]
            .contains { path.hasPrefix($0.standardizedFileURL.path + "/") }
    }

    func removeCutCopies(of urls: [URL]) {
        guard !cutCopyDirectories.isEmpty else { return }
        // Only a file this app copied out may be deleted. Every other URL here is the user's own video.
        let ownedDirectories = Set(cutCopyDirectories.map(\.standardizedFileURL.path))
        for url in urls where ownedDirectories.contains(url.deletingLastPathComponent().standardizedFileURL.path) {
            try? FileManager.default.removeItem(at: url)
        }
        // A folder with nothing left in it goes too.
        for directory in cutCopyDirectories {
            let remaining = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            if remaining.isEmpty {
                try? FileManager.default.removeItem(at: directory)
                cutCopyDirectories.remove(directory)
            }
        }
    }

    func cancelTrimEditor() {
        trimEditorTarget = nil
    }

    private func trimSourceURL(forCardID id: String) -> URL? {
        if let batch = folderBatch {
            return queueURL(for: id, in: batch)
        }
        return standaloneTrimSourceURL(forCardID: id)
    }

    /// The single prepared file a standalone card stands for. Finished-list and pending-save rows have none.
    func standaloneTrimSourceURL(forCardID id: String) -> URL? {
        guard folderBatch == nil, lastBatchFileCards.isEmpty,
              let review = currentReview ?? state.preparedEncodingReview,
              id == review.source.displayName
                || id == review.source.url.absoluteString
                || id == review.source.id.uuidString else {
            return nil
        }
        return review.source.url
    }

    func isFinishedBatchItem(_ url: URL) -> Bool {
        folderBatch?.itemStates[url]?.isFinished == true
    }
}
