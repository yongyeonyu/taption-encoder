import Foundation
import Photos
import UIKit
import UniformTypeIdentifiers

@MainActor
extension HomeViewModel {
    var progressDetailText: String {
        switch state {
        case .readyToStart, .encoding:
            return "\(backgroundSummary) \(state.detail)"
        default:
            return state.detail
        }
    }

    var outputSummary: String {
        "\(selectedOutput.summary) / same folder + \(environment.configuration.outputSuffix)"
    }

    var selectedVideoCodecText: String {
        String(localized: "Video: \(selectedOutput.videoCodec.displayName)")
    }

    var selectedAudioCodecText: String {
        String(localized: "Audio: \(selectedOutput.audioCodec.displayName)")
    }

    var selectedEncodingOptimizationTitle: String {
        selectedOutput.optimizationProfile.menuTitle
    }

    var selectedEncodingOptimizationDetail: String {
        selectedOutput.optimizationProfile.detailText
    }

    var outputCodecOptions: [TaptionVideoCodec] {
        TaptionOutputSelection.videoCodecOptions
    }

    var outputAudioCodecOptions: [TaptionAudioCodec] {
        TaptionOutputSelection.audioCodecOptions
    }

    var outputContainerOptions: [TaptionVideoContainer] {
        TaptionOutputSelection.containerOptions
    }

    var outputResolutionOptions: [TaptionOutputResolutionPreset] {
        let asset = selectedAssetForOutputConfiguration
        let supported = TaptionOutputSelection.resolutionOptions.filter { resolutionPresetIsAvailable($0, for: asset) }
        let unsupported = TaptionOutputSelection.resolutionOptions.filter { !resolutionPresetIsAvailable($0, for: asset) }
        return supported + unsupported
    }

    var selectedOutputTargetSizeText: String {
        let value = selectedOutput.normalizedTargetSizeMB(for: selectedAssetForOutputConfiguration)
        return "\(Int(value.rounded())) MB"
    }

    var selectedResolutionAspectRatioText: String {
        let sourceSize = selectedAssetForOutputConfiguration?.videoTrack?.displaySize
        // Show the shape of the frame that will actually be written, so a fit/fill/stretch difference is visible
        // before the file is encoded.
        let size = selectedOutput.resolutionPreset.standardSize(for: sourceSize) ?? sourceSize
        guard let size, size.width > 0, size.height > 0 else {
            return "--"
        }

        let divisor = greatestCommonDivisor(size.width, size.height)
        return "\(size.width / divisor):\(size.height / divisor)"
    }

    var outputTargetSizeRangeMB: ClosedRange<Double> {
        selectedOutput.targetSizeRangeMB(for: selectedAssetForOutputConfiguration)
    }

    var selectedOutputTargetSizeValueMB: Double {
        selectedOutput.normalizedTargetSizeMB(for: selectedAssetForOutputConfiguration)
    }

    var outputSizeDisplayText: String {
        if let encodedOutputSizeText {
            return encodedOutputSizeText
        }
        if selectedOutput.sizePreset != .manual {
            return selectedOutput.sizePreset.menuTitle
        }
        return selectedOutputTargetSizeText
    }

    var outputSizeSecondaryText: String? {
        if outputSizeShowsWarning {
            return String(localized: "Low Space")
        }
        if encodedOutputSizeText != nil {
            return String(localized: "Encoded")
        }
        if selectedOutput.sizePreset != .manual {
            return "~\(selectedOutputTargetSizeText)"
        }
        return nil
    }

    var outputSizeShowsWarning: Bool {
        currentStorageIssue != nil
    }

    var outputSizeStatusMessage: String? {
        if let issue = currentStorageIssue {
            return storageWarningMessage(
                requiredBytes: issue.requiredBytes,
                availableBytes: issue.availableBytes
            )
        }
        if let encodedOutputSizeText {
            return String(localized: "Encoded output: \(encodedOutputSizeText).")
        }
        if selectedOutput.sizePreset == .manual, !canUseManualOutputSize {
            return String(localized: "Manual size needs a known video length. The source quality is kept.")
        }
        return String(localized: "Estimated output: \(selectedOutputTargetSizeText).")
    }

