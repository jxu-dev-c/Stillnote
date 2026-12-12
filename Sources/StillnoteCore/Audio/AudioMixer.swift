import AVFoundation
import Foundation

public enum AudioMixError: LocalizedError {
    case message(String)
    public var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

/// Signal summary for one captured track measured during mixing.
public struct AudioTrackMetrics: Equatable, Sendable {
    public var frames: Int64
    public var peak: Double
    public var rms: Double

    public init(frames: Int64, peak: Double, rms: Double) {
        self.frames = frames
        self.peak = peak
        self.rms = rms
    }

    public var isEmpty: Bool { frames == 0 }
    public var isSilent: Bool { frames == 0 || peak < SystemAudioWarning.silenceThresholdPeak }
}

/// Output duration and per-track signal diagnostics from `AudioMixer.mixWithReport`.
public struct AudioMixResult: Equatable, Sendable {
    public var duration: Double
    public var microphone: AudioTrackMetrics?
    public var system: AudioTrackMetrics?

    public init(duration: Double, microphone: AudioTrackMetrics?, system: AudioTrackMetrics?) {
        self.duration = duration
        self.microphone = microphone
        self.system = system
    }
}

/// Mixes the time-aligned capture sources into one mono file without loading a
/// meeting into memory: one second of audio is read, summed, and written at a time.
public enum AudioMixer {
    private static let blockFrames: AVAudioFrameCount = AVAudioFrameCount(captureRate)

    private struct SourceTrack {
        let isMicrophone: Bool
        let file: AVAudioFile
        var frames: Int64 = 0
        var peak: Double = 0
        var sumSquares: Double = 0
    }

    @discardableResult
    public static func mix(sessionDirectory: URL, to destination: URL) throws -> Double {
        try mixWithReport(sessionDirectory: sessionDirectory, to: destination).duration
    }

    public static func mixWithReport(sessionDirectory: URL, to destination: URL) throws -> AudioMixResult {
        var tracks: [SourceTrack] = []
        var micEmpty = false
        var systemEmpty = false

        for (isMicrophone, name) in [(true, "microphone.wav"), (false, "system.wav")] {
            let url = sessionDirectory.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int ?? 0
            guard size > 44 else {
                if isMicrophone { micEmpty = true } else { systemEmpty = true }
                continue
            }
            let file: AVAudioFile
            do {
                file = try AVAudioFile(forReading: url)
            } catch {
                throw AudioMixError.message(
                    "A captured audio file is damaged. The original files remain on disk."
                )
            }
            let format = file.fileFormat
            guard format.channelCount == 1, Int(format.sampleRate) == captureRate,
                  format.streamDescription.pointee.mBitsPerChannel == 16
            else {
                throw AudioMixError.message(
                    "The captured audio format is invalid. The original files remain on disk."
                )
            }
            tracks.append(SourceTrack(isMicrophone: isMicrophone, file: file))
        }
        guard !tracks.isEmpty else {
            throw AudioMixError.message(
                "No audio was captured. Check microphone permissions and start a new recording."
            )
        }
        let frames = tracks.map(\.file.length).max() ?? 0
        guard frames <= Int64(captureRate) * Int64(Validation.maxRecordingSeconds + 2) else {
            throw AudioMixError.message("The captured audio exceeds the recording limit.")
        }

        let working = tracks[0].file.processingFormat
        let output = try AVAudioFile(
            forWriting: destination,
            settings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: Double(captureRate),
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ],
            commonFormat: working.commonFormat,
            interleaved: working.isInterleaved
        )
        let gain = Float(1) / Float(tracks.count)
        var position: Int64 = 0
        guard let mixed = AVAudioPCMBuffer(pcmFormat: working, frameCapacity: blockFrames),
              let scratch = AVAudioPCMBuffer(pcmFormat: working, frameCapacity: blockFrames)
        else {
            throw AudioMixError.message("Could not allocate the audio mixing buffer.")
        }
        while position < frames {
            let length = AVAudioFrameCount(min(Int64(blockFrames), frames - position))
            mixed.frameLength = length
            guard let target = mixed.floatChannelData?[0] else { break }
            target.update(repeating: 0, count: Int(length))
            for trackIndex in tracks.indices where tracks[trackIndex].file.framePosition < tracks[trackIndex].file.length {
                scratch.frameLength = 0
                try tracks[trackIndex].file.read(into: scratch, frameCount: length)
                guard let samples = scratch.floatChannelData?[0] else { continue }
                let readCount = Int(scratch.frameLength)
                var blockPeak = tracks[trackIndex].peak
                var blockSquares = tracks[trackIndex].sumSquares
                for index in 0..<readCount {
                    let sample = samples[index]
                    let value = sample.isFinite ? Double(sample) : 0
                    blockPeak = max(blockPeak, abs(value))
                    blockSquares += value * value
                    // Equal gain leaves headroom even with both voices at full scale.
                    target[index] += sample * gain
                }
                tracks[trackIndex].frames += Int64(readCount)
                tracks[trackIndex].peak = blockPeak
                tracks[trackIndex].sumSquares = blockSquares
            }
            for index in 0..<Int(length) { target[index] = max(-1, min(1, target[index])) }
            try output.write(from: mixed)
            position += Int64(length)
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)

        var micMetrics: AudioTrackMetrics? = micEmpty ? AudioTrackMetrics(frames: 0, peak: 0, rms: 0) : nil
        var systemMetrics: AudioTrackMetrics? = systemEmpty ? AudioTrackMetrics(frames: 0, peak: 0, rms: 0) : nil
        for track in tracks {
            let rms = track.frames > 0 ? min(1, sqrt(track.sumSquares / Double(track.frames))) : 0
            let metrics = AudioTrackMetrics(frames: track.frames, peak: min(1, track.peak), rms: rms)
            if track.isMicrophone {
                micMetrics = metrics
            } else {
                systemMetrics = metrics
            }
        }
        return AudioMixResult(
            duration: Double(frames) / Double(captureRate),
            microphone: micMetrics,
            system: systemMetrics
        )
    }
}
