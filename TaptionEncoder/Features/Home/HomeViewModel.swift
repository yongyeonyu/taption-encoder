import Foundation
import Photos
import UIKit
import UniformTypeIdentifiers

enum PendingSaveConflictResolution: Equatable {
    case prompt
    case overwrite
    case saveAsUnique
}

struct ActiveEncodingRun {
    let id: UUID
    let review: PreparedEncodingReview
}

struct ActiveStarCharge: Equatable {
    /// The conversion that paid. A run that reports back late must not touch a newer run of the same file.
    var planID: UUID
    var sourceName: String
}

struct CutPreparationProgress: Equatable {
    var done: Int
    var total: Int
}

struct BatteryEncodingAlert: Identifiable, Equatable {
    let id = UUID()
    var title: String
    var message: String
}

protocol BatteryPowerMonitoring {
    var currentSnapshot: BatteryEncodingPowerSnapshot { get }
}

struct UIDeviceBatteryPowerMonitor: BatteryPowerMonitoring {
    init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
    }

    var currentSnapshot: BatteryEncodingPowerSnapshot {
        let device = UIDevice.current
        device.isBatteryMonitoringEnabled = true
        let batteryLevel = device.batteryLevel
        let batteryPercent: Int? = batteryLevel >= 0
            ? Int((batteryLevel * 100).rounded())
            : nil
        let batteryState = device.batteryState
        return BatteryEncodingPowerSnapshot(
            batteryPercent: batteryPercent,
            isPowerConnected: batteryState == .charging || batteryState == .full,
            isPowerStateKnown: batteryState != .unknown
        )
    }
}

@MainActor
final class HomeViewModel: ObservableObject {
    private static let folderOutputBookmarkKey = "folderEncoding.outputDirectoryBookmark"

    @Published var state: HomeScreenState

    func updateEncodingProgressState(_ progress: EncodingProgressSnapshot) {
        state = .encoding(progress)
    }

    func setState(_ newState: HomeScreenState) {
        state = newState
    }
    @Published var selectedOutput: TaptionOutputSelection
    @Published var multiFileEncodingPrompt: MultiFileEncodingPrompt?
    @Published var starLimitedSelectionPrompt: StarLimitedSelectionPrompt?
    /// The video the user was trying to select when the ad was offered; checked once the Star arrives.
    var selectAfterStarURL: URL?
    @Published var pendingSaveDestinationPrompt: PendingSaveDestinationPrompt?
    @Published var savedFolderPrompt: SavedFolderPrompt?
    @Published var starWalletSnapshot: StarWalletSnapshot
    @Published var rewardedAdState: AdLoadState
    @Published var isWatchingStarAd: Bool
    @Published var activePreview: QueueVideoPreview?
    @Published private(set) var miniPlayerPreview: QueueVideoPreview?

    func setMiniPlayerPreview(_ preview: QueueVideoPreview?) {
        miniPlayerPreview = preview
    }
    @Published var isStartingEncoding = false
    @Published var importBrowserContext: HomeImportBrowserContext?
    @Published var importBrowserFolders: [HomeImportBrowserFolderSnapshot]
    @Published var importBrowserFiles: [HomeImportBrowserFileSnapshot]
    @Published var folderPreviewContext: FolderPreviewContext? {
        didSet {
            if oldValue?.id != folderPreviewContext?.id {
                previewAddedToListURLs.removeAll()
            }
        }
    }
    @Published var previewAddedToListURLs: [URL] = []
    @Published var singleFilePreviewContext: SingleFilePreviewContext?
    @Published var batteryEncodingAlert: BatteryEncodingAlert?
    /// Trims set in the cut editor, by source file. A trim stays with its card until the card leaves the queue.
    @Published var sourceCuts: [URL: TaptionCutList] = [:]
    @Published var trimEditorTarget: TrimEditorTarget?
    /// Set while "each cut as its own file" is cutting the copies that become the new cards.
    @Published var cutPreparation: CutPreparationProgress?
    var cutPreparationTask: Task<Void, Never>?
    var cancelWatchdogTask: Task<Void, Never>?
    var cutPreparationDirectory: URL?
    /// Folders holding the cut copies, so they can be removed with their cards.
    var cutCopyDirectories: Set<URL> = []

