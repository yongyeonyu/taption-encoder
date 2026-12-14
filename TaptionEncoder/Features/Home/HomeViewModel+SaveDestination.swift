import Foundation

@MainActor
extension HomeViewModel {
    func makeTemporaryOutputURL(for source: HomeSelectedSource) -> URL {
        let baseName = source.url.deletingPathExtension().lastPathComponent
        let directoryURL = TaptionEncoderStorageLocations.pendingEncodedVideosDirectoryURL
        try? FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
        return directoryURL
            .appendingPathComponent(UUID().uuidString + "_" + baseName + environment.configuration.outputSuffix)
            .appendingPathExtension(selectedOutput.container.defaultFileExtension)
    }

    func defaultSavePolicy(for source: HomeSelectedSource) -> TaptionSavePolicy {
        let destination: TaptionSaveDestinationKind = source.kind == .photos
            ? .photosLibrary
            : .sourceFolder
        return TaptionSavePolicy(
            destination: destination,
            saveGate: .none,
            namingPolicy: TaptionOutputNamingPolicy(suffix: environment.configuration.outputSuffix),
            shouldRestorePendingSaveOnLaunch: true
        )
    }

    func rememberFolderBatchSaveDestinationIfNeeded(_ destination: TaptionSaveDestinationKind) {
        guard var batch = folderBatch else {
            return
        }
        batch.selectedSaveDestination = destination
        folderBatch = batch
    }

    func applySelectedFolderBatchDestination(
        to job: PendingSaveJob
    ) -> PendingSaveJob {
        guard let batch = folderBatch,
              let selectedSaveDestination = batch.selectedSaveDestination else {
            return job
        }

        var updatedJob = job
        updatedJob.state.saveDestination = selectedSaveDestination
        updatedJob.state.saveDestinationWasChosen = true

        switch selectedSaveDestination {
        case .photosLibrary:
            updatedJob.state.finalOutputURL = nil
        case .sourceFolder:
            if let outputFolderURL = batch.outputFolderURL,
               let finalFileName = job.state.finalOutputURL?.lastPathComponent {
                updatedJob.state.finalOutputURL = outputFolderURL.appendingPathComponent(finalFileName)
                updatedJob.state.accessBookmarkData = makeSecurityScopedBookmarkData(
                    for: outputFolderURL
                )
                pendingSaveAccessURLs[updatedJob.id] = outputFolderURL
            }
        case .temporaryOnly:
            updatedJob.state.finalOutputURL = nil
        }

        return updatedJob
    }

    func reroutePendingSaveToInternalOutput(
        _ job: PendingSaveJob,
        reason: String
    ) -> PendingSaveJob {
        var updatedJob = job
        updatedJob.state.saveDestination = .sourceFolder
        updatedJob.state.saveDestinationWasChosen = true
        updatedJob.state.accessBookmarkData = nil
        updatedJob.state.finalOutputURL = internalOutputURL(for: job)
        updatedJob.saveGateMessage = String(localized: "Saving to Taption Encoder Outputs.")
        pendingSaveAccessURLs[updatedJob.id] = TaptionEncoderStorageLocations.exportedVideosDirectoryURL
        AppLogger.info(
            "Pending save routed to in-app output folder",
            category: .saving,
            metadata: [
                "source": job.sourceName,
                "reason": reason,
                "final": updatedJob.state.finalOutputURL?.lastPathComponent ?? "none"
            ]
        )
        return updatedJob
    }

    func internalOutputURL(for job: PendingSaveJob) -> URL {
        let fileName = job.state.finalOutputURL?.lastPathComponent
            ?? URL(fileURLWithPath: job.sourceName).lastPathComponent
        let resolvedFileName = fileName.isEmpty
            ? "Taption Output.\(selectedOutput.container.defaultFileExtension)"
            : fileName
        return TaptionEncoderStorageLocations.exportedVideosDirectoryURL
            .appendingPathComponent(resolvedFileName)
    }

    func applySelectedFolderBatchDestination(
        to job: inout TaptionPreparedEncodingJob,
        source: HomeSelectedSource
    ) {
        guard source.kind == .folder,
              let batch = folderBatch,
              let selectedSaveDestination = batch.selectedSaveDestination else {
            return
        }

        job.plan.savePolicy.destination = selectedSaveDestination
        switch selectedSaveDestination {
        case .photosLibrary:
            job.plan.finalOutputURL = nil
        case .sourceFolder:
            if let outputFolderURL = batch.outputFolderURL {
                job.plan.finalOutputURL = folderBatchOutputURL(
                    for: source.url,
                    outputFolderURL: outputFolderURL,
                    container: job.plan.outputPolicy.container
                )
            }
        case .temporaryOnly:
            job.plan.finalOutputURL = nil
        }
    }

    func folderBatchOutputURL(
        for sourceURL: URL,
        outputFolderURL: URL,
        container: TaptionVideoContainer
    ) -> URL {
        outputFolderURL
            .appendingPathComponent(sourceURL.deletingPathExtension().lastPathComponent + environment.configuration.outputSuffix)
            .appendingPathExtension(container.defaultFileExtension)
    }

    func persistPendingSaveState(_ state: TaptionPendingSaveState) {
        Task { [environment] in
            do {
                try await environment.pendingSaveStore.savePendingState(state)
            } catch {
                AppLogger.error(
                    "Failed to persist pending save destination",
                    category: .saving,
                    metadata: [
                        "pendingSave": state.id.uuidString,
                        "error": error.localizedDescription
                    ]
                )
            }
        }
    }

