import AppKit
import AVFoundation
import CoreAudio
import Speech
import SwiftUI

enum AppFailure: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let value) = self { return value }; return nil }
}

// A recording owns one serial pipeline, even when its microphone engine has to restart.
final class AudioPipe: @unchecked Sendable {
    let file: AVAudioFile
    let converter: AVAudioConverter
    private var routeConverter: AVAudioConverter?
    let target: AVAudioFormat
    let continuation: AsyncStream<AnalyzerInput>.Continuation
    let onError: @Sendable (String) -> Void
    let enhancementEnabled: Bool
    let enhancedFile: AVAudioFile?
    let onLevel: @Sendable (AudioLevels) -> Void
    private let enhancer = AudioEnhancer()
    private var reportFrames = 0
    private var recordedFrames: AVAudioFramePosition = 0
    private var failed = false
    private var finished = false
    var recordedDuration: TimeInterval { Double(recordedFrames) / file.processingFormat.sampleRate }

    init(url: URL, input: AVAudioFormat, target: AVAudioFormat, continuation: AsyncStream<AnalyzerInput>.Continuation, enhancementEnabled: Bool = false, onLevel: @escaping @Sendable (AudioLevels) -> Void = { _ in }, onError: @escaping @Sendable (String) -> Void) throws {
        file = try AVAudioFile(forWriting: url, settings: input.settings)
        self.enhancementEnabled = enhancementEnabled
        self.onLevel = onLevel
        enhancedFile = enhancementEnabled ? try AVAudioFile(forWriting: url.deletingLastPathComponent().appending(path: "enhanced.caf"), settings: target.settings, commonFormat: target.commonFormat, interleaved: target.isInterleaved) : nil
        guard let converter = AVAudioConverter(from: file.processingFormat, to: target) else { throw AppFailure.message(localized("无法转换麦克风音频格式。")) }
        self.converter = converter
        self.target = target
        self.continuation = continuation
        self.onError = onError
    }
    func receive(_ input: AVAudioPCMBuffer) {
        guard !failed, !finished else { return }
        do {
            // Keep both files and the analyzer at their opening rates if the same
            // microphone negotiates a different format after a route change.
            if let routeConverter, routeConverter.inputFormat != input.format {
                try convert(nil, using: routeConverter, output: write)
                self.routeConverter = nil
            }
            if input.format == file.processingFormat {
                try write(input)
            } else {
                if routeConverter == nil {
                    routeConverter = AVAudioConverter(from: input.format, to: file.processingFormat)
                }
                guard let routeConverter else { throw AppFailure.message(localized("无法转换麦克风音频格式。")) }
                try convert(input, using: routeConverter, output: write)
            }
        } catch {
            failed = true
            onError(error.localizedDescription)
        }
    }

    private func write(_ input: AVAudioPCMBuffer) throws {
        try file.write(from: input)
        recordedFrames += AVAudioFramePosition(input.frameLength)
        try convert(input, using: converter, output: emit)
    }

    // A nil input drains the short tail buffered by the resampler.
    private func convert(_ input: AVAudioPCMBuffer?, using converter: AVAudioConverter,
                         output: (AVAudioPCMBuffer) throws -> Void) throws {
        let format = converter.outputFormat
        let capacity = input.map {
            AVAudioFrameCount(ceil(Double($0.frameLength) * format.sampleRate / $0.format.sampleRate)) + 256
        } ?? 4096
        var supplied = false
        repeat {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
                throw AppFailure.message(localized("音频缓冲区分配失败。"))
            }
            var error: NSError?
            let status = converter.convert(to: buffer, error: &error) { _, state in
                guard let input else { state.pointee = .endOfStream; return nil }
                if supplied { state.pointee = .noDataNow; return nil }
                supplied = true
                state.pointee = .haveData
                return input
            }
            if status == .error {
                let message = input == nil ? localized("音频收尾转换失败。") : localized("音频转换失败。")
                throw error ?? AppFailure.message(message) as NSError
            }
            guard buffer.frameLength > 0 else { return }
            try output(buffer)
            if status == .endOfStream { return }
        } while input == nil
    }

    private func emit(_ buffer: AVAudioPCMBuffer) throws {
        guard buffer.frameLength > 0 else { return }
        let levels = try enhancer.process(buffer, enabled: enhancementEnabled)
        try enhancedFile?.write(from: buffer)
        reportFrames += Int(buffer.frameLength)
        if reportFrames >= Int(target.sampleRate / 10) { onLevel(levels); reportFrames = 0 }
        continuation.yield(AnalyzerInput(buffer: buffer))
    }
    // Resampling buffers a short tail; feed end-of-stream before closing recognition.
    func finish() {
        guard !finished else { return }
        finished = true
        defer { file.close(); enhancedFile?.close() }
        guard !failed else { return }
        do {
            if let routeConverter { try convert(nil, using: routeConverter, output: write) }
            try convert(nil, using: converter, output: emit)
        } catch {
            failed = true
            onError(error.localizedDescription)
        }
    }
}

