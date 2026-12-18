import Foundation

@MainActor
extension HomeViewModel {
    func restorePendingSavesIfNeeded() async {
        guard !hasRestoredPendingSaves else {
            return
        }
        hasRestoredPendingSaves = true
        AppLogger.info("Restore pending saves requested", category: .saving)
        // The jobs are read before anything that waits on the network, so they are on screen before the user
        // can start something else.
        await restorePendingSaveJobs()
        await environment.sessionEndAdProvider.preloadSessionEndAd()
        await refreshStarsIfNeeded()
    }

    func restorePendingSaveJobs() async {
        do {
            let pendingStates = try await environment.pendingSaveStore.loadPendingStates()
            let restorableStates = restorablePendingStates(pendingStates)
            let jobs = restorableStates.map(makePendingSaveJob(from:))
            guard let firstJob = jobs.first else {
                AppLogger.info("No pending save found", category: .saving)
                return
            }
            // A job started meanwhile keeps the screen and its file access; the restored saves wait behind it.
            guard state == .idle else {
                let newer = pendingSaveQueue
                pendingSaveQueue = (jobs.filter { job in !newer.contains { $0.id == job.id } } + newer)
                    .sorted { $0.state.createdAt < $1.state.createdAt }
                return
            }
            beginRestoredPendingSaveAccessIfNeeded(for: restorableStates)
            pendingSaveQueue = jobs
            AppLogger.warning(
                "Pending save queue restored",
                category: .saving,
                metadata: [
                    "count": "\(jobs.count)",
                    "first": firstJob.sourceName
                ]
            )
            state = .pendingSave(firstJob)
        } catch {
            AppLogger.error(
                "Restore pending saves failed",
                category: .saving,
                metadata: ["error": error.localizedDescription]
            )
            state = .failed(HomeErrorPresenter.error(
                title: String(localized: "Restore failed"),
                summary: String(localized: "The app could not restore pending save jobs."),
                recovery: String(localized: "Open the completed output again or retry the save from the pending queue."),
                error: error
            ))
        }
    }

    func retryPendingSave() {
        guard let job = nextPendingSaveJobForAction else {
            return
        }
        requestSaveDestinationIfNeeded(for: job)
    }

    func saveCurrentPendingOutput() {
        if state.completedTemporaryOutput != nil {
            saveCompletedTemporaryOutput()
            return
        }
        retryPendingSave()
    }

    func saveCompletedTemporaryOutput() {
        guard let output = state.completedTemporaryOutput else {
            AppLogger.warning("Save requested without completed temporary output", category: .saving)
            return
        }
        AppLogger.info(
            "Save completed temporary output requested",
            category: .saving,
            metadata: [
                "source": output.sourceName,
                "plan": output.planID.uuidString
            ]
        )
        let job = PendingSaveJob(sourceName: output.sourceName, state: output.pendingSaveState)
        requestSaveDestinationIfNeeded(for: job)
    }

