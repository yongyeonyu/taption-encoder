import Foundation

struct AppConfiguration: Equatable {
    static let marketingURL = URL(string: "https://bokkiyaw.com/products/encoder/")!
    static let supportURL = URL(string: "https://bokkiyaw.com/support/encoder/")!
    static let privacyPolicyURL = URL(string: "https://bokkiyaw.com/privacy/encoder/")!
    static let openSourceURL = URL(string: "https://bokkiyaw.com/licenses/")!
    static let supportEmail = "support@bokkiyaw.com"
    static let supportEmailURL = URL(string: "mailto:support@bokkiyaw.com")!

    /// Info.plist key filled from the `POSTHOG_API_KEY` build setting (`Config/PostHog.xcconfig`).
    static let postHogProjectTokenInfoKey = "POSTHOG_API_KEY"

    /// The PostHog project token, or `nil` when the build has none, which keeps analytics off.
    static func postHogProjectToken(bundle: Bundle = .main) -> String? {
        postHogProjectToken(from: bundle.object(forInfoDictionaryKey: postHogProjectTokenInfoKey))
    }

    static func postHogProjectToken(from value: Any?) -> String? {
        guard let token = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty,
              !token.hasPrefix("$(") else {
            return nil
        }
        return token
    }

    let appName: String
    let bundleIdentifier: String
    let minimumOSDescription: String
    let outputSuffix: String
    let defaultOutputContainer: TaptionVideoContainer
    let defaultOutputCodec: TaptionVideoCodec
    let backgroundEncodingMinimumMajorVersion: Int

    init(
        appName: String = "BOKKI Encoder",
        bundleIdentifier: String = "com.taption.encoder",
        minimumOSDescription: String = "iOS/iPadOS 18.0",
        outputSuffix: String = "_taption",
        defaultOutputContainer: TaptionVideoContainer = .mp4,
        defaultOutputCodec: TaptionVideoCodec = .hevc,
        backgroundEncodingMinimumMajorVersion: Int = 26
    ) {
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.minimumOSDescription = minimumOSDescription
        self.outputSuffix = outputSuffix
        self.defaultOutputContainer = defaultOutputContainer
        self.defaultOutputCodec = defaultOutputCodec
        self.backgroundEncodingMinimumMajorVersion = backgroundEncodingMinimumMajorVersion
    }
}
