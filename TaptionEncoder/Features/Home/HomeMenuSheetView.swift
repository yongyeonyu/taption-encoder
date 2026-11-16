import SwiftUI
import UIKit

enum HomeMenuSheet: String, Identifiable {
    case store
    case help
    case batterySettings
    case folderAccess

    var id: String { rawValue }

    var title: String {
        switch self {
        case .store:
            return "Store"
        case .help:
            return "Help"
        case .batterySettings:
            return "Battery Settings"
        case .folderAccess:
            return "Folder Access"
        }
    }
}

struct HomeMenuSheetView: View {
    var sheet: HomeMenuSheet
    var onOptimizationProfileChanged: (TaptionEncodingOptimizationProfile) -> Void = { _ in }
    var loadVideoFolders: () -> [URL] = { [] }
    var onConnectVideoFolders: ([URL]) -> String? = { _ in "Folder access is unavailable." }
    var purchaseService: PurchaseServing?
    var isFirstStarPurchase = true
    var onWalletChanged: () -> Void = {}
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                TaptionTheme.appBackground
                    .ignoresSafeArea()

                content
            }
            .navigationTitle(sheet.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch sheet {
        case .store:
            StoreSheetView(
                service: purchaseService,
                isFirstStarPurchase: isFirstStarPurchase,
                onWalletChanged: onWalletChanged
            )
        case .help:
            HelpSheetContentView()
        case .batterySettings:
            BatterySettingsSheetContentView(
                onOptimizationProfileChanged: onOptimizationProfileChanged
            )
        case .folderAccess:
            VideoFolderAccessSettingsView(loadFolders: loadVideoFolders, onConnect: onConnectVideoFolders)
        }
    }
}

struct VideoFolderAccessSettingsView: View {
    var loadFolders: () -> [URL]
    var onConnect: ([URL]) -> String?
    @State private var folders: [URL] = []
    @State private var showsPicker = false
    @State private var connectionError: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Allow access to your video folders")
                    .font(.headline)
                    .foregroundStyle(TaptionTheme.primaryText)
                Text("Select a parent folder to allow access to everything inside it, including subfolders. BOKKI remembers your selection for future playback and previous/next navigation.")
                    .foregroundStyle(TaptionTheme.mutedText)
                Text("iOS requires you to select each storage location. Access to every folder on the device cannot be granted at once.")
                    .font(.footnote)
                    .foregroundStyle(TaptionTheme.mutedText)

                Button {
                    showsPicker = true
                } label: {
                    Label(folders.isEmpty ? "Allow Folder Access" : "Add Folders", systemImage: "folder.badge.plus")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(.borderedProminent)
                .tint(TaptionTheme.accent)
                .foregroundStyle(TaptionTheme.appBackground)
                .accessibilityIdentifier("folderAccess.add")

                Text("Tap Browse at the bottom to choose On My iPhone, iCloud Drive, or another location. Open the desired folder and tap Open at the top right. You can also select several folders together.")
                    .font(.footnote)
                    .foregroundStyle(TaptionTheme.mutedText)

                Text("Connected Folders (\(folders.count))")
                    .font(.headline)
                    .foregroundStyle(TaptionTheme.primaryText)
                    .accessibilityIdentifier("folderAccess.count")
                if folders.isEmpty {
                    Text("No folders connected yet.")
                        .foregroundStyle(TaptionTheme.mutedText)
                }
                ForEach(folders, id: \.self) { folder in
                    Label {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(folder.lastPathComponent)
                                .foregroundStyle(TaptionTheme.primaryText)
                            Text("Includes all subfolders")
                                .font(.caption)
                                .foregroundStyle(TaptionTheme.mutedText)
                        }
                    } icon: {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(TaptionTheme.accent)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(TaptionTheme.surface, in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("folderAccess.connected")
                }
            }
            .padding(18)
        }
        .onAppear { folders = loadFolders() }
        .sheet(isPresented: $showsPicker) {
            QueuePreviewFolderAccessPresenter(directoryURL: nil, isPresented: $showsPicker,
                allowsMultipleSelection: true) { urls in
                guard !urls.isEmpty else { return }
                connectionError = onConnect(urls)
                folders = loadFolders()
            }
        }
        .alert("Folder Access", isPresented: Binding(
            get: { connectionError != nil }, set: { if !$0 { connectionError = nil } }
        )) {
            Button("OK", role: .cancel) { connectionError = nil }
        } message: {
            Text(connectionError ?? "")
        }
    }
}

