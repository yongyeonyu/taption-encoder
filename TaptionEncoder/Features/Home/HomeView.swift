import Darwin
import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import UIKit

enum HomeSystemDocumentPickerMode: String, Identifiable {
    case files
    case folder
    case outputFolder

    var id: String { rawValue }
    var allowedContentTypes: [UTType] {
        switch self {
        case .files: return ImportableVideoTypes.all + [CreatorProject.fileType]
        case .folder, .outputFolder: return [.folder]
        }
    }
    var allowsMultipleSelection: Bool { self == .files }
}

/// UIKit may finish its automatic dismissal before or after delivering the selection.
@MainActor
final class HomeDocumentPickerHandoff: ObservableObject {
    typealias Selection = (HomeSystemDocumentPickerMode, Result<[URL], Error>)
    private(set) var requestID: UUID?
    private var mode: HomeSystemDocumentPickerMode?
    private var selection: Selection?
    private var isDismissed = false

    func protectSelection(otherPickerActive: Bool) {
        if requestID != nil || otherPickerActive {
            ExternalVideoOpenInbox.discardCompetingProjects()
        }
    }

    func begin(_ mode: HomeSystemDocumentPickerMode) {
        requestID = UUID()
        self.mode = mode
        selection = nil
        isDismissed = false
    }

    func receive(_ result: Result<[URL], Error>, requestID: UUID?) -> Selection? {
        guard let requestID, requestID == self.requestID, let mode, selection == nil else { return nil }
        selection = (mode, result)
        return takeIfReady()
    }

    func didDismiss() -> Selection? {
        isDismissed = true
        return takeIfReady()
    }

    private func takeIfReady() -> Selection? {
        guard isDismissed, let selection else { return nil }
        self.selection = nil
        mode = nil
        requestID = nil
        return selection
    }
}

struct HomeView: View {
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var showAgentSettings = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var viewModel: HomeViewModel
    @ObservedObject private var agentInbox = EncoderRequestInbox.shared
    @State private var creatorRequest: CreatorRequest?
    @State private var creatorSelection: PhotoLibrarySelection?
    @State private var activeImportBrowser: HomeImportBrowserMode?
    @State private var didCompleteImportBrowserSelection = false
    @State private var activeSystemDocumentPicker: HomeSystemDocumentPickerMode?
    @StateObject private var documentPickerHandoff = HomeDocumentPickerHandoff()
    @State private var isPhotosPickerPresented = false
    @State private var isConfirmingClearAll = false
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var photoImportTask: Task<Void, Never>?
    @State private var isPhotoLibraryBrowserPresented = false
    @State private var pendingPhotoLibrarySelection: PhotoLibrarySelection?
    @State private var choosesSinglePhotoVideo = false
    @State private var activeMenuSheet: HomeMenuSheet?
    /// Set by the promotion's Watch Ad button; the ad starts once the sheet has gone.
    @State private var startsStarAdAfterMenuSheetDismiss = false
    /// Unlimited (Pro): no ads, infinite Stars, gold theme. Follows the cached flag live.
    @AppStorage(UserDefaultsLifetimeUnlockStore.key) private var isProUnlocked = false
    @State private var isOutputSizePopoverPresented = false
    @State private var isOutputSettingsPresented = false
    @State private var outputSizeDraftMB: Double?
    @State private var isPreviewPictureInPictureActive = false
    @State private var recentExternalOpens: [URL: TimeInterval] = [:]
    @State private var isDocumentPickerAdSuppressed = false
    @State private var isPhotosPickerAdSuppressed = false
    @State private var canRequestInitialFolderAccess = false
    #if DEBUG
    @State private var didOpenDebugPreviewFile = false
    @State private var didOpenDebugPreviewSample = false
    @State private var didOpenDebugSampleLibrary = false
    @State private var didSeedDebugQueue = false
    #endif

    init(environment: AppEnvironment = .phase0) {
        _viewModel = StateObject(wrappedValue: HomeViewModel(environment: environment))
    }

    #if DEBUG
    init(previewModel: HomeViewModel, showingOutput: Bool) {
        _viewModel = StateObject(wrappedValue: previewModel)
        _isOutputSettingsPresented = State(initialValue: showingOutput)
    }
    #endif

    // A stopped folder batch also uses .completed, but has no saved file size.
    private var didSaveFile: Bool {
        guard case .completed(let output) = viewModel.state else { return false }
        return output.fileSizeBytes != nil
    }

    var body: some View {
        screenBody.analyticsScreen(.home, returnsTo: nil)
            .environment(\.colorScheme, .dark)
            .sensoryFeedback(.success, trigger: didSaveFile) { _, saved in saved }
            .alert(item: $agentInbox.cancellation) { request in
                Alert(title: Text("AI requests cancellation"),
                      message: Text(viewModel.activeEncodingRun?.review.source.displayName ?? ""),
                      primaryButton: .cancel(Text("Keep converting")),
                      secondaryButton: .destructive(Text("Cancel conversion")) {
                          if agentInbox.mayCancel(request, activePlan:viewModel.activeEncodingRun?.review.job.plan.id) {
                              viewModel.cancel()
                          }
                      })
            }
            .sheet(item: $creatorRequest, onDismiss: {
                if let selection = creatorSelection {
                    creatorSelection = nil
                    viewModel.startPhotoLibraryFlow(selection)
                }
                drainPendingExternalVideoOpens(source: "creatorDismissed")
            }) { request in
                CreatorProjectSheet(request: request, model: viewModel) { creatorSelection = $0 }
            }
    }

