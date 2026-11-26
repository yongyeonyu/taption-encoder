import Foundation
import SwiftUI
#if canImport(GoogleMobileAds)
import GoogleMobileAds
import UIKit
#endif
#if canImport(UserMessagingPlatform)
import UserMessagingPlatform
#endif

#if canImport(GoogleMobileAds)
@MainActor
final class AdMobRewardedAdManager: NSObject, FullScreenContentDelegate {
    static let shared = AdMobRewardedAdManager()

    private struct PreparedRewardedAd {
        var ad: RewardedAd
        var adUnitID: String
        var loadedAt: Date
    }

    private let maxPreparedAdCount = 2
    private let preparedAdExpirationInterval: TimeInterval = 55 * 60
    private var preparedAds: [PreparedRewardedAd] = []
    private var activeAd: RewardedAd?
    var isPresenting: Bool { activeAd != nil }
    private var activeContinuation: CheckedContinuation<Bool, Never>?
    private var didEarnReward = false
    private var isLoading = false
    private var lastKnownState: AdLoadState = .idle
    private var retryWorkItem: DispatchWorkItem?
    private var retryCount = 0
    private var isWaitingForRetry = false
    private var isCacheFillScheduled = false

    func currentState(adUnitID: String) async -> AdLoadState {
        guard !adUnitID.isEmpty else {
            return .unavailable
        }
        pruneExpiredPreparedAds()
        if hasPreparedAd(for: adUnitID) {
            return .ready
        }
        if isLoading {
            return .loading
        }
        if isWaitingForRetry {
            return lastKnownState == .loading ? .unavailable : lastKnownState
        }
        return lastKnownState
    }

    func loadIfNeeded(
        adUnitID: String,
        bypassScheduledRetry: Bool = false
    ) async -> AdLoadState {
        guard !AdMobBootstrapper.shouldSkipNonBannerAdRequest(placement: "rewarded", action: "load") else {
            return .unavailable
        }
        guard !adUnitID.isEmpty else {
            AppLogger.warning("Rewarded ad load skipped because ad unit is empty", category: .ads)
            lastKnownState = .unavailable
            return .unavailable
        }
        pruneExpiredPreparedAds()
        discardPreparedAdsForOtherUnits(adUnitID)
        if hasPreparedAd(for: adUnitID) {
            AppLogger.debug(
                "Rewarded ad already ready",
                category: .ads,
                metadata: ["cached": "\(preparedAdCount(for: adUnitID))"]
            )
            lastKnownState = .ready
            fillPreparedAdCacheIfNeeded(adUnitID: adUnitID)
            return .ready
        }
        if isWaitingForRetry {
            guard bypassScheduledRetry else {
                AppLogger.debug("Rewarded ad retry already scheduled", category: .ads)
                return lastKnownState == .loading ? .unavailable : lastKnownState
            }
            AppLogger.info("Rewarded ad retry requested immediately", category: .ads)
            retryWorkItem?.cancel()
            retryWorkItem = nil
            isWaitingForRetry = false
        }
        guard !isLoading else {
            AppLogger.debug("Rewarded ad already loading", category: .ads)
            lastKnownState = .loading
            return .loading
        }

        let state = await loadOneRewardedAd(adUnitID: adUnitID)
        if state == .ready {
            fillPreparedAdCacheIfNeeded(adUnitID: adUnitID)
        }
        return state
    }

    private func loadOneRewardedAd(adUnitID: String) async -> AdLoadState {
        guard preparedAdCount(for: adUnitID) < maxPreparedAdCount else {
            lastKnownState = .ready
            return .ready
        }

        isLoading = true
        lastKnownState = .loading
        defer { isLoading = false }

        do {
            AppLogger.info("Rewarded ad load requested", category: .ads, metadata: ["adUnit": adUnitID])
            let ad = try await RewardedAd.load(
                with: adUnitID,
                request: AdMobRequestFactory.makeRequest()
            )
            retryWorkItem?.cancel()
            retryWorkItem = nil
            retryCount = 0
            isWaitingForRetry = false
            ad.fullScreenContentDelegate = self
            preparedAds.append(PreparedRewardedAd(
                ad: ad,
                adUnitID: adUnitID,
                loadedAt: Date()
            ))
            lastKnownState = .ready
            AppLogger.info(
                "Rewarded ad loaded",
                category: .ads,
                metadata: ["cached": "\(preparedAdCount(for: adUnitID))"]
            )
            return .ready
        } catch {
            lastKnownState = .unavailable
            AppLogger.error(
                "Rewarded ad failed to load",
                category: .ads,
                metadata: AdMobErrorMetadata.make(error: error, adUnitID: adUnitID)
            )
            scheduleRetry(adUnitID: adUnitID)
            return .unavailable
        }
    }

