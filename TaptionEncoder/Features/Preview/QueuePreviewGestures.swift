import AVFoundation
import Foundation
import MediaPlayer
import SwiftUI
import UIKit
import UniformTypeIdentifiers
#if DEBUG
@_spi(ValidationHarness) import SwiftVLC
#else
import SwiftVLC
#endif

enum QueuePreviewControlsVisibilityPolicy {
    static func shouldHideOnBackgroundTap(
        isLoading: Bool,
        hasPlaybackError: Bool,
        areControlsVisible: Bool,
        isScrubbing: Bool,
        isDragging: Bool
    ) -> Bool {
        !isLoading
            && !hasPlaybackError
            && areControlsVisible
            && !isScrubbing
            && !isDragging
    }
}

struct QueuePreviewGestureFeedback: Equatable {
    var systemImage: String
    var text: String
}

struct QueuePreviewGestureExcludedFramesKey: PreferenceKey {
    static var defaultValue: [CGRect] = []
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) { value += nextValue() }
}

struct QueuePreviewGestureExclusionRegion: View {
    var body: some View {
        GeometryReader { proxy in
            Color.clear.preference(key: QueuePreviewGestureExcludedFramesKey.self,
                value: [proxy.frame(in: .named("preview.surface"))])
        }
    }
}

struct QueuePreviewSurfaceDragValue {
    var startLocation: CGPoint
    var translation: CGSize
}

// Reject control-bar touches before recognition, while still receiving drags over
// playback buttons and inside the folder browser's scrolling presentation.
struct QueuePreviewSurfacePanGesture: UIGestureRecognizerRepresentable {
    var canStart: (CGPoint) -> Bool
    var onChanged: (QueuePreviewSurfaceDragValue) -> Void
    var onEnded: (QueuePreviewSurfaceDragValue) -> Void
    var onCancelled: () -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator(converter: converter, canStart: canStart)
    }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let recognizer = UIPanGestureRecognizer()
        recognizer.maximumNumberOfTouches = 1
        recognizer.delegate = context.coordinator
        return recognizer
    }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
        context.coordinator.canStart = canStart
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        let value = context.coordinator.value()
        switch recognizer.state {
        case .began, .changed: onChanged(value)
        case .ended: onEnded(value)
        case .cancelled, .failed: onCancelled()
        default: break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        let converter: CoordinateSpaceConverter
        var canStart: (CGPoint) -> Bool

        init(converter: CoordinateSpaceConverter, canStart: @escaping (CGPoint) -> Bool) {
            self.converter = converter
            self.canStart = canStart
        }

        func value() -> QueuePreviewSurfaceDragValue {
            let location = converter.location(in: .named("preview.surface"))
            let delta = converter.translation(in: .named("preview.surface")) ?? .zero
            return QueuePreviewSurfaceDragValue(
                startLocation: CGPoint(x: location.x - delta.x, y: location.y - delta.y),
                translation: CGSize(width: delta.x, height: delta.y))
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            canStart(value().startLocation)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            other is UIPanGestureRecognizer
        }
    }
}

struct QueuePreviewGestureFeedbackView: View {
    var feedback: QueuePreviewGestureFeedback

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: feedback.systemImage)
                .font(.system(size: 20, weight: .semibold))
            Text(feedback.text)
                .font(.headline.monospacedDigit().weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.72)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.black.opacity(0.66), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.white.opacity(0.12), lineWidth: 1))
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(feedback.text)
        .accessibilityIdentifier("preview.gesture.feedback")
    }
}
