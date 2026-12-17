import Foundation

/// Ads run on iPhone and iPad only. On a Mac (the iPad app, "Designed for iPad") the app is paid
/// only: no banners, no full-screen ads and no ad for a Star. Stars come from purchases after the
/// free ones, and every free feature stays as on iPhone.
enum AdAvailability {
    static var isAllowed: Bool {
        isAllowed(isiOSAppOnMac: ProcessInfo.processInfo.isiOSAppOnMac,
                  arguments: ProcessInfo.processInfo.arguments)
    }

    /// Debug builds launched with `--taption-no-ads` or `--taption-seed-queue` hide ad slots so
    /// paid-only and screenshot capture screens can be checked on a simulator.
    static func isAllowed(isiOSAppOnMac: Bool, arguments: [String]) -> Bool {
        #if os(macOS)
        return false
        #else
        if isiOSAppOnMac { return false }
        #if DEBUG
        if arguments.contains("--taption-no-ads") || DebugQueueSeedLaunchOption.isPresent(in: arguments) {
            return false
        }
        #endif
        return true
        #endif
    }
}

enum AdGateDecision: String, Equatable {
    case allowed
    case unavailable
    case skipped
}

protocol AdGate: TaptionSaveGateAuthorizing {
    func requestSaveAuthorization(for state: TaptionPendingSaveState) async throws -> AdGateDecision
}

struct FakeAdGate: AdGate {
    func requestSaveAuthorization(for state: TaptionPendingSaveState) async throws -> AdGateDecision {
        .allowed
    }

    func authorizeFinalSave(for state: TaptionPendingSaveState) async throws -> Bool {
        try await requestSaveAuthorization(for: state) == .allowed
    }
}

struct AdMobRewardedSaveAdGate: AdGate {
    let configuration: AdMobRuntimeConfiguration

    init(configuration: AdMobRuntimeConfiguration = .current()) {
        self.configuration = configuration
    }

    func requestSaveAuthorization(for state: TaptionPendingSaveState) async throws -> AdGateDecision {
        guard !LifetimeUnlock.isActive, AdAvailability.isAllowed else {
            return .allowed
        }
        guard state.requiresRewardedAd else {
            AppLogger.info(
                "Rewarded save authorization skipped because flag is already cleared",
                category: .ads,
                metadata: ["id": state.id.uuidString]
            )
            return .allowed
        }

        #if canImport(GoogleMobileAds)
        AppLogger.info(
            "Rewarded save authorization requested",
            category: .ads,
            metadata: ["id": state.id.uuidString]
        )
        let showResult = await AdMobRewardedAdManager.shared.show(
            adUnitID: configuration.rewardedSaveAdUnitID
        )
        AppLogger.info(
            "Rewarded save authorization completed",
            category: .ads,
            metadata: [
                "id": state.id.uuidString,
                "result": showResult.rawValue
            ]
        )
        switch showResult {
        case .earnedReward:
            return .allowed
        case .closedWithoutReward:
            return .skipped
        case .unavailable:
            return .unavailable
        }
        #else
        AppLogger.warning("Rewarded save authorization unavailable because GoogleMobileAds is not linked", category: .ads)
        return .unavailable
        #endif
    }

    func authorizeFinalSave(for state: TaptionPendingSaveState) async throws -> Bool {
        try await requestSaveAuthorization(for: state) == .allowed
    }
}