    @ViewBuilder
    private var screenBody: some View {
        GeometryReader { geometry in
            let reservesFailureLogArea = viewModel.state.reservesFailureLogArea
            let metrics = HomeLayoutMetrics(
                size: geometry.size,
                safeAreaInsets: geometry.safeAreaInsets,
                reservesFailureLogArea: reservesFailureLogArea
            )
            let isFullScreenVideoPlaybackActive =
                viewModel.activePreview != nil && !isPreviewPictureInPictureActive

            ZStack {
                ZStack {
                    // Rebuilt when Pro changes so every colour switches theme at once. Only the
                    // drawing is rebuilt: the view model and the queue live on `HomeView`.
                    ZStack {
                        HomePalette.appBackground
                            .ignoresSafeArea()

                        homeContent(
                            metrics: metrics,
                            reservesFailureLogArea: reservesFailureLogArea,
                            showsPlaybackActions: !isFullScreenVideoPlaybackActive
                        )
                    }
                    .environment(\.colorScheme, systemScheme)
                    .tint(HomePalette.accent)
                    .id(isProUnlocked)

                    if let preview = viewModel.miniPlayerPreview {
                        miniPlayerOverlay(
                            preview: preview,
                            containerSize: geometry.size,
                            safeAreaInsets: geometry.safeAreaInsets
                        )
                        .transition(
                            TaptionMotion.transition(
                                .move(edge: .bottom).combined(with: .opacity),
                                reduceMotion: reduceMotion
                            )
                        )
                        .zIndex(20)
                    }
                }
                .zIndex(isPreviewPictureInPictureActive ? 30 : 0)

                if let preview = viewModel.activePreview, viewModel.folderPreviewContext == nil {
                    queueVideoPreviewOverlay(preview: preview)
                        .ignoresSafeArea()
                        .zIndex(20)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .top)
            .onChange(of: metrics.usesWideLayout) { _, _ in
                // Folding or unfolding changes the layout class while the app is running, and UIKit
                // does not re-ask for supported orientations by itself. Re-applying the policy here
                // is what lets an unfolded foldable rotate like the iPad it now looks like.
                AppOrientationController.shared.refreshHomeOrientationsForCurrentGeometry()
            }
        }
        .sheet(
            item: $activeImportBrowser,
            onDismiss: handleImportBrowserDismiss
        ) { mode in
            HomeImportBrowserView(
                mode: mode,
                context: viewModel.importBrowserContext,
                folders: viewModel.importBrowserFolders,
                files: viewModel.importBrowserFiles,
                onOpenFolder: { viewModel.navigateImportBrowserIntoFolder(id: $0) },
                onToggleFile: { viewModel.toggleImportBrowserFileSelection(id: $0) },
                onBack: { viewModel.navigateImportBrowserUp() },
                onImport: { importFromBrowser(mode: mode) },
                onClose: { closeImportBrowser(mode: mode) }
            )
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .sheet(
            item: Binding(
                get: { viewModel.folderPreviewContext },
                set: { context in
                    if context == nil {
                        viewModel.dismissFolderPreviewBrowser()
                    }
                }
            )
        ) { context in
            FolderPreviewBrowserView(
                context: context,
                files: viewModel.folderPreviewFileSnapshots,
                onSelect: { viewModel.selectFolderPreviewFile(id: $0) },
                onImportAll: { viewModel.importFolderPreviewBatch() },
                onClose: { viewModel.dismissFolderPreviewBrowser() }
            )
            .overlay {
                // A presented browser sheet sits above the home overlay. Keep
                // browser playback on this surface so its queue action is reachable.
                if let preview = viewModel.activePreview {
                    queueVideoPreviewOverlay(preview: preview)
                        .ignoresSafeArea()
                }
            }
            .presentationDetents([.large])
            .presentationDragIndicator(viewModel.activePreview == nil ? .visible : .hidden)
            .interactiveDismissDisabled(viewModel.activePreview != nil)
        }
        .sheet(item: $activeMenuSheet, onDismiss: startStarAdAfterPromotionClosedIfRequested) { sheet in
            HomeMenuSheetView(
                sheet: sheet,
                onOptimizationProfileChanged: { viewModel.selectEncodingOptimizationProfile($0) },
                loadVideoFolders: { viewModel.connectedVideoFolders },
                onConnectVideoFolders: { viewModel.connectVideoFolders($0) },
                purchaseService: viewModel.purchaseService,
                isFirstStarPurchase: viewModel.starWalletSnapshot.totalPurchased == 0,
                onWalletChanged: { Task { await viewModel.refreshStarsIfNeeded() } },
                onWatchAd: watchAdFromStarPromotion
            )
            // Buying Unlimited here repaints the open sheet in the Pro theme too.
            .id(isProUnlocked)
        }
        .sheet(isPresented: $isOutputSettingsPresented) {
            outputSettingsSheet
                .environment(\.dynamicTypeSize, typeSize)
        }
        .sheet(isPresented: $showAgentSettings) {
            NavigationStack {
                EncoderHubPanel()
                    .navigationTitle("BOKKI Encoder")
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showAgentSettings = false }
                        }
                    }
            }
        }
        .sheet(
            item: Binding(
                get: { viewModel.trimEditorTarget },
                set: { target in
                    if target == nil {
                        viewModel.cancelTrimEditor()
                    }
                }
            )
        ) { target in
            TrimEditorView(
                target: target,
                makeStoreSheet: {
                    AnyView(
                        StoreSheetView(
                            service: viewModel.purchaseService,
                            isFirstStarPurchase: viewModel.starWalletSnapshot.totalPurchased == 0,
                            onWalletChanged: { Task { await viewModel.refreshStarsIfNeeded() } }
                        )
                    )
                },
                onCancel: { viewModel.cancelTrimEditor() },
                onDone: { viewModel.finishTrimEditor(target, cuts: $0, mode: $1) }
            )
            .presentationDetents([.large])
            .interactiveDismissDisabled()
        }
        .alert(
            item: Binding(
                get: { viewModel.batteryEncodingAlert },
                set: { alert in
                    if alert == nil {
                        viewModel.dismissBatteryEncodingAlert()
                    }
                }
            )
        ) { alert in
            Alert(
                title: Text(alert.title),
                message: Text(alert.message),
                dismissButton: .default(Text("OK")) {
                    viewModel.dismissBatteryEncodingAlert()
                }
            )
        }
        .overlay {
            if let preparation = viewModel.cutPreparation {
                cutPreparationOverlay(preparation)
            }
        }
        .multiFileEncodingDialog(viewModel: viewModel)
        .starLimitedSelectionAlert(viewModel: viewModel, onBuyStars: { activeMenuSheet = .store })
        .pendingSaveDestinationDialog(viewModel: viewModel)
        .savedFolderDialog(viewModel: viewModel)
        .sheet(isPresented: $isPhotoLibraryBrowserPresented, onDismiss: completePhotoLibraryBrowserDismissal) {
            PhotoLibraryBrowserView(onSelect: { selection in
                pendingPhotoLibrarySelection = selection
                isPhotoLibraryBrowserPresented = false
            }, onChooseOneVideo: {
                choosesSinglePhotoVideo = true
                isPhotoLibraryBrowserPresented = false
            })
        }
        .photosPicker(
            isPresented: $isPhotosPickerPresented,
            selection: $selectedPhotoItem,
            matching: .videos,
            preferredItemEncoding: .current
        )
        .sheet(item: $activeSystemDocumentPicker, onDismiss: completeSystemDocumentPickerDismissal) { mode in
            let requestID = documentPickerHandoff.requestID
            VideoDocumentPicker(contentTypes: mode.allowedContentTypes,
                allowsMultipleSelection: mode.allowsMultipleSelection,
                directoryURL: VideoDocumentPicker.localDocumentsDirectory(),
                accessibilityIdentifier: "picker.home." + mode.rawValue, onPick: { urls in
                    receiveSystemDocumentPickerResult(.success(urls), requestID: requestID)
                }, onCancel: {
                    receiveSystemDocumentPickerResult(.success([]), requestID: requestID)
                })
                .ignoresSafeArea()
        }
        .onChange(of: selectedPhotoItem) { _, newItem in
            handleSelectedPhotoItemChange(newItem)
        }
        .onChange(of: viewModel.activePreview?.id) { _, _ in
            isPreviewPictureInPictureActive = false
        }
        .onChange(of: isPhotosPickerPresented) { _, isPresented in
            if !isPresented {
                endPhotosPickerAdSuppressionIfNeeded()
            }
        }
        .onOpenURL { url in
            if EncoderBYOADeepLink.opensSettings(url) {
                showAgentSettings = true
            } else {
                handleExternalVideoOpen(url: url, source: "scene")
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            QueueVideoThumbnailRenderer.clearThumbnailCache()
        }
        .onReceive(NotificationCenter.default.publisher(for: .purchasesDidChange)) { _ in
            Task { await viewModel.refreshStarsIfNeeded() }
        }
        .onChange(of: viewModel.canAcceptExternalVideo) { _, ready in
            if ready {
                drainPendingExternalVideoOpens(source: "deferred")
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .taptionExternalVideoOpenRequested)) { _ in
            drainPendingExternalVideoOpens(source: "delegate")
        }
        .task {
            // First, so a Pro owner's unlock is known before any ad loads, and interrupted
            // purchases are applied right away.
            await viewModel.startObservingPurchases()
            await AdMobBootstrapper.refreshOnActive()
            // Restore unsaved results before opening a file handed over at launch. The other way
            // round, the restore replaces the new file's security scope and its state mid-inspect.
            await viewModel.restorePendingSavesIfNeeded()
            drainPendingExternalVideoOpens(source: "pending")
            await viewModel.refreshStarsIfNeeded()
            #if DEBUG
            openDebugPreviewFileIfRequested()
            openDebugPreviewSampleIfRequested()
            openDebugSampleLibraryIfRequested()
            seedDebugQueueIfRequested()
            let suppressLaunchPrompts = DebugQueueSeedLaunchOption.isPresent(in: ProcessInfo.processInfo.arguments)
            #else
            let suppressLaunchPrompts = false
            #endif
            if !suppressLaunchPrompts {
                showLaunchStarPromotionIfDue()
                canRequestInitialFolderAccess = true
            }
        }
        .videoFolderAccessRequest(
            id: canRequestInitialFolderAccess && creatorRequest == nil && !viewModel.state.isBusy && viewModel.activePreview == nil
                && activeSystemDocumentPicker == nil && activeImportBrowser == nil && activeMenuSheet == nil
                && !isPhotoLibraryBrowserPresented && !isPhotosPickerPresented && !isOutputSettingsPresented
                ? "initial-video-folder" : nil,
            directoryURL: nil, isInitialRequest: true, promptScheme: systemScheme,
            onRequest: { viewModel.consumeInitialVideoFolderAccessRequest() },
            onConnect: { viewModel.connectVideoFolder($0) }
        )
    }

    private func queueVideoPreviewOverlay(preview: QueueVideoPreview) -> some View {
        QueueVideoPreviewView(
            preview: preview,
            adUnitID: viewModel.bannerAdUnitID,
            isAddedToList: viewModel.isPreviewAddedToList(preview),
            canAddToList: viewModel.canAddPreviewToList(preview),
            onAddToList: { viewModel.addPreviewToList(preview) },
            onClose: {
                isPreviewPictureInPictureActive = false
                viewModel.closePreviewFromPlayer()
            },
            onMinimize: { snapshot in
                isPreviewPictureInPictureActive = false
                viewModel.minimizePreview(preview, snapshot: snapshot)
            },
            onPictureInPictureActiveChanged: { isActive in
                guard viewModel.activePreview?.id == preview.id else { return }
                isPreviewPictureInPictureActive = isActive
            },
            onPrevious: { viewModel.openPreviousPreview() },
            onNext: { viewModel.openNextPreview() },
            onAuthorizeFolder: { viewModel.authorizeSingleFilePreviewFolder($0, navigationOffset: $1) },
            onRestoreFolderNavigation: { viewModel.restoreSingleFilePreviewNavigation(offset: $0) },
            onRequestFolderAccess: { viewModel.consumePreviewFolderAccessRequest(for: preview.id) }
        )
    }

    // Reserve space outside the scrollable content only for the ready action.
    // Progress, cancellation, save and error details keep their existing flow.
    private var pinsConversion: Bool {
        guard typeSize.isAccessibilitySize, case .readyToStart = viewModel.state else { return false }
        return true
    }

