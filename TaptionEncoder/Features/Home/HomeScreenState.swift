import Foundation

enum HomeSourceKind: String, Equatable {
    case files = "Files"
    case folder = "Folder"
    case photos = "Photos"
}

struct HomeSelectedSource: Identifiable, Equatable {
    var id: UUID
    var kind: HomeSourceKind
    var displayName: String
    var url: URL

    init(
        id: UUID = UUID(),
        kind: HomeSourceKind,
        displayName: String,
        url: URL
    ) {
        self.id = id
        self.kind = kind
        self.displayName = displayName
        self.url = url
    }
}

struct StorageIssue: Equatable {
    var requiredBytes: Int64
    var availableBytes: Int64?
    var message: String
}

struct LoadedVideoInfo: Equatable {
    var fileName: String
    var inputSummary: String
    var resolution: String
    var frameRate: String
    var duration: String
    var audio: String
    var audioPathTitle: String = "Audio Path"
    var audioPathDetail: String = "Audio route has not been inspected yet."
    var audioOutputSummary: String = "Source"
    var fileSize: String
    var inputSupportTitle: String
    var inputSupportDetail: String
    var isInputSupportedNow: Bool
    var codecPathTitle: String
    var codecPathDetail: String
    var outputSummary: String
    var outputName: String
    var isRouteEncodable: Bool

    var readinessStatusText: String {
        if isRouteEncodable {
            return String(localized: "Ready")
        }
        return String(localized: "Not supported yet")
    }

    var readinessDetailText: String {
        if isRouteEncodable {
            return String(localized: "Ready to encode.")
        }
        if !isInputSupportedNow {
            return String(localized: "Not supported yet. \(inputSupportDetail)")
        }
        return String(localized: "Not supported yet. \(codecPathDetail)")
    }

    var codecPathBadge: String {
        switch codecPathTitle {
        case "Path HW":
            return "HW"
        case "Path SW":
            return "SW"
        case "Path HW/SW":
            return "HW/SW"
        case "Path SW Plan Ready":
            return "SW Plan"
        case "Path SW Blocked":
            return "SW Blocked"
        case "Path Planned":
            return "Planned"
        case "Path Unsupported":
            return "Unsupported"
        default:
            return codecPathTitle.replacingOccurrences(of: "Path ", with: "")
        }
    }

    var audioPathBadge: String {
        switch audioPathTitle {
        case "Audio Copy":
            return "Copy"
        case "Audio HW":
            return "HW"
        case "Audio SW":
            return "SW"
        case "Audio Blocked":
            return "Blocked"
        case "Audio Unsupported":
            return "Unsupported"
        case "No Audio":
            return "None"
        default:
            return audioPathTitle.replacingOccurrences(of: "Audio ", with: "")
        }
    }

    /// What the screen shows. `codecPathBadge` stays the English value the support checks switch on;
    /// "HW" and "SW" stay as they are because they are the names of the paths.
    var codecPathBadgeDisplay: String {
        switch codecPathBadge {
        case "SW Plan": return String(localized: "SW Plan")
        case "SW Blocked": return String(localized: "SW Blocked")
        case "Planned": return String(localized: "Planned")
        case "Unsupported": return String(localized: "Unsupported")
        default: return codecPathBadge
        }
    }

    var audioPathBadgeDisplay: String {
        switch audioPathBadge {
        case "Copy": return String(localized: "Copy")
        case "Blocked": return String(localized: "Blocked")
        case "Unsupported": return String(localized: "Unsupported")
        case "None": return String(localized: "None")
        default: return audioPathBadge
        }
    }

    var isInputSupportedForCurrentBuild: Bool {
        isInputSupportedNow
    }

    var isCodecPathSupportedForCurrentBuild: Bool {
        switch codecPathBadge {
        case "HW", "SW", "HW/SW":
            return true
        default:
            return false
        }
    }

    var isAudioPathSupportedForCurrentBuild: Bool {
        switch audioPathBadge {
        case "HW", "SW", "Copy", "None":
            return true
        default:
            return false
        }
    }
}

struct LoadedAudioPathInfo: Equatable {
    var title: String
    var detail: String
    var outputSummary: String

    static func make(
        firstAudioTrack: TaptionAudioTrackInfo?,
        trackCount: Int,
        outputCodec requestedOutputCodec: TaptionAudioCodec? = nil,
        outputContainer: TaptionVideoContainer
    ) -> LoadedAudioPathInfo {
        guard let firstAudioTrack else {
            return LoadedAudioPathInfo(
                title: "No Audio",
                detail: "No audio track was detected.",
                outputSummary: "None"
            )
        }

        let outputCodec = outputCodec(
            for: firstAudioTrack.codec,
            requestedOutputCodec: requestedOutputCodec,
            outputContainer: outputContainer
        )
        let route = TaptionAudioCodecRoute(
            sourceCodec: firstAudioTrack.codec,
            outputCodec: outputCodec
        )
        let selection = TaptionAudioCodecRoutePlanner.selectRoute(
            sourceCodec: firstAudioTrack.codec,
            outputCodec: outputCodec,
            outputContainer: outputContainer
        )
        let readiness = TaptionAudioCodecExecutionReadinessReporter.item(
            for: route,
            outputContainer: outputContainer
        )

        return LoadedAudioPathInfo(
            title: title(for: readiness, selection: selection),
            detail: detail(
                route: route,
                selection: selection,
                readiness: readiness,
                trackCount: trackCount
            ),
            outputSummary: outputCodec.displayName
        )
    }

    private static func outputCodec(
        for sourceCodec: TaptionAudioCodec,
        requestedOutputCodec: TaptionAudioCodec?,
        outputContainer: TaptionVideoContainer
    ) -> TaptionAudioCodec {
        if let requestedOutputCodec {
            return requestedOutputCodec
        }
        if HW_AudioCodecCapabilityCatalog.canCopyWithoutTranscode(
            codec: sourceCodec,
            into: outputContainer
        ) {
            return sourceCodec
        }
        return TaptionAudioCodecRoutePlanner.defaultOutputCodec
    }

