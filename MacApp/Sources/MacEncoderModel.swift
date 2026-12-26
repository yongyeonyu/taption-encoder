import AppKit
import Foundation
import Observation
import Photos
import PhotosUI
import SwiftUI
import CoreTransferable
import UniformTypeIdentifiers

struct MacPickedMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { file in
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let copy = folder.appendingPathComponent(file.file.lastPathComponent)
            do {
                try FileManager.default.copyItem(at: file.file, to: copy)
            } catch {
                try? FileManager.default.removeItem(at: folder)
                throw error
            }
            return MacPickedMovie(url: copy)
        }
    }
}

enum MacConversionError: Error { case requiresHEVC }

struct MacOutputSettings: Equatable {
    var codec: TaptionVideoCodec = .hevc
    var resolution: TaptionOutputResolutionPreset = .source
    var container: TaptionVideoContainer = .mp4

    static func title(for resolution: TaptionOutputResolutionPreset) -> String {
        resolution == .source ? String(localized: "Original quality") : resolution.menuTitle
    }

    var summary: String {
        [codec == .hevc ? "H.265" : "H.264", Self.title(for: resolution), container.defaultFileExtension.uppercased()]
            .joined(separator: " · ")
    }

    func policy(for track: TaptionVideoTrackInfo) -> TaptionVideoOutputPolicy {
        TaptionVideoOutputPolicy(videoCodec: codec, container: container,
            advancedOptions: .init(resizeTo: resolution.standardSize(for: track.displaySize)))
    }
}

/// One video dropped onto the menu bar popover.
struct MacQueueItem: Identifiable, Equatable {
    enum State: Equatable {
        case waiting
        case converting(Double)
        case done(URL)
        case savedToPhotos
        case failed(String)
        case cancelled(String)
    }

    let id = UUID()
    let sourceURL: URL
    var sourceFolder: URL?
    var fromPhotos = false
    var state: State = .waiting

    var isFinished: Bool {
        switch state {
        case .done, .savedToPhotos, .failed, .cancelled: return true
        case .waiting, .converting: return false
        }
    }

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
    private(set) var isImporting = false
    let agent = EncoderAgent()
    @ObservationIgnored var agentCompletion: ((String) -> Void)?
    var settings = MacOutputSettings()
    var settingsExpanded = false
    var message: String?

    private let walletStore: any StarWalletManaging & Sendable
    private let pendingSaveStore: FilePendingSaveStore

    init(walletStore: any StarWalletManaging & Sendable = StarWalletStore(),
         pendingSaveStore: FilePendingSaveStore = .shared) {
        self.walletStore = walletStore
        self.pendingSaveStore = pendingSaveStore
    }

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

    /// The folder converted files are saved to. The sandbox cannot write to an arbitrary folder (not even ~/Movies on
    /// this Mac, checked 2026-12-06), so the user picks one once; it is kept as a security-scoped bookmark.
    private(set) var outputFolderURL: URL? = MacOutputFolder.restore()

    var outputFolderName: String? { outputFolderURL?.lastPathComponent }

    /// Asks for the output folder. Returns false when the user cancels.
    @discardableResult
    func chooseOutputFolder() -> Bool {
        guard let url = MacOutputFolder.choose(current: outputFolderURL) else { return false }
        outputFolderURL = url
        return true
    }

    var waitingCount: Int { items.lazy.filter { $0.state == .waiting }.count }

    func start() async {
        guard !isDebugSample else { return }
        await refreshWallet()
        await purchaseService.startObservingTransactions()
        await refreshWallet()
        products = await purchaseService.loadProducts()
    }

    func refreshWallet() async {
        starBalance = await walletStore.currentSnapshot().balance
        isUnlimited = LifetimeUnlock.isActive
    }

    // MARK: Queue