    private func homeContent(
        metrics: HomeLayoutMetrics,
        reservesFailureLogArea: Bool,
        showsPlaybackActions: Bool
    ) -> some View {
        Group {
            if metrics.usesWorkspace {
                workspace(
                    metrics: metrics,
                    reservesFailureLogArea: reservesFailureLogArea,
                    showsPlaybackActions: showsPlaybackActions
                )
            } else if metrics.usesScrollableLayout || typeSize >= .xLarge {
                ScrollView {
                    singleColumnHomeContent(
                        metrics: metrics,
                        reservesFailureLogArea: reservesFailureLogArea,
                        showsPlaybackActions: showsPlaybackActions
                    )
                    .frame(minHeight: pinsConversion ? nil : metrics.canvasHeight - metrics.verticalPadding * 2)
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if pinsConversion {
                        encodingControls(metrics: metrics, reservesFailureLogArea: reservesFailureLogArea,
                                         showsPlaybackActions: showsPlaybackActions)
                            .padding(.top, 8)
                            .background(HomePalette.appBackground)
                    }
                }
            } else {
                singleColumnHomeContent(
                    metrics: metrics,
                    reservesFailureLogArea: reservesFailureLogArea,
                    showsPlaybackActions: showsPlaybackActions
                )
            }
        }
        .padding(.horizontal, metrics.horizontalPadding)
        .padding(.vertical, metrics.verticalPadding)
        .frame(width: metrics.canvasWidth, height: metrics.canvasHeight, alignment: .top)
        .background(HomePalette.appBackground)
        .clipped()
    }

    private func singleColumnHomeContent(
        metrics: HomeLayoutMetrics,
        reservesFailureLogArea: Bool,
        showsPlaybackActions: Bool
    ) -> some View {
        VStack(spacing: metrics.verticalSpacing) {
            header(metrics: metrics)
            topBanner(metrics: metrics)
            sourceControls(metrics: metrics)
            queueHeading(metrics: metrics)
            loadedFilesPanel(metrics: metrics)
            outputDisclosure(metrics: metrics)
            if !reservesFailureLogArea {
                Spacer(minLength: 0)
            }
            if !pinsConversion {
                encodingControls(
                    metrics: metrics,
                    reservesFailureLogArea: reservesFailureLogArea,
                    showsPlaybackActions: showsPlaybackActions
                )
            }
            bottomBanner(metrics: metrics)
        }
    }

    private func workspace(
        metrics: HomeLayoutMetrics,
        reservesFailureLogArea: Bool,
        showsPlaybackActions: Bool
    ) -> some View {
        let inspector = metrics.inspectorWidth
        let pairsOutput = metrics.workspaceWidth >= 540 && !reservesFailureLogArea
        let spacing: CGFloat = metrics.canvasHeight < 740 ? 8 : 16
        let contentHeight = max(0, metrics.canvasHeight - metrics.verticalPadding * 2)
        let controls = encodingControls(
            metrics: metrics,
            reservesFailureLogArea: reservesFailureLogArea,
            showsPlaybackActions: showsPlaybackActions
        )
        return ScrollView {
            VStack(spacing: spacing) {
                header(metrics: metrics)
                topBanner(metrics: metrics)
                if !metrics.usesInlineSources {
                    sourceControls(metrics: metrics)
                }
                if let inspector {
                    HStack(alignment: .top, spacing: 16) {
                        VStack(spacing: spacing) {
                            queueHeading(metrics: metrics)
                            loadedFilesPanel(metrics: metrics)
                        }
                        .frame(maxWidth: .infinity)
                        Rectangle().fill(HomePalette.border).frame(width: 1)
                        VStack(alignment: .leading, spacing: 16) {
                            outputDisclosure(metrics: metrics)
                            VStack(alignment: .leading, spacing: 10) {
                                Label(viewModel.selectedVideoCodecText, systemImage: "film")
                                Label(viewModel.selectedAudioCodecText, systemImage: "waveform")
                            }
                            .font(.subheadline)
                            .foregroundStyle(HomePalette.mutedText)
                            .padding(.horizontal, 6)
                            if !pinsConversion {
                                Divider()
                                controls
                            }
                        }
                        .frame(width: inspector)
                    }
                } else {
                    queueHeading(metrics: metrics)
                    loadedFilesPanel(metrics: metrics)
                    if !pinsConversion {
                        Divider()
                        if pairsOutput {
                            HStack(spacing: 20) {
                                outputDisclosure(metrics: metrics)
                                controls.frame(width: metrics.workspaceWidth * 0.44)
                            }
                        } else {
                            outputDisclosure(metrics: metrics)
                            controls
                        }
                    } else if !pairsOutput {
                        outputDisclosure(metrics: metrics)
                    }
                }
                Spacer(minLength: 0)
                bottomBanner(metrics: metrics)
            }
            .frame(minHeight: pinsConversion ? nil : contentHeight, alignment: .top)
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if pinsConversion {
                VStack(spacing: 8) {
                    Divider()
                    if let inspector {
                        controls.frame(width: inspector)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    } else if pairsOutput {
                        HStack(spacing: 20) {
                            outputDisclosure(metrics: metrics)
                            controls.frame(width: metrics.workspaceWidth * 0.44)
                        }
                    } else {
                        controls
                    }
                }
                .background(HomePalette.appBackground)
            }
        }
    }

    private func topBanner(metrics: HomeLayoutMetrics) -> some View {
        AdMobBannerSlotView(
            adUnitID: viewModel.bannerAdUnitID,
            displayScale: metrics.bannerScale
        )
    }

    private func bottomBanner(metrics: HomeLayoutMetrics) -> some View {
        AdMobBannerSlotView(
            adUnitID: viewModel.bannerAdUnitID,
            displayScale: metrics.bannerScale
        )
        .padding(.top, metrics.footerAdSeparationHeight)
    }

    private func sourceControls(metrics: HomeLayoutMetrics) -> some View {
        SourceActionBar(
            canSelectSource: viewModel.state.canSelectSource,
            onFiles: openFilesImportBrowser,
            onFolder: openFolderImportBrowser,
            onPhotos: presentPhotosPicker,
            controlHeight: metrics.controlHeight,
            wide: metrics.usesWorkspace,
            inline: metrics.usesInlineSources
        )
    }

    // Nothing is queued yet, so there is nothing to title or clear: the empty state below speaks
    // for the screen instead of "0 videos" beside a Clear All that does nothing.
    @ViewBuilder
    private func queueHeading(metrics: HomeLayoutMetrics) -> some View {
        let count = viewModel.fileCardSnapshots.count
        if count > 0 {
            queueHeadingRow(count: count, metrics: metrics)
        }
    }

    private func queueHeadingRow(count: Int, metrics: HomeLayoutMetrics) -> some View {
        HStack {
            Text(count == 1 ? String(localized: "1 video") : String(localized: "\(count) videos"))
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .foregroundStyle(HomePalette.primaryText)
            Spacer()
            Button("Clear All", action: requestClearAll)
                .font(.subheadline)
                .foregroundStyle(HomePalette.mutedText)
                .disabled(!viewModel.state.canReset)
                .accessibilityIdentifier("queue.clearAll")
                .frame(minWidth: 60, minHeight: 44)
                .confirmationDialog(
                    "Delete videos that are not saved yet?",
                    isPresented: $isConfirmingClearAll,
                    titleVisibility: .visible
                ) {
                    Button("Delete and Clear All", role: .destructive, action: resetHome)
                        .accessibilityIdentifier("queue.clearAll.confirm")
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Converted videos that are not saved will be deleted. Stars used for them are not returned.")
                }
        }
        .padding(.top, 4 * metrics.contentScale)
    }

    private func outputSummary(metrics: HomeLayoutMetrics) -> some View {
        OutputSummaryView(
            videoCodecText: viewModel.selectedVideoCodecText,
            audioCodecText: viewModel.selectedAudioCodecText,
            contentScale: metrics.contentScale
        )
    }

    private func loadedFilesPanel(metrics: HomeLayoutMetrics) -> some View {
        // Rebuilt from the batch on every access, so read it once per render.
        let files = viewModel.fileCardSnapshots
        let inspector = metrics.inspectorWidth
        let width = metrics.workspaceWidth - (inspector.map { $0 + 33 } ?? 0)
        let emptyHeight = min(metrics.canvasHeight * 0.29, 320)
        return LoadedFilesPanelView(
            files: files,
            contentScale: metrics.contentScale,
            availableWidth: metrics.usesWorkspace ? width : nil,
            panelHeight: files.isEmpty
                ? (metrics.usesWorkspace ? emptyHeight : min(metrics.filePanelHeight, 180 * metrics.contentScale))
                : metrics.filePanelHeight,
            onSelect: { viewModel.selectFileCard(id: $0) },
            onPlay: { viewModel.openPreviewForFileCard(id: $0) },
            onToggleSelection: { viewModel.tapQueueFileCheckbox(id: $0) },
            onTrim: { viewModel.openTrimEditor(forFileCard: $0) },
            onDelete: { viewModel.deleteQueueFile(id: $0) },
            onMove: { draggedID, targetID in
                viewModel.moveQueueFiles(draggedID: draggedID, before: targetID)
            },
            onMoveEnded: { viewModel.finishQueueMove() }
        )
    }

