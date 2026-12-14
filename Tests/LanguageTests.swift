import XCTest
@testable import KotobaLocal

final class LanguageTests: XCTestCase {
    func testOldRecordingsUseJapaneseToSimplifiedChinese() throws {
        let data = Data("""
        {"id":"DF5AC28B-F12B-45BD-9139-81F0789D7224","title":"旧录音","createdAt":0,
         "duration":4,"audioName":"audio.caf","segments":[
         {"id":"08E29426-1319-4CDD-AFFD-01A6BD57B65D","start":0,"end":4,
          "japanese":"おはよう。","chinese":"早上好。","isFinal":true}]}
        """.utf8)
        let row = try JSONDecoder().decode(Recording.self, from: data)
        XCTAssertNil(row.languages)
        XCTAssertEqual(row.languagePair, RecordingLanguages(source: "ja-JP", target: "zh-Hans"))
        XCTAssertEqual(row.segments.first?.original, "おはよう。")
        XCTAssertEqual(row.segments.first?.translation, "早上好。")
    }

    func testTranscriptOnlyHasNoSecondLineOrPendingTranslation() throws {
        let row = Recording(title: "Memo", segments: [
            Segment(start: 1, end: 2, original: "Good morning.", translation: "旧翻译", isFinal: true),
            Segment(start: 3, end: 4, original: "Thank you.", isFinal: true)
        ], languages: .init(source: "en-US", target: nil))
        for format in ExportFormat.allCases {
            let text = row.exported(format)
            XCTAssertTrue(text.contains("Good morning."))
            XCTAssertTrue(text.contains("Thank you."))
            XCTAssertFalse(text.contains("旧翻译"))
            XCTAssertFalse(text.contains(localized("[翻译待完成]")))
        }
        XCTAssertEqual(row.exported(.srt).split(separator: "\n").count, 6)
    }

    @MainActor func testMixedLibraryKeepsPairsAndSkipsUnavailableTranslations() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = Library(root: root)
        let pairs: [RecordingLanguages] = [.legacy, .init(source: "fr-FR", target: "en"), .init(source: "en-US", target: nil)]
        for (index, pair) in pairs.enumerated() {
            let id = try library.create(languages: pair)
            library.update(id) {
                $0.createdAt = Date(timeIntervalSince1970: Double(index))
                $0.segments = [Segment(start: 1, end: 2, original: "Test", isFinal: true)]
            }
        }
        let reopened = Library(root: root)
        XCTAssertEqual(reopened.recordings.map(\.languagePair), pairs.reversed())
        XCTAssertEqual(reopened.nextTranslation()?.2, pairs[1])
        XCTAssertEqual(reopened.nextTranslation(excluding: [pairs[1]])?.2, pairs[0])
        XCTAssertNil(reopened.nextTranslation(excluding: [pairs[0], pairs[1]]))
    }

    func testLocalizedStringsShareKeysAndFormatArguments() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Resources")
        for table in ["Localizable", "InfoPlist"] {
            func strings(_ language: String) throws -> [String: String] {
                let data = try Data(contentsOf: folder.appending(path: "\(language).lproj/\(table).strings"))
                return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String])
            }
            let source = try strings("zh-Hans")
            for locale in ["zh-Hant", "en", "ja"] {
                let values = try strings(locale)
                XCTAssertEqual(Set(source.keys), Set(values.keys))
                for (key, value) in values {
                    let formats = #/%(?:lld|@)/#
                    XCTAssertFalse(value.isEmpty)
                    XCTAssertEqual(source[key]?.matches(of: formats).map { String($0.output) },
                                   value.matches(of: formats).map { String($0.output) }, "\(locale) · \(key)")
                }
            }
        }
    }
}
