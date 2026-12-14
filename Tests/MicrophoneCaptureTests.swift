import AVFoundation
import CoreAudio
import Speech
import XCTest
@testable import KotobaLocal

@MainActor
private final class TestEngine: MicrophoneEngine {
    var deviceID: AudioDeviceID
    let format: AVAudioFormat
    var running = false
    var failsToStart = false
    var feed: (@Sendable (AVAudioPCMBuffer) -> Void)?
    var notify: (@MainActor @Sendable () -> Void)?

    init(_ deviceID: AudioDeviceID, rate: Double = 48000) {
        self.deviceID = deviceID
        format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
    }

    func start(receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
               changed: @escaping @MainActor @Sendable () -> Void) throws {
        if failsToStart { throw AppFailure.message("Route unavailable") }
        feed = receive
        notify = changed
        running = true
    }

    func stop() { running = false }

    // Keep the callback even after stop to simulate an in-flight buffer.
    func sendSilence() {
        let frames = AVAudioFrameCount(format.sampleRate / 10)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        buffer.floatChannelData![0].update(repeating: 0, count: Int(frames))
        feed?(buffer)
    }
}

@MainActor
private final class TestRoute {
    let mac = AudioInputDevice(id: "builtin", name: "Mac", deviceID: 1)
    let pods = AudioInputDevice(id: "bluetooth", name: "AirPods", deviceID: 2)
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let pipe: AudioPipe
    let stream: AsyncStream<AnalyzerInput>
    let continuation: AsyncStream<AnalyzerInput>.Continuation
    var inputs: [AudioInputDevice]
    var engines: [TestEngine] = []
    var requested: [String] = []
    var nextRate = 48000.0
    var failNextStart = false
    var notifications = 0
    let pinned: AudioInputDevice

    init(usePods: Bool = false) throws {
        pinned = usePods ? pods : mac
        inputs = [pinned]
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        pipe = try AudioPipe(url: folder.appending(path: "audio.caf"),
                             input: AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!,
                             target: AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!,
                             continuation: continuation, enhancementEnabled: true) { XCTFail($0) }
    }

    func start() throws -> MicrophoneCapture {
        let capture = try MicrophoneCapture(device: pinned, available: { self.inputs }) { device in
            self.requested.append(device.id)
            let engine = TestEngine(device.deviceID, rate: self.nextRate)
            engine.failsToStart = self.failNextStart
            self.failNextStart = false
            self.engines.append(engine)
            return engine
        }
        try capture.start(pipe: pipe, changed: { self.notifications += 1 }, now: 0)
        return capture
    }

    func finish(_ capture: MicrophoneCapture) {
        capture.stop()
        pipe.finish()
        continuation.finish()
    }

    deinit { try? FileManager.default.removeItem(at: folder) }
}

final class MicrophoneCaptureTests: XCTestCase {
    @MainActor func testHeadphonesAndDefaultInputChangesLeaveHealthyMicAlone() throws {
        let route = try TestRoute()
        let capture = try route.start()
        defer { route.finish(capture) }
        let engine = route.engines[0]
        for tick in 1...10 {
            route.inputs = tick.isMultiple(of: 2) ? [route.mac] : [route.pods, route.mac]
            engine.sendSilence()
            XCTAssertEqual(capture.check(devices: route.inputs, now: Double(tick)), .recording)
        }
        XCTAssertEqual(route.requested, ["builtin"])
        XCTAssertTrue(engine.running)
        XCTAssertEqual(route.pipe.recordedDuration, 1, accuracy: 0.0001)
    }

    @MainActor func testInterruptedMicKeepsFileAndSpeechStreamAcrossNewIDAndRate() async throws {
        let route = try TestRoute()
        let capture = try route.start()
        let old = route.engines[0]
        old.sendSilence()
        old.running = false
        old.notify?()
        XCTAssertEqual(route.notifications, 1)
        route.inputs = [route.pods, AudioInputDevice(id: route.mac.id, name: "Mac", deviceID: 3)]
        route.nextRate = 44100
        XCTAssertEqual(capture.check(now: 1), .reconnecting)
        let replacement = try XCTUnwrap(route.engines.last)
        XCTAssertEqual(replacement.deviceID, 3)
        old.sendSilence()
        old.notify?()
        XCTAssertEqual(route.notifications, 1)
        replacement.sendSilence()
        XCTAssertEqual(capture.check(now: 2), .recording)
        XCTAssertEqual(route.requested, ["builtin", "builtin"])
        route.finish(capture)
        replacement.sendSilence()
        var frames = 0
        for await input in route.stream { frames += Int(input.buffer.frameLength) }
        XCTAssertEqual(frames, 3200)
        XCTAssertEqual(try AVAudioFile(forReading: route.folder.appending(path: "audio.caf")).length, 9600)
        XCTAssertEqual(try AVAudioFile(forReading: route.folder.appending(path: "enhanced.caf")).length, 3200)
    }

    @MainActor func testWrongDeviceAndTemporaryFailureRetryOnlyTheOriginalUID() throws {
        let route = try TestRoute()
        let capture = try route.start()
        let first = route.engines[0]
        first.deviceID = route.pods.deviceID
        route.inputs = [route.pods, route.mac]
        route.failNextStart = true
        XCTAssertEqual(capture.check(now: 1), .reconnecting)
        XCTAssertFalse(first.running)
        XCTAssertEqual(capture.check(now: 1.1), .reconnecting)
        XCTAssertEqual(capture.check(now: 2), .reconnecting)
        route.engines.last?.sendSilence()
        XCTAssertEqual(capture.check(now: 3), .recording)
        XCTAssertEqual(route.requested, ["builtin", "builtin", "builtin"])
        route.finish(capture)
    }

    @MainActor func testTransientListChangeDoesNotDropWorkingTap() throws {
        let route = try TestRoute()
        let capture = try route.start()
        defer { route.finish(capture) }
        XCTAssertEqual(capture.check(devices: [route.pods], now: 0.3), .reconnecting)
        route.engines[0].sendSilence()
        XCTAssertEqual(capture.check(now: 1), .recording)
        XCTAssertEqual(route.engines.count, 1)
    }

    @MainActor func testRealDisconnectTimesOutWithoutFallingBackToMac() throws {
        let route = try TestRoute(usePods: true)
        let capture = try route.start()
        route.engines[0].sendSilence()
        route.engines[0].running = false
        route.inputs = [route.mac]
        XCTAssertEqual(capture.check(devices: route.inputs, now: 1), .reconnecting)
        XCTAssertEqual(capture.check(now: 5), .reconnecting)
        XCTAssertEqual(capture.check(now: 6), .disconnected)
        route.finish(capture)
        XCTAssertEqual(route.requested, ["bluetooth"])
        XCTAssertEqual(try AVAudioFile(forReading: route.folder.appending(path: "audio.caf")).length, 4800)
    }

    @MainActor func testStalledEngineCannotRetryForeverOrReviveAfterStop() throws {
        let route = try TestRoute()
        let capture = try route.start()
        for tick in 2...6 { XCTAssertEqual(capture.check(now: Double(tick)), .reconnecting) }
        XCTAssertEqual(capture.check(now: 7), .failed)
        let count = route.engines.count
        route.finish(capture)
        route.engines.last?.notify?()
        XCTAssertEqual(route.notifications, 0)
        XCTAssertEqual(capture.check(now: 9), .failed)
        XCTAssertEqual(route.engines.count, count)
    }
}
