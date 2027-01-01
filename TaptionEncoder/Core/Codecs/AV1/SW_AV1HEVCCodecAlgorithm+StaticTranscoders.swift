import AudioToolbox
import CLibVLC
@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import Darwin
import Foundation

enum SW_H264HEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .h264,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "H.264 to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .h264)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "H.264",
            progress: progress
        )
    }
}

enum SW_HEVCHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .hevc,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "H.265 to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .hevc)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "H.265 / HEVC",
            progress: progress
        )
    }
}

enum SW_DolbyVisionHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .dolbyVisionHEVC,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "Dolby Vision H.265 to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .dolbyVisionHEVC)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "Dolby Vision H.265",
            progress: progress
        )
    }
}

enum SW_VP9HEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .vp9,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "VP9 to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .vp9)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "VP9",
            progress: progress
        )
    }
}

enum SW_VP8HEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .vp8,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "VP8 to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .vp8)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "VP8",
            progress: progress
        )
    }
}

enum SW_MPEG2HEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .mpeg2,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "MPEG-2 to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .mpeg2)
        #if canImport(TaptionFFmpegDecodeBridge)
        // VLC's playback clock can discard late pictures before our callbacks, even
        // when the video output is set to keep them. Decode PS packets through EOF.
        if usesFieldBlend(request.sourceURL) {
            do {
                return try await SW_FFmpegDecodeBridgeFallbackTranscoder.transcode(
                    request: request, progress: progress
                )
            } catch SW_FFmpegDecodeBridgeRunnerError.probeFailed {
                // Unsupported PS variants (e.g. an unavailable sound decoder) still
                // have the original VLC route. Do not retry a partial writer failure.
                try Task.checkCancellation()
            }
        }
        #endif
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "MPEG-2",
            progress: progress
        )
    }

    static func usesFieldBlend(_ url: URL) -> Bool {
        guard ["mpg", "mpeg", "mpe"].contains(url.pathExtension.lowercased()),
              let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        guard let header = try? file.read(upToCount: 128 * 1024),
              header.starts(with: [0, 0, 1, 0xba]) else { return false }
        return SW_ClockFreeDecode.interlacedPictureHeader(header)
    }

}

enum SW_MPEG1HEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .mpeg1,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "MPEG-1 to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .mpeg1)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "MPEG-1",
            progress: progress
        )
    }
}

enum SW_MPEG4VisualHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .mpeg4Visual,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "MPEG-4 Visual to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .mpeg4Visual)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "MPEG-4 Visual",
            progress: progress
        )
    }
}

enum SW_H263HEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .h263,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "H.263 to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .h263)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "H.263",
            progress: progress
        )
    }
}

enum SW_H261HEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .h261,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "H.261 to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .h261)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "H.261",
            progress: progress
        )
    }
}

enum SW_FlashVideoHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .flashVideo,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "Flash Video to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .flashVideo)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "Flash Video",
            progress: progress
        )
    }
}

enum SW_MicrosoftMPEG4V2HEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .microsoftMPEG4V2,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "Microsoft MPEG-4 V2 to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .microsoftMPEG4V2)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "Microsoft MPEG-4 V2",
            progress: progress
        )
    }
}

enum SW_MicrosoftMPEG4V3HEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .microsoftMPEG4V3,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "Microsoft MPEG-4 V3 to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .microsoftMPEG4V3)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "Microsoft MPEG-4 V3",
            progress: progress
        )
    }
}

enum SW_MotionJPEGHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .motionJPEG,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "Motion JPEG to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .motionJPEG)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "Motion JPEG",
            progress: progress
        )
    }
}

enum SW_JPEG2000HEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .jpeg2000,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "JPEG 2000 to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .jpeg2000)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "JPEG 2000",
            progress: progress
        )
    }
}

enum SW_JPEGLSHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .jpegLS,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "JPEG-LS to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .jpegLS)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "JPEG-LS",
            progress: progress
        )
    }
}

enum SW_LosslessJPEGHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .losslessJPEG,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "Lossless JPEG to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .losslessJPEG)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "Lossless JPEG",
            progress: progress
        )
    }
}

enum SW_AnimationHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .animation,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "Apple Animation to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .animation)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "Apple Animation",
            progress: progress
        )
    }
}

enum SW_CinepakHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .cinepak,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "Cinepak to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .cinepak)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "Cinepak",
            progress: progress
        )
    }
}

