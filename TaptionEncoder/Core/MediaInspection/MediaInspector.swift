import AudioToolbox
import AVFoundation
import CoreMedia
import Foundation
import SwiftVLC

protocol MediaInspecting: TaptionVideoInspecting {}

struct FakeMediaInspector: MediaInspecting {
    func inspectVideo(at url: URL) async throws -> TaptionVideoAsset {
        TaptionVideoAsset(
            displayName: url.lastPathComponent,
            location: TaptionVideoAssetLocation(kind: .file, url: url),
            container: .unknown,
            duration: nil,
            videoTrack: TaptionVideoTrackInfo(
                codec: .av1,
                naturalSize: TaptionPixelSize(width: 1920, height: 1080),
                displaySize: TaptionPixelSize(width: 1920, height: 1080),
                nominalFrameRate: TaptionRationalFrameRate(numerator: 30),
                estimatedBitrate: nil,
                color: TaptionColorDescription(),
                rotationDegrees: 0
            ),
            audioTracks: []
        )
    }
}

struct AVFoundationMediaInspector: MediaInspecting {
    func inspectVideo(at url: URL) async throws -> TaptionVideoAsset {
        // Applied last: both AVFoundation and the software inspector read the short count from a split AVI.
        var asset = try await inspectContainer(at: url)
        asset.duration = AVIOpenDMLHeader.correctedDuration(asset.duration, sourceURL: url)
        if asset.container == .avi, asset.videoTrack?.codec == .pngVideo,
           let cursor = AVIOpenDMLHeader.pngCursor(for: url) {
            asset.duration = cursor.duration
        }
        if !asset.audioTracks.isEmpty {
            asset.duration = AVIOpenDMLHeader.durationIncludingAudio(asset.duration, sourceURL: url)
        }
        return asset
    }

    private func inspectContainer(at url: URL) async throws -> TaptionVideoAsset {
        do {
            let asset = AVURLAsset(url: url)
            async let durationLoad = asset.load(.duration)
            async let videoTracksLoad = asset.loadTracks(withMediaType: .video)
            async let audioTracksLoad = asset.loadTracks(withMediaType: .audio)
            let (durationCMTime, videoTracks, audioTracks) = try await (
                durationLoad,
                videoTracksLoad,
                audioTracksLoad
            )
            let duration = durationCMTime.seconds
            let videoTrack: TaptionVideoTrackInfo?
            if let firstVideoTrack = videoTracks.first {
                videoTrack = try await inspectVideoTrack(firstVideoTrack, sourceURL: url)
            } else {
                videoTrack = nil
            }
            let audioTrackInfo = try await audioTracks.asyncMap { try await inspectAudioTrack($0) }

            let inspectedAsset = TaptionVideoAsset(
                displayName: url.lastPathComponent,
                location: TaptionVideoAssetLocation(kind: .file, url: url),
                container: container(for: url),
                duration: duration.isFinite ? duration : nil,
                videoTrack: videoTrack,
                audioTracks: audioTrackInfo,
                fingerprint: fingerprint(for: url)
            )
            if shouldFallbackToSoftwareInspection(for: url, inspectedAsset: inspectedAsset) {
                return try await inspectedAssetWithSoftwareFallback(inspectedAsset, sourceURL: url)
            }
            return inspectedAsset
        } catch {
            guard shouldFallbackToSoftwareInspection(for: url, error: error) else {
                throw error
            }
            return try await SW_VLCMediaInspector().inspectVideo(at: url)
        }
    }

    private func inspectedAssetWithSoftwareFallback(
        _ inspectedAsset: TaptionVideoAsset,
        sourceURL: URL
    ) async throws -> TaptionVideoAsset {
        let hasKnownVideo = inspectedAsset.videoTrack.map { $0.codec != .unknown } ?? false
        let softwareAsset: TaptionVideoAsset
        do {
            softwareAsset = try await SW_VLCMediaInspector().inspectVideo(at: sourceURL)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Keep a usable AVFoundation result unless it would drop sound the file has.
            if hasKnownVideo, !Self.wouldLoseAudio(of: inspectedAsset, sourceURL: sourceURL) {
                return inspectedAsset
            }
            throw error
        }
        if hasKnownVideo {
            // SwiftVLC does not report rotation, colour or sizes; take only missing tracks.
            return fillingMissingAudioAndDuration(in: inspectedAsset, from: softwareAsset)
        }
        return fillingMissingAudioAndDuration(in: softwareAsset, from: inspectedAsset)
    }

    private func fillingMissingAudioAndDuration(
        in asset: TaptionVideoAsset,
        from fallback: TaptionVideoAsset
    ) -> TaptionVideoAsset {
        guard asset.audioTracks.isEmpty || asset.duration == nil else {
            return asset
        }

        var mergedAsset = asset
        if mergedAsset.audioTracks.isEmpty {
            mergedAsset.audioTracks = fallback.audioTracks
        }
        if mergedAsset.duration == nil {
            mergedAsset.duration = fallback.duration
        }
        return mergedAsset
    }

    private func inspectVideoTrack(
        _ track: AVAssetTrack,
        sourceURL: URL
    ) async throws -> TaptionVideoTrackInfo {
        let (naturalSize, preferredTransform, nominalFrameRate, estimatedDataRate, formatDescriptions) = try await track.load(
            .naturalSize,
            .preferredTransform,
            .nominalFrameRate,
            .estimatedDataRate,
            .formatDescriptions
        )
        let codec = codec(from: formatDescriptions)
        let usesBundledBridgeGeometry = TaptionCodecRegistry.bundledFFmpegDecodeBridgeSourceCodecs.contains(codec)
            || SW_AV1HEVCTranscoder.bundledDecodeBridgePreferredSourceCodecs.contains(codec)
        let bridgeGeometry = usesBundledBridgeGeometry
            ? SW_FFmpegDecodeBridgeVideoGeometryProbe.inspect(sourceURL: sourceURL)
            : nil
        let displayBasis = bridgeGeometry.map {
            CGSize(width: $0.displaySize.width, height: $0.displaySize.height)
        } ?? naturalSize
        let displaySize = displayBasis.applying(preferredTransform)
        let normalizedDisplaySize = CGSize(
            width: abs(displaySize.width),
            height: abs(displaySize.height)
        )
        let resolvedNaturalSize = bridgeGeometry?.codedSize ?? TaptionPixelSize(
            width: Int(abs(naturalSize.width).rounded()),
            height: Int(abs(naturalSize.height).rounded())
        )

        return TaptionVideoTrackInfo(
            codec: codec,
            naturalSize: resolvedNaturalSize,
            displaySize: TaptionPixelSize(
                width: Int(normalizedDisplaySize.width.rounded()),
                height: Int(normalizedDisplaySize.height.rounded())
            ),
            nominalFrameRate: frameRate(from: nominalFrameRate),
            estimatedBitrate: Self.safeBitrate(estimatedDataRate),
            color: colorDescription(from: formatDescriptions),
            rotationDegrees: rotationDegrees(from: preferredTransform)
        )
    }

    private func inspectAudioTrack(_ track: AVAssetTrack) async throws -> TaptionAudioTrackInfo {
        let (estimatedDataRate, formatDescriptions) = try await track.load(
            .estimatedDataRate,
            .formatDescriptions
        )
        let estimatedBitrate = Self.safeBitrate(estimatedDataRate)
        return TaptionAudioFormatDescriptionParser.trackInfo(
            from: formatDescriptions,
            estimatedBitrate: estimatedBitrate
        )
    }

