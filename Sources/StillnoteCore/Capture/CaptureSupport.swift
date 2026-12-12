import AVFoundation
import Foundation

public let captureRate = 48_000

/// Use recording time so pauses never count toward the silence window. A notification
/// sound early in the meeting must not hide a later loss of remote audio.
struct SystemAudioHealthTracker {
    static let silenceThreshold = 2.5e-4  // about -72 dBFS
    static let savedSilenceMessage =
        "No system audio was detected. Your microphone recording was saved. "
        + "Check your audio output and recording permissions."

    private var lastBuffer = 0.0
    private var lastAudible = 0.0

    mutating func record(peak: Double, at elapsed: Double) {
        lastBuffer = elapsed
        if peak.isFinite, peak >= Self.silenceThreshold { lastAudible = elapsed }
    }

    func liveWarning(at elapsed: Double) -> String? {
        guard elapsed - lastAudible >= 10 else { return nil }
        if elapsed - lastBuffer >= 10 {
            return "No system audio signal received for 10 seconds. Check your output and recording permissions."
        }
        return "System audio has been quiet for 10 seconds. If someone is speaking, check your audio output."
    }
}

public struct CaptureTimeline {
    public var start: Double
    public var pausedAt: Double?
    public var resumedAt: Double?
    public var pausedDuration: Double = 0
    public init(start: Double) { self.start = start }
    public mutating func pause(at time: Double) { if pausedAt == nil { pausedAt = time } }
    public mutating func resume(at time: Double) {
        if let pausedAt { pausedDuration += time - pausedAt; self.pausedAt = nil; resumedAt = time }
    }
    public func seconds(at time: Double) -> Double { max(0, (pausedAt ?? time) - start - pausedDuration) }
    public func accepts(_ time: Double) -> Bool { pausedAt == nil && time.isFinite && time >= (resumedAt ?? start) }
}

/// ScreenCaptureKit may send transitional buffers without a usable audio format.
/// Build from the PCM stream description: the CM-format initializer can return nil
/// despite its nonoptional Swift signature, crashing AVAudioPCMBuffer's initializer.
public func audioPCMBuffer(from sample: CMSampleBuffer) throws -> AVAudioPCMBuffer? {
    guard sample.isValid, CMSampleBufferDataIsReady(sample),
          sample.numSamples > 0, sample.numSamples <= Int32.max,
          let description = sample.formatDescription,
          CMFormatDescriptionGetMediaType(description) == kCMMediaType_Audio,
          let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description),
          stream.pointee.mFormatID == kAudioFormatLinearPCM,
          stream.pointee.mSampleRate.isFinite, stream.pointee.mSampleRate > 0,
          stream.pointee.mChannelsPerFrame > 0 else { return nil }
    // Mono/stereo layouts are implicit. Preserve multichannel input without relying
    // on missing or inconsistent channel-layout metadata in the sample description.
    let channels = stream.pointee.mChannelsPerFrame
    let layout = channels > 2 ? AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | channels) : nil
    guard let format = AVAudioFormat(streamDescription: stream, channelLayout: layout),
          let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sample.numSamples)) else { return nil }
    buffer.frameLength = buffer.frameCapacity
    guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(sample.numSamples), into: buffer.mutableAudioBufferList) == noErr else {
        throw CaptureError.message("The input audio buffer could not be read.")
    }
    return buffer
}

/// Seekable PCM keeps microphone and system samples on the same host-clock timeline.
/// Sparse gaps read as silence. A fresh header is written after every buffer so audio
/// remains recoverable if the helper or server exits unexpectedly.
public final class PCMWriter {
    let file: FileHandle
    public private(set) var frames: Int64 = 0
    var converter: AVAudioConverter?
    let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(captureRate), channels: 1, interleaved: false)!
    public init(url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CaptureError.message("Could not create the recording on disk.")
        }
        file = try FileHandle(forUpdating: url)
        try header()
    }
    func header() throws {
        let size = UInt32(frames * 2)
        var data = Data("RIFF".utf8)
        func number<T: FixedWidthInteger>(_ n: T) { var value = n.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        number(size + 36); data.append(Data("WAVEfmt ".utf8)); number(UInt32(16))
        number(UInt16(1)); number(UInt16(1)); number(UInt32(captureRate)); number(UInt32(captureRate * 2))
        number(UInt16(2)); number(UInt16(16)); data.append(Data("data".utf8)); number(size)
        try file.seek(toOffset: 0); try file.write(contentsOf: data)
    }
    public func append(_ buffer: AVAudioPCMBuffer, at seconds: Double) throws -> (Double, Double) {
        if converter?.inputFormat != buffer.format {
            // Preserve the channel layout during resampling. Direct conversion to mono
            // can discard speech carried only on the right or another discrete channel.
            let format: AVAudioFormat
            if let layout = buffer.format.channelLayout {
                format = AVAudioFormat(standardFormatWithSampleRate: target.sampleRate, channelLayout: layout)
            } else if let standard = AVAudioFormat(
                standardFormatWithSampleRate: target.sampleRate, channels: buffer.format.channelCount
            ) {
                format = standard
            } else {
                throw CaptureError.message("The captured audio format is unsupported.")
            }
            converter = AVAudioConverter(from: buffer.format, to: format)
        }
        guard let converter else { throw CaptureError.message("The captured audio format is unsupported.") }
        let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * target.sampleRate / buffer.format.sampleRate) + 64)
        guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else {
            throw CaptureError.message("Could not allocate the audio conversion buffer.")
        }
        var supplied = false
        var error: NSError?
        let result = converter.convert(to: output, error: &error) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true; status.pointee = .haveData; return buffer
        }
        guard result != .error else { throw error ?? CaptureError.message("Audio conversion failed.") as NSError }
        let count = Int(output.frameLength)
        guard count > 0, let samples = output.floatChannelData else { return (0, 0) }
        let channels = Int(output.format.channelCount)
        var energy: Double = 0; var peak: Double = 0
        var pcm = [Int16](repeating: 0, count: count)
        for index in 0..<count {
            var sum = 0.0
            for channel in 0..<channels {
                let sample = samples[channel][index]
                if sample.isFinite { sum += Double(sample) }
            }
            let value = sum / Double(channels)
            energy += value * value; peak = max(peak, abs(value))
            pcm[index] = Int16(max(-1, min(1, value)) * 32767).littleEndian
        }
        // Remove sub-buffer callback jitter without allowing cumulative clock drift.
        let desired = max(0, Int64((seconds * Double(captureRate)).rounded()))
        let position = abs(desired - frames) < 480 ? frames : desired
        try file.seek(toOffset: UInt64(44 + position * 2))
        try pcm.withUnsafeBytes { try file.write(contentsOf: Data($0)) }
        frames = max(frames, position + Int64(count)); try header()
        return (min(1, sqrt(energy / Double(count))), min(1, peak))
    }
    public func close() throws { try header(); try file.synchronize(); try file.close() }
}

public enum CaptureError: LocalizedError {
    case message(String)
    public var errorDescription: String? { if case .message(let message) = self { return message }; return nil }
}
