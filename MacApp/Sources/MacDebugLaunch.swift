#if DEBUG
import AppKit
import Foundation

/// Debug builds only: `--bokki-convert-on-launch <file> [...]` converts the files without the popover,
/// prints one `BOKKI_RESULT` line per file and quits. Add `--taption-debug-pro` to skip the Star wallet.
/// Used to check the conversion path on the Mac from the command line.
enum MacDebugLaunch {
    static let convertArgument = "--bokki-convert-on-launch"

    @MainActor
    static func runIfRequested(model: MacEncoderModel, arguments: [String] = ProcessInfo.processInfo.arguments) {
        LifetimeUnlock.applyDebugOverrideIfRequested(arguments: arguments)
        guard let index = arguments.firstIndex(of: convertArgument) else { return }
        let urls = arguments[(index + 1)...]
            .prefix { !$0.hasPrefix("--") }
            .map { URL(fileURLWithPath: $0) }
        Task { @MainActor in
            await model.refreshWallet()
            model.add(urls: urls)
            model.startConverting()
            while model.isConverting {
                try? await Task.sleep(for: .milliseconds(200))
            }
            for item in model.items {
                print("BOKKI_RESULT \(item.displayName): \(item.state)")
            }
            if let message = model.message { print("BOKKI_MESSAGE \(message)") }
            NSApp.terminate(nil)
        }
    }
}
#endif

#if DEBUG
import SwiftUI

/// Debug builds only: `--bokki-preview-window` shows the popover with sample rows in an ordinary window at the
/// top left of the screen (add `--bokki-preview-store` for the store page), so it can be captured with
/// `screencapture` without clicking the menu bar. The sample model never touches the wallet or the App Store.
enum MacDebugPreviewWindow {
    static let argument = "--bokki-preview-window"
    @MainActor private static var window: NSWindow?

    @MainActor
    static func showIfRequested(arguments: [String] = ProcessInfo.processInfo.arguments) {
        guard arguments.contains(argument) else { return }
        let model = MacEncoderModel.debugSample()
        let view = MenuBarPopoverView(model: model, startsInStore: arguments.contains("--bokki-preview-store"))
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.styleMask = [.borderless]
        window.setFrameTopLeftPoint(NSPoint(x: 40, y: (NSScreen.main?.frame.maxY ?? 900) - 80))
        window.level = .floating
        window.makeKeyAndOrderFront(nil)
        self.window = window
    }
}
#endif
