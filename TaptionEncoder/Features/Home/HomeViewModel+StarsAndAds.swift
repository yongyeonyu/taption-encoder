import Foundation

@MainActor
extension HomeViewModel {
    func refreshStarsIfNeeded() async {
        if !hasLoadedStarWallet {
            hasLoadedStarWallet = true
        }
        await refundInterruptedStarChargeIfNeeded()
        await settleOwedStarCredits()
        starWalletSnapshot = await environment.starWalletStore.currentSnapshot()
        applyFolderStarBudgetToCurrentBatchIfReady()
        await refreshRewardedAdState(startPollingIfNeeded: true)
    }

    func refreshRewardedAdState(startPollingIfNeeded: Bool) async {
        // Pro owners and Macs never see a Star ad, so don't load one or poll for it every second.
        guard !LifetimeUnlock.isActive, AdAvailability.isAllowed else {
            rewardedAdStatePollingTask?.cancel()
            rewardedAdStatePollingTask = nil
            rewardedAdPollingID = nil
            return
        }
        let nextState: AdLoadState
        if startPollingIfNeeded {
            nextState = await environment.starEarningService.prepareNextAd()
        } else {
            nextState = await environment.starEarningService.currentAdState()
        }
        applyRewardedAdState(nextState, startPollingIfNeeded: startPollingIfNeeded)
    }

    private func applyRewardedAdState(
        _ nextState: AdLoadState,
        startPollingIfNeeded: Bool
    ) {
        rewardedAdState = nextState
        if startPollingIfNeeded, nextState != .ready, !isWatchingStarAd, !LifetimeUnlock.isActive {
            startRewardedAdStatePolling()
        } else if nextState == .ready {
            rewardedAdStatePollingTask?.cancel()
            rewardedAdStatePollingTask = nil
            rewardedAdPollingID = nil
        }
    }

