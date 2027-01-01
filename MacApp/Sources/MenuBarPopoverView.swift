import AppKit
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Colours of the iOS app's dark theme (`TaptionTheme`), kept local so the Mac app does not pull in the iOS design system.
enum MacTheme {
    static let background = Color(red: 0x0F / 255, green: 0x19 / 255, blue: 0x1E / 255)
    static let surface = Color(red: 0x1D / 255, green: 0x33 / 255, blue: 0x3D / 255)
    static let border = Color(red: 0x2F / 255, green: 0x46 / 255, blue: 0x50 / 255)
    static let muted = Color(red: 0x9A / 255, green: 0xAF / 255, blue: 0xBA / 255)
    static let text = Color(red: 0xE8 / 255, green: 0xF3 / 255, blue: 0xF7 / 255)
    static let accent = Color(red: 0x6D / 255, green: 0xD0 / 255, blue: 0xE5 / 255)
    static let star = Color(red: 0xE2 / 255, green: 0xB5 / 255, blue: 0x4E / 255)
    static let gold = Color(red: 0xF4 / 255, green: 0xD2 / 255, blue: 0x7A / 255)
}

struct MenuBarPopoverView: View {
    @Bindable var model: MacEncoderModel
    @State private var isShowingStore: Bool
    @State private var isDropTargeted = false
    @State private var showHub = false
    @State private var showingPhotos = false
    @State private var photoSelection: [PhotosPickerItem] = []

    /// Closes the popover; nil where the popover is shown in an ordinary window (the debug preview).
    let close: (() -> Void)?