    func show(adUnitID: String) async -> RewardedAdShowResult {
        guard !AdMobBootstrapper.shouldSkipNonBannerAdRequest(placement: "rewarded", action: "show") else {
            return .unavailable
        }
        guard activeContinuation == nil else {
            AppLogger.warning(
                "Rewarded ad show skipped because another rewarded ad is active",
                category: .ads
            )
            return .unavailable
        }

        let loadState = await prepareForPresentation(adUnitID: adUnitID)
        guard loadState == .ready,
              let ad = dequeuePreparedAd(for: adUnitID) else {
            AppLogger.warning(
                "Rewarded ad show unavailable after preparation",
                category: .ads,
                metadata: ["loadState": loadState.rawValue]
            )
            return .unavailable
        }

        guard let rootViewController = await waitForTopViewController() else {
            AppLogger.warning(
                "Rewarded ad show unavailable because root view controller is missing",
                category: .ads
            )
            lastKnownState = .unavailable
            return .unavailable
        }

        AppLogger.info("Rewarded ad presenting", category: .ads)
        retryWorkItem?.cancel()
        retryWorkItem = nil
        retryCount = 0
        isWaitingForRetry = false
        activeAd = ad
        didEarnReward = false
        lastKnownState = .loading
        fillPreparedAdCacheIfNeeded(adUnitID: adUnitID)

        return await withCheckedContinuation { continuation in
            activeContinuation = continuation
            ad.present(from: rootViewController) { [weak self] in
                Task { @MainActor [weak self] in
                    AppLogger.info("Rewarded ad reward earned", category: .ads)
                    self?.didEarnReward = true
                }
            }
        }
        ? .earnedReward : .closedWithoutReward
    }

    private func prepareForPresentation(adUnitID: String) async -> AdLoadState {
        let retryDelays: [UInt64] = [0, 350_000_000, 900_000_000]
        var latestState = await currentState(adUnitID: adUnitID)
        if latestState == .ready {
            return .ready
        }

        for (index, delay) in retryDelays.enumerated() {
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
            }

            latestState = await loadIfNeeded(adUnitID: adUnitID)
            if latestState == .ready {
                return .ready
            }

            if latestState == .loading {
                latestState = await waitForReadyState(adUnitID: adUnitID)
                if latestState == .ready {
                    return .ready
                }
            }

            AppLogger.warning(
                "Rewarded ad not ready after load attempt",
                category: .ads,
                metadata: [
                    "attempt": "\(index + 1)",
                    "loadState": latestState.rawValue
                ]
            )
        }