    private func codec(from descriptions: [CMFormatDescription]) -> TaptionVideoCodec {
        guard let description = descriptions.first else {
            return .unknown
        }
        if descriptions.contains(where: Self.containsAlphaChannel) {
            return .hevcWithAlpha
        }
        switch fourCharacterCode(CMFormatDescriptionGetMediaSubType(description)) {
        case "av01", "av1":
            return .av1
        case "hvc1", "hev1":
            return .hevc
        case "muxa":
            return .hevcWithAlpha
        case "dvh1", "dvhe":
            return .dolbyVisionHEVC
        case "avc1", "avc3":
            return .h264
        case "vp09":
            return .vp9
        case "vp08":
            return .vp8
        case "mp4v", "fmp4":
            return .mpeg4Visual
        case "mp2v":
            return .mpeg2
        case "mp1v":
            return .mpeg1
        case "h263", "s263":
            return .h263
        case "h261":
            return .h261
        case "flv1":
            return .flashVideo
        case "mp42":
            return .microsoftMPEG4V2
        case "mp43", "div3", "div4", "div5", "mpg3":
            return .microsoftMPEG4V3
        case "jpeg":
            return .jpeg
        case "dmb1", "mjpa", "mjpb", "mjpg":
            return .motionJPEG
        case "mjp2", "avj2":
            return .jpeg2000
        case "mjls":
            return .jpegLS
        case "ljpg":
            return .losslessJPEG
        case "jxlc":
            return .jpegXL
        case "rle":
            return .animation
        case "cvid":
            return .cinepak
        case "rpza":
            return .quickTimeVideo
        case "svq1":
            return .sorensonVideo
        case "svq3":
            return .sorensonVideo3
        case "theo", "thra":
            return .theora
        case "rv10":
            return .realVideo1
        case "rv20", "rv30", "rv40", "rv60":
            return .realVideo
        case "roq":
            return .roqVideo
        case "dvc":
            return .dv
        case "dvcp", "dvpp", "dv5n", "dv5p", "dv50":
            return .dvcPro
        case "dvhp", "dvhq", "dvh6", "dvh5", "dvh3", "dvh2", "cdvh":
            return .dvcProHD
        case "wvc1", "vc1":
            return .vc1
        case "ap4x", "ap4h", "apch", "apcn", "apcs", "apco":
            return .proRes
        case "aprn", "aprh":
            return .proResRaw
        case "wmv1", "wmv2", "wmv3":
            return .wmv
        case "msvc", "cram":
            return .microsoftVideo1
        case "mrle", "msrl":
            return .microsoftRLE
        case "asv1":
            return .asusV1
        case "asv2":
            return .asusV2
        case "fsv1", "flashsv":
            return .flashScreenVideo
        case "fsv2", "flashsv2":
            return .flashScreenVideo2
        case "zmbv":
            return .zmbv
        case "cljr":
            return .cljr
        case "snow":
            return .snow
        case "ffv1":
            return .ffv1
        case "hfyu", "ffvh":
            return .huffYUV
        case "uly0", "uly2", "uly4", "ulrg", "ulra":
            return .utVideo
        case "magy":
            return .magicYUV
        case "cfhd":
            return .cineForm
        case "avdn", "dnxhd", "dnxhr":
            return .dnxhd
        case "png", "png1", "mpng":
            return .pngVideo
        case "r10k", "r10g":
            return .r10k
        case "v210":
            return .v210
        case "r210":
            return .r210
        case "y41p":
            return .y41p
        case "raw ", "raw", "rawv", "iyuv", "i420", "yuy2":
            return .rawVideo
        case "v410":
            return .v410
        case "v308":
            return .v308
        case "v408":
            return .v408
        case "yuv4":
            return .yuv4
        default:
            return .unknown
        }
    }

    private static func containsAlphaChannel(_ description: CMFormatDescription) -> Bool {
        guard let value = CMFormatDescriptionGetExtension(
            description,
            extensionKey: kCMFormatDescriptionExtension_ContainsAlphaChannel
        ) else {
            return false
        }
        return (value as? NSNumber)?.boolValue == true
    }

    private func colorDescription(from descriptions: [CMFormatDescription]) -> TaptionColorDescription {
        TaptionVideoColorDescriptionProbe.colorDescription(from: descriptions)
    }

    /// `Int(Float)` traps on +inf and on values beyond `Int.max`; a malformed file can report either.
    private static func safeBitrate(_ value: Float) -> Int? {
        guard value.isFinite, value > 0, value < 1e12 else {
            return nil
        }
        return Int(value)
    }

    private func frameRate(from value: Float) -> TaptionRationalFrameRate? {
        guard value.isFinite, value > 0 else {
            return nil
        }
        guard let scaled = Int(exactly: (Double(value) * 1000).rounded()) else {
            return nil
        }
        return TaptionRationalFrameRate(numerator: scaled, denominator: 1000)
    }

    private func rotationDegrees(from transform: CGAffineTransform) -> Int {
        let radians = atan2(transform.b, transform.a)
        let degrees = Int((radians * 180 / .pi).rounded())
        return (degrees + 360) % 360
    }

    private func container(for url: URL) -> TaptionVideoContainer {
        TaptionVideoContainer.inferred(from: url)
    }

    private func fingerprint(for url: URL) -> TaptionMediaFingerprint {
        guard let values = try? url.resourceValues(forKeys: [
            .fileSizeKey,
            .creationDateKey,
            .contentModificationDateKey
        ]) else {
            return TaptionMediaFingerprint()
        }

        return TaptionMediaFingerprint(
            fileSize: values.fileSize.map(Int64.init),
            creationDate: values.creationDate,
            modificationDate: values.contentModificationDate,
            contentIdentifier: nil
        )
    }

    private func fourCharacterCode(_ code: FourCharCode) -> String {
        String(bytes: [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF)
        ], encoding: .ascii)?
            .trimmingCharacters(in: .controlCharacters.union(.whitespacesAndNewlines))
            .lowercased() ?? ""
    }

    private func shouldFallbackToSoftwareInspection(for url: URL, error: Error) -> Bool {
        let container = TaptionVideoContainer.inferred(from: url)
        guard SW_SoftwareCodecBackendRegistry.vlcSoftwareDecoder.readableContainers.contains(container) else {
            return false
        }

        let nsError = error as NSError
        guard nsError.domain == AVFoundationErrorDomain else {
            return false
        }

        return nsError.code == AVError.unknown.rawValue
            || nsError.code == AVError.fileFormatNotRecognized.rawValue
            || nsError.code == -11828
            || nsError.code == -11829
    }

    private func shouldFallbackToSoftwareInspection(
        for url: URL,
        inspectedAsset: TaptionVideoAsset
    ) -> Bool {
        let container = TaptionVideoContainer.inferred(from: url)
        guard SW_SoftwareCodecBackendRegistry.vlcSoftwareDecoder.readableContainers.contains(container) else {
            return false
        }

        if inspectedAsset.audioTracks.isEmpty,
           Self.shouldFallbackForMissingAudio(container: container) {
            return true
        }

        return inspectedAsset.videoTrack == nil
            || inspectedAsset.videoTrack?.codec == .unknown
    }

    /// An AVI whose compressed audio only the software inspector reads would convert without sound, and the output
    /// check would pass. An AVI that declares no audio stream has nothing to lose.
    static func wouldLoseAudio(of inspectedAsset: TaptionVideoAsset, sourceURL: URL) -> Bool {
        inspectedAsset.container == .avi
            && inspectedAsset.audioTracks.isEmpty
            && !AVIOpenDMLHeader.declaresNoAudioStream(sourceURL: sourceURL)
    }

    static func shouldFallbackForMissingAudio(container: TaptionVideoContainer) -> Bool {
        switch container {
        // AVFoundation reads PCM from an AVI but leaves out MP3, AAC, AC-3 and other compressed audio.
        case .avi, .threeGP, .threeGPP2:
            return true
        default:
            return false
        }
    }
}