    private func startRewardedAdStatePolling() {
        rewardedAdStatePollingTask?.cancel()
        let operationID = UUID()
        rewardedAdPollingID = operationID
        let service = environment.starEarningService
        rewardedAdStatePollingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let state = await service.prepareNextAd()
                guard !Task.isCancelled,
                      let shouldContinue = self?.applyPolledAdState(state, operationID: operationID) else { return }
                if !shouldContinue { break }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
            self?.finishAdPolling(operationID: operationID)
        }
    }

    private func applyPolledAdState(_ state: AdLoadState, operationID: UUID) -> Bool {
        guard rewardedAdPollingID == operationID else { return false }
        // Assigning an unchanged value still publishes, so a Home that is waiting for an ad
        // would re-render every second for nothing.
        if rewardedAdState != state { rewardedAdState = state }
        return state != .ready && !isWatchingStarAd && !LifetimeUnlock.isActive
    }

    private func finishAdPolling(operationID: UUID) {
        guard rewardedAdPollingID == operationID else { return }
        rewardedAdPollingID = nil
        rewardedAdStatePollingTask = nil
    }

    func clearActiveStarCharge(for review: PreparedEncodingReview) {
        guard activeStarCharge?.planID == review.job.plan.id else {
            return
        }
        activeStarCharge = nil
    }

    func refundActiveStarChargeIfNeeded(for review: PreparedEncodingReview) {
        guard activeStarCharge?.planID == review.job.plan.id else {
            return
        }
        refundActiveStarCharge()
    }

    func refundActiveStarCharge() {
        guard let chargedSource = activeStarCharge else {
            return
        }
        // Owed first, charge cleared second: stopping between the two must not lose the Star.
        owedStarCredits.append(OwedStarCredit(kind: .refund, source: chargedSource.sourceName))
        activeStarCharge = nil
        Task { @MainActor [weak self] in
            await self?.settleOwedStarCredits()
        }
    }

    /// Writes the Stars the user is owed. One whose write still fails after its retries stays owed, also across
    /// launches, and is tried again the next time Stars are read, so a locked Keychain or a full disk does not
    /// cost the user the Star.
    func settleOwedStarCredits() async {
        for credit in owedStarCredits where !settlingStarCreditIDs.contains(credit.id) {
            settlingStarCreditIDs.insert(credit.id)
            let isPaid = await writeOwedStar(credit)
            settlingStarCreditIDs.remove(credit.id)
            if isPaid {
                owedStarCredits.removeAll { $0.id == credit.id }
            }
        }
    }

    private func writeOwedStar(_ credit: OwedStarCredit) async -> Bool {
        let wallet = environment.starWalletStore
        let metadata = ["kind": credit.kind.rawValue, "source": credit.source]
        do {
            starWalletSnapshot = try await StarCreditRetry.run {
                switch credit.kind {
                case .refund: return try await wallet.refundStar(source: credit.source)
                case .adReward: return try await wallet.earnStar(source: credit.source)
                }
            }
            AppLogger.info(
                "Owed Star written",
                category: .encoding,
                metadata: metadata.merging(["balance": "\(starWalletSnapshot.balance)"]) { $1 }
            )
            return true
        } catch {
            AppLogger.error(
                "Owed Star could not be written; kept for the next attempt",
                category: .encoding,
                metadata: metadata.merging(["error": error.localizedDescription]) { $1 }
            )
            return false
        }
    }

    /// A conversion that was charged and then ended with the app, by a crash or because the system stopped it,
    /// gets its Star back. If its video was finished and still waits to be saved, the Star was well spent.
    private func refundInterruptedStarChargeIfNeeded() async {
        guard let charge = interruptedStarCharge else {
            return
        }
        interruptedStarCharge = nil
        let waiting = (try? await environment.pendingSaveStore.loadPendingStates()) ?? []
        if activeStarCharge == nil {
            environment.starChargeJournal.activeCharge = nil
        }
        guard !waiting.contains(where: { $0.planID == charge.planID }) else {
            return
        }
        AppLogger.warning(
            "A conversion ended with the app; its Star is refunded",
            category: .encoding,
            metadata: ["source": charge.sourceName, "plan": charge.planID.uuidString]
        )
        owedStarCredits.append(OwedStarCredit(kind: .refund, source: charge.sourceName))
    }

    func watchAdForStar() {
        guard !LifetimeUnlock.isActive else {
            AppLogger.info("Watch ad ignored because the lifetime unlock is owned", category: .ads)
            return
        }
        guard AdAvailability.isAllowed else {
            AppLogger.info("Watch ad ignored because this device runs without ads", category: .ads)
            return
        }
        guard !state.isBusy, !isStartingEncoding else {
            AppLogger.info("Watch ad ignored because state is busy", category: .ads)
            return
        }
        guard !isWatchingStarAd else {
            return
        }

        Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            await handleRewardedAdButtonTap()
        }
    }

    private func handleRewardedAdButtonTap() async {
        guard !state.isBusy, !isStartingEncoding else {
            return
        }
        guard !isWatchingStarAd else {
            return
        }

        guard rewardedAdState == .ready else {
            AppLogger.info(
                "Rewarded ad requested while ad is not ready; continuing preload",
                category: .ads,
                metadata: ["state": rewardedAdState.rawValue]
            )
            let nextState: AdLoadState
            if rewardedAdState == .unavailable {
                nextState = await environment.starEarningService.retryNextAdNow()
            } else {
                nextState = await environment.starEarningService.prepareNextAd()
            }
            applyRewardedAdState(nextState, startPollingIfNeeded: true)
            return
        }

        if let job = pendingSaveJobRequiringRewardedAd {
            await watchAdForPendingSave(job)
            return
        }

        await watchAdAndEarnStar()
    }

    private func watchAdAndEarnStar() async {
        isWatchingStarAd = true
        AppLogger.info("Watch ad for star requested", category: .ads)

        do {
            let result = try await environment.starEarningService.watchAdAndEarnStar()
            starWalletSnapshot = result.snapshot
            isWatchingStarAd = false
            await refreshRewardedAdState(startPollingIfNeeded: true)

            guard result.adResult == .earnedReward else {
                selectAfterStarURL = nil
                return
            }

            AppLogger.info(
                "Star rewarded ad completed",
                category: .ads,
                metadata: ["balance": "\(result.snapshot.balance)"]
            )
            applyFolderStarBudgetToCurrentBatchIfReady()
            selectVideoAfterStarEarned()

            if shouldAutoResumeBatchAfterStarEarn,
               let review = state.preparedEncodingReview,
               canStartEncodingNow {
                shouldAutoResumeBatchAfterStarEarn = false
                requestEncodingStart(
                    for: review,
                    autoResumeAfterStarEarn: true
                )
            }
        } catch {
            isWatchingStarAd = false
            selectAfterStarURL = nil
            if error is StarEarningRewardNotSaved {
                // The ad was watched; the Star is written the next time Stars are read.
                owedStarCredits.append(OwedStarCredit(kind: .adReward, source: StarEarningRewardNotSaved.source))
            }
            AppLogger.error(
                "Watch ad for star failed",
                category: .ads,
                metadata: ["error": error.localizedDescription]
            )
            await refreshRewardedAdState(startPollingIfNeeded: true)
        }
    }

    private var pendingSaveJobRequiringRewardedAd: PendingSaveJob? {
        if let job = state.pendingSaveJob,
           job.state.requiresRewardedAd {
            return job
        }
        if case .failed = state {
            return pendingSaveQueue.first { $0.state.requiresRewardedAd }
        }
        return nil
    }

    private func watchAdForPendingSave(_ job: PendingSaveJob) async {
        isWatchingStarAd = true
        AppLogger.info(
            "Watch ad for pending save requested",
            category: .ads,
            metadata: [
                "source": job.sourceName,
                "id": job.state.id.uuidString
            ]
        )

        let result = await environment.rewardedAdProvider.showRewardedAd()
        isWatchingStarAd = false

        switch result {
        case .earnedReward:
            do {
                let authorizedJob = try await clearRewardedAdRequirement(
                    for: job,
                    rewardedAdCompleted: true
                )
                AppLogger.info(
                    "Pending save rewarded ad completed",
                    category: .ads,
                    metadata: [
                        "source": authorizedJob.sourceName,
                        "id": authorizedJob.state.id.uuidString
                    ]
                )
                await refreshRewardedAdState(startPollingIfNeeded: true)
                requestSaveDestinationIfNeeded(for: authorizedJob)
            } catch {
                AppLogger.error(
                    "Pending save rewarded ad completion failed",
                    category: .ads,
                    metadata: [
                        "source": job.sourceName,
                        "error": error.localizedDescription
                    ]
                )
                pausePendingSaveForRewardedAd(job)
                await refreshRewardedAdState(startPollingIfNeeded: true)
            }
        case .closedWithoutReward:
            AppLogger.warning(
                "Pending save rewarded ad closed without reward",
                category: .ads,
                metadata: ["source": job.sourceName]
            )
            pausePendingSaveForRewardedAd(job)
            await refreshRewardedAdState(startPollingIfNeeded: true)
        case .unavailable:
            AppLogger.warning(
                "Pending save rewarded ad unavailable",
                category: .ads,
                metadata: ["source": job.sourceName]
            )
            rewardedAdState = .unavailable
            pausePendingSaveForRewardedAd(job)
            await refreshRewardedAdState(startPollingIfNeeded: true)
        }
    }
}
