import AppKit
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
                Text(model.outputFolderName.map { String(localized: "H.265 · Original quality · MP4 → \($0)") }
                     ?? String(localized: "H.265 · Original quality · MP4 · choose a folder when you convert"))
                    .font(.caption)
                    .foregroundStyle(MacTheme.muted)
                    .lineLimit(1)
                if let message = model.message {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(MacTheme.gold)
                        .fixedSize(horizontal: false, vertical: true)
                }
                actions
            }
        }
        .padding(14)
        .frame(width: 340)
        .background(MacTheme.background)
        .foregroundStyle(MacTheme.text)
        .task { await model.start() }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("BOKKI Encoder").font(.headline)
            Spacer()
            Button {
                isShowingStore.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "star.fill").foregroundStyle(MacTheme.star)
                    if model.isUnlimited {
                        Image(systemName: "infinity")
                    } else {
                        Text("\(model.starBalance)").monospacedDigit()
                        Text("Buy").foregroundStyle(MacTheme.accent)
                    }
                }
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(MacTheme.surface, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(model.isUnlimited ? String(localized: "Unlimited Stars") : String(localized: "Buy Stars. Balance \(model.starBalance)"))

            Menu {
                Button("Open Output Folder") { model.openOutputFolder() }
                Button("Change Output Folder…") { model.chooseOutputFolder() }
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

            if let close {
                Button(action: close) {
                    Image(systemName: "xmark").font(.caption.weight(.semibold))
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
                Text("Drop videos here, or click to choose")
                    .font(.caption)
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
        .disabled(model.isConverting)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            loadDroppedURLs(providers)
            return true
        }
    }

    private var queue: some View {
        ScrollView {
            VStack(spacing: 6) {
                ForEach(model.items) { item in
                    MacQueueRow(item: item, reveal: model.reveal, play: model.play)
                }
            }
        }
        .frame(maxHeight: 200)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var actions: some View {
        HStack(spacing: 8) {
            if model.items.contains(where: { if case .done = $0.state { return true }; if case .failed = $0.state { return true }; return false }) {
                Button("Clear Finished") { model.clearFinished() }
                    .buttonStyle(MacSecondaryButtonStyle())
            } else {
                Button("Output Folder") { model.openOutputFolder() }
                    .buttonStyle(MacSecondaryButtonStyle())
            }
            if model.isConverting {
                Button("Cancel") { model.cancel() }
                    .buttonStyle(MacSecondaryButtonStyle())
            } else {
                Button(model.waitingCount > 1 ? String(localized: "Convert \(model.waitingCount)") : String(localized: "Convert")) {
                    model.startConverting()
                }
                .buttonStyle(MacPrimaryButtonStyle())
                .disabled(model.waitingCount == 0)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = ImportableVideoTypes.all
        NSApp.activate()
        if panel.runModal() == .OK {
            model.add(urls: panel.urls)
        }
    }

    private func loadDroppedURLs(_ providers: [NSItemProvider]) {
        for provider in providers {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in model.add(urls: [url]) }
            }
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
                Text(item.displayName).font(.caption).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                status
            }
            if case .done(let url) = item.state {
                Text((url.path as NSString).abbreviatingWithTildeInPath)
                    .font(.caption2)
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
            if case .failed(let text) = item.state {
                Text(text).font(.caption2).foregroundStyle(MacTheme.gold)
            }
        }
        .padding(8)
        .background(MacTheme.surface, in: RoundedRectangle(cornerRadius: 7))
    }

    @ViewBuilder private var status: some View {
        switch item.state {
        case .waiting:
            HStack(spacing: 10) {
                playButton(item.sourceURL, label: String(localized: "Play original \(item.displayName)"))
                Text("Waiting").font(.caption).foregroundStyle(MacTheme.muted)
            }
        case .converting(let fraction):
            Text(fraction, format: .percent.precision(.fractionLength(0))).font(.caption).monospacedDigit().foregroundStyle(MacTheme.muted)
        case .done(let url):
            HStack(spacing: 10) {
                playButton(url, label: String(localized: "Play converted \(item.displayName)"))
                Button("Show") { reveal(url) }.font(.caption).buttonStyle(.link)
            }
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
                .font(.caption)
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
                Text(message).font(.caption).foregroundStyle(MacTheme.gold)
            }
            Button("Restore Purchases") { Task { await model.restorePurchases() } }
                .buttonStyle(.link)
                .font(.caption)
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
