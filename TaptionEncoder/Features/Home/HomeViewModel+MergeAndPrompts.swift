import Foundation
import UIKit

@MainActor
extension HomeViewModel {
    func dismissPendingSaveDestinationPrompt() {
        guard pendingSaveDestinationPrompt != nil else {
            return
        }
        AppLogger.info("Pending save destination prompt dismissed", category: .saving)
        pendingSaveDestinationPrompt = nil
    }

    func dismissSavedFolderPrompt() {
        guard savedFolderPrompt != nil else {
            return
        }
        AppLogger.info("Saved folder prompt dismissed", category: .saving)
        savedFolderPrompt = nil
    }

    func dismissMultiFileEncodingPrompt() {
        guard multiFileEncodingPrompt != nil else {
            return
        }
        AppLogger.info("Multi-file encoding prompt dismissed", category: .encoding)
        multiFileEncodingPrompt = nil
    }

    func chooseSeparateEncodingForMultiFilePrompt(prompt: MultiFileEncodingPrompt) {
        guard multiFileEncodingPrompt?.id == prompt.id else {
            return
        }
        AppLogger.info(
            "Multi-file encoding mode selected",
            category: .encoding,
            metadata: [
                "mode": "separate",
                "count": "\(prompt.fileCount)"
            ]
        )
        multiFileEncodingPrompt = nil
        hasConfirmedSeparateMultiFileEncoding = true
        startPreparedEncoding()
    }

    func chooseMergeEncodingForMultiFilePrompt(prompt: MultiFileEncodingPrompt) {
        guard multiFileEncodingPrompt?.id == prompt.id else {
            return
        }
        multiFileEncodingPrompt = nil
        guard let batch = folderBatch, state.canSelectSource, canStartNewSourceFlow() else { return }
        let urls = batch.mergeTargetURLs
        guard urls.count > 1, let first = urls.first else {
            AppLogger.warning("Merge ignored because fewer than two videos are left", category: .encoding)
            return
        }
        AppLogger.info(
            "Multi-file merge started",
            category: .encoding,
            metadata: ["count": "\(urls.count)"]
        )
        dismissPreview()
        invalidateEncodingStart()
        let names = Dictionary(urls.map { ($0, $0.lastPathComponent) }, uniquingKeysWith: { first, _ in first })
        let directory = VideoMerger.workingDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let outputURL = VideoMerger.outputURL(firstClip: URL(fileURLWithPath: names[first] ?? first.lastPathComponent),
                                              directory: directory)
        let startedAt = Date()
        activeMergeOutput = outputURL
        state = .encoding(mergeProgressSnapshot(fraction: 0, count: urls.count, startedAt: startedAt))
        activeTask?.cancel()
        activeTask = Task { [weak self] in
            do {
                try await VideoMerger.merge(
                    urls: urls,
                    to: outputURL,
                    displayName: { names[$0] ?? $0.lastPathComponent },
                    progress: { [weak self] fraction in
                        Task { @MainActor [weak self] in
                            self?.updateMergeProgress(outputURL: outputURL, fraction: fraction,
                                                      count: urls.count, startedAt: startedAt)
                        }
                    }
                )
                self?.finishMerge(outputURL: outputURL, outputFolderURL: first.deletingLastPathComponent(), count: urls.count)
            } catch {
                self?.handleMergeFailure(error, outputURL: outputURL)
            }
        }
    }

    func mergeProgressSnapshot(fraction: Double, count: Int, startedAt: Date) -> EncodingProgressSnapshot {
        let elapsed = Date().timeIntervalSince(startedAt)
        let remaining: TimeInterval? = fraction > 0.05 ? elapsed * (1 - fraction) / fraction : nil
        return EncodingProgressSnapshot(
            stage: .preparing,
            fractionCompleted: fraction,
            elapsedTime: elapsed,
            estimatedRemainingTime: remaining,
            backendLabel: "Merge",
            outputSummary: "one video from \(count) clips"
        )
    }