    func add(urls: [URL]) async {
        guard !isConverting, !isImporting else { return }
        isImporting = true
        defer { isImporting = false }
        message = nil
        let existing = items.map(\.sourceURL)
        let inputs = await Task.detached(priority: .userInitiated) {
            var known = Set(existing.lazy.map(\.standardizedFileURL))
            var entries: [MacQueueItem] = []
            var failed = false
            var foundVideo = false
            func enqueue(_ video: URL, folder: URL? = nil) {
                foundVideo = true
                if known.insert(video.standardizedFileURL).inserted {
                    entries.append(MacQueueItem(sourceURL: video, sourceFolder: folder))
                }
            }
            for url in urls where url.isFileURL {
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    do {
                        var stack = [url]
                        while let directory = stack.popLast() {
                            let contents = try FolderContentsScanner.scan(folderURL: directory)
                            for video in contents.videoURLs { enqueue(video, folder: url) }
                            for subfolder in contents.folderURLs.reversed() {
                                let properties = try subfolder.resourceValues(forKeys: [.isSymbolicLinkKey])
                                if properties.isSymbolicLink == false { stack.append(subfolder) }
                            }
                        }
                    } catch { failed = true }
                } else if ExternalVideoOpenPolicy.canHandle(url: url) {
                    enqueue(url)
                }
            }
            return (entries: entries, failed: failed, foundVideo: foundVideo)
        }.value
        items += inputs.entries
        if inputs.failed {
            message = String(localized: "Could not read a folder. Check access and try again.")
        } else if !inputs.foundVideo {
            message = String(localized: "No supported videos found.")
        }
    }

    func restoreAutomaticSaving() {
        guard !isConverting else { return }
        outputFolderURL?.stopAccessingSecurityScopedResource()
        outputFolderURL = nil
        UserDefaults.standard.removeObject(forKey: MacOutputFolder.bookmarkKey)
    }

    func reorder(_ id: UUID, onto target: UUID) -> Bool {
        guard id != target,
              let from = items.firstIndex(where: { $0.id == id && $0.state == .waiting }),
              let to = items.firstIndex(where: { $0.id == target && $0.state == .waiting }) else { return false }
        let moved = items.remove(at: from)
        items.insert(moved, at: to)
        return true
    }

    func addPhotos(_ selection: [PhotosPickerItem]) async {
        guard !isImporting, !isConverting else { return }
        isImporting = true
        defer { isImporting = false }
        message = nil
        for pick in selection {
            if let movie = try? await pick.loadTransferable(type: MacPickedMovie.self) {
                items.append(MacQueueItem(sourceURL: movie.url, fromPhotos: true))
            } else { message = String(localized: "Could not load a video from Photos.") }
        }
    }

    private func removePhotoCopy(_ item: MacQueueItem) {
        guard item.fromPhotos else { return }
        try? FileManager.default.removeItem(at: item.sourceURL)
        try? FileManager.default.removeItem(at: item.sourceURL.deletingLastPathComponent())
    }

    func remove(_ item: MacQueueItem) {
        guard let index = items.firstIndex(where: { $0.id == item.id }), !Self.isRunning(items[index].state) else { return }
        removePhotoCopy(items.remove(at: index))
    }

    func clearFinished() {
        for item in items where item.isFinished { removePhotoCopy(item) }
        items.removeAll(where: \.isFinished)
    }

    func startConverting(target: UUID? = nil, proposal: MacOutputSettings? = nil) {
        guard !isConverting, !isImporting else { return }
        let batchIDs = Set(items.lazy.filter { $0.state == .waiting && (target == nil || $0.id == target) }.map(\.id))
        guard !batchIDs.isEmpty else { return }
        isUnlimited = LifetimeUnlock.isActive
        if !isUnlimited, starBalance < batchIDs.count {
            message = String(localized: "Not enough Stars. One video uses one Star.")
            return
        }
        isConverting = true
        message = nil
        let batchSettings = proposal ?? settings
        conversionTask = Task { [weak self] in
            guard let self else { return }
            await self.convertWaitingItems(settings: batchSettings, target: target)
            self.isConverting = false
            if let finish = self.agentCompletion {
                self.agentCompletion = nil
                let batch = self.items.filter { batchIDs.contains($0.id) }
                let success = batch.count == batchIDs.count && batch.allSatisfy {
                    switch $0.state {
                    case .done, .savedToPhotos: return true
                    default: return false
                    }
                }
                finish(success ? "applied" : (Task.isCancelled ? "cancelled" : "failed"))
            }
        }
    }

    func cancel() {
        conversionTask?.cancel()
    }

    private func convertWaitingItems(settings: MacOutputSettings, target: UUID?) async {
        defer {
            for url in grantedFolders.values { url.stopAccessingSecurityScopedResource() }
            grantedFolders.removeAll()
            siblingFolders.removeAll()
        }
        while let index = items.firstIndex(where: { $0.state == .waiting && (target == nil || $0.id == target) }) {
            if Task.isCancelled { break }
            await convert(at: index, settings: settings)
        }
    }

    @ObservationIgnored private var grantedFolders: [URL: URL] = [:]
    @ObservationIgnored private var siblingFolders: [URL: URL] = [:]

    private func destinationFolder(for item: MacQueueItem) throws -> URL? {
        if let outputFolderURL { return outputFolderURL }
        if item.fromPhotos { return nil }
        let parent = (item.sourceFolder ?? item.sourceURL).deletingLastPathComponent().standardizedFileURL
        let files = FileManager.default
        var writable = grantedFolders[parent] ?? parent
        if !files.isWritableFile(atPath: writable.path) {
            let panel = NSOpenPanel()
            panel.directoryURL = parent
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.message = String(localized: "Allow saving beside the original by selecting this folder.")
            guard panel.runModal() == .OK, let selected = panel.url else { throw CancellationError() }
            guard selected.standardizedFileURL.path == parent.path else { throw CocoaError(.fileWriteNoPermission) }
            if selected.startAccessingSecurityScopedResource() { grantedFolders[parent] = selected }
            writable = selected
        }
        guard let root = item.sourceFolder else { return writable }
        func mirror(in destination: URL) throws -> URL {
            let parent = item.sourceURL.deletingLastPathComponent().standardizedFileURL.pathComponents
            let prefix = root.standardizedFileURL.pathComponents
            guard parent.starts(with: prefix) else { throw CocoaError(.fileReadInvalidFileName) }
            var folder = destination
            for component in parent.dropFirst(prefix.count) {
                folder.appendPathComponent(component, isDirectory: true)
                try files.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            return folder
        }
        if let existing = siblingFolders[root] { return try mirror(in: existing) }
        let base = root.lastPathComponent + "_BOKKI"
        var number = 1
        while true {
            let folder = writable.appendingPathComponent(number == 1 ? base : base + " " + String(number), isDirectory: true)
            do {
                try files.createDirectory(at: folder, withIntermediateDirectories: false)
            } catch CocoaError.fileWriteFileExists {
                number += 1
                continue
            }
            siblingFolders[root] = folder
            return try mirror(in: folder)
        }
    }

    private func convert(at index: Int, settings: MacOutputSettings) async {
        let item = items[index]
        items[index].state = .converting(0)
        let folder: URL?
        do {
            folder = try destinationFolder(for: item)
            if folder == nil {
                let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
                guard status == .authorized || status == .limited else { throw CocoaError(.fileWriteNoPermission) }
            }
            try Task.checkCancellation()
        } catch is CancellationError {
            updateState(.cancelled(String(localized: "Cancelled.")), for: item.id)
            cancel()
            return
        } catch {
            updateState(.failed(error.localizedDescription), for: item.id)
            return
        }
        isUnlimited = LifetimeUnlock.isActive
        var charged = false
        if !isUnlimited {
            do {
                starBalance = try await walletStore.consumeStar(source: "mac_convert").balance
                charged = true
            } catch {
                updateState(.failed(String(localized: "Not enough Stars. One video uses one Star.")), for: item.id)
                return
            }
        }

        let scope = item.sourceFolder ?? item.sourceURL
        let didAccess = scope.startAccessingSecurityScopedResource()
        defer { if didAccess { scope.stopAccessingSecurityScopedResource() } }
        let fileExtension = settings.container.defaultFileExtension
        // Check capacity and encode on the destination volume. The final move is
        // then a rename, even when the selected folder is on an external SSD.
        let temporaryURL = (folder ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent(".bokki-\(UUID().uuidString)")
            .appendingPathExtension(fileExtension)
        do {
            try Task.checkCancellation()
            let engine = core
            let asset = try await engine.services.inspector.inspectVideo(at: item.sourceURL)
            guard let track = asset.videoTrack else { throw TaptionVideoCoreError.noVideoTrack }
            let job = try await engine.prepareSingleAssetJob(
                asset: asset, sourceURL: item.sourceURL, temporaryOutputURL: temporaryURL,
                outputPolicy: settings.policy(for: track)
            )
            if settings.codec == .hevc, !job.routeSelection.isEncodableNow {
                throw TaptionVideoCoreError.unsupportedSourceCodec(track.codec)
            }
            guard job.storageRequirement.hasEnoughSpace else {
                throw CocoaError(.fileWriteOutOfSpace)
            }
            try Task.checkCancellation()
            let itemID = item.id
            let result = try await engine.encodePreparedJob(job) { [weak self] progress in
                Task { @MainActor in
                    self?.setProgress(progress.fractionCompleted, for: itemID)
                }
            }
            if Task.isCancelled {
                if let pending = result.pendingSaveState {
                    try? await pendingSaveStore.removePendingState(id: pending.id)
                }
                throw CancellationError()
            }
            let completed: MacQueueItem.State
            if let folder {
                let destination = uniqueDestination(for: item.sourceURL, in: folder, fileExtension: fileExtension)
                try FileManager.default.moveItem(at: result.temporaryOutputURL, to: destination)
                completed = .done(destination)
            } else {
                let movie = result.temporaryOutputURL
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: movie, options: nil)
                }
                try? FileManager.default.removeItem(at: movie)
                completed = .savedToPhotos
            }
            if let pending = result.pendingSaveState {
                try? await pendingSaveStore.removePendingState(id: pending.id)
            }
            updateState(completed, for: item.id)
        } catch {
            let cancelled = Task.isCancelled || error is CancellationError
            if !cancelled {
                AppLogger.error("Mac conversion failed", category: .encoding,
                                metadata: ["source": item.displayName, "error": String(describing: error)])
                #if DEBUG
                print("BOKKI_ERROR \(item.displayName): \(error)")
                #endif
            }
            try? FileManager.default.removeItem(at: temporaryURL)
            var refunded = false
            if charged, let snapshot = try? await walletStore.refundStar(source: "mac_convert_failed") {
                starBalance = snapshot.balance
                refunded = true
            }
            // The entitlement may have changed while encoding. Refund the original
            // debit regardless, but never show a Star message beside the infinity badge.
            isUnlimited = LifetimeUnlock.isActive
            var text = cancelled ? String(localized: "Cancelled.") : String(localized: "Could not convert this video.")
            if !cancelled, error is MacConversionError {
                text = String(localized: "This video needs H.265. Change the codec and try again.")
            }
            if charged && !isUnlimited {
                text += " " + (refunded ? String(localized: "The Star was returned.")
                                     : String(localized: "Could not return the Star."))
            }
            updateState(cancelled ? .cancelled(text) : .failed(text), for: item.id)
        }
    }

    private func setProgress(_ fraction: Double, for id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }), Self.isRunning(items[index].state) else { return }
        agent.updateProgress(fraction, video:id)
        items[index].state = .converting(min(max(fraction, 0), 1))
    }

    private func updateState(_ state: MacQueueItem.State, for id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].state = state
    }

    private func uniqueDestination(for sourceURL: URL, in outputFolderURL: URL, fileExtension: String) -> URL {
        let base = sourceURL.deletingPathExtension().lastPathComponent + "_BOKKI"
        var candidate = outputFolderURL.appendingPathComponent(base).appendingPathExtension(fileExtension)
        var counter = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = outputFolderURL.appendingPathComponent("\(base) \(counter)").appendingPathExtension(fileExtension)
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
        guard let outputFolderURL else {
            chooseOutputFolder()
            return
        }
        NSWorkspace.shared.open(outputFolderURL)
    }

    /// Opens a video in the default player. The app has no player of its own: it stays a small converter.
    func play(_ url: URL) {
        if !NSWorkspace.shared.open(url) {
            message = String(localized: "No app on this Mac can play this video.")
        }
    }

    func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