    func savePendingJob(
        _ job: PendingSaveJob,
        conflictResolution: PendingSaveConflictResolution = .saveAsUnique
    ) {
        guard !state.isBusy else {
            AppLogger.warning(
                "Save pending job ignored because state is busy",
                category: .saving,
                metadata: ["source": job.sourceName]
            )
            return
        }

        AppLogger.info(
            "Save pending job started",
            category: .saving,
            metadata: [
                "source": job.sourceName,
                "id": job.state.id.uuidString,
                "destination": "\(job.state.saveDestination)",
                "rewardedAdRequired": "\(job.state.requiresRewardedAd)"
            ]
        )
        let trace = TaptionEncodingPerformanceTrace(
            name: "home_final_save",
            category: .saving,
            metadata: [
                "source": job.sourceName,
                "pendingSave": job.state.id.uuidString,
                "destination": "\(job.state.saveDestination)"
            ]
        )

        guard !job.state.requiresRewardedAd else {
            trace.finish("waiting_for_reward")
            pausePendingSaveForRewardedAd(job)
            return
        }

        activeTask?.cancel()
        markCurrentSaveItem(
            statusText: String(localized: "Saving"),
            detailText: String(localized: "Writing the output."),
            progress: completedProgressSnapshot(label: String(localized: "Saving")),
            isActive: true
        )
        state = .saving(job)

        activeTask = Task { [weak self] in
            guard let self else {
                return
            }
            var workingJob = job

            do {
                EncoderRequestInbox.shared.report(.saving, plan:workingJob.state.planID)
                try await Task.sleep(nanoseconds: 300_000_000)
                markCurrentSaveItem(
                    statusText: String(localized: "Saving"),
                    detailText: String(localized: "Writing the output."),
                    progress: completedProgressSnapshot(label: String(localized: "Saving")),
                    isActive: true
                )
                state = .saving(workingJob)

                workingJob.saveGateMessage = nil

                if conflictResolution == .saveAsUnique {
                    trace.mark("pending_save_state_update_start")
                    try await environment.pendingSaveStore.savePendingState(workingJob.state)
                    trace.mark("pending_save_state_updated")
                    updatePendingSaveJob(workingJob)
                }

                trace.mark("finalize_save_start")
                let savedURL = try await finalizeSave(
                    for: workingJob.state,
                    conflictResolution: conflictResolution
                )
                trace.mark("finalize_save_complete", metadata: ["saved": savedURL.lastPathComponent])
                await finishPendingSaveJob(workingJob, savedURL: savedURL)
                trace.finish("completed", metadata: ["saved": savedURL.lastPathComponent])
            } catch is CancellationError {
                EncoderRequestInbox.shared.report(.pendingSave, plan:workingJob.state.planID)
                await completeBackgroundSaveLease(planID: workingJob.state.planID)
                AppLogger.warning(
                    "Save pending job cancelled; pending state retained",
                    category: .saving,
                    metadata: [
                        "source": workingJob.sourceName,
                        "rewardedAdRequired": "\(workingJob.state.requiresRewardedAd)"
                    ]
                )
                markCurrentSaveItem(
                    statusText: String(localized: "Pending Save"),
                    detailText: String(localized: "Save can be retried without another ad."),
                    progress: completedProgressSnapshot(label: String(localized: "Pending Save")),
                    isActive: true
                )
                state = .pendingSave(workingJob)
                activeTask = nil
                trace.finish("cancelled")
            } catch TaptionFinalSaveConflictError.destinationAlreadyExists(let existingURL) {
                AppLogger.warning(
                    "Final save destination exists; retrying with unique name",
                    category: .saving,
                    metadata: [
                        "source": workingJob.sourceName,
                        "existing": existingURL.lastPathComponent,
                        "rewardedAdRequired": "\(workingJob.state.requiresRewardedAd)"
                    ]
                )
                state = .pendingSave(workingJob)
                activeTask = nil
                trace.finish("retry_unique", metadata: ["existing": existingURL.lastPathComponent])
                savePendingJob(workingJob, conflictResolution: .saveAsUnique)
            } catch {
                if workingJob.state.saveDestination == .sourceFolder,
                   isFileProviderWritePermissionDenied(error) {
                    let routedJob = reroutePendingSaveToInternalOutput(workingJob, reason: error.localizedDescription)
                    try? await environment.pendingSaveStore.savePendingState(routedJob.state)
                    updatePendingSaveJob(routedJob)
                    AppLogger.warning(
                        "Final save rerouted to in-app output folder",
                        category: .saving,
                        metadata: [
                            "source": routedJob.sourceName,
                            "error": error.localizedDescription,
                            "final": routedJob.state.finalOutputURL?.lastPathComponent ?? "none"
                        ]
                    )
                    markCurrentSaveItem(
                        statusText: String(localized: "Saving"),
                        detailText: routedJob.saveGateMessage,
                        progress: completedProgressSnapshot(label: String(localized: "Saving")),
                        isActive: true
                    )
                    state = .pendingSave(routedJob)
                    activeTask = nil
                    trace.finish("rerouted_internal_output", metadata: ["error": error.localizedDescription])
                    savePendingJob(routedJob, conflictResolution: .saveAsUnique)
                    return
                }

                EncoderRequestInbox.shared.report(.saveFailed, plan:workingJob.state.planID)
                let failure = TaptionSaveFailurePresenter.presentation(
                    for: error,
                    saveDestination: workingJob.state.saveDestination,
                    requiresRewardedAd: workingJob.state.requiresRewardedAd
                )
                logCodecBenchmarkProbeTerminalIfNeeded(
                    status: "save_failed",
                    sourceName: workingJob.sourceName,
                    errorMessage: error.localizedDescription
                )
                AppLogger.error(
                    "Save pending job failed",
                    category: .saving,
                    metadata: [
                        "source": workingJob.sourceName,
                        "cause": failure.cause,
                        "action": failure.action,
                        "diagnostic": failure.diagnostic,
                        "rewardedAdRequired": "\(workingJob.state.requiresRewardedAd)"
                    ]
                )
                markCurrentSaveItem(
                    statusText: String(localized: "Failed"),
                    detailText: failure.cardMessage,
                    progress: nil,
                    isActive: false
                )
                state = .failed(HomeEncodingError(
                    title: String(localized: "Save failed"),
                    message: failure.displayMessage
                ))
                // Without this the Lock Screen keeps showing "Saving" until Reset.
                endEncodingActivity(statusText: String(localized: "Save failed"), fractionCompleted: 1)
                if folderBatch != nil {
                    // The output stays in the pending queue for a retry, so the batch can't
                    // continue past it. Say so instead of stopping silently.
                    folderBatch?.stopMessage = "Stopped because \(workingJob.sourceName) could not be saved."
                }
                await completeBackgroundSaveLease(planID: workingJob.state.planID)
                activeTask = nil
                trace.finish("failed", metadata: ["error": error.localizedDescription])
            }
        }
    }

