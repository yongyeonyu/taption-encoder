import SwiftUI
import UIKit

struct HomeLayoutMetrics {
    /// Short side, in points, at which the layout switches to the wide (iPad) arrangement.
    ///
    /// The idiom cannot answer this. A foldable iPhone keeps `UIUserInterfaceIdiom.phone` in both
    /// poses, so the layout class has to come from the geometry:
    ///
    /// | Device | Points | Short side | Layout |
    /// | --- | --- | --- | --- |
    /// | iPhone Duo, folded (outer) | 466 × 678 | 466 | compact — the phone UI, scaled |
    /// | iPhone 18 Pro Max | 440 × 956 | 440 | compact |
    /// | iPhone Duo, unfolded (inner) | 626 × 890 | 626 | **wide** — the iPad UI |
    /// | iPad mini | 744 × 1133 | 744 | wide |
    ///
    /// 600 sits in the gap between 466 and 626, so no iPhone — landscape included, where the short
    /// side tops out at 440 — can reach it, and an unfolded Duo cannot miss it. Keying on the short
    /// side means the app never has to know a product name, and a future foldable with a different
    /// panel is handled by the same rule.
    static let wideLayoutMinimumShortSide: CGFloat = 600

    /// Whether this geometry gets the wide (iPad) arrangement.
    ///
    /// Only the window's size decides, on an iPad too: a Split View third, Slide Over or a small Mac
    /// window is narrower than the iPad layout was drawn for, so it gets the phone arrangement.
    /// Shared with the orientation policy so the two cannot drift: a screen that is laid out like an
    /// iPad should also rotate like one.
    static func usesWideLayout(size: CGSize) -> Bool {
        min(size.width, size.height) >= wideLayoutMinimumShortSide
    }

    private let workspaceShortSide: CGFloat
    var canvasWidth: CGFloat
    var canvasHeight: CGFloat
    /// True when the screen is laid out with the iPad arrangement — a real iPad, or a foldable
    /// that is currently unfolded.
    var usesWideLayout: Bool
    var usesPadLandscapeColumns: Bool
    var usesScrollableLayout: Bool
    var columnSpacing: CGFloat
    var columnWidth: CGFloat
    var contentScale: CGFloat
    var bannerScale: CGFloat
    var verticalSpacing: CGFloat
    var horizontalPadding: CGFloat
    var verticalPadding: CGFloat
    var controlHeight: CGFloat
    var filePanelHeight: CGFloat
    var footerAdSeparationHeight: CGFloat
    var headerIconSize: CGFloat
    var headerFont: Font
    var buttonFont: Font