/// An AVI over 1 GB is split into several RIFF segments (OpenDML). The main header's frame count covers only the
/// first segment, and the parsed duration follows it; the whole file's count is in the `odml` list's `dmlh` chunk.
/// A duration that is too short cuts the end off the converted video, so the larger value wins.
enum AVIOpenDMLHeader {
    /// Real header lists are a few kilobytes; the cap keeps a damaged size field from reading the whole file.
    private static let maximumHeaderListBytes = 4 * 1_024 * 1_024
    /// A week. A damaged header can claim billions of years, and sizes worked out from that stop the app.
    private static let longestBelievableSeconds: TimeInterval = 7 * 24 * 3_600

    static func correctedDuration(_ parsedDuration: TimeInterval?, sourceURL: URL) -> TimeInterval? {
        guard TaptionVideoContainer.inferred(from: sourceURL) == .avi,
              let totalDuration = totalDuration(of: sourceURL),
              totalDuration > (parsedDuration ?? 0) else {
            return parsedDuration
        }
        return totalDuration
    }

    /// Sound can outlast the picture, and the parsed duration follows the picture. The conversion keeps the first
    /// audio stream, so only that stream's length is checked. A stream that claims more sound than the file's
    /// payload bytes after the header list, at the stream's own byte rate, is not believed.
    static func durationIncludingAudio(_ parsedDuration: TimeInterval?, sourceURL: URL) -> TimeInterval? {
        guard TaptionVideoContainer.inferred(from: sourceURL) == .avi,
              let parsedDuration,
              let fileSize = (try? sourceURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
              let parsedHeader = header(of: sourceURL),
              let primaryAudio = parsedHeader.audioStreams.first else {
            return parsedDuration
        }
        let payloadBytes = max(0, fileSize - parsedHeader.headerEndOffset)
        guard primaryAudio.seconds <= longestBelievableSeconds,
              primaryAudio.seconds * Double(primaryAudio.bytesPerSecond) <= Double(payloadBytes),
              // A shorter overhang already passes the output check, and encoder padding reaches this far.
              primaryAudio.seconds > parsedDuration + 0.5 else {
            return parsedDuration
        }
        return primaryAudio.seconds
    }

    /// `true` only when the header list was read and holds no audio stream; an unreadable header is not proof.
    static func declaresNoAudioStream(sourceURL: URL) -> Bool {
        guard let header = header(of: sourceURL) else {
            return false
        }
        return header.isComplete && header.hasVideoStream && !header.hasAudioStream
    }

    /// `nil` for anything that is not an OpenDML AVI with a readable video frame rate.
    private static func totalDuration(of url: URL) -> TimeInterval? {
        guard let header = header(of: url),
              let totalFrames = header.totalFrames, totalFrames > 0,
              let secondsPerFrame = header.secondsPerFrame, secondsPerFrame > 0 else {
            return nil
        }
        let seconds = Double(totalFrames) * secondsPerFrame
        return seconds <= longestBelievableSeconds ? seconds : nil
    }

    private static func header(of url: URL) -> Header? {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }

        guard let fileHeader = try? handle.read(upToCount: 12),
              fileHeader.count == 12,
              fourCC(fileHeader, at: 0) == "RIFF",
              fourCC(fileHeader, at: 8) == "AVI " else {
            return nil
        }
        var offset: UInt64 = 12
        // The header list comes first; a few leading chunks are tolerated.
        for _ in 0..<8 {
            guard (try? handle.seek(toOffset: offset)) != nil,
                  let chunk = try? handle.read(upToCount: 12),
                  chunk.count == 12,
                  let size = uint32(chunk, at: 4) else {
                return nil
            }
            if fourCC(chunk, at: 0) == "LIST", fourCC(chunk, at: 8) == "hdrl" {
                guard size > 4, size <= maximumHeaderListBytes,
                      let body = try? handle.read(upToCount: size - 4) else {
                    return nil
                }
                var header = Header()
                header.isComplete = body.count == size - 4
                header.headerEndOffset = Int(offset + 8 + UInt64(size) + UInt64(size & 1))
                parse(body, depth: 0, into: &header)
                return header
            }
            offset += 8 + UInt64(size) + UInt64(size & 1)
        }
        return nil
    }

    // Single-stream RIFF AVI can have many empty timing slots per actual PNG.
    // Iterate the movi chunks lazily. Never synthesize a frame for an empty slot.
    struct PNGCursor {
        fileprivate let bytes: Data
        fileprivate var offset: Int
        fileprivate let end: Int
        fileprivate let secondsPerSlot: Double
        fileprivate var slot = 0
        let size: CGSize
        let duration: Double

        mutating func next() throws -> (Data, CMTime)? {
            while offset < end {
                try Task.checkCancellation()
                guard end - offset >= 8, let length = uint32(bytes, at: offset + 4),
                      length + (length & 1) <= end - offset - 8 else {
                    throw TaptionVideoCoreError.exportFailed("Truncated PNG video chunk.")
                }
                let id = fourCC(bytes, at: offset)
                let start = offset + 8
                offset = start + length + (length & 1)
                if id == "JUNK" { continue }
                guard id == "00dc" || id == "00db" else {
                    throw TaptionVideoCoreError.exportFailed("Unexpected PNG video stream.")
                }
                let time = Double(slot) * secondsPerSlot
                slot += 1
                guard length > 0 else { continue }
                guard length <= 128 * 1_024 * 1_024, time < duration else {
                    throw TaptionVideoCoreError.exportFailed("Invalid PNG video sample.")
                }
                return (bytes.subdata(in: start..<(start + length)), CMTime(seconds: time, preferredTimescale: 600_000))
            }
            return nil
        }
    }

    static func pngCursor(for url: URL) -> PNGCursor? {
        guard let info = header(of: url), info.isComplete, !info.hasAudioStream,
              let size = info.pngSize, let count = info.pngSlots, count > 0,
              let interval = info.secondsPerFrame, interval > 0,
              Double(count) * interval <= longestBelievableSeconds,
              let bytes = try? Data(contentsOf: url, options: .alwaysMapped),
              let riffLength = uint32(bytes, at: 4), riffLength + 8 == bytes.count else { return nil }
        var offset = info.headerEndOffset
        for _ in 0..<16 {
            guard let length = uint32(bytes, at: offset + 4), length <= bytes.count - offset - 8 else { return nil }
            if fourCC(bytes, at: offset) == "LIST", length > 4, fourCC(bytes, at: offset + 8) == "movi" {
                return PNGCursor(bytes: bytes, offset: offset + 12, end: offset + 8 + length,
                                 secondsPerSlot: interval, size: size, duration: Double(count) * interval)
            }
            offset += 8 + length + (length & 1)
        }
        return nil
    }

    private struct Header {
        var pngSize: CGSize?
        var pngSlots: Int?
        var totalFrames: Int?
        var secondsPerFrame: Double?
        var hasVideoStream = false
        var hasAudioStream = false
        var audioStreams: [(seconds: Double, bytesPerSecond: Int)] = []
        /// The length of the audio stream whose format chunk has not been read yet.
        var pendingAudioSeconds: Double?
        /// A list cut short may be missing a stream.
        var isComplete = false
        /// Byte offset immediately after the `hdrl` list.
        var headerEndOffset = 0
    }