    func pausePendingSaveForRewardedAd(_ job: PendingSaveJob) {
        var waitingJob = job
        waitingJob.saveGateMessage = String(localized: "Watch a rewarded ad to save this completed video.")
        updatePendingSaveJob(waitingJob)
        persistPendingSaveState(waitingJob.state)
        markCurrentSaveItem(
            statusText: String(localized: "Watch Ad to Save"),
            detailText: waitingJob.saveGateMessage,
            progress: completedProgressSnapshot(label: String(localized: "Ready to Save")),
            isActive: true
        )
        state = .pendingSave(waitingJob)
        activeTask = nil
        Task { @MainActor [weak self] in
            await self?.refreshRewardedAdState(startPollingIfNeeded: true)
        }
    }

    /// `prompt` waits for the ad to close, because an ad presented over the alert leaves it broken.
    /// It is dropped when the screen has moved on meanwhile.
    func requestSessionEndAd(reason: SessionEndAdReason, thenOffer prompt: SavedFolderPrompt? = nil) {
        guard !LifetimeUnlock.isActive, AdAvailability.isAllowed else {
            if let prompt { savedFolderPrompt = prompt }
            return
        }
        AppLogger.info(
            "Session end ad requested",
            category: .ads,
            metadata: ["reason": reason.rawValue]
        )
        let offeredState = state
        Task { [weak self, environment] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            await environment.sessionEndAdProvider.showSessionEndAd(reason: reason)
            guard let self, let prompt, self.state == offeredState else { return }
            self.savedFolderPrompt = prompt
        }
    }

    func beginEncodingAdSuppressionIfNeeded() {
        guard !isEncodingAdSuppressed else {
            return
        }
        isEncodingAdSuppressed = true
        AdMobBootstrapper.beginFullScreenAdSuppression(reason: "encoding")
    }

    func endEncodingAdSuppressionIfNeeded() {
        guard isEncodingAdSuppressed else {
            return
        }
        isEncodingAdSuppressed = false
        AdMobBootstrapper.endFullScreenAdSuppression(reason: "encoding")
    }