    let environment: AppEnvironment
    let sourceDownloader: any VideoSourceDownloading
    let photoVideoLoader: any PhotoVideoLoading
    let resourceMonitor: EncodingResourceMonitoring
    let batteryPowerMonitor: any BatteryPowerMonitoring
    let batterySettingsProvider: () -> BatteryEncodingSettings
    let previewFolderBookmarks: PreviewFolderBookmarkStore
    var hasRequestedInitialFolderAccess = false
    var activeTask: Task<Void, Never>?
    // Each merge writes to a unique directory, even when the same selection is retried.
    var activeMergeOutput: URL?
    /// While a merged file is being converted: the merged temp file and the first clip's folder, where the
    /// result is saved instead of next to the temp file.
    var mergedSource: (mergedURL: URL, outputFolderURL: URL)?
    /// The save job that came from encoding `mergedSource`.
    var mergedInputSaveJobID: UUID?
    /// Set once that job is saved. The finished row still plays and shows a thumbnail from the merged
    /// file, so the file is deleted only when that row is gone (see `removeSavedMergedInput`).
    var isMergedInputSaved = false
    var encodingStartTask: Task<Void, Never>?
    var encodingStartOperationID: UUID?
    var preparationOperationID: UUID?
    var resourceMonitorTask: Task<Void, Never>?
    var latestResourceUsage: EncodingResourceUsageSnapshot?
    var folderBatch: FolderEncodingBatch?
    var currentReview: PreparedEncodingReview?
    var standaloneSelectedQueueIDs: Set<String> = []
    @Published var pendingSaveQueue: [PendingSaveJob] = []
    var lastBatchFileCards: [EncodingFileCardSnapshot] = [] {
        didSet {
            if lastBatchFileCards.isEmpty { removeSavedMergedInput() }
        }
    }
    /// What a finished list needs to play its rows again: finishing a batch drops the queue and releases
    /// file access, so both are kept here and used only while the finished list is on screen.
    var finishedBatchPreview: (context: SingleFilePreviewContext, scopeURLs: [URL])?
    var selectionInspectionTask: Task<Void, Never>?
    var previewInspectionTask: Task<Void, Never>?
    var inspectedMediaCache = TaptionInspectedMediaCache()
    var hasRestoredPendingSaves = false
    var hasLoadedStarWallet = false
    var pendingSaveAccessURLs: [UUID: URL] = [:]
    let securityScopedAccess = SecurityScopedAccessStore()
    var importBrowserMode: HomeImportBrowserMode?
    var importBrowserRootURL: URL?
    var importBrowserRootDisplayName: String?
    var importBrowserCurrentURL: URL?
    var importBrowserHistory: [URL] = []
    var importBrowserSelectedFileURLs: Set<URL> = []
    var activeStarCharge: ActiveStarCharge? {
        didSet {
            environment.starChargeJournal.activeCharge = activeStarCharge.map {
                StarChargeRecord(planID: $0.planID, sourceName: $0.sourceName)
            }
        }
    }
    /// The charge the last run of the app left behind: its conversion never reported an end.
    var interruptedStarCharge: StarChargeRecord?
    var settlingStarCreditIDs: Set<UUID> = []
    /// Set when the system, not the user, ends the running conversion.
    var encodingStoppedBySystem = false
    /// The conversion that owns the screen. A task that outlived it (released by the cancel watchdog, Reset or a
    /// failure) may still return later; it then cleans up after itself and leaves the screen alone.
    var activeEncodingRun: ActiveEncodingRun?
    /// Stars the wallet could not take back or add when they were due. Written again when Stars are next read.
    var owedStarCredits: [OwedStarCredit] = [] {
        didSet { environment.starChargeJournal.owedCredits = owedStarCredits }
    }

