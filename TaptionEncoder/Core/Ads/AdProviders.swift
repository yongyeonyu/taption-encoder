import Foundation
import SwiftUI
#if canImport(GoogleMobileAds)
import GoogleMobileAds
import UIKit
#endif
#if canImport(UserMessagingPlatform)
import UserMessagingPlatform
#endif

enum AdLoadState: String, Equatable {
    case idle
    case loading
    case ready
    case unavailable
}

enum RewardedAdShowResult: String, Equatable {
    case earnedReward
    case closedWithoutReward
    case unavailable
}

enum SessionEndAdReason: String, Equatable {
    case startingEncoding
    case completedSave
    case cancelledEncoding
    case failedEncoding
}

protocol BannerAdProviding {
    var bannerAdUnitID: String { get }
    func currentBannerState() async -> AdLoadState
}

protocol NativeAdProviding {
    var nativeAdUnitID: String { get }
    func currentNativeState() async -> AdLoadState
}

protocol RewardedAdProviding {
    func currentRewardedState() async -> AdLoadState
    func preloadRewardedAd() async -> AdLoadState
    func retryRewardedAdNow() async -> AdLoadState
    func showRewardedAd() async -> RewardedAdShowResult
}

extension RewardedAdProviding {
    func preloadRewardedAd() async -> AdLoadState {
        await currentRewardedState()
    }

    func retryRewardedAdNow() async -> AdLoadState {
        await preloadRewardedAd()
    }
}

protocol SessionEndAdProviding {
    func preloadSessionEndAd() async
    /// Returns once no ad is left on screen: at once when none is shown, otherwise after it closes.
    func showSessionEndAd(reason: SessionEndAdReason) async
}

struct AdMobRuntimeConfiguration: Equatable, Sendable {
    static let infoDictionaryAppOpenAdUnitIDKey = "TaptionAppOpenAdUnitID"
    static let infoDictionaryHomeBannerAdUnitIDKey = "TaptionHomeBannerAdUnitID"
    static let infoDictionaryNativeAdUnitIDKey = "TaptionNativeAdUnitID"
    static let infoDictionaryRewardedSaveAdUnitIDKey = "TaptionRewardedSaveAdUnitID"
    static let infoDictionarySessionEndInterstitialAdUnitIDKey = "TaptionSessionEndInterstitialAdUnitID"
    static let googleDemoAdUnitPrefix = "ca-app-pub-3940256099942544/"

    private static let productionAppOpenAdUnitID = "ca-app-pub-9754025737691277/9568683076"
    private static let productionHomeBannerAdUnitID = "ca-app-pub-9754025737691277/6794641076"
    private static let productionNativeAdUnitID = ""
    private static let productionRewardedSaveAdUnitID = "ca-app-pub-9754025737691277/2855396062"
    private static let productionSessionEndInterstitialAdUnitID = "ca-app-pub-9754025737691277/6942519738"

    let appOpenAdUnitID: String
    let homeBannerAdUnitID: String
    let nativeAdUnitID: String
    let rewardedSaveAdUnitID: String
    let sessionEndInterstitialAdUnitID: String

    static func current(bundle: Bundle = .main) -> AdMobRuntimeConfiguration {
        #if DEBUG
        AdMobRuntimeConfiguration(
            appOpenAdUnitID: "ca-app-pub-3940256099942544/5575463023",
            homeBannerAdUnitID: "ca-app-pub-3940256099942544/2934735716",
            nativeAdUnitID: "ca-app-pub-3940256099942544/3986624511",
            rewardedSaveAdUnitID: "ca-app-pub-3940256099942544/1712485313",
            sessionEndInterstitialAdUnitID: "ca-app-pub-3940256099942544/4411468910"
        )
        #else
        productionConfiguration(
            appOpenAdUnitID: bundle.object(forInfoDictionaryKey: infoDictionaryAppOpenAdUnitIDKey) as? String,
            homeBannerAdUnitID: bundle.object(forInfoDictionaryKey: infoDictionaryHomeBannerAdUnitIDKey) as? String,
            nativeAdUnitID: bundle.object(forInfoDictionaryKey: infoDictionaryNativeAdUnitIDKey) as? String,
            rewardedSaveAdUnitID: bundle.object(forInfoDictionaryKey: infoDictionaryRewardedSaveAdUnitIDKey) as? String,
            sessionEndInterstitialAdUnitID: bundle.object(forInfoDictionaryKey: infoDictionarySessionEndInterstitialAdUnitIDKey) as? String
        )
        #endif
    }

