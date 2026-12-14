import XCTest
import AVFoundation
import Speech
@testable import KotobaLocal

final class AudioEnhancerTests: XCTestCase {
    private func buffer(amplitude: Float, frames: Int = 1600, channels: AVAudioChannelCount = 1) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: channels))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        for channel in 0..<Int(channels) {
            for frame in 0..<frames { buffer.floatChannelData![channel][frame] = amplitude * Float(sin(Double(frame) * 0.1)) }
        }
        return buffer
    }

    func testQuietSpeechIsRaisedWithBoundedGainAndUnchangedFrameCount() throws {
        let enhancer = AudioEnhancer()
        var levels = AudioLevels()
        for _ in 0..<20 {
            let audio = try buffer(amplitude: 0.003)
            levels = try enhancer.process(audio, enabled: true)
            XCTAssertEqual(audio.frameLength, 1600)
        }
        XCTAssertGreaterThan(levels.outputDB - levels.inputDB, 20)
        XCTAssertLessThanOrEqual(levels.gainDB, 24.001)
    }

    func testSilenceStaysSilentAndDisabledModeIsBitExact() throws {
        let enhancer = AudioEnhancer()
        for _ in 0..<20 { _ = try enhancer.process(buffer(amplitude: 0), enabled: true) }
        let silence = try buffer(amplitude: 0)
        let levels = try enhancer.process(silence, enabled: true)
        XCTAssertEqual(levels.gainDB, 0, accuracy: 0.001)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: silence.floatChannelData![0], count: 1600)), Array(repeating: Float(0), count: 1600))
        let audio = try buffer(amplitude: 0.1)
        let before = Array(UnsafeBufferPointer(start: audio.floatChannelData![0], count: 1600))
        _ = try enhancer.process(audio, enabled: false)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: audio.floatChannelData![0], count: 1600)), before)
    }

    func testSuddenLoudStereoSoundIsLimitedWithoutChangingChannelBalance() throws {
        let enhancer = AudioEnhancer()
        for _ in 0..<30 { _ = try enhancer.process(buffer(amplitude: 0.002), enabled: true) }
        let audio = try buffer(amplitude: 0.9, channels: 2)
        for frame in 0..<1600 { audio.floatChannelData![1][frame] *= 0.5 }
        let levels = try enhancer.process(audio, enabled: true)
        XCTAssertTrue(levels.limiting)
        for frame in 0..<1600 {
            XCTAssertLessThanOrEqual(abs(audio.floatChannelData![0][frame]), 0.950001)
            XCTAssertEqual(audio.floatChannelData![1][frame], audio.floatChannelData![0][frame] * 0.5, accuracy: 0.000001)
        }
    }

    func testLivePipelineKeepsOriginalSamplesAndSavesEnhancedCopy() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "audio.caf")
        let audio = try buffer(amplitude: 0.003, frames: 16000)
        let original = Array(UnsafeBufferPointer(start: audio.floatChannelData![0], count: 16000))
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        var pipe: AudioPipe? = try AudioPipe(url: url, input: audio.format, target: audio.format, continuation: continuation, enhancementEnabled: true) { message in XCTFail(message) }
        pipe?.receive(audio)
        pipe?.finish()
        pipe = nil
        continuation.finish()
        var frames = 0
        for await input in stream { frames += Int(input.buffer.frameLength) }
        XCTAssertEqual(frames, 16000)
        let originalFile = try AVAudioFile(forReading: url)
        let saved = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: originalFile.processingFormat, frameCapacity: 16000))
        var savedSamples: [Float] = []
        while originalFile.framePosition < originalFile.length {
            try originalFile.read(into: saved)
            guard saved.frameLength > 0 else { break }
            savedSamples.append(contentsOf: UnsafeBufferPointer(start: saved.floatChannelData![0], count: Int(saved.frameLength)))
        }
        XCTAssertEqual(savedSamples.count, original.count)
        XCTAssertTrue(savedSamples == original, "All original samples must survive disk round trip")
        XCTAssertTrue((0..<16000).allSatisfy { audio.floatChannelData![0][$0] == original[$0] }, "Input buffer belongs to the audio engine and must not be modified")
        let enhancedURL = directory.appending(path: "enhanced.caf")
        XCTAssertEqual(try AVAudioFile(forReading: enhancedURL).length, originalFile.length)

        let offlineURL = directory.appending(path: "offline.caf")
        let originalData = try Data(contentsOf: url)
        try AudioEnhancer.render(source: url, destination: offlineURL) { _ in }
        XCTAssertEqual(try Data(contentsOf: url), originalData)
        let offlineFile = try AVAudioFile(forReading: offlineURL)
        XCTAssertEqual(offlineFile.length, originalFile.length)
        let offlineBuffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: offlineFile.processingFormat, frameCapacity: 16000))
        try offlineFile.read(into: offlineBuffer)
        let measured = try AudioEnhancer().process(offlineBuffer, enabled: false)
        XCTAssertGreaterThan(measured.outputDB, -40)
    }

    func testInt16AudioIsEnhancedWithoutIntegerOverflow() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false))
        let audio = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600))
        audio.frameLength = 1600
        for frame in 0..<1600 { audio.int16ChannelData![0][frame] = frame % 2 == 0 ? 100 : -100 }
        let levels = try AudioEnhancer().process(audio, enabled: true)
        XCTAssertGreaterThan(levels.outputDB, levels.inputDB)
        XCTAssertGreaterThan(audio.int16ChannelData![0][1598], 100)
    }
}