enum SW_SorensonVideoHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .sorensonVideo,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "Sorenson Video to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .sorensonVideo)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "Sorenson Video",
            progress: progress
        )
    }
}

enum SW_SorensonVideo3HEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .sorensonVideo3,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "Sorenson Video 3 to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .sorensonVideo3)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "Sorenson Video 3",
            progress: progress
        )
    }
}

enum SW_QuickTimeVideoHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .quickTimeVideo,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "QuickTime Video to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .quickTimeVideo)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "QuickTime Video",
            progress: progress
        )
    }
}

enum SW_TheoraHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .theora,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "Theora to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .theora)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "Theora",
            progress: progress
        )
    }
}

enum SW_RealVideo1HEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .realVideo1,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "RealVideo 1.0 to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .realVideo1)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "RealVideo 1.0",
            progress: progress
        )
    }
}

enum SW_RealVideoHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .realVideo,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "RealVideo to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .realVideo)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "RealVideo",
            progress: progress
        )
    }
}

enum SW_RoQVideoHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .roqVideo,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "RoQ Video to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .roqVideo)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "RoQ Video",
            progress: progress
        )
    }
}

enum SW_WMVHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .wmv,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "Windows Media Video to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .wmv)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "Windows Media Video",
            progress: progress
        )
    }
}

enum SW_MicrosoftVideo1HEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .microsoftVideo1,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "Microsoft Video 1 to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .microsoftVideo1)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "Microsoft Video 1",
            progress: progress
        )
    }
}

enum SW_ASUSV1HEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .asusV1,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "ASUS V1 to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .asusV1)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "ASUS V1",
            progress: progress
        )
    }
}

enum SW_ASUSV2HEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .asusV2,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "ASUS V2 to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .asusV2)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "ASUS V2",
            progress: progress
        )
    }
}

enum SW_FlashScreenVideoHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .flashScreenVideo,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "Flash Screen Video to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .flashScreenVideo)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "Flash Screen Video",
            progress: progress
        )
    }
}

enum SW_FlashScreenVideo2HEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .flashScreenVideo2,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "Flash Screen Video 2 to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .flashScreenVideo2)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "Flash Screen Video 2",
            progress: progress
        )
    }
}

enum SW_ZMBVHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .zmbv,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "ZMBV to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .zmbv)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "ZMBV",
            progress: progress
        )
    }
}

enum SW_CLJRHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .cljr,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "CLJR to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .cljr)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "CLJR",
            progress: progress
        )
    }
}

enum SW_V410HEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .v410,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "V410 to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .v410)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "V410",
            progress: progress
        )
    }
}

enum SW_FFV1HEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .ffv1,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "FFV1 to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .ffv1)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "FFV1",
            progress: progress
        )
    }
}

enum SW_HuffYUVHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .huffYUV,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "HuffYUV to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .huffYUV)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "HuffYUV",
            progress: progress
        )
    }
}

enum SW_DVCProHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .dvcPro,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "DVCPro to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .dvcPro)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "DVCPro",
            progress: progress
        )
    }
}

enum SW_DVCProHDHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .dvcProHD,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "DVCPro HD to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .dvcProHD)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "DVCPro HD",
            progress: progress
        )
    }
}

enum SW_DVHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .dv,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "DV to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .dv)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "DV",
            progress: progress
        )
    }
}

enum SW_YUV4HEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .yuv4,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "YUV4 to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .yuv4)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "YUV4",
            progress: progress
        )
    }
}

enum SW_CineFormHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .cineForm,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "GoPro CineForm to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .cineForm)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "GoPro CineForm",
            progress: progress
        )
    }
}

enum SW_DNxHDHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .dnxhd,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "DNxHD to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .dnxhd)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "DNxHD",
            progress: progress
        )
    }
}

enum SW_V308HEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .v308,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "V308 to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .v308)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "V308",
            progress: progress
        )
    }
}

enum SW_V408HEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .v408,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "V408 to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .v408)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "V408",
            progress: progress
        )
    }
}

enum SW_V210HEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .v210,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "V210 to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .v210)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "V210",
            progress: progress
        )
    }
}

enum SW_SnowHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .snow,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "Snow to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .snow)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "Snow",
            progress: progress
        )
    }
}

enum SW_UtVideoHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .utVideo,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "Ut Video to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .utVideo)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "Ut Video",
            progress: progress
        )
    }
}