private struct HelpSheetContentView: View {
    private let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "00.00.00"
    private let buildNumber = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                SheetInfoCard(
                    title: "Version",
                    rows: [
                        ("Name", AppConfiguration().appName),
                        ("App", appVersion),
                        ("Build", buildNumber)
                    ]
                )

                WebsiteSupportContentView()

                DeviceInfoContentView()

                DiagnosticsSettingsSection()

                OpenSourceNoticesContentView()
            }
            .padding(18)
        }
    }
}

private struct WebsiteSupportContentView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Website & Support")
                .font(.headline)
                .foregroundStyle(.white)

            link("Website", icon: "globe", destination: AppConfiguration.marketingURL, id: "help.website")
            link("Support", icon: "questionmark.circle", destination: AppConfiguration.supportURL, id: "help.support")
            link("Privacy Policy", icon: "hand.raised", destination: AppConfiguration.privacyPolicyURL, id: "help.privacy")
            link("Open-source Information", icon: "doc.text", destination: AppConfiguration.openSourceURL, id: "help.open-source")
            link("Email Support", icon: "envelope", destination: AppConfiguration.supportEmailURL, id: "help.email")

            Text(AppConfiguration.supportEmail)
                .font(.caption)
                .foregroundStyle(TaptionTheme.mutedText)
                .textSelection(.enabled)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(TaptionTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(TaptionTheme.border, lineWidth: 1)
        )
    }

    private func link(_ title: String, icon: String, destination: URL, id: String) -> some View {
        Link(destination: destination) {
            Label(title, systemImage: icon)
                .font(.subheadline)
                .foregroundStyle(TaptionTheme.accent)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .accessibilityIdentifier(id)
        .accessibilityValue(destination.absoluteString)
    }
}

private struct BatterySettingsSheetContentView: View {
    @State private var settings: BatteryEncodingSettings
    @State private var optimizationSliderValue: Double
    private let onOptimizationProfileChanged: (TaptionEncodingOptimizationProfile) -> Void

    init(onOptimizationProfileChanged: @escaping (TaptionEncodingOptimizationProfile) -> Void) {
        let loadedSettings = BatteryEncodingSettings.load()
        self._settings = State(initialValue: loadedSettings)
        self._optimizationSliderValue = State(initialValue: loadedSettings.optimizationProfile.sliderValue)
        self.onOptimizationProfileChanged = onOptimizationProfileChanged
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Encoding Optimization")
                            .font(.headline)
                            .foregroundStyle(.white)

                        Spacer()

                        Text(settings.optimizationProfile.menuTitle)
                            .font(.headline)
                            .foregroundStyle(TaptionTheme.accent)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }

                    Slider(
                        value: Binding(
                            get: { optimizationSliderValue },
                            set: { updateOptimizationProfile(TaptionEncodingOptimizationProfile.fromSliderValue($0)) }
                        ),
                        in: 0...2,
                        step: 1
                    )
                    .tint(TaptionTheme.accent)

                    HStack(alignment: .top) {
                        ForEach(TaptionEncodingOptimizationProfile.allCases, id: \.self) { profile in
                            Text(profile.menuTitle)
                                .font(.caption2.weight(profile == settings.optimizationProfile ? .bold : .regular))
                                .foregroundStyle(profile == settings.optimizationProfile ? TaptionTheme.accent : TaptionTheme.mutedText)
                                .frame(maxWidth: .infinity, alignment: alignment(for: profile))
                                .multilineTextAlignment(textAlignment(for: profile))
                        }
                    }

