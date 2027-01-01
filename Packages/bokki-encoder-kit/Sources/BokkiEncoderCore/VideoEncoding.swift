import AVFoundation

/// Shared AVAssetWriter settings. Callers own bitrate budgets, GOP and fallback policy.
public enum VideoEncoding {
    public static func compression(codec: EncoderProfile.Codec, tenBit: Bool, bitrate: Int,
                                   keyFrameInterval: Int? = nil, allowReordering: Bool? = nil,
                                   includeProfile: Bool = true) -> [String: Any] {
        var values: [String: Any] = [AVVideoAverageBitRateKey: bitrate]
        if includeProfile { values[AVVideoProfileLevelKey] = EncoderProfile.profileLevel(codec: codec, tenBit: tenBit) }
        if let keyFrameInterval { values[AVVideoMaxKeyFrameIntervalKey] = keyFrameInterval }
        if let allowReordering { values[AVVideoAllowFrameReorderingKey] = allowReordering }
        return values
    }

    /// Preserve the input clock (including NTSC and retimed clips) and apply orientation once.
    public static func offlineInput(settings: [String: Any], transform: CGAffineTransform,
                                    timescale: CMTimeScale) -> AVAssetWriterInput {
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        input.transform = transform
        if timescale > 0 { input.mediaTimeScale = timescale }
        return input
    }

    /// A rendered movie must never advertise an editable, unrendered CAM recipe.
    /// Keep applied-look and lens correction markers independent of the capture recipe.
    public static func renderedMetadata(_ items: [AVMetadataItem]) async -> [AVMetadataItem] {
        var result: [AVMetadataItem] = []
        for item in items {
            guard item.identifier?.rawValue == "mdta/com.taption.shotguide.capture" else {
                result.append(item)
                continue
            }
            guard let text = try? await item.load(.stringValue), text.utf8.count <= 65_536,
                  var fields = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { continue }
            if fields["lutApplied"] as? String == "1" {
                result.append(item)
                continue
            }
            fields.removeValue(forKey: "lutRecipeVersion")
            fields.removeValue(forKey: "lutApplied")
            guard let data = try? JSONSerialization.data(withJSONObject: fields),
                  let replacement = item.mutableCopy() as? AVMutableMetadataItem else { continue }
            replacement.value = String(decoding: data, as: UTF8.self) as NSString
            replacement.dataType = kCMMetadataBaseDataType_UTF8 as String
            result.append(replacement)
        }
        return result
    }
}
