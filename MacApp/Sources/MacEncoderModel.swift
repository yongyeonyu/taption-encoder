import AppKit
import Foundation
import Observation

/// One video dropped onto the menu bar popover.
struct MacQueueItem: Identifiable, Equatable {
    enum State: Equatable {
        case waiting
        case converting(Double)
        case done(URL)
        case failed(String)
    }

    let id = UUID()
    let sourceURL: URL
    var state: State = .waiting

    var displayName: String { sourceURL.lastPathComponent }
}

/// The Mac app's only state holder: the queue, the Star wallet and the store.
///
/// The Mac app has no ads and no rewarded Star: Stars come from the first-install bonus and from purchases
/// (owner's decision 2026-12-06, "맥은 사는거야").
@MainActor
@Observable
final class MacEncoderModel {
    private(set) var items: [MacQueueItem] = []
    private(set) var starBalance = 0
    private(set) var isUnlimited = LifetimeUnlock.isActive
    private(set) var products: [StoreProductInfo] = []
    private(set) var isConverting = false
    private(set) var isPurchasing = false
    var message: String?

    private let walletStore = StarWalletStore()
    private let pendingSaveStore = FilePendingSaveStore.shared
    @ObservationIgnored private lazy var purchaseService: PurchaseServing = StoreKitPurchaseService(
        fulfillment: PurchaseFulfillment(walletStore: walletStore, unlockStore: LifetimeUnlock.store)
    )
    @ObservationIgnored private var conversionTask: Task<Void, Never>?
    @ObservationIgnored private var isDebugSample = false

    private var core: TaptionVideoCore {
        TaptionVideoCore(services: TaptionVideoCoreServices(
            inspector: AVFoundationMediaInspector(),
            encoder: AVFoundationHEVCEncoderService(),
            storageChecker: FileSystemStorageChecker(),
            pendingSaveStore: pendingSaveStore,
            saveGateAuthorizer: MacSaveGate()
        ))
    }

    /// Converted files go to ~/Movies/BOKKI Encoder (the sandbox grants the Movies folder).
    var outputFolderURL: URL {
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        return movies.appendingPathComponent("BOKKI Encoder", isDirectory: true)
    }

    var waitingCount: Int { items.filter { $0.state == .waiting }.count }

    func start() async {
        guard !isDebugSample else { return }
        await refreshWallet()
        await purchaseService.startObservingTransactions()
        products = await purchaseService.loadProducts()
    }

    func refreshWallet() async {
        starBalance = await walletStore.currentSnapshot().balance
        isUnlimited = LifetimeUnlock.isActive
    }

    // MARK: Queue

    func add(urls: [URL]) {
        let known = Set(items.map(\.sourceURL))
        for url in urls where !known.contains(url) && SupportedVideoFileExtensions.contains(url.pathExtension) {
            items.append(MacQueueItem(sourceURL: url))
        }
    }

    func remove(_ item: MacQueueItem) {
        guard !isConverting || item.state != .converting(0) else { return }
        items.removeAll { $0.id == item.id && !Self.isRunning($0.state) }
    }

    func clearFinished() {
        items.removeAll {
            if case .done = $0.state { return true }
            if case .failed = $0.state { return true }
            return false
        }
    }

    func startConverting() {
        guard !isConverting, waitingCount > 0 else { return }
        if !isUnlimited, starBalance < waitingCount {
            message = String(localized: "Not enough Stars. One video uses one Star.")
            return
        }
        isConverting = true
        message = nil
        conversionTask = Task { [weak self] in
            await self?.convertWaitingItems()
            self?.isConverting = false
        }
    }

    func cancel() {
        conversionTask?.cancel()
    }

    private func convertWaitingItems() async {
        do {
            try FileManager.default.createDirectory(at: outputFolderURL, withIntermediateDirectories: true)
        } catch {
            AppLogger.error("Mac output folder could not be created", category: .encoding,
                            metadata: ["folder": outputFolderURL.path, "error": String(describing: error)])
            #if DEBUG
            print("BOKKI_ERROR output folder \(outputFolderURL.path): \(error)")
            #endif
        }
        while let index = items.firstIndex(where: { $0.state == .waiting }) {
            if Task.isCancelled { break }
            await convert(at: index)
        }
    }