    static func productionConfiguration(
        appOpenAdUnitID: String?,
        homeBannerAdUnitID: String?,
        nativeAdUnitID: String? = nil,
        rewardedSaveAdUnitID: String?,
        sessionEndInterstitialAdUnitID: String?
    ) -> AdMobRuntimeConfiguration {
        AdMobRuntimeConfiguration(
            appOpenAdUnitID: productionAdUnitID(
                appOpenAdUnitID,
                fallback: productionAppOpenAdUnitID
            ),
            homeBannerAdUnitID: productionAdUnitID(
                homeBannerAdUnitID,
                fallback: productionHomeBannerAdUnitID
            ),
            nativeAdUnitID: productionAdUnitID(
                nativeAdUnitID,
                fallback: productionNativeAdUnitID
            ),
            rewardedSaveAdUnitID: productionAdUnitID(
                rewardedSaveAdUnitID,
                fallback: productionRewardedSaveAdUnitID
            ),
            sessionEndInterstitialAdUnitID: productionAdUnitID(
                sessionEndInterstitialAdUnitID,
                fallback: productionSessionEndInterstitialAdUnitID
            )
        )
    }

    private static func productionAdUnitID(_ value: String?, fallback: String) -> String {
        guard let normalized = normalizedString(value),
              !normalized.hasPrefix(googleDemoAdUnitPrefix) else {
            return fallback
        }
        return normalized
    }