    @discardableResult
    func requestSaveDestinationIfNeeded(for job: PendingSaveJob) -> Bool {
        let routedJob = applySelectedFolderBatchDestination(to: job)
        #if DEBUG
        if debugBenchmarkAllowsFreeEncoding, debugCodecProbeID != nil {
            let internalJob = reroutePendingSaveToInternalOutput(
                routedJob,
                reason: "debug codec probe"
            )
            persistPendingSaveState(internalJob.state)
            updatePendingSaveJob(internalJob)
            state = .pendingSave(internalJob)
            activeTask = nil
            AppLogger.info(
                "Debug codec probe output save started",
                category: .saving,
                metadata: [
                    "probeID": debugCodecProbeID ?? "none",
                    "source": internalJob.sourceName,
                    "final": internalJob.state.finalOutputURL?.lastPathComponent ?? "none"
                ]
            )
            savePendingJob(internalJob)
            return !internalJob.state.requiresRewardedAd
        }
        #endif
        if routedJob.state.saveDestinationWasChosen == true {
            updatePendingSaveJob(routedJob)
            state = .pendingSave(routedJob)
            if routedJob.state.saveDestination == .sourceFolder,
               routedJob.state.finalOutputURL == nil {
                let internalJob = reroutePendingSaveToInternalOutput(
                    routedJob,
                    reason: "missing restored final output path"
                )
                persistPendingSaveState(internalJob.state)
                updatePendingSaveJob(internalJob)
                state = .pendingSave(internalJob)
                activeTask = nil
                savePendingJob(internalJob)
                return !internalJob.state.requiresRewardedAd
            }
            savePendingJob(routedJob)
            return !routedJob.state.requiresRewardedAd
        }

        pendingSaveDestinationPrompt = PendingSaveDestinationPrompt(job: routedJob)
        updatePendingSaveJob(routedJob)
        markCurrentSaveItem(
            statusText: String(localized: "Choose Save Location"),
            detailText: String(localized: "Choose Album or Folder before saving."),
            progress: completedProgressSnapshot(label: String(localized: "Ready to Save")),
            isActive: true
        )
        state = .pendingSave(routedJob)
        activeTask = nil
        AppLogger.info(
            "Pending save destination prompt opened",
            category: .saving,
            metadata: [
                "source": routedJob.sourceName,
                "id": routedJob.id.uuidString
            ]
        )
        return false
    }

    /// Notes that the video converted from the merged file is saved. The file itself stays until the
    /// finished row that plays from it is gone.
    func markMergedInputSaved(job: PendingSaveJob) {
        guard mergedSource != nil, mergedInputSaveJobID == job.id else { return }
        isMergedInputSaved = true
    }

    /// Deletes the merged intermediate once its video is saved and no finished row needs it any more.
    func removeSavedMergedInput() {
        guard isMergedInputSaved, let mergedSource else { return }
        try? FileManager.default.removeItem(at: mergedSource.mergedURL)
        VideoMerger.removeEmptyRunDirectory(for: mergedSource.mergedURL)
        self.mergedSource = nil
        mergedInputSaveJobID = nil
        isMergedInputSaved = false
        AppLogger.info("Merged intermediate removed after save", category: .saving)
    }