    private static func parse(_ data: Data, depth: Int, into header: inout Header) {
        var offset = 0
        while offset + 8 <= data.count {
            guard let size = uint32(data, at: offset + 4) else {
                return
            }
            let id = fourCC(data, at: offset)
            let start = offset + 8
            guard size <= data.count - start else {
                header.isComplete = false
                return
            }
            let body = data[(data.startIndex + start)..<(data.startIndex + start + size)]
            if id == "LIST" {
                guard depth < 3, body.count >= 4 else {
                    header.isComplete = false
                    return
                }
                parse(body.dropFirst(4), depth: depth + 1, into: &header)
            } else if id == "avih", uint32(body, at: 24) == 1,
                      let width = uint32(body, at: 32), let height = uint32(body, at: 36),
                      (1...16384).contains(width), (1...16384).contains(height) {
                header.pngSize = CGSize(width: width, height: height)
            } else if id == "strh", fourCC(body, at: 0) == "auds" {
                header.hasAudioStream = true
                header.pendingAudioSeconds = nil
                if let scale = uint32(body, at: 20), let rate = uint32(body, at: 24), rate > 0,
                   let start = uint32(body, at: 28), let length = uint32(body, at: 32) {
                    header.pendingAudioSeconds = (Double(start) + Double(length)) * Double(scale) / Double(rate)
                }
            } else if id == "strf", let seconds = header.pendingAudioSeconds {
                header.pendingAudioSeconds = nil
                if let bytesPerSecond = uint32(body, at: 8), bytesPerSecond > 0 {
                    header.audioStreams.append((seconds, bytesPerSecond))
                }
            } else if id == "strh", fourCC(body, at: 0) == "vids" {
                if fourCC(body, at: 4)?.lowercased() == "png ", uint32(body, at: 28) == 0 {
                    header.pngSlots = uint32(body, at: 32)
                }
                header.hasVideoStream = true
                header.pendingAudioSeconds = nil
                if header.secondsPerFrame == nil,
                   let scale = uint32(body, at: 20), let rate = uint32(body, at: 24), rate > 0 {
                    header.secondsPerFrame = Double(scale) / Double(rate)
                }
            } else if id == "dmlh" {
                header.totalFrames = uint32(body, at: 0)
            }
            offset = start + size + (size & 1)
        }
        if offset != data.count { header.isComplete = false }
    }

    private static func fourCC(_ data: Data, at offset: Int) -> String? {
        guard offset >= 0, offset + 4 <= data.count else {
            return nil
        }
        let start = data.startIndex + offset
        return String(data: data.subdata(in: start..<(start + 4)), encoding: .isoLatin1)
    }

    private static func uint32(_ data: Data, at offset: Int) -> Int? {
        guard offset >= 0, offset + 4 <= data.count else {
            return nil
        }
        let start = data.startIndex + offset
        return (0..<4).reduce(0) { $0 | Int(data[start + $1]) << (8 * $1) }
    }
}

struct SW_VLCMediaInspector: MediaInspecting {
    func inspectVideo(at url: URL) async throws -> TaptionVideoAsset {
        let media: Media
        do {
            media = try await Self.retryingFailedParse(fileName: url.lastPathComponent) {
                // A new object for each try: nothing is carried over from the one that failed.
                let media = try Media(url: url)
                configureParseOptions(on: media, sourceURL: url)
                _ = try await media.parse(timeout: .seconds(10))
                return media
            }
        } catch {
            // A cancelled import fails the parse too, on either try. It has to end as cancelled.
            try Task.checkCancellation()
            if let fallbackAsset = fallbackAsset(for: url) {
                try Self.rejectUnreadProgramStreamAudio(of: fallbackAsset)
                return fallbackAsset
            }
            throw error
        }
        let tracks = media.tracks()
        let videoTrack = tracks
            .first(where: { $0.type == .video })
            .map { makeVideoTrackInfo(from: $0, url: url) }
            ?? fallbackVideoTrack(for: url)
        let audioTracks = tracks
            .filter { $0.type == .audio }
            .map(makeAudioTrackInfo)

        let asset = TaptionVideoAsset(
            displayName: url.lastPathComponent,
            location: TaptionVideoAssetLocation(kind: .file, url: url),
            container: TaptionVideoContainer.inferred(from: url),
            duration: media.duration.map { Double($0.milliseconds) / 1000.0 },
            videoTrack: videoTrack,
            audioTracks: audioTracks,
            fingerprint: fingerprint(for: url)
        )
        try Self.rejectUnreadProgramStreamAudio(of: asset)
        return asset
    }

    /// A program stream that holds sound the probe did not report would convert without it, and the output check
    /// would pass.
    static func rejectUnreadProgramStreamAudio(of asset: TaptionVideoAsset) throws {
        guard asset.container == .mpegProgramStream,
              asset.audioTracks.isEmpty,
              let url = asset.location.url,
              // A head that cannot be read may hold sound, so it counts as sound.
              (try? MPEGProgramStreamAudio.isPresent(in: url)) ?? true else {
            return
        }
        throw NSError(
            domain: "TaptionEncoder",
            code: -121,
            userInfo: [
                NSLocalizedDescriptionKey: String(localized: "The sound in this file could not be read, so it was not imported. Import it again.")
            ]
        )
    }

    /// libvlc has failed to parse an AVI on a device (status 3, cause unknown) that parsed after a relaunch,
    /// so a failed parse gets one more try. A timeout does not: it has already used up its ten seconds.
    static func retryingFailedParse<Value>(
        fileName: String,
        _ attempt: () async throws -> Value
    ) async throws -> Value {
        do {
            return try await attempt()
        } catch VLCError.parseFailed(let reason) {
            // A cancelled import is also reported as a failed parse.
            try Task.checkCancellation()
            AppLogger.warning(
                "Media parse failed, trying once more",
                category: .mediaInspection,
                metadata: ["file": fileName, "reason": reason]
            )
            let value = try await attempt()
            AppLogger.info(
                "Media parse succeeded on the second try",
                category: .mediaInspection,
                metadata: ["file": fileName]
            )
            return value
        }
    }

    private func fallbackAsset(for url: URL) -> TaptionVideoAsset? {
        guard let videoTrack = fallbackVideoTrack(for: url) else {
            return nil
        }

        return TaptionVideoAsset(
            displayName: url.lastPathComponent,
            location: TaptionVideoAssetLocation(kind: .file, url: url),
            container: TaptionVideoContainer.inferred(from: url),
            duration: nil,
            videoTrack: videoTrack,
            audioTracks: [],
            fingerprint: fingerprint(for: url)
        )
    }

    private func fallbackVideoTrack(for url: URL) -> TaptionVideoTrackInfo? {
        let fileExtension = url.pathExtension.lowercased()
        if fileExtension == "h261" {
            return TaptionVideoTrackInfo(
                codec: .h261,
                naturalSize: TaptionPixelSize(width: 176, height: 144),
                displaySize: TaptionPixelSize(width: 176, height: 144),
                nominalFrameRate: TaptionRationalFrameRate(numerator: 25),
                estimatedBitrate: nil,
                color: TaptionColorDescription(),
                rotationDegrees: 0
            )
        }

        switch TaptionVideoContainer.inferred(from: url) {
        case .mpegProgramStream:
            return mpegVideoTrackInfo(for: url)
        default:
            return nil
        }
    }

