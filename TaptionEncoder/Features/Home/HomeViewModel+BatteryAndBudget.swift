import Foundation
import UIKit

@MainActor
extension HomeViewModel {
    func dismissBatteryEncodingAlert() {
        batteryEncodingAlert = nil
    }

    func observeBatteryPowerChanges() {
        let center = NotificationCenter.default
        batteryObservationTokens = [
            UIDevice.batteryLevelDidChangeNotification,
            UIDevice.batteryStateDidChangeNotification
        ].map { name in
            center.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.captureDeferredBatteryStopIfNeeded()
                }
            }
        }
    }

    func currentBatteryEncodingBlockReason() -> BatteryEncodingBlockReason? {
        BatteryEncodingGate.blockReason(
            settings: batterySettingsProvider(),
            snapshot: batteryPowerMonitor.currentSnapshot
        )
    }

    func blockEncodingStart(
        for review: PreparedEncodingReview,
        reason: BatteryEncodingBlockReason
    ) {
        AppLogger.warning(
            "Encoding start blocked by battery settings",
            category: .encoding,
            metadata: [
                "name": review.source.displayName,
                "reason": reason.alertMessage
            ]
        )
        batteryEncodingAlert = BatteryEncodingAlert(
            title: reason.alertTitle,
            message: reason.alertMessage
        )
        activeTask = nil
        state = .readyToStart(review)
    }

    func captureDeferredBatteryStopIfNeeded() {
        guard folderBatch != nil,
              deferredBatteryStopReason == nil,
              state.isBusy,
              let reason = currentBatteryEncodingBlockReason() else {
            return
        }

        deferredBatteryStopReason = reason
        AppLogger.warning(
            "Folder batch will stop after current item due to battery settings",
            category: .encoding,
            metadata: ["reason": reason.batchStopMessage]
        )
    }

    var estimatedStartStarCost: Int {
        guard let review = state.preparedEncodingReview,
              review.videoInfo.isRouteEncodable else {
            return 0
        }
        return estimatedStartStarCost(for: review)
    }

    var estimatedStartStarShortage: Int {
        startStarShortage(
            required: estimatedStartStarCost,
            available: starWalletSnapshot.balance
        )
    }

    var shouldPromptForMultiFileEncodingMode: Bool {
        guard let folderBatch,
              folderBatch.sourceKind == .files,
              folderBatch.convertTargetCount > 1,
              !hasConfirmedSeparateMultiFileEncoding else {
            return false
        }
        return true
    }

    func estimatedStartStarCost(for review: PreparedEncodingReview) -> Int {
        guard !LifetimeUnlock.isActive, review.videoInfo.isRouteEncodable else {
            return 0
        }
        guard let folderBatch else {
            return 1
        }
        return max(folderBatch.convertTargetCount, 1)
    }

    func startStarShortage(required: Int, available: Int) -> Int {
        max(required - available, 0)
    }

    func blockEncodingStartForInsufficientStars(
        review: PreparedEncodingReview,
        requiredStarCount: Int,
        availableStarCount: Int
    ) {
        AppLogger.info(
            "Start encoding ignored because stars are insufficient",
            category: .encoding,
            metadata: [
                "name": review.source.displayName,
                "required": "\(requiredStarCount)",
                "available": "\(availableStarCount)",
                "shortage": "\(startStarShortage(required: requiredStarCount, available: availableStarCount))"
            ]
        )
        activeStarCharge = nil
        shouldAutoResumeBatchAfterStarEarn = false
        activeTask = nil
        state = .readyToStart(review)
    }

    func resetMultiFileEncodingDecision() {
        multiFileEncodingPrompt = nil
        hasConfirmedSeparateMultiFileEncoding = false
    }

    func applyFolderStarBudgetToCurrentBatchIfReady() {
        guard hasLoadedStarWallet,
              !state.isBusy,
              let batch = folderBatch else {
            return
        }
        folderBatch = applyFolderStarBudget(to: batch)
    }

    func applyFolderStarBudget(to batch: FolderEncodingBatch) -> FolderEncodingBatch {
        guard hasLoadedStarWallet else {
            return batch
        }

        var remainingStarSlots = LifetimeUnlock.isActive ? Int.max : max(starWalletSnapshot.balance, 0)
        var updatedBatch = batch
        for url in updatedBatch.fileURLs {
            var item = updatedBatch.itemStates[url] ?? .queued
            // Done items keep their result and take no Star slot.
            guard !item.isFinished else {
                continue
            }
            guard item.videoInfo != nil || item.asset != nil else {
                updatedBatch.itemStates[url] = item
                continue
            }

            guard item.isRouteEncodable else {
                item.isEnabled = false
                item.isStarLimited = false
                updatedBatch.itemStates[url] = item
                continue
            }

            if remainingStarSlots > 0 {
                remainingStarSlots -= 1
                item.isEnabled = true
                item.isStarLimited = false
                if item.statusText == String(localized: "Need Stars") {
                    item.statusText = item.isActive ? (item.videoInfo?.readinessStatusText ?? String(localized: "Ready")) : String(localized: "Queued")
                    item.detailText = item.isActive
                        ? item.videoInfo?.readinessDetailText
                        : folderQueuedDetailText(for: item)
                }
            } else {
                item.progress = nil
                item.isActive = false
                item.isEnabled = false
                item.isStarLimited = true
                item.statusText = String(localized: "Need Stars")
                item.detailText = String(localized: "Move this video higher in the queue or add Stars to include it.")
            }
            updatedBatch.itemStates[url] = item
        }

        updatedBatch.currentIndex = firstQueueIndex(for: updatedBatch)
        return updatedBatch
    }

    func folderQueuedDetailText(for item: BatchItemRuntime) -> String? {
        guard let info = item.videoInfo else {
            return item.detailText
        }
        return "\(info.codecPathTitle). Ready to encode."
    }

    func queueSelectableURL(in batch: FolderEncodingBatch) -> URL? {
        batch.fileURLs.first { url in
            let item = batch.itemStates[url]
            return item?.isStarLimited != true
                && (item?.isEnabled != false || item?.isPreviewable == true)
        } ?? batch.fileURLs.first
    }

    func formattedStarDelta(_ delta: Int) -> String {
        let absoluteValue = abs(delta)
        let sign = delta < 0 ? "-" : "+"
        let noun = absoluteValue == 1 ? "Star" : "Stars"
        return "\(sign)\(absoluteValue) \(noun)"
    }
}
