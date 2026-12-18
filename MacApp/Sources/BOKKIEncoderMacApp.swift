import AppKit
import SwiftUI

/// BOKKI Encoder for the Mac lives in the menu bar: a small icon that opens a compact popover
/// (owner's choice "B", 2026-12-06). There is no Dock icon (`LSUIElement`).
///
/// The popover is an `NSPopover` that only the app closes (the X button or the icon), because `MenuBarExtra`'s
/// window closes itself when another window, such as the open panel, takes focus (owner's request 2026-12-10).
@main
struct BOKKIEncoderMacApp: App {
    @NSApplicationDelegateAdaptor(MenuBarAppDelegate.self) private var delegate
    @State private var model: MacEncoderModel

    init() {
        #if DEBUG
        if let check = MacSettingsChecks.makeIfRequested() {
            _model = State(initialValue: check)
            return
        }
        #endif
        let model = MacEncoderModel()
        _model = State(initialValue: model)
        MenuBarAppDelegate.model = model
        model.agent.start(model: model)
        #if DEBUG
        DispatchQueue.main.async { MacDebugPreviewWindow.showIfRequested() }
        MacDebugLaunch.runIfRequested(model: model)
        #endif
    }

    var body: some Scene {
        Settings { EmptyView() }
    }
}

@MainActor
final class MenuBarAppDelegate: NSObject, NSApplicationDelegate {
    static var model: MacEncoderModel?

    private var verificationPanel: NSPanel?
    private var statusItem: NSStatusItem?
    private let popover = NSPopover()

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let model = Self.model else { return }
        let controller = NSHostingController(rootView: MenuBarPopoverView(model: model, close: { [weak self] in
            self?.closePopover()
        }))
        controller.sizingOptions = .preferredContentSize
        popover.contentViewController = controller
        popover.behavior = .applicationDefined
        popover.animates = false

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.target = self
        item.button?.action = #selector(togglePopover)
        statusItem = item
        NSApp.servicesProvider = self
        drainFinderQueue()
        updateIcon()
        observeConversionState()
        if ProcessInfo.processInfo.arguments.contains("--check-badge") {
            let anchor = NSPanel(contentRect: NSRect(x: 200, y: (NSScreen.main?.visibleFrame.maxY ?? 800) - 32,
                                                      width: 24, height: 22),
                                 styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            verificationPanel = anchor
            anchor.alphaValue = 0.01
            anchor.orderBack(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, let view = anchor.contentView, !self.popover.isShown else { return }
                self.popover.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
                print("Encoder popover visible:", self.popover.isShown)
                fflush(stdout)
            }
        }
    }

    private var finderQueue: [URL] = []
    private var importingSelection = false

    static func selectedFiles(_ board: NSPasteboard) -> [URL] {
        let items = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        let names = board.propertyList(forType: .init("NSFilenamesPboardType")) as? [String] ?? []
        if names.count > items.count { return names.filter { $0.hasPrefix("/") }.map { URL(fileURLWithPath: $0) } }
        return items.filter(\.isFileURL)
    }

    @objc func encodeFinderSelection(_ board: NSPasteboard, userData: String?,
                                     error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = Self.selectedFiles(board)
        guard !urls.isEmpty else {
            error.pointee = String(localized: "No supported videos found.") as NSString
            return
        }
        finderQueue += urls
        drainFinderQueue()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        finderQueue += urls.filter(\.isFileURL)
        drainFinderQueue()
    }

    private func drainFinderQueue() {
        guard !finderQueue.isEmpty, !importingSelection, let model = Self.model, statusItem != nil else { return }
        importingSelection = true
        Task { @MainActor in
            defer { importingSelection = false }
            while !finderQueue.isEmpty {
                if model.isConverting || model.isImporting {
                    try? await Task.sleep(for: .milliseconds(500))
                    continue
                }
                if !popover.isShown { togglePopover() }
                let batch = finderQueue
                finderQueue.removeAll()
                let before = Set(model.items.map(\.id))
                await model.add(urls: batch)
                if let root = ProcessInfo.processInfo.environment["BOKKI_SERVICE_CHECK_ROOT"],
                   root.hasPrefix("/private/tmp/bokki-service-"),
                   !root.contains(".."),
                   batch.allSatisfy({ $0.standardizedFileURL.path.hasPrefix(URL(fileURLWithPath: root).standardizedFileURL.path + "/") }) {
                    let added = model.items.filter { !before.contains($0.id) && $0.sourceURL.standardizedFileURL.path.hasPrefix(URL(fileURLWithPath: root).standardizedFileURL.path + "/") }
                    print("Finder selection:", batch.count, "queued:", added.count, "visible:", popover.isShown,
                          "badge:", model.isUnlimited ? "∞" : "balance", "encoding:", model.isConverting)
                    fflush(stdout)
                    for item in added where item.state == .waiting { model.remove(item) }
                }
            }
        }
    }

    @objc private func togglePopover() {
        if popover.isShown {
            closePopover()
        } else if let button = statusItem?.button {
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func closePopover() {
        verificationPanel?.orderOut(nil)
        popover.performClose(nil)
    }

    private func updateIcon() {
        let converting = Self.model?.isConverting ?? false
        let image = NSImage(
            systemSymbolName: converting ? "film.stack.fill" : "film.stack",
            accessibilityDescription: "BOKKI Encoder"
        )
        statusItem?.button?.image = image
    }

    /// The icon changes while a conversion runs; `isConverting` is observable, so re-arm the tracking each time.
    private func observeConversionState() {
        guard let model = Self.model else { return }
        withObservationTracking {
            _ = model.isConverting
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.updateIcon()
                self?.observeConversionState()
            }
        }
    }
}