        return latestState
    }

    private func fillPreparedAdCacheIfNeeded(adUnitID: String) {
        pruneExpiredPreparedAds()
        guard !AdMobBootstrapper.shouldSkipNonBannerAdRequest(placement: "rewarded", action: "cacheFill"),
              !adUnitID.isEmpty,
              !isLoading,
              !isWaitingForRetry,
              !isCacheFillScheduled,
              preparedAdCount(for: adUnitID) < maxPreparedAdCount else {
            return
        }

        isCacheFillScheduled = true
        Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            defer { self.isCacheFillScheduled = false }
            guard !self.isLoading,
                  !self.isWaitingForRetry,
                  self.preparedAdCount(for: adUnitID) < self.maxPreparedAdCount else {
                return
            }
            _ = await self.loadOneRewardedAd(adUnitID: adUnitID)
        }
    }

    private func hasPreparedAd(for adUnitID: String) -> Bool {
        preparedAds.contains { $0.adUnitID == adUnitID }
    }

    private func preparedAdCount(for adUnitID: String) -> Int {
        preparedAds.filter { $0.adUnitID == adUnitID }.count
    }

    private func dequeuePreparedAd(for adUnitID: String) -> RewardedAd? {
        pruneExpiredPreparedAds()
        guard let index = preparedAds.firstIndex(where: { $0.adUnitID == adUnitID }) else {
            return nil
        }
        return preparedAds.remove(at: index).ad
    }

    private func pruneExpiredPreparedAds(now: Date = Date()) {
        preparedAds.removeAll {
            now.timeIntervalSince($0.loadedAt) > preparedAdExpirationInterval
        }
    }

    private func discardPreparedAdsForOtherUnits(_ adUnitID: String) {
        preparedAds.removeAll { $0.adUnitID != adUnitID }
    }

    private func waitForReadyState(adUnitID: String) async -> AdLoadState {
        for _ in 0..<10 {
            let current = await currentState(adUnitID: adUnitID)
            if current != .loading {
                return current
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        return await currentState(adUnitID: adUnitID)
    }

    private func scheduleRetry(adUnitID: String) {
        guard !AdMobBootstrapper.shouldSkipNonBannerAdRequest(placement: "rewarded", action: "retrySchedule"),
              !adUnitID.isEmpty,
              retryCount < 6 else {
            return
        }
        retryWorkItem?.cancel()
        retryCount += 1
        isWaitingForRetry = true
        let delay = min(120, 15 * retryCount)
        AppLogger.warning(
            "Rewarded ad retry scheduled",
            category: .ads,
            metadata: [
                "retry": "\(retryCount)",
                "delaySeconds": "\(delay)",
                "adUnit": adUnitID
            ]
        )
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isWaitingForRetry = false
                _ = await self.loadIfNeeded(adUnitID: adUnitID)
            }
        }
        retryWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(delay), execute: workItem)
    }

    private func waitForTopViewController() async -> UIViewController? {
        for attempt in 0..<10 {
            if let controller = AdMobRootViewControllerProvider.fullScreenPresenter() {
                return controller
            }
            AppLogger.warning(
                "Rewarded ad root view controller missing; retrying",
                category: .ads,
                metadata: ["attempt": "\(attempt + 1)"]
            )
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        return AdMobRootViewControllerProvider.fullScreenPresenter()
    }

    private func finishCurrentPresentation(allowed: Bool) {
        guard let continuation = activeContinuation else {
            activeAd = nil
            didEarnReward = false
            return
        }

        activeContinuation = nil
        activeAd = nil
        didEarnReward = false
        continuation.resume(returning: allowed)
    }

    private func isCurrentPresentation(_ ad: any FullScreenPresentingAd) -> Bool {
        guard let activeAd else {
            return false
        }
        return (activeAd as AnyObject) === (ad as AnyObject)
    }

    func adDidDismissFullScreenContent(_ ad: any FullScreenPresentingAd) {
        guard isCurrentPresentation(ad) else { return }
        let didComplete = didEarnReward
        AppLogger.info(
            "Rewarded ad dismissed",
            category: .ads,
            metadata: ["earned": "\(didComplete)"]
        )
        lastKnownState = .idle
        finishCurrentPresentation(allowed: didComplete)
        Task { @MainActor in
            await loadIfNeeded(adUnitID: AdMobRuntimeConfiguration.current().rewardedSaveAdUnitID)
        }
    }

    func ad(
        _ ad: any FullScreenPresentingAd,
        didFailToPresentFullScreenContentWithError error: any Error
    ) {
        guard isCurrentPresentation(ad) else { return }
        AppLogger.error(
            "Rewarded ad failed to present",
            category: .ads,
            metadata: AdMobErrorMetadata.make(error: error)
        )
        lastKnownState = .unavailable
        finishCurrentPresentation(allowed: false)
        Task { @MainActor in
            await loadIfNeeded(adUnitID: AdMobRuntimeConfiguration.current().rewardedSaveAdUnitID)
        }
    }
}

@MainActor
final class AdMobInterstitialAdManager: NSObject, FullScreenContentDelegate {
    static let shared = AdMobInterstitialAdManager()

    private var preparedAd: InterstitialAd?
    private var preparedAdUnitID = ""
    private var isLoading = false
    private(set) var isShowing = false
    private var dismissalWaiters: [CheckedContinuation<Void, Never>] = []

    func loadIfNeeded(adUnitID: String) async -> AdLoadState {
        guard !AdMobBootstrapper.shouldSkipNonBannerAdRequest(placement: "interstitial", action: "load") else {
            return .unavailable
        }
        guard !adUnitID.isEmpty else {
            AppLogger.warning("Interstitial ad load skipped because ad unit is empty", category: .ads)
            return .unavailable
        }
        if preparedAd != nil, preparedAdUnitID == adUnitID {
            AppLogger.debug("Interstitial ad already ready", category: .ads)
            return .ready
        }
        guard !isLoading else {
            AppLogger.debug("Interstitial ad already loading", category: .ads)
            return .loading
        }

        isLoading = true
        defer { isLoading = false }

        do {
            AppLogger.info("Interstitial ad load requested", category: .ads, metadata: ["adUnit": adUnitID])
            let ad = try await InterstitialAd.load(
                with: adUnitID,
                request: AdMobRequestFactory.makeRequest()
            )
            ad.fullScreenContentDelegate = self
            preparedAd = ad
            preparedAdUnitID = adUnitID
            AppLogger.info("Interstitial ad loaded", category: .ads)
            return .ready
        } catch {
            preparedAd = nil
            preparedAdUnitID = ""
            AppLogger.error(
                "Interstitial ad failed to load",
                category: .ads,
                metadata: AdMobErrorMetadata.make(error: error, adUnitID: adUnitID)
            )
            return .unavailable
        }
    }