    private static func title(
        for readiness: TaptionAudioCodecExecutionReadinessItem,
        selection: TaptionAudioCodecRouteSelection
    ) -> String {
        switch readiness.readiness {
        case .copyInCurrentBuild:
            return "Audio Copy"
        case .nativeTranscodeInCurrentBuild:
            return "Audio HW"
        case .softwareBackendExecutable, .commandPlanOnly:
            return "Audio SW"
        case .blockedMissingSoftwareEncoder:
            return "Audio Blocked"
        case .unsupported:
            return selection.shortDisplayName == "Unsupported" ? "Audio Unsupported" : "Audio \(selection.shortDisplayName)"
        }
    }

    private static func detail(
        route: TaptionAudioCodecRoute,
        selection: TaptionAudioCodecRouteSelection,
        readiness: TaptionAudioCodecExecutionReadinessItem,
        trackCount: Int
    ) -> String {
        var parts = [
            "\(route.displayName).",
            readiness.blockingReason ?? selection.reason
        ]
        if trackCount > 1 {
            parts.append(String(localized: "Showing the first of \(trackCount) audio tracks."))
        }
        return parts.joined(separator: " ")
    }
}

enum TaptionOutputResolutionPreset: String, Codable, Equatable, CaseIterable {
    case source
    case uhd4k
    case qhd1440
    case fullHD
    case hd720
    case sd480

    var menuTitle: String {
        switch self {
        case .source:
            return String(localized: "Source")
        case .uhd4k:
            return "4K"
        case .qhd1440:
            return "1440p"
        case .fullHD:
            return "1080p"
        case .hd720:
            return "720p"
        case .sd480:
            return "480p"
        }
    }

    var referenceSize: TaptionPixelSize? {
        switch self {
        case .source:
            return nil
        case .uhd4k:
            return TaptionPixelSize(width: 3840, height: 2160)
        case .qhd1440:
            return TaptionPixelSize(width: 2560, height: 1440)
        case .fullHD:
            return TaptionPixelSize(width: 1920, height: 1080)
        case .hd720:
            return TaptionPixelSize(width: 1280, height: 720)
        case .sd480:
            return TaptionPixelSize(width: 854, height: 480)
        }
    }

    func alignedReferenceSize(for sourceSize: TaptionPixelSize) -> TaptionPixelSize? {
        guard let referenceSize else {
            return nil
        }
        guard sourceSize.isPortrait != referenceSize.isPortrait else {
            return referenceSize
        }
        return TaptionPixelSize(width: referenceSize.height, height: referenceSize.width)
    }

    /// The exact frame this preset produces, turned to match the source's orientation.
    ///
    /// A preset is a *standard* frame (1920×1080, 3840×2160 ...). Fitting the source's shape inside that frame
    /// produced sizes nobody asked for (a 4:3 source became 1440×1080), which then failed the output check
    /// because the file was no longer the size the preset promised.
    func standardSize(for sourceSize: TaptionPixelSize?) -> TaptionPixelSize? {
        guard let referenceSize else {
            return nil
        }
        guard let sourceSize,
              sourceSize.width > 0,
              sourceSize.height > 0 else {
            return referenceSize
        }
        return alignedReferenceSize(for: sourceSize) ?? referenceSize
    }

    /// True when the preset's frame has a different shape than the source, so a fit/fill/stretch choice is needed.
    func needsScaleModeChoice(for sourceSize: TaptionPixelSize?) -> Bool {
        guard let sourceSize,
              sourceSize.width > 0,
              sourceSize.height > 0,
              let targetSize = standardSize(for: sourceSize) else {
            return false
        }
        // Compare shapes with a little tolerance so 1918×1080 or 1080×1918 are not treated as different shapes.
        let sourceRatio = Double(sourceSize.width) / Double(sourceSize.height)
        let targetRatio = Double(targetSize.width) / Double(targetSize.height)
        return abs(sourceRatio - targetRatio) > 0.01
    }

    /// True when the preset enlarges the picture instead of shrinking it.
    func upscales(sourceSize: TaptionPixelSize?) -> Bool {
        guard let sourceSize,
              let targetSize = standardSize(for: sourceSize) else {
            return false
        }
        return targetSize.width * targetSize.height > sourceSize.width * sourceSize.height
    }
}

enum TaptionOutputSizePreset: String, Codable, Equatable, CaseIterable {
    case auto
    case low
    case medium
    case high
    case manual

    var menuTitle: String {
        switch self {
        case .auto:
            return String(localized: "Auto")
        case .low:
            return String(localized: "Low")
        case .medium:
            return String(localized: "Mid")
        case .high:
            return String(localized: "High")
        case .manual:
            return String(localized: "Custom")
        }
    }

    var qualityBitsPerPixel: Double? {
        switch self {
        case .auto:
            return 0.075
        case .low:
            return 0.045
        case .medium:
            return 0.075
        case .high:
            return 0.115
        case .manual:
            return nil
        }
    }
}

struct TaptionOutputSelection: Identifiable, Equatable {
    var videoCodec: TaptionVideoCodec
    var audioCodec: TaptionAudioCodec
    var container: TaptionVideoContainer
    var resolutionPreset: TaptionOutputResolutionPreset
    var sizePreset: TaptionOutputSizePreset
    var targetSizeMB: Double?
    var optimizationProfile: TaptionEncodingOptimizationProfile
    var scaleMode: TaptionVideoScaleMode

    init(
        videoCodec: TaptionVideoCodec = .hevc,
        audioCodec: TaptionAudioCodec = TaptionAudioCodecRoutePlanner.defaultOutputCodec,
        container: TaptionVideoContainer = .mp4,
        resolutionPreset: TaptionOutputResolutionPreset = .source,
        sizePreset: TaptionOutputSizePreset = .auto,
        targetSizeMB: Double? = nil,
        optimizationProfile: TaptionEncodingOptimizationProfile = .balanced,
        scaleMode: TaptionVideoScaleMode = .default
    ) {
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
        self.container = container
        self.resolutionPreset = resolutionPreset
        self.sizePreset = sizePreset
        self.targetSizeMB = targetSizeMB
        self.optimizationProfile = optimizationProfile
        self.scaleMode = scaleMode
    }

    var id: String {
        let sizeValue = targetSizeMB.map { String(Int($0.rounded())) } ?? "auto"
        return "\(videoCodec.rawValue)-\(audioCodec.rawValue)-\(container.rawValue)-\(resolutionPreset.rawValue)-\(sizePreset.rawValue)-\(sizeValue)-\(optimizationProfile.rawValue)-\(scaleMode.rawValue)"
    }

