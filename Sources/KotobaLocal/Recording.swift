import Foundation

struct Segment: Codable, Identifiable, Equatable {
    var id = UUID()
    var start: Double
    var end: Double
    var original: String
    var translation = ""
    var isFinal = false

    // Keep the original on-disk keys so older libraries can be reopened.
    enum CodingKeys: String, CodingKey {
        case id, start, end, isFinal
        case original = "japanese"
        case translation = "chinese"
    }
}

struct Recording: Codable, Identifiable {
    var id = UUID()
    var title: String
    var createdAt = Date()
    var duration: Double = 0
    var audioName = "audio.caf"
    var segments: [Segment] = []
    var languages: RecordingLanguages?
    var languagePair: RecordingLanguages { languages ?? .legacy }

    func exported(_ format: ExportFormat) -> String {
        let rows = segments.filter { !$0.original.isEmpty }
        let pair = languagePair
        let source = RecordingLanguages.name(pair.source)
        let target = pair.target.map(RecordingLanguages.name)
        func translated(_ row: Segment) -> String {
            row.translation.isEmpty ? localized("[翻译待完成]") : row.translation
        }
        switch format {
        case .srt:
            return rows.enumerated().map { index, row in
                let times = "\(Self.srtTime(row.start)) --> \(Self.srtTime(max(row.end, row.start + 0.1)))"
                let lines = target == nil ? row.original : row.original + "\n" + translated(row)
                return "\(index + 1)\n\(times)\n\(lines)\n"
            }.joined(separator: "\n")
        case .txt, .markdown:
            let heading = format == .markdown ? "# " : ""
            let body = rows.map { row in
                let pending = row.isFinal ? "" : " " + localized("[未定稿]")
                var lines = "[\(Self.clock(row.start))]\(pending)\n\(source): \(row.original)"
                if let target { lines += "\n\(target): \(translated(row))" }
                return lines
            }.joined(separator: "\n\n")
            return "\(heading)\(title)\n\(createdAt.formatted(date: .numeric, time: .shortened)) · \(Self.clock(duration))\n\n\(body)\n"
        }
    }

    static func clock(_ seconds: Double) -> String {
        let value = max(0, Int(exactly: seconds.rounded(.towardZero)) ?? 0)
        return String(format: "%02d:%02d:%02d", value / 3600, value / 60 % 60, value % 60)
    }
    static func srtTime(_ seconds: Double) -> String {
        let ms = max(0, Int(exactly: (seconds * 1000).rounded()) ?? 0)
        return String(format: "%02d:%02d:%02d,%03d", ms / 3600000, ms / 60000 % 60, ms / 1000 % 60, ms % 1000)
    }
}

enum ExportFormat: String, CaseIterable { case txt, markdown = "md", srt }
