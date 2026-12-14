import Foundation

@MainActor
extension HomeViewModel {
    func preflightCurrentBatchThenPrepareFirst(displayName: String) {
        guard let batch = folderBatch,
              let displayURL = batch.folderURL ?? batch.fileURLs.first else {
            AppLogger.warning("Batch preflight skipped because batch is missing", category: .folderImport)
            finishFolderBatch()
            return
        }

        AppLogger.info(
            "Batch preflight started",
            category: .folderImport,
            metadata: [
                "name": displayName,
                "count": "\(batch.totalCount)"
            ]
        )
        let source = HomeSelectedSource(
            kind: batch.sourceKind,
            displayName: displayName,
            url: displayURL
        )
        state = .inspecting(source)

        activeTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }

            do {
                try await preflightFolderBatch()
                // Cancel can land while the last item is being inspected. Without this check the
                // queue would go on to prepare the first item and undo the cancel.
                try Task.checkCancellation()
                guard folderBatch?.hasEncodableFiles == true else {
                    AppLogger.error(
                        "Batch preflight found no encodable videos for selected output",
                        category: .folderImport,
                        metadata: ["name": displayName]
                    )
                    activeTask = nil
                    state = .failed(HomeEncodingError(
                        title: String(localized: "No encodable videos"),
                        message: String(localized: "This folder does not contain videos that can be encoded to \(selectedOutput.summary) in this build.")
                    ))
                    requestSessionEndAd(reason: .failedEncoding)
                    return
                }

                activeTask = nil
                AppLogger.info("Batch preflight completed", category: .folderImport)
                prepareCurrentFolderItem(autoStartAfterPrepare: false, allowsBusyState: true)
            } catch is CancellationError {
                AppLogger.warning("Batch preflight cancelled", category: .folderImport)
                state = .cancelled
                activeTask = nil
                folderBatch = nil
                stopSecurityScopedAccess()
                requestSessionEndAd(reason: .cancelledEncoding)
            } catch {
                AppLogger.error(
                    "Batch preflight failed",
                    category: .folderImport,
                    metadata: ["error": error.localizedDescription]
                )
                activeTask = nil
                state = .failed(HomeErrorPresenter.error(
                    title: String(localized: "Folder failed"),
                    summary: String(localized: "The app could not prepare this folder queue."),
                    recovery: String(localized: "Choose the folder again from Files, then retry the queue."),
                    error: error
                ))
                requestSessionEndAd(reason: .failedEncoding)
            }
        }
    }

    func preflightFolderBatch() async throws {
        guard let batch = folderBatch else {
            return
        }

        for url in batch.fileURLs {
            try Task.checkCancellation()
            markBatchItem(
                url,
                statusText: String(localized: "Inspecting"),
                detailText: String(localized: "Reading video info."),
                progress: nil,
                isActive: false
            )
            await inspectBatchItemInfo(url: url)
        }
    }

    func inspectSelectedBatchItemInfo(url: URL) async {
        markBatchItem(
            url,
            statusText: String(localized: "Inspecting"),
            detailText: String(localized: "Reading video info."),
            progress: nil,
            isActive: false
        )
        await inspectBatchItemInfo(url: url)
    }

    func inspectBatchItemInfo(url: URL) async {
        guard let batch = folderBatch else {
            return
        }

        AppLogger.debug(
            "Batch item inspection started",
            category: .mediaInspection,
            metadata: ["name": url.lastPathComponent]
        )
        let source = HomeSelectedSource(
            kind: batch.sourceKind,
            displayName: sourceDisplayName(for: url),
            url: url
        )

        do {
            let inspected = try await inspectVideoReusingCache(at: url)
            let asset = inspected.asset
            let routeSelection = TaptionCodecRoutePlanner.selectRoute(
                for: asset,
                outputCodec: selectedOutput.videoCodec,
                requestedMode: .automatic
            )
            let info = makeLoadedVideoInfo(
                source: source,
                asset: asset,
                outputName: outputName(for: source),
                routeSelection: routeSelection
            )
            let isPreviewable = isPreviewableInCurrentBuild(asset: asset)
            guard let videoTrack = asset.videoTrack else {
                AppLogger.warning(
                    "Batch item disabled because no video track was found",
                    category: .mediaInspection,
                    metadata: ["name": url.lastPathComponent]
                )
                markBatchItem(
                    url,
                    asset: asset,
                    videoInfo: info,
                    statusText: String(localized: "No Video"),
                    detailText: String(localized: "Not supported yet. No readable video track."),
                    progress: nil,
                    isActive: false,
                    isEnabled: false,
                    isPreviewable: false
                )
                return
            }

            if info.isRouteEncodable {
                AppLogger.info(
                    "Batch item accepted for implemented codec route",
                    category: .mediaInspection,
                    metadata: [
                        "name": url.lastPathComponent,
                        "route": routeSelection.route.displayName,
                        "path": routeSelection.displayTitle
                    ]
                )
                markBatchItem(
                    url,
                    asset: asset,
                    videoInfo: info,
                    statusText: String(localized: "Queued"),
                    detailText: String(localized: "\(routeSelection.displayTitle). Ready to encode."),
                    progress: nil,
                    isActive: false,
                    isEnabled: true,
                    isPreviewable: isPreviewable
                )
            } else {
                AppLogger.info(
                    "Batch item disabled because codec route is not implemented",
                    category: .mediaInspection,
                    metadata: [
                        "name": url.lastPathComponent,
                        "codec": videoTrack.codec.displayName,
                        "route": routeSelection.route.displayName,
                        "support": routeSelection.support.rawValue
                    ]
                )
                markBatchItem(
                    url,
                    asset: asset,
                    videoInfo: info,
                    statusText: info.readinessStatusText,
                    detailText: info.readinessDetailText,
                    progress: nil,
                    isActive: false,
                    isEnabled: false,
                    isPreviewable: isPreviewable
                )
            }
        } catch {
            AppLogger.error(
                "Batch item inspection failed",
                category: .mediaInspection,
                metadata: [
                    "name": url.lastPathComponent,
                    "error": error.localizedDescription
                ]
            )
            markBatchItem(
                url,
                statusText: String(localized: "Not supported yet"),
                detailText: HomeErrorPresenter.cardDetail(
                    summary: String(localized: "This video could not be inspected."),
                    recovery: String(localized: "Keep it in the queue for preview if available, or choose another source."),
                    error: error
                ),
                progress: nil,
                isActive: false,
                isEnabled: false,
                isPreviewable: false
            )
        }
    }

    func prepareCurrentFolderItem(autoStartAfterPrepare: Bool, allowsBusyState: Bool = false) {
        guard var batch = folderBatch else {
            AppLogger.info("No current batch item remains; finishing batch", category: .folderImport)
            finishFolderBatch()
            return
        }

        // A finished item can sit after the current one once the queue was reordered. Preparing it
        // again would encode the file twice and charge a second Star. Skipping is a loop, not a
        // recursive call: a large folder of unsupported files must not grow the stack.
        while let skipped = batch.currentFileURL,
              batch.itemStates[skipped]?.isEnabled == false || batch.itemStates[skipped]?.isFinished == true
                || !batch.isInRunScope(skipped) {
            AppLogger.info(
                "Skipping disabled, finished or unchecked batch item",
                category: .folderImport,
                metadata: [
                    "name": skipped.lastPathComponent,
                    "index": "\(batch.currentIndex + 1)",
                    "total": "\(batch.totalCount)"
                ]
            )
            batch.currentIndex += 1
            folderBatch = batch
        }
        guard let url = batch.currentFileURL else {
            AppLogger.info("No current batch item remains; finishing batch", category: .folderImport)
            finishFolderBatch()
            return
        }

        AppLogger.info(
            "Preparing current batch item",
            category: .folderImport,
            metadata: [
                "name": url.lastPathComponent,
                "index": "\(batch.currentIndex + 1)",
                "total": "\(batch.totalCount)",
                "autoStart": "\(autoStartAfterPrepare)"
            ]
        )
        let source = HomeSelectedSource(
            kind: batch.sourceKind,
            displayName: sourceDisplayName(for: url),
            url: url
        )
        prepareEncodingFlow(
            source: source,
            autoStartAfterPrepare: autoStartAfterPrepare,
            autoOpenPreviewAfterPrepare: false,
            allowsBusyState: allowsBusyState,
            preinspectedAsset: batch.itemStates[url]?.asset
        )
    }

    func handleFolderItemEncoded() -> Bool {
        guard var batch = folderBatch else {
            return false
        }

        AppLogger.info(
            "Batch item encoded",
            category: .folderImport,
            metadata: [
                "encoded": "\(batch.completedCount + 1)",
                "total": "\(batch.totalCount)"
            ]
        )
        batch.completedCount += 1
        batch.markCurrentItemFinished()
        batch.currentIndex += 1
        folderBatch = batch
        updateEncodingActivityForFolderBatch(statusText: String(localized: "Saved"), batch: batch)

        if let stopReason = batchStopReasonAfterCurrentItem() {
            batch.stopMessage = stopReason.batchStopMessage
            batch = batchWithRemainingItemsStopped(batch, reason: stopReason)
            folderBatch = batch
            updateEncodingActivityForFolderBatch(statusText: String(localized: "Stopped"), batch: batch)
            finishFolderBatch()
            return true
        }

        guard batch.hasRemainingFiles else {
            finishFolderBatch()
            return true
        }

        activeTask = nil
        prepareCurrentFolderItem(autoStartAfterPrepare: true)
        return true
    }

    func handleFolderItemFailure(source: HomeSelectedSource, errorMessage: String) -> Bool {
        guard var batch = folderBatch else {
            return false
        }

        AppLogger.error(
            "Batch item failed",
            category: .folderImport,
            metadata: [
                "name": source.displayName,
                "error": errorMessage
            ]
        )
        batch.failedCount += 1
        batch.markCurrentItemFinished()
        batch.currentIndex += 1
        batch.lastFailureMessage = "\(source.displayName): \(errorMessage)"
        folderBatch = batch
        updateEncodingActivityForFolderBatch(statusText: String(localized: "Failed"), batch: batch)

        if let stopReason = batchStopReasonAfterCurrentItem() {
            batch.stopMessage = stopReason.batchStopMessage
            batch = batchWithRemainingItemsStopped(batch, reason: stopReason)
            folderBatch = batch
            updateEncodingActivityForFolderBatch(statusText: String(localized: "Stopped"), batch: batch)
            finishFolderBatch()
            return true
        }

        guard batch.hasRemainingFiles else {
            finishFolderBatch()
            return true
        }

        activeTask = nil
        prepareCurrentFolderItem(autoStartAfterPrepare: true)
        return true
    }

    func finishFolderBatch() {
        guard let batch = folderBatch else {
            return
        }
        let completedFolderPrompt = makeSavedFolderPrompt(for: batch)

        AppLogger.info(
            "Batch finished",
            category: .folderImport,
            metadata: [
                "folder": batch.folderName,
                "completed": "\(batch.completedCount)",
                "failed": "\(batch.failedCount)",
                "total": "\(batch.totalCount)"
            ]
        )
        lastBatchFileCards = batch.cardSnapshots()
        var finishedContext = singleFilePreviewContext ?? SingleFilePreviewContext(
            initialURL: batch.fileURLs.first ?? batch.folderURL ?? URL(fileURLWithPath: "/"),
            fileURLs: batch.fileURLs, queuedURLs: [])
        if singleFilePreviewContext == nil {
            finishedContext.sourceKind = batch.sourceKind
            finishedContext.sourceName = batch.folderName
            finishedContext.items = batch.itemStates
        }
        finishedContext.queuedURLs = []
        finishedBatchPreview = batch.fileURLs.isEmpty ? nil : (finishedContext, securityScopedAccess.urls)
        folderBatch = nil
        currentReview = nil
        resetMultiFileEncodingDecision()
        activeTask = nil
        stopResourceMonitoring()
        endEncodingAdSuppressionIfNeeded()
        var folderPrompt: SavedFolderPrompt?
        if let nextPendingJob = pendingSaveQueue.first {
            state = .pendingSave(nextPendingJob)
        } else {
            state = .completed(SavedOutput(
                displayName: batch.stopMessage == nil
                    ? String(localized: "Folder complete")
                    : String(localized: "Folder stopped"),
                destinationDescription: batch.folderName,
                detailOverride: folderCompletionMessage(for: batch)
            ))
            folderPrompt = completedFolderPrompt
        }
        endEncodingActivity(
            statusText: batch.stopMessage == nil
                ? String(localized: "Folder complete")
                : String(localized: "Folder stopped"),
            fractionCompleted: finalFolderActivityFraction(for: batch)
        )
        stopSecurityScopedAccess()
        if batch.failedCount > 0 {
            requestSessionEndAd(reason: .failedEncoding, thenOffer: folderPrompt)
        } else if batch.completedCount > 0, pendingSaveQueue.isEmpty {
            requestSessionEndAd(reason: .completedSave, thenOffer: folderPrompt)
        } else {
            savedFolderPrompt = folderPrompt
        }
    }

    func requestEncodingStart(
        for review: PreparedEncodingReview,
        autoResumeAfterStarEarn: Bool
    ) {
        guard encodingStartOperationID == nil,
              state.preparedEncodingReview?.job.plan.id == review.job.plan.id else { return }
        let operationID = UUID()
        encodingStartOperationID = operationID
        isStartingEncoding = true
        encodingStartTask = Task { @MainActor [weak self] in
            await self?.performEncodingStart(
                for: review,
                autoResumeAfterStarEarn: autoResumeAfterStarEarn,
                operationID: operationID
            )
        }
    }

    func invalidateEncodingStart() {
        encodingStartOperationID = nil
        isStartingEncoding = false
        encodingStartTask?.cancel()
        encodingStartTask = nil
    }

    func finishEncodingStart(operationID: UUID) {
        guard encodingStartOperationID == operationID else { return }
        encodingStartOperationID = nil
        encodingStartTask = nil
        isStartingEncoding = false
    }

    func isCurrentEncodingStart(_ operationID: UUID, review: PreparedEncodingReview) -> Bool {
        !Task.isCancelled
            && encodingStartOperationID == operationID
            && state.preparedEncodingReview?.job.plan.id == review.job.plan.id
    }

    func refundAbandonedEncodingStart(for review: PreparedEncodingReview) async {
        // The debit may have committed while Reset/source replacement cancelled
        // its caller. Compensate in a fresh, non-cancelled task; never clear the
        // active charge or encoder handle belonging to a newer operation.
        owedStarCredits.append(OwedStarCredit(kind: .refund, source: review.source.displayName))
        await Task { @MainActor [weak self] in
            await self?.settleOwedStarCredits()
        }.value
    }

    func performEncodingStart(
        for review: PreparedEncodingReview,
        autoResumeAfterStarEarn: Bool,
        operationID: UUID
    ) async {
        defer { finishEncodingStart(operationID: operationID) }
        guard isCurrentEncodingStart(operationID, review: review) else { return }
        if review.requiresEncodingPreparation {
            finishEncodingStart(operationID: operationID)
            prepareEncodingFlow(
                source: review.source,
                autoStartAfterPrepare: true,
                allowsBusyState: true,
                preinspectedAsset: review.job.asset
            )
            return
        }
        AppLogger.info(
            "Start encoding requested",
            category: .encoding,
            metadata: [
                "name": review.source.displayName,
                "plan": review.job.plan.id.uuidString,
                "autoResumeAfterStarEarn": "\(autoResumeAfterStarEarn)"
            ]
        )

        if let reason = currentBatteryEncodingBlockReason() {
            blockEncodingStart(for: review, reason: reason)
            return
        }

        if LifetimeUnlock.isActive {
            AppLogger.info(
                "Encoding start skipped the Star charge because the lifetime unlock is owned",
                category: .encoding,
                metadata: ["name": review.source.displayName]
            )
            shouldAutoResumeBatchAfterStarEarn = false
            startEncoding(
                review: reviewWithSaveGate(.none, for: review),
                allowsBusyState: true
            )
            return
        }

        #if DEBUG
        if debugBenchmarkAllowsFreeEncoding {
            AppLogger.info(
                "Debug benchmark encoding start bypassed Star charge",
                category: .encoding,
                metadata: [
                    "name": review.source.displayName,
                    "plan": review.job.plan.id.uuidString,
                    "probeID": debugCodecProbeID ?? "none"
                ]
            )
            shouldAutoResumeBatchAfterStarEarn = false
            startEncoding(
                review: reviewWithSaveGate(.none, for: review),
                allowsBusyState: true
            )
            return
        }
        #endif

        let snapshot = await environment.starWalletStore.currentSnapshot()
        guard isCurrentEncodingStart(operationID, review: review) else { return }
        starWalletSnapshot = snapshot
        let requiredStarCount = estimatedStartStarCost(for: review)
        guard startStarShortage(
            required: requiredStarCount,
            available: starWalletSnapshot.balance
        ) == 0 else {
            blockEncodingStartForInsufficientStars(
                review: review,
                requiredStarCount: requiredStarCount,
                availableStarCount: starWalletSnapshot.balance
            )
            return
        }

        do {
            _ = try await environment.starWalletStore.consumeStar(
                source: review.source.displayName
            )
            guard isCurrentEncodingStart(operationID, review: review) else {
                await refundAbandonedEncodingStart(for: review)
                return
            }
            let chargedSnapshot = await environment.starWalletStore.currentSnapshot()
            guard isCurrentEncodingStart(operationID, review: review) else {
                await refundAbandonedEncodingStart(for: review)
                return
            }
            starWalletSnapshot = chargedSnapshot
            activeStarCharge = ActiveStarCharge(
                planID: review.job.plan.id,
                sourceName: review.source.displayName
            )
            shouldAutoResumeBatchAfterStarEarn = false
            startEncoding(
                review: reviewWithSaveGate(.none, for: review),
                allowsBusyState: true
            )
        } catch let error as StarWalletError {
            guard isCurrentEncodingStart(operationID, review: review) else { return }
            if case .insufficientStars = error {
                let snapshot = await environment.starWalletStore.currentSnapshot()
                guard isCurrentEncodingStart(operationID, review: review) else { return }
                starWalletSnapshot = snapshot
                blockEncodingStartForInsufficientStars(
                    review: review,
                    requiredStarCount: requiredStarCount,
                    availableStarCount: starWalletSnapshot.balance
                )
                return
            }

            AppLogger.error(
                "Unexpected star wallet error blocked encoding start",
                category: .encoding,
                metadata: [
                    "name": review.source.displayName,
                    "error": error.localizedDescription
                ]
            )
            state = .failed(HomeErrorPresenter.error(
                title: String(localized: "Star error"),
                summary: String(localized: "The app could not reserve a Star before encoding."),
                recovery: Self.starReservationRecovery,
                error: error
            ))
        } catch {
            guard isCurrentEncodingStart(operationID, review: review) else { return }
            AppLogger.error(
                "Star debit failed before encoding start",
                category: .encoding,
                metadata: [
                    "name": review.source.displayName,
                    "error": error.localizedDescription
                ]
            )
            state = .failed(HomeErrorPresenter.error(
                title: String(localized: "Star error"),
                summary: String(localized: "The app could not reserve a Star before encoding."),
                recovery: Self.starReservationRecovery,
                error: error
            ))
        }
    }

    func reviewWithSaveGate(
        _ saveGate: TaptionSaveGate,
        for review: PreparedEncodingReview
    ) -> PreparedEncodingReview {
        var updatedReview = review
        updatedReview.job.plan.savePolicy.saveGate = saveGate
        return updatedReview
    }

    func folderCompletionMessage(for batch: FolderEncodingBatch) -> String {
        var message: String
        if let stopMessage = batch.stopMessage {
            message = "Folder encoding stopped. \(batch.completedCount) of \(batch.totalCount) files were saved. \(stopMessage)"
        } else {
            message = "Folder encoding complete. \(batch.completedCount) of \(batch.totalCount) files were saved."
        }
        if batch.failedCount > 0 {
            message += " \(batch.failedCount) failed."
        }
        if let lastFailureMessage = batch.lastFailureMessage {
            message += " Last issue: \(lastFailureMessage)"
        }
        return message
    }

    func finalFolderActivityFraction(for batch: FolderEncodingBatch) -> Double {
        guard batch.stopMessage != nil else {
            return 1
        }
        return Double(min(max(batch.currentIndex, 0), batch.totalCount)) / Double(max(batch.totalCount, 1))
    }

    func batchStopReasonAfterCurrentItem() -> BatteryEncodingBlockReason? {
        let reason = deferredBatteryStopReason ?? currentBatteryEncodingBlockReason()
        deferredBatteryStopReason = nil
        return reason
    }

    func batchWithRemainingItemsStopped(
        _ batch: FolderEncodingBatch,
        reason: BatteryEncodingBlockReason
    ) -> FolderEncodingBatch {
        var updatedBatch = batch
        for url in updatedBatch.fileURLs.dropFirst(updatedBatch.currentIndex) where updatedBatch.isInRunScope(url) {
            var item = updatedBatch.itemStates[url] ?? .queued
            item.progress = nil
            item.statusText = String(localized: "Stopped")
            item.detailText = reason.batchStopMessage
            item.isActive = false
            updatedBatch.itemStates[url] = item
        }
        return updatedBatch
    }
}