    func outputPolicy(for asset: TaptionVideoAsset? = nil) -> TaptionVideoOutputPolicy {
        TaptionVideoOutputPolicy(
            videoCodec: videoCodec,
            audioCodec: audioCodec,
            container: container,
            profile: .automatic,
            qualityPolicy: .preserveSourceVisuals,
            advancedOptions: TaptionAdvancedOutputOptions(
                resizeTo: resolvedResizeTarget(for: asset?.videoTrack),
                frameRate: resolvedFrameRate(for: asset?.videoTrack),
                targetBitrate: resolvedTargetBitrate(for: asset),
                optimizationProfile: optimizationProfile,
                scaleMode: resolvedScaleMode(for: asset?.videoTrack)
            )
        )
    }

    /// The scale mode only means something when the target frame has a different shape than the source.
    private func resolvedScaleMode(for track: TaptionVideoTrackInfo?) -> TaptionVideoScaleMode? {
        guard resolutionPreset.needsScaleModeChoice(for: track?.displaySize) else {
            return nil
        }
        return scaleMode
    }

    var summary: String {
        "\(videoCodec.shortDisplayName) + \(audioCodec.displayName) / \(container.defaultFileExtension.uppercased())"
    }

    var videoImplementationNote: String? {
        TaptionCodecOutputCatalog.implementationNote(
            videoCodec: videoCodec,
            container: container
        )
    }

    var audioImplementationNote: String? {
        TaptionAudioCodecOutputCatalog.implementationNote(
            audioCodec: audioCodec,
            container: container
        )
    }

    var implementationNote: String? {
        combinedDetailText
    }

    var implementationState: TaptionOutputImplementationState {
        combinedImplementationState(
            videoState: videoImplementationState,
            audioState: audioImplementationState
        )
    }

    var statusTitle: String {
        switch implementationState {
        case .implemented:
            return "Output Ready"
        case .commandPlanReady:
            return "Output Plan Ready"
        case .planned:
            return "Output Planned"
        case .unsupported:
            return "Output Unsupported"
        }
    }

    var detailText: String {
        if let combinedDetailText {
            return combinedDetailText
        }
        return String(localized: "This exact output selection can run in the current build.")
    }

    var videoImplementationState: TaptionOutputImplementationState {
        TaptionCodecOutputCatalog.implementationState(
            videoCodec: videoCodec,
            container: container
        )
    }

    var audioImplementationState: TaptionOutputImplementationState {
        TaptionAudioCodecOutputCatalog.implementationState(
            audioCodec: audioCodec,
            container: container
        )
    }

    var isImplementedNow: Bool {
        implementationState == .implemented
    }

    static let defaultSelection = TaptionOutputSelection()

    static var videoCodecOptions: [TaptionVideoCodec] {
        TaptionCodecOutputCatalog.selectableVideoCodecs
    }

    static var audioCodecOptions: [TaptionAudioCodec] {
        TaptionAudioCodecOutputCatalog.selectableAudioCodecs
    }

    static var containerOptions: [TaptionVideoContainer] {
        TaptionCodecOutputCatalog.selectableContainers
    }

    static var resolutionOptions: [TaptionOutputResolutionPreset] {
        TaptionOutputResolutionPreset.allCases
    }

    static var sizeOptions: [TaptionOutputSizePreset] {
        TaptionOutputSizePreset.allCases
    }

    private func combinedImplementationState(
        videoState: TaptionOutputImplementationState,
        audioState: TaptionOutputImplementationState
    ) -> TaptionOutputImplementationState {
        if videoState == .unsupported || audioState == .unsupported {
            return .unsupported
        }
        if videoState == .planned || audioState == .planned {
            return .planned
        }
        if videoState == .commandPlanReady || audioState == .commandPlanReady {
            return .commandPlanReady
        }
        return .implemented
    }

    private var combinedDetailText: String? {
        let notes = [videoImplementationNote, audioImplementationNote]
            .compactMap { $0 }
        guard !notes.isEmpty else {
            return nil
        }

        var uniqueNotes: [String] = []
        for note in notes where !uniqueNotes.contains(note) {
            uniqueNotes.append(note)
        }
        return uniqueNotes.joined(separator: " ")
    }

    private func resolvedResizeTarget(for track: TaptionVideoTrackInfo?) -> TaptionPixelSize? {
        if resolutionPreset == .source {
            guard let track,
                  let maximumAutomaticResolution = optimizationProfile.maximumAutomaticResolution else {
                return nil
            }
            let fittedMaximum = fittedSize(
                sourceSize: track.displaySize,
                boundingSize: maximumAutomaticResolution.aligned(to: track.displaySize)
            )
            return fittedMaximum == track.displaySize ? nil : fittedMaximum
        }

        // A standard preset means exactly that frame. It is no longer fitted into the source's shape and no
        // longer clamped to the source's size: both produced sizes the preset did not promise, and the output
        // check then rejected the finished file.
        guard let targetSize = resolutionPreset.standardSize(for: track?.displaySize) else {
            return nil
        }
        return TaptionPixelSize(
            width: evenDimension(Double(targetSize.width)),
            height: evenDimension(Double(targetSize.height))
        )
    }

    private func resolvedFrameRate(for track: TaptionVideoTrackInfo?) -> TaptionRationalFrameRate? {
        guard let maximumFrameRate = optimizationProfile.maximumFrameRate,
              let sourceFrameRate = track?.nominalFrameRate,
              sourceFrameRate.value > maximumFrameRate.value else {
            return nil
        }
        return maximumFrameRate
    }

    private func fittedSize(
        sourceSize: TaptionPixelSize,
        boundingSize: TaptionPixelSize
    ) -> TaptionPixelSize {
        guard sourceSize.width > 0,
              sourceSize.height > 0,
              boundingSize.width > 0,
              boundingSize.height > 0 else {
            return boundingSize
        }

        let widthScale = Double(boundingSize.width) / Double(sourceSize.width)
        let heightScale = Double(boundingSize.height) / Double(sourceSize.height)
        let scale = min(widthScale, heightScale, 1)

        return TaptionPixelSize(
            width: max(2, evenDimension(Double(sourceSize.width) * scale)),
            height: max(2, evenDimension(Double(sourceSize.height) * scale))
        )
    }

    private func evenDimension(_ value: Double) -> Int {
        let rounded = max(2, Int(value.rounded()))
        return rounded.isMultiple(of: 2) ? rounded : rounded - 1
    }