    static let currentBuildPreviewBlockedVideoCodecs: Set<TaptionVideoCodec> = [
        .losslessJPEG,
        .microsoftRLE,
        .r10k,
        .r210,
        .snow
    ]
    var shouldAutoResumeBatchAfterStarEarn = false
    var hasConfirmedSeparateMultiFileEncoding = false
    var rewardedAdStatePollingTask: Task<Void, Never>?
    var rewardedAdPollingID: UUID?
    var activeEncodingActivitySessionID: UUID?
    var lastEncodingActivitySnapshot: TaptionEncodingActivitySnapshot?
    var deferredBatteryStopReason: BatteryEncodingBlockReason?
    var batteryObservationTokens: [NSObjectProtocol] = []
    var isEncodingAdSuppressed = false
    var activeBackgroundSavePlanIDs: Set<UUID> = []

    init(
        environment: AppEnvironment = .phase0,
        sourceDownloader: any VideoSourceDownloading = UbiquitousVideoDownloader(),
        batteryPowerMonitor: any BatteryPowerMonitoring = UIDeviceBatteryPowerMonitor(),
        batterySettingsProvider: @escaping () -> BatteryEncodingSettings = { BatteryEncodingSettings.load() },
        previewFolderDefaults: UserDefaults = .standard,
        photoVideoLoader: any PhotoVideoLoading = PhotoKitVideoLoader()
    ) {
        self.environment = environment
        self.sourceDownloader = sourceDownloader
        self.photoVideoLoader = photoVideoLoader
        self.resourceMonitor = environment.resourceMonitor
        self.batteryPowerMonitor = batteryPowerMonitor
        self.batterySettingsProvider = batterySettingsProvider
        self.previewFolderBookmarks = PreviewFolderBookmarkStore(defaults: previewFolderDefaults)
        let initialBatterySettings = batterySettingsProvider()
        self.selectedOutput = TaptionOutputSelection(
            videoCodec: environment.configuration.defaultOutputCodec,
            container: environment.configuration.defaultOutputContainer,
            optimizationProfile: initialBatterySettings.optimizationProfile
        )
        self.state = .idle
        self.multiFileEncodingPrompt = nil
        self.pendingSaveDestinationPrompt = nil
        self.savedFolderPrompt = nil
        self.starWalletSnapshot = .empty
        self.rewardedAdState = .idle
        self.isWatchingStarAd = false
        self.activePreview = nil
        self.importBrowserContext = nil
        self.importBrowserFolders = []
        self.importBrowserFiles = []
        self.folderPreviewContext = nil
        self.batteryEncodingAlert = nil
        self.interruptedStarCharge = environment.starChargeJournal.activeCharge
        self.owedStarCredits = environment.starChargeJournal.owedCredits
        observeBatteryPowerChanges()
        environment.backgroundCoordinator.setExpirationHandler { [weak self] planID in
            // iOS took the background time away (or the user stopped it from the system UI).
            // Cancel cleanly instead of being suspended mid-write.
            AppLogger.warning(
                "Background time taken away by the system; cancelling encode",
                category: .encoding,
                metadata: ["plan": planID.uuidString]
            )
            // Not the user's choice, so the Star goes back.
            self?.encodingStoppedBySystem = true
            self?.cancel()
        }
        AppLogger.info(
            "HomeViewModel initialized",
            category: .app,
            metadata: ["appName": environment.configuration.appName]
        )
    }

