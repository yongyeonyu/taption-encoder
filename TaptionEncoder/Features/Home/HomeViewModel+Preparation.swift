import Foundation

@MainActor
extension HomeViewModel {
    func inspectVideoReusingCache(
        at url: URL,
        preinspectedAsset: TaptionVideoAsset? = nil
    ) async throws -> (asset: TaptionVideoAsset, reusedCache: Bool) {
        try await sourceDownloader.ensureLocalVideo(at: url)
        try Task.checkCancellation()
        let fingerprint = mediaFingerprint(for: url)
        let canValidateFingerprint = fingerprint.fileSize != nil
            || fingerprint.modificationDate != nil
            || fingerprint.creationDate != nil
            || fingerprint.contentIdentifier != nil

        if canValidateFingerprint,
           let preinspectedAsset,
           preinspectedAsset.fingerprint == fingerprint {
            inspectedMediaCache.store(preinspectedAsset, for: url)
            AppLogger.info(
                "Media inspection reused preinspected asset",
                category: .mediaInspection,
                metadata: ["name": url.lastPathComponent]
            )
            return (preinspectedAsset, true)
        }

        if canValidateFingerprint,
           let cachedAsset = inspectedMediaCache.asset(for: url, currentFingerprint: fingerprint) {
            AppLogger.info(
                "Media inspection reused cached asset",
                category: .mediaInspection,
                metadata: ["name": url.lastPathComponent]
            )
            return (cachedAsset, true)
        }

        let asset = try await environment.videoCoreServices.inspector.inspectVideo(at: url)
        try Task.checkCancellation()
        if canValidateFingerprint {
            inspectedMediaCache.store(asset, for: url)
        }
        return (asset, false)
    }

    func mediaFingerprint(for url: URL) -> TaptionMediaFingerprint {
        guard let values = try? url.resourceValues(forKeys: [
            .fileSizeKey,
            .creationDateKey,
            .contentModificationDateKey
        ]) else {
            return TaptionMediaFingerprint()
        }

        return TaptionMediaFingerprint(
            fileSize: values.fileSize.map(Int64.init),
            creationDate: values.creationDate,
            modificationDate: values.contentModificationDate,
            contentIdentifier: nil
        )
    }

    /// The caller's intent for a preparation run, bundled so the stage helpers below can share it
    /// without repeating four flags in every signature.
    /// Tests only: restores the old "open the player as soon as a video is added" behaviour, so the
    /// playlist and folder-access tests can keep driving the player. The app never sets it.
    nonisolated(unsafe) static var presentsPreviewAfterAddingForTesting = false

    struct PreparationRequest {
        let autoStartAfterPrepare: Bool
        /// Prepares for playback (lighter inspection). Does not by itself open the player.
        let autoOpenPreviewAfterPrepare: Bool
        /// Opens the player when ready. Off for every way of adding a video: playback starts only
        /// when the user taps play.
        let presentsPreviewAfterPrepare: Bool
        let deferEncodingPreparationUntilStart: Bool
        let allowsBusyState: Bool
    }

    /// What the inspection stage hands to the gates and to the ready stage.
    struct PreparedEncodingJobResult {
        let job: TaptionPreparedEncodingJob
        let isPlaybackOnlyPreparation: Bool
    }

    /// The outcome of the checks that sit between job preparation and the ready state.
    enum PreparationGateResult {
        /// Every check passed; preparation can move on to building the review.
        case proceed
        /// A check already put the UI into a terminal state; the task must stop here.
        case stopped
    }

