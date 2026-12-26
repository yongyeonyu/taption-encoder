import Foundation

@MainActor
extension HomeViewModel {
    func startResourceMonitoring(sampleIntervalNanoseconds: UInt64) {
        stopResourceMonitoring()
        let initialSample = resourceMonitor.sample()
        let decoratedInitialSample = runtimeWarningResourceUsage(
            initialSample,
            estimatedRemainingTime: currentEncodingEstimatedRemainingTime
        )
        latestResourceUsage = decoratedInitialSample
        updateCurrentEncodingProgressResourceUsage(decoratedInitialSample)
        let interval = max(sampleIntervalNanoseconds, 250_000_000)

        resourceMonitorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: interval)
                guard !Task.isCancelled,
                      let self else {
                    return
                }
                let sample = self.resourceMonitor.sample()
                let decoratedSample = self.runtimeWarningResourceUsage(
                    sample,
                    estimatedRemainingTime: self.currentEncodingEstimatedRemainingTime
                )
                self.latestResourceUsage = decoratedSample
                self.updateCurrentEncodingProgressResourceUsage(decoratedSample)
            }
        }
    }

    func encodingOptimizationProfile(for review: PreparedEncodingReview) -> TaptionEncodingOptimizationProfile {
        review.job.plan.outputPolicy.advancedOptions.optimizationProfile
            ?? selectedOutput.optimizationProfile
    }

    func taskPriority(for profile: TaptionEncodingOptimizationProfile) -> TaskPriority {
        switch profile {
        case .batterySaver:
            return .utility
        case .balanced:
            return .userInitiated
        case .performance:
            return .high
        }
    }

    func logCodecBenchmarkProbeCompletionIfNeeded(
        sourceName: String,
        result: TaptionEncodingResult,
        optimizationProfile: TaptionEncodingOptimizationProfile
    ) {
        #if DEBUG
        guard let probeID = debugCodecProbeID else {
            return
        }
        AppLogger.info(
            "Codec benchmark probe completed",
            category: .encoding,
            metadata: [
                "probeID": probeID,
                "source": sourceName,
                "plan": result.planID.uuidString,
                "mode": result.usedMode.rawValue,
                "backend": result.usedBackend.rawValue,
                "temporary": result.temporaryOutputURL.lastPathComponent,
                "temporaryBytes": fileSizeInBytes(at: result.temporaryOutputURL).map(String.init) ?? "unknown",
                "optimizationProfile": optimizationProfile.rawValue
            ]
        )
        #endif
    }

    func logCodecBenchmarkProbeTerminalIfNeeded(
        status: String,
        sourceName: String,
        errorMessage: String? = nil,
        outputURL: URL? = nil
    ) {
        #if DEBUG
        guard let probeID = debugCodecProbeID else {
            return
        }
        AppLogger.info(
            "Codec benchmark probe terminal",
            category: .encoding,
            metadata: [
                "probeID": probeID,
                "source": sourceName,
                "status": status,
                "error": errorMessage ?? "none",
                "output": outputURL?.lastPathComponent ?? "none",
                "outputBytes": outputURL.flatMap(fileSizeInBytes(at:)).map(String.init) ?? "unknown"
            ]
        )
        #endif
    }

    #if DEBUG
    var debugCodecProbeID: String? {
        ProcessInfo.processInfo.environment["TAPTION_CODEC_PROBE_ID"]
    }

    var debugBenchmarkAllowsFreeEncoding: Bool {
        ProcessInfo.processInfo.environment["TAPTION_DEBUG_BENCHMARK_ALLOW_FREE_ENCODING"] == "1"
    }
    #endif

    func stopResourceMonitoring() {
        resourceMonitorTask?.cancel()
        resourceMonitorTask = nil
        latestResourceUsage = nil
    }

    private func updateCurrentEncodingProgressResourceUsage(_ snapshot: EncodingResourceUsageSnapshot) {
        guard case .encoding(var progress) = state else {
            return
        }
        let decoratedSnapshot = runtimeWarningResourceUsage(
            snapshot,
            estimatedRemainingTime: progress.estimatedRemainingTime
        )
        latestResourceUsage = decoratedSnapshot
        progress.resourceUsage = decoratedSnapshot
        updateEncodingProgressState(progress)
    }

    private var currentEncodingEstimatedRemainingTime: TimeInterval? {
        guard case .encoding(let progress) = state else {
            return nil
        }
        return progress.estimatedRemainingTime
    }

    private func runtimeWarningResourceUsage(
        _ snapshot: EncodingResourceUsageSnapshot,
        estimatedRemainingTime: TimeInterval?
    ) -> EncodingResourceUsageSnapshot {
        let settings = batterySettingsProvider()
        var updatedSnapshot = snapshot
        updatedSnapshot.runtimeWarnings = EncodingRuntimeWarningEvaluator.warnings(
            resourceUsage: snapshot,
            powerSnapshot: runtimePowerSnapshot,
            batteryLimitPercent: settings.batteryLimitPercent,
            estimatedRemainingTime: estimatedRemainingTime,
            optimizationProfile: settings.optimizationProfile
        )
        return updatedSnapshot
    }

    private var runtimePowerSnapshot: EncodingRuntimePowerSnapshot {
        let snapshot = batteryPowerMonitor.currentSnapshot
        return EncodingRuntimePowerSnapshot(
            batteryPercent: snapshot.batteryPercent,
            isPowerConnected: snapshot.isPowerConnected,
            isPowerStateKnown: snapshot.isPowerStateKnown
        )
    }

    func startEncodingActivity(
        for review: PreparedEncodingReview,
        progress: EncodingProgressSnapshot
    ) {
        let snapshot = encodingActivitySnapshot(for: review, progress: progress)
        let backgroundSnapshot = backgroundSnapshot(from: snapshot)
        lastEncodingActivitySnapshot = snapshot
        Task { @MainActor [environment] in
            await environment.liveActivityCoordinator.start(snapshot: snapshot)
            await environment.backgroundCoordinator.updateBackgroundEncoding(
                planID: review.job.plan.id,
                snapshot: backgroundSnapshot
            )
        }
    }

    func updateEncodingActivity(
        for review: PreparedEncodingReview,
        progress: EncodingProgressSnapshot,
        statusText: String? = nil
    ) {
        let snapshot = encodingActivitySnapshot(
            for: review,
            progress: progress,
            statusText: statusText
        )
        let backgroundSnapshot = backgroundSnapshot(from: snapshot)
        lastEncodingActivitySnapshot = snapshot
        Task { @MainActor [environment] in
            await environment.liveActivityCoordinator.update(snapshot: snapshot)
            await environment.backgroundCoordinator.updateBackgroundEncoding(
                planID: review.job.plan.id,
                snapshot: backgroundSnapshot
            )
        }
    }

    func updateEncodingActivityForFolderBatch(
        statusText: String,
        batch: FolderEncodingBatch
    ) {
        let sessionID = activeEncodingActivitySessionID ?? UUID()
        activeEncodingActivitySessionID = sessionID
        let completedOrFailed = min(batch.completedCount + batch.failedCount, batch.totalCount)
        let fraction = Double(completedOrFailed) / Double(max(batch.totalCount, 1))
        let snapshot = TaptionEncodingActivitySnapshot(
            sessionID: sessionID.uuidString,
            statusText: statusText,
            sourceName: batch.folderName,
            mode: .folder,
            currentIndex: min(max(batch.currentIndex, 1), max(batch.totalCount, 1)),
            totalCount: batch.totalCount,
            fractionCompleted: fraction,
            elapsedSeconds: lastEncodingActivitySnapshot?.elapsedSeconds ?? 0,
            remainingSeconds: lastEncodingActivitySnapshot?.remainingSeconds,
            codecPathText: lastEncodingActivitySnapshot?.codecPathText ?? "Automatic Codec Path",
            outputText: lastEncodingActivitySnapshot?.outputText ?? selectedOutput.summary
        )
        lastEncodingActivitySnapshot = snapshot
        Task { @MainActor [environment] in
            await environment.liveActivityCoordinator.update(snapshot: snapshot)
        }
    }

    func endEncodingActivity(
        statusText: String,
        fractionCompleted: Double
    ) {
        guard var snapshot = lastEncodingActivitySnapshot else {
            cancelEncodingActivity()
            return
        }
        snapshot.statusText = statusText
        snapshot.fractionCompleted = fractionCompleted.isFinite ? min(max(fractionCompleted, 0), 1) : 0
        if snapshot.fractionCompleted >= 1 {
            snapshot.currentIndex = snapshot.totalCount
            snapshot.remainingSeconds = 0
        }
        lastEncodingActivitySnapshot = snapshot
        activeEncodingActivitySessionID = nil
        Task { @MainActor [environment] in
            await environment.liveActivityCoordinator.end(snapshot: snapshot, dismissalDelay: 12)
        }
    }

    func cancelEncodingActivity() {
        activeEncodingActivitySessionID = nil
        lastEncodingActivitySnapshot = nil
        Task { @MainActor [environment] in
            await environment.liveActivityCoordinator.cancel()
        }
    }

    private func encodingActivitySnapshot(
        for review: PreparedEncodingReview,
        progress: EncodingProgressSnapshot,
        statusText: String? = nil
    ) -> TaptionEncodingActivitySnapshot {
        let isFolder = folderBatch != nil
        let sessionID: UUID
        if isFolder {
            sessionID = activeEncodingActivitySessionID ?? UUID()
            activeEncodingActivitySessionID = sessionID
        } else {
            sessionID = review.job.plan.id
            activeEncodingActivitySessionID = sessionID
        }

        let batch = folderBatch
        return TaptionEncodingActivitySnapshot(
            sessionID: sessionID.uuidString,
            statusText: statusText ?? progress.stageTitle,
            sourceName: batch?.folderName ?? review.source.displayName,
            mode: isFolder ? .folder : .single,
            currentIndex: batch.map { min(max($0.currentIndex + 1, 1), max($0.totalCount, 1)) } ?? 1,
            totalCount: batch?.totalCount ?? 1,
            fractionCompleted: progress.fractionCompleted,
            elapsedSeconds: progress.elapsedTime,
            remainingSeconds: progress.estimatedRemainingTime,
            codecPathText: isFolder ? (review.folderQueue?.statusText ?? progress.backendLabel) : review.videoInfo.codecPathTitle,
            outputText: review.videoInfo.outputSummary
        )
    }

    private func backgroundSnapshot(
        from snapshot: TaptionEncodingActivitySnapshot
    ) -> TaptionBackgroundEncodingSnapshot {
        let state = snapshot.contentState
        return TaptionBackgroundEncodingSnapshot(
            title: snapshot.title,
            subtitle: "\(state.percentText) \(state.statusText) - \(state.sourceName)",
            fractionCompleted: snapshot.fractionCompleted
        )
    }

    func startingProgressSnapshot(for review: PreparedEncodingReview) -> EncodingProgressSnapshot {
        EncodingProgressSnapshot(
            stage: .queued,
            fractionCompleted: folderBatch == nil ? 0 : Double(folderBatch?.currentIndex ?? 0) / Double(max(folderBatch?.totalCount ?? 1, 1)),
            elapsedTime: 0,
            estimatedRemainingTime: nil,
            backendLabel: review.folderQueue?.statusText ?? "Starting Codec Path",
            outputSummary: review.videoInfo.outputSummary,
            resourceUsage: latestResourceUsage.map {
                runtimeWarningResourceUsage($0, estimatedRemainingTime: nil)
            }
        )
    }

    func encodingProgressSnapshot(
        from progress: TaptionEncodingProgress,
        sourceName: String
    ) -> EncodingProgressSnapshot {
        if let batch = folderBatch {
            let total = max(batch.totalCount, 1)
            let currentOffset = min(max(batch.currentIndex, 0), total - 1)
            let overallFraction = (Double(currentOffset) + progress.fractionCompleted) / Double(total)
            return EncodingProgressSnapshot(
                stage: progress.stage,
                fractionCompleted: overallFraction,
                elapsedTime: progress.elapsedTime,
                estimatedRemainingTime: progress.estimatedRemainingTime,
                backendLabel: batch.snapshot(currentFileName: sourceName).statusText,
                outputSummary: currentReview?.videoInfo.outputSummary,
                resourceUsage: latestResourceUsage.map {
                    runtimeWarningResourceUsage($0, estimatedRemainingTime: progress.estimatedRemainingTime)
                }
            )
        }

        return EncodingProgressSnapshot(
            stage: progress.stage,
            fractionCompleted: progress.fractionCompleted,
            elapsedTime: progress.elapsedTime,
            estimatedRemainingTime: progress.estimatedRemainingTime,
            backendLabel: currentReview?.videoInfo.codecPathTitle ?? "Automatic Codec Path",
            outputSummary: currentReview?.videoInfo.outputSummary,
            resourceUsage: latestResourceUsage.map {
                runtimeWarningResourceUsage($0, estimatedRemainingTime: progress.estimatedRemainingTime)
            }
        )
    }
}
