import SwiftUI

/// BOKKI Encoder for the Mac lives in the menu bar: a small icon that opens a compact popover
/// (owner's choice "B", 2026-12-06). There is no Dock icon (`LSUIElement`).
@main
struct BOKKIEncoderMacApp: App {
    @State private var model: MacEncoderModel

    init() {
        let model = MacEncoderModel()
        _model = State(initialValue: model)
        #if DEBUG
        DispatchQueue.main.async { MacDebugPreviewWindow.showIfRequested() }
        MacDebugLaunch.runIfRequested(model: model)
        #endif
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarPopoverView(model: model)
        } label: {
            Image(systemName: model.isConverting ? "film.stack.fill" : "film.stack")
                .accessibilityLabel("BOKKI Encoder")
        }
        .menuBarExtraStyle(.window)
    }
}
