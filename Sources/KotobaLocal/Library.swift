import SwiftUI
import AppKit
import AVFoundation
import UniformTypeIdentifiers

@MainActor
final class Library: ObservableObject {
    @Published var recordings: [Recording] = []
    @Published var selection: UUID?
    @Published var message: String?
    let root: URL

    init(root: URL? = nil) {
        self.root = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "KotobaLocal/Recordings", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
            for directory in try FileManager.default.contentsOfDirectory(at: self.root, includingPropertiesForKeys: nil) where directory.hasDirectoryPath {
                do {
                    let data = try Data(contentsOf: directory.appending(path: "transcript.json"))
                    var recording = try JSONDecoder().decode(Recording.self, from: data)
                    // Older captures counted time asleep or never saved a final duration.
                    if recording.audioName == "audio.caf",
                       let audio = try? AVAudioFile(forReading: directory.appending(path: recording.audioName)),
                       audio.length > 0, audio.processingFormat.sampleRate > 0 {
                        recording.duration = Double(audio.length) / audio.processingFormat.sampleRate
                    }
                    recordings.append(recording)
                } catch { message = localized("有记录无法读取，原文件已保留") + " · " + error.localizedDescription }
            }
            recordings.sort { $0.createdAt > $1.createdAt }
            selection = recordings.first?.id
        } catch { message = localized("无法读取记录目录") + " · " + error.localizedDescription }
    }
    var selected: Recording? { recordings.first { $0.id == selection } }
    func directory(_ id: UUID) -> URL { root.appending(path: id.uuidString, directoryHint: .isDirectory) }
    func audio(_ id: UUID) -> URL? {
        guard let row = recordings.first(where: { $0.id == id }) else { return nil }
        return directory(id).appending(path: row.audioName)
    }
    @discardableResult func create(audioName: String = "audio.caf", languages: RecordingLanguages = .legacy) throws -> UUID {
        let row = Recording(title: localized("录音") + " " + Date().formatted(date: .abbreviated, time: .shortened), audioName: audioName, languages: languages)
        return try insert(row)
    }

    // Keep the current selection until the copy is readable and the metadata has been saved.
    func importAudio(from url: URL, title: String?, languages: RecordingLanguages) async throws -> UUID {
        var row = Recording(title: title ?? url.deletingPathExtension().lastPathComponent,
                            audioName: "audio." + url.pathExtension, languages: languages)
        let folder = directory(row.id)
        let destination = folder.appending(path: row.audioName)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        do {
            row.duration = try await Task.detached(priority: .userInitiated) {
                let source = url.resolvingSymlinksInPath()
                guard try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    throw AppFailure.message(localized("文件中没有可读取的音频。"))
                }
                try FileManager.default.copyItem(at: source, to: destination)
                let file = try AVAudioFile(forReading: destination)
                let format = file.processingFormat
                guard file.length > 0, format.sampleRate > 0, format.sampleRate.isFinite,
                      let probe = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else {
                    throw AppFailure.message(localized("文件中没有可读取的音频。"))
                }
                try file.read(into: probe)
                guard probe.frameLength > 0 else {
                    throw AppFailure.message(localized("文件中没有可读取的音频。"))
                }
                return Double(file.length) / format.sampleRate
            }.value
            try Task.checkCancellation()
            return try insert(row)
        } catch {
            // Only this import's new directory can be removed, never the source.
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    private func insert(_ row: Recording) throws -> UUID {
        try FileManager.default.createDirectory(at: directory(row.id), withIntermediateDirectories: true)
        try write(row)
        recordings.insert(row, at: 0)
        selection = row.id
        return row.id
    }
    func write(_ row: Recording) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(row).write(to: directory(row.id).appending(path: "transcript.json"), options: .atomic)
    }
    func update(_ id: UUID, _ action: (inout Recording) -> Void) {
        guard let index = recordings.firstIndex(where: { $0.id == id }) else { return }
        action(&recordings[index])
        do { try write(recordings[index]) }
        catch { message = localized("保存失败，请检查磁盘空间") + " · " + error.localizedDescription }
    }
    func nextTranslation(excluding skipped: Set<RecordingLanguages> = []) -> (UUID, Segment, RecordingLanguages)? {
        for row in recordings where row.languagePair.target != nil && !skipped.contains(row.languagePair) {
            if let segment = row.segments.first(where: { $0.isFinal && $0.translation.isEmpty && !$0.original.isEmpty }) { return (row.id, segment, row.languagePair) }
        }
        return nil
    }
    func export(_ format: ExportFormat) {
        guard let row = selected else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: format.rawValue) ?? .plainText]
        panel.nameFieldStringValue = row.title.replacingOccurrences(of: "/", with: "-") + "." + format.rawValue
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try row.exported(format).write(to: url, atomically: true, encoding: .utf8) }
        catch { message = localized("导出失败") + " · " + error.localizedDescription }
    }
}
