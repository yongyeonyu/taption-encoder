import Foundation

@MainActor
extension HomeViewModel {
    var pendingSaveRecoveryJob: PendingSaveJob? {
        if let job = state.pendingSaveJob {
            return job
        }
        if case .failed = state {
            return pendingSaveQueue.first
        }
        return nil
    }

    var fileCardSnapshots: [EncodingFileCardSnapshot] {
        let cards = baseFileCardSnapshots
        let batchURLs = folderBatch.map { batch in
            Dictionary(batch.fileURLs.map { ($0.absoluteString, $0) }, uniquingKeysWith: { first, _ in first })
        }
        // Not while anything is encoding or saving: a trim is read when an item starts, and an edit mid-run
        // would land on some items of the run and not others.
        let canEditTrims = !state.isBusy && !isStartingEncoding && cutPreparation == nil
        return cards.map { card in
            var card = card
            let url = batchURLs.map { $0[card.id] } ?? standaloneTrimSourceURL(forCardID: card.id)
            guard let url else { return card }
            if let cuts = sourceCuts[url] {
                card.trimmedDuration = cuts.keptDuration
                card.keptCutCount = cuts.keptSegmentCount
            }
            card.canTrim = canEditTrims && card.isInteractable && !isFinishedBatchItem(url)
            return card
        }
    }

