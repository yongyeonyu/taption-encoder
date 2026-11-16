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
final class AdMobConsentManager {
    static let shared = AdMobConsentManager()

    private(set) var canRequestAds = false
    private(set) var lastErrorDescription: String?

    private var didRequestConsentInfo = false
    private var didStartMobileAds = false
    private var isUpdatingConsentInfo = false
    private var isPresentingConsentForm = false
    private var shouldRetryConsentFormPresentation = false

    private init() {}

    func refreshConsentStatusIfNeeded() {
        guard !didRequestConsentInfo else {
            retryConsentFormPresentationIfNeeded()
            startMobileAdsIfAllowed()
            return
        }
        didRequestConsentInfo = true
        refreshConsentStatus()
    }

    func refreshConsentStatus() {
        #if canImport(UserMessagingPlatform)
        guard !isUpdatingConsentInfo else {
            return
        }
        isUpdatingConsentInfo = true
        lastErrorDescription = nil
        let parameters = RequestParameters()
        ConsentInformation.shared.requestConsentInfoUpdate(with: parameters) { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self else {
                    return
                }
                self.isUpdatingConsentInfo = false
                if let error {
                    self.lastErrorDescription = error.localizedDescription
                    // Keep the last known consent. Treating a failed update as consent would
                    // serve ads in the EEA/UK without a TCF signal.
                    self.canRequestAds = ConsentInformation.shared.canRequestAds
                    self.shouldRetryConsentFormPresentation = false
                    AppLogger.warning(
                        "AdMob consent update failed; continuing ad startup",
                        category: .ads,
                        metadata: ["error": error.localizedDescription]
                    )
                    self.startMobileAdsIfAllowed()
                    return
                }

                self.updateConsentState()
                self.startMobileAdsIfAllowed()
                await self.loadAndPresentConsentFormIfRequired()
                self.updateConsentState()
                self.startMobileAdsIfAllowed()
            }
        }
        #else
        canRequestAds = true
        startMobileAdsIfAllowed()
        #endif
    }

    func waitForMobileAdsStartup(timeoutSeconds: TimeInterval = 2.5) async -> Bool {
        refreshConsentStatusIfNeeded()
        let deadline = Date().addingTimeInterval(max(0, timeoutSeconds))
        let pollIntervalNanos: UInt64 = 100_000_000

        while Date() < deadline {
            if didStartMobileAds {
                return true
            }
            retryConsentFormPresentationIfNeeded()
            if canRequestAds {
                startMobileAdsIfAllowed()
                if didStartMobileAds {
                    return true
                }
            }
            do {
                try await Task.sleep(nanoseconds: pollIntervalNanos)
            } catch {
                break
            }
        }

        startMobileAdsIfAllowed()
        return didStartMobileAds
    }

    func presentPrivacyOptionsIfAvailable() async -> Bool {
        #if canImport(UserMessagingPlatform)
        refreshConsentStatusIfNeeded()
        do {
            try await ConsentForm.presentPrivacyOptionsForm(
                from: AdMobRootViewControllerProvider.topViewController()
            )
            updateConsentState()
            startMobileAdsIfAllowed()
            AppLogger.info("AdMob privacy options form presented", category: .ads)
            return true
        } catch {
            lastErrorDescription = error.localizedDescription
            AppLogger.warning(
                "AdMob privacy options form unavailable",
                category: .ads,
                metadata: ["error": error.localizedDescription]
            )
            return false
        }
        #else
        return false
        #endif
    }

    var privacyOptionsStatusText: String {
        #if canImport(UserMessagingPlatform)
        switch ConsentInformation.shared.privacyOptionsRequirementStatus {
        case .required:
            return "Required"
        case .notRequired:
            return "Not required"
        case .unknown:
            return "Checking"
        @unknown default:
            return "Checking"
        }
        #else
        return "Unavailable"
        #endif
    }

    var consentStatusText: String {
        #if canImport(UserMessagingPlatform)
        switch ConsentInformation.shared.consentStatus {
        case .required:
            return "Required"
        case .notRequired:
            return "Not required"
        case .obtained:
            return "Obtained"
        case .unknown:
            return "Checking"
        @unknown default:
            return "Checking"
        }
        #else
        return "Unavailable"
        #endif
    }

    private func loadAndPresentConsentFormIfRequired() async {
        #if canImport(UserMessagingPlatform)
        guard !isPresentingConsentForm else {
            return
        }
        if !canRequestAds,
           AdMobRootViewControllerProvider.topViewController() == nil {
            shouldRetryConsentFormPresentation = true
            AppLogger.warning("AdMob consent form root missing; will retry", category: .ads)
            return
        }

        isPresentingConsentForm = true
        defer { isPresentingConsentForm = false }

        do {
            try await ConsentForm.loadAndPresentIfRequired(
                from: AdMobRootViewControllerProvider.topViewController()
            )
            shouldRetryConsentFormPresentation = false
        } catch {
            lastErrorDescription = error.localizedDescription
            shouldRetryConsentFormPresentation = !ConsentInformation.shared.canRequestAds
            AppLogger.warning(
                "AdMob consent form presentation failed",
                category: .ads,
                metadata: [
                    "canRequestAds": "\(ConsentInformation.shared.canRequestAds)",
                    "error": error.localizedDescription
                ]
            )
        }
        #endif
    }

    private func retryConsentFormPresentationIfNeeded() {
        #if canImport(UserMessagingPlatform)
        guard shouldRetryConsentFormPresentation,
              !canRequestAds,
              !isPresentingConsentForm,
              AdMobRootViewControllerProvider.topViewController() != nil else {
            return
        }
        Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            await self.loadAndPresentConsentFormIfRequired()
            self.updateConsentState()
            self.startMobileAdsIfAllowed()
        }
        #endif
    }

    private func updateConsentState() {
        #if canImport(UserMessagingPlatform)
        canRequestAds = ConsentInformation.shared.canRequestAds
        #else
        canRequestAds = true
        #endif
    }

    private func startMobileAdsIfAllowed() {
        guard canRequestAds, !didStartMobileAds else {
            return
        }
        didStartMobileAds = true
        MobileAds.shared.start()
        AppLogger.info("AdMob SDK started after consent gate", category: .ads)
    }
}
#endif