@MainActor
final class Recorder: ObservableObject {
    @Published var busy = false
    @Published var isRecording = false
    @Published var status = localized("准备就绪")
    @Published var elapsed: Double = 0
    @Published private(set) var remainingSeconds: Int?
    @Published private(set) var inputDevices: [AudioInputDevice] = []
    @Published private(set) var defaultInputName = localized("暂无可用设备")
    @Published private(set) var inputDeviceError: String?
    @Published private(set) var activeInputName: String?
    @Published var selectedInputUID = UserDefaults.standard.string(forKey: "recordingInputUID") ?? "" {
        didSet { UserDefaults.standard.set(selectedInputUID, forKey: "recordingInputUID") }
    }
    @Published var levels = AudioLevels()
    @Published var enhancementEnabled = UserDefaults.standard.object(forKey: "lightVoiceEnhancement") as? Bool ?? true {
        didSet { UserDefaults.standard.set(enhancementEnabled, forKey: "lightVoiceEnhancement") }
    }
    var activeID: UUID?
    private let library: Library
    private var microphone: MicrophoneCapture?
    private var analyzer: SpeechAnalyzer?
    private var resultTask: Task<Void, Never>?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var pipe: AudioPipe?
    private var pendingID: UUID?
    private var timer: Timer?
    private var sleepObserver: NotificationCenter.ObservationToken?
    private var recordingActivity: NSObjectProtocol?
    private var inputDeviceListener: AudioObjectPropertyListenerBlock?
    private let deviceSelectors: [AudioObjectPropertySelector] = [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice]

    var selectedInputUnavailable: Bool {
        !selectedInputUID.isEmpty && !inputDevices.contains { $0.id == selectedInputUID }
    }