    var baseFileCardSnapshots: [EncodingFileCardSnapshot] {
        if let folderBatch {
            return folderBatch.cardSnapshots()
        }

        if !pendingSaveQueue.isEmpty,
           pendingSaveRecoveryJob != nil {
            return pendingSaveQueueCardSnapshots()
        }

        switch state {
        case .completed(_) where !lastBatchFileCards.isEmpty:
            return lastBatchFileCards
        case .importing(let source):
            return [fileCard(
                source: source,
                statusText: String(localized: "Importing"),
                detailText: String(localized: "Opening the selected video."),
                progress: nil,
                isActive: true,
                isSelected: true,
                isEnabled: true
            )]
        case .inspecting(let source):
            return [fileCard(
                source: source,
                statusText: String(localized: "Inspecting"),
                detailText: String(localized: "Reading codec and track details."),
                progress: nil,
                isActive: true,
                isSelected: true,
                isEnabled: true
            )]
        case .storageChecking(let source):
            return [fileCard(
                source: source,
                statusText: String(localized: "Checking Storage"),
                detailText: String(localized: "Confirming temporary and final output space."),
                progress: nil,
                isActive: true,
                isSelected: true,
                isEnabled: true
            )]
        case .readyToStart(let review):
            return [fileCard(
                source: review.source,
                videoInfo: review.videoInfo,
                statusText: review.videoInfo.readinessStatusText,
                detailText: review.videoInfo.readinessDetailText,
                progress: nil,
                isActive: true,
                isSelected: true,
                isEnabled: review.videoInfo.isRouteEncodable,
                isPreviewable: isPreviewableInCurrentBuild(asset: review.job.asset)
            )]
        case .encoding(let progress):
            if let currentReview {
                return [fileCard(
                    source: currentReview.source,
                    videoInfo: currentReview.videoInfo,
                    statusText: progress.stageTitle,
                    detailText: progress.backendLabel,
                    progress: progress,
                    isActive: true,
                    isSelected: true,
                    isEnabled: true,
                    isPreviewable: isPreviewableInCurrentBuild(asset: currentReview.job.asset)
                )]
            }
            return []
        case .waitingForReward(let output):
            return [fileCard(
                sourceName: output.sourceName,
                sourceKind: currentReview?.source.kind ?? .files,
                thumbnailSourceURL: currentReview?.source.url,
                videoInfo: currentReview?.videoInfo,
                statusText: String(localized: "Waiting to Save"),
                detailText: String(localized: "Ready to save the encoded video."),
                progress: completedProgressSnapshot(label: codecPathTitle(mode: output.usedEncoderMode)),
                isActive: true,
                isSelected: true,
                isEnabled: true,
                isPreviewable: currentReview.map { isPreviewableInCurrentBuild(asset: $0.job.asset) } ?? false
            )]
        case .saving(let job):
            return [fileCard(
                sourceName: job.sourceName,
                sourceKind: currentReview?.source.kind ?? .files,
                thumbnailSourceURL: currentReview?.source.url,
                videoInfo: currentReview?.videoInfo,
                statusText: String(localized: "Saving"),
                detailText: String(localized: "Writing the completed H.265 output."),
                progress: completedProgressSnapshot(label: String(localized: "Saving")),
                isActive: true,
                isSelected: true,
                isEnabled: true,
                isPreviewable: currentReview.map { isPreviewableInCurrentBuild(asset: $0.job.asset) } ?? false
            )]
        case .pendingSave(let job):
            let requiresRewardedAd = job.state.requiresRewardedAd
            return [fileCard(
                sourceName: job.sourceName,
                sourceKind: currentReview?.source.kind ?? .files,
                thumbnailSourceURL: currentReview?.source.url,
                videoInfo: currentReview?.videoInfo,
                statusText: requiresRewardedAd ? String(localized: "Watch Ad to Save") : String(localized: "Pending Save"),
                detailText: job.saveGateMessage ?? (
                    requiresRewardedAd
                        ? String(localized: "Watch a rewarded ad to save this completed video.")
                        : String(localized: "This output can be saved without re-encoding.")
                ),
                progress: completedProgressSnapshot(label: requiresRewardedAd ? String(localized: "Ready to Save") : String(localized: "Pending Save")),
                isActive: true,
                isSelected: true,
                isEnabled: true,
                isPreviewable: currentReview.map { isPreviewableInCurrentBuild(asset: $0.job.asset) } ?? false
            )]
        case .completed(let output):
            return [fileCard(
                sourceName: output.displayName,
                sourceKind: .files,
                videoInfo: nil,
                statusText: String(localized: "Save Complete"),
                detailText: nil,
                progress: completedProgressSnapshot(label: String(localized: "Save Complete")),
                isActive: false,
                isSelected: true,
                isMultiSelected: standaloneSelectedQueueIDs.contains(output.displayName),
                isEnabled: true
            )]
        case .failed(let error):
            return [fileCard(
                sourceName: currentReview?.source.displayName ?? "Import",
                sourceKind: currentReview?.source.kind ?? .files,
                videoInfo: nil,
                statusText: String(localized: "Failed"),
                detailText: error.message,
                progress: nil,
                isActive: false,
                isSelected: true,
                isEnabled: false
            )]
        case .cancelled:
            return [fileCard(
                sourceName: String(localized: "Encoding"),
                sourceKind: .files,
                videoInfo: nil,
                statusText: String(localized: "Cancelled"),
                detailText: String(localized: "The encoding job was cancelled."),
                progress: nil,
                isActive: false,
                isSelected: true,
                isEnabled: false
            )]
        case .idle, .storageBlocked, .cancelling:
            return []
        }
    }

    var folderPreviewFileSnapshots: [EncodingFileCardSnapshot] {
        guard folderPreviewContext != nil else {
            return []
        }
        return folderBatch?.cardSnapshots() ?? []
    }

    func fileCard(
        source: HomeSelectedSource,
        videoInfo: LoadedVideoInfo? = nil,
        statusText: String,
        detailText: String?,
        progress: EncodingProgressSnapshot?,
        isActive: Bool,
        isSelected: Bool,
        isEnabled: Bool,
        isPreviewable: Bool = false
    ) -> EncodingFileCardSnapshot {
        fileCard(
            sourceName: source.displayName,
            sourceKind: source.kind,
            thumbnailSourceURL: source.url,
            videoInfo: videoInfo,
            statusText: statusText,
            detailText: detailText,
            progress: progress,
            isActive: isActive,
            isSelected: isSelected,
            isMultiSelected: standaloneQueueIsSelected(source),
            isEnabled: isEnabled,
            isPreviewable: isPreviewable
        )
    }