    private func configureParseOptions(on media: Media, sourceURL: URL) {
        let fileExtension = sourceURL.pathExtension.lowercased()
        // Match the decoder. Native VLC parsing can omit program stream tracks, report
        // only the last Ogg keyframe time, or return neither duration nor rate for Ogg VP8.
        if ["avi", "mov", "qt", "h261"].contains(fileExtension)
            || [.mpegProgramStream, .ogg].contains(TaptionVideoContainer.inferred(from: sourceURL)) {
            media.addOption(":demux=avformat")
        }
        if fileExtension == "h261" {
            media.addOption(":avformat-format=h261")
        }
    }

    private func makeVideoTrackInfo(from track: Track, url: URL) -> TaptionVideoTrackInfo {
        let codec = videoCodec(from: track, url: url)
        let headerInfo = codec == .theora ? theoraHeaderInfo(for: url) : nil
        let headerSize = headerInfo?.size
        let parsedWidth = track.width.flatMap { $0 > 2 ? $0 : nil }
        let parsedHeight = track.height.flatMap { $0 > 2 ? $0 : nil }
        let width = max(parsedWidth ?? headerSize?.width ?? 0, 2)
        let height = max(parsedHeight ?? headerSize?.height ?? 0, 2)
        let fallbackSize = TaptionPixelSize(width: width, height: height)
        let bridgeGeometry = SW_FFmpegDecodeBridgeVideoGeometryProbe.inspect(sourceURL: url)
        let rotation = bridgeGeometry?.clockwiseDegrees ?? 0
        let size = bridgeGeometry?.displaySize ?? fallbackSize
        var info = TaptionVideoTrackInfo(
            codec: codec,
            naturalSize: bridgeGeometry?.codedSize ?? fallbackSize,
            displaySize: rotation == 90 || rotation == 270
                ? TaptionPixelSize(width: size.height, height: size.width) : size,
            nominalFrameRate: frameRate(from: track.frameRate) ?? headerInfo?.frameRate,
            estimatedBitrate: track.bitrate > 0 ? track.bitrate : nil,
            color: bridgeGeometry?.color ?? TaptionColorDescription(),
            rotationDegrees: rotation
        )
        info.videoEndSeconds = bridgeGeometry?.videoEndSeconds
        return info
    }

    private struct TheoraHeaderInfo {
        var size: TaptionPixelSize
        var frameRate: TaptionRationalFrameRate?
    }

    private func theoraHeaderInfo(for url: URL) -> TheoraHeaderInfo? {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer {
            try? handle.close()
        }

        guard let data = try? handle.read(upToCount: 128 * 1024) else {
            return nil
        }
        let bytes = [UInt8](data)
        let signature = Array("theora".utf8)
        guard let signatureStart = bytes.indices.first(where: { index in
            index > 0
                && bytes[index - 1] == 0x80
                && index + signature.count <= bytes.count
                && Array(bytes[index..<index + signature.count]) == signature
        }) else {
            return nil
        }

        let packetStart = signatureStart - 1
        guard packetStart + 30 <= bytes.count else {
            return nil
        }

        let pictureWidth = readUInt24(bytes, at: packetStart + 14)
        let pictureHeight = readUInt24(bytes, at: packetStart + 17)
        guard pictureWidth > 0,
              pictureHeight > 0 else {
            return nil
        }

        let frameRateNumerator = readUInt32(bytes, at: packetStart + 22)
        let frameRateDenominator = readUInt32(bytes, at: packetStart + 26)
        let frameRate: TaptionRationalFrameRate?
        if frameRateNumerator > 0, frameRateDenominator > 0 {
            frameRate = TaptionRationalFrameRate(
                numerator: Int(frameRateNumerator),
                denominator: Int(frameRateDenominator)
            )
        } else {
            frameRate = nil
        }

        return TheoraHeaderInfo(
            size: TaptionPixelSize(width: Int(pictureWidth), height: Int(pictureHeight)),
            frameRate: frameRate
        )
    }

    private func readUInt24(_ bytes: [UInt8], at index: Int) -> UInt32 {
        guard index + 2 < bytes.count else {
            return 0
        }
        return UInt32(bytes[index]) << 16
            | UInt32(bytes[index + 1]) << 8
            | UInt32(bytes[index + 2])
    }

    private func readUInt32(_ bytes: [UInt8], at index: Int) -> UInt32 {
        guard index + 3 < bytes.count else {
            return 0
        }
        return UInt32(bytes[index]) << 24
            | UInt32(bytes[index + 1]) << 16
            | UInt32(bytes[index + 2]) << 8
            | UInt32(bytes[index + 3])
    }

    private func videoCodec(from track: Track, url: URL) -> TaptionVideoCodec {
        let codec = videoCodec(from: track.codec)
        guard codec == .unknown else {
            return codec
        }

        let metadata = [
            track.name,
            track.trackDescription,
            url.deletingPathExtension().lastPathComponent
        ]
            .compactMap { $0?.lowercased() }
            .joined(separator: " ")
        if metadata.contains("snow") {
            return .snow
        }
        if containsAny(["huffyuv", "huff"], in: metadata) {
            return .huffYUV
        }
        if containsAny(["utvideo", "ut video"], in: metadata) {
            return .utVideo
        }
        if containsAny(["vc-1", "vc1"], in: metadata) {
            return .vc1
        }
        if containsAny(["realvideo 1.0", "rv10"], in: metadata) {
            return .realVideo1
        }
        if containsAny(["realvideo", "rv20"], in: metadata) {
            return .realVideo
        }
        if containsAny(["dvcpro", "dv50"], in: metadata) {
            return .dvcPro
        }
        if metadata.contains("dvvideo")
            || metadata.split(separator: " ").contains("dv") {
            return .dv
        }
        if metadata.contains("roq") {
            return .roqVideo
        }
        if containsAny(["quicktime graphics", "smc"], in: metadata) {
            return .quickTimeGraphics
        }
        if metadata.contains("yuv4") {
            return .yuv4
        }
        if containsAny(["msrle", "microsoft rle"], in: metadata) {
            return .microsoftRLE
        }
        if containsAny(["magic", "magy"], in: metadata) {
            return .magicYUV
        }
        if containsAny(["cfhd", "cineform"], in: metadata) {
            return .cineForm
        }
        if metadata.contains("dnx") {
            return .dnxhd
        }
        if containsAny(["png video", "png"], in: metadata) {
            return .pngVideo
        }
        if metadata.contains("r10k") {
            return .r10k
        }
        if metadata.contains("r210") {
            return .r210
        }
        if metadata.contains("y41p") {
            return .y41p
        }
        if containsAny(["rawvideo", "raw video"], in: metadata) {
            return .rawVideo
        }
        if metadata.contains("v410") {
            return .v410
        }
        if metadata.contains("v308") {
            return .v308
        }
        if metadata.contains("v408") {
            return .v408
        }
        return .unknown
    }

    private func containsAny(_ names: [String], in metadata: String) -> Bool {
        names.contains { metadata.contains($0) }
    }

    private func makeAudioTrackInfo(from track: Track) -> TaptionAudioTrackInfo {
        TaptionAudioTrackInfo(
            codec: audioCodec(from: track.codec),
            channelCount: track.channels,
            sampleRate: track.sampleRate.map(Double.init),
            estimatedBitrate: track.bitrate > 0 ? track.bitrate : nil
        )
    }

