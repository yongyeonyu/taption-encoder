import Foundation
import SwiftUI
#if canImport(GoogleMobileAds)
import GoogleMobileAds
import UIKit
#endif
#if canImport(UserMessagingPlatform)
import UserMessagingPlatform
#endif

struct AdMobBannerSlotView: View {
    let adUnitID: String
    var displayScale: CGFloat = 1
    /// Follows the cached unlock flag so a purchase removes every banner without a relaunch.
    @AppStorage(UserDefaultsLifetimeUnlockStore.key) private var isLifetimeUnlocked = false

    var body: some View {
        if isLifetimeUnlocked || !AdAvailability.isAllowed {
            EmptyView()
        } else {
            bannerSlot
        }
    }

    @ViewBuilder
    private var bannerSlot: some View {
        let clampedScale = min(max(displayScale, 0.72), 1)
        ZStack {
            bannerSlotPlaceholder
            #if canImport(GoogleMobileAds)
            AdMobBannerRepresentable(adUnitID: adUnitID)
                .frame(width: 320, height: 50)
            #endif
        }
        .frame(width: 320, height: 50)
        .scaleEffect(clampedScale)
        .frame(maxWidth: .infinity, minHeight: 50 * clampedScale, maxHeight: 50 * clampedScale)
        .accessibilityLabel("Ad banner")
    }

    private var bannerSlotPlaceholder: some View {
        Text("Advertisement")
            .font(.footnote)
            .foregroundStyle(TaptionTheme.mutedText)
            .frame(width: 320, height: 50)
            .background(TaptionTheme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

struct AdMobNativeAdSlotView: View {
    let adUnitID: String
    var displayScale: CGFloat = 1
    var title: String = "Sponsored"

    var body: some View {
        let clampedScale = min(max(displayScale, 0.72), 1)
        ZStack {
            nativeSlotPlaceholder
            #if canImport(GoogleMobileAds)
            AdMobNativeAdRepresentable(adUnitID: adUnitID)
                .frame(height: 76)
            #endif
        }
        .frame(maxWidth: .infinity, minHeight: 76 * clampedScale, maxHeight: 76 * clampedScale)
        .scaleEffect(clampedScale)
        .accessibilityLabel("Native ad")
    }

    private var nativeSlotPlaceholder: some View {
        HStack(spacing: 10) {
            Text("Ad")
                .font(.caption2.weight(.bold))
                .foregroundStyle(Color.white)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.black.opacity(0.72))
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.black.opacity(0.74))
                Text("Loading")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(Color.black.opacity(0.54))
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, minHeight: 76, maxHeight: 76)
        .background(Color.white.opacity(0.96))
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .stroke(TaptionTheme.accent.opacity(0.45), lineWidth: 1)
        )
    }
}

#if canImport(GoogleMobileAds)
private struct AdMobBannerRepresentable: UIViewRepresentable {
    let adUnitID: String

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> BannerView {
        let banner = BannerView(adSize: AdSizeBanner)
        banner.adUnitID = adUnitID
        banner.delegate = context.coordinator
        banner.backgroundColor = .clear
        context.coordinator.loadIfPossible(banner, adUnitID: adUnitID)
        return banner
    }

    func updateUIView(_ banner: BannerView, context: Context) {
        banner.adUnitID = adUnitID
        banner.delegate = context.coordinator
        context.coordinator.loadIfPossible(banner, adUnitID: adUnitID)
    }

    @MainActor
    final class Coordinator: NSObject, BannerViewDelegate {
        private var loadedAdUnitID = ""
        private var retryWorkItem: DispatchWorkItem?
        private var retryCount = 0
        private var fillRetryWorkItem: DispatchWorkItem?
        private var fillRetryCount = 0
        private var isWaitingForFillRetry = false

        func loadIfPossible(_ banner: BannerView, adUnitID: String) {
            #if DEBUG
            if AdMobBootstrapper.isLocalCaptureAdRequestPaused { return }
            #endif
            banner.rootViewController = AdMobRootViewControllerProvider.topViewController()

            guard !adUnitID.isEmpty else {
                AppLogger.warning("Banner ad load skipped because ad unit is empty", category: .ads)
                return
            }

            guard AdMobConsentManager.shared.canRequestAds else {
                scheduleRetry(for: banner, adUnitID: adUnitID)
                return
            }

            guard banner.rootViewController != nil else {
                AppLogger.warning(
                    "Banner ad root view controller missing; scheduling retry",
                    category: .ads,
                    metadata: ["retry": "\(retryCount + 1)"]
                )
                scheduleRetry(for: banner, adUnitID: adUnitID)
                return
            }

            retryWorkItem?.cancel()
            retryWorkItem = nil
            retryCount = 0

            guard !isWaitingForFillRetry else {
                return
            }

            guard loadedAdUnitID != adUnitID else {
                return
            }

            loadedAdUnitID = adUnitID
            AppLogger.info("Banner ad load requested", category: .ads, metadata: ["adUnit": adUnitID])
            banner.load(AdMobRequestFactory.makeRequest())
        }

