import SwiftUI

struct OutputSummaryView: View {
    var videoCodecText: String
    var audioCodecText: String
    var contentScale: CGFloat = 1

    var body: some View {
        screenBody.analyticsScreen(.outputSummary, returnsTo: .home)
    }

    @ViewBuilder
    private var screenBody: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8 * contentScale) {
            Image(systemName: "film")
                .font(contentScale < 0.9 ? .subheadline.weight(.semibold) : .headline)
                .foregroundStyle(TaptionTheme.success)

            HStack(alignment: .firstTextBaseline, spacing: 8 * contentScale) {
                codecLine(videoCodecText)
                codecLine(audioCodecText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10 * contentScale)
        .background(TaptionTheme.elevatedSurface)
        .overlay(
            RoundedRectangle(cornerRadius: TaptionRadius.card, style: .continuous)
                .stroke(TaptionTheme.border, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: TaptionRadius.card, style: .continuous))
    }

    private func codecLine(_ text: String) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(TaptionTheme.primaryText)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
    }
}
