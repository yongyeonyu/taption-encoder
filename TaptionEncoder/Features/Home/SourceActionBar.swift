import SwiftUI

struct SourceActionBar: View {
    var canSelectSource: Bool
    var onFiles: () -> Void
    var onFolder: () -> Void
    var onPhotos: () -> Void
    var controlHeight: CGFloat = 44
    var wide = false
    var inline = false

    var body: some View {
        HStack(spacing: 8) { actions }
            .fixedSize(horizontal: false, vertical: true)
        .disabled(!canSelectSource)
        .padding(.vertical, inline ? 0 : 10)
        .overlay(alignment: .bottom) {
            if !inline { Rectangle().fill(HomePalette.border).frame(height: 0.5) }
        }
    }

    @ViewBuilder private var actions: some View {
        source("File", "doc", onFiles)
        source("Album", "photo", onPhotos)
        source("Folder", "folder", onFolder)
    }

    private func source(_ title: LocalizedStringKey, _ icon: String,
                        _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            let layout = wide
                ? AnyLayout(HStackLayout(spacing: 12))
                : AnyLayout(VStackLayout(spacing: 6))
            layout {
                Image(systemName: icon).font(.title3).dynamicTypeSize(...DynamicTypeSize.xxxLarge).accessibilityHidden(true)
                Text(title)
                    .font(wide ? .headline : .subheadline.weight(.medium))
                    .multilineTextAlignment(.center)
                    .minimumScaleFactor(0.65)
                    .lineLimit(1)
            }
            .foregroundStyle(canSelectSource ? HomePalette.accent : HomePalette.disabledText)
            .frame(maxWidth: .infinity, minHeight: max(44, controlHeight))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