    deinit {
        AppLogger.info("HomeViewModel deinitialized", category: .app)
        activeTask?.cancel()
        encodingStartTask?.cancel()
        resourceMonitorTask?.cancel()
        selectionInspectionTask?.cancel()
        previewInspectionTask?.cancel()
        rewardedAdStatePollingTask?.cancel()
        for token in batteryObservationTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    var appName: String {
        environment.configuration.appName
    }

    var purchaseService: PurchaseServing? {
        environment.purchaseService
    }

    /// Listens for Ask to Buy approvals and refunds, and syncs the cached lifetime unlock.
    func startObservingPurchases() async {
        await environment.purchaseService?.startObservingTransactions()
        await refreshStarsIfNeeded()
    }

    var starBalanceDisplayText: String {
        LifetimeUnlock.isActive ? "PRO" : starWalletSnapshot.badgeText
    }

    var canStartEncodingNow: Bool {
        guard !isStartingEncoding else { return false }
        guard let review = state.preparedEncodingReview else {
            return false
        }
        guard review.videoInfo.isRouteEncodable else {
            return false
        }
        return estimatedStartStarShortage == 0
    }

    func prepareFolderOutputDirectoryForStart(
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard var batch = folderBatch,
              batch.sourceKind == .folder else {
            return true
        }
        if batch.outputFolderURL != nil {
            return true
        }
        guard let bookmarkData = defaults.data(forKey: Self.folderOutputBookmarkKey),
              let outputFolderURL = resolveSecurityScopedAccessURL(from: bookmarkData),
              activateFolderOutputDirectory(outputFolderURL) else {
            defaults.removeObject(forKey: Self.folderOutputBookmarkKey)
            return false
        }

        batch.selectedSaveDestination = .sourceFolder
        batch.outputFolderURL = outputFolderURL.standardizedFileURL
        folderBatch = batch
        AppLogger.info(
            "Stored folder output directory restored",
            category: .saving,
            metadata: ["name": outputFolderURL.lastPathComponent]
        )
        return true
    }

    @discardableResult
    func selectFolderOutputDirectory(
        _ url: URL,
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard var batch = folderBatch,
              batch.sourceKind == .folder,
              activateFolderOutputDirectory(url) else {
            AppLogger.warning(
                "Folder output directory selection rejected",
                category: .saving,
                metadata: ["name": url.lastPathComponent]
            )
            return false
        }

        let outputFolderURL = url.standardizedFileURL
        batch.selectedSaveDestination = .sourceFolder
        batch.outputFolderURL = outputFolderURL
        folderBatch = batch
        if let bookmarkData = makeSecurityScopedBookmarkData(for: outputFolderURL) {
            defaults.set(bookmarkData, forKey: Self.folderOutputBookmarkKey)
        } else {
            defaults.removeObject(forKey: Self.folderOutputBookmarkKey)
        }
        AppLogger.info(
            "Folder output directory selected",
            category: .saving,
            metadata: ["name": outputFolderURL.lastPathComponent]
        )
        return true
    }

    var startActionTitle: String {
        let starCost = estimatedStartStarCost
        guard starCost > 0 else {
            return String(localized: "Start")
        }
        return String(localized: "Start (\(formattedStarDelta(-starCost)))")
    }

    var convertActionTitle: String {
        let cost = estimatedStartStarCost
        guard cost > 0 else { return String(localized: "Convert") }
        let videos = cost == 1 ? String(localized: "1 video") : String(localized: "\(cost) videos")
        let stars = cost == 1 ? String(localized: "1 Star") : String(localized: "\(cost) Stars")
        return String(localized: "Convert \(videos) · \(stars)")
    }

    var watchAdButtonTitle: String {
        if LifetimeUnlock.isActive {
            return String(localized: "Unlimited")
        }
        if isWatchingStarAd {
            return String(localized: "Watching Ad...")
        }
        if let pendingSaveJob = state.pendingSaveJob,
           pendingSaveJob.state.requiresRewardedAd {
            switch rewardedAdState {
            case .ready:
                return String(localized: "Watch Ad to Save")
            case .loading, .idle:
                return String(localized: "Ad Loading")
            case .unavailable:
                return String(localized: "Find Ad")
            }
        }
        switch rewardedAdState {
        case .ready:
            return String(localized: "Watch Ad (+1 Star)")
        case .loading, .idle:
            return String(localized: "Ad Loading")
        case .unavailable:
            return String(localized: "Find Ad")
        }
    }

    var canWatchAdForStar: Bool {
        AdAvailability.isAllowed && !state.isBusy && !isStartingEncoding && !isWatchingStarAd
    }

    func startPreparedEncoding() {
        guard !isStartingEncoding else { return }
        guard prepareFolderOutputDirectoryForStart() else {
            AppLogger.info(
                "Start encoding is waiting for a folder output directory",
                category: .saving
            )
            return
        }
        guard let review = state.preparedEncodingReview else {
            AppLogger.warning("Start encoding ignored because no prepared review exists", category: .encoding)
            return
        }
        guard review.videoInfo.isRouteEncodable else {
            AppLogger.warning(
                "Start encoding ignored because selected route is not implemented",
                category: .encoding,
                metadata: [
                    "name": review.source.displayName,
                    "output": review.videoInfo.outputSummary,
                    "detail": review.videoInfo.codecPathDetail
                ]
            )
            return
        }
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
        if shouldPromptForMultiFileEncodingMode {
            let fileCount = folderBatch?.convertTargetCount ?? 0
            multiFileEncodingPrompt = MultiFileEncodingPrompt(fileCount: fileCount)
            AppLogger.info(
                "Multi-file encoding prompt opened",
                category: .encoding,
                metadata: ["count": "\(fileCount)"]
            )
            return
        }
        if startCheckedRowsRunIfNeeded(review: review) {
            return
        }
        dismissPreview()
        requestEncodingStart(for: review, autoResumeAfterStarEarn: false)
    }

    /// When rows are checked, Convert encodes only those. The checks become the run's scope and are
    /// cleared from the list. Returns true when the run was started here because the prepared review
    /// is not one of the checked rows, so the caller must not start it as well.
    func startCheckedRowsRunIfNeeded(review: PreparedEncodingReview) -> Bool {
        guard var batch = folderBatch else { return false }
        let targets = batch.checkedConvertTargetURLs
        guard !targets.isEmpty else { return false }
        batch.runScopeURLs = Set(targets)
        batch.multiSelectedURLs.removeAll()
        batch.currentIndex = firstQueueIndex(for: batch)
        folderBatch = batch
        AppLogger.info(
            "Convert limited to checked rows",
            category: .encoding,
            metadata: ["count": "\(targets.count)", "total": "\(batch.totalCount)"]
        )
        guard batch.currentFileURL != review.source.url else { return false }
        dismissPreview()
        prepareCurrentFolderItem(autoStartAfterPrepare: true)
        return true
    }

    var unsavedOutputCount: Int {
        pendingSaveQueue.count
    }

    func reset() {
        guard state.canReset else {
            AppLogger.info("Reset ignored because state cannot reset", category: .ui)
            return
        }
        AppLogger.info("Reset requested", category: .ui)
        cancelCutPreparation()
        invalidateEncodingStart()
        preparationOperationID = nil
        let pendingStatesToReset = resetPendingStates()
        activeMergeOutput = nil
        for pending in pendingStatesToReset {
            EncoderRequestInbox.shared.report(.cancelled, plan: pending.planID)
        }
        dismissPreview()
        activeTask?.cancel()
        activeTask = nil
        stopResourceMonitoring()
        endEncodingAdSuppressionIfNeeded()
        selectionInspectionTask?.cancel()
        selectionInspectionTask = nil
        currentReview = nil
        activeEncodingRun = nil
        standaloneSelectedQueueIDs.removeAll()
        activeStarCharge = nil
        shouldAutoResumeBatchAfterStarEarn = false
        cancelEncodingActivity()
        resetMultiFileEncodingDecision()
        pendingSaveDestinationPrompt = nil
        folderPreviewContext = nil
        clearImportBrowserState(stoppingAccess: false)
        pendingSaveQueue = []
        pendingSaveAccessURLs = [:]
        lastBatchFileCards = []
        folderBatch = nil
        sourceCuts = [:]
        trimEditorTarget = nil
        for directory in cutCopyDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        cutCopyDirectories = []
        inspectedMediaCache.removeAll()
        rewardedAdStatePollingTask?.cancel()
        rewardedAdStatePollingTask = nil
        state = .idle
        stopSecurityScopedAccess()

        Task { [store = environment.pendingSaveStore] in
            await PendingSaveCleanup.removeCapturedStates(pendingStatesToReset, from: store)
        }
    }

    func cancel() {
        if isStartingEncoding {
            invalidateEncodingStart()
            state = .cancelled
            return
        }
        guard state.canCancel else {
            AppLogger.info("Cancel ignored because state cannot cancel", category: .ui)
            return
        }
        AppLogger.warning("Cancel requested", category: .encoding)
        state = .cancelling
        stopResourceMonitoring()
        endEncodingActivity(
            statusText: String(localized: "Cancelling"),
            fractionCompleted: lastEncodingActivitySnapshot?.fractionCompleted ?? 0
        )
        activeTask?.cancel()
        armCancelWatchdog()
    }

    /// How long `.cancelling` may last before the screen is released. An encoder that never reports back
    /// (a writer stuck in finishWriting) must not leave the app with no way out.
    static var cancelWatchdogSeconds: Double = 30

    func armCancelWatchdog() {
        cancelWatchdogTask?.cancel()
        let seconds = Self.cancelWatchdogSeconds
        cancelWatchdogTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self, case .cancelling = self.state else { return }
            AppLogger.error("Cancel watchdog fired; forcing the cancelled state", category: .encoding)
            if let run = self.activeEncodingRun {
                self.finishCancelledEncodingRun(review: run.review)
                return
            }
            self.activeMergeOutput = nil
            self.activeTask = nil
            self.state = .cancelled
        }
    }