    private func resolvedTargetBitrate(for asset: TaptionVideoAsset?) -> Int? {
        guard let asset,
              let duration = asset.duration,
              duration.isFinite,
              duration > 0 else {
            return estimatedVideoBitrate(for: asset, preset: sizePreset)
        }

        switch sizePreset {
        case .manual:
            let targetSizeMB = normalizedTargetSizeMB(for: asset)
            let totalBitBudget = Int((targetSizeMB * 8_000_000).rounded())
            let audioBitrate = estimatedAudioBitrate(for: asset)
            let targetBitrate = Int((Double(totalBitBudget) / duration).rounded()) - audioBitrate
            // The user asked for this size, so the optimization profile must not scale it: its
            // multiplier turned a 50 MB request into about 67 MB on Max Performance.
            return min(max(targetBitrate, 300_000), 120_000_000)
        case .auto, .low, .medium, .high:
            return adjustedBitrate(estimatedVideoBitrate(for: asset, preset: sizePreset))
        }
    }

    func normalizedTargetSizeMB(for asset: TaptionVideoAsset?) -> Double {
        if sizePreset != .manual {
            return estimatedTargetSizeMB(for: asset, preset: sizePreset)
        }

        let range = targetSizeRangeMB(for: asset)
        let selectedValue = targetSizeMB ?? range.upperBound
        return min(max(selectedValue, range.lowerBound), range.upperBound)
    }

    func suggestedTargetSizeMB(for asset: TaptionVideoAsset?) -> Double {
        estimatedTargetSizeMB(for: asset, preset: .auto)
    }

    func estimatedTargetSizeMB(
        for asset: TaptionVideoAsset?,
        preset: TaptionOutputSizePreset? = nil
    ) -> Double {
        let effectivePreset = preset ?? sizePreset
        guard let asset,
              let duration = asset.duration,
              duration.isFinite,
              duration > 0 else {
            return fallbackTargetSizeMB(for: asset, preset: effectivePreset)
        }

        let videoBitrate = Double(estimatedVideoBitrate(for: asset, preset: effectivePreset) ?? 4_000_000)
        let audioBitrate = Double(estimatedAudioBitrate(for: asset))
        return max(1, ((videoBitrate + audioBitrate) * duration) / 8_000_000)
    }

    func targetSizeRangeMB(for asset: TaptionVideoAsset?) -> ClosedRange<Double> {
        let mediumTarget = roundedAutoTargetSizeMB(for: asset)
        let minimum = max(1, floor(mediumTarget * 0.35))
        let maximum = max(minimum, ceil(mediumTarget * 1.8))
        return minimum...maximum
    }

    private func estimatedVideoBitrate(
        for asset: TaptionVideoAsset?,
        preset: TaptionOutputSizePreset
    ) -> Int? {
        guard preset != .manual,
              let bitsPerPixel = preset.qualityBitsPerPixel,
              let track = asset?.videoTrack else {
            return nil
        }

        let targetSize = resolvedResizeTarget(for: track) ?? track.displaySize
        let pixels = max(1, targetSize.width * targetSize.height)
        let fps = min(max(resolvedFrameRate(for: track)?.value ?? track.nominalFrameRate?.value ?? 30, 1), 120)
        let estimated = Double(pixels) * fps * bitsPerPixel
        return min(max(Int(estimated.rounded()), 300_000), 120_000_000)
    }

    private func adjustedBitrate(_ bitrate: Int?) -> Int? {
        guard let bitrate else {
            return nil
        }
        let adjusted = Double(bitrate) * optimizationProfile.bitrateMultiplier
        return min(max(Int(adjusted.rounded()), 300_000), 120_000_000)
    }

    private func estimatedAudioBitrate(for asset: TaptionVideoAsset) -> Int {
        let bitrate = asset.audioTracks
            .compactMap(\.estimatedBitrate)
            .reduce(0, +)
        if bitrate > 0 {
            return bitrate
        }
        return asset.audioTracks.isEmpty ? 0 : min(max(asset.audioTracks.count * 160_000, 96_000), 512_000)
    }

    private func roundedAutoTargetSizeMB(for asset: TaptionVideoAsset?) -> Double {
        max(1, Double(Int(suggestedTargetSizeMB(for: asset).rounded())))
    }

    private func fallbackTargetSizeMB(
        for asset: TaptionVideoAsset?,
        preset: TaptionOutputSizePreset
    ) -> Double {
        let sourceMB = asset?.fingerprint.fileSize.map { max(1, Double($0) / 1_000_000) } ?? 100
        let multiplier: Double
        switch preset {
        case .low:
            multiplier = 0.45
        case .auto, .medium:
            multiplier = 0.70
        case .high:
            multiplier = 1.0
        case .manual:
            multiplier = 0.70
        }
        return max(1, sourceMB * multiplier)
    }
}

private extension TaptionPixelSize {
    var isPortrait: Bool {
        height > width
    }

    func aligned(to sourceSize: TaptionPixelSize) -> TaptionPixelSize {
        guard sourceSize.isPortrait != isPortrait else {
            return self
        }
        return TaptionPixelSize(width: height, height: width)
    }
}

struct LoadedVideoPathInfo: Equatable {
    var title: String
    var detail: String
    var outputSummary: String
    var isRouteEncodable: Bool

    static func make(
        sourceCodec: TaptionVideoCodec,
        routeSelection: TaptionCodecRouteSelection,
        outputSelection: TaptionOutputSelection
    ) -> LoadedVideoPathInfo {
        let routeImplementationState = TaptionCodecOutputCatalog.routeImplementationState(
            sourceCodec: sourceCodec,
            outputCodec: outputSelection.videoCodec,
            container: outputSelection.container
        )
        let videoReadiness = TaptionVideoCodecExecutionReadinessReporter.item(
            for: TaptionCodecRoute(
                sourceCodec: sourceCodec,
                outputCodec: outputSelection.videoCodec
            ),
            outputContainer: outputSelection.container
        )
        let detailParts = [
            routeSelection.displayDetail,
            videoReadiness.blockingReason,
            outputSelection.implementationNote
        ].compactMap { $0 }

        return LoadedVideoPathInfo(
            title: title(
                routeSelection: routeSelection,
                routeImplementationState: routeImplementationState,
                videoReadiness: videoReadiness
            ),
            detail: detailParts.joined(separator: " "),
            outputSummary: outputSelection.videoCodec.displayName,
            isRouteEncodable: routeSelection.isEncodableNow
                && routeImplementationState == .implemented
        )
    }

