import Foundation

struct BatteryEncodingSettings: Equatable {
    static let minimumLimitPercent = 30
    static let maximumLimitPercent = 100
    static let defaultLimitPercent = 30

    private static let batteryLimitPercentKey = "batteryEncoding.limitPercent"
    private static let powerConnectedOnlyKey = "batteryEncoding.powerConnectedOnly"
    private static let optimizationProfileKey = "batteryEncoding.optimizationProfile"

    var batteryLimitPercent: Int
    var powerConnectedOnly: Bool
    var optimizationProfile: TaptionEncodingOptimizationProfile

    init(
        batteryLimitPercent: Int = Self.defaultLimitPercent,
        powerConnectedOnly: Bool = false,
        optimizationProfile: TaptionEncodingOptimizationProfile = .performance
    ) {
        self.batteryLimitPercent = Self.clampLimitPercent(batteryLimitPercent)
        self.powerConnectedOnly = powerConnectedOnly
        self.optimizationProfile = optimizationProfile
    }

    static var sliderRange: ClosedRange<Double> {
        Double(minimumLimitPercent)...Double(maximumLimitPercent)
    }

    static func load(defaults: UserDefaults = .standard) -> BatteryEncodingSettings {
        let storedLimit = defaults.object(forKey: batteryLimitPercentKey) == nil
            ? nil
            : defaults.integer(forKey: batteryLimitPercentKey)
        let storedPowerOnly = defaults.object(forKey: powerConnectedOnlyKey) == nil
            ? nil
            : defaults.bool(forKey: powerConnectedOnlyKey)
        let storedOptimizationProfile = defaults.string(forKey: optimizationProfileKey)
            .flatMap(TaptionEncodingOptimizationProfile.init(rawValue:))
        return BatteryEncodingSettings(
            batteryLimitPercent: storedLimit ?? defaultLimitPercent,
            powerConnectedOnly: storedPowerOnly ?? false,
            optimizationProfile: storedOptimizationProfile ?? .performance
        )
    }

    func save(defaults: UserDefaults = .standard) {
        defaults.set(batteryLimitPercent, forKey: Self.batteryLimitPercentKey)
        defaults.set(powerConnectedOnly, forKey: Self.powerConnectedOnlyKey)
        defaults.set(optimizationProfile.rawValue, forKey: Self.optimizationProfileKey)
    }

    static func clampLimitPercent(_ value: Int) -> Int {
        min(max(value, minimumLimitPercent), maximumLimitPercent)
    }
}

struct BatteryEncodingPowerSnapshot: Equatable {
    var batteryPercent: Int?
    var isPowerConnected: Bool
    var isPowerStateKnown: Bool
}

enum BatteryEncodingBlockReason: Equatable {
    case batteryLimitReached(batteryPercent: Int, limitPercent: Int)
    case powerDisconnected(isPowerStateKnown: Bool)

    var alertTitle: String {
        String(localized: "Connect Power")
    }

    var alertMessage: String {
        switch self {
        case .batteryLimitReached(let batteryPercent, let limitPercent):
            return String(localized: "Battery is at \(batteryPercent)%. Battery Limit is \(limitPercent)%. Connect power before starting encoding.")
        case .powerDisconnected(let isPowerStateKnown):
            if isPowerStateKnown {
                return String(localized: "Power Connected Only is enabled. Connect power before starting encoding.")
            }
            return String(localized: "Power Connected Only is enabled, but power status is unavailable. Connect power before starting encoding.")
        }
    }

    var batchStopMessage: String {
        switch self {
        case .batteryLimitReached(let batteryPercent, let limitPercent):
            return String(localized: "Stopped after the current video. Battery reached \(batteryPercent)%, at or below the \(limitPercent)% Battery Limit. Connect power to continue encoding.")
        case .powerDisconnected(let isPowerStateKnown):
            if isPowerStateKnown {
                return String(localized: "Stopped after the current video. Power was disconnected while Power Connected Only was enabled. Connect power to continue encoding.")
            }
            return String(localized: "Stopped after the current video. Power status became unavailable while Power Connected Only was enabled. Connect power to continue encoding.")
        }
    }
}