/// The output folder the user picked, kept across launches as a security-scoped bookmark.
enum MacOutputFolder {
    static let bookmarkKey = "macOutputFolderBookmark"

    /// Resolves the saved folder and starts accessing it for the rest of the app's life.
    static func restore(defaults: UserDefaults = .standard) -> URL? {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "--bokki-output-folder"), index + 1 < arguments.count {
            return URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
        }
        #endif
        guard let data = defaults.data(forKey: bookmarkKey) else { return nil }
        var isStale = false
        do {
            let url = try URL(resolvingBookmarkData: data, options: .withSecurityScope, relativeTo: nil,
                              bookmarkDataIsStale: &isStale)
            guard url.startAccessingSecurityScopedResource() else { return nil }
            if isStale { save(url, defaults: defaults) }
            return url
        } catch {
            AppLogger.warning("Mac output folder bookmark could not be resolved", category: .fileImport,
                              metadata: ["error": error.localizedDescription])
            defaults.removeObject(forKey: bookmarkKey)
            return nil
        }
    }

    @MainActor
    static func choose(current: URL?, defaults: UserDefaults = .standard) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Choose")
        panel.message = String(localized: "Choose where BOKKI Encoder saves converted videos.")
        panel.directoryURL = current ?? realHomeDirectory().appendingPathComponent("Movies", isDirectory: true)
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        current?.stopAccessingSecurityScopedResource()
        _ = url.startAccessingSecurityScopedResource()
        save(url, defaults: defaults)
        return url
    }

    private static func save(_ url: URL, defaults: UserDefaults) {
        do {
            let data = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
            defaults.set(data, forKey: bookmarkKey)
        } catch {
            AppLogger.warning("Mac output folder bookmark could not be saved", category: .fileImport,
                              metadata: ["error": error.localizedDescription])
        }
    }

    /// The user's real home folder; in the sandbox `homeDirectoryForCurrentUser` is the container.
    private static func realHomeDirectory() -> URL {
        if let home = getpwuid(getuid())?.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: home), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }
}

/// The Mac has no ad before saving: every finished conversion may be saved.
struct MacSaveGate: TaptionSaveGateAuthorizing {
    func authorizeFinalSave(for state: TaptionPendingSaveState) async throws -> Bool { true }
}

#if DEBUG
extension MacEncoderModel {
    static func isolatedCheckModel(wallet: any StarWalletManaging & Sendable, folder: URL) -> MacEncoderModel {
        let model = MacEncoderModel(walletStore: wallet, pendingSaveStore: FilePendingSaveStore(
            fileURL: folder.appendingPathComponent("manifest.json"), recoveryDirectoryURL: folder,
            orphanedOutputCutoff: nil))
        model.outputFolderURL = folder
        model.isDebugSample = true
        return model
    }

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
