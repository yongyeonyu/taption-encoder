import AVFoundation
import VideoToolbox

/// The speed settings of an offline hardware encode. They began in BOKKI Encoder (`TaptionHEVCWriterPerformanceHints`),
/// were copied into FINALiER's `HardwareVideoEncoder` ("fast hardware" mode) and from there into BOKKI Editor's
/// `EncoderEngineHints`. This is the one copy.
///
/// - `RealTime = false`: the encode is not live, so the encoder may look ahead and batch.
/// - `MaximizePowerEfficiency = false`: full speed over battery.
/// - `SourceFrameCount`: how many frames are coming, when known.
/// - `PrioritizeEncodingSpeedOverQuality = true`: on devices only; the simulator's encoder rejects it.
public enum EncoderPerformanceHints {
    public static let realTimeKey = kVTCompressionPropertyKey_RealTime as String
    public static let maximizePowerEfficiencyKey = kVTCompressionPropertyKey_MaximizePowerEfficiency as String
    public static let sourceFrameCountKey = kVTCompressionPropertyKey_SourceFrameCount as String
    public static let prioritizeEncodingSpeedKey = kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality as String

    /// Whether this build may ask the encoder to put speed before quality (never on the simulator).
    public static var canPrioritizeSpeed: Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        return true
        #endif
    }

    /// Adds the hints to an `AVVideoCompressionPropertiesKey` dictionary (the asset writer hands VideoToolbox keys through).
    public static func apply(to compression: inout [String: Any], sourceFrameCount: Int? = nil) {
        compression[realTimeKey] = false
        compression[maximizePowerEfficiencyKey] = false
        if let sourceFrameCount, sourceFrameCount > 0 { compression[sourceFrameCountKey] = sourceFrameCount }
        if canPrioritizeSpeed { compression[prioritizeEncodingSpeedKey] = true }
    }
}

/// Which profile an encode asks for. One rule for the three apps: HEVC Main, Main 10 for more than 8 bits or an
/// HDR transfer function, and High for H.264.
public enum EncoderProfile {
    public enum Codec: Sendable { case hevc, h264 }

    public static func profileLevel(codec: Codec, tenBit: Bool) -> String {
        switch codec {
        case .hevc: return (tenBit ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel) as String
        case .h264: return kVTProfileLevel_H264_High_AutoLevel as String
        }
    }

    /// Whether a source needs a 10-bit encode: more than 8 bits per component, or an HLG or PQ transfer function
    /// (some files carry HDR in a description that does not state its bit depth).
    public static func needsTenBit(bitsPerComponent: Int?, transferFunction: String?) -> Bool {
        if let bitsPerComponent, bitsPerComponent >= 10 { return true }
        guard let transferFunction else { return false }
        return transferFunction.contains("HLG") || transferFunction.contains("2084")
    }
}