    var selectedOutputStatusText: String {
        selectedOutput.implementationState.shortDisplayName
    }

    var selectedVideoOutputStatusText: String {
        selectedOutput.videoImplementationState.shortDisplayName
    }

    var selectedAudioOutputStatusText: String {
        selectedOutput.audioImplementationState.shortDisplayName
    }

    var canChangeOutputSelection: Bool {
        !state.isBusy && pendingSaveQueue.isEmpty
    }

    /// A requested size needs the video's length to become a bitrate. Without it the request would
    /// be ignored silently, so the manual size is not offered for such a video.
    var canUseManualOutputSize: Bool {
        guard let asset = selectedAssetForOutputConfiguration else {
            return true
        }
        guard let duration = asset.duration else {
            return false
        }
        return duration.isFinite && duration > 0
    }

    var canChangeOutputSizeSelection: Bool {
        pendingSaveQueue.isEmpty
            && (!state.isBusy || isRefreshingPreparedSourceForOutputChange)
    }

    var encoderPathTitle: String {
        if let output = state.completedTemporaryOutput {
            return codecPathTitle(mode: output.usedEncoderMode)
        }
        if case .completed = state {
            return String(localized: "Codec Path: Complete")
        }
        return String(localized: "Codec Path: Automatic")
    }

    var encoderPathDetail: String {
        if let output = state.completedTemporaryOutput {
            return codecPathDetail(mode: output.usedEncoderMode, backend: output.usedBackend)
        }
        return String(localized: "The app checks this device and automatically uses hardware first, then software fallback when needed.")
    }

    var encoderPathSystemImage: String {
        if let output = state.completedTemporaryOutput {
            switch output.usedEncoderMode {
            case .hardware:
                return "cpu"
            case .software:
                return "gearshape.2"
            case .automatic:
                return "wand.and.stars"
            }
        }
        return "wand.and.stars"
    }

    var backgroundSummary: String {
        HomeBackgroundReliabilityPresenter.message(
            currentOSMajorVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
            backgroundEncodingMinimumMajorVersion: environment.configuration.backgroundEncodingMinimumMajorVersion,
            liveActivitiesEnabled: environment.liveActivityCoordinator.areActivitiesEnabled
        )
    }

    var showsWatchAdToSaveAction: Bool {
        guard !LifetimeUnlock.isActive else {
            return false
        }
        return state.pendingSaveJob?.state.requiresRewardedAd == true
    }

    var showsSaveAction: Bool {
        if showsWatchAdToSaveAction {
            return false
        }
        if state.completedTemporaryOutput != nil || state.pendingSaveJob != nil {
            return true
        }
        if case .completed = state,
           !pendingSaveQueue.isEmpty {
            return true
        }
        return false
    }

    var saveActionTitle: String {
        if case .completed = state,
           !pendingSaveQueue.isEmpty {
            return String(localized: "Save Next")
        }
        return String(localized: "Save")
    }

    var bannerAdUnitID: String {
        environment.bannerAdProvider.bannerAdUnitID
    }

    private var currentStorageIssue: StorageIssue? {
        if case .storageBlocked(let issue) = state {
            return issue
        }
        return nil
    }

    private var encodedOutputSizeText: String? {
        currentEncodedOutputSizeBytes.map(formattedByteCount)
    }

    private var currentEncodedOutputSizeBytes: Int64? {
        if case .completed(let output) = state,
           let fileSizeBytes = output.fileSizeBytes {
            return fileSizeBytes
        }

        let pendingState = state.pendingSaveJob?.state
            ?? state.completedTemporaryOutput?.pendingSaveState
            ?? pendingSaveRecoveryJob?.state
        guard let pendingState else {
            return nil
        }
        return fileSizeInBytes(at: pendingState.temporaryOutputURL)
    }

    func outputCodecMenuTitle(_ codec: TaptionVideoCodec) -> String {
        "\(codec.displayName) - \(outputCodecStatusText(codec))"
    }

    func outputAudioCodecMenuTitle(_ codec: TaptionAudioCodec) -> String {
        "\(codec.displayName) - \(outputAudioCodecStatusText(codec))"
    }

