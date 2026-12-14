import Foundation
import Photos
import UIKit
import UniformTypeIdentifiers

enum PendingSaveConflictResolution: Equatable {
    case prompt
    case overwrite
    case saveAsUnique
}

private struct ActiveEncodingRun {
    let id: UUID
    let review: PreparedEncodingReview
}

private struct ActiveStarCharge: Equatable {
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

    @Published private(set) var state: HomeScreenState
    @Published private(set) var selectedOutput: TaptionOutputSelection
    @Published private(set) var multiFileEncodingPrompt: MultiFileEncodingPrompt?
    @Published private(set) var starLimitedSelectionPrompt: StarLimitedSelectionPrompt?
    /// The video the user was trying to select when the ad was offered; checked once the Star arrives.
    private var selectAfterStarURL: URL?
    @Published private(set) var pendingSaveDestinationPrompt: PendingSaveDestinationPrompt?
    @Published private(set) var savedFolderPrompt: SavedFolderPrompt?
    @Published private(set) var starWalletSnapshot: StarWalletSnapshot
    @Published private(set) var rewardedAdState: AdLoadState
    @Published private(set) var isWatchingStarAd: Bool
    @Published private(set) var activePreview: QueueVideoPreview?
    @Published private(set) var miniPlayerPreview: QueueVideoPreview?
    @Published private(set) var isStartingEncoding = false
    @Published private(set) var importBrowserContext: HomeImportBrowserContext?
    @Published private(set) var importBrowserFolders: [HomeImportBrowserFolderSnapshot]
    @Published private(set) var importBrowserFiles: [HomeImportBrowserFileSnapshot]
    @Published private(set) var folderPreviewContext: FolderPreviewContext? {
        didSet {
            if oldValue?.id != folderPreviewContext?.id {
                previewAddedToListURLs.removeAll()
            }
        }
    }
    @Published private var previewAddedToListURLs: [URL] = []
    @Published private var singleFilePreviewContext: SingleFilePreviewContext?
    @Published private(set) var batteryEncodingAlert: BatteryEncodingAlert?
    /// Trims set in the cut editor, by source file. A trim stays with its card until the card leaves the queue.
    @Published private(set) var sourceCuts: [URL: TaptionCutList] = [:]
    @Published private(set) var trimEditorTarget: TrimEditorTarget?
    /// Set while "each cut as its own file" is cutting the copies that become the new cards.
    @Published private(set) var cutPreparation: CutPreparationProgress?
    private var cutPreparationTask: Task<Void, Never>?
    private var cancelWatchdogTask: Task<Void, Never>?
    private var cutPreparationDirectory: URL?
    /// Folders holding the cut copies, so they can be removed with their cards.
    private var cutCopyDirectories: Set<URL> = []

    let environment: AppEnvironment
    private let sourceDownloader: any VideoSourceDownloading
    private let photoVideoLoader: any PhotoVideoLoading
    private let resourceMonitor: EncodingResourceMonitoring
    private let batteryPowerMonitor: any BatteryPowerMonitoring
    private let batterySettingsProvider: () -> BatteryEncodingSettings
    private let previewFolderBookmarks: PreviewFolderBookmarkStore
    private var hasRequestedInitialFolderAccess = false
    private var activeTask: Task<Void, Never>?
    /// While a merged file is being converted: the merged temp file and the first clip's folder, where the
    /// result is saved instead of next to the temp file.
    private var mergedSource: (mergedURL: URL, outputFolderURL: URL)?
    /// The save job that came from encoding `mergedSource`.
    private var mergedInputSaveJobID: UUID?
    /// Set once that job is saved. The finished row still plays and shows a thumbnail from the merged
    /// file, so the file is deleted only when that row is gone (see `removeSavedMergedInput`).
    private var isMergedInputSaved = false
    private var encodingStartTask: Task<Void, Never>?
    private var encodingStartOperationID: UUID?
    private var preparationOperationID: UUID?
    private var resourceMonitorTask: Task<Void, Never>?
    private var latestResourceUsage: EncodingResourceUsageSnapshot?
    private(set) var folderBatch: FolderEncodingBatch?
    private var currentReview: PreparedEncodingReview?
    private var standaloneSelectedQueueIDs: Set<String> = []
    private(set) var pendingSaveQueue: [PendingSaveJob] = []
    private var lastBatchFileCards: [EncodingFileCardSnapshot] = [] {
        didSet {
            if lastBatchFileCards.isEmpty { removeSavedMergedInput() }
        }
    }
    /// What a finished list needs to play its rows again: finishing a batch drops the queue and releases
    /// file access, so both are kept here and used only while the finished list is on screen.
    private var finishedBatchPreview: (context: SingleFilePreviewContext, scopeURLs: [URL])?
    private var selectionInspectionTask: Task<Void, Never>?
    private var previewInspectionTask: Task<Void, Never>?
    private var inspectedMediaCache = TaptionInspectedMediaCache()
    private var hasRestoredPendingSaves = false
    private var hasLoadedStarWallet = false
    private(set) var pendingSaveAccessURLs: [UUID: URL] = [:]
    private let securityScopedAccess = SecurityScopedAccessStore()
    private var importBrowserMode: HomeImportBrowserMode?
    private var importBrowserRootURL: URL?
    private var importBrowserRootDisplayName: String?
    private var importBrowserCurrentURL: URL?
    private var importBrowserHistory: [URL] = []
    private var importBrowserSelectedFileURLs: Set<URL> = []
    private var activeStarCharge: ActiveStarCharge? {
        didSet {
            environment.starChargeJournal.activeCharge = activeStarCharge.map {
                StarChargeRecord(planID: $0.planID, sourceName: $0.sourceName)
            }
        }
    }
    /// The charge the last run of the app left behind: its conversion never reported an end.
    private var interruptedStarCharge: StarChargeRecord?
    private var settlingStarCreditIDs: Set<UUID> = []
    /// Set when the system, not the user, ends the running conversion.
    private var encodingStoppedBySystem = false
    /// The conversion that owns the screen. A task that outlived it (released by the cancel watchdog, Reset or a
    /// failure) may still return later; it then cleans up after itself and leaves the screen alone.
    private var activeEncodingRun: ActiveEncodingRun?
    /// Stars the wallet could not take back or add when they were due. Written again when Stars are next read.
    private var owedStarCredits: [OwedStarCredit] = [] {
        didSet { environment.starChargeJournal.owedCredits = owedStarCredits }
    }

    private static let currentBuildPreviewBlockedVideoCodecs: Set<TaptionVideoCodec> = [
        .losslessJPEG,
        .microsoftRLE,
        .r10k,
        .r210,
        .snow
    ]
    private var shouldAutoResumeBatchAfterStarEarn = false
    private var hasConfirmedSeparateMultiFileEncoding = false
    private var rewardedAdStatePollingTask: Task<Void, Never>?
    private var rewardedAdPollingID: UUID?
    private var activeEncodingActivitySessionID: UUID?
    private var lastEncodingActivitySnapshot: TaptionEncodingActivitySnapshot?
    private var deferredBatteryStopReason: BatteryEncodingBlockReason?
    private var batteryObservationTokens: [NSObjectProtocol] = []
    private var isEncodingAdSuppressed = false
    private var activeBackgroundSavePlanIDs: Set<UUID> = []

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

    func dismissBatteryEncodingAlert() {
        batteryEncodingAlert = nil
    }