    func showIfAvailable(adUnitID: String, reason: SessionEndAdReason) async -> Bool {
        guard !AdMobBootstrapper.shouldSkipNonBannerAdRequest(placement: "interstitial", action: "show") else {
            return false
        }
        guard !isShowing else {
            AppLogger.info("Interstitial ad show skipped because another ad is showing", category: .ads)
            return false
        }

        guard !AdMobFullScreenAdPresence.isAnotherAdShowing(besides: self) else {
            AppLogger.info("Interstitial ad show skipped because another full-screen ad is showing", category: .ads)
            return false
        }

        if preparedAd == nil || preparedAdUnitID != adUnitID {
            _ = await loadIfNeeded(adUnitID: adUnitID)
            // The load can take seconds; the user may have opened the store, started playback or
            // bought Unlimited meanwhile.
            guard !AdMobBootstrapper.shouldSkipNonBannerAdRequest(placement: "interstitial", action: "showAfterLoad"),
                  !isShowing,
                  !AdMobFullScreenAdPresence.isAnotherAdShowing(besides: self) else {
                return false
            }
        }

        guard let ad = preparedAd,
              let rootViewController = AdMobRootViewControllerProvider.fullScreenPresenter() else {
            AppLogger.warning(
                "Interstitial ad show unavailable",
                category: .ads,
                metadata: ["reason": reason.rawValue]
            )
            return false
        }

        AppLogger.info(
            "Interstitial ad presenting",
            category: .ads,
            metadata: ["reason": reason.rawValue]
        )
        preparedAd = nil
        preparedAdUnitID = ""
        isShowing = true
        ad.fullScreenContentDelegate = self
        ad.present(from: rootViewController)
        return true
    }

    /// Returns when the ad on screen has closed or failed to present.
    func waitUntilDismissed() async {
        guard isShowing else { return }
        await withCheckedContinuation { dismissalWaiters.append($0) }
    }

    private func finishShowing() {
        isShowing = false
        let waiters = dismissalWaiters
        dismissalWaiters = []
        waiters.forEach { $0.resume() }
    }

    func adDidDismissFullScreenContent(_ ad: any FullScreenPresentingAd) {
        AppLogger.info("Interstitial ad dismissed", category: .ads)
        finishShowing()
        preparedAd = nil
        preparedAdUnitID = ""
        Task { @MainActor in
            await loadIfNeeded(adUnitID: AdMobRuntimeConfiguration.current().sessionEndInterstitialAdUnitID)
        }
    }

    func ad(
        _ ad: any FullScreenPresentingAd,
        didFailToPresentFullScreenContentWithError error: any Error
    ) {
        AppLogger.error(
            "Interstitial ad failed to present",
            category: .ads,
            metadata: AdMobErrorMetadata.make(error: error)
        )
        finishShowing()
        preparedAd = nil
        preparedAdUnitID = ""
        Task { @MainActor in
            await loadIfNeeded(adUnitID: AdMobRuntimeConfiguration.current().sessionEndInterstitialAdUnitID)
        }
    }
}

@MainActor
final class AdMobAppOpenAdManager: NSObject, FullScreenContentDelegate {
    static let shared = AdMobAppOpenAdManager()

    private var appOpenAd: AppOpenAd?
    private var appOpenAdUnitID = ""
    private var isLoading = false
    private(set) var isShowing = false
    private var loadTime: Date?
    private let timeoutInterval: TimeInterval = 4 * 3_600