    func outputContainerMenuTitle(_ container: TaptionVideoContainer) -> String {
        container.defaultFileExtension.uppercased()
    }

    func outputResolutionMenuTitle(_ preset: TaptionOutputResolutionPreset) -> String {
        guard preset != .source,
              let size = preset.standardSize(
                for: selectedAssetForOutputConfiguration?.videoTrack?.displaySize
              ) else {
            return preset.menuTitle
        }
        let sizeText = "\(size.width)x\(size.height)"
        if resolutionPresetUpscales(preset) {
            return "\(preset.menuTitle) · \(sizeText) · Upscale"
        }
        return "\(preset.menuTitle) · \(sizeText)"
    }

    func outputSizeMenuTitle(_ preset: TaptionOutputSizePreset) -> String {
        preset.menuTitle
    }

    private func outputCodecStatusText(_ codec: TaptionVideoCodec) -> String {
        TaptionCodecOutputCatalog.implementationState(
            videoCodec: codec,
            container: selectedOutput.container
        ).shortDisplayName
    }

    private func outputAudioCodecStatusText(_ codec: TaptionAudioCodec) -> String {
        TaptionAudioCodecOutputCatalog.implementationState(
            audioCodec: codec,
            container: selectedOutput.container
        ).shortDisplayName
    }

    private func outputContainerStatusText(_ container: TaptionVideoContainer) -> String {
        let videoState = TaptionCodecOutputCatalog.implementationState(
            videoCodec: selectedOutput.videoCodec,
            container: container
        )
        let audioState = TaptionAudioCodecOutputCatalog.implementationState(
            audioCodec: selectedOutput.audioCodec,
            container: container
        )
        if videoState == audioState {
            return videoState.shortDisplayName
        }
        return "\(videoState.shortDisplayName) / \(audioState.shortDisplayName)"
    }

    func outputContainerIsAvailableNow(_ container: TaptionVideoContainer) -> Bool {
        let videoState = TaptionCodecOutputCatalog.implementationState(
            videoCodec: selectedOutput.videoCodec,
            container: container
        )
        let audioState = TaptionAudioCodecOutputCatalog.implementationState(
            audioCodec: selectedOutput.audioCodec,
            container: container
        )
        return videoState == .implemented && audioState == .implemented
    }

    func resolutionPresetIsAvailable(
        _ preset: TaptionOutputResolutionPreset,
        for asset: TaptionVideoAsset? = nil
    ) -> Bool {
        // Every standard preset is now reachable. Refusing the presets that were larger than the source hid the
        // only way to turn an odd-sized video into 1080p or 4K, and the encoder can enlarge a picture perfectly
        // well. `resolutionPresetUpscales` marks the ones that enlarge so the menu can say so.
        true
    }

    func resolutionPresetUpscales(
        _ preset: TaptionOutputResolutionPreset,
        for asset: TaptionVideoAsset? = nil
    ) -> Bool {
        preset.upscales(sourceSize: (asset ?? selectedAssetForOutputConfiguration)?.videoTrack?.displaySize)
    }

    var selectedScaleMode: TaptionVideoScaleMode {
        selectedOutput.scaleMode
    }

    var selectedScaleModeDetail: String {
        selectedOutput.scaleMode.detailText
    }

    /// The fit/fill/stretch choice only exists when the target frame has a different shape than the source.
    var showsScaleModeControl: Bool {
        selectedOutput.resolutionPreset.needsScaleModeChoice(
            for: selectedAssetForOutputConfiguration?.videoTrack?.displaySize
        )
    }

    var selectedOutputFrameSizeText: String? {
        guard let size = selectedOutput.resolutionPreset.standardSize(
            for: selectedAssetForOutputConfiguration?.videoTrack?.displaySize
        ) else {
            return nil
        }
        return "\(size.width)x\(size.height)"
    }

    private func greatestCommonDivisor(_ lhs: Int, _ rhs: Int) -> Int {
        var a = abs(lhs)
        var b = abs(rhs)
        while b != 0 {
            let remainder = a % b
            a = b
            b = remainder
        }
        return max(a, 1)
    }
}
