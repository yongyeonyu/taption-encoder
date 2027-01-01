// swift-tools-version: 6.0
import PackageDescription

// The encoder core shared by BOKKI Editor, BOKKI Encoder and FINALiER: the decisions about the hardware
// encoder that the three apps used to keep as three copies of the same lines, and the lossless (stream copy)
// re-wrap two of them carried word for word.
//
//   BokkiEncoderCore   AVFoundation and VideoToolbox only. No UI, no app types, no logging, no localisation.
//
// This manifest stays dependency-free, like finalier-kit's, so any of the three apps can take it as a local
// package without pulling anything else in.
let package = Package(
    name: "BokkiEncoderKit",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "BokkiEncoderCore", targets: ["BokkiEncoderCore"])
    ],
    targets: [
        .target(name: "BokkiEncoderCore", swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "BokkiEncoderCoreTests", dependencies: ["BokkiEncoderCore"], swiftSettings: [.swiftLanguageMode(.v5)])
    ]
)
