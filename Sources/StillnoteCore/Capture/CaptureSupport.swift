import AVFoundation
import Foundation

public let captureRate = 48_000

public enum SystemAudioStatus: String, Codable, Hashable, Sendable {
    case disabled
    case listening
    case active
    case silent
}

/// Shared thresholds and user-facing messages for independent system-audio silence detection.
public enum SystemAudioWarning {
    /// Peak amplitude (~-72 dBFS) below which a track is treated as digital silence.
    public static let silenceThresholdPeak: Double = 2.5e-4
    /// Seconds of active recording before surfacing a live warning that system audio is silent.
    public static let liveSilenceGraceSeconds: Double = 10

    public static let savedSilenceMessage =
        "No system audio was detected. Your microphone recording was saved. "
            + "Check your audio output and recording permissions."

    public static let lostAfterRouteChangeMessage =
        "System audio capture stopped after an audio output change. Your microphone recording was saved."

    public static let headphoneStartFailedMessage =
        "Headphones were detected, but system audio could not start. "
            + "Allow Stillnote in System Settings → Privacy & Security → Screen & System Audio Recording "
            + "to capture remote audio on headphones."

    public static let liveNoBuffersMessage =
        "No system audio signal received yet. Check your audio output device and "
            + "Screen & System Audio Recording permission."

    public static let liveSilentBuffersMessage =
        "System audio is silent so far. If remote participants are speaking, check your audio output device."
}

/// Tracks whether an enabled system-audio stream is delivering audible samples.
public struct SystemAudioHealthTracker: Equatable, Sendable {
    public private(set) var enabled: Bool
    public private(set) var buffersReceived: Int = 0
    public private(set) var maxPeak: Double = 0
    public private(set) var hasAudibleAudio = false

    public init(enabled: Bool) {
        self.enabled = enabled
    }

    public mutating func setEnabled(_ enabled: Bool) {
        self.enabled = enabled
    }

    public mutating func record(peak: Double) {
        guard enabled else { return }
        buffersReceived += 1
        let value = peak.isFinite ? abs(peak) : 0
        maxPeak = max(maxPeak, value)
        if value >= SystemAudioWarning.silenceThresholdPeak {
            hasAudibleAudio = true
        }
    }

    public func status(
        elapsedActiveSeconds: Double,
        graceSeconds: Double = SystemAudioWarning.liveSilenceGraceSeconds
    ) -> SystemAudioStatus {
        guard enabled else { return .disabled }
        if hasAudibleAudio { return .active }
        if elapsedActiveSeconds >= graceSeconds { return .silent }
        return .listening
    }