    init(library: Library) {
        self.library = library
        let workspace = NSWorkspace.shared
        sleepObserver = workspace.notificationCenter.addObserver(of: workspace, for: .willSleep) { [weak self] _ in
            self?.stop(savedStatus: localized("休眠前已停止并保存"))
        }
        refreshInputDevices()
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in self?.refreshInputDevices() }
        }
        inputDeviceListener = listener
        for selector in deviceSelectors {
            var address = AudioInputDevice.propertyAddress(selector)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
        }
    }

    deinit {
        if let inputDeviceListener {
            for selector in deviceSelectors {
                var address = AudioInputDevice.propertyAddress(selector)
                AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, inputDeviceListener)
            }
        }
    }

    func refreshInputDevices() {
        do {
            inputDevices = try AudioInputDevice.available()
            let defaultID = AudioInputDevice.defaultDeviceID()
            defaultInputName = inputDevices.first { $0.deviceID == defaultID }?.name ?? localized("暂无可用设备")
            inputDeviceError = nil
            checkMicrophone(devices: inputDevices)
        } catch {
            inputDeviceError = error.localizedDescription
        }
    }

    private var recordingStatus: String {
        enhancementEnabled ? localized("正在录音 · 轻声增强识别中") : localized("正在录音 · 原音识别中")
    }

    private func checkMicrophone(devices: [AudioInputDevice]? = nil) {
        guard isRecording, let microphone else { return }
        switch microphone.check(devices: devices) {
        case .recording:
            if status != recordingStatus { status = recordingStatus }
        case .reconnecting:
            status = localized("正在恢复原麦克风…")
        case .disconnected:
            library.message = localized("录音设备已断开，已有录音已保存。请选择可用设备后重新开始录音。")
            stop(savedStatus: localized("设备断开，录音已保存"))
        case .failed:
            library.message = localized("音频设备配置发生变化，已有录音已保存。请检查录音设备后重新开始录音。")
            stop(savedStatus: localized("设备变化，录音已保存"))
        }
    }

    private func prepare(_ identifier: String, resources: LanguageResources) async throws -> (SpeechTranscriber, SpeechAnalyzer) {
        status = localized("正在准备语音模型…")
        let transcriber = try await resources.prepareSpeech(for: identifier)
        return (transcriber, SpeechAnalyzer(modules: [transcriber]))
    }

    private func listen(_ transcriber: SpeechTranscriber, id: UUID) {
        pendingID = nil
        resultTask = Task {
            do {
                for try await result in transcriber.results {
                    let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    let segmentID = pendingID ?? UUID()
                    let row = Segment(id: segmentID, start: max(0, result.range.start.seconds), end: max(0, result.range.end.seconds), original: text, isFinal: result.isFinal)
                    library.update(id) { recording in
                        if let index = recording.segments.firstIndex(where: { $0.id == segmentID }) { recording.segments[index] = row }
                        else { recording.segments.append(row) }
                    }
                    pendingID = result.isFinal ? nil : segmentID
                }
            } catch {
                library.message = localized("转写中断，原始录音已保留") + " · " + error.localizedDescription
                stop()
            }
        }
    }

    func start(autoStopAfterMinutes: Int?, resources: LanguageResources) async {
        guard !busy, resources.canStart else { return }
        let pair = resources.selection
        busy = true
        levels = AudioLevels()
        do {
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                throw AppFailure.message(localized("请在“系统设置 → 隐私与安全性 → 麦克风”中允许「言录」使用麦克风。"))
            }
            let (transcriber, analyzer) = try await prepare(pair.source, resources: resources)
            self.analyzer = analyzer
            refreshInputDevices()
            if let inputDeviceError { throw AppFailure.message(inputDeviceError) }
            let defaultID = AudioInputDevice.defaultDeviceID()
            let selectedDevice = inputDevices.first {
                selectedInputUID.isEmpty ? $0.deviceID == defaultID : $0.id == selectedInputUID
            }
            guard let selectedDevice else {
                throw AppFailure.message(localized("所选录音设备不可用，请连接设备，或在“录音设备”中选择其他麦克风。"))
            }
            let microphone = try MicrophoneCapture(device: selectedDevice)
            let input = microphone.format
            guard input.sampleRate > 0, input.channelCount > 0,
                  let target = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber], considering: input) else {
                throw AppFailure.message(localized("找不到可用的麦克风，请检查输入设备。"))
            }
            try await analyzer.prepareToAnalyze(in: target)
            let id = try library.create(languages: pair)
            activeID = id
            let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
            self.continuation = continuation
            let pipe = try AudioPipe(url: library.audio(id)!, input: input, target: target, continuation: continuation, enhancementEnabled: enhancementEnabled, onLevel: { [weak self] value in
                Task { @MainActor in if self?.activeID == id { self?.levels = value } }
            }) { [weak self] text in
                Task { @MainActor in
                    guard self?.activeID == id else { return }
                    self?.library.message = localized("录音保存或处理失败") + " · " + text
                    self?.stop()
                }
            }
            self.pipe = pipe
            self.microphone = microphone
            listen(transcriber, id: id)
            try await analyzer.start(inputSequence: stream)
            try microphone.start(pipe: pipe) { [weak self] in self?.checkMicrophone() }
            let startTime = ContinuousClock.now
            let limitSeconds = autoStopAfterMinutes.map { $0 * 60 }
            recordingActivity = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: localized("正在录音"))
            isRecording = true
            activeInputName = selectedDevice.name
            elapsed = 0
            remainingSeconds = limitSeconds
            status = recordingStatus
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.isRecording, self.activeID == id else { return }
                    let duration = startTime.duration(to: .now)
                    let parts = duration.components
                    self.elapsed = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
                    if let limitSeconds {
                        if duration >= .seconds(limitSeconds) {
                            self.stop(savedStatus: localized("已到时，录音已保存"))
                            return
                        } else {
                            self.remainingSeconds = limitSeconds - Int(parts.seconds)
                        }
                    }
                    self.checkMicrophone()
                }
            }
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
        } catch {
            library.message = error.localizedDescription
            await cleanup()
            busy = false
            status = localized("未开始录音")
        }
    }

    func stop(savedStatus: String = localized("已保存")) {
        guard isRecording else { return }
        // Commit the audio and duration before returning to the sleep notification.
        isRecording = false
        timer?.invalidate()
        timer = nil
        remainingSeconds = nil
        microphone?.stop()
        microphone = nil
        activeInputName = nil
        pipe?.finish()
        elapsed = pipe?.recordedDuration ?? elapsed
        pipe = nil
        continuation?.finish()
        continuation = nil
        if let id = activeID { library.update(id) { $0.duration = elapsed } }
        if let recordingActivity {
            ProcessInfo.processInfo.endActivity(recordingActivity)
            self.recordingActivity = nil
        }
        status = savedStatus + " · " + localized("正在完成最后一段转写…")
        Task { await finishTranscription(savedStatus: savedStatus) }
    }

    private func finishTranscription(savedStatus: String) async {
        do { try await analyzer?.finalizeAndFinishThroughEndOfInput() }
        catch { library.message = localized("收尾转写失败，录音已保存") + " · " + error.localizedDescription }
        await resultTask?.value
        resultTask = nil
        analyzer = nil
        activeID = nil
        busy = false
        status = savedStatus
    }

    private func cleanup() async {
        microphone?.stop()
        microphone = nil
        activeInputName = nil
        pipe?.finish()
        pipe = nil
        continuation?.finish()
        continuation = nil
        await analyzer?.cancelAndFinishNow()
        resultTask?.cancel()
        resultTask = nil
        analyzer = nil
        isRecording = false
        activeID = nil
    }

    func importAudio(_ url: URL, title: String? = nil, resources: LanguageResources) async {
        guard !busy, resources.canStart else { return }
        let pair = resources.selection
        busy = true
        levels = AudioLevels()
        do {
            let (transcriber, analyzer) = try await prepare(pair.source, resources: resources)
            self.analyzer = analyzer
            status = localized("正在转写导入的录音…")
            let id = try await library.importAudio(from: url, title: title, languages: pair)
            activeID = id
            let localURL = library.audio(id)!
            var recognitionURL = localURL
            if enhancementEnabled {
                status = localized("正在增强轻声，原录音保持不变…")
                let enhancedURL = library.directory(id).appending(path: "enhanced.caf")
                let onLevel: @Sendable (AudioLevels) -> Void = { [weak self] value in
                    Task { @MainActor in if self?.activeID == id { self?.levels = value } }
                }
                try await Task.detached(priority: .userInitiated) {
                    try AudioEnhancer.render(source: localURL, destination: enhancedURL, onLevel: onLevel)
                }.value
                recognitionURL = enhancedURL
            }
            status = enhancementEnabled ? localized("正在转写增强音频…") : localized("正在转写原音频…")
            listen(transcriber, id: id)
            try await analyzer.start(inputAudioFile: AVAudioFile(forReading: recognitionURL), finishAfterFile: true)
            await resultTask?.value
            status = localized("导入转写完成")
        } catch { library.message = localized("导入失败") + " · " + error.localizedDescription; status = localized("导入未完成") }
        await cleanup()
        busy = false
    }
}
