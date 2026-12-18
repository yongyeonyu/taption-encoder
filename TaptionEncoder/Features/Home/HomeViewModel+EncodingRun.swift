import Foundation

@MainActor
extension HomeViewModel {
    /// The values computed before the encode task starts, so the task body stays about the work.
    struct EncodingStartContext {
        let optimizationProfile: TaptionEncodingOptimizationProfile
        let trace: TaptionEncodingPerformanceTrace
    }

    func startEncoding(review: PreparedEncodingReview, allowsBusyState: Bool = false) {
        guard let context = beginEncodingStart(review: review, allowsBusyState: allowsBusyState) else {
            return
        }

        let runID = UUID()
        encodingStoppedBySystem = false
        activeEncodingRun = ActiveEncodingRun(id: runID, review: review)
        activeTask = Task(priority: taskPriority(for: context.optimizationProfile)) { [weak self] in
            guard let self else {
                return
            }

            let core = TaptionVideoCore(services: environment.videoCoreServices)
            var retainedBackgroundPlanID: UUID?
            var job = review.job
            if let cuts = self.sourceCuts[review.source.url] {
                // Splitting and deleting are Pro. An edit made while Pro and kept after the unlock went away
                // (a refund) falls back to its start and end handles.
                let allowed = LifetimeUnlock.isActive ? cuts : cuts.collapsedToTrim()
                job.plan.sourceKeptRanges = allowed.joinedRanges()
            }
            do {
                let result = try await core.encodePreparedJob(
                    job,
                    backgroundTaskCompletionPolicy: .callerManaged,
                    progress: makeEncodingProgressHandler(
                        review: review,
                        runID: runID,
                        trace: context.trace
                    )
                )
                // Claimed before anything else can throw, so the failure paths below still release
                // the background lease for a plan that already started.
                retainedBackgroundPlanID = result.planID
                try await finishEncoding(
                    result,
                    review: review,
                    runID: runID,
                    optimizationProfile: context.optimizationProfile,
                    trace: context.trace
                )
                retainedBackgroundPlanID = nil
            } catch is CancellationError {
                await handleEncodingCancellation(
                    review: review,
                    runID: runID,
                    retainedBackgroundPlanID: retainedBackgroundPlanID,
                    trace: context.trace
                )
            } catch let error as TaptionVideoCoreError {
                await handleEncodingTaskFailure(
                    error,
                    review: review,
                    runID: runID,
                    retainedBackgroundPlanID: retainedBackgroundPlanID,
                    trace: context.trace,
                    logMessage: "Encoding task failed with TaptionVideoCoreError"
                )
            } catch {
                await handleEncodingTaskFailure(
                    error,
                    review: review,
                    runID: runID,
                    retainedBackgroundPlanID: retainedBackgroundPlanID,
                    trace: context.trace,
                    logMessage: "Encoding task failed"
                )
            }
        }
    }

    /// Validates the request, publishes the queued state and starts resource monitoring.
    /// Returns `nil` when another flow owns the screen.
    func beginEncodingStart(
        review: PreparedEncodingReview,
        allowsBusyState: Bool
    ) -> EncodingStartContext? {
        guard allowsBusyState || !state.isBusy else {
            AppLogger.warning(
                "Start encoding ignored because state is busy",
                category: .encoding,
                metadata: ["name": review.source.displayName]
            )
            return nil
        }

        let optimizationProfile = encodingOptimizationProfile(for: review)
        AppLogger.info(
            "Encoding task started",
            category: .encoding,
            metadata: [
                "name": review.source.displayName,
                "plan": review.job.plan.id.uuidString,
                "optimizationProfile": optimizationProfile.rawValue
            ]
        )
        activeTask?.cancel()
        stopResourceMonitoring()
        currentReview = review
        deferredBatteryStopReason = nil
        beginEncodingAdSuppressionIfNeeded()
        let trace = TaptionEncodingPerformanceTrace(
            name: "home_encode_flow",
            category: .encoding,
            metadata: [
                "name": review.source.displayName,
                "plan": review.job.plan.id.uuidString,
                "route": review.job.plan.codecRoute?.displayName ?? "unknown",
                "optimizationProfile": optimizationProfile.rawValue
            ]
        )
        let initialProgress = EncodingProgressSnapshot(
            stage: .queued,
            fractionCompleted: 0,
            elapsedTime: 0,
            estimatedRemainingTime: nil,
            backendLabel: review.videoInfo.codecPathTitle,
            outputSummary: review.videoInfo.outputSummary
        )
        markBatchItem(
            review.source.url,
            videoInfo: review.videoInfo,
            statusText: initialProgress.stageTitle,
            detailText: initialProgress.backendLabel,
            progress: initialProgress,
            isActive: true
        )
        EncoderRequestInbox.shared.start(review.source, settings:selectedOutput, plan:review.job.plan.id, single:folderBatch == nil && review.folderQueue == nil)
        state = .encoding(initialProgress)
        startEncodingActivity(for: review, progress: initialProgress)
        startResourceMonitoring(sampleIntervalNanoseconds: optimizationProfile.resourceSampleIntervalNanoseconds)
        return EncodingStartContext(
            optimizationProfile: optimizationProfile,
            trace: trace
        )
    }