    func updateMergeProgress(outputURL: URL, fraction: Double, count: Int, startedAt: Date) {
        guard activeMergeOutput == outputURL, case .encoding(let current) = state,
              current.backendLabel == "Merge" else { return }
        state = .encoding(mergeProgressSnapshot(fraction: fraction, count: count, startedAt: startedAt))
    }

    /// The merged file is converted like any single video, so it costs one Star.
    func finishMerge(outputURL: URL, outputFolderURL: URL, count: Int) {
        guard activeMergeOutput == outputURL, case .encoding(let current) = state,
              current.backendLabel == "Merge" else {
            handleMergeFailure(CancellationError(), outputURL: outputURL)
            return
        }
        activeMergeOutput = nil
        AppLogger.info("Multi-file merge finished", category: .encoding, metadata: ["count": "\(count)"])
        activeTask = nil
        state = .idle
        mergedSource = (outputURL, outputFolderURL)
        mergedInputSaveJobID = nil
        isMergedInputSaved = false
        startFilesFlow(url: outputURL, autoStartAfterPrepare: true, securityScopedRootURL: outputFolderURL)
    }

    func handleMergeFailure(_ error: Error, outputURL: URL) {
        try? FileManager.default.removeItem(at: outputURL)
        VideoMerger.removeEmptyRunDirectory(for: outputURL)
        guard activeMergeOutput == outputURL else { return }
        activeMergeOutput = nil
        if error is CancellationError || state == .cancelling {
            AppLogger.info("Multi-file merge cancelled", category: .encoding)
            activeTask = nil
            state = .cancelled
            return
        }
        fail(
            with: HomeErrorPresenter.messageError(
                title: String(localized: "Merge failed"),
                summary: String(localized: "The selected videos could not be merged into one."),
                recovery: String(localized: "Merge only MP4 or MOV videos, or encode the videos separately."),
                diagnostic: error.localizedDescription
            ),
            logMessage: "Merge failed: \(error.localizedDescription)"
        )
    }

    /// The checkbox on a row. A video the Stars do not cover cannot be converted yet, so its checkbox offers
    /// an ad for a Star instead of checking it; every other row toggles as `toggleQueueFileSelection` does.
    /// (Starred-out rows stay selectable through `toggleQueueFileSelection` for delete and move.)
    func tapQueueFileCheckbox(id: String) {
        if let batch = folderBatch,
           let url = queueURL(for: id, in: batch),
           batch.itemStates[url]?.isStarLimited == true {
            offerAdForStarLimitedSelection(url: url)
            return
        }
        toggleQueueFileSelection(id: id)
    }

    func offerAdForStarLimitedSelection(url: URL) {
        guard !state.isBusy, !LifetimeUnlock.isActive else { return }
        AppLogger.info("Ad offered for a video the Stars do not cover", category: .ads,
                       metadata: ["balance": "\(starWalletSnapshot.balance)"])
        starLimitedSelectionPrompt = StarLimitedSelectionPrompt(
            url: url, fileName: url.lastPathComponent, balance: starWalletSnapshot.balance,
            offersAd: AdAvailability.isAllowed)
    }

    /// A Mac has no ads, so it only points at refreshing or buying Stars.
    static var starReservationRecovery: String {
        AdAvailability.isAllowed
            ? String(localized: "Refresh Stars or watch an ad, then start again.")
            : String(localized: "Refresh Stars or buy Stars, then start again.")
    }

    func dismissStarLimitedSelectionPrompt() {
        starLimitedSelectionPrompt = nil
    }

    func watchAdForStarLimitedSelection(prompt: StarLimitedSelectionPrompt) {
        guard starLimitedSelectionPrompt?.id == prompt.id else { return }
        starLimitedSelectionPrompt = nil
        // Only remembered when the ad can play now; otherwise this just warms the next ad up.
        selectAfterStarURL = rewardedAdState == .ready ? prompt.url : nil
        watchAdForStar()
    }