                    Text(settings.optimizationProfile.detailText)
                        .font(.caption)
                        .foregroundStyle(Color.white.opacity(0.68))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(TaptionTheme.surface)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(TaptionTheme.border, lineWidth: 1)
                )

                VStack(alignment: .leading, spacing: 16) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Battery Limit")
                            .font(.headline)
                            .foregroundStyle(.white)

                        Spacer()

                        Text("\(settings.batteryLimitPercent)%")
                            .font(.headline.monospacedDigit())
                            .foregroundStyle(TaptionTheme.accent)
                    }

                    Slider(
                        value: Binding(
                            get: { Double(settings.batteryLimitPercent) },
                            set: { updateBatteryLimit(Int($0.rounded())) }
                        ),
                        in: BatteryEncodingSettings.sliderRange,
                        step: 1
                    )
                    .tint(TaptionTheme.accent)

                    HStack {
                        Text("\(BatteryEncodingSettings.minimumLimitPercent)%")
                        Spacer()
                        Text("\(BatteryEncodingSettings.maximumLimitPercent)%")
                    }
                    .font(.caption)
                    .foregroundStyle(TaptionTheme.mutedText)

                    Text("Encoding cannot start at or below the selected battery level.")
                        .font(.caption)
                        .foregroundStyle(Color.white.opacity(0.68))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(TaptionTheme.surface)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(TaptionTheme.border, lineWidth: 1)
                )

                Toggle(isOn: Binding(
                    get: { settings.powerConnectedOnly },
                    set: { updatePowerConnectedOnly($0) }
                )) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Power Connected Only")
                            .font(.headline)
                            .foregroundStyle(.white)
                        Text("Encoding can start only while the device is connected to power.")
                            .font(.caption)
                            .foregroundStyle(Color.white.opacity(0.68))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .tint(TaptionTheme.accent)
                .padding(14)
                .background(TaptionTheme.surface)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(TaptionTheme.border, lineWidth: 1)
                )
            }
            .padding(18)
        }
    }

    private func updateBatteryLimit(_ limit: Int) {
        settings.batteryLimitPercent = BatteryEncodingSettings.clampLimitPercent(limit)
        settings.save()
    }

    private func updatePowerConnectedOnly(_ isEnabled: Bool) {
        settings.powerConnectedOnly = isEnabled
        settings.save()
    }

    private func updateOptimizationProfile(_ profile: TaptionEncodingOptimizationProfile) {
        optimizationSliderValue = profile.sliderValue
        guard settings.optimizationProfile != profile else {
            return
        }
        settings.optimizationProfile = profile
        settings.save()
        onOptimizationProfileChanged(profile)
    }

    private func alignment(for profile: TaptionEncodingOptimizationProfile) -> Alignment {
        switch profile {
        case .batterySaver:
            return .leading
        case .balanced:
            return .center
        case .performance:
            return .trailing
        }
    }

    private func textAlignment(for profile: TaptionEncodingOptimizationProfile) -> TextAlignment {
        switch profile {
        case .batterySaver:
            return .leading
        case .balanced:
            return .center
        case .performance:
            return .trailing
        }
    }
}

/// Anonymous diagnostics opt-out. Changes apply to the SDK immediately.
struct DiagnosticsSettingsSection: View {
    @AppStorage(DiagnosticsConsent.defaultsKey) private var isSharingEnabled = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Diagnostics & Analytics")
                .font(.headline)
                .foregroundStyle(.white)

            Toggle(isOn: Binding(
                get: { isSharingEnabled },
                set: { newValue in
                    isSharingEnabled = newValue
                    ProductAnalytics.setSharingEnabled(newValue)
                }
            )) {
                Text("Share Anonymous Diagnostics")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
            }
            .tint(TaptionTheme.accent)
            .accessibilityIdentifier("help.diagnostics.share")

            Text("Only anonymous codec compatibility and error logs are sent. Video file names and personal information are never included.")
                .font(.caption)
                .foregroundStyle(Color.white.opacity(0.68))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(TaptionTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(TaptionTheme.border, lineWidth: 1)
        )
    }
}

private struct OpenSourceNoticesContentView: View {
    private let shippedNotices = TaptionOpenSourceNoticeCatalog.shippedComponents

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Open Source Notices")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)