    func prepareEncodingFlow(
        source: HomeSelectedSource,
        autoStartAfterPrepare: Bool = false,
        autoOpenPreviewAfterPrepare: Bool = false,
        presentsPreviewAfterPrepare: Bool? = nil,
        deferEncodingPreparationUntilStart: Bool = false,
        allowsBusyState: Bool = false,
        preinspectedAsset: TaptionVideoAsset? = nil
    ) {
        let request = PreparationRequest(
            autoStartAfterPrepare: autoStartAfterPrepare,
            autoOpenPreviewAfterPrepare: autoOpenPreviewAfterPrepare,
            presentsPreviewAfterPrepare: presentsPreviewAfterPrepare ?? autoOpenPreviewAfterPrepare,
            deferEncodingPreparationUntilStart: deferEncodingPreparationUntilStart,
            allowsBusyState: allowsBusyState
        )
        guard let preparationID = beginPreparation(source: source, request: request) else {
            return
        }

        activeTask = Task { [weak self] in
            guard let self else {
                return
            }
            defer {
                if preparationOperationID == preparationID {
                    preparationOperationID = nil
                }
            }
            let trace = TaptionEncodingPerformanceTrace(
                name: "home_prepare_encoding",
                category: .encoding,
                metadata: [
                    "name": source.displayName,
                    "kind": source.kind.rawValue,
                    "autoStart": "\(autoStartAfterPrepare)"
                ]
            )

            do {
                let prepared = try await inspectAndBuildJob(
                    source: source,
                    request: request,
                    preinspectedAsset: preinspectedAsset,
                    preparationID: preparationID,
                    trace: trace
                )
                let gate = try runPreparationGates(
                    prepared,
                    source: source,
                    preparationID: preparationID,
                    trace: trace
                )
                guard gate == .proceed else {
                    return
                }
                finishPreparation(
                    prepared,
                    source: source,
                    request: request,
                    trace: trace
                )
            } catch is CancellationError {
                handlePreparationCancellation(
                    source: source,
                    preparationID: preparationID,
                    trace: trace
                )
            } catch TaptionVideoCoreError.insufficientStorage(let requiredBytes, let availableBytes) {
                handlePreparationStorageFailure(
                    requiredBytes: requiredBytes,
                    availableBytes: availableBytes,
                    source: source,
                    preparationID: preparationID,
                    trace: trace
                )
            } catch let error as TaptionVideoCoreError {
                handlePreparationFailure(
                    error,
                    source: source,
                    preparationID: preparationID,
                    trace: trace,
                    logMessage: "Prepare encoding failed with TaptionVideoCoreError"
                )
            } catch {
                handlePreparationFailure(
                    error,
                    source: source,
                    preparationID: preparationID,
                    trace: trace,
                    logMessage: "Prepare encoding failed"
                )
            }
        }
    }

    /// Validates that a preparation may start and puts the UI into the importing state.
    /// Returns the operation identifier the task must check against, or `nil` when another flow
    /// owns the screen and the request was rejected.
    func beginPreparation(
        source: HomeSelectedSource,
        request: PreparationRequest
    ) -> UUID? {
        guard state.canSelectSource || request.autoStartAfterPrepare || request.allowsBusyState else {
            AppLogger.warning(
                "Prepare encoding ignored because state is busy",
                category: .encoding,
                metadata: [
                    "name": source.displayName,
                    "autoStart": "\(request.autoStartAfterPrepare)",
                    "allowsBusyState": "\(request.allowsBusyState)"
                ]
            )
            return nil
        }

        invalidateEncodingStart()
        let preparationID = UUID()
        preparationOperationID = preparationID
        AppLogger.info(
            "Prepare encoding started",
            category: .encoding,
            metadata: [
                "name": source.displayName,
                "kind": source.kind.rawValue,
                "autoStart": "\(request.autoStartAfterPrepare)"
            ]
        )
        activeTask?.cancel()
        markBatchItem(
            source.url,
            statusText: String(localized: "Importing"),
            detailText: String(localized: "Opening the selected video."),
            progress: nil,
            isActive: true
        )
        state = .importing(source)
        return preparationID
    }