    private func observeBatteryPowerChanges() {
        let center = NotificationCenter.default
        batteryObservationTokens = [
            UIDevice.batteryLevelDidChangeNotification,
            UIDevice.batteryStateDidChangeNotification
        ].map { name in
            center.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.captureDeferredBatteryStopIfNeeded()
                }
            }
        }
    }

    private func currentBatteryEncodingBlockReason() -> BatteryEncodingBlockReason? {
        BatteryEncodingGate.blockReason(
            settings: batterySettingsProvider(),
            snapshot: batteryPowerMonitor.currentSnapshot
        )
    }

    private func blockEncodingStart(
        for review: PreparedEncodingReview,
        reason: BatteryEncodingBlockReason
    ) {
        AppLogger.warning(
            "Encoding start blocked by battery settings",
            category: .encoding,
            metadata: [
                "name": review.source.displayName,
                "reason": reason.alertMessage
            ]
        )
        batteryEncodingAlert = BatteryEncodingAlert(
            title: reason.alertTitle,
            message: reason.alertMessage
        )
        activeTask = nil
        state = .readyToStart(review)
    }

    private func captureDeferredBatteryStopIfNeeded() {
        guard folderBatch != nil,
              deferredBatteryStopReason == nil,
              state.isBusy,
              let reason = currentBatteryEncodingBlockReason() else {
            return
        }

        deferredBatteryStopReason = reason
        AppLogger.warning(
            "Folder batch will stop after current item due to battery settings",
            category: .encoding,
            metadata: ["reason": reason.batchStopMessage]
        )
    }

    private var estimatedStartStarCost: Int {
        guard let review = state.preparedEncodingReview,
              review.videoInfo.isRouteEncodable else {
            return 0
        }
        return estimatedStartStarCost(for: review)
    }

    private var estimatedStartStarShortage: Int {
        startStarShortage(
            required: estimatedStartStarCost,
            available: starWalletSnapshot.balance
        )
    }

    private var shouldPromptForMultiFileEncodingMode: Bool {
        guard let folderBatch,
              folderBatch.sourceKind == .files,
              folderBatch.convertTargetCount > 1,
              !hasConfirmedSeparateMultiFileEncoding else {
            return false
        }
        return true
    }

    private func estimatedStartStarCost(for review: PreparedEncodingReview) -> Int {
        guard !LifetimeUnlock.isActive, review.videoInfo.isRouteEncodable else {
            return 0
        }
        guard let folderBatch else {
            return 1
        }
        return max(folderBatch.convertTargetCount, 1)
    }

    private func startStarShortage(required: Int, available: Int) -> Int {
        max(required - available, 0)
    }

    private func blockEncodingStartForInsufficientStars(
        review: PreparedEncodingReview,
        requiredStarCount: Int,
        availableStarCount: Int
    ) {
        AppLogger.info(
            "Start encoding ignored because stars are insufficient",
            category: .encoding,
            metadata: [
                "name": review.source.displayName,
                "required": "\(requiredStarCount)",
                "available": "\(availableStarCount)",
                "shortage": "\(startStarShortage(required: requiredStarCount, available: availableStarCount))"
            ]
        )
        activeStarCharge = nil
        shouldAutoResumeBatchAfterStarEarn = false
        activeTask = nil
        state = .readyToStart(review)
    }

    private func resetMultiFileEncodingDecision() {
        multiFileEncodingPrompt = nil
        hasConfirmedSeparateMultiFileEncoding = false
    }

    private func applyFolderStarBudgetToCurrentBatchIfReady() {
        guard hasLoadedStarWallet,
              !state.isBusy,
              let batch = folderBatch else {
            return
        }
        folderBatch = applyFolderStarBudget(to: batch)
    }

    private func applyFolderStarBudget(to batch: FolderEncodingBatch) -> FolderEncodingBatch {
        guard hasLoadedStarWallet else {
            return batch
        }

        var remainingStarSlots = LifetimeUnlock.isActive ? Int.max : max(starWalletSnapshot.balance, 0)
        var updatedBatch = batch
        for url in updatedBatch.fileURLs {
            var item = updatedBatch.itemStates[url] ?? .queued
            // Done items keep their result and take no Star slot.
            guard !item.isFinished else {
                continue
            }
            guard item.videoInfo != nil || item.asset != nil else {
                updatedBatch.itemStates[url] = item
                continue
            }

            guard item.isRouteEncodable else {
                item.isEnabled = false
                item.isStarLimited = false
                updatedBatch.itemStates[url] = item
                continue
            }

            if remainingStarSlots > 0 {
                remainingStarSlots -= 1
                item.isEnabled = true
                item.isStarLimited = false
                if item.statusText == String(localized: "Need Stars") {
                    item.statusText = item.isActive ? (item.videoInfo?.readinessStatusText ?? String(localized: "Ready")) : String(localized: "Queued")
                    item.detailText = item.isActive
                        ? item.videoInfo?.readinessDetailText
                        : folderQueuedDetailText(for: item)
                }
            } else {
                item.progress = nil
                item.isActive = false
                item.isEnabled = false
                item.isStarLimited = true
                item.statusText = String(localized: "Need Stars")
                item.detailText = String(localized: "Move this video higher in the queue or add Stars to include it.")
            }
            updatedBatch.itemStates[url] = item
        }

        updatedBatch.currentIndex = firstQueueIndex(for: updatedBatch)
        return updatedBatch
    }

    private func folderQueuedDetailText(for item: BatchItemRuntime) -> String? {
        guard let info = item.videoInfo else {
            return item.detailText
        }
        return "\(info.codecPathTitle). Ready to encode."
    }

    private func queueSelectableURL(in batch: FolderEncodingBatch) -> URL? {
        batch.fileURLs.first { url in
            let item = batch.itemStates[url]
            return item?.isStarLimited != true
                && (item?.isEnabled != false || item?.isPreviewable == true)
        } ?? batch.fileURLs.first
    }

    private func formattedStarDelta(_ delta: Int) -> String {
        let absoluteValue = abs(delta)
        let sign = delta < 0 ? "-" : "+"
        let noun = absoluteValue == 1 ? "Star" : "Stars"
        return "\(sign)\(absoluteValue) \(noun)"
    }

    func selectOutputCodec(_ codec: TaptionVideoCodec) {
        guard canChangeOutputSelection else {
            AppLogger.warning(
                "Output codec change ignored while flow is busy",
                category: .ui,
                metadata: ["codec": codec.rawValue]
            )
            return
        }
        guard selectedOutput.videoCodec != codec else {
            return
        }

        selectedOutput.videoCodec = codec
        AppLogger.info(
            "Output codec selected",
            category: .ui,
            metadata: [
                "codec": codec.rawValue,
                "state": selectedOutput.implementationState.rawValue
            ]
        )
        refreshPreparedSourceAfterOutputChange()
    }

    func selectOutputAudioCodec(_ codec: TaptionAudioCodec) {
        guard canChangeOutputSelection else {
            AppLogger.warning(
                "Output audio codec change ignored while flow is busy",
                category: .ui,
                metadata: ["codec": codec.rawValue]
            )
            return
        }
        guard selectedOutput.audioCodec != codec else {
            return
        }

        selectedOutput.audioCodec = codec
        AppLogger.info(
            "Output audio codec selected",
            category: .ui,
            metadata: [
                "codec": codec.rawValue,
                "state": selectedOutput.audioImplementationState.rawValue
            ]
        )
        refreshPreparedSourceAfterOutputChange()
    }

    func selectOutputContainer(_ container: TaptionVideoContainer) {
        guard canChangeOutputSelection else {
            AppLogger.warning(
                "Output container change ignored while flow is busy",
                category: .ui,
                metadata: ["container": container.rawValue]
            )
            return
        }
        guard selectedOutput.container != container else {
            return
        }

        selectedOutput.container = container
        AppLogger.info(
            "Output container selected",
            category: .ui,
            metadata: [
                "container": container.rawValue,
                "state": selectedOutput.implementationState.rawValue
            ]
        )
        refreshPreparedSourceAfterOutputChange()
    }

    func selectOutputResolution(_ preset: TaptionOutputResolutionPreset) {
        guard canChangeOutputSelection else {
            AppLogger.warning(
                "Output resolution change ignored while flow is busy",
                category: .ui,
                metadata: ["resolution": preset.rawValue]
            )
            return
        }
        guard resolutionPresetIsAvailable(preset, for: selectedAssetForOutputConfiguration) else {
            return
        }
        guard selectedOutput.resolutionPreset != preset else {
            return
        }

        selectedOutput.resolutionPreset = preset
        AppLogger.info(
            "Output resolution selected",
            category: .ui,
            metadata: ["resolution": preset.rawValue]
        )
        refreshPreparedSourceAfterOutputChange()
    }

    func selectOutputSize(_ preset: TaptionOutputSizePreset) {
        guard canChangeOutputSizeSelection else {
            AppLogger.warning(
                "Output size change ignored while flow is busy",
                category: .ui,
                metadata: ["size": preset.rawValue]
            )
            return
        }
        guard selectedOutput.sizePreset != preset else {
            return
        }
        guard preset != .manual || canUseManualOutputSize else {
            AppLogger.info("Manual output size ignored because the video length is unknown", category: .ui)
            return
        }

        selectedOutput.sizePreset = preset
        if preset == .manual, selectedOutput.targetSizeMB == nil {
            selectedOutput.targetSizeMB = selectedOutput.normalizedTargetSizeMB(
                for: selectedAssetForOutputConfiguration
            )
        }
        AppLogger.info(
            "Output size selected",
            category: .ui,
            metadata: ["size": preset.rawValue]
        )
        refreshPreparedSourceAfterOutputChange()
    }

    func updateOutputTargetSizeMB(_ value: Double) {
        guard canChangeOutputSizeSelection, canUseManualOutputSize else {
            return
        }

        let clamped = min(max(value, outputTargetSizeRangeMB.lowerBound), outputTargetSizeRangeMB.upperBound)
        guard selectedOutput.targetSizeMB != clamped || selectedOutput.sizePreset != .manual else {
            return
        }

        selectedOutput.sizePreset = .manual
        selectedOutput.targetSizeMB = clamped
        AppLogger.info(
            "Output target size updated",
            category: .ui,
            metadata: ["targetMB": String(Int(clamped.rounded()))]
        )
        refreshPreparedSourceAfterOutputChange()
    }

    func selectEncodingOptimizationProfile(_ profile: TaptionEncodingOptimizationProfile) {
        guard selectedOutput.optimizationProfile != profile else {
            return
        }

        selectedOutput.optimizationProfile = profile
        AppLogger.info(
            "Encoding optimization profile selected",
            category: .ui,
            metadata: ["profile": profile.rawValue]
        )
        // The profile applies to the next encode, so it may change at any time. Re-preparing the
        // source is only safe when no finished output is waiting to be saved: it would replace
        // the pending-save screen and strand the encoded file.
        guard canChangeOutputSelection,
              state.pendingSaveJob == nil,
              state.completedTemporaryOutput == nil else {
            return
        }
        refreshPreparedSourceAfterOutputChange()
    }

    #if DEBUG
    func applyDebugEncodingOptimizationProfileIfRequested() {
        guard let requestedProfile = ProcessInfo.processInfo.environment["TAPTION_CODEC_PROBE_PROFILE"]
            ?? ProcessInfo.processInfo.environment["TAPTION_ENCODING_OPTIMIZATION_PROFILE"],
              let profile = TaptionEncodingOptimizationProfile.fromDebugString(requestedProfile) else {
            return
        }

        selectEncodingOptimizationProfile(profile)
        AppLogger.info(
            "Debug encoding optimization profile applied",
            category: .encoding,
            metadata: ["profile": profile.rawValue]
        )
    }
    #endif

    func selectScaleMode(_ mode: TaptionVideoScaleMode) {
        guard canChangeOutputSelection,
              selectedOutput.scaleMode != mode else {
            return
        }

        selectedOutput.scaleMode = mode
        AppLogger.info(
            "Output scale mode selected",
            category: .ui,
            metadata: ["scaleMode": mode.rawValue]
        )
        refreshPreparedSourceAfterOutputChange()
    }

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

    private var baseFileCardSnapshots: [EncodingFileCardSnapshot] {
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

    private func restorePendingSaveJobs() async {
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

    func refreshStarsIfNeeded() async {
        if !hasLoadedStarWallet {
            hasLoadedStarWallet = true
        }
        await refundInterruptedStarChargeIfNeeded()
        await settleOwedStarCredits()
        starWalletSnapshot = await environment.starWalletStore.currentSnapshot()
        applyFolderStarBudgetToCurrentBatchIfReady()
        await refreshRewardedAdState(startPollingIfNeeded: true)
    }

    private func refreshRewardedAdState(startPollingIfNeeded: Bool) async {
        // Pro owners and Macs never see a Star ad, so don't load one or poll for it every second.
        guard !LifetimeUnlock.isActive, AdAvailability.isAllowed else {
            rewardedAdStatePollingTask?.cancel()
            rewardedAdStatePollingTask = nil
            rewardedAdPollingID = nil
            return
        }
        let nextState: AdLoadState
        if startPollingIfNeeded {
            nextState = await environment.starEarningService.prepareNextAd()
        } else {
            nextState = await environment.starEarningService.currentAdState()
        }
        applyRewardedAdState(nextState, startPollingIfNeeded: startPollingIfNeeded)
    }

    private func applyRewardedAdState(
        _ nextState: AdLoadState,
        startPollingIfNeeded: Bool
    ) {
        rewardedAdState = nextState
        if startPollingIfNeeded, nextState != .ready, !isWatchingStarAd, !LifetimeUnlock.isActive {
            startRewardedAdStatePolling()
        } else if nextState == .ready {
            rewardedAdStatePollingTask?.cancel()
            rewardedAdStatePollingTask = nil
            rewardedAdPollingID = nil
        }
    }

    private func startRewardedAdStatePolling() {
        rewardedAdStatePollingTask?.cancel()
        let operationID = UUID()
        rewardedAdPollingID = operationID
        let service = environment.starEarningService
        rewardedAdStatePollingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let state = await service.prepareNextAd()
                guard !Task.isCancelled,
                      let shouldContinue = self?.applyPolledAdState(state, operationID: operationID) else { return }
                if !shouldContinue { break }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
            self?.finishAdPolling(operationID: operationID)
        }
    }

    private func applyPolledAdState(_ state: AdLoadState, operationID: UUID) -> Bool {
        guard rewardedAdPollingID == operationID else { return false }
        // Assigning an unchanged value still publishes, so a Home that is waiting for an ad
        // would re-render every second for nothing.
        if rewardedAdState != state { rewardedAdState = state }
        return state != .ready && !isWatchingStarAd && !LifetimeUnlock.isActive
    }

    private func finishAdPolling(operationID: UUID) {
        guard rewardedAdPollingID == operationID else { return }
        rewardedAdPollingID = nil
        rewardedAdStatePollingTask = nil
    }

    private func clearActiveStarCharge(for review: PreparedEncodingReview) {
        guard activeStarCharge?.planID == review.job.plan.id else {
            return
        }
        activeStarCharge = nil
    }

    private func refundActiveStarChargeIfNeeded(for review: PreparedEncodingReview) {
        guard activeStarCharge?.planID == review.job.plan.id else {
            return
        }
        refundActiveStarCharge()
    }

    private func refundActiveStarCharge() {
        guard let chargedSource = activeStarCharge else {
            return
        }
        // Owed first, charge cleared second: stopping between the two must not lose the Star.
        owedStarCredits.append(OwedStarCredit(kind: .refund, source: chargedSource.sourceName))
        activeStarCharge = nil
        Task { @MainActor [weak self] in
            await self?.settleOwedStarCredits()
        }
    }

    /// Writes the Stars the user is owed. One whose write still fails after its retries stays owed, also across
    /// launches, and is tried again the next time Stars are read, so a locked Keychain or a full disk does not
    /// cost the user the Star.
    private func settleOwedStarCredits() async {
        for credit in owedStarCredits where !settlingStarCreditIDs.contains(credit.id) {
            settlingStarCreditIDs.insert(credit.id)
            let isPaid = await writeOwedStar(credit)
            settlingStarCreditIDs.remove(credit.id)
            if isPaid {
                owedStarCredits.removeAll { $0.id == credit.id }
            }
        }
    }

    private func writeOwedStar(_ credit: OwedStarCredit) async -> Bool {
        let wallet = environment.starWalletStore
        let metadata = ["kind": credit.kind.rawValue, "source": credit.source]
        do {
            starWalletSnapshot = try await StarCreditRetry.run {
                switch credit.kind {
                case .refund: return try await wallet.refundStar(source: credit.source)
                case .adReward: return try await wallet.earnStar(source: credit.source)
                }
            }
            AppLogger.info(
                "Owed Star written",
                category: .encoding,
                metadata: metadata.merging(["balance": "\(starWalletSnapshot.balance)"]) { $1 }
            )
            return true
        } catch {
            AppLogger.error(
                "Owed Star could not be written; kept for the next attempt",
                category: .encoding,
                metadata: metadata.merging(["error": error.localizedDescription]) { $1 }
            )
            return false
        }
    }

    /// A conversion that was charged and then ended with the app, by a crash or because the system stopped it,
    /// gets its Star back. If its video was finished and still waits to be saved, the Star was well spent.
    private func refundInterruptedStarChargeIfNeeded() async {
        guard let charge = interruptedStarCharge else {
            return
        }
        interruptedStarCharge = nil
        let waiting = (try? await environment.pendingSaveStore.loadPendingStates()) ?? []
        if activeStarCharge == nil {
            environment.starChargeJournal.activeCharge = nil
        }
        guard !waiting.contains(where: { $0.planID == charge.planID }) else {
            return
        }
        AppLogger.warning(
            "A conversion ended with the app; its Star is refunded",
            category: .encoding,
            metadata: ["source": charge.sourceName, "plan": charge.planID.uuidString]
        )
        owedStarCredits.append(OwedStarCredit(kind: .refund, source: charge.sourceName))
    }

    func handleFolderPickerSelection(urls: [URL]) {
        let selectedURLs = urls.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        guard !selectedURLs.isEmpty else {
            return
        }

        let folderURLs = selectedURLs.filter(selectedURLIsDirectory)
        let fileURLs = supportedVideoFileURLs(from: selectedURLs)
        let skippedFileCount = selectedURLs.count - folderURLs.count - fileURLs.count
        if skippedFileCount > 0 {
            AppLogger.info(
                "Unsupported files skipped from picker selection",
                category: .fileImport,
                metadata: ["count": "\(skippedFileCount)"]
            )
        }
        if !fileURLs.isEmpty {
            if fileURLs.count == 1 {
                startFilesFlow(url: fileURLs[0])
            } else {
                startFilesFlow(urls: fileURLs)
            }
            return
        }

        guard let folderURL = folderURLs.first else {
            AppLogger.warning(
                "Picker selection ignored because it contains no supported videos or folders",
                category: .fileImport
            )
            return
        }
        startFolderFlow(url: folderURL)
    }

    func openImportBrowser(mode: HomeImportBrowserMode) {
        guard canStartNewSourceFlow() else {
            return
        }
        guard state.canSelectSource else {
            AppLogger.warning(
                "Import browser ignored because source selection is disabled",
                category: .fileImport,
                metadata: ["mode": mode.rawValue, "state": "\(state)"]
            )
            return
        }

        if importBrowserMode != mode {
            clearImportBrowserState(stoppingAccess: true)
        }
        importBrowserMode = mode
        refreshImportBrowser()
    }

    func openImportBrowserRoot(url: URL, mode: HomeImportBrowserMode) {
        openImportBrowserRoot(url: url, mode: mode, authorizedRootURL: nil)
    }

    func openImportBrowserRoot(url: URL, mode: HomeImportBrowserMode, authorizedRootURL: URL?) {
        guard canStartNewSourceFlow() else {
            return
        }
        guard state.canSelectSource else {
            AppLogger.warning(
                "Import browser root ignored because source selection is disabled",
                category: .fileImport,
                metadata: ["mode": mode.rawValue, "state": "\(state)"]
            )
            return
        }

        AppLogger.info(
            "Import browser root opened",
            category: .fileImport,
            metadata: ["mode": mode.rawValue, "name": url.lastPathComponent]
        )
        dismissPreview()
        activeTask?.cancel()
        selectionInspectionTask?.cancel()
        previewInspectionTask?.cancel()
        currentReview = nil
        standaloneSelectedQueueIDs.removeAll()
        resetMultiFileEncodingDecision()
        lastBatchFileCards = []
        folderPreviewContext = nil
        folderBatch = nil
        let standardizedURL = url.standardizedFileURL
        let authorizedRootURL = authorizedRootURL?.standardizedFileURL
        let scopedURLs = [authorizedRootURL, standardizedURL].compactMap { $0 }
        beginSecurityScopedAccessIfNeeded(for: scopedURLs)
        let scope = importBrowserNavigationScope(
            for: standardizedURL,
            authorizedRootURL: authorizedRootURL
        )
        importBrowserMode = mode
        importBrowserRootURL = scope.rootURL
        importBrowserRootDisplayName = scope.displayName
        importBrowserCurrentURL = standardizedURL
        importBrowserHistory = []
        importBrowserSelectedFileURLs = []
        selectAllImportBrowserFilesIfNeeded(in: standardizedURL)
        refreshImportBrowser()
        state = .idle
    }

    func dismissImportBrowser() {
        clearImportBrowserState(stoppingAccess: true)
    }

    func navigateImportBrowserIntoFolder(id: String) {
        guard let folder = importBrowserFolders.first(where: { $0.id == id }) else {
            return
        }
        if importBrowserCurrentURL == nil {
            openImportBrowserRoot(
                url: URL(fileURLWithPath: folder.id),
                mode: importBrowserMode ?? .files
            )
            return
        }

        guard let currentURL = importBrowserCurrentURL else {
            return
        }
        importBrowserHistory.append(currentURL)
        let nextURL = URL(fileURLWithPath: folder.id).standardizedFileURL
        importBrowserCurrentURL = nextURL
        selectAllImportBrowserFilesIfNeeded(in: nextURL)
        refreshImportBrowser()
    }

    func navigateImportBrowserBack() {
        guard let previousURL = importBrowserHistory.popLast() else {
            guard importBrowserRootURL != nil else {
                return
            }
            importBrowserRootURL = nil
            importBrowserRootDisplayName = nil
            importBrowserCurrentURL = nil
            importBrowserHistory = []
            importBrowserSelectedFileURLs = []
            stopSecurityScopedAccess()
            refreshImportBrowser()
            return
        }
        importBrowserCurrentURL = previousURL
        selectAllImportBrowserFilesIfNeeded(in: previousURL)
        refreshImportBrowser()
    }

    func navigateImportBrowserUp() {
        guard let rootURL = importBrowserRootURL?.standardizedFileURL,
              let currentURL = importBrowserCurrentURL?.standardizedFileURL,
              currentURL != rootURL else {
            guard importBrowserRootURL != nil else {
                return
            }
            importBrowserRootURL = nil
            importBrowserRootDisplayName = nil
            importBrowserCurrentURL = nil
            importBrowserHistory = []
            importBrowserSelectedFileURLs = []
            stopSecurityScopedAccess()
            refreshImportBrowser()
            return
        }

        let parentURL = currentURL.deletingLastPathComponent()
        guard importBrowserURL(parentURL, isInsideRoot: rootURL) else {
            return
        }
        importBrowserHistory.append(currentURL)
        importBrowserCurrentURL = parentURL
        selectAllImportBrowserFilesIfNeeded(in: parentURL)
        refreshImportBrowser()
    }

    func toggleImportBrowserFileSelection(id: String) {
        guard importBrowserMode != nil,
              importBrowserFiles.contains(where: { $0.id == id }) else {
            return
        }
        let url = URL(fileURLWithPath: id).standardizedFileURL
        if importBrowserSelectedFileURLs.contains(url) {
            importBrowserSelectedFileURLs.remove(url)
        } else {
            importBrowserSelectedFileURLs.insert(url)
        }
        refreshImportBrowser()
    }

    func importFromImportBrowser() {
        guard let mode = importBrowserMode,
              let currentURL = importBrowserCurrentURL else {
            return
        }

        switch mode {
        case .files:
            let selectedURLs = importBrowserSelectedFileURLs.sorted {
                $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
            }
            guard !selectedURLs.isEmpty else {
                AppLogger.warning("Import browser file import ignored because no files are selected", category: .fileImport)
                return
            }
            let rootURL = importBrowserRootURL
            clearImportBrowserState(stoppingAccess: false)
            openFilesPreviewBrowser(urls: selectedURLs, securityScopedRootURL: rootURL)
        case .folder:
            let visibleFileURLs = Set(importBrowserFiles.map { URL(fileURLWithPath: $0.id).standardizedFileURL })
            let selectedURLs = importBrowserSelectedFileURLs
                .filter { visibleFileURLs.contains($0.standardizedFileURL) }
                .sorted {
                    $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
                }
            guard !selectedURLs.isEmpty else {
                AppLogger.warning("Import browser folder import ignored because no files are selected", category: .fileImport)
                return
            }
            let rootURL = importBrowserRootURL
            clearImportBrowserState(stoppingAccess: false)
            openFolderSelectionPreviewBrowser(
                folderURL: currentURL,
                fileURLs: selectedURLs,
                securityScopedRootURL: rootURL
            )
        }
    }

    func openFilesPreviewBrowser(urls: [URL]) {
        openFilesPreviewBrowser(urls: urls, securityScopedRootURL: nil)
    }

    private func openFilesPreviewBrowser(urls: [URL], securityScopedRootURL: URL?) {
        AppLogger.info(
            "Files preview browser requested",
            category: .fileImport,
            metadata: [
                "count": "\(urls.count)",
                "names": urls.map(\.lastPathComponent).joined(separator: "|")
            ]
        )
        guard canStartNewSourceFlow() else {
            return
        }
        guard state.canSelectSource else {
            AppLogger.warning(
                "Files preview browser ignored because source selection is disabled",
                category: .fileImport,
                metadata: ["state": "\(state)"]
            )
            return
        }

        let selectedURLs = supportedVideoFileURLs(from: urls)
        guard !selectedURLs.isEmpty else {
            AppLogger.warning("Files preview browser ignored because no files were selected", category: .fileImport)
            return
        }

        let title = filesPreviewBrowserTitle(for: selectedURLs)
        dismissPreview()
        activeTask?.cancel()
        selectionInspectionTask?.cancel()
        previewInspectionTask?.cancel()
        currentReview = nil
        standaloneSelectedQueueIDs.removeAll()
        resetMultiFileEncodingDecision()
        lastBatchFileCards = []
        folderPreviewContext = nil
        folderBatch = FolderEncodingBatch(
            folderName: title,
            sourceKind: .files,
            fileURLs: selectedURLs
        )
        let scopedURLs = ([securityScopedRootURL].compactMap { $0 } + selectedURLs)
        beginSecurityScopedAccessIfNeeded(for: scopedURLs)
        folderPreviewContext = FolderPreviewContext(
            id: "selected-files-\(UUID().uuidString)",
            folderName: title,
            fileCount: selectedURLs.count
        )
        state = .idle
    }

    private func openFolderSelectionPreviewBrowser(
        folderURL: URL,
        fileURLs: [URL],
        securityScopedRootURL: URL?
    ) {
        AppLogger.info(
            "Folder selection preview browser requested",
            category: .folderImport,
            metadata: [
                "folder": folderURL.lastPathComponent,
                "count": "\(fileURLs.count)",
                "names": fileURLs.map(\.lastPathComponent).joined(separator: "|")
            ]
        )
        guard canStartNewSourceFlow() else {
            return
        }
        guard state.canSelectSource else {
            AppLogger.warning(
                "Folder selection preview browser ignored because source selection is disabled",
                category: .folderImport,
                metadata: ["state": "\(state)"]
            )
            return
        }

        let selectedURLs = fileURLs.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        guard !selectedURLs.isEmpty else {
            AppLogger.warning("Folder selection preview browser ignored because no files were selected", category: .folderImport)
            return
        }

        dismissPreview()
        activeTask?.cancel()
        selectionInspectionTask?.cancel()
        previewInspectionTask?.cancel()
        currentReview = nil
        standaloneSelectedQueueIDs.removeAll()
        resetMultiFileEncodingDecision()
        lastBatchFileCards = []
        folderPreviewContext = nil
        folderBatch = FolderEncodingBatch(
            folderURL: folderURL,
            folderName: folderURL.lastPathComponent,
            sourceKind: .folder,
            fileURLs: selectedURLs
        )
        let scopedURLs = ([securityScopedRootURL].compactMap { $0 } + [folderURL] + selectedURLs)
        beginSecurityScopedAccessIfNeeded(for: scopedURLs)
        folderPreviewContext = FolderPreviewContext(
            id: "\(folderURL.standardizedFileURL.absoluteString)-selected-\(UUID().uuidString)",
            folderName: folderURL.lastPathComponent,
            fileCount: selectedURLs.count
        )
        state = .idle
    }

    /// `presentsPlayer`: true when another app handed the video over to be played (Files "Open in",
    /// Share). Adding a file with the File button passes false: it only joins the list.
    func openExternalPlayerFile(url: URL, presentsPlayer: Bool = false) {
        AppLogger.info(
            "External player file routed into queue flow",
            category: .fileImport,
            metadata: ["name": url.lastPathComponent, "presentsPlayer": "\(presentsPlayer)"]
        )
        startFilesFlow(
            url: url,
            autoStartAfterPrepare: false,
            autoOpenPreviewAfterPrepare: true,
            presentsPreviewAfterPrepare: presentsPlayer
        )
    }

    #if DEBUG
    func openDebugFileAndStartEncoding(url: URL) {
        AppLogger.info(
            "Debug file routed into auto-start encoding flow",
            category: .fileImport,
            metadata: ["name": url.lastPathComponent]
        )
        startFilesFlow(url: url, autoStartAfterPrepare: true)
    }

    func openDebugFileAndAutoOpenPreview(url: URL) {
        AppLogger.info(
            "Debug file routed into auto-preview flow",
            category: .fileImport,
            metadata: ["name": url.lastPathComponent]
        )
        startFilesFlow(url: url, autoStartAfterPrepare: false, autoOpenPreviewAfterPrepare: true)
    }
    #endif

    func startFilesFlow(url: URL) {
        startFilesFlow(url: url, autoStartAfterPrepare: false)
    }

    private func startFilesFlow(
        url: URL,
        autoStartAfterPrepare: Bool,
        autoOpenPreviewAfterPrepare: Bool = false,
        presentsPreviewAfterPrepare: Bool? = nil,
        securityScopedRootURL: URL? = nil,
        knownPreviewURLs: [URL]? = nil
    ) {
        AppLogger.info(
            "Single file flow started",
            category: .fileImport,
            metadata: [
                "name": url.lastPathComponent,
                "autoStart": "\(autoStartAfterPrepare)",
                "autoOpenPreview": "\(autoOpenPreviewAfterPrepare)"
            ]
        )
        guard state.canSelectSource, canStartNewSourceFlow() else {
            return
        }
        dismissPreview()
        selectionInspectionTask?.cancel()
        folderBatch = nil
        folderPreviewContext = nil
        currentReview = nil
        standaloneSelectedQueueIDs.removeAll()
        resetMultiFileEncodingDecision()
        lastBatchFileCards = []
        let source = HomeSelectedSource(
            kind: .files,
            displayName: url.lastPathComponent,
            url: url
        )
        let authorizedFolders = [securityScopedRootURL].compactMap { $0 } + storedPreviewFolderAccess(for: url)
        beginSecurityScopedAccessIfNeeded(for: authorizedFolders + [url, url.deletingLastPathComponent()])
        prepareSingleFilePreviewContext(for: url, knownURLs: knownPreviewURLs)
        prepareEncodingFlow(
            source: source,
            autoStartAfterPrepare: autoStartAfterPrepare,
            autoOpenPreviewAfterPrepare: autoOpenPreviewAfterPrepare,
            presentsPreviewAfterPrepare: presentsPreviewAfterPrepare
        )
    }

    func startFilesFlow(urls: [URL]) {
        AppLogger.info(
            "Multiple file flow requested",
            category: .fileImport,
            metadata: [
                "count": "\(urls.count)",
                "names": urls.map(\.lastPathComponent).joined(separator: "|")
            ]
        )
        guard canStartNewSourceFlow() else {
            return
        }
        let selectedURLs = supportedVideoFileURLs(from: urls)
        guard let firstURL = selectedURLs.first else {
            return
        }
        guard selectedURLs.count > 1 else {
            startFilesFlow(url: firstURL)
            return
        }
        guard state.canSelectSource else {
            AppLogger.warning(
                "Multiple file flow ignored because source selection is disabled",
                category: .fileImport,
                metadata: ["state": "\(state)"]
            )
            return
        }

        dismissPreview()
        activeTask?.cancel()
        selectionInspectionTask?.cancel()
        currentReview = nil
        standaloneSelectedQueueIDs.removeAll()
        resetMultiFileEncodingDecision()
        lastBatchFileCards = []
        folderPreviewContext = nil
        folderBatch = FolderEncodingBatch(
            folderName: "Selected files",
            sourceKind: .files,
            fileURLs: selectedURLs
        )
        beginSecurityScopedAccessIfNeeded(for: selectedURLs)
        preflightCurrentBatchThenPrepareFirst(displayName: "Selected files")
    }

    func startFolderFlow(url: URL) {
        startFolderFlow(url: url, securityScopedRootURL: nil)
    }

    private func startFolderFlow(url: URL, securityScopedRootURL: URL?) {
        guard canStartNewSourceFlow() else {
            return
        }
        guard state.canSelectSource else {
            AppLogger.warning(
                "Folder flow ignored because source selection is disabled",
                category: .folderImport,
                metadata: ["name": url.lastPathComponent]
            )
            return
        }

        AppLogger.info(
            "Folder flow started",
            category: .folderImport,
            metadata: ["name": url.lastPathComponent]
        )
        dismissPreview()
        activeTask?.cancel()
        selectionInspectionTask?.cancel()
        currentReview = nil
        resetMultiFileEncodingDecision()
        lastBatchFileCards = []
        folderPreviewContext = nil
        folderBatch = nil
        let scopedURLs = ([securityScopedRootURL].compactMap { $0 } + [url])
        beginSecurityScopedAccessIfNeeded(for: scopedURLs)

        do {
            let fileURLs = try videoFileURLs(in: url)
            rememberPreviewFolderAccess(securityScopedRootURL ?? url)
            AppLogger.info(
                "Folder video scan completed",
                category: .folderImport,
                metadata: [
                    "folder": url.lastPathComponent,
                    "count": "\(fileURLs.count)",
                    "names": fileURLs.map(\.lastPathComponent).joined(separator: "|")
                ]
            )
            guard !fileURLs.isEmpty else {
                throw TaptionVideoCoreError.finalSaveFailed("This folder does not contain supported video files.")
            }

            folderBatch = FolderEncodingBatch(
                folderURL: url,
                folderName: url.lastPathComponent,
                sourceKind: .folder,
                fileURLs: fileURLs
            )
            folderPreviewContext = FolderPreviewContext(
                id: url.standardizedFileURL.absoluteString,
                folderName: url.lastPathComponent,
                fileCount: fileURLs.count
            )
            state = .idle
        } catch {
            AppLogger.error(
                "Folder flow failed",
                category: .folderImport,
                metadata: [
                    "name": url.lastPathComponent,
                    "error": error.localizedDescription
                ]
            )
            stopSecurityScopedAccess()
            state = .failed(HomeErrorPresenter.error(
                title: String(localized: "Folder failed"),
                summary: String(localized: "The selected folder could not be opened."),
                recovery: String(localized: "Choose the folder again from Files and keep BOKKI Encoder open until the queue appears."),
                error: error
            ))
            requestSessionEndAd(reason: .failedEncoding)
        }
    }

    func openSampleLibrary(fileManager: FileManager = .default) {
        guard canStartNewSourceFlow() else {
            return
        }
        guard state.canSelectSource else {
            AppLogger.warning(
                "Sample library ignored because source selection is disabled",
                category: .folderImport,
                metadata: ["state": "\(state)"]
            )
            return
        }

        do {
            var sampleFolderURL = try TaptionTestVideoSeeder.documentsSampleFolderURL(fileManager: fileManager)
            var isDirectory: ObjCBool = false
            if !fileManager.fileExists(atPath: sampleFolderURL.path, isDirectory: &isDirectory) || !isDirectory.boolValue {
                TaptionTestVideoSeeder.seedBundledSamplesIntoDocuments(fileManager: fileManager)
                sampleFolderURL = try TaptionTestVideoSeeder.documentsSampleFolderURL(fileManager: fileManager)
            }

            AppLogger.info(
                "Sample library opened without Files picker",
                category: .folderImport,
                metadata: ["path": sampleFolderURL.path]
            )
            startFolderFlow(url: sampleFolderURL)
        } catch {
            AppLogger.error(
                "Sample library failed",
                category: .folderImport,
                metadata: ["error": error.localizedDescription]
            )
            state = .failed(HomeErrorPresenter.error(
                title: String(localized: "Samples failed"),
                summary: String(localized: "The sample library could not be prepared."),
                recovery: String(localized: "Reset the samples and try opening the sample library again."),
                error: error
            ))
            requestSessionEndAd(reason: .failedEncoding)
        }
    }

    func startPhotosFlow(url: URL, displayName: String) {
        AppLogger.info(
            "Photos flow started",
            category: .photosImport,
            metadata: ["name": displayName]
        )
        // A picker import can finish after a conversion has started, and must not take its place.
        guard state.canSelectSource else {
            AppLogger.info("Photos video ignored because another job is running", category: .photosImport)
            return
        }
        guard canStartNewSourceFlow() else {
            return
        }
        // The previous import is replaced now, so its copy can go.
        PhotoImportStorage.sweepStaleImports(keeping: [url])
        dismissPreview()
        beginSecurityScopedAccessIfNeeded(for: [])
        selectionInspectionTask?.cancel()
        folderBatch = nil
        folderPreviewContext = nil
        currentReview = nil
        standaloneSelectedQueueIDs.removeAll()
        resetMultiFileEncodingDecision()
        lastBatchFileCards = []
        let source = HomeSelectedSource(
            kind: .photos,
            displayName: displayName,
            url: url
        )
        prepareEncodingFlow(source: source, autoOpenPreviewAfterPrepare: false)
    }

    func startPhotoLibraryFlow(_ selection: PhotoLibrarySelection) {
        guard state.canSelectSource, canStartNewSourceFlow() else { return }
        var seen: Set<String> = []
        let videos = selection.videos.filter { seen.insert($0.id).inserted }
        guard let selected = videos.first(where: { $0.id == selection.selectedID }) else { return }
        dismissPreview()
        activeTask?.cancel()
        selectionInspectionTask?.cancel()
        folderBatch = nil
        folderPreviewContext = nil
        currentReview = nil
        standaloneSelectedQueueIDs.removeAll()
        resetMultiFileEncodingDecision()
        lastBatchFileCards = []
        beginSecurityScopedAccessIfNeeded(for: [])
        PhotoImportStorage.sweepStaleImports(keeping: [])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("TaptionAlbumImports", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let entries = videos.map { video in
            (directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                .appendingPathComponent(URL(fileURLWithPath: video.fileName).lastPathComponent), video)
        }
        guard let selectedURL = entries.first(where: { $0.1.id == selected.id })?.0 else { return }
        // Several videos chosen together are all queued; a single tap queues only the tapped one.
        let chosenIDs = Set(selection.queuedIDs)
        let queuedURLs = chosenIDs.count > 1
            ? entries.filter { chosenIDs.contains($0.1.id) }.map { $0.0 }
            : [selectedURL]
        var context = SingleFilePreviewContext(initialURL: selectedURL, fileURLs: entries.map { $0.0 }, queuedURLs: queuedURLs)
        context.sourceKind = .photos
        context.sourceName = selection.albumName
        context.photoVideos = Dictionary(uniqueKeysWithValues: entries)
        singleFilePreviewContext = context
        let source = HomeSelectedSource(kind: .photos, displayName: selected.fileName, url: selectedURL)
        state = .importing(source)
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.photoVideoLoader.loadVideo(selected, to: selectedURL)
                guard self.singleFilePreviewContext?.id == context.id else { return }
                guard !Task.isCancelled else {
                    self.finishPhotoImportCancellation()
                    return
                }
                if queuedURLs.count > 1 {
                    // Every chosen video has to be on disk before the queue is inspected and priced.
                    for url in queuedURLs where url != selectedURL {
                        guard let video = context.photoVideos[url] else { continue }
                        try await self.photoVideoLoader.loadVideo(video, to: url)
                        guard self.singleFilePreviewContext?.id == context.id else { return }
                        try Task.checkCancellation()
                    }
                    self.folderBatch = FolderEncodingBatch(
                        folderURL: nil, folderName: selection.albumName,
                        sourceKind: .photos, fileURLs: queuedURLs)
                    self.preflightCurrentBatchThenPrepareFirst(displayName: selection.albumName)
                    return
                }
                self.prepareEncodingFlow(source: source, autoOpenPreviewAfterPrepare: true,
                                         presentsPreviewAfterPrepare: false,
                                         deferEncodingPreparationUntilStart: true, allowsBusyState: true)
            } catch is CancellationError {
                if self.singleFilePreviewContext?.id == context.id { self.finishPhotoImportCancellation() }
            } catch {
                guard self.singleFilePreviewContext?.id == context.id else { return }
                // The export can fail with its own error while a cancel is in flight. Leaving it
                // unhandled would keep the screen in "Cancelling" with nothing left to finish it.
                guard !Task.isCancelled else {
                    self.finishPhotoImportCancellation()
                    return
                }
                self.fail(message: error.localizedDescription)
            }
        }
    }

    private func finishPhotoImportCancellation() {
        if state == .cancelling { state = .cancelled }
    }

    private func sourceDisplayName(for url: URL) -> String {
        singleFilePreviewContext?.displayName(for: url) ?? url.lastPathComponent
    }

    func toggleQueueFileSelection(id: String) {
        guard !state.isBusy else {
            AppLogger.info("Queue selection ignored because encoder is busy", category: .ui)
            return
        }

        if var batch = folderBatch,
           let selectedURL = queueURL(for: id, in: batch) {
            if batch.multiSelectedURLs.contains(selectedURL) {
                batch.multiSelectedURLs.remove(selectedURL)
            } else {
                batch.multiSelectedURLs.insert(selectedURL)
            }
            folderBatch = batch
            objectWillChange.send()
            AppLogger.info(
                "Queue item selection toggled",
                category: .ui,
                metadata: [
                    "name": selectedURL.lastPathComponent,
                    "selectedCount": "\(batch.multiSelectedURLs.count)"
                ]
            )
            return
        }

        if case .completed = state, folderBatch == nil,
           let index = lastBatchFileCards.firstIndex(where: { $0.id == id }) {
            lastBatchFileCards[index].isMultiSelected.toggle()
            objectWillChange.send()
            AppLogger.info("Finished list row selection toggled", category: .ui, metadata: [
                "selectedCount": "\(lastBatchFileCards.filter(\.isMultiSelected).count)"
            ])
            return
        }

        guard standaloneQueueMatches(id: id) else {
            AppLogger.warning("Queue selection ignored because item was not found", category: .ui)
            return
        }
        if standaloneSelectedQueueIDs.contains(id) {
            standaloneSelectedQueueIDs.remove(id)
        } else {
            standaloneSelectedQueueIDs.insert(id)
        }
        objectWillChange.send()
        AppLogger.info(
            "Standalone queue item selection toggled",
            category: .ui,
            metadata: ["id": id, "selectedCount": "\(standaloneSelectedQueueIDs.count)"]
        )
    }

    func moveQueueFiles(draggedID: String, before targetID: String) {
        // A finished video that is not saved yet belongs to the current queue position, so the queue holds still.
        guard !state.isBusy, pendingSaveQueue.isEmpty else {
            return
        }
        guard var batch = folderBatch,
              let draggedURL = queueURL(for: draggedID, in: batch),
              let targetURL = queueURL(for: targetID, in: batch),
              draggedURL != targetURL else {
            return
        }

        let movingURLs: [URL]
        if batch.multiSelectedURLs.contains(draggedURL) {
            movingURLs = batch.fileURLs.filter { batch.multiSelectedURLs.contains($0) }
        } else {
            movingURLs = [draggedURL]
        }
        guard !movingURLs.contains(targetURL) else {
            return
        }

        let originalMovingIndices = movingURLs.compactMap { batch.fileURLs.firstIndex(of: $0) }
        guard let firstMovingIndex = originalMovingIndices.min(),
              let targetOriginalIndex = batch.fileURLs.firstIndex(of: targetURL) else {
            return
        }

        var reorderedURLs = batch.fileURLs.filter { !movingURLs.contains($0) }
        guard let targetIndex = reorderedURLs.firstIndex(of: targetURL) else {
            return
        }
        let insertionIndex = targetOriginalIndex > firstMovingIndex ? targetIndex + 1 : targetIndex
        reorderedURLs.insert(contentsOf: movingURLs, at: insertionIndex)
        batch.fileURLs = reorderedURLs
        if singleFilePreviewContext != nil {
            singleFilePreviewContext?.queuedURLs = reorderedURLs
        }
        batch = applyFolderStarBudget(to: batch)
        batch.currentIndex = queueCurrentIndex(for: batch)
        folderBatch = batch
        objectWillChange.send()
    }

    func finishQueueMove() {
        guard !state.isBusy,
              pendingSaveQueue.isEmpty,
              var batch = folderBatch else {
            return
        }
        batch = applyFolderStarBudget(to: batch)
        batch.currentIndex = firstQueueIndex(for: batch)
        folderBatch = batch

        guard let currentURL = batch.currentFileURL,
              currentReview?.source.url != currentURL else {
            return
        }

        AppLogger.info(
            "Queue order committed",
            category: .ui,
            metadata: ["next": currentURL.lastPathComponent]
        )
        dismissPreview()
        currentReview = nil
        activeTask?.cancel()
        activeTask = nil
        prepareCurrentFolderItem(autoStartAfterPrepare: false, allowsBusyState: true)
    }

    func deleteQueueFile(id: String) {
        guard !state.isBusy else {
            AppLogger.info("Queue delete ignored because encoder is busy", category: .ui)
            return
        }
        guard pendingSaveQueue.isEmpty else {
            AppLogger.info("Queue delete ignored until the pending save is done", category: .ui)
            return
        }

        if let batch = folderBatch,
           let targetURL = queueURL(for: id, in: batch) {
            // Deleting a checked row deletes every checked row; an unchecked row goes on its own.
            let deleteURLs = batch.multiSelectedURLs.contains(targetURL)
                ? batch.fileURLs.filter { batch.multiSelectedURLs.contains($0) }
                : [targetURL]
            deleteQueueURLs(deleteURLs)
            return
        }

        if removeFinishedListRow(id: id) {
            return
        }

        guard standaloneQueueMatches(id: id) else {
            AppLogger.warning("Queue delete ignored because item was not found", category: .ui)
            return
        }

        AppLogger.info("Standalone queue item deleted", category: .ui, metadata: ["id": id])
        if let url = standaloneTrimSourceURL(forCardID: id) {
            sourceCuts.removeValue(forKey: url)
        }
        trimEditorTarget = nil
        dismissPreview()
        activeTask?.cancel()
        activeTask = nil
        currentReview = nil
        standaloneSelectedQueueIDs.removeAll()
        state = .idle
        stopSecurityScopedAccess()
    }

    /// A finished list is a snapshot of the rows the batch ended with; swiping one away drops it from the
    /// list. Removing the last row returns Home to its empty state.
    private func removeFinishedListRow(id: String) -> Bool {
        guard case .completed = state, folderBatch == nil,
              lastBatchFileCards.contains(where: { $0.id == id }) else {
            return false
        }
        let removedIDs: Set<String> = lastBatchFileCards.first { $0.id == id }?.isMultiSelected == true
            ? Set(lastBatchFileCards.filter(\.isMultiSelected).map(\.id))
            : [id]
        AppLogger.info("Finished list rows removed", category: .ui, metadata: ["count": "\(removedIDs.count)"])
        lastBatchFileCards.removeAll { removedIDs.contains($0.id) }
        if var finished = finishedBatchPreview {
            finished.context.fileURLs.removeAll { removedIDs.contains($0.absoluteString) }
            finishedBatchPreview = finished.context.fileURLs.isEmpty ? nil : finished
        }
        if lastBatchFileCards.isEmpty {
            reset()
        } else {
            objectWillChange.send()
        }
        return true
    }

    // MARK: - Trim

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
                    urls.append(url)
                    self?.cutPreparation = CutPreparationProgress(done: index + 1, total: ranges.count)
                }
            } catch is CancellationError {
                // cancelCutPreparation() already cleared the progress; only the copies are left to remove.
                try? FileManager.default.removeItem(at: directory)
                return
            } catch {
                try? FileManager.default.removeItem(at: directory)
                guard !Task.isCancelled, let self else { return }
                AppLogger.error("Cut cards failed", category: .ui, metadata: ["error": error.localizedDescription])
                self.cutPreparation = nil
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
        cutPreparationTask = nil
        if let directory = cutPreparationDirectory {
            try? FileManager.default.removeItem(at: directory)
        }
        cutPreparationDirectory = nil
        cutPreparation = nil
        AppLogger.info("Cut cards cancelled", category: .ui)
    }

    private func applyCutCards(replacing sourceURL: URL, with cutURLs: [URL], directory: URL) {
        cutPreparationTask = nil
        cutPreparationDirectory = nil
        cutPreparation = nil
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

    private func removeCutCopies(of urls: [URL]) {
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
    private func standaloneTrimSourceURL(forCardID id: String) -> URL? {
        guard folderBatch == nil, lastBatchFileCards.isEmpty,
              let review = currentReview ?? state.preparedEncodingReview,
              id == review.source.displayName
                || id == review.source.url.absoluteString
                || id == review.source.id.uuidString else {
            return nil
        }
        return review.source.url
    }

    private func isFinishedBatchItem(_ url: URL) -> Bool {
        folderBatch?.itemStates[url]?.isFinished == true
    }

    func openPreviewForFileCard(id: String) {
        if let url = singleFilePreviewContext?.fileURLs.first(where: { $0.absoluteString == id }),
           openSingleFileSiblingPreview(url: url) { return }
        if openBatchPreviewForFileCard(id: id) {
            return
        }
        if openFinishedBatchPreview(id: id) {
            return
        }

        guard !state.isBusy else {
            AppLogger.info(
                "Preview ignored because the encoder is busy",
                category: .ui,
                metadata: ["id": id]
            )
            return
        }

        guard let preview = currentReviewPreview(for: id) else {
            AppLogger.warning("File card preview ignored because item was not found", category: .ui)
            return
        }

        presentPreview(preview)
    }

    /// A finished list keeps its rows on screen; tapping one plays the source again. The queue is gone by
    /// then, so the preview context saved at the end of the batch is put back and file access re-acquired.
    private func openFinishedBatchPreview(id: String) -> Bool {
        guard case .completed = state, !lastBatchFileCards.isEmpty,
              let finished = finishedBatchPreview,
              let url = finished.context.fileURLs.first(where: { $0.absoluteString == id }) else {
            return false
        }
        securityScopedAccess.replace(with: finished.scopeURLs)
        singleFilePreviewContext = finished.context
        AppLogger.info("Finished list row opened for preview", category: .ui,
                       metadata: ["name": finished.context.displayName(for: url)])
        return openSingleFileSiblingPreview(url: url)
    }

    func openConnectedFilesFolder(_ folderURL: URL) {
        startFolderFlow(url: folderURL)
        guard folderPreviewContext != nil else { return }
        folderPreviewContext?.selectsSingleFile = true
        folderBatch?.sourceKind = .files
    }

    func selectFolderPreviewFile(id: String) {
        if folderPreviewContext?.selectsSingleFile == true,
           let batch = folderBatch, let folder = batch.folderURL,
           let url = batch.fileURLs.first(where: { $0.absoluteString == id }) {
            startFilesFlow(url: url, autoStartAfterPrepare: false,
                           autoOpenPreviewAfterPrepare: true, presentsPreviewAfterPrepare: false,
                           securityScopedRootURL: folder, knownPreviewURLs: batch.fileURLs)
            return
        }
        _ = openBatchPreviewForFileCard(id: id)
    }

    func importFolderPreviewBatch() {
        guard let context = folderPreviewContext,
              folderBatch != nil else {
            AppLogger.warning("Folder preview import ignored because no preview batch exists", category: .folderImport)
            return
        }
        AppLogger.info(
            "Folder preview import accepted",
            category: .folderImport,
            metadata: [
                "name": context.folderName,
                "count": "\(context.fileCount)"
            ]
        )
        folderPreviewContext = nil
        preflightCurrentBatchThenPrepareFirst(displayName: context.folderName)
    }

    func dismissFolderPreviewBrowser() {
        guard let context = folderPreviewContext else {
            return
        }
        AppLogger.info(
            "Folder preview browser dismissed",
            category: .folderImport,
            metadata: ["name": context.folderName]
        )
        folderPreviewContext = nil
        folderBatch = nil
        selectionInspectionTask?.cancel()
        selectionInspectionTask = nil
        stopSecurityScopedAccess()
        if !state.isBusy {
            state = .idle
        }
    }

    func dismissPreview() {
        previewInspectionTask?.cancel()
        previewInspectionTask = nil
        if let activePreview {
            AppLogger.info(
                "Queue preview dismissed",
                category: .ui,
                metadata: ["name": activePreview.displayName]
            )
        }
        activePreview = nil
        miniPlayerPreview = nil
    }

    func isPreviewAddedToList(_ preview: QueueVideoPreview) -> Bool {
        if let context = singleFilePreviewContext, context.fileURLs.contains(preview.sourceURL) {
            return context.queuedURLs.contains(preview.sourceURL)
        }
        if folderPreviewContext != nil {
            return previewAddedToListURLs.contains(preview.sourceURL)
        }
        if let batch = folderBatch {
            return batch.fileURLs.contains(preview.sourceURL)
        }
        return (currentReview ?? state.preparedEncodingReview)?.source.url == preview.sourceURL
    }

    func canAddPreviewToList(_ preview: QueueVideoPreview) -> Bool {
        if let context = singleFilePreviewContext, context.fileURLs.contains(preview.sourceURL) {
            return activePreview?.id == preview.id && activePreview?.sourceURL == preview.sourceURL
                && !state.isBusy && state.canSelectSource && !context.queuedURLs.contains(preview.sourceURL)
        }
        guard activePreview?.id == preview.id,
              activePreview?.sourceURL == preview.sourceURL,
              !state.isBusy, state.canSelectSource,
              folderPreviewContext != nil,
              !isPreviewAddedToList(preview) else { return false }
        return folderBatch?.fileURLs.contains(preview.sourceURL) == true
    }

    @discardableResult
    func addPreviewToList(_ preview: QueueVideoPreview) -> Bool {
        guard canAddPreviewToList(preview) else { return false }
        if singleFilePreviewContext?.fileURLs.contains(preview.sourceURL) == true {
            singleFilePreviewContext?.queuedURLs.append(preview.sourceURL)
            return true
        }
        // Keep the browser and player alive. Membership changes must never
        // replace the current preview, seek, pause or prepare an encoding job.
        previewAddedToListURLs.append(preview.sourceURL)
        AppLogger.info("Preview added to conversion list", category: .ui,
                       metadata: ["name": preview.displayName])
        return true
    }

    func closePreviewFromPlayer() {
        guard activePreview != nil else { return }
        if let context = singleFilePreviewContext {
            dismissPreview()
            // Playing a row of a finished list changes nothing: the saved video's source is still the
            // current review, which would otherwise look like a queue edit and rebuild an empty queue.
            if case .completed = state, folderBatch == nil, context.queuedURLs.isEmpty,
               !lastBatchFileCards.isEmpty {
                return
            }
            let existing = folderBatch?.fileURLs ?? [(currentReview ?? state.preparedEncodingReview)?.source.url].compactMap { $0 }
            guard existing != context.queuedURLs else { return }
            var batch = FolderEncodingBatch(folderURL: context.sourceKind == .photos ? nil : context.initialURL.deletingLastPathComponent(),
                folderName: context.sourceName ?? context.initialURL.deletingLastPathComponent().lastPathComponent,
                sourceKind: context.sourceKind, fileURLs: context.queuedURLs)
            for url in context.queuedURLs { batch.itemStates[url] = context.items[url] }
            folderBatch = batch
            currentReview = nil
            guard let first = batch.currentFileURL else { return }
            prepareEncodingFlow(source: HomeSelectedSource(kind: context.sourceKind, displayName: context.displayName(for: first), url: first),
                deferEncodingPreparationUntilStart: true, preinspectedAsset: context.items[first]?.asset)
            return
        }
        let browserBatch = folderPreviewContext == nil ? nil : folderBatch
        let addedURLs = previewAddedToListURLs
        dismissPreview()
        guard let batch = browserBatch, !addedURLs.isEmpty else { return }
        if let initial = addedURLs.first {
            var context = SingleFilePreviewContext(initialURL: initial, fileURLs: batch.fileURLs, queuedURLs: addedURLs)
            context.sourceKind = batch.sourceKind
            context.sourceName = batch.folderName
            context.items = batch.itemStates
            singleFilePreviewContext = context
        }

        var queuedBatch = FolderEncodingBatch(
            folderURL: batch.folderURL,
            folderName: batch.folderName,
            sourceKind: batch.sourceKind,
            fileURLs: addedURLs
        )
        for url in addedURLs { queuedBatch.itemStates[url] = batch.itemStates[url] }
        selectionInspectionTask?.cancel()
        selectionInspectionTask = nil
        folderBatch = queuedBatch
        folderPreviewContext = nil
        currentReview = nil
        resetMultiFileEncodingDecision()
        guard let firstURL = queuedBatch.currentFileURL else { return }
        prepareEncodingFlow(
            source: HomeSelectedSource(kind: batch.sourceKind,
                                       displayName: firstURL.lastPathComponent, url: firstURL),
            deferEncodingPreparationUntilStart: true,
            preinspectedAsset: queuedBatch.itemStates[firstURL]?.asset
        )
    }

    func minimizePreview(_ preview: QueueVideoPreview, snapshot: QueuePreviewPlaybackSnapshot? = nil) {
        guard activePreview?.id == preview.id else { return }
        previewInspectionTask?.cancel()
        previewInspectionTask = nil
        var handoffPreview = preview
        handoffPreview.playbackSnapshot = snapshot ?? preview.playbackSnapshot
        activePreview = nil
        miniPlayerPreview = handoffPreview
    }

    func dismissMiniPreview() {
        if let preview = miniPlayerPreview {
            AppLogger.info("Queue mini player closed", category: .ui,
                           metadata: ["name": preview.displayName])
        }
        miniPlayerPreview = nil
    }

    func restorePreview(_ preview: QueueVideoPreview, snapshot: QueuePreviewPlaybackSnapshot? = nil) {
        guard var handoffPreview = miniPlayerPreview, handoffPreview.id == preview.id else { return }
        handoffPreview.playbackSnapshot = snapshot ?? handoffPreview.playbackSnapshot
        AppLogger.info(
            "Queue mini player restored to full preview",
            category: .ui,
            metadata: ["name": preview.displayName]
        )
        presentPreview(handoffPreview)
    }

    func openPreviousPreview() {
        openAdjacentPreview(offset: -1)
    }

    func openNextPreview() {
        openAdjacentPreview(offset: 1)
    }

    func selectFileCard(id: String) {
        guard var batch = folderBatch,
              let selectedURL = batch.fileURLs.first(where: { $0.absoluteString == id }) else {
            // A finished list has nothing left to prepare: a tap clears the checks, or plays the row.
            if case .completed = state, lastBatchFileCards.contains(where: { $0.id == id }) {
                if lastBatchFileCards.contains(where: \.isMultiSelected) {
                    for index in lastBatchFileCards.indices { lastBatchFileCards[index].isMultiSelected = false }
                    objectWillChange.send()
                } else {
                    openPreviewForFileCard(id: id)
                }
                return
            }
            if !standaloneSelectedQueueIDs.isEmpty {
                standaloneSelectedQueueIDs.removeAll()
                objectWillChange.send()
                AppLogger.info("Standalone queue selections cleared by card tap", category: .ui)
                return
            }
            AppLogger.warning("File card selection ignored because item was not found", category: .ui)
            return
        }

        let item = batch.itemStates[selectedURL] ?? .queued
        if item.isStarLimited, !batch.multiSelectedURLs.isEmpty, !state.isBusy {
            // Keep the checks the user made; ask whether to earn a Star for this one instead.
            offerAdForStarLimitedSelection(url: selectedURL)
            return
        }
        let clearedSelectionCount = batch.multiSelectedURLs.count
        if clearedSelectionCount > 0 {
            batch.multiSelectedURLs.removeAll()
        }
        if !item.isEnabled {
            AppLogger.info(
                "Disabled file card selected",
                category: .ui,
                metadata: [
                    "name": selectedURL.lastPathComponent,
                    "status": item.statusText
                ]
            )
        }

        AppLogger.info(
            "File card selected",
            category: .ui,
            metadata: [
                "name": selectedURL.lastPathComponent,
                "clearedSelectionCount": "\(clearedSelectionCount)"
            ]
        )
        batch.selectedURL = selectedURL
        folderBatch = batch
        objectWillChange.send()

        guard item.videoInfo == nil,
              item.detailText == nil,
              !state.isBusy else {
            return
        }

        selectionInspectionTask?.cancel()
        selectionInspectionTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            await self.inspectSelectedBatchItemInfo(url: selectedURL)
        }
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
    private func startCheckedRowsRunIfNeeded(review: PreparedEncodingReview) -> Bool {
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

    private func prepareSingleFilePreviewContext(for url: URL, knownURLs: [URL]? = nil) {
        guard url.isFileURL else { return }
        var context = SingleFilePreviewContext(initialURL: url, fileURLs: [url], queuedURLs: [url])
        if let knownURLs, knownURLs.contains(where: { $0.standardizedFileURL == url.standardizedFileURL }) {
            context.fileURLs = MediaFileIdentity.uniqueURLs(knownURLs).map {
                $0.standardizedFileURL == url.standardizedFileURL ? url : $0
            }
            singleFilePreviewContext = context
            return
        }
        do {
            context.fileURLs = try singleFilePreviewURLs(around: url)
        } catch {
            context.needsFolderAccess = true
            AppLogger.info("Single file preview needs folder access", category: .fileImport)
        }
        singleFilePreviewContext = context
    }

    func consumeInitialVideoFolderAccessRequest() -> Bool {
        guard case .idle = state, activePreview == nil, miniPlayerPreview == nil,
              folderPreviewContext == nil, fileCardSnapshots.isEmpty else { return false }
        guard !hasRequestedInitialFolderAccess, previewFolderBookmarks.authorizedFolders().isEmpty else { return false }
        hasRequestedInitialFolderAccess = true
        return true
    }

    /// The selected parent grant covers its descendants without importing them.
    func connectVideoFolder(_ folderURL: URL) -> String? {
        connectVideoFolders([folderURL])
    }

    var connectedVideoFolders: [URL] { previewFolderBookmarks.authorizedFolders() }

    /// A selection grants its descendants; it never grants unrelated device locations.
    func connectVideoFolders(_ folderURLs: [URL]) -> String? {
        guard !folderURLs.isEmpty else { return nil }
        guard folderURLs.allSatisfy(\.isFileURL) else { return "Choose folders containing your videos." }
        var seen: Set<URL> = []
        let folders = folderURLs.filter { seen.insert(MediaFileIdentity.canonicalURL($0)).inserted }
        let scoped = folders.filter { $0.startAccessingSecurityScopedResource() }
        defer { for folder in scoped { folder.stopAccessingSecurityScopedResource() } }
        do {
            for folder in folders {
                guard try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                    return String(localized: "Choose folders containing your videos. No new folder access was saved.")
                }
                _ = try videoFileURLs(in: folder)
            }
            guard previewFolderBookmarks.remember(folders) else {
                return String(localized: "Folder access could not be saved. Try selecting the folders again.")
            }
            return nil
        } catch {
            return String(localized: "A selected folder could not be read. No new folder access was saved. Select your video folders again.")
        }
    }

    /// Ask once per source flow, including when controls are initially hidden.
    /// Declining the request keeps playback and the manual information-menu action.
    func consumePreviewFolderAccessRequest(for previewID: String) -> Bool {
        guard let preview = activePreview, preview.id == previewID, preview.folderAccessURL != nil,
              let context = singleFilePreviewContext, context.sourceKind != .photos,
              context.initialURL == preview.sourceURL, context.needsFolderAccess,
              !context.hasRequestedFolderAccess else { return false }
        singleFilePreviewContext?.hasRequestedFolderAccess = true
        hasRequestedInitialFolderAccess = true
        return true
    }

    /// Retry a failed folder read using grants already held or explicitly saved.
    /// This never presents UI or obtains access to an unapproved directory.
    func restoreSingleFilePreviewNavigation(offset: Int) -> Bool {
        guard offset == -1 || offset == 1,
              let context = singleFilePreviewContext, context.needsFolderAccess,
              let currentURL = activePreview?.sourceURL, currentURL == context.initialURL else { return false }
        let folders = storedPreviewFolderAccess(for: currentURL)
        for folder in folders { securityScopedAccess.acquire(folder) }
        securityScopedAccess.acquire(currentURL.deletingLastPathComponent())
        do {
            let urls = try singleFilePreviewURLs(around: currentURL)
            singleFilePreviewContext?.fileURLs = urls
            singleFilePreviewContext?.needsFolderAccess = false
            activePreview?.playlist = singleFilePreviewContext?.playlist(for: currentURL)
            activePreview?.folderAccessURL = nil
            AppLogger.info("Preview folder navigation restored automatically", category: .fileImport,
                metadata: ["count": "\(urls.count)", "savedGrants": "\(folders.count)"])
            openAdjacentPreview(offset: offset)
            return true
        } catch {
            let failure = error as NSError
            AppLogger.warning("Preview folder navigation restore failed", category: .fileImport,
                metadata: ["domain": failure.domain, "code": "\(failure.code)", "savedGrants": "\(folders.count)"])
            return false
        }
    }

    private func previewFolder(_ folderURL: URL, contains fileURL: URL) -> Bool {
        MediaFileIdentity.folder(folderURL, contains: fileURL)
    }

    private func storedPreviewFolderAccess(for fileURL: URL) -> [URL] {
        previewFolderBookmarks.folders(containing: fileURL)
    }

    private func rememberPreviewFolderAccess(_ folderURL: URL) {
        previewFolderBookmarks.remember(folderURL)
    }

    private func singleFilePreviewURLs(around selectedURL: URL) throws -> [URL] {
        let selectedPath = selectedURL.standardizedFileURL.path
        var urls = try videoFileURLs(in: selectedURL.deletingLastPathComponent()).filter { url in
            guard let type = UTType(filenameExtension: url.pathExtension) else { return true }
            return !type.conforms(to: .audio) || type.conforms(to: .movie)
        }.map { url in
            url.standardizedFileURL.path == selectedPath ? selectedURL : url
        }
        if !urls.contains(selectedURL) { urls.append(selectedURL) }
        return urls.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// A Files URL can grant one document without granting its enclosing folder.
    /// Remember an explicitly connected folder without replacing playback.
    func authorizeSingleFilePreviewFolder(_ folderURL: URL, navigationOffset: Int) -> String? {
        guard let context = singleFilePreviewContext, context.needsFolderAccess,
              activePreview?.sourceURL == context.initialURL else { return nil }
        guard previewFolder(folderURL, contains: context.initialURL) else {
            return String(localized: "Choose the folder containing this video.")
        }
        securityScopedAccess.acquire(folderURL)
        do {
            let urls = try singleFilePreviewURLs(around: context.initialURL)
            singleFilePreviewContext?.fileURLs = urls
            singleFilePreviewContext?.needsFolderAccess = false
            activePreview?.playlist = singleFilePreviewContext?.playlist(for: context.initialURL)
            activePreview?.folderAccessURL = nil
            rememberPreviewFolderAccess(folderURL)
            if navigationOffset != 0 { openAdjacentPreview(offset: navigationOffset) }
            return nil
        } catch {
            return String(localized: "This folder could not be read. Select the video's folder again.")
        }
    }

    private func cacheSingleFilePreviewItem(url: URL, asset: TaptionVideoAsset, info: LoadedVideoInfo) {
        guard singleFilePreviewContext?.fileURLs.contains(url) == true else { return }
        var item = BatchItemRuntime.queued
        item.asset = asset
        item.videoInfo = info
        item.isRouteEncodable = info.isRouteEncodable
        item.isEnabled = info.isRouteEncodable
        item.isPreviewable = isPreviewableInCurrentBuild(asset: asset)
        singleFilePreviewContext?.items[url] = item
    }

    private func openSingleFileSiblingPreview(url: URL, navigationOffset: Int? = nil) -> Bool {
        guard let context = singleFilePreviewContext, context.fileURLs.contains(url) else { return false }
        guard canOpenFolderPreviewInCurrentState else { return true }
        previewInspectionTask?.cancel()
        if let review = currentReview ?? state.preparedEncodingReview, review.source.url == url,
           let preview = currentReviewPreview(for: url.absoluteString) {
            cacheSingleFilePreviewItem(url: url, asset: review.job.asset, info: review.videoInfo)
            presentPreview(preview)
            return true
        }
        previewInspectionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if let video = context.photoVideos[url] { try await self.photoVideoLoader.loadVideo(video, to: url) }
                try Task.checkCancellation()
                let inspected = try await self.inspectVideoReusingCache(at: url)
                guard !Task.isCancelled, self.singleFilePreviewContext?.id == context.id else { return }
                let asset = inspected.asset
                guard self.isPreviewableInCurrentBuild(asset: asset) else {
                    self.singleFilePreviewContext?.unavailableURLs.insert(url)
                    self.refreshSingleFilePlaylistAfterUnavailableItem(navigationOffset: navigationOffset)
                    return
                }
                let source = HomeSelectedSource(kind: context.sourceKind, displayName: context.displayName(for: url), url: url)
                let route = TaptionCodecRoutePlanner.selectRoute(for: asset,
                    outputCodec: self.selectedOutput.videoCodec, requestedMode: .automatic)
                let info = self.makeLoadedVideoInfo(source: source, asset: asset,
                    outputName: self.outputName(for: source), routeSelection: route)
                self.cacheSingleFilePreviewItem(url: url, asset: asset, info: info)
                self.presentPreview(QueueVideoPreview(id: url.absoluteString,
                    displayName: context.displayName(for: url), sourceURL: url, videoInfo: info,
                    displaySize: asset.videoTrack?.displaySize,
                    playlist: self.singleFilePreviewContext?.playlist(for: url),
                    usesNativePlayback: usesNativePlayback(for: asset)))
            } catch {
                guard !Task.isCancelled, self.singleFilePreviewContext?.id == context.id else { return }
                self.singleFilePreviewContext?.unavailableURLs.insert(url)
                self.refreshSingleFilePlaylistAfterUnavailableItem(navigationOffset: navigationOffset)
            }
        }
        return true
    }

    private func refreshSingleFilePlaylistAfterUnavailableItem(navigationOffset: Int?) {
        if let url = activePreview?.sourceURL {
            activePreview?.playlist = singleFilePreviewContext?.playlist(for: url)
        }
        if let navigationOffset { openAdjacentPreview(offset: navigationOffset) }
    }

    private func openBatchPreviewForFileCard(id: String, navigationOffset: Int? = nil) -> Bool {
        guard var batch = folderBatch,
              let selectedURL = batch.fileURLs.first(where: { $0.absoluteString == id }) else {
            return false
        }

        guard canOpenFolderPreviewInCurrentState else {
            AppLogger.info(
                "Folder preview ignored because the encoder is processing output",
                category: .ui,
                metadata: ["id": id]
            )
            return true
        }

        let item = batch.itemStates[selectedURL] ?? .queued
        guard item.isEnabled || item.isPreviewable else {
            AppLogger.info(
                "Disabled file card preview ignored",
                category: .ui,
                metadata: [
                    "name": selectedURL.lastPathComponent,
                    "status": item.statusText
                ]
            )
            return true
        }

        batch.selectedURL = selectedURL
        folderBatch = batch
        objectWillChange.send()

        if let preview = batchPreview(for: selectedURL) {
            presentPreview(preview)
            return true
        }

        guard item.videoInfo == nil else {
            AppLogger.info(
                "Queue preview ignored because route is not encodable",
                category: .ui,
                metadata: [
                    "name": selectedURL.lastPathComponent,
                    "status": item.statusText
                ]
            )
            return true
        }

        previewInspectionTask?.cancel()
        previewInspectionTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            await self.inspectSelectedBatchItemInfo(url: selectedURL)
            guard !Task.isCancelled else { return }
            if let preview = self.batchPreview(for: selectedURL) {
                self.presentPreview(preview)
            } else if let navigationOffset {
                // Uninspected browser files are candidates. If one cannot play,
                // keep the current player and advance past the failed candidate.
                if var current = self.activePreview, let batch = self.folderBatch {
                    current.playlist = self.batchPreviewPlaylist(for: current.sourceURL, in: batch)
                    self.activePreview = current
                }
                self.openAdjacentPreview(offset: navigationOffset)
            }
        }
        return true
    }

    private func openAdjacentPreview(offset: Int) {
        if let context = singleFilePreviewContext, let preview = activePreview,
           let index = context.candidates.firstIndex(of: preview.sourceURL), offset != 0 {
            let targetIndex = index + offset
            guard context.candidates.indices.contains(targetIndex) else { return }
            _ = openSingleFileSiblingPreview(url: context.candidates[targetIndex], navigationOffset: offset)
            return
        }
        guard offset != 0,
              let activePreview,
              let batch = folderBatch,
              let currentIndex = batch.fileURLs.firstIndex(of: activePreview.sourceURL),
              let targetURL = adjacentPreviewURL(in: batch, currentIndex: currentIndex, offset: offset) else {
            AppLogger.info(
                "Queue preview adjacent navigation ignored",
                category: .ui,
                metadata: ["direction": offset < 0 ? "previous" : "next"]
            )
            return
        }

        AppLogger.info(
            "Queue preview adjacent navigation requested",
            category: .ui,
            metadata: [
                "direction": offset < 0 ? "previous" : "next",
                "from": activePreview.displayName,
                "to": targetURL.lastPathComponent
            ]
        )
        _ = openBatchPreviewForFileCard(id: targetURL.absoluteString, navigationOffset: offset)
    }

    private func currentReviewPreview(for id: String) -> QueueVideoPreview? {
        guard let review = currentReview ?? state.preparedEncodingReview,
              isPreviewableInCurrentBuild(asset: review.job.asset),
              id == review.source.displayName
                || id == review.source.url.absoluteString
                || id == review.source.id.uuidString else {
            return nil
        }

        return QueueVideoPreview(
            id: review.source.url.absoluteString,
            displayName: review.source.displayName,
            sourceURL: review.source.url,
            videoInfo: review.videoInfo,
            displaySize: review.job.asset.videoTrack?.displaySize,
            playlist: singleFilePreviewContext?.playlist(for: review.source.url),
            folderAccessURL: singleFilePreviewContext?.sourceKind != .photos
                && singleFilePreviewContext?.initialURL == review.source.url
                && singleFilePreviewContext?.needsFolderAccess == true ? review.source.url.deletingLastPathComponent() : nil,
            usesNativePlayback: usesNativePlayback(for: review.job.asset)
        )
    }

    private func batchPreview(for url: URL) -> QueueVideoPreview? {
        guard let batch = folderBatch,
              let item = batch.itemStates[url],
              item.isPreviewable,
              let videoInfo = item.videoInfo,
              item.asset?.videoTrack != nil else {
            return nil
        }

        return QueueVideoPreview(
            id: url.absoluteString,
            displayName: videoInfo.fileName,
            sourceURL: url,
            videoInfo: videoInfo,
            displaySize: item.asset?.videoTrack?.displaySize,
            playlist: batchPreviewPlaylist(for: url, in: batch),
            usesNativePlayback: item.asset.map(usesNativePlayback(for:)) ?? false
        )
    }

    /// The preview has two engines and the choice is not cosmetic: libVLC's iOS video output cannot
    /// decode tracks that carry a second sample description (Dolby Vision profile 8), and it does
    /// not carry HDR through, so those files go to `AVPlayer`. See
    /// `QueuePreviewPlaybackRoutePlanner` for the full rule.
    private func usesNativePlayback(for asset: TaptionVideoAsset) -> Bool {
        QueuePreviewPlaybackRoutePlanner.route(for: asset.videoTrack, container: asset.container) == .native
    }

    private func batchPreviewPlaylist(
        for url: URL,
        in batch: FolderEncodingBatch
    ) -> QueueVideoPreviewPlaylist? {
        guard let currentIndex = batch.fileURLs.firstIndex(of: url) else {
            return nil
        }

        let previewCandidateURLs = batch.fileURLs.filter { candidateURL in
            isQueuePreviewNavigationCandidate(batch.itemStates[candidateURL] ?? .queued)
        }
        guard let candidateIndex = previewCandidateURLs.firstIndex(of: url),
              previewCandidateURLs.count > 1 else {
            return nil
        }

        let previousURL = adjacentPreviewURL(in: batch, currentIndex: currentIndex, offset: -1)
        let nextURL = adjacentPreviewURL(in: batch, currentIndex: currentIndex, offset: 1)
        return QueueVideoPreviewPlaylist(
            currentIndex: candidateIndex,
            totalCount: previewCandidateURLs.count,
            previousID: previousURL?.absoluteString,
            previousName: previousURL?.lastPathComponent,
            nextID: nextURL?.absoluteString,
            nextName: nextURL?.lastPathComponent
        )
    }

    private func adjacentPreviewURL(
        in batch: FolderEncodingBatch,
        currentIndex: Int,
        offset: Int
    ) -> URL? {
        guard offset != 0 else {
            return nil
        }

        var index = currentIndex + offset
        while batch.fileURLs.indices.contains(index) {
            let url = batch.fileURLs[index]
            if isQueuePreviewNavigationCandidate(batch.itemStates[url] ?? .queued) {
                return url
            }
            index += offset
        }
        return nil
    }

    private func isQueuePreviewNavigationCandidate(_ item: BatchItemRuntime) -> Bool {
        if folderPreviewContext != nil, item.videoInfo == nil, item.isEnabled {
            return true
        }
        return item.isPreviewable
            && item.videoInfo != nil
            && item.asset?.videoTrack != nil
    }

    private var canOpenFolderPreviewInCurrentState: Bool {
        switch state {
        case .encoding, .cancelling, .saving:
            return false
        case .idle, .importing, .inspecting, .storageChecking, .storageBlocked, .readyToStart,
                .waitingForReward, .pendingSave, .completed, .failed, .cancelled:
            return true
        }
    }

    private func presentPreview(_ preview: QueueVideoPreview) {
        if let review = currentReview ?? state.preparedEncodingReview, review.source.url == preview.sourceURL {
            cacheSingleFilePreviewItem(url: preview.sourceURL, asset: review.job.asset, info: preview.videoInfo)
        }
        dismissMiniPreview()
        activePreview = preview
        AppLogger.info(
            "Queue preview opened",
            category: .ui,
            metadata: [
                "name": preview.displayName,
                "codec": preview.codecBadge,
                "path": preview.pathBadge,
                "position": preview.playlist?.positionText ?? "single"
            ]
        )
    }

    private func openPreviewAfterImportIfAvailable(for review: PreparedEncodingReview) {
        guard activePreview == nil else {
            return
        }

        if let batch = folderBatch {
            if let preview = batchPreview(for: review.source.url) {
                presentPreview(preview)
                return
            }

            if let firstPreviewURL = batch.fileURLs.first(where: { url in
                isQueuePreviewNavigationCandidate(batch.itemStates[url] ?? .queued)
            }),
               let preview = batchPreview(for: firstPreviewURL) {
                presentPreview(preview)
            }
            return
        }

        if let preview = currentReviewPreview(for: review.source.url.absoluteString) {
            presentPreview(preview)
        }
    }

    func watchAdForStar() {
        guard !LifetimeUnlock.isActive else {
            AppLogger.info("Watch ad ignored because the lifetime unlock is owned", category: .ads)
            return
        }
        guard AdAvailability.isAllowed else {
            AppLogger.info("Watch ad ignored because this device runs without ads", category: .ads)
            return
        }
        guard !state.isBusy, !isStartingEncoding else {
            AppLogger.info("Watch ad ignored because state is busy", category: .ads)
            return
        }
        guard !isWatchingStarAd else {
            return
        }

        Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            await handleRewardedAdButtonTap()
        }
    }

    private func handleRewardedAdButtonTap() async {
        guard !state.isBusy, !isStartingEncoding else {
            return
        }
        guard !isWatchingStarAd else {
            return
        }

        guard rewardedAdState == .ready else {
            AppLogger.info(
                "Rewarded ad requested while ad is not ready; continuing preload",
                category: .ads,
                metadata: ["state": rewardedAdState.rawValue]
            )
            let nextState: AdLoadState
            if rewardedAdState == .unavailable {
                nextState = await environment.starEarningService.retryNextAdNow()
            } else {
                nextState = await environment.starEarningService.prepareNextAd()
            }
            applyRewardedAdState(nextState, startPollingIfNeeded: true)
            return
        }

        if let job = pendingSaveJobRequiringRewardedAd {
            await watchAdForPendingSave(job)
            return
        }

        await watchAdAndEarnStar()
    }

    private func watchAdAndEarnStar() async {
        isWatchingStarAd = true
        AppLogger.info("Watch ad for star requested", category: .ads)

        do {
            let result = try await environment.starEarningService.watchAdAndEarnStar()
            starWalletSnapshot = result.snapshot
            isWatchingStarAd = false
            await refreshRewardedAdState(startPollingIfNeeded: true)

            guard result.adResult == .earnedReward else {
                selectAfterStarURL = nil
                return
            }

            AppLogger.info(
                "Star rewarded ad completed",
                category: .ads,
                metadata: ["balance": "\(result.snapshot.balance)"]
            )
            applyFolderStarBudgetToCurrentBatchIfReady()
            selectVideoAfterStarEarned()

            if shouldAutoResumeBatchAfterStarEarn,
               let review = state.preparedEncodingReview,
               canStartEncodingNow {
                shouldAutoResumeBatchAfterStarEarn = false
                requestEncodingStart(
                    for: review,
                    autoResumeAfterStarEarn: true
                )
            }
        } catch {
            isWatchingStarAd = false
            selectAfterStarURL = nil
            if error is StarEarningRewardNotSaved {
                // The ad was watched; the Star is written the next time Stars are read.
                owedStarCredits.append(OwedStarCredit(kind: .adReward, source: StarEarningRewardNotSaved.source))
            }
            AppLogger.error(
                "Watch ad for star failed",
                category: .ads,
                metadata: ["error": error.localizedDescription]
            )
            await refreshRewardedAdState(startPollingIfNeeded: true)
        }
    }

    private var pendingSaveJobRequiringRewardedAd: PendingSaveJob? {
        if let job = state.pendingSaveJob,
           job.state.requiresRewardedAd {
            return job
        }
        if case .failed = state {
            return pendingSaveQueue.first { $0.state.requiresRewardedAd }
        }
        return nil
    }

    private func watchAdForPendingSave(_ job: PendingSaveJob) async {
        isWatchingStarAd = true
        AppLogger.info(
            "Watch ad for pending save requested",
            category: .ads,
            metadata: [
                "source": job.sourceName,
                "id": job.state.id.uuidString
            ]
        )

        let result = await environment.rewardedAdProvider.showRewardedAd()
        isWatchingStarAd = false

        switch result {
        case .earnedReward:
            do {
                let authorizedJob = try await clearRewardedAdRequirement(
                    for: job,
                    rewardedAdCompleted: true
                )
                AppLogger.info(
                    "Pending save rewarded ad completed",
                    category: .ads,
                    metadata: [
                        "source": authorizedJob.sourceName,
                        "id": authorizedJob.state.id.uuidString
                    ]
                )
                await refreshRewardedAdState(startPollingIfNeeded: true)
                requestSaveDestinationIfNeeded(for: authorizedJob)
            } catch {
                AppLogger.error(
                    "Pending save rewarded ad completion failed",
                    category: .ads,
                    metadata: [
                        "source": job.sourceName,
                        "error": error.localizedDescription
                    ]
                )
                pausePendingSaveForRewardedAd(job)
                await refreshRewardedAdState(startPollingIfNeeded: true)
            }
        case .closedWithoutReward:
            AppLogger.warning(
                "Pending save rewarded ad closed without reward",
                category: .ads,
                metadata: ["source": job.sourceName]
            )
            pausePendingSaveForRewardedAd(job)
            await refreshRewardedAdState(startPollingIfNeeded: true)
        case .unavailable:
            AppLogger.warning(
                "Pending save rewarded ad unavailable",
                category: .ads,
                metadata: ["source": job.sourceName]
            )
            rewardedAdState = .unavailable
            pausePendingSaveForRewardedAd(job)
            await refreshRewardedAdState(startPollingIfNeeded: true)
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
        let names = Dictionary(uniqueKeysWithValues: urls.map { ($0, $0.lastPathComponent) })
        let directory = VideoMerger.workingDirectory
        try? FileManager.default.removeItem(at: directory)
        let outputURL = VideoMerger.outputURL(firstClip: URL(fileURLWithPath: names[first] ?? first.lastPathComponent),
                                              directory: directory)
        let startedAt = Date()
        state = .encoding(mergeProgressSnapshot(fraction: 0, count: urls.count, startedAt: startedAt))
        activeTask?.cancel()
        activeTask = Task { [weak self] in
            do {
                try await VideoMerger.merge(
                    urls: urls,
                    to: outputURL,
                    displayName: { names[$0] ?? $0.lastPathComponent },
                    progress: { fraction in
                        Task { @MainActor [weak self] in
                            self?.updateMergeProgress(fraction: fraction, count: urls.count, startedAt: startedAt)
                        }
                    }
                )
                self?.finishMerge(outputURL: outputURL, outputFolderURL: first.deletingLastPathComponent(), count: urls.count)
            } catch {
                self?.handleMergeFailure(error, outputURL: outputURL)
            }
        }
    }

    private func mergeProgressSnapshot(fraction: Double, count: Int, startedAt: Date) -> EncodingProgressSnapshot {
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

    private func updateMergeProgress(fraction: Double, count: Int, startedAt: Date) {
        guard case .encoding(let current) = state, current.backendLabel == "Merge" else { return }
        state = .encoding(mergeProgressSnapshot(fraction: fraction, count: count, startedAt: startedAt))
    }

    /// The merged file is converted like any single video, so it costs one Star.
    private func finishMerge(outputURL: URL, outputFolderURL: URL, count: Int) {
        guard case .encoding(let current) = state, current.backendLabel == "Merge" else {
            try? FileManager.default.removeItem(at: outputURL)
            return
        }
        AppLogger.info("Multi-file merge finished", category: .encoding, metadata: ["count": "\(count)"])
        activeTask = nil
        state = .idle
        mergedSource = (outputURL, outputFolderURL)
        mergedInputSaveJobID = nil
        isMergedInputSaved = false
        startFilesFlow(url: outputURL, autoStartAfterPrepare: true, securityScopedRootURL: outputFolderURL)
    }

    private func handleMergeFailure(_ error: Error, outputURL: URL) {
        try? FileManager.default.removeItem(at: outputURL)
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

    private func offerAdForStarLimitedSelection(url: URL) {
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
    private func selectVideoAfterStarEarned() {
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

    private func armCancelWatchdog() {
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

    private func fail(with error: HomeEncodingError, logMessage: String) {
        AppLogger.error(
            "Home flow failed",
            category: .app,
            metadata: ["message": logMessage]
        )
        dismissPreview()
        invalidateEncodingStart()
        preparationOperationID = nil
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

    private func inspectVideoReusingCache(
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

    private func mediaFingerprint(for url: URL) -> TaptionMediaFingerprint {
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

    private struct PreparationRequest {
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
    private struct PreparedEncodingJobResult {
        let job: TaptionPreparedEncodingJob
        let isPlaybackOnlyPreparation: Bool
    }

    /// The outcome of the checks that sit between job preparation and the ready state.
    private enum PreparationGateResult {
        /// Every check passed; preparation can move on to building the review.
        case proceed
        /// A check already put the UI into a terminal state; the task must stop here.
        case stopped
    }

    private func prepareEncodingFlow(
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
    private func beginPreparation(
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
    private func inspectAndBuildJob(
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
    private func runPreparationGates(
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
    private func finishPreparation(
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

    private func handlePreparationCancellation(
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

    private func handlePreparationStorageFailure(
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
    private func handlePreparationFailure(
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

    private func checkPreparationOperation(_ operationID: UUID) throws {
        try Task.checkCancellation()
        guard preparationOperationID == operationID else { throw CancellationError() }
    }

    /// The values computed before the encode task starts, so the task body stays about the work.
    private struct EncodingStartContext {
        let optimizationProfile: TaptionEncodingOptimizationProfile
        let trace: TaptionEncodingPerformanceTrace
    }

    private func startEncoding(review: PreparedEncodingReview, allowsBusyState: Bool = false) {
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
    private func beginEncodingStart(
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
    private func makeEncodingProgressHandler(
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
                self.state = .encoding(snapshot)
                self.updateEncodingActivity(for: review, progress: snapshot)
            }
        }
    }

    /// Turns a completed encode into a pending save. The caller owns the background plan id and
    /// clears it only after this returns, so a throw in here still releases the lease.
    private func finishEncoding(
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
        state = .pendingSave(pendingJob)
        trace.finish("pending_save_started", metadata: ["pendingSave": pendingJob.id.uuidString])
        let didStartImmediateSave = requestSaveDestinationIfNeeded(for: pendingJob)
        if !didStartImmediateSave {
            await completeBackgroundSaveLease(planID: result.planID)
        }
    }

    private func discardCancelledResult(_ result: TaptionEncodingResult) async {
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

    private func handleEncodingCancellation(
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
    private func finishCancelledEncodingRun(review: PreparedEncodingReview) {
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
        state = .cancelled
        endEncodingActivity(statusText: String(localized: "Cancelled"), fractionCompleted: lastEncodingActivitySnapshot?.fractionCompleted ?? 0)
        activeTask = nil
        currentReview = nil
        folderBatch = nil
        stopSecurityScopedAccess()
        requestSessionEndAd(reason: .cancelledEncoding)
    }

    /// Shared by the typed and the untyped failure paths, which differed only in their log line.
    private func handleEncodingTaskFailure(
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
        state = .failed(failure)
        endEncodingActivity(statusText: String(localized: "Failed"), fractionCompleted: lastEncodingActivitySnapshot?.fractionCompleted ?? 0)
        activeTask = nil
        stopSecurityScopedAccess()
        requestSessionEndAd(reason: .failedEncoding)
        trace.finish("failed", metadata: ["error": error.localizedDescription])
    }

    private func savePendingJob(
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

    private func pausePendingSaveForRewardedAd(_ job: PendingSaveJob) {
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
    private func requestSessionEndAd(reason: SessionEndAdReason, thenOffer prompt: SavedFolderPrompt? = nil) {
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

    private func beginEncodingAdSuppressionIfNeeded() {
        guard !isEncodingAdSuppressed else {
            return
        }
        isEncodingAdSuppressed = true
        AdMobBootstrapper.beginFullScreenAdSuppression(reason: "encoding")
    }

    private func endEncodingAdSuppressionIfNeeded() {
        guard isEncodingAdSuppressed else {
            return
        }
        isEncodingAdSuppressed = false
        AdMobBootstrapper.endFullScreenAdSuppression(reason: "encoding")
    }

    @discardableResult
    private func requestSaveDestinationIfNeeded(for job: PendingSaveJob) -> Bool {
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
    private func markMergedInputSaved(job: PendingSaveJob) {
        guard mergedSource != nil, mergedInputSaveJobID == job.id else { return }
        isMergedInputSaved = true
    }

    /// Deletes the merged intermediate once its video is saved and no finished row needs it any more.
    private func removeSavedMergedInput() {
        guard isMergedInputSaved, let mergedSource else { return }
        try? FileManager.default.removeItem(at: mergedSource.mergedURL)
        self.mergedSource = nil
        mergedInputSaveJobID = nil
        isMergedInputSaved = false
        AppLogger.info("Merged intermediate removed after save", category: .saving)
    }

    private func finishPendingSaveJob(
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
    private func keepFinishedSingleVideoRow(savedName: String) {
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

    private func completeBackgroundSaveLease(planID: UUID) async {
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

    private func saveGateMessage(for decision: AdGateDecision) -> String {
        switch decision {
        case .allowed:
            return String(localized: "Saving can continue.")
        case .unavailable:
            return String(localized: "The save is temporarily unavailable. Try Save again in a moment.")
        case .skipped:
            return String(localized: "The save was skipped.")
        }
    }

    private func preflightCurrentBatchThenPrepareFirst(displayName: String) {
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

    private func preflightFolderBatch() async throws {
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

    private func inspectSelectedBatchItemInfo(url: URL) async {
        markBatchItem(
            url,
            statusText: String(localized: "Inspecting"),
            detailText: String(localized: "Reading video info."),
            progress: nil,
            isActive: false
        )
        await inspectBatchItemInfo(url: url)
    }

    private func inspectBatchItemInfo(url: URL) async {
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

    private func prepareCurrentFolderItem(autoStartAfterPrepare: Bool, allowsBusyState: Bool = false) {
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

    private func handleFolderItemEncoded() -> Bool {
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

    private func handleFolderItemFailure(source: HomeSelectedSource, errorMessage: String) -> Bool {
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

    private func finishFolderBatch() {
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

    private func requestEncodingStart(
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

    private func invalidateEncodingStart() {
        encodingStartOperationID = nil
        isStartingEncoding = false
        encodingStartTask?.cancel()
        encodingStartTask = nil
    }

    private func finishEncodingStart(operationID: UUID) {
        guard encodingStartOperationID == operationID else { return }
        encodingStartOperationID = nil
        encodingStartTask = nil
        isStartingEncoding = false
    }

    private func isCurrentEncodingStart(_ operationID: UUID, review: PreparedEncodingReview) -> Bool {
        !Task.isCancelled
            && encodingStartOperationID == operationID
            && state.preparedEncodingReview?.job.plan.id == review.job.plan.id
    }

    private func refundAbandonedEncodingStart(for review: PreparedEncodingReview) async {
        // The debit may have committed while Reset/source replacement cancelled
        // its caller. Compensate in a fresh, non-cancelled task; never clear the
        // active charge or encoder handle belonging to a newer operation.
        owedStarCredits.append(OwedStarCredit(kind: .refund, source: review.source.displayName))
        await Task { @MainActor [weak self] in
            await self?.settleOwedStarCredits()
        }.value
    }

    private func performEncodingStart(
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

    private func reviewWithSaveGate(
        _ saveGate: TaptionSaveGate,
        for review: PreparedEncodingReview
    ) -> PreparedEncodingReview {
        var updatedReview = review
        updatedReview.job.plan.savePolicy.saveGate = saveGate
        return updatedReview
    }

    private func folderCompletionMessage(for batch: FolderEncodingBatch) -> String {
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

    private func finalFolderActivityFraction(for batch: FolderEncodingBatch) -> Double {
        guard batch.stopMessage != nil else {
            return 1
        }
        return Double(min(max(batch.currentIndex, 0), batch.totalCount)) / Double(max(batch.totalCount, 1))
    }

    private func batchStopReasonAfterCurrentItem() -> BatteryEncodingBlockReason? {
        let reason = deferredBatteryStopReason ?? currentBatteryEncodingBlockReason()
        deferredBatteryStopReason = nil
        return reason
    }

    private func batchWithRemainingItemsStopped(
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

    private func startResourceMonitoring(sampleIntervalNanoseconds: UInt64) {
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

    private func encodingOptimizationProfile(for review: PreparedEncodingReview) -> TaptionEncodingOptimizationProfile {
        review.job.plan.outputPolicy.advancedOptions.optimizationProfile
            ?? selectedOutput.optimizationProfile
    }

    private func taskPriority(for profile: TaptionEncodingOptimizationProfile) -> TaskPriority {
        switch profile {
        case .batterySaver:
            return .utility
        case .balanced:
            return .userInitiated
        case .performance:
            return .high
        }
    }

    private func logCodecBenchmarkProbeCompletionIfNeeded(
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

    private func logCodecBenchmarkProbeTerminalIfNeeded(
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
    private var debugCodecProbeID: String? {
        ProcessInfo.processInfo.environment["TAPTION_CODEC_PROBE_ID"]
    }

    private var debugBenchmarkAllowsFreeEncoding: Bool {
        ProcessInfo.processInfo.environment["TAPTION_DEBUG_BENCHMARK_ALLOW_FREE_ENCODING"] == "1"
    }
    #endif

    private func stopResourceMonitoring() {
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
        state = .encoding(progress)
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

    private func startEncodingActivity(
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

    private func updateEncodingActivity(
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

    private func updateEncodingActivityForFolderBatch(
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

    private func endEncodingActivity(
        statusText: String,
        fractionCompleted: Double
    ) {
        guard var snapshot = lastEncodingActivitySnapshot else {
            cancelEncodingActivity()
            return
        }
        snapshot.statusText = statusText
        snapshot.fractionCompleted = min(max(fractionCompleted, 0), 1)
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

    private func cancelEncodingActivity() {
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

    private func startingProgressSnapshot(for review: PreparedEncodingReview) -> EncodingProgressSnapshot {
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

    private func encodingProgressSnapshot(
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

    private func markBatchItem(
        _ url: URL,
        asset: TaptionVideoAsset? = nil,
        videoInfo: LoadedVideoInfo? = nil,
        statusText: String,
        detailText: String?,
        progress: EncodingProgressSnapshot?,
        isActive: Bool,
        isEnabled: Bool? = nil,
        isPreviewable: Bool? = nil
    ) {
        guard var batch = folderBatch else {
            return
        }
        var item = batch.itemStates[url] ?? .queued
        if let asset {
            item.asset = asset
        }
        if let videoInfo {
            item.videoInfo = videoInfo
        }
        item.progress = progress
        item.statusText = statusText
        item.detailText = detailText
        item.isActive = isActive
        if let isEnabled {
            item.isEnabled = isEnabled
            item.isRouteEncodable = isEnabled
            item.isStarLimited = false
        }
        if let isPreviewable {
            item.isPreviewable = isPreviewable
        }
        if isActive {
            for otherURL in batch.fileURLs where otherURL != url {
                guard var otherItem = batch.itemStates[otherURL],
                      otherItem.isActive else {
                    continue
                }
                otherItem.isActive = false
                if otherItem.statusText == otherItem.videoInfo?.readinessStatusText {
                    otherItem.statusText = otherItem.isEnabled ? String(localized: "Queued") : otherItem.statusText
                    otherItem.detailText = otherItem.isEnabled
                        ? folderQueuedDetailText(for: otherItem)
                        : otherItem.detailText
                }
                batch.itemStates[otherURL] = otherItem
            }
            batch.selectedURL = url
        }
        batch.itemStates[url] = item
        folderBatch = batch
        objectWillChange.send()
    }

    private func markCurrentSaveItem(
        statusText: String,
        detailText: String?,
        progress: EncodingProgressSnapshot?,
        isActive: Bool
    ) {
        if let url = folderBatch?.currentFileURL {
            markBatchItem(
                url,
                videoInfo: currentReview?.videoInfo,
                statusText: statusText,
                detailText: detailText,
                progress: progress,
                isActive: isActive
            )
        }
    }

    private func queueURL(for id: String, in batch: FolderEncodingBatch) -> URL? {
        batch.fileURLs.first { url in
            url.absoluteString == id || url.lastPathComponent == id
        }
    }

    private func queueCurrentIndex(for batch: FolderEncodingBatch) -> Int {
        if let reviewURL = currentReview?.source.url,
           let reviewIndex = batch.fileURLs.firstIndex(of: reviewURL),
           batch.isQueueable(reviewURL) {
            return reviewIndex
        }
        if let selectedURL = batch.selectedURL,
           let selectedIndex = batch.fileURLs.firstIndex(of: selectedURL),
           batch.isQueueable(selectedURL) {
            return selectedIndex
        }
        return firstQueueIndex(for: batch)
    }

    /// The first item still to encode. When everything left is done, points past the end so the
    /// batch finishes instead of starting over at item 0.
    private func firstQueueIndex(for batch: FolderEncodingBatch) -> Int {
        if let index = batch.fileURLs.firstIndex(where: batch.isQueueable) {
            return index
        }
        let hasFinishedItems = batch.fileURLs.contains { batch.itemStates[$0]?.isFinished == true }
        return hasFinishedItems ? batch.fileURLs.count : 0
    }

    private func standaloneQueueMatches(id: String) -> Bool {
        // A single saved video's card is named after the saved file; nothing is left to prepare.
        if case .completed(let output) = state, folderBatch == nil, lastBatchFileCards.isEmpty {
            return id == output.displayName
        }
        guard let review = currentReview ?? state.preparedEncodingReview else {
            return false
        }
        return id == review.source.displayName
            || id == review.source.url.absoluteString
            || id == review.source.id.uuidString
    }

    private func deleteQueueURLs(_ urls: [URL]) {
        guard var batch = folderBatch else {
            return
        }
        let deletingURLs = Set(urls)
        guard !deletingURLs.isEmpty else {
            return
        }

        AppLogger.info(
            "Queue items deleted",
            category: .ui,
            metadata: [
                "count": "\(deletingURLs.count)",
                "names": batch.fileURLs
                    .filter { deletingURLs.contains($0) }
                    .map(\.lastPathComponent)
                    .joined(separator: "|")
            ]
        )

        let removedActivePreview = activePreview.map { deletingURLs.contains($0.sourceURL) } ?? false
        batch.fileURLs.removeAll { deletingURLs.contains($0) }
        singleFilePreviewContext?.queuedURLs.removeAll { deletingURLs.contains($0) }
        for url in deletingURLs {
            sourceCuts.removeValue(forKey: url)
        }
        removeCutCopies(of: Array(deletingURLs))
        for url in deletingURLs {
            batch.itemStates.removeValue(forKey: url)
        }
        batch.multiSelectedURLs.subtract(deletingURLs)

        if let selectedURL = batch.selectedURL,
           deletingURLs.contains(selectedURL) {
            batch.selectedURL = queueSelectableURL(in: batch)
        }

        guard !batch.fileURLs.isEmpty else {
            dismissPreview()
            activeTask?.cancel()
            activeTask = nil
            selectionInspectionTask?.cancel()
            selectionInspectionTask = nil
            previewInspectionTask?.cancel()
            previewInspectionTask = nil
            currentReview = nil
            folderBatch = nil
            state = .idle
            stopSecurityScopedAccess()
            objectWillChange.send()
            return
        }

        batch = applyFolderStarBudget(to: batch)
        batch.currentIndex = queueCurrentIndex(for: batch)
        folderBatch = batch
        if removedActivePreview {
            dismissPreview()
        }

        guard let currentURL = batch.currentFileURL,
              currentReview?.source.url != currentURL else {
            objectWillChange.send()
            return
        }

        dismissPreview()
        activeTask?.cancel()
        activeTask = nil
        currentReview = nil
        prepareCurrentFolderItem(autoStartAfterPrepare: false, allowsBusyState: true)
    }

    private func pendingSaveQueueCardSnapshots() -> [EncodingFileCardSnapshot] {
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

    private func enqueuePendingSaveJob(_ job: PendingSaveJob) {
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

    private func updatePendingSaveJob(_ job: PendingSaveJob) {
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

    private func clearRewardedAdRequirement(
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

    private func removePendingSaveJob(id: UUID) {
        pendingSaveQueue.removeAll { $0.id == id }
        pendingSaveAccessURLs.removeValue(forKey: id)
    }

    private func showNextPendingSaveIfNeeded(afterSaving job: PendingSaveJob) -> Bool {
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

    private func canStartNewSourceFlow() -> Bool {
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

    private func selectedURLIsDirectory(_ url: URL) -> Bool {
        if url.hasDirectoryPath {
            return true
        }
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
        return values?.isDirectory == true
    }

    private func supportedVideoFileURLs(from urls: [URL]) -> [URL] {
        MediaFileIdentity.uniqueURLs(urls)
            .filter {
                !selectedURLIsDirectory($0)
                    && SupportedVideoFileExtensions.contains($0.pathExtension)
            }
            .sorted {
                $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
            }
    }

    private func filesPreviewBrowserTitle(for urls: [URL]) -> String {
        guard urls.count == 1,
              let firstURL = urls.first else {
            return String(localized: "Selected files")
        }
        return firstURL.lastPathComponent
    }

    private func isPreviewableInCurrentBuild(asset: TaptionVideoAsset) -> Bool {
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

    private func refreshPreparedSourceAfterOutputChange() {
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

    private func resetPendingStates() -> [TaptionPendingSaveState] {
        var states = pendingSaveQueue.map(\.state)
        if let visibleState = state.pendingSaveJob?.state
            ?? state.completedTemporaryOutput?.pendingSaveState,
           !states.contains(where: { $0.id == visibleState.id }) {
            states.append(visibleState)
        }
        return states
    }

    private func fileCard(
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

    private func fileCard(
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

    private func standaloneQueueIsSelected(_ source: HomeSelectedSource) -> Bool {
        standaloneSelectedQueueIDs.contains(source.displayName)
            || standaloneSelectedQueueIDs.contains(source.url.absoluteString)
            || standaloneSelectedQueueIDs.contains(source.id.uuidString)
    }

    private func completedProgressSnapshot(label: String) -> EncodingProgressSnapshot {
        EncodingProgressSnapshot(
            stage: .completed,
            fractionCompleted: 1,
            elapsedTime: 0,
            estimatedRemainingTime: 0,
            backendLabel: label,
            outputSummary: currentReview?.videoInfo.outputSummary
        )
    }

    private func makeLoadedVideoInfo(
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

    private func makeLoadedVideoInfo(
        source: HomeSelectedSource,
        asset: TaptionVideoAsset,
        outputName: String,
        routeSelection: TaptionCodecRouteSelection? = nil
    ) -> LoadedVideoInfo {
        LoadedVideoInfoFactory.make(source: source, asset: asset, outputName: outputName,
                                    selectedOutput: selectedOutput, routeSelection: routeSelection)
    }

    private func outputName(for source: HomeSelectedSource) -> String {
        let baseName = source.kind == .photos
            ? URL(fileURLWithPath: source.displayName).deletingPathExtension().lastPathComponent
            : source.url.deletingPathExtension().lastPathComponent
        return baseName
            + environment.configuration.outputSuffix
            + "."
            + selectedOutput.container.defaultFileExtension
    }

    private func fileSizeText(_ bytes: Int64?) -> String { MediaDisplayFormatting.byteCount(bytes) }

    func formattedByteCount(_ bytes: Int64) -> String { MediaDisplayFormatting.byteCount(bytes) }

    private func finalizedOutputURL(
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

    private func folderContents(in folderURL: URL) throws -> FolderContentsScanResult {
        let result = try FolderContentsScanner.scan(folderURL: folderURL)
        AppLogger.info(
            "Folder contents scanned",
            category: .folderImport,
            metadata: [
                "folder": folderURL.lastPathComponent,
                "videoCount": "\(result.videoURLs.count)",
                "folderCount": "\(result.folderURLs.count)",
                "skippedNonVideoFileCount": "\(result.skippedNonVideoFileCount)"
            ]
        )
        return result
    }

    private func videoFileURLs(in folderURL: URL) throws -> [URL] {
        try folderContents(in: folderURL).videoURLs
    }

    private func refreshImportBrowser() {
        guard let mode = importBrowserMode else {
            clearImportBrowserState(stoppingAccess: false)
            return
        }

        guard let rootURL = importBrowserRootURL?.standardizedFileURL,
              var currentURL = importBrowserCurrentURL?.standardizedFileURL else {
            let roots = importBrowserRootFolders()
            importBrowserFolders = roots
            importBrowserFiles = []
            importBrowserContext = HomeImportBrowserContext(
                id: "locations-\(mode.rawValue)-\(roots.count)",
                mode: mode,
                rootFolderName: nil,
                currentFolderName: nil,
                pathText: mode.emptyTitle,
                folderCount: roots.count,
                fileCount: 0,
                selectedFileCount: 0,
                canGoBack: false,
                canGoUp: false
            )
            return
        }

        if !importBrowserURL(currentURL, isInsideRoot: rootURL) {
            currentURL = rootURL
            importBrowserCurrentURL = rootURL
            importBrowserHistory = []
        }

        do {
            let contents = try folderContents(in: currentURL)
            let folders = contents.folderURLs
            let files = contents.videoURLs
            importBrowserSelectedFileURLs = importBrowserSelectedFileURLs.filter { selectedURL in
                importBrowserURL(selectedURL, isInsideRoot: rootURL)
                    && FileManager.default.fileExists(atPath: selectedURL.path)
            }
            let selectedPaths = Set(importBrowserSelectedFileURLs.map { $0.standardizedFileURL.path })

            importBrowserFolders = folders.map { folderURL in
                HomeImportBrowserFolderSnapshot(
                    id: folderURL.standardizedFileURL.path,
                    folderName: folderURL.lastPathComponent,
                    detailText: String(localized: "Folder")
                )
            }
            importBrowserFiles = files.map { fileURL in
                let standardizedURL = fileURL.standardizedFileURL
                return HomeImportBrowserFileSnapshot(
                    id: standardizedURL.path,
                    fileName: fileURL.lastPathComponent,
                    detailText: fileSizeText(fileSizeInBytes(at: fileURL)),
                    thumbnailSourceURL: fileURL,
                    isSelected: selectedPaths.contains(standardizedURL.path)
                )
            }
            let rootDisplayName = importBrowserRootDisplayName ?? rootURL.lastPathComponent
            importBrowserContext = HomeImportBrowserContext(
                id: "\(mode.rawValue)-\(currentURL.path)-\(importBrowserSelectedFileURLs.count)",
                mode: mode,
                rootFolderName: rootDisplayName,
                currentFolderName: currentURL.lastPathComponent,
                pathText: relativeImportBrowserPath(
                    root: rootURL,
                    current: currentURL,
                    rootDisplayName: rootDisplayName
                ),
                folderCount: folders.count,
                fileCount: files.count,
                selectedFileCount: importBrowserSelectedFileURLs.count,
                canGoBack: true,
                canGoUp: true
            )
        } catch {
            AppLogger.error(
                "Import browser refresh failed",
                category: .fileImport,
                metadata: [
                    "mode": mode.rawValue,
                    "folder": currentURL.lastPathComponent,
                    "error": error.localizedDescription
                ]
            )
            importBrowserFolders = []
            importBrowserFiles = []
            let rootDisplayName = importBrowserRootDisplayName ?? rootURL.lastPathComponent
            importBrowserContext = HomeImportBrowserContext(
                id: "\(mode.rawValue)-\(currentURL.path)-error",
                mode: mode,
                rootFolderName: rootDisplayName,
                currentFolderName: currentURL.lastPathComponent,
                pathText: relativeImportBrowserPath(
                    root: rootURL,
                    current: currentURL,
                    rootDisplayName: rootDisplayName
                ),
                folderCount: 0,
                fileCount: 0,
                selectedFileCount: importBrowserSelectedFileURLs.count,
                canGoBack: true,
                canGoUp: true
            )
        }
    }

    private func importBrowserRootFolders() -> [HomeImportBrowserFolderSnapshot] {
        let fileManager = FileManager.default
        guard let documentsURL = fileManager.urls(
            for: .documentDirectory,
            in: .userDomainMask
        ).first else {
            return []
        }

        try? fileManager.createDirectory(at: documentsURL, withIntermediateDirectories: true)

        var roots: [HomeImportBrowserFolderSnapshot] = [
            HomeImportBrowserFolderSnapshot(
                id: documentsURL.standardizedFileURL.path,
                folderName: "BOKKI Encoder Files",
                detailText: String(localized: "On My iPhone")
            )
        ]

        if let samplesURL = try? TaptionTestVideoSeeder.documentsSampleFolderURL(),
           fileManager.fileExists(atPath: samplesURL.path) {
            roots.append(HomeImportBrowserFolderSnapshot(
                id: samplesURL.standardizedFileURL.path,
                folderName: "Samples",
                detailText: "BOKKI Encoder Files"
            ))
        }

        return roots
    }

    private func clearImportBrowserState(stoppingAccess: Bool) {
        importBrowserMode = nil
        importBrowserRootURL = nil
        importBrowserRootDisplayName = nil
        importBrowserCurrentURL = nil
        importBrowserHistory = []
        importBrowserSelectedFileURLs = []
        importBrowserContext = nil
        importBrowserFolders = []
        importBrowserFiles = []
        if stoppingAccess {
            stopSecurityScopedAccess()
        }
    }

    private func selectAllImportBrowserFilesIfNeeded(in folderURL: URL) {
        guard importBrowserMode == .folder else {
            return
        }

        let selectedURLs = (try? videoFileURLs(in: folderURL)) ?? []
        importBrowserSelectedFileURLs = Set(selectedURLs.map { $0.standardizedFileURL })
    }

    private func importBrowserNavigationScope(
        for url: URL,
        authorizedRootURL: URL? = nil
    ) -> (rootURL: URL, displayName: String) {
        let standardizedURL = url.standardizedFileURL
        if let authorizedRootURL = authorizedRootURL?.standardizedFileURL,
           importBrowserURL(standardizedURL, isInsideRoot: authorizedRootURL) {
            return (
                authorizedRootURL,
                importBrowserDisplayName(for: authorizedRootURL, fallback: "Files")
            )
        }

        guard let documentsURL = FileManager.default.urls(
            for: .documentDirectory,
            in: .userDomainMask
        ).first?.standardizedFileURL,
              importBrowserURL(standardizedURL, isInsideRoot: documentsURL) else {
            return (standardizedURL, standardizedURL.lastPathComponent)
        }

        return (documentsURL, "BOKKI Encoder Files")
    }

    private func importBrowserDisplayName(for url: URL, fallback: String) -> String {
        let name = url.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? fallback : name
    }

    private func relativeImportBrowserPath(
        root: URL,
        current: URL,
        rootDisplayName: String
    ) -> String {
        let rootPath = root.standardizedFileURL.path
        let currentPath = current.standardizedFileURL.path
        guard currentPath != rootPath,
              currentPath.hasPrefix(rootPath + "/") else {
            return rootDisplayName
        }

        let suffix = currentPath
            .dropFirst(rootPath.count + 1)
            .split(separator: "/")
            .joined(separator: "/")
        guard !suffix.isEmpty else {
            return rootDisplayName
        }
        return "\(rootDisplayName)/\(suffix)"
    }

    private func importBrowserURL(_ url: URL, isInsideRoot rootURL: URL) -> Bool {
        let path = url.standardizedFileURL.path
        let rootPath = rootURL.standardizedFileURL.path
        return path == rootPath || path.hasPrefix(rootPath + "/")
    }

    private func makeTemporaryOutputURL(for source: HomeSelectedSource) -> URL {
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

    private func defaultSavePolicy(for source: HomeSelectedSource) -> TaptionSavePolicy {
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

    private func rememberFolderBatchSaveDestinationIfNeeded(_ destination: TaptionSaveDestinationKind) {
        guard var batch = folderBatch else {
            return
        }
        batch.selectedSaveDestination = destination
        folderBatch = batch
    }

    private func applySelectedFolderBatchDestination(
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

    private func reroutePendingSaveToInternalOutput(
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

    private func internalOutputURL(for job: PendingSaveJob) -> URL {
        let fileName = job.state.finalOutputURL?.lastPathComponent
            ?? URL(fileURLWithPath: job.sourceName).lastPathComponent
        let resolvedFileName = fileName.isEmpty
            ? "Taption Output.\(selectedOutput.container.defaultFileExtension)"
            : fileName
        return TaptionEncoderStorageLocations.exportedVideosDirectoryURL
            .appendingPathComponent(resolvedFileName)
    }

    private func applySelectedFolderBatchDestination(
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

    private func folderBatchOutputURL(
        for sourceURL: URL,
        outputFolderURL: URL,
        container: TaptionVideoContainer
    ) -> URL {
        outputFolderURL
            .appendingPathComponent(sourceURL.deletingPathExtension().lastPathComponent + environment.configuration.outputSuffix)
            .appendingPathExtension(container.defaultFileExtension)
    }

    private func persistPendingSaveState(_ state: TaptionPendingSaveState) {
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

    private var nextPendingSaveJobForAction: PendingSaveJob? {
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

    private func completedSaveDetailMessage(
        savedURL: URL,
        fileSizeBytes: Int64?
    ) -> String {
        let fileName = savedURL.lastPathComponent
        return [
            "File: \(fileName)",
            "Size: \(fileSizeText(fileSizeBytes))"
        ].joined(separator: "\n")
    }

    private func makeSavedFolderPrompt(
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

    private func makeSavedFolderPrompt(for batch: FolderEncodingBatch) -> SavedFolderPrompt? {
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

    private func activateFolderOutputDirectory(_ url: URL) -> Bool {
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

    private func beginRestoredPendingSaveAccessIfNeeded(for states: [TaptionPendingSaveState]) {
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

    private func beginSecurityScopedAccessIfNeeded(for url: URL) {
        beginSecurityScopedAccessIfNeeded(for: [url])
    }

    private func beginSecurityScopedAccessIfNeeded(for urls: [URL]) {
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

    private func stopSecurityScopedAccess() {
        singleFilePreviewContext = nil
        securityScopedAccess.releaseAll()
    }

    func hasActiveSecurityScopedAccess(for url: URL) -> Bool {
        securityScopedAccess.contains(url)
    }

    private func destinationDescription(for state: TaptionPendingSaveState) -> String {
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
