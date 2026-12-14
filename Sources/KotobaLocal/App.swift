import AVFoundation
import SwiftUI
import AppKit
import Translation
import UniformTypeIdentifiers

@main
struct KotobaApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var library: Library
    @StateObject private var recorder: Recorder

    init() {
        let library = Library()
        _library = StateObject(wrappedValue: library)
        _recorder = StateObject(wrappedValue: Recorder(library: library))
    }
    var body: some Scene {
        WindowGroup(localized("言录 · Kotoba")) {
            ContentView(library: library, recorder: recorder)
                .onAppear { delegate.recorder = recorder }
        }
        .defaultSize(width: 1120, height: 760)
        .commands { CommandGroup(replacing: .newItem) {} }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var recorder: Recorder?
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if recorder?.busy == true {
            let alert = NSAlert()
            alert.messageText = localized("请先停止录音或等待转写完成")
            alert.informativeText = localized("完成保存后即可退出言录。")
            alert.runModal()
            return .terminateCancel
        }
        return .terminateNow
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

struct ContentView: View {
    @ObservedObject var library: Library
    @ObservedObject var recorder: Recorder
    @AppStorage("autoStopEnabled") private var autoStopEnabled = true
    @AppStorage("autoStopMinutes") private var autoStopMinutes = "100"
    @State private var search = ""
    @StateObject private var resources = LanguageResources()
    @State private var translationError: String?
    @Environment(\.scenePhase) private var scenePhase
    @State private var player: AVAudioPlayer?
    @State private var follow = true
    @Environment(\.colorScheme) private var colorScheme
    private var accent: Color {
        colorScheme == .dark ? Color(red: 0.48, green: 0.77, blue: 0.67) : Color(red: 0.17, green: 0.39, blue: 0.35)
    }
    private var canBegin: Bool { !recorder.busy && resources.canStart }

    private var validatedAutoStopMinutes: Int? {
        guard let minutes = Int(autoStopMinutes.trimmingCharacters(in: .whitespacesAndNewlines)),
              (1...1440).contains(minutes) else { return nil }
        return minutes
    }

    var body: some View {
        NavigationSplitView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 10) {
                    Image(systemName: "waveform.circle.fill").font(.system(size: 34)).foregroundStyle(accent)
                    VStack(alignment: .leading) { Text(localized("言录")).font(.title2.bold()); Text("KOTOBA · LOCAL").font(.system(size: 9, weight: .semibold, design: .monospaced)).tracking(2).foregroundStyle(.secondary) }
                }.padding(.top, 15)
                TextField(localized("搜索录音与文字"), text: $search).textFieldStyle(.roundedBorder)
                HStack { Text(localized("录音资料库")).font(.caption.bold()).foregroundStyle(.secondary); Spacer(); Text("\(library.recordings.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                List(selection: $library.selection) {
                    ForEach(library.recordings.filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) || $0.segments.contains { $0.original.localizedCaseInsensitiveContains(search) || $0.translation.localizedCaseInsensitiveContains(search) } }) { row in
                        VStack(alignment: .leading, spacing: 7) {
                            Text(row.title).font(.system(size: 13, weight: .medium)).lineLimit(2)
                            Text("\(row.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(Recording.clock(row.duration))").font(.system(size: 10)).foregroundStyle(.secondary)
                        }.padding(.vertical, 7).tag(row.id)
                    }
                }.listStyle(.sidebar)
                Button { importAudio() } label: { Label(localized("导入已有录音"), systemImage: "square.and.arrow.down").frame(maxWidth: .infinity) }.disabled(!canBegin)
                Label(localized("录音与文字保存在这台 Mac"), systemImage: "lock.shield").font(.caption2).foregroundStyle(.secondary)
            }.padding(18).background(Color(nsColor: .controlBackgroundColor))
            .navigationSplitViewColumnWidth(min: 235, ideal: 270, max: 340)
        } detail: {
            VStack(spacing: 0) {
                header
                Divider()
                if let row = library.selected { transcript(row) }
                else { emptyState }
                Divider()
                languageControls
                controls
            }.background(Color(nsColor: .textBackgroundColor))
        }
        .tint(accent)
        .windowDismissBehavior(recorder.busy ? .disabled : .automatic)
        .frame(minWidth: 900, minHeight: 620)
        .task { await resources.load() }
        .task(id: resources.selection) { await resources.check() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active && !resources.installing && !recorder.busy {
                Task { await resources.check() }
            }
        }
        .translationTask(resources.translationRequest) { session in
            await resources.downloadTranslation(using: session)
        }
        .task(id: resources.retry) { await translateContinuously() }
        .onChange(of: resources.translates) { _, _ in resources.retry += 1 }
        .alert(localized("言录提示"), isPresented: Binding(get: { library.message != nil }, set: { if !$0 { library.message = nil } })) {
            Button(localized("知道了")) { library.message = nil }
        } message: { Text(library.message ?? "") }
        .onChange(of: library.selection) { _, _ in player?.stop(); player = nil }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(library.selected?.languagePair.label ?? localized("本地转录"), systemImage: "character.bubble").lineLimit(1).font(.caption.weight(.medium)).foregroundStyle(accent)
                Spacer()
                Button {
                    guard let row = library.selected, let url = library.audio(row.id) else { return }
                    player?.stop(); player = nil
                    let title = row.title + (recorder.enhancementEnabled ? localized(" · 增强") : localized(" · 原音"))
                    Task { await recorder.importAudio(url, title: title, resources: resources) }
                } label: { Label(localized("重新转写"), systemImage: "arrow.clockwise") }
                .disabled(!canBegin || library.selected == nil)
                .help(localized("用当前轻声增强设置重新转写原始音频，另存为一条新记录。"))
                Menu { ForEach(ExportFormat.allCases, id: \.self) { format in Button(localized("导出 %@ 全文", format.rawValue.uppercased())) { library.export(format) } } }
                label: { Label(localized("导出全文"), systemImage: "square.and.arrow.up") }
                .disabled(library.selected == nil)
            }
            if let row = library.selected {
                TextField(localized("录音标题"), text: Binding(get: { library.selected?.title ?? "" }, set: { title in library.update(row.id) { $0.title = title } }))
                    .textFieldStyle(.plain).font(.system(size: 26, weight: .semibold))
                HStack(spacing: 14) {
                    Text(row.createdAt.formatted(date: .long, time: .shortened))
                    Text(localized("%lld 段", row.segments.count))
                    if row.languagePair.target != nil {
                        Text(localized("已翻译 %lld 段", row.segments.filter { !$0.translation.isEmpty }.count))
                    }
                    Spacer()
                    Toggle(localized("跟随最新"), isOn: $follow).toggleStyle(.checkbox)
                }.font(.caption).foregroundStyle(.secondary)
            }
        }.padding(.horizontal, 24).padding(.vertical, 18)
    }

    private func transcript(_ row: Recording) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    if row.segments.isEmpty {
                        VStack(spacing: 12) {
                            Image(systemName: recorder.busy ? "waveform" : "text.bubble").font(.largeTitle).foregroundStyle(accent)
                            Text(recorder.busy && recorder.activeID == row.id ? localized("正在聆听…") : localized("这段录音还没有转写内容")).font(.headline)
                            Text(localized("转录内容会随讲话更新。")).font(.caption).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity).padding(.vertical, 90)
                    }
                    ForEach(row.segments) { segment in
                        HStack(alignment: .top, spacing: 18) {
                            Text(Recording.clock(segment.start)).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).frame(width: 68).padding(.top, 5)
                            VStack(alignment: .leading, spacing: 10) {
                                HStack { Text(RecordingLanguages.name(row.languagePair.source)).font(.caption2.bold()).foregroundStyle(.secondary); if !segment.isFinal { Text(localized("识别中")).font(.caption2).foregroundStyle(accent) } }
                                Text(segment.original).font(.system(size: 17)).lineSpacing(6).textSelection(.enabled)
                                if row.languagePair.target != nil {
                                    Text(segment.translation.isEmpty ? localized("等待翻译…") : segment.translation)
                                        .font(.system(size: 16)).lineSpacing(6).foregroundStyle(segment.translation.isEmpty ? Color.secondary : accent).textSelection(.enabled)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.padding(20).background(accent.opacity(segment.isFinal ? 0.035 : 0.075), in: RoundedRectangle(cornerRadius: 14))
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }.padding(28)
            }.onChange(of: row.segments) { _, _ in if follow { withAnimation { proxy.scrollTo("bottom", anchor: .bottom) } } }
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 26) {
            Image(systemName: "waveform.and.mic").font(.system(size: 52)).foregroundStyle(accent)
            Text(localized("从录音到文字。")).font(.system(size: 36, weight: .medium)).lineSpacing(8)
            Text(localized("实时转录 · 可选翻译 · 全文导出")).font(.title3).foregroundStyle(.secondary)
            Text(localized("选择说话的语言，再开始录音或导入音频。首次使用可能需要联网下载语言资源。")).font(.body).foregroundStyle(.secondary).lineSpacing(7).frame(maxWidth: 470, alignment: .leading)
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading).padding(55)
    }

    private var languageControls: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 12) {
                Picker(localized("转录语言"), selection: $resources.source) {
                    languageOptions(resources.sources, selected: resources.source)
                }
                .frame(maxWidth: 300)
                Toggle(localized("翻译"), isOn: $resources.translates).toggleStyle(.switch).controlSize(.small)
                if resources.translates {
                    Picker(localized("译为"), selection: $resources.target) {
                        languageOptions(resources.targets, selected: resources.target)
                    }.frame(maxWidth: 260)
                } else {
                    Label(localized("仅转录"), systemImage: "text.alignleft").foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }.disabled(recorder.busy || resources.installing)
            HStack(spacing: 12) {
                if let progress = resources.progress {
                    Text(localized("正在准备语音模型…"))
                    TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                        if progress.isIndeterminate {
                            ProgressView().controlSize(.small)
                        } else {
                            ProgressView(value: progress.fractionCompleted).frame(width: 140)
                            Text(progress.fractionCompleted.formatted(.percent)).monospacedDigit()
                        }
                    }
                } else if resources.checked != resources.selection {
                    ProgressView().controlSize(.small)
                    Text(localized("正在检查语言资源…"))
                } else {
                    speechState
                    if resources.translates { translationState }
                }
                Spacer(minLength: 0)
                Button { Task { await resources.load(); await resources.check(); resources.retry += 1 } } label: {
                    Image(systemName: "arrow.clockwise")
                }.buttonStyle(.borderless).help(localized("刷新语言资源")).disabled(resources.installing || recorder.busy)
            }.font(.caption).foregroundStyle(.secondary)
            if let error = resources.error ?? translationError {
                HStack {
                    Text(error).foregroundStyle(.orange).lineLimit(2).help(error)
                    Button(localized("重试")) { Task { await resources.check(); resources.retry += 1 } }
                }.font(.caption)
            }
        }.padding(.horizontal, 24).padding(.vertical, 14)
    }

    @ViewBuilder private func languageOptions(_ choices: [String], selected: String) -> some View {
        if !choices.contains(selected) {
            Text(RecordingLanguages.name(selected)).tag(selected)
        }
        ForEach(choices, id: \.self) { identifier in
            Text(RecordingLanguages.name(identifier)).tag(identifier)
        }
    }

    @ViewBuilder private var speechState: some View {
        switch resources.speechStatus {
        case .installed:
            Label(localized("语音模型已就绪"), systemImage: "checkmark.circle").foregroundStyle(accent)
        case .downloading:
            ProgressView().controlSize(.small)
            Text(localized("正在准备语音模型…"))
                .task {
                    while resources.speechStatus == .downloading && !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(2))
                        guard !Task.isCancelled else { return }
                        await resources.check()
                    }
                }
        case .supported:
            Button(localized("下载语音模型")) { Task { await resources.downloadSpeech() } }
                .disabled(resources.installing || recorder.busy)
        default:
            Text(localized("此设备不支持所选转录语言。")).foregroundStyle(.orange)
        }
    }

    @ViewBuilder private var translationState: some View {
        if resources.translationRequest != nil {
            ProgressView().controlSize(.small)
            Text(localized("正在准备翻译资源…"))
        } else {
            switch resources.translationStatus {
            case .installed:
                Label(localized("翻译已就绪"), systemImage: "checkmark.circle").foregroundStyle(accent)
            case .supported:
                Button(localized("下载翻译资源")) { resources.requestTranslation() }.disabled(recorder.busy || resources.installing)
            default:
                Text(localized("不支持此语言组合，请更换目标语言或关闭翻译。")).foregroundStyle(.orange)
            }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 16) {
                Button {
                    player?.stop(); player = nil
                    if recorder.isRecording {
                        recorder.stop()
                    } else {
                        let limit = autoStopEnabled ? validatedAutoStopMinutes : nil
                        Task { await recorder.start(autoStopAfterMinutes: limit, resources: resources) }
                    }
                } label: { Label(recorder.isRecording ? localized("停止并保存") : localized("开始录音"), systemImage: recorder.isRecording ? "stop.fill" : "mic.fill").padding(.horizontal, 16).padding(.vertical, 8) }
                .buttonStyle(.borderedProminent)
                .disabled(!recorder.isRecording && (!canBegin || (autoStopEnabled && validatedAutoStopMinutes == nil)))
                VStack(alignment: .leading, spacing: 4) {
                    Text(recorder.status).font(.system(size: 12, weight: .medium))
                    if recorder.busy {
                        HStack(spacing: 12) {
                            Text(Recording.clock(recorder.elapsed))
                            if let remaining = recorder.remainingSeconds {
                                Text(localized("剩余 %@", Recording.clock(Double(remaining))))
                            }
                        }.font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Menu {
                    Button(localized("回听原始录音")) { playAudio(enhanced: false) }
                    Button(localized("回听增强录音")) { playAudio(enhanced: true) }.disabled(!hasEnhancedAudio)
                    Button(localized("停止回听")) { player?.stop(); player = nil }
                } label: { Label(localized("回听对比"), systemImage: "play.circle") }.disabled(recorder.busy || library.selected == nil)
                Button { if let id = library.selection { NSWorkspace.shared.open(library.directory(id)) } } label: { Image(systemName: "folder") }.help(localized("打开本地录音文件夹")).disabled(library.selected == nil)
            }
            HStack(spacing: 8) {
                Picker(localized("录音设备"), selection: $recorder.selectedInputUID) {
                    Text(localized("跟随系统默认（%@）", recorder.defaultInputName)).tag("")
                    ForEach(recorder.inputDevices) { device in
                        Text(device.name).tag(device.id)
                    }
                    if recorder.selectedInputUnavailable {
                        Text(localized("上次选择的设备（未连接）")).tag(recorder.selectedInputUID)
                    }
                }.frame(maxWidth: 360).disabled(recorder.busy)
                Button { recorder.refreshInputDevices() } label: { Image(systemName: "arrow.clockwise") }
                    .help(localized("刷新录音设备")).disabled(recorder.busy)
                if let name = recorder.activeInputName {
                    Text(localized("正在使用 %@", name)).foregroundStyle(.secondary).lineLimit(1)
                } else if let error = recorder.inputDeviceError {
                    Text(error).foregroundStyle(.orange).lineLimit(2)
                } else if recorder.selectedInputUnavailable {
                    Text(localized("设备未连接，请重新选择")).foregroundStyle(.orange)
                }
            }.font(.caption)
            HStack(spacing: 8) {
                Toggle(localized("定时停止录音"), isOn: $autoStopEnabled).toggleStyle(.checkbox)
                if autoStopEnabled {
                    TextField(localized("录音时限（分钟）"), text: $autoStopMinutes, prompt: Text("100"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 62)
                    Text(localized("分钟")).foregroundStyle(.secondary)
                    if validatedAutoStopMinutes == nil {
                        Text(localized("请输入 1–1440 之间的整数")).foregroundStyle(.orange)
                    }
                }
            }.font(.caption).disabled(recorder.busy)
            HStack(spacing: 14) {
                Toggle(localized("轻声增强（实验）"), isOn: $recorder.enhancementEnabled).toggleStyle(.checkbox).disabled(recorder.busy)
                    .help(localized("自动提升轻声，最多 +24 dB，并限制突发大声。不会去除混响，也会放大底噪。录音或导入开始前选择。"))
                levelMeter(localized("原音"), value: recorder.levels.inputDB)
                levelMeter(localized("识别输入"), value: recorder.levels.outputDB)
                Text(String(format: "%+.1f dB", recorder.levels.gainDB)).monospacedDigit().frame(width: 65)
                if recorder.levels.limiting { Text(localized("限幅保护")).foregroundStyle(.orange) }
            }.font(.caption2)
        }.padding(.horizontal, 24).padding(.bottom, 20)
    }

    @MainActor private func translateContinuously() async {
        translationError = nil
        guard resources.translates else { return }
        var skipped: Set<RecordingLanguages> = []
        var currentPair: RecordingLanguages?
        var session: TranslationSession?
        while !Task.isCancelled && resources.translates {
            guard let (recordingID, segment, pair) = library.nextTranslation(excluding: skipped) else {
                try? await Task.sleep(for: .milliseconds(450))
                continue
            }
            do {
                if currentPair != pair {
                    let availability = await RecordingLanguages.availability.status(from: pair.sourceLanguage, to: pair.targetLanguage)
                    try Task.checkCancellation()
                    guard availability == .installed else {
                        throw AppFailure.message(localized("请先下载对应的翻译资源。"))
                    }
                    session = pair.installedSession()
                    currentPair = pair
                }
                guard let session else { continue }
                let response = try await session.translate(segment.original)
                try Task.checkCancellation()
                guard !response.targetText.isEmpty else { throw AppFailure.message(localized("翻译结果为空。")) }
                library.update(recordingID) { row in
                    guard row.languagePair == pair,
                          let index = row.segments.firstIndex(where: { $0.id == segment.id && $0.original == segment.original }) else { return }
                    row.segments[index].translation = response.targetText
                }
            } catch {
                guard !Task.isCancelled else { return }
                skipped.insert(pair)
                translationError = pair.label + " · " + error.localizedDescription
            }
        }
    }

    private func importAudio() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await recorder.importAudio(url, resources: resources) }
    }
    private var hasEnhancedAudio: Bool {
        guard let id = library.selection else { return false }
        return FileManager.default.fileExists(atPath: library.directory(id).appending(path: "enhanced.caf").path)
    }
    private func levelMeter(_ title: String, value: Double) -> some View {
        HStack(spacing: 5) {
            Text(title)
            ProgressView(value: min(1, max(0, (value + 60) / 60))).frame(width: 55)
            Text(value <= -100 ? localized("静音") : String(format: "%.0f dBFS", value)).monospacedDigit().frame(width: 60)
        }.accessibilityElement(children: .combine)
    }
    private func playAudio(enhanced: Bool) {
        player?.stop(); player = nil
        guard let id = library.selection, let originalURL = library.audio(id) else { return }
        let url = enhanced ? library.directory(id).appending(path: "enhanced.caf") : originalURL
        do { player = try AVAudioPlayer(contentsOf: url); player?.play() }
        catch { library.message = localized("无法播放录音") + " · " + error.localizedDescription }
    }
}
