import AVFoundation

struct AudioLevels: Sendable {
    var inputDB: Double = -120
    var outputDB: Double = -120
    var gainDB: Double = 0
    var limiting = false
    static func decibels(_ amplitude: Double) -> Double { 20 * log10(max(amplitude, 0.000001)) }
}

/// Bounded automatic gain, with a linked peak limiter. No noise gate or speech filtering.
/// One instance belongs to one serial audio pipeline, and retains its envelope across buffers.
final class AudioEnhancer {
    private var gain: Double = 1
    private var limiter: Double = 1
    private let maximumGain = pow(10.0, 24.0 / 20.0)
    private let targetRMS = pow(10.0, -22.0 / 20.0)

    func process(_ buffer: AVAudioPCMBuffer, enabled: Bool) throws -> AudioLevels {
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0 else { return AudioLevels() }
        let interleaved = buffer.format.isInterleaved
        func position(_ frame: Int, _ channel: Int) -> (Int, Int) {
            interleaved ? (0, frame * channels + channel) : (channel, frame)
        }
        func read(_ frame: Int, _ channel: Int) -> Double {
            let (plane, index) = position(frame, channel)
            switch buffer.format.commonFormat {
            case .pcmFormatFloat32: return Double(buffer.floatChannelData![plane][index])
            case .pcmFormatInt16: return Double(buffer.int16ChannelData![plane][index]) / 32768
            case .pcmFormatInt32: return Double(buffer.int32ChannelData![plane][index]) / 2147483648
            default: return 0
            }
        }
        guard [.pcmFormatFloat32, .pcmFormatInt16, .pcmFormatInt32].contains(buffer.format.commonFormat) else {
            throw AppFailure.message(localized("轻声增强不支持此音频格式。"))
        }
        func write(_ frame: Int, _ channel: Int, _ value: Double) {
            let (plane, index) = position(frame, channel)
            switch buffer.format.commonFormat {
            case .pcmFormatFloat32: buffer.floatChannelData![plane][index] = Float(value)
            case .pcmFormatInt16: buffer.int16ChannelData![plane][index] = Int16(max(-32768, min(32767, (value * 32768).rounded())))
            case .pcmFormatInt32: buffer.int32ChannelData![plane][index] = Int32(max(-2147483648, min(2147483647, (value * 2147483648).rounded())))
            default: break
            }
        }
        var inputEnergy = 0.0
        for frame in 0..<frames {
            for channel in 0..<channels {
                let value = read(frame, channel)
                guard value.isFinite else { throw AppFailure.message(localized("音频含有无效采样，已停止增强处理。")) }
                inputEnergy += value * value
            }
        }
        let rms = sqrt(inputEnergy / Double(frames * channels))
        let inputDB = AudioLevels.decibels(rms)
        guard enabled else { return AudioLevels(inputDB: inputDB, outputDB: inputDB) }

        // Below -65 dBFS, stop raising gain; retain the envelope so pauses don't pump up hiss.
        let desired = inputDB > -65 ? max(1, min(maximumGain, targetRMS / max(rms, 0.000001))) : gain
        let gainCoefficient = exp(-1 / (buffer.format.sampleRate * (desired < gain ? 0.015 : 0.30)))
        let limiterRelease = exp(-1 / (buffer.format.sampleRate * 0.08))
        var outputEnergy = 0.0
        var effectiveGain = 0.0
        var limited = false
        for frame in 0..<frames {
            gain = desired + gainCoefficient * (gain - desired)
            var peak = 0.0
            for channel in 0..<channels { peak = max(peak, abs(read(frame, channel)) * gain) }
            let required = peak > 0.95 ? 0.95 / peak : 1
            limiter = required < limiter ? required : required + limiterRelease * (limiter - required)
            limited = limited || limiter < 0.999
            let applied = gain * limiter
            effectiveGain += applied
            for channel in 0..<channels {
                let output = max(-0.95, min(0.95, read(frame, channel) * applied))
                outputEnergy += output * output
                write(frame, channel, output)
            }
        }
        return AudioLevels(inputDB: inputDB, outputDB: AudioLevels.decibels(sqrt(outputEnergy / Double(frames * channels))), gainDB: AudioLevels.decibels(effectiveGain / Double(frames)), limiting: limited)
    }

    static func render(source: URL, destination: URL, onLevel: @Sendable (AudioLevels) -> Void) throws {
        let sourceFile = try AVAudioFile(forReading: source)
        let format = sourceFile.processingFormat
        let output = try AVAudioFile(forWriting: destination, settings: format.settings)
        defer { output.close() }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else { throw AppFailure.message(localized("无法分配增强音频缓冲区。")) }
        let enhancer = AudioEnhancer()
        var reportFrames: AVAudioFramePosition = 0
        while sourceFile.framePosition < sourceFile.length {
            try Task.checkCancellation()
            try sourceFile.read(into: buffer)
            guard buffer.frameLength > 0 else { break }
            let levels = try enhancer.process(buffer, enabled: true)
            try output.write(from: buffer)
            reportFrames += AVAudioFramePosition(buffer.frameLength)
            if reportFrames >= AVAudioFramePosition(format.sampleRate / 10) { onLevel(levels); reportFrames = 0 }
        }
    }
}