            Text("These notices identify open-source components and package metadata used to produce this build. Separately distributed binary SDK terms are identified independently.")
                .font(.subheadline)
                .foregroundStyle(Color.white.opacity(0.72))
                .fixedSize(horizontal: false, vertical: true)

            OpenSourceNoticeSection(
                title: "Current Build Dependencies",
                notices: shippedNotices
            )
        }
    }
}

private struct OpenSourceNoticeSection: View {
    var title: String
    var notices: [TaptionOpenSourceNoticeEntry]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.headline)
                .foregroundStyle(.white)

            ForEach(notices) { notice in
                OpenSourceNoticeRow(notice: notice)
            }
        }
    }
}

private struct OpenSourceNoticeRow: View {
    var notice: TaptionOpenSourceNoticeEntry
    @State private var isExpanded = false
    @State private var licenseText: String?
    @State private var didLoadLicenseText = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(notice.name)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)

            Text(notice.summary)
                .font(.caption)
                .foregroundStyle(Color.white.opacity(0.68))
                .fixedSize(horizontal: false, vertical: true)

            DisclosureGroup(isExpanded: $isExpanded) {
                if let licenseText {
                    Text(licenseText)
                        .font(.caption2.monospaced())
                        .foregroundStyle(Color.white.opacity(0.62))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 6)
                } else if didLoadLicenseText {
                    Text("Required notice text is unavailable in this build.")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(TaptionTheme.coral)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } label: {
                Text("Notices and Licenses")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(TaptionTheme.accent)
            }
            .tint(TaptionTheme.accent)
            .onChange(of: isExpanded) { _, expanded in
                guard expanded, !didLoadLicenseText else { return }
                didLoadLicenseText = true
                licenseText = TaptionOpenSourceNoticeTextLoader.licenseText(for: notice)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(TaptionTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(TaptionTheme.border, lineWidth: 1)
        )
    }
}

private struct DeviceInfoContentView: View {
    @State private var report = HW_CodecCapabilityProbe.makeReport()
    @State private var reportSaveMessage: ReportSaveMessage?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Device Info")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)

            SheetInfoCard(
                title: "Device",
                rows: [
                    ("Model", report.modelDisplayName),
                    ("OS", "\(report.systemName) \(report.systemVersion)"),
                    ("Probe", "\(report.probeResolution.width)x\(report.probeResolution.height)"),
                    ("Checked", generatedAtText)
                ]
            )

            SheetInfoCard(
                title: "Input Scope",
                rows: [
                    ("Now(HW)", "\(runtimeReadiness.nowHardwareVideoCodecs.count) video codecs"),
                    ("Now(SW)", "\(runtimeReadiness.nowSoftwareVideoCodecs.count) video codecs"),
                    ("Now(HW/SW)", "\(runtimeReadiness.nowMixedVideoCodecs.count) video codecs"),
                    ("Needs HW", "\(runtimeReadiness.needsHardwareVideoCodecs.count) hardware-gated codecs"),
                    ("Plan", "\(TaptionLaunchSupportCatalog.plannedInputVideoCodecs.count) roadmap codecs"),
                    ("Out", "H.265 / \(TaptionLaunchSupportCatalog.supportedOutputContainerSummary)")
                ]
            )