    /// Inspects the source and builds the encoding job, which is the only stage that touches
    /// the media layer. Everything after this point works on an already prepared job.
    func inspectAndBuildJob(
        source: HomeSelectedSource,
        request: PreparationRequest,
        preinspectedAsset: TaptionVideoAsset?,
        preparationID: UUID,
        trace: TaptionEncodingPerformanceTrace
    ) async throws -> PreparedEncodingJobResult {
        try checkPreparationOperation(preparationID)
        markBatchItem(
            source.url,
            statusText: String(localized: "Inspecting"),
            detailText: String(localized: "Reading codec and track details."),
            progress: nil,
            isActive: true
        )
        state = .inspecting(source)

        trace.mark("inspection_start")
        let inspected = try await inspectVideoReusingCache(
            at: source.url,
            preinspectedAsset: preinspectedAsset
        )
        try checkPreparationOperation(preparationID)
        let asset = inspected.asset
        trace.mark(
            "inspection_complete",
            metadata: [
                "cacheHit": "\(inspected.reusedCache)",
                "codec": asset.videoTrack?.codec.rawValue ?? "unknown",
                "audioTracks": "\(asset.audioTracks.count)"
            ]
        )
        guard asset.videoTrack != nil else {
            throw TaptionVideoCoreError.noVideoTrack
        }

        let temporaryOutputURL = makeTemporaryOutputURL(for: source)
        let core = TaptionVideoCore(services: environment.videoCoreServices)
        let savePolicy = defaultSavePolicy(for: source)
        let isPlaybackOnlyPreparation = (request.autoOpenPreviewAfterPrepare || request.deferEncodingPreparationUntilStart)
            && !request.autoStartAfterPrepare
            && isPreviewableInCurrentBuild(asset: asset)
        var job: TaptionPreparedEncodingJob
        if isPlaybackOnlyPreparation {
            let plan = TaptionEncodingPlanner.makeSingleAssetPlan(
                asset: asset,
                sourceURL: source.url,
                temporaryOutputURL: temporaryOutputURL,
                outputPolicy: selectedOutput.outputPolicy(for: asset),
                preferredMode: .automatic,
                savePolicy: savePolicy
            )
            job = TaptionPreparedEncodingJob(
                asset: asset,
                plan: plan,
                routeSelection: TaptionCodecRoutePlanner.selectRoute(
                    for: asset,
                    outputCodec: selectedOutput.videoCodec,
                    requestedMode: .automatic
                ),
                storageRequirement: TaptionStorageRequirement(
                    estimatedOutputBytes: plan.estimatedOutputBytes ?? 0,
                    requiredWorkingBytes: 0
                )
            )
            trace.mark("playback_prepared_storage_deferred")
        } else {
            job = try await core.prepareSingleAssetJob(
                asset: asset,
                sourceURL: source.url,
                temporaryOutputURL: temporaryOutputURL,
                outputPolicy: selectedOutput.outputPolicy(for: asset),
                preferredMode: .automatic,
                savePolicy: savePolicy
            )
        }
        try checkPreparationOperation(preparationID)
        trace.mark(
            "job_prepared",
            metadata: [
                "plan": job.plan.id.uuidString,
                "route": job.routeSelection.route.displayName,
                "executionKind": job.routeSelection.executionKind.rawValue
            ]
        )
        if source.kind == .photos {
            job.plan.finalOutputURL = nil
        }
        applySelectedFolderBatchDestination(to: &job, source: source)
        if let mergedSource, source.url.standardizedFileURL == mergedSource.mergedURL.standardizedFileURL,
           let fileName = job.plan.finalOutputURL?.lastPathComponent {
            job.plan.finalOutputURL = mergedSource.outputFolderURL.appendingPathComponent(fileName)
        }
        // Cut copies and merged files sit in temporary folders the app empties, and an output saved beside one
        // would be deleted with it.
        if let plannedURL = job.plan.finalOutputURL, Self.isInDisposableFolder(plannedURL) {
            job.plan.finalOutputURL = TaptionEncoderStorageLocations.exportedVideosDirectoryURL
                .appendingPathComponent(plannedURL.lastPathComponent)
        }
        AppLogger.info(
            "Prepare encoding job created",
            category: .mediaInspection,
            metadata: [
                "name": source.displayName,
                "codec": job.asset.videoTrack?.codec.displayName ?? "unknown",
                "container": job.asset.container.defaultFileExtension,
                "plan": job.plan.id.uuidString,
                "temporary": temporaryOutputURL.lastPathComponent
            ]
        )
        return PreparedEncodingJobResult(
            job: job,
            isPlaybackOnlyPreparation: isPlaybackOnlyPreparation
        )
    }