    func loadIfNeeded(adUnitID: String) async {
        guard !AdMobBootstrapper.shouldSkipNonBannerAdRequest(placement: "appOpen", action: "load") else {
            return
        }
        guard !adUnitID.isEmpty,
              !isLoading,
              !isAdAvailable(for: adUnitID) else {
            AppLogger.debug("App open ad load skipped", category: .ads)
            return
        }

        isLoading = true
        defer { isLoading = false }

        do {
            AppLogger.info("App open ad load requested", category: .ads, metadata: ["adUnit": adUnitID])
            let ad = try await AppOpenAd.load(
                with: adUnitID,
                request: AdMobRequestFactory.makeRequest()
            )
            ad.fullScreenContentDelegate = self
            appOpenAd = ad
            appOpenAdUnitID = adUnitID
            loadTime = Date()
            AppLogger.info("App open ad loaded", category: .ads)
        } catch {
            appOpenAd = nil
            appOpenAdUnitID = ""
            loadTime = nil
            AppLogger.error(
                "App open ad failed to load",
                category: .ads,
                metadata: AdMobErrorMetadata.make(error: error, adUnitID: adUnitID)
            )
        }
    }

    func showIfAvailable(adUnitID: String) async -> Bool {
        guard !AdMobBootstrapper.shouldSkipNonBannerAdRequest(placement: "appOpen", action: "show") else {
            return false
        }
        guard !isShowing else {
            AppLogger.info("App open ad show skipped because another app open ad is showing", category: .ads)
            return false
        }

        guard !AdMobFullScreenAdPresence.isAnotherAdShowing(besides: self) else {
            AppLogger.info("App open ad show skipped because another full-screen ad is showing", category: .ads)
            return false
        }

        if isLoading {
            await waitForCurrentLoad(adUnitID: adUnitID)
        }

        if !isAdAvailable(for: adUnitID) {
            await loadIfNeeded(adUnitID: adUnitID)
        }

        // Loading can take seconds: re-check everything that may have changed meanwhile.
        guard !AdMobBootstrapper.shouldSkipNonBannerAdRequest(placement: "appOpen", action: "showAfterLoad"),
              !AdMobBootstrapper.isAppOpenAdCurrentlySuppressed,
              !isShowing,
              !AdMobFullScreenAdPresence.isAnotherAdShowing(besides: self) else {
            return false
        }

        guard let appOpenAd,
              isAdAvailable(for: adUnitID),
              let rootViewController = AdMobRootViewControllerProvider.fullScreenPresenter() else {
            AppLogger.warning("App open ad show unavailable", category: .ads)
            return false
        }

        AppLogger.info("App open ad presenting", category: .ads)
        self.appOpenAd = nil
        appOpenAdUnitID = ""
        loadTime = nil
        isShowing = true
        appOpenAd.fullScreenContentDelegate = self
        appOpenAd.present(from: rootViewController)
        return true
    }

    private func waitForCurrentLoad(adUnitID: String) async {
        for _ in 0..<20 {
            if isAdAvailable(for: adUnitID) || !isLoading {
                return
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private func isAdAvailable(for adUnitID: String) -> Bool {
        guard appOpenAd != nil,
              appOpenAdUnitID == adUnitID,
              let loadTime else {
            return false
        }
        return Date().timeIntervalSince(loadTime) < timeoutInterval
    }

    func adDidDismissFullScreenContent(_ ad: any FullScreenPresentingAd) {
        AppLogger.info("App open ad dismissed", category: .ads)
        isShowing = false
        Task { @MainActor in
            await loadIfNeeded(adUnitID: AdMobRuntimeConfiguration.current().appOpenAdUnitID)
        }
    }

    func ad(
        _ ad: any FullScreenPresentingAd,
        didFailToPresentFullScreenContentWithError error: any Error
    ) {
        AppLogger.error(
            "App open ad failed to present",
            category: .ads,
            metadata: AdMobErrorMetadata.make(error: error)
        )
        isShowing = false
        Task { @MainActor in
            await loadIfNeeded(adUnitID: AdMobRuntimeConfiguration.current().appOpenAdUnitID)
        }
    }
}

/// Whether any AdMob full-screen ad is on screen. An app-open ad fires when the app returns from an
/// ad click-through, and must never be stacked on top of the rewarded or interstitial ad.
@MainActor
enum AdMobFullScreenAdPresence {
    static func isAnotherAdShowing(besides manager: AnyObject) -> Bool {
        let others: [(AnyObject, Bool)] = [
            (AdMobRewardedAdManager.shared, AdMobRewardedAdManager.shared.isPresenting),
            (AdMobInterstitialAdManager.shared, AdMobInterstitialAdManager.shared.isShowing),
            (AdMobAppOpenAdManager.shared, AdMobAppOpenAdManager.shared.isShowing)
        ]
        return others.contains { $0.0 !== manager && $0.1 }
    }
}
#endif