    private static func title(
        routeSelection: TaptionCodecRouteSelection,
        routeImplementationState: TaptionOutputImplementationState,
        videoReadiness: TaptionVideoCodecExecutionReadinessItem
    ) -> String {
        if routeSelection.route.requiresRealWorldRuntimeProofBeforeExecution,
           !routeSelection.isEncodableNow {
            return "Path Planned"
        }

        switch routeImplementationState {
        case .implemented:
            return routeSelection.displayTitle
        case .commandPlanReady:
            return "Path \(planReadyPathDisplayName(for: videoReadiness)) Plan Ready"
        case .planned:
            if videoReadiness.readiness == .blockedMissingSoftwareEncoder {
                return "Path SW Blocked"
            }
            return "Path Planned"
        case .unsupported:
            return "Path Unsupported"
        }
    }

    private static func planReadyPathDisplayName(
        for videoReadiness: TaptionVideoCodecExecutionReadinessItem
    ) -> String {
        if videoReadiness.commandBackend == .ffmpegFamily {
            return TaptionCodecRouteExecutionKind.software.shortDisplayName
        }
        return videoReadiness.routeSelection.executionKind.shortDisplayName
    }
}

struct EncodingFileCardSnapshot: Identifiable, Equatable {
    var id: String
    var fileName: String
    var sourceKind: HomeSourceKind
    var thumbnailSourceURL: URL? = nil
    var videoInfo: LoadedVideoInfo?
    var statusText: String
    var detailText: String?
    var progress: EncodingProgressSnapshot?
    var isActive: Bool
    var isSelected: Bool
    var isMultiSelected: Bool = false
    var isEnabled: Bool
    var isStarLimited: Bool = false
    var isPreviewable: Bool = false
    /// Length kept by the cut editor, when the card is trimmed.
    var trimmedDuration: TimeInterval? = nil
    /// How many kept pieces the edit leaves (1 for a plain trim); 0 when the card is not edited.
    var keptCutCount: Int = 0
    /// Whether the cut editor button works: a queued, unfinished card while nothing is encoding.
    var canTrim: Bool = false

    var isInteractable: Bool {
        isEnabled || isPreviewable
    }
}

/// The card the cut editor is open for.
struct TrimEditorTarget: Identifiable, Equatable {
    var id: String
    var sourceURL: URL
    var displayName: String
    var initialCuts: TaptionCutList?
}

struct QueuePreviewPlaybackSnapshot: Equatable, Sendable {
    let seconds: Double
    let isPlaying: Bool

    init(seconds: Double, isPlaying: Bool) {
        // Keep conversion to native millisecond/CMTime values representable.
        self.seconds = seconds.isFinite ? min(max(0, seconds), Double(Int64.max / 2) / 1_000) : 0
        self.isPlaying = isPlaying
    }

    func clampedSeconds(durationSeconds: Double?) -> Double {
        guard let durationSeconds, durationSeconds.isFinite, durationSeconds > 0 else { return seconds }
        return min(seconds, durationSeconds)
    }
}

struct QueueVideoPreview: Identifiable, Equatable {
    var id: String
    var displayName: String
    var sourceURL: URL
    var videoInfo: LoadedVideoInfo
    var displaySize: TaptionPixelSize?
    var playlist: QueueVideoPreviewPlaylist? = nil
    var folderAccessURL: URL? = nil
    var usesNativePlayback: Bool = false
    var playbackSnapshot: QueuePreviewPlaybackSnapshot? = nil

    var codecBadge: String {
        videoInfo.inputSummary
    }

    var pathBadge: String {
        videoInfo.codecPathBadge
    }

    var aspectRatio: Double? {
        guard let displaySize,
              displaySize.width > 0,
              displaySize.height > 0 else {
            return nil
        }
        return Double(displaySize.width) / Double(displaySize.height)
    }
}

struct QueueVideoPreviewPlaylist: Equatable {
    var currentIndex: Int
    var totalCount: Int
    var previousID: String?
    var previousName: String?
    var nextID: String?
    var nextName: String?

    var positionText: String {
        guard totalCount > 0 else {
            return "1 / 1"
        }
        return "\(min(max(currentIndex + 1, 1), totalCount)) / \(totalCount)"
    }

    var hasPrevious: Bool {
        previousID != nil
    }

    var hasNext: Bool {
        nextID != nil
    }
}

struct FolderQueueSnapshot: Equatable {
    var folderName: String
    var currentIndex: Int
    var totalCount: Int
    var completedCount: Int
    var failedCount: Int
    var currentFileName: String?

    var positionText: String {
        guard totalCount > 0 else {
            return "0/0"
        }
        return "\(min(currentIndex + 1, totalCount))/\(totalCount)"
    }

    var statusText: String {
        var parts = [String(localized: "Folder \(positionText)")]
        parts.append(String(localized: "\(completedCount) encoded"))
        if failedCount > 0 {
            parts.append(String(localized: "\(failedCount) failed"))
        }
        return parts.joined(separator: " · ")
    }
}

struct PreparedEncodingReview: Equatable {
    var source: HomeSelectedSource
    var job: TaptionPreparedEncodingJob
    var videoInfo: LoadedVideoInfo
    var folderQueue: FolderQueueSnapshot?
    // A playback-only review must be fully prepared before charging a Star or encoding.
    var requiresEncodingPreparation: Bool

    init(
        source: HomeSelectedSource,
        job: TaptionPreparedEncodingJob,
        videoInfo: LoadedVideoInfo,
        folderQueue: FolderQueueSnapshot? = nil,
        requiresEncodingPreparation: Bool = false
    ) {
        self.source = source
        self.job = job
        self.videoInfo = videoInfo
        self.folderQueue = folderQueue
        self.requiresEncodingPreparation = requiresEncodingPreparation
    }
}

struct EncodingProgressSnapshot: Equatable {
    var stage: TaptionEncodingStage
    var fractionCompleted: Double
    var elapsedTime: TimeInterval
    var estimatedRemainingTime: TimeInterval?
    var backendLabel: String
    var outputSummary: String?
    var resourceUsage: EncodingResourceUsageSnapshot?

