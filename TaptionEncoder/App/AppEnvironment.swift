import Foundation

struct AppEnvironment {
    var configuration: AppConfiguration
    var mediaInspector: MediaInspecting
    var encoderService: EncoderServicing
    var storageChecker: StorageChecking
    var sourceOpener: SourceOpening
    var outputResolver: OutputResolving
    var pendingSaveStore: PendingSaveStoring
    var adGate: AdGate
    var bannerAdProvider: BannerAdProviding
    var nativeAdProvider: NativeAdProviding
    var rewardedAdProvider: RewardedAdProviding
    var starWalletStore: StarWalletManaging
    var starEarningService: StarEarningServing
    var starChargeJournal: StarChargeJournaling
    var sessionEndAdProvider: SessionEndAdProviding
    var backgroundCoordinator: BackgroundEncodingCoordinating
    var liveActivityCoordinator: EncodingLiveActivityCoordinating
    var resourceMonitor: EncodingResourceMonitoring
    var projectDocumentStore: ProjectDocumentStoring
    var trimExporter: TaptionSourceTrimExporting = AVFoundationSourceTrimExporter()
    /// Nil in tests and previews: the store then shows itself as unavailable.
    var purchaseService: PurchaseServing?

    init(
        configuration: AppConfiguration,
        mediaInspector: MediaInspecting,
        encoderService: EncoderServicing,
        storageChecker: StorageChecking,
        sourceOpener: SourceOpening,
        outputResolver: OutputResolving,
        pendingSaveStore: PendingSaveStoring,
        adGate: AdGate,
        bannerAdProvider: BannerAdProviding,
        nativeAdProvider: NativeAdProviding,
        rewardedAdProvider: RewardedAdProviding,
        starWalletStore: StarWalletManaging,
        starEarningService: StarEarningServing,
        starChargeJournal: StarChargeJournaling = InMemoryStarChargeJournal(),
        sessionEndAdProvider: SessionEndAdProviding,
        backgroundCoordinator: BackgroundEncodingCoordinating,
        liveActivityCoordinator: EncodingLiveActivityCoordinating = NoopEncodingLiveActivityCoordinator(),
        resourceMonitor: EncodingResourceMonitoring = SystemEncodingResourceMonitor(),
        projectDocumentStore: ProjectDocumentStoring,
        purchaseService: PurchaseServing? = nil
    ) {
        self.configuration = configuration
        self.mediaInspector = mediaInspector
        self.encoderService = encoderService
        self.storageChecker = storageChecker
        self.sourceOpener = sourceOpener
        self.outputResolver = outputResolver
        self.pendingSaveStore = pendingSaveStore
        self.adGate = adGate
        self.bannerAdProvider = bannerAdProvider
        self.nativeAdProvider = nativeAdProvider
        self.rewardedAdProvider = rewardedAdProvider
        self.starWalletStore = starWalletStore
        self.starEarningService = starEarningService
        self.starChargeJournal = starChargeJournal
        self.sessionEndAdProvider = sessionEndAdProvider
        self.backgroundCoordinator = backgroundCoordinator
        self.liveActivityCoordinator = liveActivityCoordinator
        self.resourceMonitor = resourceMonitor
        self.projectDocumentStore = projectDocumentStore
        self.purchaseService = purchaseService
    }

    /// Built once. It is a default argument of `HomeView.init`, which runs on every parent body
    /// evaluation; rebuilding it created a new wallet actor, ad providers and purchase service each
    /// time (several wallet actors on one file can race).
    static let phase0: AppEnvironment = makePhase0()

    private static func makePhase0() -> AppEnvironment {
        let configuration = AppConfiguration()
        let pendingSaveStore = FilePendingSaveStore.shared
        let adMobConfiguration = AdMobRuntimeConfiguration.current()
        let adGate = AdMobRewardedSaveAdGate(configuration: adMobConfiguration)
        let rewardedAdProvider = AdMobRewardedAdProvider(configuration: adMobConfiguration)
        let starWalletStore = StarWalletStore()
        return AppEnvironment(
            configuration: configuration,
            mediaInspector: AVFoundationMediaInspector(),
            encoderService: AVFoundationHEVCEncoderService(),
            storageChecker: FileSystemStorageChecker(),
            sourceOpener: FakeSourceOpener(),
            outputResolver: DefaultOutputResolver(namingPolicy: TaptionOutputNamingPolicy(suffix: configuration.outputSuffix)),
            pendingSaveStore: pendingSaveStore,
            adGate: adGate,
            bannerAdProvider: AdMobBannerAdProvider(configuration: adMobConfiguration),
            nativeAdProvider: AdMobNativeAdProvider(configuration: adMobConfiguration),
            rewardedAdProvider: rewardedAdProvider,
            starWalletStore: starWalletStore,
            starEarningService: DefaultStarEarningService(
                walletStore: starWalletStore,
                rewardedAdProvider: rewardedAdProvider
            ),
            starChargeJournal: UserDefaultsStarChargeJournal(),
            sessionEndAdProvider: AdMobSessionEndAdProvider(configuration: adMobConfiguration),
            backgroundCoordinator: UIApplicationBackgroundEncodingCoordinator(),
            liveActivityCoordinator: ActivityKitEncodingLiveActivityCoordinator(),
            projectDocumentStore: FCPXMLProjectDocumentStore(),
            purchaseService: makePurchaseService(
                fulfillment: PurchaseFulfillment(
                    walletStore: starWalletStore,
                    unlockStore: LifetimeUnlock.store
                )
            )
        )
    }

    /// Debug builds launched with `--taption-fake-store` show the store with the real price list
    /// and no App Store connection, for screenshots and UI checks on the simulator.
    private static func makePurchaseService(fulfillment: PurchaseFulfillment) -> PurchaseServing {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--taption-fake-store") {
            return FakePurchaseService(fulfillment: fulfillment)
        }
        #endif
        return StoreKitPurchaseService(fulfillment: fulfillment)
    }

    var videoCoreServices: TaptionVideoCoreServices {
        TaptionVideoCoreServices(
            inspector: mediaInspector,
            encoder: encoderService,
            storageChecker: storageChecker,
            pendingSaveStore: pendingSaveStore,
            saveGateAuthorizer: adGate,
            backgroundCoordinator: backgroundCoordinator,
            projectStore: projectDocumentStore,
            trimExporter: trimExporter
        )
    }
}