    var selectedAssetForOutputConfiguration: TaptionVideoAsset? {
        if let asset = currentReview?.job.asset {
            return asset
        }

        guard let batch = folderBatch,
              let selectedURL = batch.selectedURL else {
            return nil
        }
        return batch.itemStates[selectedURL]?.asset
    }

    var nextPendingSaveJobForAction: PendingSaveJob? {
        if let job = state.pendingSaveJob {
            return job
        }
        if case .failed = state {
            return pendingSaveQueue.first
        }
        if case .completed = state {
            return pendingSaveQueue.first
        }
        return nil
    }

    func completedSaveDetailMessage(
        savedURL: URL,
        fileSizeBytes: Int64?
    ) -> String {
        let fileName = savedURL.lastPathComponent
        return [
            "File: \(fileName)",
            "Size: \(fileSizeText(fileSizeBytes))"
        ].joined(separator: "\n")
    }

    func makeSavedFolderPrompt(
        fileName: String,
        savedURL: URL,
        saveDestination: TaptionSaveDestinationKind
    ) -> SavedFolderPrompt? {
        switch saveDestination {
        case .sourceFolder, .temporaryOnly:
            return SavedFolderPrompt(
                fileName: fileName,
                folderURL: savedURL.deletingLastPathComponent()
            )
        case .photosLibrary:
            return nil
        }
    }

    func makeSavedFolderPrompt(for batch: FolderEncodingBatch) -> SavedFolderPrompt? {
        guard batch.completedCount > 0,
              let outputFolderURL = batch.outputFolderURL else {
            return nil
        }
        return SavedFolderPrompt(
            fileName: outputFolderURL.lastPathComponent,
            folderURL: outputFolderURL
        )
    }

    var isRefreshingPreparedSourceForOutputChange: Bool {
        guard currentReview != nil else {
            return false
        }

        switch state {
        case .importing, .inspecting, .storageChecking:
            return true
        default:
            return false
        }
    }

    func activateFolderOutputDirectory(_ url: URL) -> Bool {
        let outputFolderURL = url.standardizedFileURL
        let alreadyActive = securityScopedAccess.contains(outputFolderURL)
        securityScopedAccess.acquire(outputFolderURL)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: outputFolderURL.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            if !alreadyActive { securityScopedAccess.release(outputFolderURL) }
            return false
        }
        return true
    }

    func beginRestoredPendingSaveAccessIfNeeded(for states: [TaptionPendingSaveState]) {
        let recoveredAccessURLs = states.compactMap { state in
            resolveSecurityScopedAccessURL(from: state.accessBookmarkData).map { (state.id, $0) }
        }
        for (id, url) in recoveredAccessURLs {
            pendingSaveAccessURLs[id] = url
        }
        let urls = recoveredAccessURLs.map(\.1)
        guard !urls.isEmpty else {
            return
        }
        beginSecurityScopedAccessIfNeeded(for: urls)
    }

    func codecPathTitle(mode: TaptionEncoderMode) -> String {
        switch mode {
        case .hardware:
            return String(localized: "Codec Path: Hardware")
        case .software:
            return String(localized: "Codec Path: Software")
        case .automatic:
            return String(localized: "Codec Path: Automatic")
        }
    }

    func codecPathDetail(mode: TaptionEncoderMode, backend: TaptionEncodingBackend) -> String {
        switch (mode, backend) {
        case (.hardware, .appleVideoToolbox):
            return String(localized: "This file was converted with the device H.265 hardware encoder.")
        case (.software, .softwareVLCDecoder):
            return String(localized: "Native conversion was unavailable, so the app used the VLC-based software decode path automatically.")
        case (.software, _):
            return String(localized: "Hardware conversion was unavailable, so the app used the software fallback automatically.")
        case (.automatic, _):
            return String(localized: "The app selected the available codec path automatically.")
        case (.hardware, _):
            return String(localized: "The app selected the available hardware codec path automatically.")
        }
    }

    func beginSecurityScopedAccessIfNeeded(for url: URL) {
        beginSecurityScopedAccessIfNeeded(for: [url])
    }

    func beginSecurityScopedAccessIfNeeded(for urls: [URL]) {
        invalidateEncodingStart()
        preparationOperationID = nil
        dismissMiniPreview()
        singleFilePreviewContext = nil
        securityScopedAccess.replace(with: urls)
        AppLogger.info(
            "Security scoped access started",
            category: .fileImport,
            metadata: [
                "requested": "\(urls.count)",
                "granted": "\(securityScopedAccess.count)",
                "names": urls.map(\.lastPathComponent).joined(separator: "|")
            ]
        )
    }

    func stopSecurityScopedAccess() {
        singleFilePreviewContext = nil
        securityScopedAccess.releaseAll()
    }

    func hasActiveSecurityScopedAccess(for url: URL) -> Bool {
        securityScopedAccess.contains(url)
    }

    func destinationDescription(for state: TaptionPendingSaveState) -> String {
        switch state.saveDestination {
        case .sourceFolder:
            return String(localized: "source folder")
        case .photosLibrary:
            return String(localized: "Photos")
        case .temporaryOnly:
            return String(localized: "temporary storage")
        }
    }
}