    private func encodingControls(
        metrics: HomeLayoutMetrics,
        reservesFailureLogArea: Bool,
        showsPlaybackActions: Bool
    ) -> some View {
        EncodingProgressView(
            state: viewModel.state,
            displayDetail: viewModel.progressDetailText,
            canStartEncoding: viewModel.canStartEncodingNow,
            startActionTitle: viewModel.convertActionTitle,
            showsSaveAction: viewModel.showsSaveAction,
            saveActionTitle: viewModel.saveActionTitle,
            showsWorkAction: showsPlaybackActions && !viewModel.showsWatchAdToSaveAction,
            watchAdButtonTitle: viewModel.watchAdButtonTitle,
            showsWatchAdAction: showsPlaybackActions && viewModel.showsWatchAdToSaveAction,
            canWatchAd: viewModel.canWatchAdForStar,
            controlHeight: metrics.controlHeight,
            contentScale: metrics.contentScale,
            reservesFailureLogArea: reservesFailureLogArea,
            onStart: startPreparedEncoding,
            onSave: { viewModel.saveCurrentPendingOutput() },
            onWatchAd: { viewModel.watchAdForStar() },
            onCancel: { viewModel.cancel() }
        )
    }

    private func handleExternalVideoOpen(url: URL, source: String) {
        ExternalVideoOpenInbox.enqueue(url, postsNotification: false)
        drainPendingExternalVideoOpens(source: source)
    }

    private func drainPendingExternalVideoOpens(source: String) {
        // Keep the user's current selection through both UIKit callback orders.
        documentPickerHandoff.protectSelection(otherPickerActive: activeSystemDocumentPicker != nil ||
            creatorRequest != nil || isPhotoLibraryBrowserPresented || isPhotosPickerPresented)
        guard creatorRequest == nil else { return }
        let pending = ExternalVideoOpenInbox.drainPendingURLs(whenReady: viewModel.canAcceptExternalVideo)
        guard !pending.isEmpty else { return }
        // Delegate and scene may deliver the same file. Start the duplicate window
        // only when the player or queue can actually accept the file.
        let now = ProcessInfo.processInfo.systemUptime
        recentExternalOpens = recentExternalOpens.filter { now - $0.value < 1 }
        let urls = pending.filter { recentExternalOpens[$0.standardizedFileURL] == nil }
        if urls.count != pending.count {
            AppLogger.info("Duplicate external video URL ignored", category: .fileImport)
        }
        guard let url = urls.first else { return }
        for accepted in urls { recentExternalOpens[accepted.standardizedFileURL] = now }
        AppLogger.info(
            "External video URL opened",
            category: .fileImport,
            metadata: ["count": "\(urls.count)", "source": source]
        )
        if let project = urls.first(where: CreatorProject.accepts) {
            if activeMenuSheet == .starPromotion { activeMenuSheet = nil }
            creatorRequest = CreatorRequest(source: project, mixedSelection: urls.count > 1)
            return
        }
        clearMiniPlayerForNewSource(reason: "externalVideoOpen")
        AdMobBootstrapper.suppressAppOpenAdsForExternalPlayback()
        // A video handed over by another app is opened to be watched, so the player opens.
        if activeMenuSheet == .starPromotion {
            activeMenuSheet = nil
        }
        if urls.count == 1 && !url.standardizedFileURL.path.hasPrefix(EncodeFilesIntent.directory.standardizedFileURL.path + "/") {
            viewModel.openExternalPlayerFile(url: url, presentsPlayer: true)
        } else {
            viewModel.startFilesFlow(urls: urls)
        }
    }

    private func clearMiniPlayerForNewSource(reason: String) {
        guard let miniPlayerPreview = viewModel.miniPlayerPreview else {
            return
        }
        AppLogger.info(
            "Queue mini player cleared for new source",
            category: .ui,
            metadata: [
                "name": miniPlayerPreview.displayName,
                "reason": reason
            ]
        )
        viewModel.dismissMiniPreview()
    }

    private func handleImportBrowserDismiss() {
        if didCompleteImportBrowserSelection {
            didCompleteImportBrowserSelection = false
            return
        }
        viewModel.dismissImportBrowser()
    }

    private func openFilesImportBrowser() {
        cancelPendingPhotoImport()
        AppLogger.info("File button tapped", category: .ui)
        beginDocumentPickerAdSuppressionIfNeeded(reason: "filePicker")
        documentPickerHandoff.begin(.files)
        activeSystemDocumentPicker = .files
    }

    private func openFolderImportBrowser() {
        cancelPendingPhotoImport()
        AppLogger.info("Folder button tapped", category: .ui)
        beginDocumentPickerAdSuppressionIfNeeded(reason: "folderPicker")
        documentPickerHandoff.begin(.folder)
        activeSystemDocumentPicker = .folder
    }

    private func presentPhotosPicker() {
        AppLogger.info("Album button tapped", category: .ui)
        cancelPendingPhotoImport()
        beginPhotosPickerAdSuppressionIfNeeded()
        isPhotoLibraryBrowserPresented = true
    }

    private func completePhotoLibraryBrowserDismissal() {
        endPhotosPickerAdSuppressionIfNeeded()
        if let selection = pendingPhotoLibrarySelection {
            pendingPhotoLibrarySelection = nil
            viewModel.startPhotoLibraryFlow(selection)
        } else if choosesSinglePhotoVideo {
            choosesSinglePhotoVideo = false
            beginPhotosPickerAdSuppressionIfNeeded()
            isPhotosPickerPresented = true
        }
    }

    private func cancelPendingPhotoImport() {
        photoImportTask?.cancel()
        photoImportTask = nil
        selectedPhotoItem = nil
        endPhotosPickerAdSuppressionIfNeeded()
    }

    /// The Star badge opens the same promotion as launch; the free ad is a button inside it.
    private func openStarPromotionFromBadge() {
        AppLogger.info("Star badge tapped", category: .ui)
        activeMenuSheet = .starPromotion
    }

    /// The rewarded ad can't present over a sheet, so the sheet closes first and the ad starts
    /// from the sheet's `onDismiss`, once the dismissal has really finished.
    private func watchAdFromStarPromotion() {
        AppLogger.info("Watch ad tapped in Star promotion", category: .ui)
        startsStarAdAfterMenuSheetDismiss = true
        activeMenuSheet = nil
    }

    private func startStarAdAfterPromotionClosedIfRequested() {
        guard startsStarAdAfterMenuSheetDismiss else { return }
        startsStarAdAfterMenuSheetDismiss = false
        viewModel.watchAdForStar()
    }