    func fail(message: String) {
        fail(
            with: HomeErrorPresenter.messageError(
                title: String(localized: "Import failed"),
                summary: String(localized: "The app could not import the selected video."),
                recovery: String(localized: "Open the source again from Files or Photos."),
                diagnostic: message
            ),
            logMessage: message
        )
    }

    func fail(
        error: Error,
        summary: String = "The app could not import the selected video.",
        recovery: String = "Open the source again from Files or Photos."
    ) {
        fail(
            with: HomeErrorPresenter.error(
                title: String(localized: "Import failed"),
                summary: summary,
                recovery: recovery,
                error: error
            ),
            logMessage: error.localizedDescription
        )
    }

    func fail(with error: HomeEncodingError, logMessage: String) {
        AppLogger.error(
            "Home flow failed",
            category: .app,
            metadata: ["message": logMessage]
        )
        dismissPreview()
        invalidateEncodingStart()
        preparationOperationID = nil
        activeMergeOutput = nil
        activeTask?.cancel()
        activeTask = nil
        stopResourceMonitoring()
        endEncodingAdSuppressionIfNeeded()
        selectionInspectionTask?.cancel()
        selectionInspectionTask = nil
        currentReview = nil
        activeEncodingRun = nil
        // The failure ends whatever was being converted, so its Star goes back.
        refundActiveStarCharge()
        shouldAutoResumeBatchAfterStarEarn = false
        resetMultiFileEncodingDecision()
        endEncodingActivity(
            statusText: String(localized: "Failed"),
            fractionCompleted: lastEncodingActivitySnapshot?.fractionCompleted ?? 0
        )
        lastBatchFileCards = []
        folderPreviewContext = nil
        folderBatch = nil
        inspectedMediaCache.removeAll()
        state = .failed(error)
        stopSecurityScopedAccess()
    }

