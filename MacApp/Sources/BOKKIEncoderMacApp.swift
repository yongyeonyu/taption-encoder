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
        updateIcon()
        observeConversionState()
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