        private func scheduleRetry(for banner: BannerView, adUnitID: String) {
            guard retryCount < 60 else {
                AppLogger.warning(
                    "Banner ad load retry stopped while waiting for AdMob readiness",
                    category: .ads,
                    metadata: ["adUnit": adUnitID]
                )
                return
            }
            retryWorkItem?.cancel()
            retryCount += 1
            let workItem = DispatchWorkItem { [weak self, weak banner] in
                guard let self, let banner else { return }
                self.loadIfPossible(banner, adUnitID: adUnitID)
            }
            retryWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: workItem)
        }

        private func scheduleFillRetry(for banner: BannerView, adUnitID: String) {
            guard fillRetryCount < 6,
                  !adUnitID.isEmpty else {
                return
            }
            fillRetryWorkItem?.cancel()
            fillRetryCount += 1
            isWaitingForFillRetry = true
            let delay = min(120, 15 * fillRetryCount)
            AppLogger.warning(
                "Banner ad fill retry scheduled",
                category: .ads,
                metadata: [
                    "retry": "\(fillRetryCount)",
                    "delaySeconds": "\(delay)",
                    "adUnit": adUnitID
                ]
            )
            let workItem = DispatchWorkItem { [weak self, weak banner] in
                guard let self, let banner else { return }
                self.isWaitingForFillRetry = false
                self.loadIfPossible(banner, adUnitID: adUnitID)
            }
            fillRetryWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(delay), execute: workItem)
        }

        func bannerViewDidReceiveAd(_ bannerView: BannerView) {
            fillRetryWorkItem?.cancel()
            fillRetryWorkItem = nil
            fillRetryCount = 0
            isWaitingForFillRetry = false
            AppLogger.info("Banner ad loaded", category: .ads)
        }

        func bannerView(_ bannerView: BannerView, didFailToReceiveAdWithError error: Error) {
            let adUnitID = loadedAdUnitID
            AppLogger.error(
                "Banner ad failed to load",
                category: .ads,
                metadata: AdMobErrorMetadata.make(error: error, adUnitID: adUnitID)
            )
            loadedAdUnitID = ""
            scheduleFillRetry(for: bannerView, adUnitID: adUnitID)
        }
    }
}

private struct AdMobNativeAdRepresentable: UIViewRepresentable {
    let adUnitID: String

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> NativeAdView {
        let view = NativeAdView()
        context.coordinator.configure(view)
        context.coordinator.loadIfPossible(adUnitID: adUnitID, into: view)
        return view
    }

    func updateUIView(_ view: NativeAdView, context: Context) {
        context.coordinator.configure(view)
        context.coordinator.loadIfPossible(adUnitID: adUnitID, into: view)
    }

    @MainActor
    final class Coordinator: NSObject, AdLoaderDelegate, NativeAdLoaderDelegate {
        private weak var nativeAdView: NativeAdView?
        private var loadedAdUnitID = ""
        private var adLoader: AdLoader?
        private var retryWorkItem: DispatchWorkItem?
        private var retryCount = 0

        private weak var headlineLabel: UILabel?
        private weak var bodyLabel: UILabel?
        private weak var callToActionButton: UIButton?
        private weak var advertiserLabel: UILabel?

        func configure(_ view: NativeAdView) {
            guard nativeAdView !== view else {
                return
            }

            view.subviews.forEach { $0.removeFromSuperview() }
            view.backgroundColor = UIColor.white.withAlphaComponent(0.96)
            view.layer.cornerRadius = 4
            view.clipsToBounds = true

            let adLabel = UILabel()
            adLabel.text = "Ad"
            adLabel.font = .systemFont(ofSize: 11, weight: .bold)
            adLabel.textAlignment = .center
            adLabel.textColor = .white
            adLabel.backgroundColor = UIColor.black.withAlphaComponent(0.72)
            adLabel.layer.cornerRadius = 4
            adLabel.clipsToBounds = true
            adLabel.translatesAutoresizingMaskIntoConstraints = false

            let headlineLabel = UILabel()
            headlineLabel.font = .systemFont(ofSize: 14, weight: .semibold)
            headlineLabel.textColor = UIColor.black.withAlphaComponent(0.82)
            headlineLabel.numberOfLines = 1

            let bodyLabel = UILabel()
            bodyLabel.font = .systemFont(ofSize: 11, weight: .medium)
            bodyLabel.textColor = UIColor.black.withAlphaComponent(0.58)
            bodyLabel.numberOfLines = 1

            let advertiserLabel = UILabel()
            advertiserLabel.font = .systemFont(ofSize: 10, weight: .medium)
            advertiserLabel.textColor = UIColor.black.withAlphaComponent(0.46)
            advertiserLabel.numberOfLines = 1

            let textStack = UIStackView(arrangedSubviews: [headlineLabel, bodyLabel, advertiserLabel])
            textStack.axis = .vertical
            textStack.spacing = 2
            textStack.alignment = .fill
            textStack.translatesAutoresizingMaskIntoConstraints = false

            let callToActionButton = UIButton(type: .system)
            callToActionButton.titleLabel?.font = .systemFont(ofSize: 12, weight: .semibold)
            var callToActionConfiguration = UIButton.Configuration.filled()
            callToActionConfiguration.baseForegroundColor = UIColor(
                red: 22.0 / 255.0,
                green: 22.0 / 255.0,
                blue: 30.0 / 255.0,
                alpha: 1
            )
            callToActionConfiguration.baseBackgroundColor = UIColor(
                red: 122.0 / 255.0,
                green: 162.0 / 255.0,
                blue: 247.0 / 255.0,
                alpha: 1
            )
            callToActionConfiguration.cornerStyle = .small
            callToActionConfiguration.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 10, bottom: 5, trailing: 10)
            callToActionButton.configuration = callToActionConfiguration
            callToActionButton.clipsToBounds = true
            callToActionButton.isUserInteractionEnabled = false
            callToActionButton.translatesAutoresizingMaskIntoConstraints = false