    func fileCard(
        sourceName: String,
        sourceKind: HomeSourceKind,
        thumbnailSourceURL: URL? = nil,
        videoInfo: LoadedVideoInfo?,
        statusText: String,
        detailText: String?,
        progress: EncodingProgressSnapshot?,
        isActive: Bool,
        isSelected: Bool,
        isMultiSelected: Bool = false,
        isEnabled: Bool,
        isPreviewable: Bool = false
    ) -> EncodingFileCardSnapshot {
        EncodingFileCardSnapshot(
            id: sourceName,
            fileName: sourceName,
            sourceKind: sourceKind,
            thumbnailSourceURL: thumbnailSourceURL,
            videoInfo: videoInfo,
            statusText: statusText,
            detailText: detailText,
            progress: progress,
            isActive: isActive,
            isSelected: isSelected,
            isMultiSelected: isMultiSelected,
            isEnabled: isEnabled,
            isPreviewable: isPreviewable
        )
    }

    func standaloneQueueIsSelected(_ source: HomeSelectedSource) -> Bool {
        standaloneSelectedQueueIDs.contains(source.displayName)
            || standaloneSelectedQueueIDs.contains(source.url.absoluteString)
            || standaloneSelectedQueueIDs.contains(source.id.uuidString)
    }

    func completedProgressSnapshot(label: String) -> EncodingProgressSnapshot {
        EncodingProgressSnapshot(
            stage: .completed,
            fractionCompleted: 1,
            elapsedTime: 0,
            estimatedRemainingTime: 0,
            backendLabel: label,
            outputSummary: currentReview?.videoInfo.outputSummary
        )
    }

    func makeLoadedVideoInfo(
        source: HomeSelectedSource,
        job: TaptionPreparedEncodingJob
    ) -> LoadedVideoInfo {
        makeLoadedVideoInfo(
            source: source,
            asset: job.asset,
            outputName: job.plan.finalOutputURL?.lastPathComponent ?? outputName(for: source),
            routeSelection: job.routeSelection
        )
    }

    func makeLoadedVideoInfo(
        source: HomeSelectedSource,
        asset: TaptionVideoAsset,
        outputName: String,
        routeSelection: TaptionCodecRouteSelection? = nil
    ) -> LoadedVideoInfo {
        LoadedVideoInfoFactory.make(source: source, asset: asset, outputName: outputName,
                                    selectedOutput: selectedOutput, routeSelection: routeSelection)
    }

    func outputName(for source: HomeSelectedSource) -> String {
        let baseName = source.kind == .photos
            ? URL(fileURLWithPath: source.displayName).deletingPathExtension().lastPathComponent
            : source.url.deletingPathExtension().lastPathComponent
        return baseName
            + environment.configuration.outputSuffix
            + "."
            + selectedOutput.container.defaultFileExtension
    }

    func fileSizeText(_ bytes: Int64?) -> String { MediaDisplayFormatting.byteCount(bytes) }

    func formattedByteCount(_ bytes: Int64) -> String { MediaDisplayFormatting.byteCount(bytes) }

    func finalizedOutputURL(
        savedURL: URL,
        for state: TaptionPendingSaveState
    ) -> URL {
        guard state.saveDestination == .sourceFolder,
              let finalOutputURL = state.finalOutputURL else {
            return savedURL
        }
        if savedURL.standardizedFileURL == finalOutputURL.standardizedFileURL
            || savedURL.lastPathComponent == finalOutputURL.lastPathComponent {
            return finalOutputURL
        }
        return savedURL
    }

    func fileSizeInBytes(at url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let fileSize = values.fileSize else {
            return nil
        }
        return Int64(fileSize)
    }

    func storageWarningMessage(
        requiredBytes: Int64,
        availableBytes: Int64?
    ) -> String {
        let requiredText = formattedByteCount(requiredBytes)
        let availableText = availableBytes.map(formattedByteCount) ?? String(localized: "unknown")
        return String(localized: "Low space. Need \(requiredText) free. Available \(availableText).")
    }
}
