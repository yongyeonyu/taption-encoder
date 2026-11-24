import SwiftUI

struct SourceActionBar: View {
    var canSelectSource: Bool
    var onFiles: () -> Void
    var onFolder: () -> Void
    var onPhotos: () -> Void
    var controlHeight: CGFloat = 44
    var buttonFont: Font = .body

    var body: some View {
            HStack(spacing: 10) {
                PrimaryActionButton(
                    title: String(localized: "File"),
                    systemImage: "doc.badge.plus",
                    isProminent: false,
                    isEnabled: canSelectSource,
                    height: controlHeight,
                    font: buttonFont,
                    action: onFiles
                )

                PrimaryActionButton(
                    title: String(localized: "Album"),
                    systemImage: "photo.badge.plus",
                    isProminent: false,
                    isEnabled: canSelectSource,
                    height: controlHeight,
                    font: buttonFont,
                    action: onPhotos
                )

                PrimaryActionButton(
                    title: String(localized: "Folder"),
                    systemImage: "folder.badge.plus",
                    isProminent: false,
                    isEnabled: canSelectSource,
                    height: controlHeight,
                    font: buttonFont,
                    action: onFolder
                )
            }

    }
}