    /// Builds the progress closure. It owns the throttle state the inline version captured, so the
    /// encode call site stays readable and the first-progress lock keeps its single instance.
    func makeEncodingProgressHandler(
        review: PreparedEncodingReview,
        runID: UUID,
        trace: TaptionEncodingPerformanceTrace
    ) -> (TaptionEncodingProgress) -> Void {
        var lastLoggedProgressBucket = -1
        let firstProgressLock = NSLock()
        var didMarkFirstProgress = false
        return { [weak self] progress in
            let shouldMarkFirstProgress: Bool = {
                firstProgressLock.lock()
                defer {
                    firstProgressLock.unlock()
                }
                guard !didMarkFirstProgress else {
                    return false
                }
                didMarkFirstProgress = true
                return true
            }()
            if shouldMarkFirstProgress {
                trace.mark(
                    "first_progress",
                    metadata: [
                        "stage": progress.stage.rawValue,
                        "fraction": String(format: "%.3f", progress.fractionCompleted)
                    ]
                )
            }
            Task { @MainActor [weak self] in
                // Updates are queued hops; one can land after Cancel or after the job ended.
                // Applying it then would bring back the Cancel button or strand the screen.
                guard let self,
                      case .encoding = self.state,
                      self.activeEncodingRun?.id == runID,
                      self.currentReview?.job.plan.id == review.job.plan.id else {
                    return
                }
                let bucket = Int((progress.fractionCompleted * 10).rounded(.down))
                if bucket != lastLoggedProgressBucket || progress.stage == .waitingForSaveGate {
                    lastLoggedProgressBucket = bucket
                    AppLogger.debug(
                        "Encoding progress",
                        category: .encoding,
                        metadata: [
                            "name": review.source.displayName,
                            "stage": progress.stage.rawValue,
                            "fraction": String(format: "%.3f", progress.fractionCompleted)
                        ]
                    )
                }
                let snapshot = self.encodingProgressSnapshot(
                    from: progress,
                    sourceName: review.source.displayName
                )
                self.captureDeferredBatteryStopIfNeeded()
                self.markBatchItem(
                    review.source.url,
                    videoInfo: review.videoInfo,
                    statusText: snapshot.stageTitle,
                    detailText: snapshot.backendLabel,
                    progress: snapshot,
                    isActive: true
                )
                EncoderRequestInbox.shared.progress(snapshot.fractionCompleted, plan:review.job.plan.id)
                self.state = .encoding(snapshot)
                self.updateEncodingActivity(for: review, progress: snapshot)
            }
        }
    }

