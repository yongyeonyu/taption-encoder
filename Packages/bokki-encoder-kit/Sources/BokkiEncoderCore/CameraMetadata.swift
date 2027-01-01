import AVFoundation

extension VideoEncoding {
    /// CAM v1 is a flat JSON dictionary of strings. JSONDecoder alone silently
    /// collapses duplicate keys, including Unicode-escaped spellings of a key.
    public static func captureFields(_ text: String, maximumBytes: Int = 65_536) -> [String: String]? {
        guard text.utf8.count <= maximumBytes,
              let fields = try? JSONDecoder().decode([String: String].self, from: Data(text.utf8)) else { return nil }
        var quoted = false, escaped = false, separators = 0
        for byte in text.utf8 {
            if escaped { escaped = false }
            else if quoted && byte == 92 { escaped = true }
            else if byte == 34 { quoted.toggle() }
            else if !quoted && byte == 58 { separators += 1 }
        }
        return separators == fields.count ? fields : nil
    }

    public static let captureIdentifier = AVMetadataIdentifier(rawValue: "mdta/com.taption.shotguide.capture")
    public static let lookIdentifier = AVMetadataIdentifier(rawValue: "mdta/com.bokki.look.applied")
    public static let referenceIdentifier = AVMetadataIdentifier(rawValue: "mdta/com.bokki.colorreference")

    private static func isCapture(_ item: AVMetadataItem) -> Bool {
        item.identifier == captureIdentifier ||
            (item.keySpace == .quickTimeMetadata && item.key as? String == "com.taption.shotguide.capture")
    }

    /// For a single rendered source only. Never turn malformed or competing
    /// capture records into one trusted recipe. Preserve independent QR and lens markers.
    public static func renderedCameraMetadata(_ items: [AVMetadataItem], maximumBytes: Int = 65_536) async -> [AVMetadataItem] {
        let unique = items.filter(isCapture).count == 1
        var result: [AVMetadataItem] = []
        for item in items {
            guard isCapture(item) else {
                result.append(item)
                continue
            }
            guard unique, let text = try? await item.load(.stringValue),
                  var fields = captureFields(text, maximumBytes: maximumBytes) else { continue }
            let original = fields["outputRole"] == "original"
            let preserved = fields.removeValue(forKey: "nativeOriginalPreserved") != nil
            if original { fields.removeValue(forKey: "outputRole") }
            if original || fields["lutApplied"] == "0" {
                fields.removeValue(forKey: "lutRecipeVersion")
                fields.removeValue(forKey: "lutApplied")
            } else if !preserved {
                result.append(item)
                continue
            }
            guard !fields.isEmpty, let data = try? JSONEncoder().encode(fields), data.count <= maximumBytes else { continue }
            let replacement = AVMutableMetadataItem()
            replacement.identifier = captureIdentifier
            replacement.value = String(decoding: data, as: UTF8.self) as NSString
            replacement.dataType = kCMMetadataBaseDataType_UTF8 as String
            result.append(replacement)
        }
        return result
    }
}