    private func videoCodec(from codec: Int) -> TaptionVideoCodec {
        for fourCC in normalizedFourCCCandidates(codec) {
            switch fourCC {
            case "av01", "av1":
                return .av1
            case "vp80", "vp8":
                return .vp8
            case "vp90", "vp9":
                return .vp9
            case "h264", "avc1", "avc3":
                return .h264
            case "hevc", "hvc1", "hev1":
                return .hevc
            case "dvh1", "dvhe":
                return .dolbyVisionHEVC
            case "mp4v", "fmp4":
                return .mpeg4Visual
            case "mp2v", "mpeg":
                return .mpeg2
            case "mp1v":
                return .mpeg1
            case "h263", "s263":
                return .h263
            case "h261":
                return .h261
            case "flv1":
                return .flashVideo
            case "mp42":
                return .microsoftMPEG4V2
            case "mp43", "div3", "div4", "div5", "mpg3":
                return .microsoftMPEG4V3
            case "jpeg":
                return .jpeg
            case "dmb1", "mjpg", "mjpa", "mjpb":
                return .motionJPEG
            case "mjp2", "avj2":
                return .jpeg2000
            case "mjls":
                return .jpegLS
            case "ljpg":
                return .losslessJPEG
            case "jxlc":
                return .jpegXL
            case "rle":
                return .animation
            case "cvid":
                return .cinepak
            case "rpza":
                return .quickTimeVideo
            case "smc":
                return .quickTimeGraphics
            case "svq1":
                return .sorensonVideo
            case "svq3":
                return .sorensonVideo3
            case "theo", "thra":
                return .theora
            case "rv10":
                return .realVideo1
            case "rv20", "rv30", "rv40", "rv60":
                return .realVideo
            case "roq":
                return .roqVideo
            case "dvc":
                return .dv
            case "dvcp", "dvpp", "dv5n", "dv5p", "dv50":
                return .dvcPro
            case "dvhp", "dvhq", "dvh6", "dvh5", "dvh3", "dvh2", "cdvh":
                return .dvcProHD
            case "wvc1", "vc1":
                return .vc1
            case "ap4x", "ap4h", "apch", "apcn", "apcs", "apco":
                return .proRes
            case "aprn", "aprh":
                return .proResRaw
            case "wmv1", "wmv2", "wmv3":
                return .wmv
            case "msvc", "cram":
                return .microsoftVideo1
            case "mrle", "msrl":
                return .microsoftRLE
            case "asv1":
                return .asusV1
            case "asv2":
                return .asusV2
            case "fsv1", "flashsv":
                return .flashScreenVideo
            case "fsv2", "flashsv2":
                return .flashScreenVideo2
            case "zmbv":
                return .zmbv
            case "cljr":
                return .cljr
            case "snow":
                return .snow
            case "ffv1":
                return .ffv1
            case "hfyu", "ffvh":
                return .huffYUV
            case "uly0", "uly2", "uly4", "ulrg", "ulra":
                return .utVideo
            case "magy":
                return .magicYUV
            case "cfhd":
                return .cineForm
            case "avdn", "dnxhd", "dnxhr":
                return .dnxhd
            case "png", "png1", "mpng":
                return .pngVideo
            case "r10k", "r10g":
                return .r10k
            case "v210":
                return .v210
            case "r210":
                return .r210
            case "y41p":
                return .y41p
            case "raw ", "raw", "rawv", "iyuv", "i420", "yuy2":
                return .rawVideo
            case "v410":
                return .v410
            case "v308":
                return .v308
            case "v408":
                return .v408
            case "yuv4":
                return .yuv4
            default:
                continue
            }
        }
        return .unknown
    }

    func audioCodec(from codec: Int) -> TaptionAudioCodec {
        switch UInt32(truncatingIfNeeded: codec) {
        case 0x0001:
            return .pcm
        // 0x0200736D / 0x1100736D: the software parser's "ms" + format tag, for Microsoft and IMA ADPCM.
        case 0x0002, 0x0011, 0x0200_736D, 0x1100_736D:
            return .adpcm
        case 0x0006:
            return .aLaw
        case 0x0007:
            return .muLaw
        case 0x0050:
            return .mp2
        case 0x0055:
            return .mp3
        default:
            break
        }

        for fourCC in normalizedFourCCCandidates(codec) {
            switch fourCC {
            // aach/aacp: HE-AAC v1/v2; aace/aacf/aacg: AAC-ELD variants. xHE-AAC is usac.
            case "aac", "mp4a", "aach", "aacl", "aacp", "aace", "aacf", "aacg":
                return .aac
            case "usac", "mha1", "mhm1":
                return .xheAAC
            case "alac":
                return .alac
            case "opus":
                return .opus
            // "mpga" is the software parser's name for MPEG audio of any layer.
            case "mp3", ".mp3", "mpga":
                return .mp3
            case "mp2", ".mp2":
                return .mp2
            case "ac-3", "a52":
                return .ac3
            case "ec-3", "eac3":
                return .eac3
            case "dts", "dtsc", "dtsh", "dtsl", "dtsx":
                return .dts
            case "mlpa":
                return .trueHD
            case "flac":
                return .flac
            case "samr", "sawb":
                return .amr
            case "ilbc":
                return .ilbc
            case "lpcm", "sowt", "twos", "in24", "in32", "fl32", "fl64", "raw",
                 "araw", "s16l", "s16b", "u16l", "u16b", "s8", "u8", "f32l", "f32b":
                return .pcm
            case "alaw":
                return .aLaw
            case "ulaw", "mlaw":
                return .muLaw
            case "vorb", "vrbs":
                return .vorbis
            case "wma1", "wma2", "wmap", "wmav":
                return .wma
            default:
                continue
            }
        }
        return .unknown
    }

    private func frameRate(from value: Double?) -> TaptionRationalFrameRate? {
        guard let value, value.isFinite, value > 0 else {
            return nil
        }
        let scaled = Int((value * 1000).rounded())
        return TaptionRationalFrameRate(numerator: scaled, denominator: 1000)
    }

    private func fingerprint(for url: URL) -> TaptionMediaFingerprint {
        guard let values = try? url.resourceValues(forKeys: [
            .fileSizeKey,
            .creationDateKey,
            .contentModificationDateKey
        ]) else {
            return TaptionMediaFingerprint()
        }

        return TaptionMediaFingerprint(
            fileSize: values.fileSize.map(Int64.init),
            creationDate: values.creationDate,
            modificationDate: values.contentModificationDate,
            contentIdentifier: nil
        )
    }

    private func normalizedFourCCCandidates(_ code: Int) -> [String] {
        let value = UInt32(truncatingIfNeeded: code)
        let littleEndian = fourCCString(bytes: [
            UInt8(value & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 24) & 0xFF)
        ])
        let bigEndian = fourCCString(bytes: [
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF)
        ])

        var candidates: [String] = []
        for candidate in [littleEndian, bigEndian] where !candidate.isEmpty && !candidates.contains(candidate) {
            candidates.append(candidate)
        }
        return candidates
    }

    private func fourCCString(bytes: [UInt8]) -> String {
        String(bytes: bytes, encoding: .ascii)?
            .trimmingCharacters(in: .controlCharacters.union(.whitespacesAndNewlines))
            .lowercased() ?? ""
    }

    private func mpegVideoTrackInfo(for url: URL) -> TaptionVideoTrackInfo? {
        guard let sequence = MPEGVideoSequenceHeaderParser.parse(url: url) else {
            return nil
        }

        return TaptionVideoTrackInfo(
            codec: sequence.codec,
            naturalSize: sequence.size,
            displaySize: sequence.size,
            nominalFrameRate: sequence.frameRate,
            estimatedBitrate: nil,
            color: TaptionColorDescription(),
            rotationDegrees: 0
        )
    }
}

