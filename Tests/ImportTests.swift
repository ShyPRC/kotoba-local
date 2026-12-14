import AVFoundation
import XCTest
@testable import KotobaLocal

final class ImportTests: XCTestCase {
    @MainActor func testFailedImportsLeaveLibraryAndSelectionUntouched() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = Library(root: root.appending(path: "Recordings"))
        let existing = try library.create()
        library.update(existing) { $0.title = "Keep me" }
        let empty = root.appending(path: "empty.wav")
        let corrupt = root.appending(path: "corrupt.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        try AVAudioFile(forWriting: empty, settings: format.settings).close()
        try Data("invalid audio".utf8).write(to: corrupt)

        for source in [root.appending(path: "missing.wav"), corrupt, empty] {
            let original = try? Data(contentsOf: source)
            do {
                _ = try await library.importAudio(from: source, title: nil, languages: .legacy)
                XCTFail("Unexpected success importing \(source.lastPathComponent)")
            } catch {
                XCTAssertFalse(error.localizedDescription.isEmpty)
            }
            XCTAssertEqual(try? Data(contentsOf: source), original)
            XCTAssertEqual(library.selection, existing)
            XCTAssertEqual(library.recordings.map(\.id), [existing])
            let reopened = Library(root: library.root)
            XCTAssertNil(reopened.message)
            XCTAssertEqual(reopened.selected?.title, "Keep me")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: library.root.path), [existing.uuidString])
        }
    }

    @MainActor func testSuccessfulImportAndRetranscriptionKeepIndependentCopies() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = Library(root: root.appending(path: "Recordings"))
        let source = root.appending(path: "Memo.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000))
        buffer.frameLength = 16000
        buffer.floatChannelData![0].update(repeating: 0.01, count: 16000)
        let file = try AVAudioFile(forWriting: source, settings: format.settings)
        try file.write(from: buffer)
        file.close()

        let firstID = try await library.importAudio(from: source, title: nil, languages: .legacy)
        let first = try XCTUnwrap(library.audio(firstID))
        XCTAssertEqual(library.selected?.title, "Memo")
        XCTAssertEqual(library.selected?.duration, 1)
        let languages = RecordingLanguages(source: "ja-JP", target: nil)
        let secondID = try await library.importAudio(from: first, title: "Copy", languages: languages)
        XCTAssertNotEqual(firstID, secondID)
        XCTAssertEqual(library.selected?.title, "Copy")
        let reopened = Library(root: library.root)
        XCTAssertEqual(reopened.recordings.first { $0.id == firstID }?.languagePair, .legacy)
        XCTAssertEqual(reopened.recordings.first { $0.id == secondID }?.languagePair, languages)
        let second = try XCTUnwrap(reopened.audio(secondID))
        XCTAssertEqual(try Data(contentsOf: source), try Data(contentsOf: first))
        XCTAssertEqual(try Data(contentsOf: source), try Data(contentsOf: second))
    }
}