enum SW_MagicYUVHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .magicYUV,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "MagicYUV to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .magicYUV)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "MagicYUV",
            progress: progress
        )
    }
}

enum SW_PNGVideoHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .pngVideo,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "PNG Video to H.265 Software"
    )

    /// The planner fills in source values for output verification. At the PNG cursor boundary
    /// only a change to those values requires rendering. Keep bitrate and optimization requests.
    static func requestPolicy(for plan: TaptionEncodingPlan) -> TaptionVideoOutputPolicy {
        var policy = plan.outputPolicy
        guard policy.qualityPolicy == .preserveSourceVisuals,
              let source = plan.sourcePreservationRequirements,
              let url = plan.sourceURL, [.mov, .avi].contains(TaptionVideoContainer.inferred(from: url)),
              policy.advancedOptions.resizeTo == source.displaySize,
              policy.advancedOptions.frameRate == source.frameRate,
              policy.advancedOptions.rotationDegrees == source.rotationDegrees,
              policy.advancedOptions.color == source.color else {
            return policy
        }
        policy.advancedOptions.resizeTo = nil
        policy.advancedOptions.frameRate = nil
        policy.advancedOptions.rotationDegrees = nil
        policy.advancedOptions.color = nil
        return policy
    }

    private static func optionsAllowAudio(
        _ plan: HW_AppleHEVCCodecAlgorithm.SizedWriterAudioPlan,
        policy: TaptionVideoOutputPolicy
    ) -> Bool {
        if case .noAudio = plan { return true }
        return policy.audioCodec == .aac
    }

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .pngVideo)
        // MOV stores a complete PNG in each sample. Read these in decode order with their
        // original timestamps instead of letting VLC synthesize a 25 Hz playback timeline.
        let options = request.options.outputPolicy.advancedOptions
        let container = TaptionVideoContainer.inferred(from: request.sourceURL)
        if options.resizeTo == nil, options.frameRate == nil, options.rotationDegrees == nil,
           options.color == nil {
            if container == .avi, let cursor = AVIOpenDMLHeader.pngCursor(for: request.sourceURL) {
                return try await HW_AppleHEVCCodecAlgorithm.transcodeAppleNativeStillImageVideo(
                    request: request, avi: cursor, progress: progress
                )
            }
            if container == .mov {
                let asset = AVURLAsset(url: request.sourceURL)
                if let track = try await asset.loadTracks(withMediaType: .video).first,
                   try await track.load(.canProvideSampleCursors),
                   let audio = try await HW_AppleHEVCCodecAlgorithm.sizedWriterAudioPlan(for: request, asset: asset),
                   optionsAllowAudio(audio, policy: request.options.outputPolicy) {
                    return try await HW_AppleHEVCCodecAlgorithm.transcodeAppleNativeStillImageVideo(
                        request: request, audioSource: (asset, audio), progress: progress
                    )
                }
            }
        }
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "PNG Video",
            progress: progress
        )
    }
}

enum SW_R10KHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .r10k,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "R10K to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .r10k)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "R10K",
            progress: progress
        )
    }
}

enum SW_R210HEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .r210,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "R210 to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .r210)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "R210",
            progress: progress
        )
    }
}

enum SW_MicrosoftRLEHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .microsoftRLE,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "Microsoft RLE to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .microsoftRLE)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "Microsoft RLE",
            progress: progress
        )
    }
}

enum SW_QuickTimeGraphicsHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .quickTimeGraphics,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "QuickTime Graphics to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .quickTimeGraphics)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "QuickTime Graphics",
            progress: progress
        )
    }
}

enum SW_RawVideoHEVCTranscoder: TaptionStaticCodecTranscodingAlgorithm {
    static let descriptor = TaptionCodecAlgorithmDescriptor(
        sourceCodec: .rawVideo,
        outputCodec: .hevc,
        mode: .software,
        backend: .softwareVLCDecoder,
        displayName: "Raw Video to H.265 Software"
    )

    static func transcode(
        request: TaptionCodecTranscodeRequest,
        progress: @escaping (TaptionEncodingProgress) -> Void
    ) async throws -> TaptionCodecTranscodeOutput {
        try SW_AV1HEVCTranscoder.validate(request: request, sourceCodec: .rawVideo)
        return try await SW_AV1HEVCTranscoder.transcodeToHEVC(
            request: request,
            sourceCodecLabel: "Raw Video",
            progress: progress
        )
    }
}
