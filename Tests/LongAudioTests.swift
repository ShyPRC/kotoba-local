import Foundation
import Speech
import AVFoundation

import XCTest
@testable import KotobaLocal

// This accelerated test writes about 2.8 GB to a temporary folder.
final class LongAudioTests: XCTestCase {
    func testThreeHoursOfAudio() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["KOTOBA_LONG_AUDIO"] == "1",
                          "Run with KOTOBA_LONG_AUDIO=1 to include the three-hour audio test.")
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let input = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
        let target = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
        let url = root.appending(path: "audio.caf")
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        let receiver = Task.detached {
            var frames = 0
            for await chunk in stream { frames += Int(chunk.buffer.frameLength) }
            return frames
        }
        let pipe = try AudioPipe(url: url, input: input, target: target, continuation: continuation, enhancementEnabled: true) { XCTFail($0) }
        let chunk = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: 4800)!
        chunk.frameLength = 4800
        for n in 0..<4800 { chunk.floatChannelData![0][n] = Float(sin(2.0 * .pi * 440.0 * Double(n) / 48000.0) * 0.04) }
        for n in 1...108000 {
            autoreleasepool { pipe.receive(chunk) }
            if n == 60000 || n == 108000 {
                XCTAssertEqual(pipe.recordedDuration, Double(n) / 10)
                print("Audio checkpoint", pipe.recordedDuration, "s")
            }
        }
        pipe.finish()
        continuation.finish()
        let received = await receiver.value
        let original = try AVAudioFile(forReading: url)
        let enhanced = try AVAudioFile(forReading: root.appending(path: "enhanced.caf"))
        XCTAssertEqual(original.length, 10_800 * 48_000)
        XCTAssertEqual(received, 10_800 * 16_000)
        XCTAssertEqual(enhanced.length, Int64(received))
    }
}
