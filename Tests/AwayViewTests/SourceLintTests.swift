import XCTest

/// ソースを文字列として検査する lint。型やふつうのテストでは守れない約束だけを置く
final class SourceLintTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static let sourceDir = root.appendingPathComponent("Sources/AwayView")

    /// (ファイル名, 行番号, コメントを除いた行)
    private func codeLines() throws -> [(file: String, number: Int, code: String)] {
        let files = try FileManager.default.contentsOfDirectory(at: Self.sourceDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertFalse(files.isEmpty, "no sources under \(Self.sourceDir.path)")
        return try files.flatMap { url in
            try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n").enumerated().map {
                (url.lastPathComponent, $0.offset + 1, $0.element.components(separatedBy: "//")[0])
            }
        }
    }

    private func strings(_ language: String) throws -> Set<String> {
        let url = Self.sourceDir.appendingPathComponent("Resources/\(language).lproj/Localizable.strings")
        let table = try XCTUnwrap((try String(contentsOf: url, encoding: .utf8) as NSString)
            .propertyListFromStringsFileFormat() as? [String: String], "cannot parse \(url.path)")
        return Set(table.keys)
    }

    func testSuiteDefaultsAreOpenedOnlyThroughTheFactory() throws {
        let hits = try codeLines().filter { $0.code.contains("UserDefaults(suiteName:") }
        XCTAssertEqual(hits.map(\.file), ["SettingsStore.swift"], """
            use UserDefaults.awayView() instead of UserDefaults(suiteName:). Inside the .app the suite \
            name equals the bundle id and the initializer returns nil: \(hits.map { "\($0.file):\($0.number)" })
            """)
    }

    func testLogLinesAreEnglishOnly() throws {
        let call = try NSRegularExpression(pattern: #"\blog(Failure)?\("#)
        for line in try codeLines() {
            guard call.firstMatch(in: line.code, range: NSRange(line.code.startIndex..., in: line.code)) != nil else { continue }
            XCTAssertFalse(line.code.contains("L(") || line.code.unicodeScalars.contains { !$0.isASCII }, """
                \(line.file):\(line.number): watch.log is English-only. Pass a plain ASCII literal, \
                not L(...) or localized text
                """)
        }
    }

    func testLocalizedStringsGoThroughTheHelper() throws {
        let hits = try codeLines().filter { $0.code.contains("NSLocalizedString(") }
        XCTAssertEqual(hits.map(\.file), ["Localization.swift"], """
            use L("key") instead of NSLocalizedString. Without bundle: .module it reads the main bundle \
            and silently returns the key: \(hits.map { "\($0.file):\($0.number)" })
            """)
    }

    func testEveryLanguageDefinesTheSameKeys() throws {
        let en = try strings("en")
        let ja = try strings("ja")
        XCTAssertEqual(en.subtracting(ja), [], "keys missing from ja.lproj/Localizable.strings")
        XCTAssertEqual(ja.subtracting(en), [], "keys missing from en.lproj/Localizable.strings")
    }

    func testEveryLocalizedKeyInSourceIsDefined() throws {
        let en = try strings("en")
        let key = try NSRegularExpression(pattern: #"\bL\("([^"\\]+)""#)
        for line in try codeLines() {
            for match in key.matches(in: line.code, range: NSRange(line.code.startIndex..., in: line.code)) {
                let name = String(line.code[Range(match.range(at: 1), in: line.code)!])
                XCTAssertTrue(en.contains(name),
                              "\(line.file):\(line.number): L(\"\(name)\") is not in Localizable.strings (add it to en and ja)")
            }
        }
    }
}
