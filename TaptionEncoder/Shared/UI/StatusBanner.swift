import SwiftUI

struct StatusBanner<Actions: View>: View {
    var title: String
    var message: String
    var systemImage: String
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        VStack(alignment: .leading, spacing: TaptionSpacing.sm) {
            Label(title, systemImage: systemImage)
                .font(TaptionType.rowTitle)
                .foregroundStyle(TaptionTheme.primaryText)

            Text(message)
                .font(TaptionType.secondary)
                .foregroundStyle(TaptionTheme.mutedText)
                .fixedSize(horizontal: false, vertical: true)

            actions()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(TaptionTheme.cardContentPadding)
        .background(TaptionTheme.surface)
        .overlay(
            RoundedRectangle(cornerRadius: TaptionRadius.card, style: .continuous)
                .stroke(TaptionTheme.border, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: TaptionRadius.card, style: .continuous))
    }
}

extension StatusBanner where Actions == EmptyView {
    init(title: String, message: String, systemImage: String) {
        self.title = title
        self.message = message
        self.systemImage = systemImage
        self.actions = { EmptyView() }
    }
}