    func finishPendingSaveJob(
        _ job: PendingSaveJob,
        savedURL: URL
    ) async {
        let completedOutputURL = finalizedOutputURL(savedURL: savedURL, for: job.state)
        let metadataURL: URL
        if FileManager.default.fileExists(atPath: job.state.temporaryOutputURL.path) {
            metadataURL = job.state.temporaryOutputURL
        } else {
            metadataURL = completedOutputURL
        }
        let completedFileSize = fileSizeInBytes(at: metadataURL) ?? fileSizeInBytes(at: completedOutputURL)
        let completedSaveDetail = completedSaveDetailMessage(
            savedURL: completedOutputURL,
            fileSizeBytes: completedFileSize
        )

        do {
            try await environment.pendingSaveStore.removePendingState(id: job.state.id)
        } catch {
            AppLogger.error(
                "Pending save state removal failed after save",
                category: .saving,
                metadata: [
                    "source": job.sourceName,
                    "error": error.localizedDescription
                ]
            )
        }
        try? removeTemporaryOutput(for: job.state)
        markMergedInputSaved(job: job)
        removePendingSaveJob(id: job.id)
        AppLogger.info(
            "Final save completed",
            category: .saving,
            metadata: [
                "file": completedOutputURL.lastPathComponent,
                "size": fileSizeText(completedFileSize)
            ]
        )
        logCodecBenchmarkProbeTerminalIfNeeded(
            status: "saved",
            sourceName: job.sourceName,
            outputURL: completedOutputURL
        )
        markCurrentSaveItem(
            statusText: String(localized: "Save Complete"),
            detailText: nil,
            progress: completedProgressSnapshot(label: String(localized: "Save Complete")),
            isActive: false
        )
        await completeBackgroundSaveLease(planID: job.state.planID)

        if folderBatch != nil {
            // Cleared before the next item starts: its preparation takes the handle, and Cancel needs it.
            activeTask = nil
            if handleFolderItemEncoded() { return }
        }

        EncoderRequestInbox.shared.report(.applied, plan:job.state.planID)
        let displayName = completedOutputURL.lastPathComponent
        let destination = destinationDescription(for: job.state)
        keepFinishedSingleVideoRow(savedName: displayName)
        // With no finished row to play from the merged file, it can go now.
        if lastBatchFileCards.isEmpty { removeSavedMergedInput() }
        state = .completed(SavedOutput(
            displayName: displayName,
            destinationDescription: destination,
            detailOverride: completedSaveDetail,
            fileSizeBytes: completedFileSize
        ))
        let folderPrompt = makeSavedFolderPrompt(
            fileName: displayName,
            savedURL: completedOutputURL,
            saveDestination: job.state.saveDestination
        )
        endEncodingActivity(statusText: String(localized: "Save Complete"), fractionCompleted: 1)
        stopSecurityScopedAccess()
        activeTask = nil
        // A save the user just watched a rewarded ad for is not followed by another full-screen ad.
        if job.state.requiresRewardedAd {
            savedFolderPrompt = folderPrompt
        } else {
            requestSessionEndAd(reason: .completedSave, thenOffer: folderPrompt)
        }
    }

    /// A single saved video stays on Home as a one-row finished list, keyed by its source like every
    /// queue row, so tapping, playing, checking and deleting it work as they do after a batch. Its
    /// name is the saved file's. Without a prepared source (a save restored after relaunch) the plain
    /// completed card is shown instead.
    func keepFinishedSingleVideoRow(savedName: String) {
        guard folderBatch == nil, let review = currentReview else { return }
        let url = review.source.url
        lastBatchFileCards = [EncodingFileCardSnapshot(
            id: url.absoluteString,
            fileName: savedName,
            sourceKind: review.source.kind,
            thumbnailSourceURL: url,
            videoInfo: review.videoInfo,
            statusText: String(localized: "Save Complete"),
            detailText: nil,
            progress: completedProgressSnapshot(label: String(localized: "Save Complete")),
            isActive: false,
            isSelected: true,
            isEnabled: true,
            isPreviewable: isPreviewableInCurrentBuild(asset: review.job.asset)
        )]
        var context = singleFilePreviewContext ?? SingleFilePreviewContext(
            initialURL: url, fileURLs: [url], queuedURLs: [])
        if singleFilePreviewContext == nil { context.sourceKind = review.source.kind }
        if !context.fileURLs.contains(url) { context.fileURLs.append(url) }
        context.queuedURLs = []
        finishedBatchPreview = (context, securityScopedAccess.urls)
    }

    func completeBackgroundSaveLease(planID: UUID) async {
        guard activeBackgroundSavePlanIDs.remove(planID) != nil else {
            return
        }
        await environment.backgroundCoordinator.endBackgroundEncoding(planID: planID)
        AppLogger.info(
            "Background encoding lease completed after save handling",
            category: .encoding,
            metadata: ["plan": planID.uuidString]
        )
    }

    func saveGateMessage(for decision: AdGateDecision) -> String {
        switch decision {
        case .allowed:
            return String(localized: "Saving can continue.")
        case .unavailable:
            return String(localized: "The save is temporarily unavailable. Try Save again in a moment.")
        case .skipped:
            return String(localized: "The save was skipped.")
        }
    }
}
