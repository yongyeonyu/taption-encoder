import Accelerate
import AVFoundation
import Darwin
import EncoderKvazaar
import VideoToolbox

/// For full-size NV12 when VideoToolbox rejects the dimensions. Kvazaar permits
/// a single encoder per process. A serial writer queue owns all picture calls.
final class SoftwareHEVC {
    // Session creation alone succeeds on A13 even when preparing the encoder
    // at the same size fails. Do not treat resource pressure as a size limit.
    static func needsFallback(width: Int32, height: Int32,
                              prepare: (Int32, Int32) -> OSStatus = prepareHEVC) -> Bool {
        guard width > 0, height > 0, max(width, height) > 4096,
              width.isMultiple(of: 2), height.isMultiple(of: 2),
              Int64(width) * Int64(height) <= 35_651_584 else { return false }
        return prepare(width, height) == kVTParameterErr
    }

    private static func prepareHEVC(width: Int32, height: Int32) -> OSStatus {
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: width, height: height, codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &session
        )
        guard status == noErr, let session else { return status }
        defer { VTCompressionSessionInvalidate(session) }
        return VTCompressionSessionPrepareToEncodeFrames(session)
    }

    private static let slot = DispatchSemaphore(value: 1)
    private let api: kvz_api
    private let encoder: OpaquePointer
    private let duration: CMTime
    private let width: Int
    private let height: Int
    let format: CMVideoFormatDescription

    private static func failure(_ text: String) -> NSError {
        NSError(domain: "Encoder.SoftwareHEVC", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
    }

    init(width: Int, height: Int, duration: CMTime, bitrate: Int, color: TaptionColorDescription,
         sarWidth: Int, sarHeight: Int) throws {
        guard width > 0, height > 0, width <= 16_888, height <= 16_888,
              width.isMultiple(of: 2), height.isMultiple(of: 2), width * height <= 35_651_584,
              duration.isNumeric, duration.value > 0, duration.value <= Int32.max,
              duration.seconds >= 1.0 / 1000 else {
            throw Self.failure("Invalid HEVC picture size or frame duration.")
        }
        guard Self.slot.wait(timeout: .now()) == .success else {
            throw Self.failure("Another software HEVC export is running.")
        }
        var opened: OpaquePointer?
        var initialized = false
        defer {
            if !initialized {
                if let opened { kvz_api_get(8).pointee.encoder_close(opened) }
                Self.slot.signal()
            }
        }
        let api = kvz_api_get(8).pointee
        guard let c = api.config_alloc() else { throw Self.failure("Cannot allocate HEVC settings.") }
        defer { _ = api.config_destroy(c) }
        guard api.config_init(c) != 0 else { throw Self.failure("Cannot initialize HEVC settings.") }
        c.pointee.enable_logging_output = 0
        guard api.config_parse(c, "preset", "ultrafast") != 0,
              api.config_parse(c, "gop", "0") != 0,
              api.config_parse(c, "bitrate", String(bitrate)) != 0 else {
            throw Self.failure("Unsupported HEVC settings.")
        }
        c.pointee.width = Int32(width)
        c.pointee.height = Int32(height)
        c.pointee.framerate_num = duration.timescale
        c.pointee.framerate_denom = Int32(duration.value)
        c.pointee.intra_period = max(1, Int32((2 / duration.seconds).rounded()))
        c.pointee.threads = 2
        c.pointee.owf = 0 // No delayed frames or reordering.
        c.pointee.vps_period = -1 // Parameter sets belong in hvcC.
        c.pointee.hash = KVZ_HASH_NONE
        c.pointee.add_encoder_info = 0
        if (1...65535).contains(sarWidth), (1...65535).contains(sarHeight) {
            c.pointee.vui.sar_width = Int32(sarWidth)
            c.pointee.vui.sar_height = Int32(sarHeight)
        }
        c.pointee.vui.colorprim = [.bt709: 1, .bt2020: 9, .p3D65: 12, .smpteC: 6][color.primaries] ?? 2
        c.pointee.vui.transfer = [.bt709: 1, .linear: 8, .sRGB: 13, .pq: 16, .hlg: 18][color.transfer] ?? 2
        c.pointee.vui.colormatrix = [.bt709: 1, .bt601: 6, .smpte240M: 7, .bt2020NonConstantLuminance: 9][color.matrix] ?? 2
        guard let enc = api.encoder_open(c) else { throw Self.failure("Cannot start software HEVC.") }
        opened = enc
        var chunks: UnsafeMutablePointer<kvz_data_chunk>?
        var count: UInt32 = 0
        defer { api.chunk_free(chunks) }
        guard api.encoder_headers(enc, &chunks, &count) != 0 else { throw Self.failure("Missing HEVC headers.") }
        let units = try Self.units(chunks, count: count)
        guard units.map({ ($0[$0.startIndex] >> 1) & 63 }) == [32, 33, 34] else { throw Self.failure("Invalid parameter sets.") }
        var result: CMFormatDescription?
        let status = units[0].withUnsafeBufferPointer { v in
            units[1].withUnsafeBufferPointer { s in
                units[2].withUnsafeBufferPointer { p in
                    CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: 3,
                        parameterSetPointers: [v.baseAddress!, s.baseAddress!, p.baseAddress!],
                        parameterSetSizes: [v.count, s.count, p.count], nalUnitHeaderLength: 4,
                        extensions: nil, formatDescriptionOut: &result)
                }
            }
        }
        guard status == noErr, let result,
              CMVideoFormatDescriptionGetDimensions(result).width == width,
              CMVideoFormatDescriptionGetDimensions(result).height == height else { throw Self.failure("Invalid HEVC format.") }
        self.api = api
        self.encoder = enc
        self.format = result
        self.width = width
        self.height = height
        self.duration = duration
        initialized = true
    }

    deinit {
        api.encoder_close(encoder)
        Self.slot.signal()
    }

    // Annex B start codes may straddle chunk boundaries.
    private static func units(_ head: UnsafeMutablePointer<kvz_data_chunk>?, count: UInt32) throws -> [ArraySlice<UInt8>] {
        var bytes = [UInt8]()
        bytes.reserveCapacity(Int(count))
        var next = head
        while let chunk = next {
            let length = Int(chunk.pointee.len)
            withUnsafeBytes(of: &chunk.pointee.data) { bytes.append(contentsOf: $0.prefix(length)) }
            next = chunk.pointee.next
        }
        guard bytes.count == Int(count) else { throw failure("Incomplete HEVC access unit.") }
        return try splitAnnexB(bytes)
    }

    // Keep slices of the joined access unit. Search for the terminator of
    // each start code without iterating the entire payload in Swift.
    static func splitAnnexB(_ bytes: [UInt8]) throws -> [ArraySlice<UInt8>] {
        var units = [ArraySlice<UInt8>]()
        var start: Int?
        bytes.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 2
            while offset < buffer.count,
                  let one = memchr(base + offset, 1, buffer.count - offset) {
                let index = base.distance(to: UnsafeRawPointer(one))
                offset = index + 1
                guard buffer[index - 1] == 0, buffer[index - 2] == 0 else { continue }
                var prefix = index - 2
                while prefix > 0 && buffer[prefix - 1] == 0 { prefix -= 1 }
                if let start { units.append(bytes[start..<prefix]) }
                start = offset
            }
        }
        if let start { units.append(bytes[start...]) }
        guard !units.isEmpty, units.allSatisfy({ $0.count >= 2 }) else {
            throw failure("Incomplete HEVC access unit.")
        }
        return units
    }

    static func splitChroma(_ uv: UnsafePointer<UInt8>, _ pitch:Int, _ u: UnsafeMutablePointer<UInt8>, _ v: UnsafeMutablePointer<UInt8>, _ stride:Int, _ width:Int, _ height:Int) -> vImage_Error {
        let w = vImagePixelCount(width / 2), h = vImagePixelCount(height / 2)
        let cb = vImage_Buffer(data: u, height: h, width: w, rowBytes: stride)
        let cr = vImage_Buffer(data: v, height: h, width: w, rowBytes: stride)
        return withUnsafePointer(to: cb) { blue in
            withUnsafePointer(to: cr) { red in
                var sources: [UnsafeRawPointer?] = [UnsafeRawPointer(uv), UnsafeRawPointer(uv + 1)]
                var planes: [UnsafePointer<vImage_Buffer>?] = [blue, red]
                return vImageConvert_ChunkyToPlanar8(&sources, &planes, 2, 2, w, h, pitch, vImage_Flags(kvImageDoNotTile))
            }
        }
    }

    // The writer holds its single queue slot during cooling. Wake on cancellation
    // instead of polling both the writer and the blocked decoder every 50 ms.
    enum Cooling: Equatable {
        case none, pace(milliseconds: Int), recover

        // Pace fast bursts before serious pressure. Count time already spent
        // encoding, decoding or waiting for the muxer against the interval.
        static func policy(_ state: ProcessInfo.ThermalState, seconds: TimeInterval,
                           sinceLastStart: TimeInterval?) -> Cooling {
            if state == .critical || (state == .serious && seconds >= 60) { return .recover }
            let elapsed = max(0, sinceLastStart ?? .infinity)
            let delay: Int
            switch state {
            case .nominal:
                delay = Int(min(150, max(0, 700 - elapsed * 1_000)))
            case .fair, .serious:
                let floor = state == .serious ? 250 : 0
                delay = Int(min(650, max(Double(floor), 1_100 - elapsed * 1_000)))
            default:
                return .none
            }
            return delay > 0 ? .pace(milliseconds: delay) : .none
        }

        func waitUnlessCancelled(wait: (Int) -> Bool, state: () -> ProcessInfo.ThermalState) -> Bool {
            switch self {
            case .none: return true
            case .pace(let milliseconds): return wait(milliseconds)
            case .recover:
                for _ in 0..<90 {
                    guard wait(500) else { return false }
                    let current = state()
                    if current == .nominal || current == .fair { break }
                }
                return true
            }
        }
    }

    private func picture(_ frame: CVPixelBuffer) throws -> UnsafeMutablePointer<kvz_picture> {
        guard CVPixelBufferGetPixelFormatType(frame) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferGetWidth(frame) == width, CVPixelBufferGetHeight(frame) == height,
              CVPixelBufferLockBaseAddress(frame, .readOnly) == kCVReturnSuccess else {
            throw Self.failure("Invalid software encoder input.")
        }
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        guard let y = CVPixelBufferGetBaseAddressOfPlane(frame, 0),
              let uv = CVPixelBufferGetBaseAddressOfPlane(frame, 1)?.assumingMemoryBound(to: UInt8.self),
              let image = api.picture_alloc(Int32(width), Int32(height)) else {
            throw Self.failure("Cannot allocate HEVC picture.")
        }
        let stride = Int(image.pointee.stride)
        let yPitch = CVPixelBufferGetBytesPerRowOfPlane(frame, 0)
        let uvPitch = CVPixelBufferGetBytesPerRowOfPlane(frame, 1)
        if stride == yPitch, height > 0 {
            memcpy(image.pointee.y, y, stride * (height - 1) + width)
        } else {
            for row in 0..<height {
                memcpy(image.pointee.y.advanced(by: row * stride), y.advanced(by: row * yPitch), width)
            }
        }
        guard Self.splitChroma(uv, uvPitch, image.pointee.u, image.pointee.v,
                               stride / 2, width, height) == kvImageNoError else {
            api.picture_free(image)
            throw Self.failure("Cannot separate NV12 chroma planes.")
        }
        return image
    }

    func encode(_ frame: CVPixelBuffer, at time: CMTime) throws -> CMSampleBuffer {
        let image = try picture(frame)
        defer { api.picture_free(image) }
        image.pointee.pts = time.value
        var chunks: UnsafeMutablePointer<kvz_data_chunk>?
        var count: UInt32 = 0
        defer { api.chunk_free(chunks) }
        guard api.encoder_encode(encoder, image, &chunks, &count, nil, nil, nil) != 0 else {
            throw Self.failure("HEVC encoding failed.")
        }
        let units = try Self.units(chunks, count: count)
        let (block, size, sync) = try Self.makeAVCCBlockBuffer(from: units)
        var sizeOut = size
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: time, decodeTimeStamp: time)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &sizeOut, sampleBufferOut: &sample) == noErr, let sample else {
            throw Self.failure("Cannot package HEVC sample.")
        }
        if !sync {
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
                  let entry = (attachments as NSArray).firstObject as? NSMutableDictionary else {
                throw Self.failure("Missing HEVC sample attachments.")
            }
            entry[kCMSampleAttachmentKey_NotSync] = true
        }
        return sample
    }

    /// Packages Annex B NAL slices directly into a length-prefixed AVCC CMBlockBuffer without an intermediate Data copy.
    static func makeAVCCBlockBuffer(from units: [ArraySlice<UInt8>]) throws -> (block: CMBlockBuffer, length: Int, isSync: Bool) {
        var totalBytes: Int64 = 0
        var sync = false
        for unit in units {
            if let header = unit.first, (16...23).contains((header >> 1) & 63) { sync = true }
            totalBytes += 4 + Int64(unit.count)
            guard totalBytes <= Int64(Int.max), unit.count <= Int(UInt32.max) else {
                throw failure("HEVC sample exceeds supported buffer size.")
            }
        }
        let size = Int(totalBytes)
        var block: CMBlockBuffer?
        guard size > 0,
              CMBlockBufferCreateWithMemoryBlock(
                  allocator: nil,
                  memoryBlock: nil,
                  blockLength: size,
                  blockAllocator: nil,
                  customBlockSource: nil,
                  offsetToData: 0,
                  dataLength: size,
                  flags: CMBlockBufferFlags(kCMBlockBufferAssureMemoryNowFlag),
                  blockBufferOut: &block
              ) == noErr,
              let block else {
            throw failure("Cannot allocate HEVC sample.")
        }
        var dataPointer: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(
            block,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: nil,
            dataPointerOut: &dataPointer
        ) == noErr, let dataPointer else {
            throw failure("Cannot access HEVC sample buffer.")
        }
        var offset = 0
        for unit in units {
            var length = UInt32(unit.count).bigEndian
            withUnsafeBytes(of: &length) { lengthBytes in
                memcpy(dataPointer.advanced(by: offset), lengthBytes.baseAddress!, 4)
            }
            offset += 4
            unit.withUnsafeBytes { unitBytes in
                if let baseAddress = unitBytes.baseAddress, !unit.isEmpty {
                    memcpy(dataPointer.advanced(by: offset), baseAddress, unit.count)
                }
            }
            offset += unit.count
        }
        return (block, size, sync)
    }
}
