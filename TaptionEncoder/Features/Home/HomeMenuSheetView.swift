import SwiftUI
import UIKit

enum HomeMenuSheet: String, Identifiable {
    case store
    /// The daily launch promotion and the Star badge: the store plus a free ad option.
    case starPromotion
    case help
    case openSourceLicenses
    case batterySettings
    case folderAccess

    var id: String { rawValue }

    var title: String {
        switch self {
        case .store:
            return "Store"
        case .starPromotion:
            return "Get Stars"
        case .help:
            return "Help"
        case .openSourceLicenses:
            return "Open Source Licenses"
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
    var onWatchAd: () -> Void = {}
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
        case .starPromotion:
            StoreSheetView(
                service: purchaseService,
                isFirstStarPurchase: isFirstStarPurchase,
                showsPromotionHeader: true,
                onWatchAd: onWatchAd,
                onWalletChanged: onWalletChanged
            )
        case .help:
            HelpSheetContentView()
        case .openSourceLicenses:
            OpenSourceNoticesContentView()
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

                DiagnosticsSettingsSection()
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
                Text("Share Diagnostics")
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
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("This app includes the open-source software below. Tap a name to read its license.")
                    .font(.subheadline)
                    .foregroundStyle(Color.white.opacity(0.72))
                    .fixedSize(horizontal: false, vertical: true)

                OpenSourceNoticeSection(notices: shippedNotices)
            }
            .padding(18)
        }
    }
}

private struct OpenSourceNoticeSection: View {
    var notices: [TaptionOpenSourceNoticeEntry]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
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
                Text(notice.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.leading)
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