enum BatteryEncodingGate {
    static func blockReason(
        settings: BatteryEncodingSettings,
        snapshot: BatteryEncodingPowerSnapshot
    ) -> BatteryEncodingBlockReason? {
        if let batteryPercent = snapshot.batteryPercent,
           batteryPercent <= settings.batteryLimitPercent {
            return .batteryLimitReached(
                batteryPercent: batteryPercent,
                limitPercent: settings.batteryLimitPercent
            )
        }

        if settings.powerConnectedOnly,
           !snapshot.isPowerConnected {
            return .powerDisconnected(isPowerStateKnown: snapshot.isPowerStateKnown)
        }

        return nil
    }
}

struct BatchItemRuntime {
    var asset: TaptionVideoAsset?
    var videoInfo: LoadedVideoInfo?
    var progress: EncodingProgressSnapshot?
    var statusText: String
    var detailText: String?
    var isActive: Bool
    var isEnabled: Bool
    var isRouteEncodable: Bool
    var isStarLimited: Bool
    var isPreviewable: Bool
    /// Saved or failed in this batch run. Never prepared, charged or encoded again,
    /// even when the Star budget or the queue order is recalculated mid-run.
    var isFinished = false

    static let queued = BatchItemRuntime(
        asset: nil,
        videoInfo: nil,
        progress: nil,
        statusText: String(localized: "Queued"),
        detailText: nil,
        isActive: false,
        isEnabled: true,
        isRouteEncodable: true,
        isStarLimited: false,
        isPreviewable: false
    )
}

struct SingleFilePreviewContext {
    let id = UUID()
    var initialURL: URL
    var fileURLs: [URL]
    var queuedURLs: [URL]
    var items: [URL: BatchItemRuntime] = [:]
    var unavailableURLs: Set<URL> = []
    var needsFolderAccess = false
    var hasRequestedFolderAccess = false
    var sourceKind: HomeSourceKind = .files
    var sourceName: String? = nil
    var photoVideos: [URL: PhotoLibraryVideo] = [:]

    func displayName(for url: URL) -> String { photoVideos[url]?.fileName ?? url.lastPathComponent }

    var candidates: [URL] { fileURLs.filter { !unavailableURLs.contains($0) } }

    func playlist(for url: URL) -> QueueVideoPreviewPlaylist? {
        let urls = candidates
        guard urls.count > 1, let index = urls.firstIndex(of: url) else { return nil }
        let previous = index > 0 ? urls[index - 1] : nil
        let next = index + 1 < urls.count ? urls[index + 1] : nil
        return QueueVideoPreviewPlaylist(currentIndex: index, totalCount: urls.count,
            previousID: previous?.absoluteString, previousName: previous.map(displayName),
            nextID: next?.absoluteString, nextName: next.map(displayName))
    }
}

struct FolderEncodingBatch {
    var folderURL: URL?
    var folderName: String
    var sourceKind: HomeSourceKind
    var fileURLs: [URL]
    var currentIndex: Int = 0
    var completedCount: Int = 0
    var failedCount: Int = 0
    var lastFailureMessage: String?
    var stopMessage: String?
    var itemStates: [URL: BatchItemRuntime]
    var selectedURL: URL?
    var multiSelectedURLs: Set<URL>
    /// The checked rows a run was started with. `nil` means the run covers the whole queue; while it
    /// is set, items outside it are neither encoded nor charged a Star.
    var runScopeURLs: Set<URL>?
    var selectedSaveDestination: TaptionSaveDestinationKind?
    var outputFolderURL: URL?

    init(
        folderURL: URL? = nil,
        folderName: String,
        sourceKind: HomeSourceKind,
        fileURLs: [URL]
    ) {
        let fileURLs = MediaFileIdentity.uniqueURLs(fileURLs)
        self.folderURL = folderURL
        self.folderName = folderName
        self.sourceKind = sourceKind
        self.fileURLs = fileURLs
        self.selectedURL = fileURLs.first
        self.multiSelectedURLs = []
        self.runScopeURLs = nil
        self.selectedSaveDestination = nil
        self.outputFolderURL = nil
        self.itemStates = Dictionary(
            uniqueKeysWithValues: fileURLs.map { ($0, BatchItemRuntime.queued) }
        )
    }