    init(
        size: CGSize,
        safeAreaInsets: EdgeInsets = EdgeInsets(),
        reservesFailureLogArea: Bool = false
    ) {
        let usesWideLayout = Self.usesWideLayout(size: size)
        self.usesWideLayout = usesWideLayout
        let availableWidth = max(1, size.width)
        // Duo reserves a side strip for system status. Classify the window before
        // those insets, but size every control using only the usable bounds.
        workspaceShortSide = min(
            availableWidth + safeAreaInsets.leading + safeAreaInsets.trailing,
            size.height + safeAreaInsets.top + safeAreaInsets.bottom
        )
        let availableHeight = max(1, size.height)
        let portraitWidth = min(size.width, size.height)
        usesPadLandscapeColumns = usesWideLayout && availableWidth > availableHeight
        usesScrollableLayout = !usesWideLayout && availableHeight < 500

        if usesPadLandscapeColumns {
            canvasWidth = min(availableWidth, 1_180)
            canvasHeight = availableHeight
        } else if usesWideLayout || min(availableWidth, availableHeight) >= 450 && availableWidth >= 500 {
            // A horizontal foldable can lose part of its short side to safe areas.
            canvasWidth = min(availableWidth, 1_080)
            canvasHeight = availableHeight
        } else {
            canvasWidth = min(max(size.width, 320), 430)
            canvasHeight = availableHeight
        }

        let referenceWidth: CGFloat = usesPadLandscapeColumns ? 1194 : (usesWideLayout ? 834 : 390)
        let referenceHeight: CGFloat = usesPadLandscapeColumns ? 834 : (usesWideLayout ? 1194 : 844)
        let minimumScale: CGFloat = usesWideLayout ? 0.82 : 0.72
        let maximumScale: CGFloat = usesWideLayout ? 1.18 : 1
        let heightScale = min(max(availableHeight / referenceHeight, minimumScale), maximumScale)
        let scaleWidth = usesPadLandscapeColumns ? availableWidth : portraitWidth
        let widthScale = min(max(scaleWidth / referenceWidth, usesWideLayout ? 0.82 : 0.84), maximumScale)
        let scale = min(heightScale, widthScale)

        let compactHeightPressure = availableHeight < (usesPadLandscapeColumns ? 700 : (usesWideLayout ? 900 : 760))
        contentScale = compactHeightPressure ? max(minimumScale, scale * 0.92) : scale
        bannerScale = min(max(contentScale, usesWideLayout ? 0.74 : 0.68), 1)
        verticalSpacing = compactHeightPressure ? max(4, 7 * contentScale) : max(5, 9 * contentScale)
        horizontalPadding = usesWideLayout ? max(28, 40 * widthScale) : max(12, 20 * widthScale)
        verticalPadding = compactHeightPressure ? max(4, 8 * contentScale) : max(5, 10 * contentScale)
        controlHeight = max(44, 42 * contentScale)
        headerIconSize = max(17, 23 * contentScale)
        headerFont = contentScale < 0.84 ? .subheadline : .title3
        buttonFont = contentScale < 0.84 ? .caption.weight(.semibold) : .body
        columnSpacing = usesPadLandscapeColumns ? max(18, 24 * widthScale) : 0
        columnWidth = usesPadLandscapeColumns
            ? max(1, (canvasWidth - (horizontalPadding * 2) - columnSpacing) / 2)
            : max(1, canvasWidth - (horizontalPadding * 2))

        let bannerHeight = 50 * bannerScale
        let headerHeight = max(44, 34 * contentScale)
        let sourceActionHeight = controlHeight
        let queueHeadingHeight: CGFloat = 48
        let outputSelectorHeight = max(74, 82 * contentScale)
        footerAdSeparationHeight = max(8, 12 * contentScale)
        let progressCardHeight = reservesFailureLogArea
            ? max(150, 188 * contentScale)
            : max(50, 58 * contentScale)
        let visibleSpacingCount: CGFloat = 8
        if usesPadLandscapeColumns {
            let sharedHeight = (bannerHeight * 2)
                + headerHeight
                + sourceActionHeight
                + footerAdSeparationHeight
                + (verticalSpacing * 3)
                + (verticalPadding * 2)
            let columnContentHeight = max(0, canvasHeight - sharedHeight)
            filePanelHeight = max(120, columnContentHeight)
        } else {
            let fixedComponentHeight = (bannerHeight * 2)
                + headerHeight
                + sourceActionHeight
                + queueHeadingHeight
                + outputSelectorHeight
                + progressCardHeight
                + footerAdSeparationHeight
                + (verticalSpacing * visibleSpacingCount)
                + (verticalPadding * 2)
            let remainingHeight = canvasHeight - fixedComponentHeight
            filePanelHeight = max(usesScrollableLayout ? 180 : 80, remainingHeight)
        }
    }
}

extension HomeLayoutMetrics {
    // Also cover the Duo cover display and resizable windows between phone and tablet widths.
    var usesWorkspace: Bool { usesWideLayout || workspaceShortSide >= 450 }

    var workspaceWidth: CGFloat { canvasWidth - 2 * horizontalPadding }

    // Typography can grow within a region, but only window geometry moves regions.
    var usesInlineSources: Bool { usesWorkspace && workspaceWidth >= 530 }

    var inspectorWidth: CGFloat? {
        let inspector = max(280, min(372, workspaceWidth * 0.34))
        return workspaceWidth >= 420 + 33 + inspector ? inspector : nil
    }
}