    init(
        stage: TaptionEncodingStage,
        fractionCompleted: Double,
        elapsedTime: TimeInterval,
        estimatedRemainingTime: TimeInterval?,
        backendLabel: String,
        outputSummary: String? = nil,
        resourceUsage: EncodingResourceUsageSnapshot? = nil
    ) {
        self.stage = stage
        self.fractionCompleted = min(max(fractionCompleted, 0), 1)
        self.elapsedTime = max(0, elapsedTime)
        self.estimatedRemainingTime = estimatedRemainingTime
        self.backendLabel = backendLabel
        self.outputSummary = outputSummary
        self.resourceUsage = resourceUsage
    }

    var percentText: String {
        "\(Int((fractionCompleted * 100).rounded()))%"
    }

    var stageTitle: String {
        switch stage {
        case .queued:
            return String(localized: "Queued")
        case .inspecting:
            return String(localized: "Inspecting")
        case .preparing:
            return String(localized: "Preparing")
        case .encoding:
            return String(localized: "Encoding")
        case .waitingForSaveGate:
            return String(localized: "Waiting to save")
        case .saving:
            return String(localized: "Saving")
        case .completed:
            return String(localized: "Complete")
        case .cancelled:
            return String(localized: "Cancelled")
        case .failed:
            return String(localized: "Failed")
        }
    }

    static let empty = EncodingProgressSnapshot(
        stage: .queued,
        fractionCompleted: 0,
        elapsedTime: 0,
        estimatedRemainingTime: nil,
        backendLabel: "Automatic Codec Path",
        outputSummary: nil,
        resourceUsage: nil
    )
}

struct CompletedTemporaryOutput: Equatable {
    var planID: UUID
    var sourceName: String
    var temporaryOutputURL: URL
    var finalOutputURL: URL?
    var pendingSaveState: TaptionPendingSaveState
    var usedEncoderMode: TaptionEncoderMode
    var usedBackend: TaptionEncodingBackend
}

struct PendingSaveJob: Identifiable, Equatable {
    var id: UUID
    var sourceName: String
    var state: TaptionPendingSaveState
    var saveGateMessage: String?

    init(
        sourceName: String,
        state: TaptionPendingSaveState,
        saveGateMessage: String? = nil
    ) {
        self.id = state.id
        self.sourceName = sourceName
        self.state = state
        self.saveGateMessage = saveGateMessage
    }
}

enum HomeImportBrowserMode: String, Identifiable, Equatable {
    case files
    case folder

    var id: String {
        rawValue
    }

    var title: String {
        switch self {
        case .files:
            return String(localized: "Files")
        case .folder:
            return String(localized: "Folder")
        }
    }

    var emptyTitle: String {
        switch self {
        case .files:
            return String(localized: "On My iPhone")
        case .folder:
            return String(localized: "On My iPhone")
        }
    }

    var emptySubtitle: String {
        switch self {
        case .files:
            return String(localized: "In-app locations")
        case .folder:
            return String(localized: "In-app locations")
        }
    }

    var importTitle: String {
        switch self {
        case .files:
            return String(localized: "Import Selected")
        case .folder:
            return String(localized: "Import Selected")
        }
    }
}

struct HomeImportBrowserContext: Identifiable, Equatable {
    var id: String
    var mode: HomeImportBrowserMode
    var rootFolderName: String?
    var currentFolderName: String?
    var pathText: String
    var folderCount: Int
    var fileCount: Int
    var selectedFileCount: Int
    var canGoBack: Bool
    var canGoUp: Bool

    var hasLocation: Bool {
        rootFolderName != nil
    }

    var countText: String {
        guard hasLocation else {
            return mode.emptySubtitle
        }

        let folderText = folderCount == 1 ? String(localized: "1 folder") : String(localized: "\(folderCount) folders")
        let videoText = fileCount == 1 ? String(localized: "1 video") : String(localized: "\(fileCount) videos")
        if selectedFileCount > 0 {
            let selectedText = selectedFileCount == 1 ? String(localized: "1 selected") : String(localized: "\(selectedFileCount) selected")
            return "\(folderText), \(videoText), \(selectedText)"
        }
        return "\(folderText), \(videoText)"
    }

    var emptyStateTitle: String {
        hasLocation ? String(localized: "No Videos") : String(localized: "No Locations")
    }

    var emptyStateDetail: String {
        hasLocation ? String(localized: "Empty folder") : String(localized: "Empty")
    }
}

struct HomeImportBrowserFolderSnapshot: Identifiable, Equatable {
    var id: String
    var folderName: String
    var detailText: String
}

struct HomeImportBrowserFileSnapshot: Identifiable, Equatable {
    var id: String
    var fileName: String
    var detailText: String
    var thumbnailSourceURL: URL
    var isSelected: Bool
}

struct FolderPreviewContext: Identifiable, Equatable {
    var id: String
    var folderName: String
    var fileCount: Int
    var selectsSingleFile = false

    var countText: String {
        fileCount == 1 ? String(localized: "1 video") : String(localized: "\(fileCount) videos")
    }
}

struct MultiFileEncodingPrompt: Identifiable, Equatable {
    let id = UUID()
    var fileCount: Int

    var title: String {
        String(localized: "Encode Multiple Files")
    }

    var message: String {
        String(localized: "Encode \(fileCount) selected videos separately, or merge them into one output video?")
    }
}

/// Shown when a video the Stars cannot cover is selected: instead of dropping the selection, the user
/// is offered a rewarded ad for one more Star.
struct StarLimitedSelectionPrompt: Identifiable, Equatable {
    let id = UUID()
    var url: URL
    var fileName: String
    var balance: Int
    /// False on a Mac, which has no ads: the prompt then offers the store instead.
    var offersAd: Bool = true

    var title: String {
        String(localized: "Not Enough Stars")
    }

    var message: String {
        let stars = balance == 1 ? String(localized: "1 Star") : String(localized: "\(balance) Stars")
        if offersAd {
            return String(localized: "You have \(stars), so \"\(fileName)\" cannot be included yet. Watch a short ad to earn 1 Star and add it?")
        }
        return String(localized: "You have \(stars), so \"\(fileName)\" cannot be included yet. Buy Stars to add it?")
    }
}

struct PendingSaveDestinationPrompt: Identifiable, Equatable {
    var id: UUID {
        job.id
    }

    var job: PendingSaveJob