    func pendingSaveQueueCardSnapshots() -> [EncodingFileCardSnapshot] {
        let activeJobID = pendingSaveRecoveryJob?.id
        return pendingSaveQueue.map { job in
            let isActive = job.id == activeJobID
            let isSaving: Bool
            if case .saving(let savingJob) = state {
                isSaving = savingJob.id == job.id
            } else {
                isSaving = false
            }
            let statusText: String
            let detailText: String
            if isSaving {
                statusText = String(localized: "Saving")
                detailText = String(localized: "Writing this video.")
            } else if job.state.requiresRewardedAd {
                statusText = String(localized: "Watch Ad to Save")
                detailText = job.saveGateMessage
                    ?? String(localized: "Watch a rewarded ad to save this completed video.")
            } else if isActive {
                statusText = String(localized: "Pending Save")
                detailText = job.saveGateMessage ?? String(localized: "Ready to save.")
            } else {
                statusText = String(localized: "Pending Save")
                detailText = job.saveGateMessage ?? String(localized: "Waiting to save.")
            }

            return EncodingFileCardSnapshot(
                id: job.id.uuidString,
                fileName: job.sourceName,
                sourceKind: .files,
                thumbnailSourceURL: nil,
                videoInfo: nil,
                statusText: statusText,
                detailText: detailText,
                progress: completedProgressSnapshot(
                    label: isSaving ? String(localized: "Saving") : String(localized: "Pending Save")
                ),
                isActive: isActive,
                isSelected: isActive,
                isEnabled: true
            )
        }
    }