            Button {
                saveDeviceReport()
            } label: {
                Label("Save Device Report", systemImage: "square.and.arrow.down")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(TaptionTheme.accentButtonText)
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
            }
            .buttonStyle(.plain)
            .background(TaptionTheme.accent)
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(TaptionTheme.accent.opacity(0.65), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            if let reportSaveMessage {
                Text(reportSaveMessage.text)
                    .font(.caption)
                    .foregroundStyle(reportSaveMessage.isError ? TaptionTheme.coral : TaptionTheme.mutedText)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("Video Codec Paths")
                    .font(.headline)
                    .foregroundStyle(.white)

                Text("Now(HW), Now(SW), mixed, hardware-gated, and roadmap-only input states are evaluated for this installed device.")
                    .font(.caption)
                    .foregroundStyle(TaptionTheme.mutedText)
                    .fixedSize(horizontal: false, vertical: true)

                if allVideoCapabilities.isEmpty {
                    Text("No video codec probe results are available.")
                        .font(.caption)
                        .foregroundStyle(TaptionTheme.mutedText)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ForEach(allVideoCapabilities) { capability in
                        DeviceVideoCodecCapabilityRow(
                            capability: capability,
                            runtimeAvailability: report.runtimeAvailability(for: capability.videoCodec),
                            routeSelection: report.routeSelection(for: capability.videoCodec)
                        )
                    }
                }
            }
            .padding(14)
            .background(TaptionTheme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(TaptionTheme.border, lineWidth: 1)
            )

            VStack(alignment: .leading, spacing: 10) {
                Text("Audio Codec Paths")
                    .font(.headline)
                    .foregroundStyle(.white)

                Text("App and Device badges are evaluated separately for this installed device.")
                    .font(.caption)
                    .foregroundStyle(TaptionTheme.mutedText)
                    .fixedSize(horizontal: false, vertical: true)

                if allAudioCapabilities.isEmpty {
                    Text("No audio codec probe results are available.")
                        .font(.caption)
                        .foregroundStyle(TaptionTheme.mutedText)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ForEach(allAudioCapabilities) { capability in
                        DeviceAudioCodecCapabilityRow(capability: capability)
                    }
                }
            }
            .padding(14)
            .background(TaptionTheme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(TaptionTheme.border, lineWidth: 1)
            )

            Text("Device results apply only to this installed device. Planned input rows are roadmap entries and are not runnable in this build.")
                .font(.footnote)
                .foregroundStyle(Color.white.opacity(0.58))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var allVideoCapabilities: [TaptionCodecHardwareCapability] {
        report.videoCapabilities.sorted { lhs, rhs in
            let lhsPriority = videoSortPriority(lhs)
            let rhsPriority = videoSortPriority(rhs)
            if lhsPriority != rhsPriority {
                return lhsPriority < rhsPriority
            }
            if lhs.isSupportedOnInstalledDevice != rhs.isSupportedOnInstalledDevice {
                return lhs.isSupportedOnInstalledDevice
                    && !rhs.isSupportedOnInstalledDevice
            }
            return lhs.videoCodec.displayName < rhs.videoCodec.displayName
        }
    }

    private var runtimeReadiness: TaptionLaunchInputRuntimeReadinessReport {
        report.runtimeInputReadinessReport
    }

    private func videoSortPriority(_ capability: TaptionCodecHardwareCapability) -> Int {
        switch report.runtimeAvailability(for: capability.videoCodec) {
        case .nowHardware:
            return 0
        case .nowMixed:
            return 1
        case .nowSoftware:
            return 2
        case .needsHardware:
            return 3
        case .planned:
            return 4
        case .unsupported:
            return 5
        }
    }

    private var allAudioCapabilities: [TaptionAudioCodecHardwareCapability] {
        report.audioCapabilities.sorted { lhs, rhs in
            if lhs.isInputSupportedByCurrentBuild != rhs.isInputSupportedByCurrentBuild {
                return lhs.isInputSupportedByCurrentBuild
                    && !rhs.isInputSupportedByCurrentBuild
            }
            if lhs.isSupportedOnInstalledDevice != rhs.isSupportedOnInstalledDevice {
                return lhs.isSupportedOnInstalledDevice
                    && !rhs.isSupportedOnInstalledDevice
            }
            return lhs.audioCodec.displayName < rhs.audioCodec.displayName
        }
    }

    private var generatedAtText: String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: report.generatedAt)
    }

    private func saveDeviceReport() {
        do {
            let freshReport = HW_CodecCapabilityProbe.makeReport()
            let snapshot = HW_DeviceCodecReportStore.makeSnapshot(
                report: freshReport,
                routeSimulationSummary: HW_CodecRouteSimulator.summary(),
                createdAt: freshReport.generatedAt
            )
            let fileURL = try HW_DeviceCodecReportStore.save(snapshot: snapshot)
            report = freshReport
            reportSaveMessage = ReportSaveMessage(
                text: "Saved \(fileURL.lastPathComponent)",
                isError: false
            )
            AppLogger.info(
                "Device codec report saved",
                category: .app,
                metadata: [
                    "file": fileURL.lastPathComponent,
                    "model": freshReport.modelIdentifier
                ]
            )
        } catch {
            reportSaveMessage = ReportSaveMessage(
                text: HomeErrorPresenter.cardDetail(
                    summary: "The device report could not be saved.",
                    recovery: "Try saving the report again from Help.",
                    error: error
                ),
                isError: true
            )
            AppLogger.error(
                "Device codec report save failed",
                category: .app,
                metadata: ["error": error.localizedDescription]
            )
        }
    }

    private struct ReportSaveMessage: Equatable {
        var text: String
        var isError: Bool
    }
}