/// Looks for audio packets at the head of an MPEG program stream.
enum MPEGProgramStreamAudio {
    static func isPresent(in url: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        // `readData(ofLength:)` raises an exception Swift cannot catch when the read fails.
        return isPresent(in: try handle.read(upToCount: 4 * 1_024 * 1_024) ?? Data())
    }

    /// MPEG audio has stream ids of its own (0xC0-0xDF), which compressed video cannot contain after a start code.
    /// AC-3, DTS and PCM travel in private stream 1 (0xBD), shared with DVD subtitles, so its substream id decides.
    static func isPresent(in data: Data) -> Bool {
        let bytes = [UInt8](data)
        var index = 0
        while index + 3 < bytes.count {
            guard bytes[index] == 0, bytes[index + 1] == 0, bytes[index + 2] == 1 else {
                index += 1
                continue
            }
            let streamID = bytes[index + 3]
            if (0xC0...0xDF).contains(streamID) {
                return true
            }
            // Start code, two length bytes, two flag bytes, the header length, the header, then the substream id.
            if streamID == 0xBD, index + 8 < bytes.count, bytes[index + 6] & 0xC0 == 0x80 {
                let substream = index + 9 + Int(bytes[index + 8])
                if substream < bytes.count,
                   (0x80...0x8F).contains(bytes[substream]) || (0xA0...0xA7).contains(bytes[substream]) {
                    return true
                }
            }
            index += 3
        }
        return false
    }
}

private struct MPEGVideoSequenceHeaderParser {
    struct SequenceInfo {
        let codec: TaptionVideoCodec
        let size: TaptionPixelSize
        let frameRate: TaptionRationalFrameRate?
    }

    static func parse(url: URL) -> SequenceInfo? {
        // Only the head is parsed, and a file the system will not map would otherwise be read whole.
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer {
            try? handle.close()
        }
        guard let head = try? handle.read(upToCount: 4 * 1_024 * 1_024) else {
            return nil
        }
        return parse(data: head)
    }

    private static func parse(data: Data) -> SequenceInfo? {
        let bytes = [UInt8](data.prefix(4 * 1_024 * 1_024))
        guard let sequenceHeaderIndex = firstStartCodeIndex(0xB3, in: bytes),
              sequenceHeaderIndex + 7 < bytes.count else {
            return nil
        }

        let payloadIndex = sequenceHeaderIndex + 4
        let width = Int(bytes[payloadIndex]) << 4
            | Int(bytes[payloadIndex + 1] >> 4)
        let height = Int(bytes[payloadIndex + 1] & 0x0F) << 8
            | Int(bytes[payloadIndex + 2])
        let frameRateCode = Int(bytes[payloadIndex + 3] & 0x0F)
        let hasSequenceExtension = containsSequenceExtension(
            in: bytes,
            after: sequenceHeaderIndex + 8
        )

        return SequenceInfo(
            codec: hasSequenceExtension ? .mpeg2 : .mpeg1,
            size: TaptionPixelSize(width: max(width, 2), height: max(height, 2)),
            frameRate: frameRate(for: frameRateCode)
        )
    }

    private static func containsSequenceExtension(
        in bytes: [UInt8],
        after startIndex: Int
    ) -> Bool {
        var index = max(startIndex, 0)
        while index + 4 < bytes.count {
            guard bytes[index] == 0x00,
                  bytes[index + 1] == 0x00,
                  bytes[index + 2] == 0x01 else {
                index += 1
                continue
            }
            let startCode = bytes[index + 3]
            if startCode == 0xB5 {
                return bytes[index + 4] >> 4 == 0x01
            }
            if startCode == 0x00 || startCode == 0xB3 {
                return false
            }
            index += 4
        }
        return false
    }

    private static func firstStartCodeIndex(_ code: UInt8, in bytes: [UInt8]) -> Int? {
        guard bytes.count >= 4 else {
            return nil
        }

        var index = 0
        while index + 3 < bytes.count {
            if bytes[index] == 0x00,
               bytes[index + 1] == 0x00,
               bytes[index + 2] == 0x01,
               bytes[index + 3] == code {
                return index
            }
            index += 1
        }
        return nil
    }

    private static func frameRate(for code: Int) -> TaptionRationalFrameRate? {
        switch code {
        case 1:
            return TaptionRationalFrameRate(numerator: 24_000, denominator: 1_001)
        case 2:
            return TaptionRationalFrameRate(numerator: 24)
        case 3:
            return TaptionRationalFrameRate(numerator: 25)
        case 4:
            return TaptionRationalFrameRate(numerator: 30_000, denominator: 1_001)
        case 5:
            return TaptionRationalFrameRate(numerator: 30)
        case 6:
            return TaptionRationalFrameRate(numerator: 50)
        case 7:
            return TaptionRationalFrameRate(numerator: 60_000, denominator: 1_001)
        case 8:
            return TaptionRationalFrameRate(numerator: 60)
        default:
            return nil
        }
    }
}

enum TaptionAudioFormatDescriptionParser {
    static func trackInfo(
        from descriptions: [CMFormatDescription],
        estimatedBitrate: Int?
    ) -> TaptionAudioTrackInfo {
        let description = firstAudioDescription(from: descriptions)
        return TaptionAudioTrackInfo(
            codec: codec(from: descriptions),
            channelCount: channelCount(from: description),
            sampleRate: sampleRate(from: description),
            estimatedBitrate: estimatedBitrate
        )
    }

    static func codec(from descriptions: [CMFormatDescription]) -> TaptionAudioCodec {
        guard let description = descriptions.first else {
            return .unknown
        }
        let mediaSubtype = CMFormatDescriptionGetMediaSubType(description)
        switch mediaSubtype {
        case 0x0001:
            return .pcm
        // 0x6D730002 / 0x6D730011: Core Audio's "ms" + format tag, for Microsoft and IMA ADPCM.
        case 0x0002, 0x0011, 0x6D73_0002, 0x6D73_0011:
            return .adpcm
        case 0x0006:
            return .aLaw
        case 0x0007:
            return .muLaw
        case 0x0050:
            return .mp2
        case 0x0055:
            return .mp3
        default:
            break
        }

        switch fourCharacterCode(mediaSubtype) {
        // aach/aacp: HE-AAC v1/v2; aace/aacf/aacg: AAC-ELD variants. xHE-AAC is usac.
        case "aac", "aach", "aacl", "aacp", "aace", "aacf", "aacg":
            return .aac
        case "usac", "mha1", "mhm1":
            return .xheAAC
        case "alac":
            return .alac
        case "opus":
            return .opus
        case ".mp3", "mp3":
            return .mp3
        case ".mp2", "mp2":
            return .mp2
        case "ac-3":
            return .ac3
        case "ec-3":
            return .eac3
        case "dtsc", "dtsh", "dtsl", "dtsx":
            return .dts
        case "mlpa":
            return .trueHD
        case "flac":
            return .flac
        case "samr", "sawb":
            return .amr
        case "ilbc":
            return .ilbc
        case "lpcm", "sowt", "twos", "in24", "in32", "fl32", "fl64", "raw",
             "araw", "s16l", "s16b", "u16l", "u16b", "s8", "u8", "f32l", "f32b":
            return .pcm
        case "alaw":
            return .aLaw
        case "ulaw":
            return .muLaw
        default:
            return .unknown
        }
    }

    static func channelCount(from description: CMFormatDescription?) -> Int? {
        guard let streamDescription = streamBasicDescription(from: description) else {
            return nil
        }
        let count = Int(streamDescription.mChannelsPerFrame)
        return count > 0 ? count : nil
    }

