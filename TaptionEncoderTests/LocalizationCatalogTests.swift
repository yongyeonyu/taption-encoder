import XCTest

/// P1-8: the app ships English and Korean. These tests read the String Catalogs and the Swift
/// sources, so a new user-visible literal without a Korean entry fails here instead of showing
/// English to a Korean user.
final class LocalizationCatalogTests: XCTestCase {
    private var rootURL: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    private func catalog(_ name: String) throws -> [String: [String: Any]] {
        let url = rootURL.appendingPathComponent("TaptionEncoder/\(name)")
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        XCTAssertEqual(object?["sourceLanguage"] as? String, "en")
        return try XCTUnwrap(object?["strings"] as? [String: [String: Any]])
    }

    private func value(_ entry: [String: Any], _ language: String) -> String? {
        let localizations = entry["localizations"] as? [String: Any]
        let unit = (localizations?[language] as? [String: Any])?["stringUnit"] as? [String: Any]
        return unit?["value"] as? String
    }

    func testEveryCatalogEntryHasEnglishAndKorean() throws {
        for name in ["Localizable.xcstrings", "InfoPlist.xcstrings"] {
            for (key, entry) in try catalog(name) {
                XCTAssertFalse((value(entry, "en") ?? "").isEmpty, "\(name): \(key) has no English")
                XCTAssertFalse((value(entry, "ko") ?? "").isEmpty, "\(name): \(key) has no Korean")
            }
        }
    }

    func testPhotoPermissionPromptsAreLocalized() throws {
        let strings = try catalog("InfoPlist.xcstrings")
        XCTAssertNotNil(strings["NSPhotoLibraryUsageDescription"])
        XCTAssertNotNil(strings["NSPhotoLibraryAddUsageDescription"])
    }

    /// Plain `Text("…")`, `Button("…")` and similar literals are localized by SwiftUI through the
    /// catalog, so each one needs an entry. Interpolated and symbol-only literals are skipped.
    func testSwiftUILiteralsHaveCatalogEntries() throws {
        let strings = try catalog("Localizable.xcstrings")
        let pattern = try NSRegularExpression(
            pattern: #"\b(?:Text|Button|Label|Section|Picker|Toggle|navigationTitle|accessibilityLabel|accessibilityHint)\("([A-Z][^"\\()]*)""#
        )
        let features = rootURL.appendingPathComponent("TaptionEncoder/Features")
        let files = FileManager.default.enumerator(at: features, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        XCTAssertFalse(files.isEmpty)

        var missing: [String] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            let range = NSRange(text.startIndex..., in: text)
            for match in pattern.matches(in: text, range: range) {
                guard let keyRange = Range(match.range(at: 1), in: text) else { continue }
                let key = String(text[keyRange])
                if strings[key] == nil { missing.append("\(file.lastPathComponent): \(key)") }
            }
        }
        XCTAssertTrue(missing.isEmpty, "Missing from Localizable.xcstrings:\n" + missing.joined(separator: "\n"))
    }

    /// A `String` handed to a card or the Live Activity is shown as it is, so SwiftUI never looks it
    /// up in the catalog. Pending saves reached Korean users in English this way.
    func testPendingSaveTextIsLocalized() throws {
        let url = rootURL.appendingPathComponent("TaptionEncoder/Features/Home/HomeViewModel.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        let start = try XCTUnwrap(text.range(of: "func pendingSaveQueueCardSnapshots()"))
        let end = try XCTUnwrap(text.range(of: "func enqueuePendingSaveJob(", range: start.upperBound..<text.endIndex))
        let cardBuilder = String(text[start.lowerBound..<end.lowerBound])

        let literal = try NSRegularExpression(pattern: #"(?<!localized: )"[A-Z][^"]*""#)
        let plain = literal.matches(in: cardBuilder, range: NSRange(cardBuilder.startIndex..., in: cardBuilder))
            .compactMap { Range($0.range, in: cardBuilder).map { String(cardBuilder[$0]) } }
        XCTAssertEqual(plain, [], "Plain strings in the pending-save card")

        let assignment = try NSRegularExpression(
            pattern: #"(?:saveGateMessage = |statusText: restorablePendingState\.requiresRewardedAd \? |item\.statusText = )"[A-Z]"#
        )
        XCTAssertEqual(assignment.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text)), 0)
    }

    /// `String(localized: "…")` calls in view models and error types. A key with an interpolation
    /// becomes `%@` / `%lld` in the catalog, so only plain literals are matched exactly; the
    /// interpolated ones are matched by their fixed text around the first placeholder.
    func testStringLocalizedLiteralsHaveCatalogEntries() throws {
        let strings = try catalog("Localizable.xcstrings")
        let keys = Array(strings.keys)
        let pattern = try NSRegularExpression(pattern: #"String\(localized: "((?:[^"\\]|\\.)*)""#)
        let app = rootURL.appendingPathComponent("TaptionEncoder")
        let files = FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []

        var missing: [String] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            let range = NSRange(text.startIndex..., in: text)
            for match in pattern.matches(in: text, range: range) {
                guard let keyRange = Range(match.range(at: 1), in: text) else { continue }
                let literal = String(text[keyRange]).replacingOccurrences(of: "\\\"", with: "\"")
                if literal.contains("\\(") {
                    let prefix = String(literal[..<literal.range(of: "\\(")!.lowerBound])
                    if prefix.isEmpty || keys.contains(where: { $0.hasPrefix(prefix) }) { continue }
                    missing.append("\(file.lastPathComponent): \(literal)")
                } else if strings[literal] == nil {
                    missing.append("\(file.lastPathComponent): \(literal)")
                }
            }
        }
        XCTAssertTrue(missing.isEmpty, "Missing from Localizable.xcstrings:\n" + missing.joined(separator: "\n"))
    }
}