private struct DeviceVideoCodecCapabilityRow: View {
    var capability: TaptionCodecHardwareCapability
    var runtimeAvailability: TaptionLaunchInputRuntimeAvailability
    var routeSelection: TaptionCodecRouteSelection

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(capability.videoCodec.displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(titleColor)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    CodecSupportPill(
                        label: "App",
                        text: appSupportText,
                        isActive: runtimeAvailability.isExecutableNow
                    )
                    CodecSupportPill(
                        label: "Device",
                        text: deviceSupportText,
                        isActive: capability.isSupportedOnInstalledDevice
                    )
                }

                Text(preferredPathSummary)
                    .font(.caption)
                    .foregroundStyle(detailColor)
                    .lineLimit(2)
            }

            Spacer(minLength: 10)

            CapabilityBadge(label: "Decode", value: capability.hardwareDecodeSupported, trueText: "HW", falseText: "SW")
            CapabilityBadge(label: "Encode", value: capability.hardwareEncodeSupported, trueText: "HW", falseText: "SW")
        }
        .padding(10)
        .background(rowBackground)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var preferredPathSummary: String {
        switch runtimeAvailability {
        case .nowHardware:
            return "Current app input: \(routeSelection.displayTitle). Hardware path to H.265 output."
        case .nowSoftware:
            return "Current app input: \(routeSelection.displayTitle). Software path to H.265 output."
        case .nowMixed:
            return "Current app input: \(routeSelection.displayTitle). Mixed HW/SW path to H.265 output."
        case .needsHardware:
            return "Current app input: Needs Apple-native hardware for H.265 output on this device."
        case .planned:
            return "Roadmap input: H.265 output planned, not executable in this build."
        case .unsupported:
            break
        }

        switch (capability.hardwareDecodeSupported, capability.hardwareEncodeSupported) {
        case (.some(true), .some(true)):
            return "Device path: HW decode + HW encode"
        case (.some(true), .some(false)):
            return "Device path: HW decode + SW encode"
        case (.some(false), .some(true)):
            return "Device path: SW decode + HW encode"
        case (.some(false), .some(false)):
            return "Device path: SW only"
        case (.some(true), .none):
            return "Device path: HW decode. Encode probe unavailable"
        case (.none, .some(true)):
            return "Device path: HW encode. Decode probe unavailable"
        default:
            return capability.coreMediaCodecType == nil
                ? "Device path: Software catalog only"
                : "Device path: Probe unavailable"
        }
    }

    private var appSupportText: String {
        runtimeAvailability.displayName
    }

    private var deviceSupportText: String {
        capability.isSupportedOnInstalledDevice ? "HW" : "No HW"
    }

    private var rowBackground: Color {
        runtimeAvailability.isExecutableNow || capability.shouldHighlightInDeviceInfo
            ? Color.white.opacity(0.045)
            : Color.white.opacity(0.025)
    }

    private var titleColor: Color {
        runtimeAvailability.isExecutableNow || capability.shouldHighlightInDeviceInfo
            ? .white
            : Color.white.opacity(0.42)
    }

    private var detailColor: Color {
        runtimeAvailability.isExecutableNow || capability.shouldHighlightInDeviceInfo
            ? Color.white.opacity(0.52)
            : Color.white.opacity(0.32)
    }
}