    static func sampleRate(from description: CMFormatDescription?) -> Double? {
        guard let streamDescription = streamBasicDescription(from: description) else {
            return nil
        }
        let rate = streamDescription.mSampleRate
        return rate.isFinite && rate > 0 ? rate : nil
    }

    private static func firstAudioDescription(from descriptions: [CMFormatDescription]) -> CMFormatDescription? {
        descriptions.first { CMFormatDescriptionGetMediaType($0) == kCMMediaType_Audio }
            ?? descriptions.first
    }

    private static func streamBasicDescription(
        from description: CMFormatDescription?
    ) -> AudioStreamBasicDescription? {
        guard let description,
              CMFormatDescriptionGetMediaType(description) == kCMMediaType_Audio,
              let pointer = CMAudioFormatDescriptionGetStreamBasicDescription(description) else {
            return nil
        }
        return pointer.pointee
    }

    private static func fourCharacterCode(_ code: FourCharCode) -> String {
        String(bytes: [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF)
        ], encoding: .ascii)?
            .trimmingCharacters(in: .controlCharacters.union(.whitespacesAndNewlines))
            .lowercased() ?? ""
    }
}

/// How many bits each colour component actually carries.
///
/// This used to be hard-coded to `nil` at the call site, which quietly disabled every 10-bit decision downstream:
/// the sized writer's `(color?.bitDepth ?? 8) <= 8` gate never fired, the FFmpeg planner never emitted
/// `-pix_fmt yuv420p10le`, and the output audit never compared depths because it needs both sides. A 10-bit
/// source was therefore flattened to 8-bit without anyone noticing.
///
/// `kCMFormatDescriptionExtension_BitsPerComponent` is the direct answer, but CoreMedia's own header warns it
/// "often isn't" present, so there is a fallback: the codec configuration record always states the profile, and
/// the profile implies the depth. For HEVC the second byte of `hvcC` is
/// `general_profile_space(2) general_tier_flag(1) general_profile_idc(5)`, and 2 is Main 10. For H.264 the second
/// byte of `avcC` is `profile_idc`, and 110 / 122 / 244 are the High 10 / High 4:2:2 / High 4:4:4 profiles.
enum TaptionVideoBitDepthProbe {
    static func bitDepth(of description: CMFormatDescription) -> Int? {
        let extensions = CMFormatDescriptionGetExtensions(description) as? [String: Any]

        if let declared = extensions?[kCMFormatDescriptionExtension_BitsPerComponent as String] as? NSNumber,
           declared.intValue > 0 {
            return declared.intValue
        }

        return bitDepthFromCodecConfiguration(description)
    }

    /// True when the source carries more than 8 bits per component.
    static func isHighBitDepth(_ descriptions: [CMFormatDescription]) -> Bool {
        descriptions.contains { (bitDepth(of: $0) ?? 8) > 8 }
    }

    /// The fallback, exposed so a test can prove it agrees with the declared extension rather than returning `nil`.
    static func bitDepthFromCodecConfiguration(_ description: CMFormatDescription) -> Int? {
        let extensions = CMFormatDescriptionGetExtensions(description) as? [String: Any]
        let subtype = fourCharacterCode(CMFormatDescriptionGetMediaSubType(description))
        let atomName: String
        switch subtype {
        case "hvc1", "hev1", "dvh1", "dvhe", "muxa":
            atomName = "hvcC"
        case "avc1", "avc3":
            atomName = "avcC"
        default:
            return nil
        }

        guard let atoms = extensions?[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String]
            as? [String: Any],
              let payload = atomPayload(atoms[atomName]),
              payload.count >= 2 else {
            return nil
        }

        let profile = Int(payload[payload.startIndex + 1])
        if atomName == "hvcC" {
            // Range extensions (4) and screen content coding (9) can be either depth, so they stay unknown.
            switch profile & 0x1F {
            case 2:
                return 10
            case 1, 3:
                return 8
            default:
                return nil
            }
        }
        switch profile {
        case 110, 122, 244:
            return 10
        case 44, 66, 77, 88, 100:
            return 8
        default:
            return nil
        }
    }

    /// The atoms dictionary holds either the payload directly or an array of payloads.
    private static func atomPayload(_ value: Any?) -> Data? {
        if let data = value as? Data {
            return data
        }
        if let array = value as? [Any], let first = array.first as? Data {
            return first
        }
        return nil
    }

    private static func fourCharacterCode(_ code: FourCharCode) -> String {
        String(bytes: [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF)
        ], encoding: .ascii)?
            .trimmingCharacters(in: .controlCharacters.union(.whitespacesAndNewlines))
            .lowercased() ?? ""
    }
}

/// Reads the colour description a file declares, including its bit depth.
///
/// The inspector and the encoder both need this, and they must agree: what the app reports to the user is what the
/// writer then stamps onto the output. Keeping two copies of the mapping is how the two drifted apart in the first
/// place, so there is one.
enum TaptionVideoColorDescriptionProbe {
    static func colorDescription(from descriptions: [CMFormatDescription]) -> TaptionColorDescription {
        guard let description = descriptions.first,
              let extensions = CMFormatDescriptionGetExtensions(description) as? [String: Any] else {
            return TaptionColorDescription()
        }

        let primaries = extensions[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String
        let transfer = extensions[kCMFormatDescriptionExtension_TransferFunction as String] as? String
        let matrix = extensions[kCMFormatDescriptionExtension_YCbCrMatrix as String] as? String

        return TaptionColorDescription(
            primaries: mapColorPrimaries(primaries),
            transfer: mapColorTransfer(transfer),
            matrix: mapColorMatrix(matrix),
            bitDepth: TaptionVideoBitDepthProbe.bitDepth(of: description),
            isHDR: transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
                || transfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
        )
    }

    private static func mapColorPrimaries(_ value: String?) -> TaptionColorPrimaries {
        switch value {
        case string(kCMFormatDescriptionColorPrimaries_ITU_R_709_2):
            return .bt709
        case string(kCMFormatDescriptionColorPrimaries_ITU_R_2020):
            return .bt2020
        case string(kCMFormatDescriptionColorPrimaries_P3_D65):
            return .p3D65
        case string(kCMFormatDescriptionColorPrimaries_SMPTE_C):
            return .smpteC
        default:
            return .unknown
        }
    }

    private static func mapColorTransfer(_ value: String?) -> TaptionColorTransfer {
        switch value {
        case string(kCMFormatDescriptionTransferFunction_ITU_R_709_2):
            return .bt709
        case string(kCMFormatDescriptionTransferFunction_sRGB):
            return .sRGB
        case string(kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ):
            return .pq
        case string(kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG):
            return .hlg
        default:
            return .unknown
        }
    }

    private static func mapColorMatrix(_ value: String?) -> TaptionColorMatrix {
        switch value {
        case string(kCMFormatDescriptionYCbCrMatrix_ITU_R_601_4):
            return .bt601
        case string(kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2):
            return .bt709
        case string(kCMFormatDescriptionYCbCrMatrix_ITU_R_2020):
            return .bt2020NonConstantLuminance
        case string(kCMFormatDescriptionYCbCrMatrix_SMPTE_240M_1995):
            return .smpte240M
        default:
            return .unknown
        }
    }

    private static func string(_ value: CFString) -> String {
        value as String
    }
}

private extension Array {
    func asyncMap<T>(_ transform: (Element) async throws -> T) async rethrows -> [T] {
        var values: [T] = []
        values.reserveCapacity(count)
        for element in self {
            let value = try await transform(element)
            values.append(value)
        }
        return values
    }
}