    /// Turns a completed encode into a pending save. The caller owns the background plan id and
    /// clears it only after this returns, so a throw in here still releases the lease.
    func finishEncoding(
        _ result: TaptionEncodingResult,
        review: PreparedEncodingReview,
        runID: UUID,
        optimizationProfile: TaptionEncodingOptimizationProfile,
        trace: TaptionEncodingPerformanceTrace
    ) async throws {
        activeBackgroundSavePlanIDs.insert(result.planID)

        if Task.isCancelled || activeEncodingRun?.id != runID {
            // The core already persisted this output as a pending save. Drop it, or the
            // cancelled job comes back as a pending save on the next launch.
            await discardCancelledResult(result)
            throw CancellationError()
        }
        trace.mark(
            "encode_completed",
            metadata: [
                "mode": result.usedMode.rawValue,
                "backend": result.usedBackend.rawValue,
                "optimizationProfile": optimizationProfile.rawValue
            ]
        )

        guard let pendingState = result.pendingSaveState else {
            throw TaptionVideoCoreError.missingTemporaryOutputURL
        }
        let restorablePendingState = await pendingSaveStateWithAccessBookmark(
            pendingState,
            source: review.source
        )
        // Cancel can arrive during the wait above. The video must then not be saved after all.
        if Task.isCancelled || activeEncodingRun?.id != runID {
            await discardCancelledResult(result)
            throw CancellationError()
        }

        let completedProgress = completedProgressSnapshot(label: codecPathTitle(mode: result.usedMode))
        AppLogger.info(
            "Encoding completed and queued for final save",
            category: .encoding,
            metadata: [
                "name": review.source.displayName,
                "plan": result.planID.uuidString,
                "mode": result.usedMode.rawValue,
                "backend": result.usedBackend.rawValue,
                "temporary": result.temporaryOutputURL.lastPathComponent,
                "temporaryBytes": fileSizeInBytes(at: result.temporaryOutputURL).map(String.init) ?? "unknown",
                "optimizationProfile": optimizationProfile.rawValue
            ]
        )
        logCodecBenchmarkProbeCompletionIfNeeded(
            sourceName: review.source.displayName,
            result: result,
            optimizationProfile: optimizationProfile
        )
        clearActiveStarCharge(for: review)
        let pendingJob = PendingSaveJob(
            sourceName: review.source.displayName,
            state: restorablePendingState
        )
        stopResourceMonitoring()
        endEncodingAdSuppressionIfNeeded()
        enqueuePendingSaveJob(pendingJob)
        if let mergedSource,
           review.source.url.standardizedFileURL == mergedSource.mergedURL.standardizedFileURL {
            mergedInputSaveJobID = pendingJob.id
        }
        markBatchItem(
            review.source.url,
            videoInfo: review.videoInfo,
            statusText: String(localized: "Saving"),
            detailText: codecPathDetail(mode: result.usedMode, backend: result.usedBackend),
            progress: completedProgress,
            isActive: true
        )
        updateEncodingActivity(
            for: review,
            progress: completedProgress,
            statusText: restorablePendingState.requiresRewardedAd
                ? String(localized: "Ready to save")
                : String(localized: "Saving")
        )
        if restorablePendingState.requiresRewardedAd && folderBatch == nil {
            endEncodingActivity(statusText: String(localized: "Ready to save"), fractionCompleted: 1)
        }
        activeTask = nil
        activeEncodingRun = nil
        EncoderRequestInbox.shared.report(.pendingSave, plan:result.planID)
        state = .pendingSave(pendingJob)
        trace.finish("pending_save_started", metadata: ["pendingSave": pendingJob.id.uuidString])
        let didStartImmediateSave = requestSaveDestinationIfNeeded(for: pendingJob)
        if !didStartImmediateSave {
            await completeBackgroundSaveLease(planID: result.planID)
        }
    }

    func discardCancelledResult(_ result: TaptionEncodingResult) async {
        if let pendingState = result.pendingSaveState {
            do {
                try await environment.pendingSaveStore.removePendingState(id: pendingState.id)
            } catch {
                AppLogger.warning(
                    "Cancelled encode's pending save could not be removed",
                    category: .encoding,
                    metadata: ["error": error.localizedDescription]
                )
            }
        }
        try? FileManager.default.removeItem(at: result.temporaryOutputURL)
    }

    func handleEncodingCancellation(
        review: PreparedEncodingReview,
        runID: UUID,
        retainedBackgroundPlanID: UUID?,
        trace: TaptionEncodingPerformanceTrace
    ) async {
        if let retainedBackgroundPlanID {
            await completeBackgroundSaveLease(planID: retainedBackgroundPlanID)
        }
        guard activeEncodingRun?.id == runID else {
            AppLogger.warning(
                "A conversion that no longer owns the screen ended",
                category: .encoding,
                metadata: ["name": review.source.displayName]
            )
            trace.finish("cancelled_late")
            return
        }
        AppLogger.warning(
            "Encoding task cancelled",
            category: .encoding,
            metadata: ["name": review.source.displayName]
        )
        finishCancelledEncodingRun(review: review)
        trace.finish("cancelled")
    }