    var title: String {
        String(localized: "Save To")
    }

    var message: String {
        String(localized: "Choose where to save \(job.sourceName).")
    }
}

struct SavedFolderPrompt: Identifiable, Equatable {
    let id = UUID()
    var fileName: String
    var folderURL: URL

    var title: String {
        String(localized: "Open Saved Folder?")
    }

    var message: String {
        String(localized: "Open the folder containing \(fileName)?")
    }
}

struct SavedOutput: Equatable {
    var displayName: String
    var destinationDescription: String
    var detailOverride: String?
    var fileSizeBytes: Int64?

    init(
        displayName: String,
        destinationDescription: String,
        detailOverride: String? = nil,
        fileSizeBytes: Int64? = nil
    ) {
        self.displayName = displayName
        self.destinationDescription = destinationDescription
        self.detailOverride = detailOverride
        self.fileSizeBytes = fileSizeBytes
    }
}

struct HomeEncodingError: Equatable {
    var title: String
    var message: String
}

enum HomeBackgroundReliabilityPresenter {
    static func message(
        currentOSMajorVersion: Int,
        backgroundEncodingMinimumMajorVersion: Int,
        liveActivitiesEnabled: Bool
    ) -> String {
        if currentOSMajorVersion >= backgroundEncodingMinimumMajorVersion {
            if liveActivitiesEnabled {
                return String(localized: "Background encoding can continue after lock. Progress appears on the Lock Screen and Dynamic Island.")
            }
            return String(localized: "Background encoding can continue after lock. Turn on Live Activities in iOS settings to show Lock Screen progress.")
        }
        return String(localized: "Keep BOKKI Encoder open while encoding on iOS/iPadOS 18-25. Locking the screen or leaving the app can pause the job.")
    }
}

enum HomeErrorPresenter {
    static func error(
        title: String,
        summary: String,
        recovery: String,
        error: Error
    ) -> HomeEncodingError {
        if let downloadError = error as? VideoSourceDownloadError {
            return HomeEncodingError(
                title: String(localized: "iCloud download failed"),
                message: message(
                    summary: String(localized: "The video is not available locally yet."),
                    cause: downloadError.localizedDescription,
                    recovery: downloadError.recoverySuggestion ?? recovery,
                    diagnostic: diagnosticDescription(for: error)
                )
            )
        }
        return HomeEncodingError(
            title: title,
            message: message(
                summary: summary,
                cause: causeDescription(for: error),
                recovery: recovery,
                diagnostic: diagnosticDescription(for: error)
            )
        )
    }

    static func messageError(
        title: String,
        summary: String,
        recovery: String,
        diagnostic: String
    ) -> HomeEncodingError {
        HomeEncodingError(
            title: title,
            message: message(
                summary: summary,
                cause: String(localized: "The selected source could not be imported by iOS."),
                recovery: recovery,
                diagnostic: normalizedDiagnostic(diagnostic)
            )
        )
    }

    static func cardDetail(
        summary: String,
        recovery: String,
        error: Error
    ) -> String {
        if let downloadError = error as? VideoSourceDownloadError {
            return "\(downloadError.localizedDescription) \(downloadError.recoverySuggestion ?? recovery) Log: \(diagnosticDescription(for: error))"
        }
        return "\(summary) \(recovery) Log: \(diagnosticDescription(for: error))"
    }

    static func cardDetail(
        summary: String,
        recovery: String,
        diagnostic: String
    ) -> String {
        "\(summary) \(recovery) Log: \(normalizedDiagnostic(diagnostic))"
    }

    private static func message(
        summary: String,
        cause: String,
        recovery: String,
        diagnostic: String
    ) -> String {
        [
            summary,
            String(localized: "Cause: \(cause)"),
            String(localized: "Fix: \(recovery)"),
            String(localized: "Log: \(diagnostic)")
        ].joined(separator: "\n")
    }

    private static func causeDescription(for error: Error) -> String {
        switch error {
        case is TaptionVideoCoreError:
            return String(localized: "The selected route, source, or output path is not executable in this build.")
        case is StarWalletError:
            return String(localized: "The Star balance could not be updated before encoding started.")
        case let nsError as NSError where SW_AV1HEVCTranscoder.isCutShortVideo(nsError):
            // Its text already says why and what to do (e.g. the app went to the background); the generic
            // provider line hid that in the log line.
            return nsError.localizedDescription
        default:
            return String(localized: "iOS or the selected provider returned an error.")
        }
    }

    private static func diagnosticDescription(for error: Error) -> String {
        let nsError = error as NSError
        let typeName = String(reflecting: Swift.type(of: error))
        let message = normalizedDiagnostic(nsError.localizedDescription)
        return "\(typeName) domain=\(nsError.domain) code=\(nsError.code) message=\(message)"
    }

    private static func normalizedDiagnostic(_ diagnostic: String) -> String {
        let trimmed = diagnostic.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? String(localized: "No technical detail was provided.") : trimmed
    }
}

enum HomeScreenState: Equatable {
    case idle
    case importing(HomeSelectedSource)
    case inspecting(HomeSelectedSource)
    case storageChecking(HomeSelectedSource)
    case storageBlocked(StorageIssue)
    case readyToStart(PreparedEncodingReview)
    case encoding(EncodingProgressSnapshot)
    case cancelling
    case waitingForReward(CompletedTemporaryOutput)
    case pendingSave(PendingSaveJob)
    case saving(PendingSaveJob)
    case completed(SavedOutput)
    case failed(HomeEncodingError)
    case cancelled

    var title: String {
        switch self {
        case .idle:
            return String(localized: "Ready")
        case .importing:
            return String(localized: "Importing")
        case .inspecting:
            return String(localized: "Inspecting")
        case .storageChecking:
            return String(localized: "Checking storage")
        case .storageBlocked:
            return String(localized: "Storage needed")
        case .readyToStart:
            return String(localized: "Ready to encode")
        case .encoding(let progress):
            return progress.stageTitle
        case .cancelling:
            return String(localized: "Cancelling")
        case .waitingForReward:
            return String(localized: "Ready to save")
        case .pendingSave(let job):
            return job.state.requiresRewardedAd ? String(localized: "Ready to save") : String(localized: "Pending save")
        case .saving:
            return String(localized: "Saving")
        case .completed:
            return String(localized: "Save Complete")
        case .failed(let error):
            return error.title
        case .cancelled:
            return String(localized: "Cancelled")
        }
    }