    /// After the Star arrives the budget is re-applied, so the video may be selectable now: check it.
    func selectVideoAfterStarEarned() {
        guard let url = selectAfterStarURL else { return }
        selectAfterStarURL = nil
        guard var batch = folderBatch, batch.itemStates[url]?.isEnabled == true else { return }
        batch.multiSelectedURLs.insert(url)
        folderBatch = batch
        objectWillChange.send()
    }

    /// iOS refuses to open a `file:` URL of a folder. The Files app answers the same path under
    /// `shareddocuments:`, a scheme Apple does not document.
    static func filesAppURL(forFolder folderURL: URL) -> URL? {
        guard folderURL.isFileURL,
              var components = URLComponents(url: folderURL, resolvingAgainstBaseURL: true) else {
            return nil
        }
        components.scheme = "shareddocuments"
        return components.url
    }

    func openSavedFolder(prompt: SavedFolderPrompt) {
        guard savedFolderPrompt?.id == prompt.id else {
            return
        }
        savedFolderPrompt = nil
        AppLogger.info(
            "Saved folder open requested",
            category: .saving,
            metadata: [
                "folder": prompt.folderURL.lastPathComponent,
                "file": prompt.fileName
            ]
        )
        guard let filesAppURL = Self.filesAppURL(forFolder: prompt.folderURL) else {
            AppLogger.warning(
                "Saved folder open request failed",
                category: .saving,
                metadata: ["folder": prompt.folderURL.path]
            )
            return
        }
        UIApplication.shared.open(filesAppURL, options: [:]) { success in
            if success {
                AppLogger.info(
                    "Saved folder open request accepted",
                    category: .saving,
                    metadata: ["folder": prompt.folderURL.lastPathComponent]
                )
            } else {
                AppLogger.warning(
                    "Saved folder open request failed",
                    category: .saving,
                    metadata: ["folder": prompt.folderURL.path]
                )
            }
        }
    }

    func chooseAlbumForPendingSave(prompt: PendingSaveDestinationPrompt) {
        guard pendingSaveDestinationPrompt?.id == prompt.id else {
            return
        }
        pendingSaveDestinationPrompt = nil
        var job = prompt.job
        job.state.saveDestination = .photosLibrary
        job.state.finalOutputURL = nil
        job.state.saveDestinationWasChosen = true
        rememberFolderBatchSaveDestinationIfNeeded(.photosLibrary)
        persistPendingSaveState(job.state)
        updatePendingSaveJob(job)
        state = .pendingSave(job)
        AppLogger.info(
            "Pending save destination selected",
            category: .saving,
            metadata: [
                "source": job.sourceName,
                "destination": "album"
            ]
        )
        savePendingJob(job)
    }

    func chooseFolderForPendingSave(prompt: PendingSaveDestinationPrompt) {
        guard pendingSaveDestinationPrompt?.id == prompt.id else {
            return
        }
        pendingSaveDestinationPrompt = nil
        var job = prompt.job
        job.state.saveDestination = .sourceFolder
        job.state.saveDestinationWasChosen = true
        rememberFolderBatchSaveDestinationIfNeeded(.sourceFolder)
        job = applySelectedFolderBatchDestination(to: job)
        persistPendingSaveState(job.state)
        updatePendingSaveJob(job)
        state = .pendingSave(job)
        AppLogger.info(
            "Pending save destination selected",
            category: .saving,
            metadata: [
                "source": job.sourceName,
                "destination": "folder",
                "final": job.state.finalOutputURL?.path ?? "in-app-output"
            ]
        )

        guard job.state.finalOutputURL != nil else {
            let routedJob = reroutePendingSaveToInternalOutput(job, reason: "missing final output path")
            persistPendingSaveState(routedJob.state)
            updatePendingSaveJob(routedJob)
            state = .pendingSave(routedJob)
            savePendingJob(routedJob)
            return
        }

        savePendingJob(job)
    }

    /// Finished videos that are not saved yet. Clear All removes them, so the screen asks first.
}