    /// Leaves the screen in the cancelled state. Shared by the task that ends after Cancel and by the watchdog
    /// that stops waiting for it.
    func finishCancelledEncodingRun(review: PreparedEncodingReview) {
        activeEncodingRun = nil
        stopResourceMonitoring()
        endEncodingAdSuppressionIfNeeded()
        // Cancel is the user's choice and keeps the Star spent; a stop by the system returns it.
        if encodingStoppedBySystem {
            refundActiveStarChargeIfNeeded(for: review)
        } else {
            clearActiveStarCharge(for: review)
        }
        encodingStoppedBySystem = false
        markBatchItem(
            review.source.url,
            videoInfo: review.videoInfo,
            statusText: String(localized: "Cancelled"),
            detailText: String(localized: "The encoding job was cancelled."),
            progress: nil,
            isActive: false
        )
        EncoderRequestInbox.shared.report(.cancelled, plan:review.job.plan.id)
        state = .cancelled
        endEncodingActivity(statusText: String(localized: "Cancelled"), fractionCompleted: lastEncodingActivitySnapshot?.fractionCompleted ?? 0)
        activeTask = nil
        currentReview = nil
        folderBatch = nil
        stopSecurityScopedAccess()
        requestSessionEndAd(reason: .cancelledEncoding)
    }

    /// Shared by the typed and the untyped failure paths, which differed only in their log line.
    func handleEncodingTaskFailure(
        _ error: Error,
        review: PreparedEncodingReview,
        runID: UUID,
        retainedBackgroundPlanID: UUID?,
        trace: TaptionEncodingPerformanceTrace,
        logMessage: String
    ) async {
        if let retainedBackgroundPlanID {
            await completeBackgroundSaveLease(planID: retainedBackgroundPlanID)
        }
        guard activeEncodingRun?.id == runID else {
            AppLogger.warning(
                "A conversion that no longer owns the screen failed",
                category: .encoding,
                metadata: ["name": review.source.displayName, "error": error.localizedDescription]
            )
            trace.finish("failed_late", metadata: ["error": error.localizedDescription])
            return
        }
        activeEncodingRun = nil
        logCodecBenchmarkProbeTerminalIfNeeded(
            status: "encode_failed",
            sourceName: review.source.displayName,
            errorMessage: error.localizedDescription
        )
        AppLogger.error(
            logMessage,
            category: .encoding,
            metadata: [
                "name": review.source.displayName,
                "error": error.localizedDescription
            ]
        )
        stopResourceMonitoring()
        endEncodingAdSuppressionIfNeeded()
        refundActiveStarChargeIfNeeded(for: review)
        let failure = HomeErrorPresenter.error(
            title: String(localized: "Encoding failed"),
            summary: String(localized: "The app could not finish encoding this video."),
            recovery: String(localized: "Keep the app open and try again. If it repeats, choose another source or output setting."),
            error: error
        )
        let cardDetail = HomeErrorPresenter.cardDetail(
            summary: String(localized: "The app could not finish encoding this video."),
            recovery: String(localized: "Keep the app open and try again. If it repeats, choose another source or output setting."),
            error: error
        )
        markBatchItem(
            review.source.url,
            videoInfo: review.videoInfo,
            statusText: String(localized: "Failed"),
            detailText: cardDetail,
            progress: nil,
            isActive: false
        )
        if handleFolderItemFailure(source: review.source, errorMessage: cardDetail) {
            trace.finish("failed", metadata: ["error": error.localizedDescription])
            return
        }
        EncoderRequestInbox.shared.report(.failed, plan:review.job.plan.id)
        state = .failed(failure)
        endEncodingActivity(statusText: String(localized: "Failed"), fractionCompleted: lastEncodingActivitySnapshot?.fractionCompleted ?? 0)
        activeTask = nil
        stopSecurityScopedAccess()
        requestSessionEndAd(reason: .failedEncoding)
        trace.finish("failed", metadata: ["error": error.localizedDescription])
    }
}