    public func liveWarning(
        elapsedActiveSeconds: Double,
        graceSeconds: Double = SystemAudioWarning.liveSilenceGraceSeconds
    ) -> String? {
        guard status(elapsedActiveSeconds: elapsedActiveSeconds, graceSeconds: graceSeconds) == .silent else {
            return nil
        }
        return buffersReceived == 0
            ? SystemAudioWarning.liveNoBuffersMessage
            : SystemAudioWarning.liveSilentBuffersMessage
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

/// Maps incoming sample buffer timestamps onto the shared host-clock `CaptureTimeline`.
/// Clock identity (host clock vs. an offset device clock) is established once per stream and
/// preserved across pause/resume so stale pre-resume buffers are rejected even if they arrive
/// late. Call `reset()` only when an underlying stream is rebuilt (such as on an output switch).
public struct CaptureTimestampMapper: Sendable {
    public static let hostAlignmentTolerance: Double = 2.0

    private enum ClockMode: Sendable {
        case undetermined
        case host
        case offset(Double)
    }

    private var mode: ClockMode = .undetermined

    public init() {}

    public mutating func reset() {
        mode = .undetermined
    }

    public mutating func seconds(for pts: Double, hostNow: Double, timeline: CaptureTimeline) -> Double? {
        guard timeline.pausedAt == nil, pts.isFinite, hostNow.isFinite else { return nil }
        let hostTime: Double
        switch mode {
        case .undetermined:
            if abs(pts - hostNow) <= Self.hostAlignmentTolerance {
                mode = .host
                hostTime = pts
            } else {
                let offset = hostNow - pts
                mode = .offset(offset)
                hostTime = hostNow
            }
        case .host:
            hostTime = pts
        case .offset(let offset):
            hostTime = pts + offset
        }
        guard timeline.accepts(hostTime) else { return nil }
        return timeline.seconds(at: hostTime)
    }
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
    public private(set) var buffersWritten: Int = 0
    public private(set) var maxPeak: Double = 0
    var converter: AVAudioConverter?
    private var unpackConverter: AVAudioConverter?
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

    /// Mixes stereo and multichannel input (>1 channel) into mono at the source sample rate so
    /// channels past index 0 are never discarded by `AVAudioConverter`'s default channel map.
    private func normalizeToMono(_ buffer: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        let channels = Int(buffer.format.channelCount)
        guard channels > 1 else { return buffer }
        let floatBuffer: AVAudioPCMBuffer
        if buffer.format.commonFormat == .pcmFormatFloat32 && !buffer.format.isInterleaved {
            floatBuffer = buffer
        } else {
            let unpackedFormat: AVAudioFormat
            if let layout = buffer.format.channelLayout {
                unpackedFormat = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32, sampleRate: buffer.format.sampleRate,
                    interleaved: false, channelLayout: layout
                )
            } else if channels > 2 {
                let layout = AVAudioChannelLayout(
                    layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)
                )!
                unpackedFormat = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32, sampleRate: buffer.format.sampleRate,
                    interleaved: false, channelLayout: layout
                )
            } else {
                guard let standard = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32, sampleRate: buffer.format.sampleRate,
                    channels: AVAudioChannelCount(channels), interleaved: false
                ) else {
                    throw CaptureError.message("The captured audio format is unsupported.")
                }
                unpackedFormat = standard
            }
            if unpackConverter?.inputFormat != buffer.format || unpackConverter?.outputFormat != unpackedFormat {
                unpackConverter = AVAudioConverter(from: buffer.format, to: unpackedFormat)
            }
            guard let unpackConverter,
                  let unpacked = AVAudioPCMBuffer(pcmFormat: unpackedFormat, frameCapacity: buffer.frameLength)
            else {
                throw CaptureError.message("The captured audio format is unsupported.")
            }
            var supplied = false
            var error: NSError?
            let result = unpackConverter.convert(to: unpacked, error: &error) { _, status in
                if supplied { status.pointee = .noDataNow; return nil }
                supplied = true; status.pointee = .haveData; return buffer
            }
            guard result != .error else { throw error ?? CaptureError.message("Audio conversion failed.") as NSError }
            floatBuffer = unpacked
        }
        guard let monoFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: floatBuffer.format.sampleRate, channels: 1, interleaved: false
        ), let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: floatBuffer.frameLength),
              let source = floatBuffer.floatChannelData,
              let destination = mono.floatChannelData?[0]
        else {
            throw CaptureError.message("The captured audio format is unsupported.")
        }
        let count = Int(floatBuffer.frameLength)
        mono.frameLength = floatBuffer.frameLength
        let scale = Float(1) / Float(channels)
        for index in 0..<count {
            var sum: Float = 0
            for channel in 0..<channels {
                let sample = source[channel][index]
                if sample.isFinite { sum += sample }
            }
            destination[index] = sum * scale
        }
        return mono
    }

    public func append(_ buffer: AVAudioPCMBuffer, at seconds: Double) throws -> (Double, Double) {
        let source = try normalizeToMono(buffer)
        if converter?.inputFormat != source.format {
            converter = AVAudioConverter(from: source.format, to: target)
        }
        guard let converter else { throw CaptureError.message("The captured audio format is unsupported.") }
        let capacity = AVAudioFrameCount(
            max(64, ceil(Double(source.frameLength) * target.sampleRate / source.format.sampleRate) + 64)
        )
        let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity)!
        var supplied = false
        var error: NSError?
        let result = converter.convert(to: output, error: &error) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true; status.pointee = .haveData; return source
        }
        guard result != .error else { throw error ?? CaptureError.message("Audio conversion failed.") as NSError }
        let count = Int(output.frameLength)
        guard count > 0, let samples = output.floatChannelData?[0] else { return (0, 0) }
        var energy: Double = 0; var peak: Double = 0
        var pcm = [Int16](repeating: 0, count: count)
        for index in 0..<count {
            let value = samples[index].isFinite ? Double(samples[index]) : 0
            energy += value * value; peak = max(peak, abs(value))
            pcm[index] = Int16(max(-1, min(1, value)) * 32767).littleEndian
        }
        // Remove sub-buffer callback jitter without allowing cumulative clock drift.
        let desired = max(0, Int64((seconds * Double(captureRate)).rounded()))
        let position = abs(desired - frames) < 480 ? frames : desired
        try file.seek(toOffset: UInt64(44 + position * 2))
        try pcm.withUnsafeBytes { try file.write(contentsOf: Data($0)) }
        frames = max(frames, position + Int64(count)); try header()
        let rms = min(1, sqrt(energy / Double(count)))
        let clampedPeak = min(1, peak)
        buffersWritten += 1
        maxPeak = max(maxPeak, clampedPeak)
        return (rms, clampedPeak)
    }
    public func close() throws { try header(); try file.synchronize(); try file.close() }
}

public enum CaptureError: LocalizedError {
    case message(String)
    public var errorDescription: String? { if case .message(let message) = self { return message }; return nil }
}