    var totalCount: Int {
        fileURLs.count
    }

    var currentFileURL: URL? {
        guard fileURLs.indices.contains(currentIndex) else {
            return nil
        }
        return fileURLs[currentIndex]
    }

    func isQueueable(_ url: URL) -> Bool {
        let item = itemStates[url]
        return item?.isEnabled == true && item?.isStarLimited != true && item?.isFinished != true
            && isInRunScope(url)
    }

    func isInRunScope(_ url: URL) -> Bool {
        runScopeURLs?.contains(url) ?? true
    }

    /// Checked rows that a Convert would encode, in queue order. Empty when nothing usable is checked.
    var checkedConvertTargetURLs: [URL] {
        guard !multiSelectedURLs.isEmpty else { return [] }
        return fileURLs.filter {
            multiSelectedURLs.contains($0)
                && itemStates[$0]?.isEnabled != false
                && itemStates[$0]?.isFinished != true
        }
    }

    /// How many videos the Convert button would encode: the checked rows when any are checked,
    /// otherwise everything left in the queue.
    var convertTargetCount: Int {
        let checked = checkedConvertTargetURLs
        return checked.isEmpty ? remainingEncodableFileCount : checked.count
    }

    /// The videos "Merge into One" joins, in queue order: the checked rows when any are checked,
    /// otherwise every video left in the queue.
    var mergeTargetURLs: [URL] {
        let checked = checkedConvertTargetURLs
        guard checked.isEmpty else { return checked }
        let startIndex = min(max(currentIndex, 0), fileURLs.count)
        return fileURLs.dropFirst(startIndex).filter {
            itemStates[$0]?.isEnabled != false && itemStates[$0]?.isFinished != true && isInRunScope($0)
        }
    }

    /// Marks the item at `currentIndex` done for this run.
    mutating func markCurrentItemFinished() {
        guard fileURLs.indices.contains(currentIndex) else { return }
        let url = fileURLs[currentIndex]
        var item = itemStates[url] ?? .queued
        item.isFinished = true
        item.isActive = false
        itemStates[url] = item
    }

    var hasRemainingFiles: Bool {
        currentIndex < fileURLs.count
    }

    var hasEncodableFiles: Bool {
        fileURLs.contains { itemStates[$0]?.isEnabled != false }
    }

    var remainingEncodableFileCount: Int {
        remainingEncodableFileCount(startingAt: currentIndex)
    }

    func remainingEncodableFileCount(startingAt index: Int) -> Int {
        let startIndex = min(max(index, 0), fileURLs.count)
        return fileURLs
            .dropFirst(startIndex)
            .filter {
                itemStates[$0]?.isEnabled != false && itemStates[$0]?.isFinished != true && isInRunScope($0)
            }
            .count
    }

    func snapshot(currentFileName: String? = nil) -> FolderQueueSnapshot {
        FolderQueueSnapshot(
            folderName: folderName,
            currentIndex: currentIndex,
            totalCount: totalCount,
            completedCount: completedCount,
            failedCount: failedCount,
            currentFileName: currentFileName ?? currentFileURL?.lastPathComponent
        )
    }

    func cardSnapshots() -> [EncodingFileCardSnapshot] {
        fileURLs.map { url in
            let item = itemStates[url] ?? .queued
            return EncodingFileCardSnapshot(
                id: url.absoluteString,
                fileName: url.lastPathComponent,
                sourceKind: sourceKind,
                thumbnailSourceURL: url,
                videoInfo: item.videoInfo,
                statusText: item.statusText,
                detailText: item.detailText,
                progress: item.progress,
                isActive: item.isActive,
                isSelected: selectedURL == url,
                isMultiSelected: multiSelectedURLs.contains(url),
                isEnabled: item.isEnabled,
                isStarLimited: item.isStarLimited,
                isPreviewable: item.isPreviewable
            )
        }
    }
}

/// Clear All removes finished videos that were not saved yet. With any of those in the queue the user is asked
/// first; an empty or fully saved queue is cleared at once.
enum HomeClearAllPolicy {
    static func needsConfirmation(unsavedOutputCount: Int) -> Bool {
        unsavedOutputCount > 0
    }
}