            let row = UIStackView(arrangedSubviews: [adLabel, textStack, callToActionButton])
            row.axis = .horizontal
            row.alignment = .center
            row.spacing = 10
            row.translatesAutoresizingMaskIntoConstraints = false

            view.addSubview(row)
            NSLayoutConstraint.activate([
                row.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
                row.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
                row.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),
                row.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -10),
                adLabel.widthAnchor.constraint(equalToConstant: 32),
                adLabel.heightAnchor.constraint(equalToConstant: 24),
                callToActionButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 70)
            ])

            view.headlineView = headlineLabel
            view.bodyView = bodyLabel
            view.callToActionView = callToActionButton
            view.advertiserView = advertiserLabel

            self.nativeAdView = view
            self.headlineLabel = headlineLabel
            self.bodyLabel = bodyLabel
            self.callToActionButton = callToActionButton
            self.advertiserLabel = advertiserLabel
        }

        func loadIfPossible(adUnitID: String, into view: NativeAdView) {
            nativeAdView = view

            guard !adUnitID.isEmpty else {
                AppLogger.warning("Native ad load skipped because ad unit is empty", category: .ads)
                return
            }

            guard AdMobConsentManager.shared.canRequestAds else {
                scheduleRetry(adUnitID: adUnitID)
                return
            }

            guard loadedAdUnitID != adUnitID else {
                return
            }

            guard let rootController = AdMobRootViewControllerProvider.topViewController() else {
                AppLogger.warning("Native ad root view controller missing; scheduling retry", category: .ads)
                scheduleRetry(adUnitID: adUnitID)
                return
            }

            loadedAdUnitID = adUnitID
            retryWorkItem?.cancel()
            retryWorkItem = nil
            retryCount = 0

            let loader = AdLoader(
                adUnitID: adUnitID,
                rootViewController: rootController,
                adTypes: [.native],
                options: nil
            )
            loader.delegate = self
            adLoader = loader
            AppLogger.info("Native ad load requested", category: .ads, metadata: ["adUnit": adUnitID])
            loader.load(AdMobRequestFactory.makeRequest())
        }

        func adLoader(_ adLoader: AdLoader, didReceive nativeAd: NativeAd) {
            guard let view = nativeAdView else {
                return
            }

            nativeAd.rootViewController = AdMobRootViewControllerProvider.topViewController()
            headlineLabel?.text = nativeAd.headline ?? "Sponsored"
            bodyLabel?.text = nativeAd.body ?? nativeAd.advertiser ?? "Recommended"
            advertiserLabel?.text = nativeAd.advertiser
            advertiserLabel?.isHidden = nativeAd.advertiser == nil
            callToActionButton?.setTitle(nativeAd.callToAction ?? "Open", for: .normal)
            view.nativeAd = nativeAd
            AppLogger.info("Native ad loaded", category: .ads)
        }

        func adLoader(_ adLoader: AdLoader, didFailToReceiveAdWithError error: Error) {
            AppLogger.error(
                "Native ad failed to load",
                category: .ads,
                metadata: AdMobErrorMetadata.make(error: error, adUnitID: loadedAdUnitID)
            )
            loadedAdUnitID = ""
            scheduleRetry(adUnitID: adLoader.adUnitID)
        }

        private func scheduleRetry(adUnitID: String) {
            guard retryCount < 12,
                  !adUnitID.isEmpty else {
                return
            }
            retryWorkItem?.cancel()
            retryCount += 1
            let delay = min(30, retryCount * 2)
            let workItem = DispatchWorkItem { [weak self] in
                guard let self,
                      let view = self.nativeAdView else {
                    return
                }
                self.loadIfPossible(adUnitID: adUnitID, into: view)
            }
            retryWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(delay), execute: workItem)
        }
    }
}
#endif