    init(model: MacEncoderModel, startsInStore: Bool = false, close: (() -> Void)? = nil) {
        self.model = model
        self.close = close
        _isShowingStore = State(initialValue: startsInStore)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if isShowingStore {
                MacStoreView(model: model) { isShowingStore = false }
            } else {
                dropZone
                if !model.items.isEmpty { queue }
                settingsDisclosure
                if model.settingsExpanded { settingsPanel }
                destinationMenu
                if let message = model.message {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(MacTheme.gold)
                        .fixedSize(horizontal: false, vertical: true)
                }
                actions
            }
        }
        .padding(14)
        .frame(width: 340)
        .sheet(isPresented:$showHub) { VStack { EncoderHubPanel(); Button("Done") { showHub = false } }.padding() }
        .background(MacTheme.background)
        .foregroundStyle(MacTheme.text)
        .task {
            await model.start()
            if ProcessInfo.processInfo.arguments.contains("--check-badge") {
                print("Encoder purchase refresh finished, badge:", model.isUnlimited ? "∞" : "balance")
                fflush(stdout)
            }
        }
        .photosPicker(isPresented: $showingPhotos, selection: $photoSelection, matching: .videos)
        .onChange(of: photoSelection) { _, picks in
            guard !picks.isEmpty else { return }
            photoSelection = []
            Task { await model.addPhotos(picks) }
        }
    }

    private var settingsDisclosure: some View {
        Button { model.settingsExpanded.toggle() } label: {
            HStack(spacing: 8) {
                Image(systemName: "slider.horizontal.3")
                Text(model.settings.summary).font(.body.weight(.medium)).foregroundStyle(MacTheme.text)
                Spacer(minLength: 0)
                Image(systemName: model.settingsExpanded ? "chevron.up" : "chevron.down")
                    .font(.callout.bold())
            }
            .foregroundStyle(MacTheme.accent)
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(MacTheme.surface, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(model.settingsExpanded ? String(localized: "Hide settings") : String(localized: "Show settings"))
        .accessibilityLabel("Encoding settings")
        .accessibilityValue(model.settings.summary + ", " + (model.settingsExpanded
            ? String(localized: "Expanded") : String(localized: "Collapsed")))
        .accessibilityIdentifier("mac.encoding.settings")
    }

    private func deviceMenu(_ title: String, presets: [TaptionOutputResolutionPreset]) -> some View {
        Menu(title) {
            ForEach(presets, id: \.self) { preset in
                Button {
                    model.settings.resolution = preset
                } label: {
                    if model.settings.resolution == preset {
                        Label(preset.quickTitle, systemImage: "checkmark")
                    } else {
                        Text(preset.quickTitle)
                    }
                }
            }
        }
    }

    private var settingsPanel: some View {
        Grid(horizontalSpacing: 16, verticalSpacing: 6) {
            GridRow {
                Text("Codec").gridColumnAlignment(.leading)
                choices([.hevc, .h264], selection: $model.settings.codec) { $0 == .hevc ? "H.265" : "H.264" }
            }
            GridRow {
                Text("Resolution")
                Menu {
                    Picker("Resolution", selection: $model.settings.resolution) {
                        ForEach(TaptionOutputResolutionPreset.standard, id: \.self) { preset in
                            Text(MacOutputSettings.title(for: preset)).tag(preset)
                        }
                    }.pickerStyle(.inline)
                    Section("Quick Settings") {
                        deviceMenu("iPhone", presets: TaptionOutputResolutionPreset.phones)
                        deviceMenu("iPad", presets: TaptionOutputResolutionPreset.pads)
                    }
                } label: {
                    HStack {
                        Text(MacOutputSettings.title(for: model.settings.resolution))
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down").font(.callout)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(MacTheme.surface, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(.plain)
                .accessibilityLabel("Resolution")
                .accessibilityValue(MacOutputSettings.title(for: model.settings.resolution))
            }
            GridRow {
                Text("Format")
                choices(TaptionCodecOutputCatalog.selectableContainers, selection: $model.settings.container) {
                    $0.defaultFileExtension.uppercased()
                }
            }
        }
        .font(.body)
        .padding(.horizontal, 6)
        .disabled(model.isConverting)
        .opacity(model.isConverting ? 0.7 : 1)
    }

    private func choices<Value: Hashable>(_ values: [Value], selection: Binding<Value>,
                                          title: @escaping (Value) -> String) -> some View {
        HStack(spacing: 2) {
            ForEach(values, id: \.self) { value in
                let selected = selection.wrappedValue == value
                Button { selection.wrappedValue = value } label: {
                    Text(title(value))
                        .font(.body.weight(selected ? .semibold : .regular))
                        .frame(maxWidth: .infinity, minHeight: 24)
                        .foregroundStyle(selected ? MacTheme.background : MacTheme.text)
                        .background(selected ? MacTheme.accent : Color.clear, in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(MacTheme.surface, in: RoundedRectangle(cornerRadius: 7))
    }

    private var header: some View {
        HStack(spacing: 8) {
            Menu {
                Button("Add from Photos…") { showingPhotos = true }
                    .disabled(model.isConverting || model.isImporting)
                Divider()
                destinationOptions
                Divider()
                Button("BYOA") { showHub = true }
                if model.agent.connected {
                    Toggle("Allow AI Agent requests", isOn: Binding(get: { model.agent.enabled }, set: { model.agent.enabled = $0 }))
                    if model.agent.pending != nil || model.agent.cancellation != nil {
                        Button("Review AI encoding request") { model.agent.review() }
                    }
                    Divider()
                }
                Button("Restore Purchases") { Task { await model.restorePurchases() } }
                Divider()
                Button("Quit BOKKI Encoder") { NSApp.terminate(nil) }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Menu")

            Text("BOKKI Encoder").font(.headline)
            if model.agent.pending != nil || model.agent.cancellation != nil {
                Button("AI") { model.agent.review() }
                    .help("Review AI encoding request")
                    .accessibilityLabel("Review AI encoding request")
            }
            Spacer()
            Button {
                isShowingStore.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "star.fill").foregroundStyle(MacTheme.star)
                    if model.isUnlimited {
                        Image(systemName: "infinity")
                            .onAppear {
                                if ProcessInfo.processInfo.arguments.contains("--check-badge") {
                                    print("Encoder infinity badge appeared")
                                    fflush(stdout)
                                }
                            }
                    } else {
                        Text("\(model.starBalance)").monospacedDigit()
                        Text("Buy").foregroundStyle(MacTheme.accent)
                    }
                }
                .font(.callout.weight(.semibold))
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(MacTheme.surface, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(model.isUnlimited ? String(localized: "Unlimited Stars") : String(localized: "Buy Stars. Balance \(model.starBalance)"))

            if let close {
                Button(action: close) {
                    Image(systemName: "xmark").font(.callout.weight(.semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(MacTheme.muted)
                .help(String(localized: "Close"))
                .accessibilityLabel(String(localized: "Close"))
            }
        }
    }

    private var dropZone: some View {
        Button(action: chooseFiles) {
            VStack(spacing: 4) {
                Image(systemName: "square.and.arrow.down").font(.title3)
                Text(model.isImporting ? String(localized: "Adding videos…") : String(localized: "Drop videos or folders, or click to choose"))
                    .font(.callout)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
            .foregroundStyle(isDropTargeted ? MacTheme.accent : MacTheme.muted)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(isDropTargeted ? MacTheme.accent : MacTheme.border, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.isConverting || model.isImporting)
        .dropDestination(for: URL.self) { urls, _ in
            guard !model.isConverting, !model.isImporting, urls.contains(where: \.isFileURL) else { return false }
            Task { await model.add(urls: urls) }
            return true
        } isTargeted: { isDropTargeted = $0 }
    }

    private var queue: some View {
        ScrollView {
            LazyVStack(spacing: 6) {
                ForEach(model.items) { item in
                    let row = MacQueueRow(item: item, reveal: model.reveal, play: model.play)
                    if item.state == .waiting {
                        row.draggable(item.id.uuidString)
                            .dropDestination(for: String.self) { values, _ in
                                guard let first = values.first, let id = UUID(uuidString: first) else { return false }
                                return model.reorder(id, onto: item.id)
                            }
                            .contextMenu {
                                Button("Remove") { model.remove(item) }
                            }
                    } else { row }
                }
            }
        }
        .frame(maxHeight: min(320, CGFloat(model.items.count) * 64))
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var destinationOptions: some View {
        Button("Automatic Save Location") { model.restoreAutomaticSaving() }
            .disabled(model.isConverting || model.outputFolderURL == nil)
        Button("Change Output Folder…") { model.chooseOutputFolder() }
            .disabled(model.isConverting)
        if model.outputFolderURL != nil {
            Button("Open Output Folder") { model.openOutputFolder() }
        }
    }

    private var destinationMenu: some View {
        let title = model.outputFolderName ?? String(localized: "Automatic Save Location")
        return Menu {
            destinationOptions
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "folder").foregroundStyle(MacTheme.accent)
                Text(title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(MacTheme.text)
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down").foregroundStyle(MacTheme.accent)
            }
            .font(.callout.weight(.medium))
            .padding(.horizontal, 10)
            .frame(height: 28)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .disabled(model.isConverting && model.outputFolderURL == nil)
        .accessibilityLabel("Output Folder")
        .accessibilityValue(title)
        .help(model.outputFolderURL?.path ?? String(localized: "Files save beside the originals. Folder imports create a sibling folder. Videos picked from Photos save to Photos."))
    }

    private var actions: some View {
        HStack(spacing: 8) {
            if model.items.contains(where: \.isFinished) {
                Button("Clear Finished") { model.clearFinished() }
                    .buttonStyle(MacSecondaryButtonStyle())
            }
            if model.isConverting {
                Button("Cancel") { model.cancel() }
                    .buttonStyle(MacSecondaryButtonStyle())
            } else {
                let waitingCount = model.waitingCount
                Button(waitingCount > 1 ? String(localized: "Convert \(waitingCount)") : String(localized: "Convert")) {
                    model.startConverting()
                }
                .buttonStyle(MacPrimaryButtonStyle())
                .disabled(waitingCount == 0 || model.isImporting)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = ImportableVideoTypes.all + [.folder]
        NSApp.activate()
        if panel.runModal() == .OK {
            let urls = panel.urls
            Task { await model.add(urls: urls) }
        }
    }
}

private struct MacQueueRow: View {
    let item: MacQueueItem
    let reveal: (URL) -> Void
    let play: (URL) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(item.displayName).font(.body).lineLimit(1).truncationMode(.middle).help(item.displayName)
                Spacer(minLength: 8)
                status.fixedSize()
            }
            if case .done(let url) = item.state {
                Text((url.path as NSString).abbreviatingWithTildeInPath)
                    .font(.callout)
                    .foregroundStyle(MacTheme.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(url.path)
            }
            if case .converting(let fraction) = item.state {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(MacTheme.border)
                        Capsule().fill(MacTheme.accent).frame(width: proxy.size.width * fraction)
                    }
                }
                .frame(height: 4)
                .accessibilityHidden(true)
            }
            if case .cancelled(let text) = item.state {
                Text(text).font(.callout).foregroundStyle(MacTheme.muted)
            }
            if case .failed(let text) = item.state {
                Text(text).font(.callout).foregroundStyle(MacTheme.gold)
            }
        }
        .padding(8)
        .background(MacTheme.surface, in: RoundedRectangle(cornerRadius: 7))
    }

    @ViewBuilder private var status: some View {
        switch item.state {
        case .waiting:
            HStack(spacing: 10) {
                Image(systemName: "line.3.horizontal").foregroundStyle(MacTheme.muted)
                    .help(String(localized: "Drag to reorder"))
                playButton(item.sourceURL, label: String(localized: "Play original \(item.displayName)"))
                Text("Waiting").font(.callout).foregroundStyle(MacTheme.muted)
            }
        case .converting(let fraction):
            Text(fraction, format: .percent.precision(.fractionLength(0)))
                .font(.body.weight(.medium)).monospacedDigit().foregroundStyle(MacTheme.accent)
                .accessibilityLabel("Progress")
                .accessibilityValue(fraction.formatted(.percent.precision(.fractionLength(0))))
        case .done(let url):
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(MacTheme.accent)
                    .accessibilityLabel("Completed")
                playButton(url, label: String(localized: "Play converted \(item.displayName)"))
                Button("Show") { reveal(url) }.font(.callout).buttonStyle(.link)
            }
        case .savedToPhotos:
            Label("Saved to Photos", systemImage: "checkmark.circle.fill").foregroundStyle(MacTheme.accent)
        case .cancelled:
            Image(systemName: "xmark.circle").foregroundStyle(MacTheme.muted).accessibilityLabel("Cancelled")
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(MacTheme.gold).accessibilityLabel("Failed")
        }
    }

    /// Opens the video in the Mac's default player (QuickTime Player for the MP4 output).
    private func playButton(_ url: URL, label: String) -> some View {
        Button { play(url) } label: { Image(systemName: "play.circle.fill") }
            .buttonStyle(.plain)
            .foregroundStyle(MacTheme.accent)
            .help(String(localized: "Play"))
            .accessibilityLabel(label)
    }
}

struct MacStoreView: View {
    let model: MacEncoderModel
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button(action: close) { Image(systemName: "chevron.left") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Back")
                Text("Buy Stars").font(.subheadline.weight(.semibold))
                Spacer()
            }
            Text("One Star converts one video.")
                .font(.callout)
                .foregroundStyle(MacTheme.muted)
            ForEach(StoreProduct.allCases, id: \.self) { product in
                Button {
                    Task { await model.purchase(product) }
                } label: {
                    HStack {
                        Text(title(for: product))
                            .foregroundStyle(product == .lifetimeUnlock ? MacTheme.gold : MacTheme.text)
                        Spacer()
                        Text(price(for: product))
                            .foregroundStyle(product == .lifetimeUnlock ? MacTheme.gold : MacTheme.accent)
                    }
                    .font(.callout)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(MacTheme.surface, in: RoundedRectangle(cornerRadius: 8))
                    .overlay {
                        if product == .lifetimeUnlock {
                            RoundedRectangle(cornerRadius: 8).strokeBorder(MacTheme.star.opacity(0.6))
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(model.isPurchasing || (product == .lifetimeUnlock && model.isUnlimited))
            }
            if let message = model.message {
                Text(message).font(.callout).foregroundStyle(MacTheme.gold)
            }
            Button("Restore Purchases") { Task { await model.restorePurchases() } }
                .buttonStyle(.link)
                .font(.callout)
        }
    }

    private func title(for product: StoreProduct) -> String {
        switch product {
        case .lifetimeUnlock: return String(localized: "Unlimited · pay once")
        default: return String(localized: "\(product.baseStarCount) Stars")
        }
    }

    private func price(for product: StoreProduct) -> String {
        model.products.first { $0.product == product }?.displayPrice ?? "—"
    }
}

struct MacPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.bold))
            .frame(maxWidth: .infinity, minHeight: 30)
            .foregroundStyle(Color(red: 0x0B / 255, green: 0x1B / 255, blue: 0x21 / 255))
            .background(MacTheme.accent.opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.4), in: RoundedRectangle(cornerRadius: 7))
    }
}

struct MacSecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout)
            .frame(maxWidth: .infinity, minHeight: 30)
            .background(MacTheme.surface.opacity(configuration.isPressed ? 0.7 : 1), in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(MacTheme.border))
    }
}