private struct DeviceAudioCodecCapabilityRow: View {
    var capability: TaptionAudioCodecHardwareCapability

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(capability.audioCodec.displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(titleColor)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    CodecSupportPill(
                        label: "App",
                        text: capability.isInputSupportedByCurrentBuild ? "Now" : "No",
                        isActive: capability.isInputSupportedByCurrentBuild
                    )
                    CodecSupportPill(
                        label: "Device",
                        text: capability.isSupportedOnInstalledDevice ? "Native" : "No Native",
                        isActive: capability.isSupportedOnInstalledDevice
                    )
                }

                Text(preferredPathSummary)
                    .font(.caption)
                    .foregroundStyle(detailColor)
                    .lineLimit(2)
            }

            Spacer(minLength: 10)

            CapabilityBadge(
                label: "Decode",
                value: capability.nativeDecodeSupported,
                trueText: "Native",
                falseText: "SW"
            )
            CapabilityBadge(
                label: "Encode",
                value: capability.nativeEncodeSupported,
                trueText: "Native",
                falseText: "SW"
            )
        }
        .padding(10)
        .background(rowBackground)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var preferredPathSummary: String {
        if capability.isInputSupportedByCurrentBuild {
            return "Current app input: Supported now"
        }

        if capability.mp4CopySupported || capability.movCopySupported {
            return "Device path: Copy \(copyTargets)"
        }
        if capability.nativeDecodeSupported && capability.nativeEncodeSupported {
            return "Device path: Native decode + Native encode"
        }
        if capability.nativeDecodeSupported {
            return "Device path: Native decode + SW encode"
        }
        if capability.nativeEncodeSupported {
            return "Device path: SW decode + Native encode"
        }
        return "Device path: SW only"
    }

    private var copyTargets: String {
        var containers: [String] = []
        if capability.mp4CopySupported {
            containers.append("MP4")
        }
        if capability.movCopySupported {
            containers.append("MOV")
        }
        return containers.joined(separator: ", ")
    }

    private var rowBackground: Color {
        capability.shouldHighlightInDeviceInfo ? Color.white.opacity(0.045) : Color.white.opacity(0.025)
    }

    private var titleColor: Color {
        capability.shouldHighlightInDeviceInfo ? .white : Color.white.opacity(0.42)
    }

    private var detailColor: Color {
        capability.shouldHighlightInDeviceInfo ? Color.white.opacity(0.52) : Color.white.opacity(0.32)
    }
}

private struct CodecSupportPill: View {
    var label: String
    var text: String
    var isActive: Bool

    var body: some View {
        Text("\(label) \(text)")
            .font(.caption2.weight(.bold))
            .foregroundStyle(isActive ? TaptionTheme.accent : Color.white.opacity(0.46))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(isActive ? TaptionTheme.accent.opacity(0.13) : Color.white.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

private struct CapabilityBadge: View {
    var label: String
    var value: Bool?
    var trueText: String = "HW"
    var falseText: String = "SW"

    var body: some View {
        VStack(spacing: 2) {
            Text(label)
                .font(.caption2.weight(.medium))
                .foregroundStyle(Color.white.opacity(0.54))

            Text(text)
                .font(.caption.weight(.bold))
                .foregroundStyle(color)
        }
        .frame(minWidth: 54)
    }

    private var text: String {
        switch value {
        case .some(true):
            return trueText
        case .some(false):
            return falseText
        case .none:
            return "N/A"
        }
    }

    private var color: Color {
        switch value {
        case .some(true):
            return TaptionTheme.success
        case .some(false):
            return Color.white.opacity(0.66)
        case .none:
            return Color.white.opacity(0.42)
        }
    }
}

private struct SheetInfoCard: View {
    var title: String
    var rows: [(String, String)]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.headline)
                .foregroundStyle(.white)

            ForEach(rows, id: \.0) { row in
                HStack(alignment: .top, spacing: 10) {
                    Text(row.0)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(TaptionTheme.accent)
                        .frame(width: 52, alignment: .leading)

                    Text(row.1)
                        .font(.subheadline)
                        .foregroundStyle(Color.white.opacity(0.7))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(TaptionTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(TaptionTheme.border, lineWidth: 1)
        )
    }
}
