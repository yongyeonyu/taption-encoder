import Foundation

struct FeatureFlags: Equatable {
    var isRealEncodingEnabled: Bool
    var isAdMobEnabled: Bool
    var isProjectEditingEnabled: Bool
    var isMergeEditingEnabled: Bool

    init(
        isRealEncodingEnabled: Bool = false,
        isAdMobEnabled: Bool = false,
        isProjectEditingEnabled: Bool = false,
        isMergeEditingEnabled: Bool = false
    ) {
        self.isRealEncodingEnabled = isRealEncodingEnabled
        self.isAdMobEnabled = isAdMobEnabled
        self.isProjectEditingEnabled = isProjectEditingEnabled
        self.isMergeEditingEnabled = isMergeEditingEnabled
    }

    static let phase0 = FeatureFlags(
        isRealEncodingEnabled: true,
        isAdMobEnabled: true
    )
}
