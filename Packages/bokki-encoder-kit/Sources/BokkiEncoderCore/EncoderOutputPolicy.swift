import AVFoundation

/// Shared output decisions. Keep the encoder's 90 kHz fallback and the editor's
/// exact integral clocks distinct, including for the nominal 30 / 29.97 pair.
public enum EncoderOutputPolicy {
    public enum Container: String, CaseIterable, Identifiable, Sendable {
        case mov, mp4
        public var id: String { rawValue }
        public var fileExtension: String { rawValue }
        public var fileType: AVFileType { self == .mov ? .mov : .mp4 }
    }

    public enum Codec: String, CaseIterable, Sendable { case source, h264, hevc }

    public static func dimensions(reference: CGSize, ratio: Double?, shortSide: Double?) -> CGSize {
        guard reference.width > 0, reference.height > 0 else { return .zero }
        let aspect = ratio ?? Double(reference.width / reference.height)
        let shortest = Double(min(reference.width, reference.height))
        let side = min(shortSide ?? shortest, shortest)
        func even(_ value: Double) -> CGFloat { max(2, (value / 2).rounded() * 2) }
        return CGSize(width: even(aspect >= 1 ? side * aspect : side),
                      height: even(aspect >= 1 ? side : side / aspect))
    }

    /// BOKKI Encoder uses a 90 kHz track clock unless the source is NTSC.
    public static func frameDuration(framesPerSecond: Double) -> CMTime {
        guard framesPerSecond.isFinite, framesPerSecond > 0 else {
            return CMTime(value: 3_000, timescale: 90_000)
        }
        let ntscBase = (framesPerSecond * 1.001).rounded()
        if ntscBase >= 1, ntscBase <= 1_000,
           abs(framesPerSecond - ntscBase / 1.001) < 0.0015,
           abs(framesPerSecond - ntscBase) > 0.01 {
            return CMTime(value: 1_001, timescale: Int32(ntscBase) * 1_000)
        }
        let ticks = max((90_000.0 / framesPerSecond).rounded(), 1)
        guard ticks < Double(Int64.max) else { return CMTime(value: 3000, timescale: 90000) }
        return CMTime(value: CMTimeValue(ticks), timescale: 90_000)
    }
}