    func enqueuePendingSaveJob(_ job: PendingSaveJob) {
        pendingSaveQueue.removeAll { $0.id == job.id }
        pendingSaveQueue.append(job)
        pendingSaveQueue.sort { $0.state.createdAt < $1.state.createdAt }
        AppLogger.info(
            "Pending save job enqueued",
            category: .saving,
            metadata: [
                "source": job.sourceName,
                "queueCount": "\(pendingSaveQueue.count)"
            ]
        )
    }

    func updatePendingSaveJob(_ job: PendingSaveJob) {
        pendingSaveQueue.removeAll { $0.id == job.id }
        pendingSaveQueue.append(job)
        pendingSaveQueue.sort { $0.state.createdAt < $1.state.createdAt }
        AppLogger.info(
            "Pending save job updated",
            category: .saving,
            metadata: [
                "source": job.sourceName,
                "queueCount": "\(pendingSaveQueue.count)",
                "rewardedAdRequired": "\(job.state.requiresRewardedAd)"
            ]
        )
    }

    func clearRewardedAdRequirement(
        for job: PendingSaveJob,
        rewardedAdCompleted: Bool
    ) async throws -> PendingSaveJob {
        guard job.state.requiresRewardedAd else {
            return job
        }

        var updatedState = job.state
        updatedState.requiresRewardedAd = false
        updatedState.rewardedAdCompletedAt = rewardedAdCompleted ? Date() : nil
        try await environment.pendingSaveStore.savePendingState(updatedState)

        let updatedJob = PendingSaveJob(sourceName: job.sourceName, state: updatedState)
        updatePendingSaveJob(updatedJob)
        AppLogger.info(
            "Rewarded save flag cleared",
            category: .saving,
            metadata: [
                "source": updatedJob.sourceName,
                "id": updatedState.id.uuidString
            ]
        )
        return updatedJob
    }

    func removePendingSaveJob(id: UUID) {
        pendingSaveQueue.removeAll { $0.id == id }
        pendingSaveAccessURLs.removeValue(forKey: id)
    }

    func showNextPendingSaveIfNeeded(afterSaving job: PendingSaveJob) -> Bool {
        guard let nextJob = pendingSaveQueue.first else {
            return false
        }

        AppLogger.info(
            "Pending save remains queued after current save completed",
            category: .saving,
            metadata: [
                "previous": job.sourceName,
                "next": nextJob.sourceName,
                "remaining": "\(pendingSaveQueue.count)"
            ]
        )
        return true
    }

    var canAcceptExternalVideo: Bool {
        switch state {
        case .pendingSave, .waitingForReward: return false
        default: return state.canSelectSource && pendingSaveQueue.isEmpty
        }
    }

