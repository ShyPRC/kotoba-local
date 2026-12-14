import AVFoundation
import CoreAudio

// One engine can be replaced without closing the recording, speech stream or timer.
@MainActor
protocol MicrophoneEngine: AnyObject {
    var deviceID: AudioDeviceID { get }
    var format: AVAudioFormat { get }
    var running: Bool { get }
    func start(receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
               changed: @escaping @MainActor @Sendable () -> Void) throws
    func stop()
}

@MainActor
final class SystemMicrophoneEngine: MicrophoneEngine {
    private let engine = AVAudioEngine()
    private var observer: NSObjectProtocol?
    private var tapped = false

    var deviceID: AudioDeviceID { engine.inputNode.auAudioUnit.deviceID }
    var format: AVAudioFormat { engine.inputNode.outputFormat(forBus: 0) }
    var running: Bool { engine.isRunning }

    init(device: AudioInputDevice) throws {
        do { try engine.inputNode.auAudioUnit.setDeviceID(device.deviceID) }
        catch { throw AppFailure.message(localized("无法使用“%@”录音：%@", device.name, error.localizedDescription)) }
    }

    func start(receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
               changed: @escaping @MainActor @Sendable () -> Void) throws {
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                           object: engine, queue: nil) { _ in
            // AVAudioEngine must not be torn down inside its own notification.
            Task { @MainActor in changed() }
        }
        engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: nil) { buffer, _ in receive(buffer) }
        tapped = true
        engine.prepare()
        try engine.start()
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer); self.observer = nil }
        engine.stop()
        if tapped { engine.inputNode.removeTap(onBus: 0); tapped = false }
    }
}

// Drain an in-flight callback before switching engines. Late callbacks from an
// old tap must never write to the same converter or CAF as its replacement.
private final class MicrophoneTap: @unchecked Sendable {
    private let lock = NSLock()
    private var active = false
    private var received = false
    private let pipe: AudioPipe

    init(pipe: AudioPipe) { self.pipe = pipe }

    func receive(_ buffer: AVAudioPCMBuffer) {
        lock.withLock {
            guard active, buffer.frameLength > 0 else { return }
            pipe.receive(buffer)
            received = true
        }
    }

    func takeActivity() -> Bool {
        lock.withLock {
            defer { received = false }
            return received
        }
    }

    func activate() { lock.withLock { active = true } }
    func invalidate() { lock.withLock { active = false } }
}

@MainActor
final class MicrophoneCapture {
    enum State { case recording, reconnecting, disconnected, failed }

    let format: AVAudioFormat
    private let uid: String
    private var boundID: AudioDeviceID
    private var engine: MicrophoneEngine?
    private var tap: MicrophoneTap?
    private var pipe: AudioPipe?
    private var changed: (@MainActor () -> Void)?
    private let makeEngine: @MainActor (AudioInputDevice) throws -> MicrophoneEngine
    private let available: () throws -> [AudioInputDevice]
    private var lastActivity: TimeInterval = 0
    private var recoveringSince: TimeInterval?
    private var lastAttempt = -TimeInterval.infinity

    init(device: AudioInputDevice,
         available: @escaping () throws -> [AudioInputDevice] = AudioInputDevice.available,
         makeEngine: @escaping @MainActor (AudioInputDevice) throws -> MicrophoneEngine = { try SystemMicrophoneEngine(device: $0) }) throws {
        uid = device.id
        boundID = device.deviceID
        self.available = available
        self.makeEngine = makeEngine
        let input = try makeEngine(device)
        format = input.format
        engine = input
    }

    func start(pipe: AudioPipe, changed: @escaping @MainActor () -> Void,
               now: TimeInterval = ProcessInfo.processInfo.systemUptime) throws {
        guard let engine, try available().contains(where: { $0.id == uid && $0.deviceID == boundID }) else {
            throw AppFailure.message(localized("录音设备在准备期间发生变化，请检查设备后重新开始录音。"))
        }
        self.pipe = pipe
        self.changed = changed
        try attach(engine, pipe: pipe, now: now)
    }

    private func attach(_ input: MicrophoneEngine, pipe: AudioPipe, now: TimeInterval) throws {
        guard input.deviceID == boundID, input.format.sampleRate > 0, input.format.channelCount > 0 else {
            throw AppFailure.message(localized("录音设备在准备期间发生变化，请检查设备后重新开始录音。"))
        }
        let tap = MicrophoneTap(pipe: pipe)
        self.tap = tap
        engine = input
        lastActivity = now
        do {
            try input.start(receive: { tap.receive($0) }, changed: { [weak self, weak tap] in
                guard let self, let tap, self.tap === tap else { return }
                self.changed?()
            })
            guard input.running, input.deviceID == boundID else {
                throw AppFailure.message(localized("录音设备在准备期间发生变化，请检查设备后重新开始录音。"))
            }
            // A failed bind must never leak samples from a fallback device.
            tap.activate()
        } catch {
            detach()
            throw error
        }
    }

    // Called on device/configuration events and by the existing one-second timer.
    // A silent buffer is still a working microphone. Only missing buffers count.
    func check(devices: [AudioInputDevice]? = nil,
               now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> State {
        guard let pipe else { return .failed }
        let received = tap?.takeActivity() == true
        if received { lastActivity = now }
        let running = engine?.running == true && engine?.deviceID == boundID && now - lastActivity < 2
        if running, devices == nil, recoveringSince == nil { return .recording }

        let inputs = devices ?? (try? available())
        let selected = inputs?.first { $0.id == uid }
        if running, selected?.deviceID == boundID, received || recoveringSince == nil {
            recoveringSince = nil
            return .recording
        }

        if recoveringSince == nil { recoveringSince = now }
        if let since = recoveringSince, now - since >= 5 {
            return inputs != nil && selected == nil ? .disconnected : .failed
        }

        // A device list can be incomplete during Bluetooth negotiation. Leave a
        // healthy tap alone unless its ID now belongs to a different device.
        if running, selected == nil, inputs?.contains(where: { $0.deviceID == boundID }) != true {
            return .reconnecting
        }
        if running, selected?.deviceID == boundID { return .reconnecting }

        detach()
        guard let selected, now - lastAttempt >= 0.25 else { return .reconnecting }
        lastAttempt = now
        boundID = selected.deviceID
        do {
            try attach(makeEngine(selected), pipe: pipe, now: now)
        } catch {
            // Core Audio may still be changing routes. Retry on the next tick.
        }
        return .reconnecting
    }

    private func detach() {
        tap?.invalidate()
        tap = nil
        engine?.stop()
        engine = nil
    }

    func stop() {
        detach()
        changed = nil
        pipe = nil
    }
}