    var detail: String {
        switch self {
        case .idle:
            return String(localized: "Choose a video to begin.")
        case .importing(let source):
            return String(localized: "Importing \(source.displayName).")
        case .inspecting(let source):
            return String(localized: "Reading codec and track details for \(source.displayName).")
        case .storageChecking:
            return String(localized: "Checking temporary and final output space.")
        case .storageBlocked(let issue):
            return issue.message
        case .readyToStart(let review):
            if !review.videoInfo.isRouteEncodable {
                return review.videoInfo.readinessDetailText
            }
            return String(localized: "Save Path: \(saveDestinationPath(for: review.job.plan.savePolicy.destination, finalOutputURL: review.job.plan.finalOutputURL))")
        case .encoding(let progress):
            if let outputSummary = progress.outputSummary {
                return String(localized: "\(progress.backendLabel) is converting the source to \(outputSummary).")
            }
            return String(localized: "\(progress.backendLabel) is converting the source to the selected output.")
        case .cancelling:
            return String(localized: "Stopping the current job.")
        case .waitingForReward(let output):
            return String(localized: "Save Path: \(saveDestinationPath(for: output.pendingSaveState))")
        case .pendingSave(let job):
            if let message = job.saveGateMessage {
                return message
            }
            return String(localized: "Save Path: \(saveDestinationPath(for: job.state))")
        case .saving(let job):
            if job.state.requiresRewardedAd {
                return String(localized: "Saving \(job.sourceName).")
            }
            return String(localized: "Saving \(job.sourceName).")
        case .completed(let output):
            if let detailOverride = output.detailOverride {
                return detailOverride
            }
            return String(localized: "Save completed successfully. Path: \(output.destinationDescription)")
        case .failed(let error):
            return error.message
        case .cancelled:
            return String(localized: "The encoding job was cancelled.")
        }
    }

    var isBusy: Bool {
        switch self {
        case .importing, .inspecting, .storageChecking, .encoding, .cancelling, .saving:
            return true
        case .idle, .storageBlocked, .readyToStart, .waitingForReward, .pendingSave, .completed, .failed, .cancelled:
            return false
        }
    }

    var reservesFailureLogArea: Bool {
        if case .failed = self {
            return true
        }
        return false
    }

    var canSelectSource: Bool {
        !isBusy
    }

    var canCancel: Bool {
        switch self {
        case .importing, .inspecting, .storageChecking, .encoding:
            return true
        case .idle, .storageBlocked, .readyToStart, .cancelling, .waitingForReward, .pendingSave, .saving, .completed, .failed, .cancelled:
            return false
        }
    }

    var canStartEncoding: Bool {
        if case .readyToStart(let review) = self {
            return review.videoInfo.isRouteEncodable
        }
        return false
    }

    var canReset: Bool {
        switch self {
        case .idle, .importing, .inspecting, .storageChecking, .encoding, .cancelling, .saving:
            return false
        case .storageBlocked, .readyToStart, .waitingForReward, .pendingSave, .completed, .failed, .cancelled:
            return true
        }
    }

    var selectedSourceName: String? {
        switch self {
        case .importing(let source), .inspecting(let source), .storageChecking(let source):
            return source.displayName
        case .readyToStart(let review):
            return review.source.displayName
        case .waitingForReward(let output):
            return output.sourceName
        case .pendingSave(let job), .saving(let job):
            return job.sourceName
        case .completed(let output):
            return output.displayName
        case .idle, .storageBlocked, .encoding, .cancelling, .failed, .cancelled:
            return nil
        }
    }

    var progress: EncodingProgressSnapshot? {
        switch self {
        case .encoding(let progress):
            return progress
        case .waitingForReward:
            return EncodingProgressSnapshot(
                stage: .waitingForSaveGate,
                fractionCompleted: 1,
                elapsedTime: 0,
                estimatedRemainingTime: 0,
                backendLabel: "Encoder",
                outputSummary: nil
            )
        case .saving:
            return EncodingProgressSnapshot(
                stage: .saving,
                fractionCompleted: 1,
                elapsedTime: 0,
                estimatedRemainingTime: 0,
                backendLabel: "Encoder",
                outputSummary: nil
            )
        case .completed:
            return EncodingProgressSnapshot(
                stage: .completed,
                fractionCompleted: 1,
                elapsedTime: 0,
                estimatedRemainingTime: 0,
                backendLabel: "Encoder",
                outputSummary: nil
            )
        case .idle, .importing, .inspecting, .storageChecking, .storageBlocked, .readyToStart, .cancelling, .pendingSave, .failed, .cancelled:
            return nil
        }
    }

    var completedTemporaryOutput: CompletedTemporaryOutput? {
        switch self {
        case .waitingForReward(let output):
            return output
        case .idle, .importing, .inspecting, .storageChecking, .storageBlocked, .readyToStart, .encoding, .cancelling, .pendingSave, .saving, .completed, .failed, .cancelled:
            return nil
        }
    }

    var pendingSaveJob: PendingSaveJob? {
        switch self {
        case .pendingSave(let job), .saving(let job):
            return job
        case .idle, .importing, .inspecting, .storageChecking, .storageBlocked, .readyToStart, .encoding, .cancelling, .waitingForReward, .completed, .failed, .cancelled:
            return nil
        }
    }

    var preparedEncodingReview: PreparedEncodingReview? {
        switch self {
        case .readyToStart(let review):
            return review
        case .idle, .importing, .inspecting, .storageChecking, .storageBlocked, .encoding, .cancelling, .waitingForReward, .pendingSave, .saving, .completed, .failed, .cancelled:
            return nil
        }
    }

    var videoInfo: LoadedVideoInfo? {
        preparedEncodingReview?.videoInfo
    }
}

private func saveDestinationPath(
    for destination: TaptionSaveDestinationKind,
    finalOutputURL: URL?
) -> String {
    switch destination {
    case .sourceFolder:
        return finalOutputURL?.path ?? String(localized: "source folder")
    case .photosLibrary:
        return String(localized: "Photos")
    case .temporaryOnly:
        return String(localized: "temporary storage")
    }
}

private func saveDestinationPath(for state: TaptionPendingSaveState) -> String {
    saveDestinationPath(for: state.saveDestination, finalOutputURL: state.finalOutputURL)
}
