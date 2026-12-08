import SwiftUI

struct PendingSaveRecoveryView: View {
    var job: PendingSaveJob
    var onRetry: () -> Void
    var onReset: () -> Void

    var body: some View {
        screenBody.analyticsScreen(.pendingSave, returnsTo: .home)
    }

    @ViewBuilder
    private var screenBody: some View {
        StatusBanner(
            title: String(localized: "Pending save"),
            message: message,
            systemImage: "arrow.down.doc"
        ) {
            HStack(spacing: 10) {
                Button {
                    onRetry()
                } label: {
                    Label(primaryButtonTitle, systemImage: primaryButtonImage)
                        .foregroundStyle(TaptionTheme.accentButtonText)
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                }
                .buttonStyle(.plain)
                .background(TaptionTheme.accent)
                .overlay(
                    RoundedRectangle(cornerRadius: TaptionRadius.card, style: .continuous)
                        .stroke(TaptionTheme.accent.opacity(0.65), lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: TaptionRadius.card, style: .continuous))

                Button {
                    onReset()
                } label: {
                    Label("Reset", systemImage: "arrow.counterclockwise")
                        .foregroundStyle(TaptionTheme.accent)
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                }
                .buttonStyle(.plain)
                .background(TaptionTheme.elevatedSurface)
                .overlay(
                    RoundedRectangle(cornerRadius: TaptionRadius.card, style: .continuous)
                        .stroke(TaptionTheme.focusBorder, lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: TaptionRadius.card, style: .continuous))
            }
        }
    }

    private var message: String {
        if let saveGateMessage = job.saveGateMessage {
            return saveGateMessage
        }
        return "\(job.sourceName) is ready to save."
    }

    private var primaryButtonTitle: String {
        "Save"
    }

    private var primaryButtonImage: String {
        "square.and.arrow.down"
    }
}