    /// Once a day at launch, like other paid apps. Skipped while a file handed over at launch
    /// is open, while anything is busy, for Unlimited owners and under XCTest.
    private func showLaunchStarPromotionIfDue() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              activeMenuSheet == nil,
              recentExternalOpens.isEmpty,
              viewModel.activePreview == nil,
              !viewModel.state.isBusy else { return }
        let schedule = StarPromotionSchedule()
        guard schedule.shouldShow(
            isUnlimited: LifetimeUnlock.isActive,
            hasStore: viewModel.purchaseService != nil
        ) else { return }
        schedule.markShown()
        activeMenuSheet = .starPromotion
    }

    /// Clear All also removes finished videos that are not saved, so it asks before it does.
    private func requestClearAll() {
        if HomeClearAllPolicy.needsConfirmation(unsavedOutputCount: viewModel.unsavedOutputCount) {
            isConfirmingClearAll = true
        } else {
            resetHome()
        }
    }

    private func resetHome() {
        AppLogger.info("Reset button tapped", category: .ui)
        viewModel.reset()
    }

    private func startPreparedEncoding() {
        guard viewModel.prepareFolderOutputDirectoryForStart() else {
            beginDocumentPickerAdSuppressionIfNeeded(reason: "outputFolderPicker")
            documentPickerHandoff.begin(.outputFolder)
        activeSystemDocumentPicker = .outputFolder
            return
        }
        // A Photos video that is still loading belongs to the screen this conversion replaces.
        photoImportTask?.cancel()
        selectedPhotoItem = nil
        viewModel.startPreparedEncoding()
    }

    private func receiveSystemDocumentPickerResult(_ result: Result<[URL], Error>, requestID: UUID?) {
        let completed = documentPickerHandoff.receive(result, requestID: requestID)
        activeSystemDocumentPicker = nil
        if let (mode, result) = completed { handleSystemDocumentPickerResult(mode: mode, result: result) }
    }

    private func completeSystemDocumentPickerDismissal() {
        if let (mode, result) = documentPickerHandoff.didDismiss() {
            handleSystemDocumentPickerResult(mode: mode, result: result)
        } else {
            endDocumentPickerAdSuppressionIfNeeded(reason: "dismissed")
        }
    }

    private func handleSystemDocumentPickerResult(
        mode: HomeSystemDocumentPickerMode,
        result: Result<[URL], Error>
    ) {
        endDocumentPickerAdSuppressionIfNeeded(reason: mode.rawValue)
        switch mode {
        case .files:
            handleFilePickerResult(result)
        case .folder:
            handleFolderPickerResult(result)
        case .outputFolder:
            handleOutputFolderPickerResult(result)
        }
    }

    private func handleFilePickerResult(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            if let file = urls.first(where: CreatorProject.isFile) {
                creatorRequest = CreatorRequest(source: file, mixedSelection: urls.count > 1)
                return
            }
            let selectedURLs = urls
            guard !selectedURLs.isEmpty else {
                return
            }
            AppLogger.info(
                "File picker selection completed",
                category: .fileImport,
                metadata: [
                    "count": "\(selectedURLs.count)",
                    "names": selectedURLs.map(\.lastPathComponent).joined(separator: "|")
                ]
            )
            if selectedURLs.count == 1, let file = selectedURLs.first {
                viewModel.openExternalPlayerFile(url: file)
            } else {
                viewModel.startFilesFlow(urls: selectedURLs)
            }
        case .failure(let error):
            AppLogger.warning(
                "File picker selection failed",
                category: .fileImport,
                metadata: ["error": error.localizedDescription]
            )
        }
    }

    private func handleFolderPickerResult(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let folderURL = urls.first else {
                return
            }
            AppLogger.info(
                "Folder picker selection completed",
                category: .folderImport,
                metadata: ["name": folderURL.lastPathComponent]
            )
            let scoped = folderURL.startAccessingSecurityScopedResource()
            defer { if scoped { folderURL.stopAccessingSecurityScopedResource() } }
            let child = folderURL.appendingPathComponent(CreatorProject.folderName, isDirectory: true)
            if folderURL.lastPathComponent == CreatorProject.folderName ||
                (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                creatorRequest = CreatorRequest(source: folderURL)
                return
            }
            viewModel.handleFolderPickerSelection(urls: [folderURL])
        case .failure(let error):
            AppLogger.warning(
                "Folder picker selection failed",
                category: .folderImport,
                metadata: ["error": error.localizedDescription]
            )
        }
    }

    private func handleOutputFolderPickerResult(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let folderURL = urls.first else {
                return
            }
            AppLogger.info(
                "Output folder picker selection completed",
                category: .saving,
                metadata: ["name": folderURL.lastPathComponent]
            )
            guard viewModel.selectFolderOutputDirectory(folderURL) else {
                return
            }
            viewModel.startPreparedEncoding()
        case .failure(let error):
            AppLogger.warning(
                "Output folder picker selection failed",
                category: .saving,
                metadata: ["error": error.localizedDescription]
            )
        }
    }

    private func handleSelectedPhotoItemChange(_ newItem: PhotosPickerItem?) {
        photoImportTask?.cancel()
        guard let newItem else { return }
        photoImportTask = Task { await importSelectedPhotoItem(newItem) }
    }

    private func importSelectedPhotoItem(_ item: PhotosPickerItem) async {
        do {
            let importedVideo = try await item.loadTransferable(type: ImportedPhotoVideo.self)
            if Task.isCancelled {
                if let importedVideo { try? FileManager.default.removeItem(at: importedVideo.url) }
                return
            }
            guard let importedVideo else {
                failPhotosImport(message: String(localized: "The selected Photos video could not be imported."))
                return
            }
            completePhotosImport(importedVideo)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            failPhotosImport(error: error)
        }
    }

    @MainActor
    private func completePhotosImport(_ importedVideo: ImportedPhotoVideo) {
        endPhotosPickerAdSuppressionIfNeeded()
        AppLogger.info(
            "Photos video imported",
            category: .photosImport,
            metadata: ["name": importedVideo.displayName]
        )
        viewModel.startPhotosFlow(
            url: importedVideo.url,
            displayName: importedVideo.displayName
        )
        selectedPhotoItem = nil
    }

    @MainActor
    private func failPhotosImport(message: String) {
        endPhotosPickerAdSuppressionIfNeeded()
        AppLogger.error(
            "Photos picker import failed",
            category: .photosImport,
            metadata: ["error": message]
        )
        if viewModel.state.canSelectSource {
            viewModel.fail(message: message)
        }
        selectedPhotoItem = nil
    }

    @MainActor
    private func failPhotosImport(error: Error) {
        endPhotosPickerAdSuppressionIfNeeded()
        AppLogger.error(
            "Photos picker import failed",
            category: .photosImport,
            metadata: ["error": error.localizedDescription]
        )
        // A failed import must not stop a conversion that is already running.
        if viewModel.state.canSelectSource {
            viewModel.fail(
                error: error,
                summary: String(localized: "The selected Photos video could not be imported."),
                recovery: String(localized: "Choose the video again from Photos, then try importing it one more time.")
            )
        }
        selectedPhotoItem = nil
    }

    private func beginDocumentPickerAdSuppressionIfNeeded(reason: String) {
        guard !isDocumentPickerAdSuppressed else {
            return
        }
        isDocumentPickerAdSuppressed = true
        AdMobBootstrapper.beginFullScreenAdSuppression(reason: reason)
    }

    private func endDocumentPickerAdSuppressionIfNeeded(reason: String) {
        guard isDocumentPickerAdSuppressed else {
            return
        }
        isDocumentPickerAdSuppressed = false
        AdMobBootstrapper.endFullScreenAdSuppression(reason: reason)
    }

    private func beginPhotosPickerAdSuppressionIfNeeded() {
        guard !isPhotosPickerAdSuppressed else {
            return
        }
        isPhotosPickerAdSuppressed = true
        AdMobBootstrapper.beginFullScreenAdSuppression(reason: "photosPicker")
    }

    private func endPhotosPickerAdSuppressionIfNeeded() {
        guard isPhotosPickerAdSuppressed else {
            return
        }
        isPhotosPickerAdSuppressed = false
        AdMobBootstrapper.endFullScreenAdSuppression(reason: "photosPicker")
    }

    private func importFromBrowser(mode: HomeImportBrowserMode) {
        AppLogger.info(
            "Import browser import tapped",
            category: .ui,
            metadata: ["mode": mode.rawValue]
        )
        didCompleteImportBrowserSelection = true
        viewModel.importFromImportBrowser()
        activeImportBrowser = nil
    }

    private func closeImportBrowser(mode: HomeImportBrowserMode) {
        AppLogger.info(
            "Import browser closed",
            category: .ui,
            metadata: ["mode": mode.rawValue]
        )
        viewModel.dismissImportBrowser()
        activeImportBrowser = nil
    }

    #if DEBUG
    private func openDebugPreviewFileIfRequested() {
        guard !didOpenDebugPreviewFile,
              let previewFilePath = ProcessInfo.processInfo.environment["TAPTION_PREVIEW_FILE"],
              !previewFilePath.isEmpty else {
            return
        }

        didOpenDebugPreviewFile = true
        let previewURL = URL(fileURLWithPath: previewFilePath)
        AppLogger.info(
            "Debug preview file opened",
            category: .fileImport,
            metadata: ["name": previewURL.lastPathComponent]
        )
        AdMobBootstrapper.suppressAppOpenAdsForExternalPlayback()
        if debugAutoStartEncodingRequested {
            viewModel.applyDebugEncodingOptimizationProfileIfRequested()
            viewModel.openDebugFileAndStartEncoding(url: previewURL)
        } else if debugAutoStartPictureInPictureRequested {
            viewModel.openDebugFileAndAutoOpenPreview(url: previewURL)
        } else {
            viewModel.openExternalPlayerFile(url: previewURL)
        }
    }

    private func openDebugPreviewSampleIfRequested() {
        guard !didOpenDebugPreviewSample,
              let sampleName = ProcessInfo.processInfo.environment["TAPTION_PREVIEW_SAMPLE_NAME"],
              !sampleName.isEmpty else {
            return
        }

        didOpenDebugPreviewSample = true
        do {
            let sampleFolderURL = try TaptionTestVideoSeeder.documentsSampleFolderURL()
            let previewURL = sampleFolderURL.appendingPathComponent(sampleName)
            AppLogger.info(
                "Debug preview sample opened",
                category: .fileImport,
                metadata: [
                    "name": previewURL.lastPathComponent,
                    "path": previewURL.path,
                    "probeID": debugProbeID ?? "none"
                ]
            )
            AdMobBootstrapper.suppressAppOpenAdsForExternalPlayback()
            if debugAutoStartEncodingRequested {
                viewModel.applyDebugEncodingOptimizationProfileIfRequested()
                viewModel.openDebugFileAndStartEncoding(url: previewURL)
            } else if debugAutoStartPictureInPictureRequested {
                viewModel.openDebugFileAndAutoOpenPreview(url: previewURL)
            } else {
                viewModel.openExternalPlayerFile(url: previewURL)
            }
        } catch {
            AppLogger.error(
                "Debug preview sample failed",
                category: .fileImport,
                metadata: [
                    "name": sampleName,
                    "error": error.localizedDescription
                ]
            )
        }
    }

    private func openDebugSampleLibraryIfRequested() {
        guard !didOpenDebugSampleLibrary,
              debugSampleLibraryRequested else {
            return
        }

        didOpenDebugSampleLibrary = true
        AppLogger.info("Debug sample library opened", category: .folderImport)
        viewModel.openSampleLibrary()
    }

    private func seedDebugQueueIfRequested() {
        guard !didSeedDebugQueue else {
            return
        }
        let sampleFolderURL = try? TaptionTestVideoSeeder.documentsSampleFolderURL()
        guard let request = DebugQueueSeedLaunchOption.parse(
            arguments: ProcessInfo.processInfo.arguments,
            sampleFolderURL: sampleFolderURL
        ) else {
            return
        }

        didSeedDebugQueue = true
        AdMobBootstrapper.suppressAppOpenAdsForExternalPlayback()
        switch request {
        case .sampleLibrary:
            AppLogger.info("Debug queue seed opened sample library", category: .folderImport)
            viewModel.openSampleLibrary()
        case .urls(let urls):
            AppLogger.info(
                "Debug queue seed loaded fixture clips",
                category: .fileImport,
                metadata: ["count": "\(urls.count)"]
            )
            if urls.count == 1, let onlyURL = urls.first {
                var isDirectory: ObjCBool = false
                if FileManager.default.fileExists(atPath: onlyURL.path, isDirectory: &isDirectory),
                   isDirectory.boolValue {
                    viewModel.startFolderFlow(url: onlyURL)
                } else {
                    viewModel.startFilesFlow(url: onlyURL)
                }
            } else {
                viewModel.startFilesFlow(urls: urls)
            }
        }
    }

    private var debugSampleLibraryRequested: Bool {
        ProcessInfo.processInfo.environment["TAPTION_OPEN_SAMPLE_LIBRARY"] == "1"
            || ProcessInfo.processInfo.arguments.contains("--taption-open-sample-library")
    }

    private var debugAutoStartEncodingRequested: Bool {
        ProcessInfo.processInfo.environment["TAPTION_AUTO_START_ENCODING"] == "1"
            || ProcessInfo.processInfo.arguments.contains("--taption-auto-start-encoding")
    }

    private var debugAutoStartPictureInPictureRequested: Bool {
        ProcessInfo.processInfo.environment["TAPTION_AUTO_START_PIP"] == "1"
            || ProcessInfo.processInfo.arguments.contains("--taption-auto-start-pip")
    }

    private var debugProbeID: String? {
        ProcessInfo.processInfo.environment["TAPTION_PIP_PROBE_ID"]
            ?? ProcessInfo.processInfo.environment["TAPTION_CODEC_PROBE_ID"]
    }
    #endif

    private func miniPlayerOverlay(
        preview: QueueVideoPreview,
        containerSize: CGSize,
        safeAreaInsets: EdgeInsets
    ) -> some View {
        let width = min(containerSize.width - 24, containerSize.width < 500 ? 238 : 300)
        let bottomPadding = max(82, safeAreaInsets.bottom + 82)

        return VStack {
            Spacer(minLength: 0)
            HStack {
                Spacer(minLength: 0)
                QueueMiniPlayerView(
                    preview: preview,
                    onClose: {
                        viewModel.dismissMiniPreview()
                    },
                    onExpand: { snapshot in
                        viewModel.restorePreview(preview, snapshot: snapshot)
                    }
                )
                .frame(width: max(210, width))
                .padding(.trailing, max(12, safeAreaInsets.trailing + 12))
                .padding(.bottom, bottomPadding)
            }
        }
    }

    private func header(metrics: HomeLayoutMetrics) -> some View {
        HStack(spacing: 10 * metrics.contentScale) {
            Menu {
                Button {
                    activeMenuSheet = .store
                } label: {
                    Label("Store", systemImage: "bag")
                }
                .accessibilityIdentifier("menu.store")

                Button {
                    activeMenuSheet = .folderAccess
                } label: {
                    Label("Folder Access", systemImage: "folder.badge.plus")
                }
                .accessibilityIdentifier("menu.folderAccess")

                Button {
                    activeMenuSheet = .batterySettings
                } label: {
                    Label("Battery Settings", systemImage: "battery.100percent")
                }

                Button {
                    showAgentSettings = true
                } label: {
                    Label("BOKKI BYOA · AI 연결", systemImage: "sparkles")
                }
                .accessibilityIdentifier("menu.byoa")

                Button {
                    activeMenuSheet = .openSourceLicenses
                } label: {
                    Label("Open Source Licenses", systemImage: "doc.text")
                }
                .accessibilityIdentifier("menu.openSourceLicenses")

                Button {
                    activeMenuSheet = .help
                } label: {
                    Label("Help", systemImage: "questionmark.circle")
                }
                .accessibilityIdentifier("menu.help")
            } label: {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: metrics.headerIconSize, weight: .semibold))
                    .foregroundStyle(HomePalette.primaryText)
                    .frame(width: max(44, 34 * metrics.contentScale), height: max(44, 34 * metrics.contentScale))
            }
            .accessibilityLabel("Menu")

            Spacer(minLength: 8)
            if metrics.usesInlineSources {
                sourceControls(metrics: metrics)
                    .frame(maxWidth: 620)
                Spacer(minLength: 8)
            }
            starBadge(metrics: metrics)
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private func starBadge(metrics: HomeLayoutMetrics) -> some View {
        starBalanceButton(metrics: metrics)
    }

    private func starBalanceButton(metrics: HomeLayoutMetrics) -> some View {
        Button {
            openStarPromotionFromBadge()
        } label: {
            HStack(spacing: 6 * metrics.contentScale) {
                Image(systemName: "star.fill")
                    .font(.system(size: max(13, metrics.headerIconSize - 3), weight: .semibold))
                    .foregroundStyle(HomePalette.accent)

                if isProUnlocked {
                    Image(systemName: "infinity")
                        .font(.system(size: max(15, metrics.headerIconSize - 1), weight: .bold))
                        .foregroundStyle(HomePalette.accent)
                        .accessibilityIdentifier("home.starBadge.unlimited")
                } else {
                    Text(viewModel.starBalanceDisplayText)
                        .font(Font.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(HomePalette.primaryText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isProUnlocked ? String(localized: "Unlimited Stars") : String(localized: "Get Stars. Balance \(viewModel.starBalanceDisplayText)"))
        .accessibilityIdentifier("home.starBadge")
    }

    private func outputDisclosure(metrics: HomeLayoutMetrics) -> some View {
        let summary = "\(viewModel.selectedOutput.resolutionPreset.menuTitle) · \(viewModel.outputSizeDisplayText) · \(viewModel.selectedOutput.container.rawValue.uppercased())"
        return Button {
            isOutputSettingsPresented = true
        } label: {
            HStack(spacing: 14 * metrics.contentScale) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Output")
                        .font(metrics.usesWorkspace ? .headline : .subheadline)
                        .foregroundStyle(HomePalette.mutedText)
                    Text(summary)
                        .font(.body.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .foregroundStyle(HomePalette.mutedText)
            }
            .foregroundStyle(HomePalette.primaryText)
            .padding(.vertical, 10 * metrics.contentScale)
            .padding(.horizontal, 6 * metrics.contentScale)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!viewModel.canChangeOutputSelection)
        .accessibilityLabel("Output Settings")
        .accessibilityValue(Text(summary))
        .accessibilityIdentifier("output.settings")
    }

    /// Covers the screen while the cuts are copied out, so nothing is started or edited meanwhile.
    private func cutPreparationOverlay(_ preparation: CutPreparationProgress) -> some View {
        ZStack {
            Color.black.opacity(0.45).ignoresSafeArea()
            VStack(spacing: 12) {
                ProgressView()
                Text("Cutting \(min(preparation.done + 1, preparation.total)) of \(preparation.total)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(TaptionTheme.primaryText)
                Button("Cancel") { viewModel.cancelCutPreparation() }
                    .font(.subheadline)
                    .accessibilityIdentifier("button.cancelCutPreparation")
            }
            .padding(24)
            .background(TaptionTheme.elevatedSurface, in: RoundedRectangle(cornerRadius: TaptionRadius.large, style: .continuous))
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("cutPreparation")
    }

    private var outputSettingsSheet: some View {
        NavigationStack {
            GeometryReader { geometry in
                let metrics = HomeLayoutMetrics(size: geometry.size)
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        Text("Resolution & Size")
                            .font(.headline)
                        outputSelector(metrics: metrics)
                        if viewModel.showsScaleModeControl {
                            scaleModeSelector(metrics: metrics)
                        }
                        Text("Format & Audio")
                            .font(.headline)
                        HStack(spacing: 10) {
                            outputMenu(
                                title: String(localized: "Format"), value: viewModel.selectedOutput.container.rawValue.uppercased(),
                                systemImage: "film", isEnabled: viewModel.canChangeOutputSelection,
                                metrics: metrics
                            ) {
                                ForEach(viewModel.outputContainerOptions, id: \.self) { container in
                                    Button(container.rawValue.uppercased()) { viewModel.selectOutputContainer(container) }
                                }
                            }
                            outputMenu(
                                title: String(localized: "Audio"), value: viewModel.selectedOutput.audioCodec.displayName,
                                systemImage: "waveform", isEnabled: viewModel.canChangeOutputSelection,
                                metrics: metrics
                            ) {
                                ForEach(viewModel.outputAudioCodecOptions, id: \.self) { codec in
                                    Button(codec.displayName) { viewModel.selectOutputAudioCodec(codec) }
                                }
                            }
                        }
                        if let frameSize = viewModel.selectedOutputFrameSizeText {
                            Text(frameSize).font(.subheadline.monospacedDigit())
                        }
                        outputSummary(metrics: metrics)
                        EncoderRequestPanel(model: viewModel)
                        Text("Target size is an estimate. The final file size depends on the video and selected settings.")
                            .font(.footnote)
                            .foregroundStyle(HomePalette.mutedText)
                    }
                    .padding(24)
                    .frame(maxWidth: 640)
                    .frame(maxWidth: .infinity)
                }
                .background(HomePalette.appBackground)
            }
            .foregroundStyle(HomePalette.primaryText)
            .toolbar(.hidden, for: .navigationBar)
            .safeAreaInset(edge: .top, spacing: 0) {
                HStack(spacing: 12) {
                    Text("Output Settings")
                        .font(.headline)
                        .foregroundStyle(HomePalette.primaryText)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    Button("Done") { isOutputSettingsPresented = false }
                        .font(.body.weight(.semibold))
                        .foregroundStyle(HomePalette.accent)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .padding(.horizontal, 24)
                .padding(.top, 12)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
                .background(HomePalette.appBackground)
            }
        }
        .environment(\.colorScheme, systemScheme)
        .preferredColorScheme(systemScheme)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func outputSelector(metrics: HomeLayoutMetrics) -> some View {
        HStack(spacing: 8 * metrics.contentScale) {
            outputMenu(
                title: String(localized: "Resolution"),
                value: viewModel.selectedOutput.resolutionPreset.menuTitle,
                secondaryValue: viewModel.selectedResolutionAspectRatioText,
                systemImage: "rectangle.compress.vertical",
                isEnabled: viewModel.canChangeOutputSelection,
                metrics: metrics
            ) {
                ForEach(TaptionOutputResolutionPreset.standard, id: \.self) { preset in
                    let enabled = viewModel.resolutionPresetIsAvailable(preset)
                    Button { viewModel.selectOutputResolution(preset) } label: {
                        menuItemLabel(title: viewModel.outputResolutionMenuTitle(preset),
                                      isSelected: preset == viewModel.selectedOutput.resolutionPreset,
                                      isEnabled: enabled)
                    }
                    .disabled(!enabled)
                }
                Section("Quick Settings") {
                    deviceResolutionMenu("iPhone", presets: TaptionOutputResolutionPreset.phones)
                    deviceResolutionMenu("iPad", presets: TaptionOutputResolutionPreset.pads)
                }
            }

            outputSizeControl(metrics: metrics)
        }
        .frame(maxWidth: .infinity)
    }

    private func deviceResolutionMenu(_ title: String, presets: [TaptionOutputResolutionPreset]) -> some View {
        Menu(title) {
            ForEach(presets, id: \.self) { preset in
                let enabled = viewModel.resolutionPresetIsAvailable(preset)
                Button { viewModel.selectOutputResolution(preset) } label: {
                    menuItemLabel(title: preset.quickTitle,
                                  isSelected: preset == viewModel.selectedOutput.resolutionPreset,
                                  isEnabled: enabled)
                }
                .disabled(!enabled)
            }
        }
    }

    /// Shown only when the chosen frame has a different shape than the source: fit, fill (crop) or stretch.
    private func scaleModeSelector(metrics: HomeLayoutMetrics) -> some View {
        VStack(alignment: .leading, spacing: 8 * metrics.contentScale) {
            HStack(spacing: 8 * metrics.contentScale) {
                ForEach(TaptionVideoScaleMode.allCases, id: \.self) { mode in
                    let isSelected = viewModel.selectedScaleMode == mode
                    Button {
                        viewModel.selectScaleMode(mode)
                    } label: {
                        Text(mode.menuTitle)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(
                                isSelected ? HomePalette.accentButtonText : HomePalette.primaryText
                            )
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(isSelected ? HomePalette.accent : HomePalette.elevatedSurface)
                            .clipShape(RoundedRectangle(cornerRadius: TaptionRadius.control, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(!viewModel.canChangeOutputSelection)
                    .accessibilityIdentifier("output.scaleMode.\(mode.rawValue)")
                }
            }

            Text(viewModel.selectedScaleModeDetail)
                .font(.caption)
                .foregroundStyle(HomePalette.mutedText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func outputSizeControl(metrics: HomeLayoutMetrics) -> some View {
        let range = viewModel.outputTargetSizeRangeMB
        return Button {
            isOutputSizePopoverPresented = true
        } label: {
            outputControlLabel(
                title: String(localized: "Size"),
                value: viewModel.outputSizeDisplayText,
                secondaryValue: viewModel.outputSizeSecondaryText,
                systemImage: "internaldrive",
                isEnabled: viewModel.canChangeOutputSizeSelection,
                secondaryValueColor: viewModel.outputSizeShowsWarning ? TaptionTheme.coral : nil,
                trailingStatusSystemImage: viewModel.outputSizeShowsWarning ? "exclamationmark.triangle.fill" : nil,
                trailingStatusColor: viewModel.outputSizeShowsWarning ? TaptionTheme.coral : nil,
                metrics: metrics
            )
        }
        .buttonStyle(.plain)
        .disabled(!viewModel.canChangeOutputSizeSelection)
        .popover(isPresented: $isOutputSizePopoverPresented) {
            VStack(alignment: .leading, spacing: 12 * metrics.contentScale) {
                Text("Size")
                    .font(.headline.weight(.semibold))

                HStack(spacing: 8 * metrics.contentScale) {
                    sizePresetButton(.auto)
                    sizePresetButton(.manual)
                }

                HStack(spacing: 8 * metrics.contentScale) {
                    sizePresetButton(.high)
                    sizePresetButton(.medium)
                    sizePresetButton(.low)
                }

                Text(outputSizeDraftText(fallback: viewModel.selectedOutputTargetSizeText))
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(HomePalette.primaryText)

                if let statusMessage = viewModel.outputSizeStatusMessage {
                    HStack(alignment: .top, spacing: 8 * metrics.contentScale) {
                        Image(systemName: viewModel.outputSizeShowsWarning ? "exclamationmark.triangle.fill" : "externaldrive")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(
                                viewModel.outputSizeShowsWarning
                                    ? TaptionTheme.coral
                                    : HomePalette.mutedText
                            )
                            .frame(width: 14 * metrics.contentScale, alignment: .top)

                        Text(statusMessage)
                            .font(.caption)
                            .foregroundStyle(
                                viewModel.outputSizeShowsWarning
                                    ? TaptionTheme.coral
                                    : HomePalette.mutedText
                            )
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Slider(
                    value: Binding(
                        get: { outputSizeDraftMB ?? viewModel.selectedOutputTargetSizeValueMB },
                        set: { newValue in
                            outputSizeDraftMB = min(max(newValue, range.lowerBound), range.upperBound)
                        }
                    ),
                    in: range,
                    step: 1,
                    onEditingChanged: { isEditing in
                        if isEditing {
                            outputSizeDraftMB = outputSizeDraftMB ?? viewModel.selectedOutputTargetSizeValueMB
                        } else {
                            commitOutputSizeDraft(range: range)
                        }
                    }
                )
                .tint(HomePalette.accent)
                .disabled(!viewModel.canUseManualOutputSize)

                HStack {
                    Text("\(Int(range.lowerBound.rounded())) MB")
                    Spacer()
                    Text("\(Int(range.upperBound.rounded())) MB")
                }
                .font(.caption2)
                .foregroundStyle(HomePalette.mutedText)
            }
            .foregroundStyle(HomePalette.primaryText)
            .padding(18)
            .frame(width: 280)
            .background(HomePalette.elevatedSurface)
            .presentationCompactAdaptation(.popover)
            .onAppear {
                outputSizeDraftMB = nil
            }
            .onDisappear {
                commitOutputSizeDraft(range: range)
            }
        }
    }

    private func sizePresetButton(_ preset: TaptionOutputSizePreset) -> some View {
        Button {
            outputSizeDraftMB = nil
            viewModel.selectOutputSize(preset)
        } label: {
            Text(preset.menuTitle)
                .font(.caption.weight(.semibold))
                .foregroundStyle(
                    viewModel.selectedOutput.sizePreset == preset
                        ? HomePalette.accentButtonText
                        : HomePalette.primaryText
                )
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .background(
                    viewModel.selectedOutput.sizePreset == preset
                        ? HomePalette.accent
                        : HomePalette.elevatedSurface
                )
                .clipShape(RoundedRectangle(cornerRadius: TaptionRadius.control, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(preset == .manual && !viewModel.canUseManualOutputSize)
    }

    private func outputSizeDraftText(fallback: String) -> String {
        guard let outputSizeDraftMB else {
            return fallback
        }
        return "\(Int(outputSizeDraftMB.rounded())) MB"
    }

    private func commitOutputSizeDraft(range: ClosedRange<Double>) {
        guard let outputSizeDraftMB else {
            return
        }
        let clamped = min(max(outputSizeDraftMB, range.lowerBound), range.upperBound)
        self.outputSizeDraftMB = nil
        viewModel.updateOutputTargetSizeMB(clamped)
    }

    private func outputMenu<Content: View>(
        title: String,
        value: String,
        secondaryValue: String? = nil,
        systemImage: String,
        isEnabled: Bool,
        metrics: HomeLayoutMetrics,
        @ViewBuilder content: () -> Content
    ) -> some View {
        Menu {
            content()
        } label: {
            outputControlLabel(
                title: title,
                value: value,
                secondaryValue: secondaryValue,
                systemImage: systemImage,
                isEnabled: isEnabled,
                metrics: metrics
            )
        }
        .disabled(!isEnabled)
    }

    private func outputControlLabel(
        title: String,
        value: String,
        secondaryValue: String?,
        systemImage: String,
        isEnabled: Bool,
        secondaryValueColor: Color? = nil,
        trailingStatusSystemImage: String? = nil,
        trailingStatusColor: Color? = nil,
        metrics: HomeLayoutMetrics
    ) -> some View {
        HStack(spacing: 7 * metrics.contentScale) {
            Image(systemName: systemImage)
                .font(.system(size: 14 * metrics.contentScale, weight: .semibold))
                .frame(width: 18 * metrics.contentScale)

            VStack(alignment: .leading, spacing: 2 * metrics.contentScale) {
                Text(title)
                    .font((metrics.contentScale < 0.9 ? Font.caption2 : Font.caption).weight(.semibold))
                    .foregroundStyle(HomePalette.mutedText)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                    .minimumScaleFactor(0.8)

                HStack(spacing: 4 * metrics.contentScale) {
                    Text(value)
                        .font((metrics.contentScale < 0.9 ? Font.caption : metrics.buttonFont).weight(.semibold))
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                        .minimumScaleFactor(0.72)

                    if let trailingStatusSystemImage {
                        Image(systemName: trailingStatusSystemImage)
                            .font(.system(size: 10 * metrics.contentScale, weight: .bold))
                            .foregroundStyle(trailingStatusColor ?? HomePalette.mutedText)
                    }

                    if let secondaryValue {
                        Text(secondaryValue)
                            .font(Font.caption2.weight(.semibold))
                            .foregroundStyle(secondaryValueColor ?? HomePalette.mutedText)
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                            .minimumScaleFactor(0.7)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(isEnabled ? HomePalette.primaryText : HomePalette.disabledText)
        .padding(.horizontal, 10 * metrics.contentScale)
        .frame(maxWidth: .infinity)
        .frame(minHeight: max(metrics.controlHeight, 52 * metrics.contentScale))
        .fixedSize(horizontal: false, vertical: true)
        .background(HomePalette.elevatedSurface)
        .overlay(
            RoundedRectangle(cornerRadius: TaptionRadius.card, style: .continuous)
                .stroke(isEnabled ? HomePalette.focusBorder : HomePalette.border, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: TaptionRadius.card, style: .continuous))
        .opacity(isEnabled ? 1 : 0.48)
    }

    private func menuItemLabel(
        title: String,
        isSelected: Bool,
        isEnabled: Bool
    ) -> some View {
        HStack(spacing: 8) {
            if isSelected {
                Image(systemName: "checkmark")
                    .font(.caption.weight(.semibold))
            }
            Text(title)
            Spacer(minLength: 0)
        }
        .foregroundStyle(isEnabled ? TaptionTheme.primaryText : TaptionTheme.disabledText)
    }
}

@MainActor
private extension View {
    func multiFileEncodingDialog(viewModel: HomeViewModel) -> some View {
        confirmationDialog(
            viewModel.multiFileEncodingPrompt?.title ?? "Encode Multiple Files",
            isPresented: Binding(
                get: { viewModel.multiFileEncodingPrompt != nil },
                set: { isPresented in
                    if !isPresented {
                        viewModel.dismissMultiFileEncodingPrompt()
                    }
                }
            ),
            titleVisibility: .visible,
            presenting: viewModel.multiFileEncodingPrompt
        ) { prompt in
            Button("Encode Separately") {
                viewModel.chooseSeparateEncodingForMultiFilePrompt(prompt: prompt)
            }
            Button("Merge into One") {
                viewModel.chooseMergeEncodingForMultiFilePrompt(prompt: prompt)
            }
            Button("Cancel", role: .cancel) {
                viewModel.dismissMultiFileEncodingPrompt()
            }
        } message: { prompt in
            Text(prompt.message)
        }
    }

    func starLimitedSelectionAlert(viewModel: HomeViewModel, onBuyStars: @escaping () -> Void) -> some View {
        alert(
            viewModel.starLimitedSelectionPrompt?.title ?? "Not Enough Stars",
            isPresented: Binding(
                get: { viewModel.starLimitedSelectionPrompt != nil },
                set: { isPresented in
                    if !isPresented {
                        viewModel.dismissStarLimitedSelectionPrompt()
                    }
                }
            ),
            presenting: viewModel.starLimitedSelectionPrompt
        ) { prompt in
            if prompt.offersAd {
                Button("Watch Ad (+1 Star)") {
                    viewModel.watchAdForStarLimitedSelection(prompt: prompt)
                }
            } else {
                Button("Buy Stars") {
                    viewModel.dismissStarLimitedSelectionPrompt()
                    onBuyStars()
                }
            }
            Button("Not Now", role: .cancel) {
                viewModel.dismissStarLimitedSelectionPrompt()
            }
        } message: { prompt in
            Text(prompt.message)
        }
    }

    func pendingSaveDestinationDialog(viewModel: HomeViewModel) -> some View {
        confirmationDialog(
            viewModel.pendingSaveDestinationPrompt?.title ?? "Save To",
            isPresented: Binding(
                get: { viewModel.pendingSaveDestinationPrompt != nil },
                set: { isPresented in
                    if !isPresented {
                        viewModel.dismissPendingSaveDestinationPrompt()
                    }
                }
            ),
            titleVisibility: .visible,
            presenting: viewModel.pendingSaveDestinationPrompt
        ) { prompt in
            Button("Album") {
                viewModel.chooseAlbumForPendingSave(prompt: prompt)
            }
            Button("Folder") {
                viewModel.chooseFolderForPendingSave(prompt: prompt)
            }
            Button("Cancel", role: .cancel) {
                viewModel.dismissPendingSaveDestinationPrompt()
            }
        } message: { prompt in
            Text(prompt.message)
        }
    }

    func savedFolderDialog(viewModel: HomeViewModel) -> some View {
        alert(
            viewModel.savedFolderPrompt?.title ?? "Open Saved Folder?",
            isPresented: Binding(
                get: { viewModel.savedFolderPrompt != nil },
                set: { isPresented in
                    if !isPresented {
                        viewModel.dismissSavedFolderPrompt()
                    }
                }
            ),
            presenting: viewModel.savedFolderPrompt
        ) { prompt in
            Button("Open Folder") {
                viewModel.openSavedFolder(prompt: prompt)
            }
            Button("Not Now", role: .cancel) {
                viewModel.dismissSavedFolderPrompt()
            }
        } message: { prompt in
            Text(prompt.message)
        }
    }

}

#Preview {
    HomeView()
}

private struct EncoderRequestPanel: View {
    @AppStorage(EncoderAgentPolicy.requests) private var allowsRequests = true
    @ObservedObject var model: HomeViewModel
    @ObservedObject private var inbox = EncoderRequestInbox.shared
    @State private var json = ""
    @State private var invalid = false

    var body: some View {
        if allowsRequests, let review = model.currentReview, model.folderBatch == nil, review.folderQueue == nil,
           model.canChangeOutputSelection {
            VStack(alignment: .leading, spacing: 10) {
                if let token = inbox.target {
                    Text(review.source.displayName).lineLimit(2)
                    if let draft = inbox.draft {
                        Text(draft.output.summary)
                        Text(draft.output.resolutionPreset.menuTitle)
                        Button("Apply settings for review") {
                            guard let current = model.currentReview, model.canChangeOutputSelection,
                                  model.folderBatch == nil, current.folderQueue == nil,
                                  let output = inbox.accept(draft, for: current.source, settings: model.selectedOutput)
                            else { invalid = true; return }
                            model.selectedOutput = output
                            model.refreshPreparedSourceAfterOutputChange()
                            json = ""
                        }
                    } else {
                        Button("Copy video ID (5 min)") {
                            UIPasteboard.general.setItems([["public.utf8-plain-text":token.uuidString]],
                                options: [.localOnly:true, .expirationDate:Date().addingTimeInterval(300)])
                        }
                        TextField("Request JSON", text:$json).textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled().textInputAutocapitalization(.never)
                        Button("Review BYOA encoding request") {
                            do { try inbox.receive(json); invalid = false } catch { invalid = true }
                        }
                    }
                    Button("Cancel", role:.cancel) { inbox.close(); json = ""; invalid = false }
                } else {
                    Button("Review a local AI encoding request") {
                        invalid = false
                        inbox.open(review.source, settings:model.selectedOutput)
                    }
                }
                if invalid { Text("Check the BYOA request and open a new video ID in Output Settings.").font(.footnote) }
            }
            .onChange(of: review.source) { _, _ in inbox.close() }
            .onChange(of: model.selectedOutput) { _, _ in inbox.close() }
            .onDisappear { inbox.close() }
        }
    }
}
