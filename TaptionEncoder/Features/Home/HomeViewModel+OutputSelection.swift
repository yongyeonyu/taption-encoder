import Foundation

@MainActor
extension HomeViewModel {
    func selectOutputCodec(_ codec: TaptionVideoCodec) {
        guard canChangeOutputSelection else {
            AppLogger.warning(
                "Output codec change ignored while flow is busy",
                category: .ui,
                metadata: ["codec": codec.rawValue]
            )
            return
        }
        guard selectedOutput.videoCodec != codec else {
            return
        }

        selectedOutput.videoCodec = codec
        AppLogger.info(
            "Output codec selected",
            category: .ui,
            metadata: [
                "codec": codec.rawValue,
                "state": selectedOutput.implementationState.rawValue
            ]
        )
        refreshPreparedSourceAfterOutputChange()
    }

    func selectOutputAudioCodec(_ codec: TaptionAudioCodec) {
        guard canChangeOutputSelection else {
            AppLogger.warning(
                "Output audio codec change ignored while flow is busy",
                category: .ui,
                metadata: ["codec": codec.rawValue]
            )
            return
        }
        guard selectedOutput.audioCodec != codec else {
            return
        }

        selectedOutput.audioCodec = codec
        AppLogger.info(
            "Output audio codec selected",
            category: .ui,
            metadata: [
                "codec": codec.rawValue,
                "state": selectedOutput.audioImplementationState.rawValue
            ]
        )
        refreshPreparedSourceAfterOutputChange()
    }

    func selectOutputContainer(_ container: TaptionVideoContainer) {
        guard canChangeOutputSelection else {
            AppLogger.warning(
                "Output container change ignored while flow is busy",
                category: .ui,
                metadata: ["container": container.rawValue]
            )
            return
        }
        guard selectedOutput.container != container else {
            return
        }

        selectedOutput.container = container
        AppLogger.info(
            "Output container selected",
            category: .ui,
            metadata: [
                "container": container.rawValue,
                "state": selectedOutput.implementationState.rawValue
            ]
        )
        refreshPreparedSourceAfterOutputChange()
    }

    func selectOutputResolution(_ preset: TaptionOutputResolutionPreset) {
        guard canChangeOutputSelection else {
            AppLogger.warning(
                "Output resolution change ignored while flow is busy",
                category: .ui,
                metadata: ["resolution": preset.rawValue]
            )
            return
        }
        guard resolutionPresetIsAvailable(preset, for: selectedAssetForOutputConfiguration) else {
            return
        }
        guard selectedOutput.resolutionPreset != preset else {
            return
        }

        selectedOutput.resolutionPreset = preset
        AppLogger.info(
            "Output resolution selected",
            category: .ui,
            metadata: ["resolution": preset.rawValue]
        )
        refreshPreparedSourceAfterOutputChange()
    }

    func selectOutputSize(_ preset: TaptionOutputSizePreset) {
        guard canChangeOutputSizeSelection else {
            AppLogger.warning(
                "Output size change ignored while flow is busy",
                category: .ui,
                metadata: ["size": preset.rawValue]
            )
            return
        }
        guard selectedOutput.sizePreset != preset else {
            return
        }
        guard preset != .manual || canUseManualOutputSize else {
            AppLogger.info("Manual output size ignored because the video length is unknown", category: .ui)
            return
        }

        selectedOutput.sizePreset = preset
        if preset == .manual, selectedOutput.targetSizeMB == nil {
            selectedOutput.targetSizeMB = selectedOutput.normalizedTargetSizeMB(
                for: selectedAssetForOutputConfiguration
            )
        }
        AppLogger.info(
            "Output size selected",
            category: .ui,
            metadata: ["size": preset.rawValue]
        )
        refreshPreparedSourceAfterOutputChange()
    }

    func updateOutputTargetSizeMB(_ value: Double) {
        guard value.isFinite else { return }
        guard canChangeOutputSizeSelection, canUseManualOutputSize else {
            return
        }

        let clamped = min(max(value, outputTargetSizeRangeMB.lowerBound), outputTargetSizeRangeMB.upperBound)
        guard selectedOutput.targetSizeMB != clamped || selectedOutput.sizePreset != .manual else {
            return
        }

        selectedOutput.sizePreset = .manual
        selectedOutput.targetSizeMB = clamped
        AppLogger.info(
            "Output target size updated",
            category: .ui,
            metadata: ["targetMB": String(Int(clamped.rounded()))]
        )
        refreshPreparedSourceAfterOutputChange()
    }

    func selectEncodingOptimizationProfile(_ profile: TaptionEncodingOptimizationProfile) {
        guard selectedOutput.optimizationProfile != profile else {
            return
        }

        selectedOutput.optimizationProfile = profile
        AppLogger.info(
            "Encoding optimization profile selected",
            category: .ui,
            metadata: ["profile": profile.rawValue]
        )
        // The profile applies to the next encode, so it may change at any time. Re-preparing the
        // source is only safe when no finished output is waiting to be saved: it would replace
        // the pending-save screen and strand the encoded file.
        guard canChangeOutputSelection,
              state.pendingSaveJob == nil,
              state.completedTemporaryOutput == nil else {
            return
        }
        refreshPreparedSourceAfterOutputChange()
    }

    #if DEBUG
    func applyDebugEncodingOptimizationProfileIfRequested() {
        guard let requestedProfile = ProcessInfo.processInfo.environment["TAPTION_CODEC_PROBE_PROFILE"]
            ?? ProcessInfo.processInfo.environment["TAPTION_ENCODING_OPTIMIZATION_PROFILE"],
              let profile = TaptionEncodingOptimizationProfile.fromDebugString(requestedProfile) else {
            return
        }

        selectEncodingOptimizationProfile(profile)
        AppLogger.info(
            "Debug encoding optimization profile applied",
            category: .encoding,
            metadata: ["profile": profile.rawValue]
        )
    }
    #endif

    func selectScaleMode(_ mode: TaptionVideoScaleMode) {
        guard canChangeOutputSelection,
              selectedOutput.scaleMode != mode else {
            return
        }

        selectedOutput.scaleMode = mode
        AppLogger.info(
            "Output scale mode selected",
            category: .ui,
            metadata: ["scaleMode": mode.rawValue]
        )
        refreshPreparedSourceAfterOutputChange()
    }
}