    private static func normalizedString(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

enum AdPlacementKind: String, CaseIterable, Codable, Hashable, Sendable {
    case appOpen
    case homeBanner
    case nativeIdle
    case nativeCompleted
    case rewardedSave
    case startInterstitial
    case sessionEndInterstitial
}

struct AdPlacementPolicy: Equatable, Sendable {
    static let overrideJSONKey = "TaptionAdPlacementPolicyJSON"

    var disabledPlacements: Set<AdPlacementKind>
    var minimumIntervals: [AdPlacementKind: TimeInterval]

    init(
        disabledPlacements: Set<AdPlacementKind> = [],
        minimumIntervals: [AdPlacementKind: TimeInterval] = Self.defaultMinimumIntervals
    ) {
        self.disabledPlacements = disabledPlacements
        self.minimumIntervals = minimumIntervals
    }

    static let defaultMinimumIntervals: [AdPlacementKind: TimeInterval] = [
        .appOpen: 15 * 60,
        .startInterstitial: 10 * 60,
        .sessionEndInterstitial: 8 * 60
    ]

    static let defaultPolicy = AdPlacementPolicy()

    static func current(
        defaults: UserDefaults = .standard,
        bundle: Bundle = .main
    ) -> AdPlacementPolicy {
        if let json = defaults.string(forKey: overrideJSONKey),
           let decoded = decode(jsonString: json) {
            return decoded
        }
        if let json = bundle.object(forInfoDictionaryKey: overrideJSONKey) as? String,
           let decoded = decode(jsonString: json) {
            return decoded
        }
        return defaultPolicy
    }

    static func decode(jsonString: String) -> AdPlacementPolicy? {
        guard let data = jsonString.data(using: .utf8) else {
            return nil
        }
        return try? JSONDecoder().decode(AdPlacementPolicyPayload.self, from: data).policy
    }

    func isEnabled(_ placement: AdPlacementKind) -> Bool {
        !disabledPlacements.contains(placement)
    }

    func minimumInterval(for placement: AdPlacementKind) -> TimeInterval? {
        minimumIntervals[placement]
    }
}

private struct AdPlacementPolicyPayload: Decodable {
    var enabledPlacements: [AdPlacementKind]?
    var disabledPlacements: [AdPlacementKind]?
    var minimumIntervals: [String: TimeInterval]?

    var policy: AdPlacementPolicy {
        let disabled: Set<AdPlacementKind>
        if let enabledPlacements {
            disabled = Set(AdPlacementKind.allCases).subtracting(enabledPlacements)
        } else {
            disabled = Set(disabledPlacements ?? [])
        }

        var intervals = AdPlacementPolicy.defaultMinimumIntervals
        for (key, value) in minimumIntervals ?? [:] {
            guard let placement = AdPlacementKind(rawValue: key) else {
                continue
            }
            intervals[placement] = max(0, value)
        }

        return AdPlacementPolicy(
            disabledPlacements: disabled,
            minimumIntervals: intervals
        )
    }
}

@MainActor
final class AdPlacementFrequencyLimiter {
    static let shared = AdPlacementFrequencyLimiter()

    private var lastPresentationDates: [AdPlacementKind: Date] = [:]

    private init() {}

    func canPresent(
        _ placement: AdPlacementKind,
        now: Date = Date(),
        policy: AdPlacementPolicy = .current()
    ) -> Bool {
        guard policy.isEnabled(placement) else {
            return false
        }
        guard let minimumInterval = policy.minimumInterval(for: placement),
              let lastPresentationDate = lastPresentationDates[placement] else {
            return true
        }
        return now.timeIntervalSince(lastPresentationDate) >= minimumInterval
    }

    func recordPresentation(_ placement: AdPlacementKind, now: Date = Date()) {
        lastPresentationDates[placement] = now
    }

    func reset() {
        lastPresentationDates.removeAll()
    }
}

struct FakeBannerAdProvider: BannerAdProviding {
    var bannerAdUnitID: String {
        "test.banner"
    }

    func currentBannerState() async -> AdLoadState {
        .ready
    }
}

struct FakeNativeAdProvider: NativeAdProviding {
    var nativeAdUnitID: String {
        "test.native"
    }

    func currentNativeState() async -> AdLoadState {
        .ready
    }
}

struct FakeRewardedAdProvider: RewardedAdProviding {
    var currentState: AdLoadState = .ready
    var showResult: RewardedAdShowResult = .earnedReward

    func currentRewardedState() async -> AdLoadState {
        currentState
    }

    func showRewardedAd() async -> RewardedAdShowResult {
        showResult
    }
}

struct FakeSessionEndAdProvider: SessionEndAdProviding {
    func preloadSessionEndAd() async {}
    func showSessionEndAd(reason: SessionEndAdReason) async {}
}

struct AdMobBannerAdProvider: BannerAdProviding {
    let configuration: AdMobRuntimeConfiguration

    init(configuration: AdMobRuntimeConfiguration = .current()) {
        self.configuration = configuration
    }

    var bannerAdUnitID: String {
        AdPlacementPolicy.current().isEnabled(.homeBanner) ? configuration.homeBannerAdUnitID : ""
    }

    func currentBannerState() async -> AdLoadState {
        bannerAdUnitID.isEmpty ? .unavailable : .ready
    }
}

struct AdMobNativeAdProvider: NativeAdProviding {
    let configuration: AdMobRuntimeConfiguration

    init(configuration: AdMobRuntimeConfiguration = .current()) {
        self.configuration = configuration
    }

    var nativeAdUnitID: String {
        configuration.nativeAdUnitID
    }

    func currentNativeState() async -> AdLoadState {
        configuration.nativeAdUnitID.isEmpty ? .unavailable : .ready
    }
}

struct AdMobRewardedAdProvider: RewardedAdProviding {
    let configuration: AdMobRuntimeConfiguration

    init(configuration: AdMobRuntimeConfiguration = .current()) {
        self.configuration = configuration
    }

    func currentRewardedState() async -> AdLoadState {
        guard AdPlacementPolicy.current().isEnabled(.rewardedSave) else {
            return .unavailable
        }
        #if canImport(GoogleMobileAds)
        return await AdMobRewardedAdManager.shared.currentState(
            adUnitID: configuration.rewardedSaveAdUnitID
        )
        #else
        return .unavailable
        #endif
    }

    func preloadRewardedAd() async -> AdLoadState {
        guard AdPlacementPolicy.current().isEnabled(.rewardedSave) else {
            return .unavailable
        }
        #if canImport(GoogleMobileAds)
        if await AdMobBootstrapper.shouldSkipNonBannerAdRequest(placement: "rewarded", action: "preload") {
            return .unavailable
        }
        guard await AdMobBootstrapper.ensureReadyForAds() else {
            return .unavailable
        }
        return await AdMobRewardedAdManager.shared.loadIfNeeded(
            adUnitID: configuration.rewardedSaveAdUnitID
        )
        #else
        return .unavailable
        #endif
    }

    func retryRewardedAdNow() async -> AdLoadState {
        guard AdPlacementPolicy.current().isEnabled(.rewardedSave) else {
            return .unavailable
        }
        #if canImport(GoogleMobileAds)
        if await AdMobBootstrapper.shouldSkipNonBannerAdRequest(placement: "rewarded", action: "retry") {
            return .unavailable
        }
        guard await AdMobBootstrapper.ensureReadyForAds() else {
            return .unavailable
        }
        return await AdMobRewardedAdManager.shared.loadIfNeeded(
            adUnitID: configuration.rewardedSaveAdUnitID,
            bypassScheduledRetry: true
        )
        #else
        return .unavailable
        #endif
    }

    func showRewardedAd() async -> RewardedAdShowResult {
        guard AdPlacementPolicy.current().isEnabled(.rewardedSave) else {
            return .unavailable
        }
        #if canImport(GoogleMobileAds)
        if await AdMobBootstrapper.shouldSkipNonBannerAdRequest(placement: "rewarded", action: "show") {
            return .unavailable
        }
        guard await AdMobBootstrapper.ensureReadyForAds() else {
            return .unavailable
        }
        return await AdMobRewardedAdManager.shared.show(
            adUnitID: configuration.rewardedSaveAdUnitID
        )
        #else
        return .unavailable
        #endif
    }
}

struct AdMobSessionEndAdProvider: SessionEndAdProviding {
    let configuration: AdMobRuntimeConfiguration

    init(configuration: AdMobRuntimeConfiguration = .current()) {
        self.configuration = configuration
    }

    func preloadSessionEndAd() async {
        #if canImport(GoogleMobileAds)
        let policy = AdPlacementPolicy.current()
        guard policy.isEnabled(.startInterstitial) || policy.isEnabled(.sessionEndInterstitial) else {
            return
        }
        if await AdMobBootstrapper.shouldSkipNonBannerAdRequest(placement: "interstitial", action: "preload") {
            return
        }
        guard await AdMobBootstrapper.ensureReadyForAds() else {
            return
        }
        _ = await AdMobInterstitialAdManager.shared.loadIfNeeded(adUnitID: configuration.sessionEndInterstitialAdUnitID)
        #endif
    }

    func showSessionEndAd(reason: SessionEndAdReason) async {
        #if canImport(GoogleMobileAds)
        let placement = adPlacement(for: reason)
        let policy = AdPlacementPolicy.current()
        guard await AdPlacementFrequencyLimiter.shared.canPresent(
            placement,
            policy: policy
        ) else {
            AppLogger.info(
                "Interstitial ad skipped by placement policy",
                category: .ads,
                metadata: ["placement": placement.rawValue]
            )
            return
        }
        if await AdMobBootstrapper.shouldSkipNonBannerAdRequest(placement: "interstitial", action: "show") {
            return
        }
        guard await AdMobBootstrapper.ensureReadyForAds() else {
            return
        }
        let didPresent = await AdMobInterstitialAdManager.shared.showIfAvailable(
            adUnitID: configuration.sessionEndInterstitialAdUnitID,
            reason: reason
        )
        if didPresent {
            await AdPlacementFrequencyLimiter.shared.recordPresentation(placement)
            await AdMobInterstitialAdManager.shared.waitUntilDismissed()
        }
        #endif
    }

    private func adPlacement(for reason: SessionEndAdReason) -> AdPlacementKind {
        switch reason {
        case .startingEncoding:
            return .startInterstitial
        case .completedSave, .cancelledEncoding, .failedEncoding:
            return .sessionEndInterstitial
        }
    }
}

enum AdMobBootstrapper {
    #if DEBUG
    // Keep native screenshot captures in the real unloaded-banner state.
    // Release builds always use the normal consent and ad request flow.
    static var isLocalCaptureAdRequestPaused: Bool {
        ProcessInfo.processInfo.environment["TAPTION_PAUSE_CAPTURE_AD_REQUESTS"] == "1"
    }
    #endif
    @MainActor
    private static var appOpenAdSuppressedUntil: Date?
    @MainActor
    private static var activeVideoPlaybackSuppressionCount = 0
    @MainActor
    private static var activeCriticalFlowSuppressionCount = 0
    @MainActor
    private static var activeStoreSuppressionCount = 0

    static func start() {
        guard AdAvailability.isAllowed else {
            AppLogger.info("AdMob bootstrap skipped because this device runs without ads", category: .ads)
            return
        }
        #if canImport(GoogleMobileAds)
        AppLogger.info("AdMob bootstrap started", category: .ads)
        #else
        AppLogger.warning("AdMob bootstrap skipped because GoogleMobileAds is not linked", category: .ads)
        #endif
    }

    static func refreshOnActive() async {
        #if canImport(GoogleMobileAds)
        AppLogger.info("AdMob refresh requested for active scene", category: .ads)
        if await shouldSkipNonBannerAdRequest(placement: "allNonBanner", action: "refreshOnActive") {
            return
        }
        guard await ensureReadyForAds() else {
            return
        }
        await preloadAllPlacements()
        #endif
    }

    @MainActor
    static func suppressAppOpenAdsForExternalPlayback(seconds: TimeInterval = 20) {
        appOpenAdSuppressedUntil = Date().addingTimeInterval(seconds)
        AppLogger.info(
            "App open ads suppressed for external playback",
            category: .ads,
            metadata: ["seconds": String(format: "%.0f", seconds)]
        )
    }

    /// Paying, restoring or requesting a refund puts an Apple sheet over the app, and coming back
    /// from it looks like a return to the foreground. Without this, an app-open ad would cover the
    /// "purchase complete" alert. Only app-open ads are held back; the store's own Watch Ad still works.
    @MainActor
    static func beginStoreAppOpenAdSuppression() {
        activeStoreSuppressionCount += 1
        AppLogger.info("App open ads suppressed while the store is open", category: .ads)
    }

    @MainActor
    static func endStoreAppOpenAdSuppression(graceSeconds: TimeInterval = 20) {
        activeStoreSuppressionCount = max(activeStoreSuppressionCount - 1, 0)
        let graceEnd = Date().addingTimeInterval(graceSeconds)
        appOpenAdSuppressedUntil = max(appOpenAdSuppressedUntil ?? graceEnd, graceEnd)
    }

    @MainActor
    static var isAppOpenAdSuppressedForTesting: Bool { isAppOpenAdSuppressed }

    @MainActor
    static func beginVideoPlaybackAdSuppression(reason: String) {
        activeVideoPlaybackSuppressionCount += 1
        AppLogger.info(
            "Full-screen ads suppressed during video playback",
            category: .ads,
            metadata: [
                "reason": reason,
                "count": "\(activeVideoPlaybackSuppressionCount)"
            ]
        )
    }

    @MainActor
    static func beginFullScreenAdSuppression(reason: String) {
        activeCriticalFlowSuppressionCount += 1
        AppLogger.info(
            "Full-screen ads suppressed during critical flow",
            category: .ads,
            metadata: [
                "reason": reason,
                "count": "\(activeCriticalFlowSuppressionCount)"
            ]
        )
    }

    @MainActor
    static func endFullScreenAdSuppression(reason: String) {
        activeCriticalFlowSuppressionCount = max(activeCriticalFlowSuppressionCount - 1, 0)
        AppLogger.info(
            "Critical flow ad suppression released",
            category: .ads,
            metadata: [
                "reason": reason,
                "count": "\(activeCriticalFlowSuppressionCount)"
            ]
        )
    }

    @MainActor
    static func endVideoPlaybackAdSuppression(reason: String) {
        activeVideoPlaybackSuppressionCount = max(activeVideoPlaybackSuppressionCount - 1, 0)
        AppLogger.info(
            "Video playback ad suppression released",
            category: .ads,
            metadata: [
                "reason": reason,
                "count": "\(activeVideoPlaybackSuppressionCount)"
            ]
        )
    }

    @MainActor
    static func shouldSkipNonBannerAdRequest(placement: String, action: String) -> Bool {
        if !AdAvailability.isAllowed { return true }
        if LifetimeUnlock.isActive {
            AppLogger.info(
                "Non-banner ad request skipped because the lifetime unlock is owned",
                category: .ads,
                metadata: ["placement": placement, "action": action]
            )
            return true
        }
        let suppressionCount = activeVideoPlaybackSuppressionCount + activeCriticalFlowSuppressionCount
        guard suppressionCount > 0 else {
            return false
        }
        AppLogger.info(
            "Non-banner ad request skipped during protected app flow",
            category: .ads,
            metadata: [
                "placement": placement,
                "action": action,
                "count": "\(suppressionCount)"
            ]
        )
        return true
    }

    static func showAppOpenAdIfAvailable() async {
        #if canImport(GoogleMobileAds)
        let policy = AdPlacementPolicy.current()
        guard await AdPlacementFrequencyLimiter.shared.canPresent(.appOpen, policy: policy) else {
            AppLogger.info("App open ad skipped by placement policy", category: .ads)
            return
        }
        if await shouldSkipNonBannerAdRequest(placement: "appOpen", action: "showAppOpen") {
            return
        }
        if await isAppOpenAdSuppressed {
            AppLogger.info("App open ad skipped for external playback", category: .ads)
            return
        }
        let configuration = AdMobRuntimeConfiguration.current()
        guard !configuration.appOpenAdUnitID.isEmpty,
              await ensureReadyForAds() else {
            return
        }
        AppLogger.info("App open ad show requested", category: .ads)
        let didPresent = await AdMobAppOpenAdManager.shared.showIfAvailable(adUnitID: configuration.appOpenAdUnitID)
        if didPresent {
            await AdPlacementFrequencyLimiter.shared.recordPresentation(.appOpen)
        }
        #endif
    }

    @MainActor
    static var isAppOpenAdCurrentlySuppressed: Bool { isAppOpenAdSuppressed }

    @MainActor
    private static var isAppOpenAdSuppressed: Bool {
        if activeVideoPlaybackSuppressionCount + activeCriticalFlowSuppressionCount + activeStoreSuppressionCount > 0 {
            return true
        }
        guard let until = appOpenAdSuppressedUntil else {
            return false
        }
        if until > Date() {
            return true
        }
        appOpenAdSuppressedUntil = nil
        return false
    }

    #if canImport(GoogleMobileAds)
    @MainActor
    static func ensureReadyForAds(timeoutSeconds: TimeInterval = 6.0) async -> Bool {
        if LifetimeUnlock.isActive || !AdAvailability.isAllowed { return false }
        #if DEBUG
        if isLocalCaptureAdRequestPaused { return false }
        #endif
        AdMobConsentManager.shared.refreshConsentStatusIfNeeded()
        let isReady = await AdMobConsentManager.shared.waitForMobileAdsStartup(
            timeoutSeconds: timeoutSeconds
        )
        if !isReady {
            AppLogger.warning("AdMob startup gate timed out", category: .ads)
        }
        return isReady
    }

    @MainActor
    private static func preloadAllPlacements() async {
        guard !shouldSkipNonBannerAdRequest(placement: "allNonBanner", action: "preload") else {
            return
        }
        let configuration = AdMobRuntimeConfiguration.current()
        let policy = AdPlacementPolicy.current()
        AppLogger.info(
            "AdMob preload started",
            category: .ads,
            metadata: [
                "appOpen": configuration.appOpenAdUnitID,
                "banner": configuration.homeBannerAdUnitID,
                "native": configuration.nativeAdUnitID,
                "rewarded": configuration.rewardedSaveAdUnitID,
                "interstitial": configuration.sessionEndInterstitialAdUnitID
            ]
        )
        if policy.isEnabled(.appOpen),
           !configuration.appOpenAdUnitID.isEmpty {
            await AdMobAppOpenAdManager.shared.loadIfNeeded(adUnitID: configuration.appOpenAdUnitID)
        }
        if policy.isEnabled(.startInterstitial) || policy.isEnabled(.sessionEndInterstitial) {
            _ = await AdMobInterstitialAdManager.shared.loadIfNeeded(adUnitID: configuration.sessionEndInterstitialAdUnitID)
        }
        if policy.isEnabled(.rewardedSave) {
            _ = await AdMobRewardedAdManager.shared.loadIfNeeded(adUnitID: configuration.rewardedSaveAdUnitID)
        }
    }
    #endif
}

#if canImport(GoogleMobileAds)
enum AdMobRequestFactory {
    static func makeRequest() -> Request {
        let request = Request()
        let extras = Extras()
        extras.additionalParameters = ["npa": "1"]
        request.register(extras)
        return request
    }
}

enum AdMobErrorMetadata {
    static func make(error: Error, adUnitID: String? = nil) -> [String: String] {
        let nsError = error as NSError
        var metadata: [String: String] = [
            "error": error.localizedDescription,
            "domain": nsError.domain,
            "code": "\(nsError.code)"
        ]
        if let adUnitID, !adUnitID.isEmpty {
            metadata["adUnit"] = adUnitID
        }
        if !nsError.userInfo.isEmpty {
            metadata["userInfoKeys"] = nsError.userInfo.keys
                .map { String(describing: $0) }
                .sorted()
                .joined(separator: ",")
        }
        if let underlyingError = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            metadata["underlyingDomain"] = underlyingError.domain
            metadata["underlyingCode"] = "\(underlyingError.code)"
            metadata["underlyingError"] = underlyingError.localizedDescription
        }
        return metadata
    }
}

enum AdMobRootViewControllerProvider {
    @MainActor
    static func topViewController() -> UIViewController? {
        let rootController = UIApplication.shared
            .connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first { $0.isKeyWindow }?
            .rootViewController
        return topViewController(from: rootController)
    }

    /// The controller a full-screen ad may be presented from.
    @MainActor
    static func fullScreenPresenter() -> UIViewController? {
        fullScreenPresenter(from: topViewController())
    }

    /// Never an alert or action sheet: an ad presented over one leaves it misplaced after the ad closes.
    @MainActor
    static func fullScreenPresenter(from top: UIViewController?) -> UIViewController? {
        top is UIAlertController ? nil : top
    }

    @MainActor
    private static func topViewController(from controller: UIViewController?) -> UIViewController? {
        if let navigationController = controller as? UINavigationController {
            return topViewController(from: navigationController.visibleViewController)
        }
        if let tabController = controller as? UITabBarController {
            return topViewController(from: tabController.selectedViewController)
        }
        if let presentedController = controller?.presentedViewController {
            return topViewController(from: presentedController)
        }
        return controller
    }
}
#endif