    func canStartNewSourceFlow() -> Bool {
        guard pendingSaveQueue.isEmpty else {
            if let firstJob = pendingSaveQueue.first {
                AppLogger.warning(
                    "Source selection blocked until pending saves are completed",
                    category: .saving,
                    metadata: [
                        "first": firstJob.sourceName,
                        "count": "\(pendingSaveQueue.count)"
                    ]
                )
                state = .pendingSave(firstJob)
            }
            return false
        }
        return true
    }

    func selectedURLIsDirectory(_ url: URL) -> Bool {
        if url.hasDirectoryPath {
            return true
        }
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
        return values?.isDirectory == true
    }

    func supportedVideoFileURLs(from urls: [URL]) -> [URL] {
        MediaFileIdentity.uniqueURLs(urls)
            .filter {
                !selectedURLIsDirectory($0)
                    && SupportedVideoFileExtensions.contains($0.pathExtension)
            }
            .sorted {
                $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
            }
    }

    func filesPreviewBrowserTitle(for urls: [URL]) -> String {
        guard urls.count == 1,
              let firstURL = urls.first else {
            return String(localized: "Selected files")
        }
        return firstURL.lastPathComponent
    }

    func isPreviewableInCurrentBuild(asset: TaptionVideoAsset) -> Bool {
        guard let videoTrack = asset.videoTrack else {
            return false
        }

        guard !Self.currentBuildPreviewBlockedVideoCodecs.contains(videoTrack.codec) else {
            return false
        }

        // Apple's native player handles HEVC Alpha composition in QuickTime files.
        // This preview route does not change the encoding route or alpha policy.
        if videoTrack.codec == .hevcWithAlpha {
            return asset.container == .mov
        }

        let decoder = SW_SoftwareCodecBackendRegistry.vlcSoftwareDecoder
        guard decoder.canDecodeVideo(videoTrack.codec) else {
            return false
        }

        if decoder.canReadContainer(asset.container) {
            return true
        }

        guard let url = asset.location.url else {
            return false
        }
        return asset.container != .unknown
            && SupportedVideoFileExtensions.contains(url.pathExtension)
    }

    func refreshPreparedSourceAfterOutputChange() {
        guard !state.isBusy else {
            return
        }

        if let review = currentReview {
            AppLogger.info(
                "Refreshing prepared source for output change",
                category: .ui,
                metadata: [
                    "name": review.source.displayName,
                    "output": selectedOutput.summary
                ]
            )
            prepareEncodingFlow(
                source: review.source,
                allowsBusyState: true,
                preinspectedAsset: review.job.asset
            )
            return
        }

        guard var batch = folderBatch else {
            return
        }

        for url in batch.fileURLs {
            // Items already saved or failed keep their result; resetting them would show them as
            // "Queued" again although they will never be encoded again.
            guard var item = batch.itemStates[url],
                  !item.isFinished,
                  let asset = item.asset else {
                continue
            }
            let source = HomeSelectedSource(
                kind: batch.sourceKind,
                displayName: url.lastPathComponent,
                url: url
            )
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
            item.videoInfo = info
            item.isEnabled = info.isRouteEncodable
            item.isRouteEncodable = info.isRouteEncodable
            item.isStarLimited = false
            item.isPreviewable = isPreviewableInCurrentBuild(asset: asset)
            item.statusText = info.isRouteEncodable ? String(localized: "Queued") : info.readinessStatusText
            item.detailText = info.isRouteEncodable ? "\(routeSelection.displayTitle). Ready to encode." : info.readinessDetailText
            item.progress = nil
            item.isActive = false
            batch.itemStates[url] = item
        }

        batch.selectedURL = queueSelectableURL(in: batch)
        folderBatch = applyFolderStarBudget(to: batch)
        objectWillChange.send()
    }

    func resetPendingStates() -> [TaptionPendingSaveState] {
        var states = pendingSaveQueue.map(\.state)
        if let visibleState = state.pendingSaveJob?.state
            ?? state.completedTemporaryOutput?.pendingSaveState,
           !states.contains(where: { $0.id == visibleState.id }) {
            states.append(visibleState)
        }
        return states
    }

}