    /// Runs the storage check UI and both blocking checks. A `.stopped` result means the caller
    /// must return immediately: the terminal state has already been published.
    func runPreparationGates(
        _ prepared: PreparedEncodingJobResult,
        source: HomeSelectedSource,
        preparationID: UUID,
        trace: TaptionEncodingPerformanceTrace
    ) throws -> PreparationGateResult {
        let job = prepared.job
        let isPlaybackOnlyPreparation = prepared.isPlaybackOnlyPreparation
        try checkPreparationOperation(preparationID)
        if !isPlaybackOnlyPreparation {
            markBatchItem(
                source.url,
                statusText: String(localized: "Checking Storage"),
                detailText: String(localized: "Confirming temporary and final output space."),
                progress: nil,
                isActive: true
            )
            state = .storageChecking(source)
            trace.mark(
                "storage_checked",
                metadata: [
                    "requiredBytes": "\(job.storageRequirement.requiredWorkingBytes)",
                    "availableBytes": job.storageRequirement.availableBytes.map(String.init) ?? "unknown",
                    "hasEnoughSpace": "\(job.storageRequirement.hasEnoughSpace)"
                ]
            )
        }

        let canEncodeSelectedOutput = job.routeSelection.isEncodableNow && selectedOutput.isImplementedNow
        guard isPlaybackOnlyPreparation || canEncodeSelectedOutput else {
            let detail = selectedOutput.isImplementedNow
                ? job.routeSelection.reason
                : "\(selectedOutput.implementationState.rawValue) output path is not executable in this build."
            AppLogger.error(
                "Prepare encoding blocked due to unsupported route/output",
                category: .encoding,
                metadata: [
                    "name": source.displayName,
                    "route": job.routeSelection.route.displayName,
                    "output": selectedOutput.summary,
                    "routeSelection": job.routeSelection.support.rawValue,
                    "state": selectedOutput.implementationState.rawValue
                ]
            )
            markBatchItem(
                source.url,
                statusText: String(localized: "Blocked"),
                detailText: detail,
                progress: nil,
                isActive: false
            )
            if handleFolderItemFailure(
                source: source,
                errorMessage: detail
            ) {
                trace.finish("blocked", metadata: ["reason": detail])
                return .stopped
            }
            state = .failed(HomeEncodingError(
                title: String(localized: "Encoding blocked"),
                message: detail
            ))
            trace.finish("blocked", metadata: ["reason": detail])
            activeTask = nil
            stopSecurityScopedAccess()
            requestSessionEndAd(reason: .failedEncoding)
            return .stopped
        }

        guard isPlaybackOnlyPreparation || job.storageRequirement.hasEnoughSpace else {
            AppLogger.error(
                "Storage check blocked encoding",
                category: .storage,
                metadata: [
                    "name": source.displayName,
                    "required": "\(job.storageRequirement.requiredWorkingBytes)",
                    "available": job.storageRequirement.availableBytes.map(String.init) ?? "unknown"
                ]
            )
            let storageMessage = storageWarningMessage(
                requiredBytes: job.storageRequirement.requiredWorkingBytes,
                availableBytes: job.storageRequirement.availableBytes
            )
            markBatchItem(
                source.url,
                statusText: String(localized: "Blocked"),
                detailText: storageMessage,
                progress: nil,
                isActive: false
            )
            if handleFolderItemFailure(
                source: source,
                errorMessage: storageMessage
            ) {
                trace.finish("storage_blocked", metadata: ["reason": storageMessage])
                return .stopped
            }
            state = .storageBlocked(StorageIssue(
                requiredBytes: job.storageRequirement.requiredWorkingBytes,
                availableBytes: job.storageRequirement.availableBytes,
                message: storageMessage
            ))
            trace.finish("storage_blocked", metadata: ["reason": storageMessage])
            activeTask = nil
            return .stopped
        }

        return .proceed
    }

    /// Publishes the review and hands control to the start or preview step.
    func finishPreparation(
        _ prepared: PreparedEncodingJobResult,
        source: HomeSelectedSource,
        request: PreparationRequest,
        trace: TaptionEncodingPerformanceTrace
    ) {
        let job = prepared.job
        let review = PreparedEncodingReview(
            source: source,
            job: job,
            videoInfo: makeLoadedVideoInfo(source: source, job: job),
            folderQueue: folderBatch?.snapshot(currentFileName: source.displayName),
            requiresEncodingPreparation: prepared.isPlaybackOnlyPreparation
        )
        currentReview = review
        AppLogger.info(
            "Prepare encoding ready",
            category: .encoding,
            metadata: [
                "name": source.displayName,
                "plan": job.plan.id.uuidString
            ]
        )
        markBatchItem(
            source.url,
            asset: job.asset,
            videoInfo: review.videoInfo,
            statusText: review.videoInfo.readinessStatusText,
            detailText: review.videoInfo.readinessDetailText,
            progress: nil,
            isActive: true,
            isEnabled: review.videoInfo.isRouteEncodable,
            isPreviewable: isPreviewableInCurrentBuild(asset: job.asset)
        )

        activeTask = nil
        state = .readyToStart(review)
        if request.autoStartAfterPrepare {
            trace.finish("ready_auto_start")
            requestEncodingStart(
                for: review,
                autoResumeAfterStarEarn: true
            )
        } else {
            if let batch = folderBatch {
                folderBatch = applyFolderStarBudget(to: batch)
            }
            state = .readyToStart(review)
            trace.finish("ready")
            if request.autoOpenPreviewAfterPrepare,
               request.presentsPreviewAfterPrepare || Self.presentsPreviewAfterAddingForTesting {
                openPreviewAfterImportIfAvailable(for: review)
            }
        }
    }

