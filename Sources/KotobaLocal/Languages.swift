import Foundation
import Speech
import SwiftUI
import Translation

func localized(_ key: String, _ arguments: CVarArg...) -> String {
    let format = Bundle.main.localizedString(forKey: key, value: key, table: nil)
    return arguments.isEmpty ? format : String(format: format, locale: Locale.current, arguments: arguments)
}

struct RecordingLanguages: Codable, Hashable {
    var source: String
    var target: String?

    static let legacy = RecordingLanguages(source: "ja-JP", target: "zh-Hans")

    static func name(_ identifier: String) -> String {
        Locale.current.localizedString(forIdentifier: identifier) ?? identifier
    }

    var label: String {
        let original = Self.name(source)
        return target.map { original + " → " + Self.name($0) } ?? original
    }

    var sourceLanguage: Locale.Language { Locale.Language(identifier: source) }
    var targetLanguage: Locale.Language? { target.map { Locale.Language(identifier: $0) } }

    static var availability: LanguageAvailability {
        if #available(macOS 26.4, *) { return LanguageAvailability(preferredStrategy: .lowLatency) }
        return LanguageAvailability()
    }

    func translationConfiguration() -> TranslationSession.Configuration {
        if #available(macOS 26.4, *) {
            return .init(source: sourceLanguage, target: targetLanguage, preferredStrategy: .lowLatency)
        }
        return .init(source: sourceLanguage, target: targetLanguage)
    }

    func installedSession() -> TranslationSession {
        if #available(macOS 26.4, *) {
            return TranslationSession(installedSource: sourceLanguage, target: targetLanguage, preferredStrategy: .lowLatency)
        }
        return TranslationSession(installedSource: sourceLanguage, target: targetLanguage)
    }
}

@MainActor
final class LanguageResources: ObservableObject {
    @Published var source = UserDefaults.standard.string(forKey: "speechLocale") ?? "ja-JP" {
        didSet { UserDefaults.standard.set(source, forKey: "speechLocale") }
    }
    @Published var target = UserDefaults.standard.string(forKey: "translationLocale") ?? "zh-Hans" {
        didSet { UserDefaults.standard.set(target, forKey: "translationLocale") }
    }
    @Published var translates = UserDefaults.standard.object(forKey: "translationEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(translates, forKey: "translationEnabled") }
    }
    @Published private(set) var sources: [String] = []
    @Published private(set) var targets: [String] = []
    @Published private(set) var speechStatus: AssetInventory.Status?
    @Published private(set) var translationStatus: LanguageAvailability.Status?
    @Published private(set) var checked: RecordingLanguages?
    @Published private(set) var progress: Progress?
    @Published private(set) var installingSpeech = false
    @Published private(set) var translationRequest: TranslationSession.Configuration?
    @Published var error: String?
    @Published var retry = 0

    var selection: RecordingLanguages {
        RecordingLanguages(source: source, target: translates ? target : nil)
    }
    var installing: Bool { installingSpeech || translationRequest != nil }
    var canStart: Bool {
        checked == selection && !installing && (speechStatus == .installed || speechStatus == .supported) &&
            (!translates || translationStatus == .installed)
    }

    func load() async {
        let speechLocales = await SpeechTranscriber.supportedLocales
        let languages = await RecordingLanguages.availability.supportedLanguages
        func sorted(_ values: [String]) -> [String] {
            Set(values).sorted {
                RecordingLanguages.name($0).localizedStandardCompare(RecordingLanguages.name($1)) == .orderedAscending
            }
        }
        sources = sorted(speechLocales.map { $0.identifier(.bcp47) })
        targets = sorted(languages.map { language in
            if language.languageCode?.identifier == "zh" {
                return language.script?.identifier == "Hant" ? "zh-Hant" : "zh-Hans"
            }
            return language.minimalIdentifier
        })
    }

    func check() async {
        let pair = selection
        if checked != pair { checked = nil }
        error = nil
        let transcriber = await Self.transcriber(for: pair.source)
        let speech: AssetInventory.Status
        if let transcriber {
            speech = await AssetInventory.status(forModules: [transcriber])
        } else {
            speech = .unsupported
        }
        var translation: LanguageAvailability.Status?
        if let target = pair.targetLanguage {
            translation = await RecordingLanguages.availability.status(from: pair.sourceLanguage, to: target)
        }
        guard !Task.isCancelled, selection == pair else { return }
        speechStatus = speech
        translationStatus = translation
        checked = pair
    }

    private static func transcriber(for identifier: String) async -> SpeechTranscriber? {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: identifier)) else { return nil }
        return SpeechTranscriber(locale: locale, preset: .timeIndexedProgressiveTranscription)
    }

    func prepareSpeech(for identifier: String) async throws -> SpeechTranscriber {
        guard let transcriber = await Self.transcriber(for: identifier) else {
            throw AppFailure.message(localized("此设备不支持所选转录语言。"))
        }
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            progress = request.progress
            defer { progress = nil }
            try await request.downloadAndInstall()
        }
        speechStatus = await AssetInventory.status(forModules: [transcriber])
        guard speechStatus == .installed else { throw AppFailure.message(localized("语音模型尚未就绪，请重试。")) }
        return transcriber
    }

    func downloadSpeech() async {
        guard !installing else { return }
        installingSpeech = true
        defer { installingSpeech = false }
        do {
            _ = try await prepareSpeech(for: source)
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    func requestTranslation() {
        guard !installing, translates, checked == selection, translationStatus == .supported else { return }
        error = nil
        translationRequest = selection.translationConfiguration()
    }

    func downloadTranslation(using session: TranslationSession) async {
        guard translationRequest != nil else { return }
        defer { translationRequest = nil }
        do {
            try await session.prepareTranslation()
            await check()
            retry += 1
        } catch { self.error = error.localizedDescription }
    }
}