    private func convert(at index: Int) async {
        let item = items[index]
        items[index].state = .converting(0)
        let charged = !isUnlimited
        if charged {
            do {
                starBalance = try await walletStore.consumeStar(source: "mac_convert").balance
            } catch {
                items[index].state = .failed(String(localized: "Not enough Stars. One video uses one Star."))
                return
            }
        }

        let didAccess = item.sourceURL.startAccessingSecurityScopedResource()
        defer { if didAccess { item.sourceURL.stopAccessingSecurityScopedResource() } }
        let temporaryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("mp4")
        do {
            let job = try await core.prepareSingleAssetHEVCJob(sourceURL: item.sourceURL, temporaryOutputURL: temporaryURL)
            let itemID = item.id
            let result = try await core.encodePreparedJob(job) { [weak self] progress in
                Task { @MainActor in
                    self?.setProgress(progress.fractionCompleted, for: itemID)
                }
            }
            let destination = uniqueDestination(for: item.sourceURL)
            try FileManager.default.moveItem(at: result.temporaryOutputURL, to: destination)
            if let pending = result.pendingSaveState {
                try? await pendingSaveStore.removePendingState(id: pending.id)
            }
            updateState(.done(destination), for: item.id)
        } catch {
            AppLogger.error("Mac conversion failed", category: .encoding,
                            metadata: ["source": item.displayName, "error": String(describing: error)])
            #if DEBUG
            print("BOKKI_ERROR \(item.displayName): \(error)")
            #endif
            try? FileManager.default.removeItem(at: temporaryURL)
            if charged {
                if let snapshot = try? await walletStore.refundStar(source: "mac_convert_failed") {
                    starBalance = snapshot.balance
                }
            }
            let text = error is CancellationError
                ? String(localized: "Cancelled. The Star was returned.")
                : String(localized: "Could not convert this video. The Star was returned.")
            updateState(.failed(text), for: item.id)
        }
    }

    private func setProgress(_ fraction: Double, for id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }), Self.isRunning(items[index].state) else { return }
        items[index].state = .converting(min(max(fraction, 0), 1))
    }

    private func updateState(_ state: MacQueueItem.State, for id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].state = state
    }

    private func uniqueDestination(for sourceURL: URL) -> URL {
        let base = sourceURL.deletingPathExtension().lastPathComponent + "_BOKKI"
        var candidate = outputFolderURL.appendingPathComponent(base).appendingPathExtension("mp4")
        var counter = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = outputFolderURL.appendingPathComponent("\(base) \(counter)").appendingPathExtension("mp4")
            counter += 1
        }
        return candidate
    }

    private static func isRunning(_ state: MacQueueItem.State) -> Bool {
        if case .converting = state { return true }
        return false
    }

    // MARK: Store

    func purchase(_ product: StoreProduct) async {
        guard !isPurchasing else { return }
        isPurchasing = true
        defer { isPurchasing = false }
        do {
            switch try await purchaseService.purchase(product) {
            case .starsGranted(let count):
                message = String(localized: "\(count) Stars added.")
            case .lifetimeUnlocked:
                message = String(localized: "Unlimited is on.")
            case .pending:
                message = String(localized: "The purchase is waiting for approval.")
            case .starsRevoked, .cancelled:
                break
            }
        } catch {
            message = error.localizedDescription
        }
        await refreshWallet()
    }

    func restorePurchases() async {
        do {
            _ = try await purchaseService.restorePurchases()
            message = String(localized: "Purchases restored.")
        } catch {
            message = error.localizedDescription
        }
        await refreshWallet()
    }

    func openOutputFolder() {
        try? FileManager.default.createDirectory(at: outputFolderURL, withIntermediateDirectories: true)
        NSWorkspace.shared.open(outputFolderURL)
    }

    func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

/// The Mac has no ad before saving: every finished conversion may be saved.
struct MacSaveGate: TaptionSaveGateAuthorizing {
    func authorizeFinalSave(for state: TaptionPendingSaveState) async throws -> Bool { true }
}

#if DEBUG
extension MacEncoderModel {
    /// Sample rows for `--bokki-snapshot`.
    static func debugSample() -> MacEncoderModel {
        let model = MacEncoderModel()
        model.isDebugSample = true
        model.starBalance = 3
        model.items = [
            MacQueueItem(sourceURL: URL(fileURLWithPath: "/tmp/여행_4K.mov"), state: .converting(0.62)),
            MacQueueItem(sourceURL: URL(fileURLWithPath: "/tmp/회의_녹화.mkv"), state: .waiting),
            MacQueueItem(sourceURL: URL(fileURLWithPath: "/tmp/캠코더_0412.avi"), state: .done(URL(fileURLWithPath: "/tmp/x.mp4")))
        ]
        model.isConverting = true
        model.products = StoreProduct.allCases.map {
            StoreProductInfo(product: $0, displayName: $0.rawValue, displayPrice: FakePurchaseService.listPrice($0))
        }
        return model
    }
}
#endif