    func handlePreparationCancellation(
        source: HomeSelectedSource,
        preparationID: UUID,
        trace: TaptionEncodingPerformanceTrace
    ) {
        guard preparationOperationID == preparationID else {
            trace.finish("superseded")
            return
        }
        AppLogger.warning(
            "Prepare encoding cancelled",
            category: .encoding,
            metadata: ["name": source.displayName]
        )
        markBatchItem(
            source.url,
            statusText: String(localized: "Cancelled"),
            detailText: String(localized: "The encoding job was cancelled."),
            progress: nil,
            isActive: false
        )
        state = .cancelled
        activeTask = nil
        currentReview = nil
        folderBatch = nil
        stopSecurityScopedAccess()
        requestSessionEndAd(reason: .cancelledEncoding)
        trace.finish("cancelled")
    }

    func handlePreparationStorageFailure(
        requiredBytes: Int64,
        availableBytes: Int64?,
        source: HomeSelectedSource,
        preparationID: UUID,
        trace: TaptionEncodingPerformanceTrace
    ) {
        guard preparationOperationID == preparationID else {
            trace.finish("superseded")
            return
        }
        let storageMessage = storageWarningMessage(
            requiredBytes: requiredBytes,
            availableBytes: availableBytes
        )
        logCodecBenchmarkProbeTerminalIfNeeded(
            status: "prepare_failed",
            sourceName: source.displayName,
            errorMessage: storageMessage
        )
        AppLogger.error(
            "Prepare encoding blocked due to insufficient storage",
            category: .storage,
            metadata: [
                "name": source.displayName,
                "required": "\(requiredBytes)",
                "available": availableBytes.map(String.init) ?? "unknown"
            ]
        )
        markBatchItem(
            source.url,
            statusText: String(localized: "Blocked"),
            detailText: storageMessage,
            progress: nil,
            isActive: false
        )
        if handleFolderItemFailure(source: source, errorMessage: storageMessage) {
            trace.finish("storage_blocked", metadata: ["reason": storageMessage])
            return
        }
        state = .storageBlocked(StorageIssue(
            requiredBytes: requiredBytes,
            availableBytes: availableBytes,
            message: storageMessage
        ))
        trace.finish("storage_blocked", metadata: ["reason": storageMessage])
        activeTask = nil
    }

    /// Shared by the typed and the untyped failure paths, which differed only in their log line.
    func handlePreparationFailure(
        _ error: Error,
        source: HomeSelectedSource,
        preparationID: UUID,
        trace: TaptionEncodingPerformanceTrace,
        logMessage: String
    ) {
        guard preparationOperationID == preparationID else {
            trace.finish("superseded")
            return
        }
        logCodecBenchmarkProbeTerminalIfNeeded(
            status: "prepare_failed",
            sourceName: source.displayName,
            errorMessage: error.localizedDescription
        )
        AppLogger.error(
            logMessage,
            category: .encoding,
            metadata: [
                "name": source.displayName,
                "error": error.localizedDescription
            ]
        )
        let failure = HomeErrorPresenter.error(
            title: String(localized: "Encoding failed"),
            summary: String(localized: "The app could not prepare this video for encoding."),
            recovery: String(localized: "Choose another source or output setting, then try again."),
            error: error
        )
        let cardDetail = HomeErrorPresenter.cardDetail(
            summary: String(localized: "The app could not prepare this video for encoding."),
            recovery: String(localized: "Choose another source or output setting, then try again."),
            error: error
        )
        markBatchItem(
            source.url,
            statusText: String(localized: "Failed"),
            detailText: cardDetail,
            progress: nil,
            isActive: false
        )
        if handleFolderItemFailure(source: source, errorMessage: cardDetail) {
            trace.finish("failed", metadata: ["error": error.localizedDescription])
            return
        }
        state = .failed(failure)
        activeTask = nil
        stopSecurityScopedAccess()
        requestSessionEndAd(reason: .failedEncoding)
        trace.finish("failed", metadata: ["error": error.localizedDescription])
    }

    func checkPreparationOperation(_ operationID: UUID) throws {
        try Task.checkCancellation()
        guard preparationOperationID == operationID else { throw CancellationError() }
    }
}
