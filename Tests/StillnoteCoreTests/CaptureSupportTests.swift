import AVFoundation
import CoreAudio
import Foundation
import Testing

@testable import StillnoteCore

private func makeSampleBuffer(
    _ buffer: AVAudioPCMBuffer, layout: UnsafePointer<AudioChannelLayout>? = nil, ready: Bool = true
) throws -> CMSampleBuffer {
    var description: CMAudioFormatDescription?
    #expect(CMAudioFormatDescriptionCreate(
        allocator: kCFAllocatorDefault, asbd: buffer.format.streamDescription,
        layoutSize: layout == nil ? 0 : MemoryLayout<AudioChannelLayout>.size, layout: layout,
        magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &description
    ) == noErr)
    var sample: CMSampleBuffer?
    var timing = CMSampleTimingInfo(
        duration: CMTime(value: 1, timescale: CMTimeScale(buffer.format.sampleRate)),
        presentationTimeStamp: .zero, decodeTimeStamp: .invalid
    )
    #expect(CMSampleBufferCreate(
        allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil,
        refcon: nil, formatDescription: description, sampleCount: Int(buffer.frameLength),
        sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0,
        sampleSizeArray: nil, sampleBufferOut: &sample
    ) == noErr)
    guard ready else { return sample! }
    #expect(CMSampleBufferSetDataBufferFromAudioBufferList(
        sample!, blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault,
        flags: 0, bufferList: buffer.audioBufferList
    ) == noErr)
    #expect(CMSampleBufferSetDataReady(sample!) == noErr)
    return sample!
}

private func scratchDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Suite struct CaptureTimelineTests {
    /// Paused time is removed from the recorded clock, and buffers queued before a
    /// resume are rejected so they cannot overwrite earlier samples.
    @Test func removesPausedTimeAndRejectsStaleBuffers() {
        var clock = CaptureTimeline(start: 100)
        #expect(clock.seconds(at: 102) == 2)
        clock.pause(at: 102)
        clock.pause(at: 103)
        #expect(clock.seconds(at: 106) == 2)
        #expect(!clock.accepts(106))
        clock.resume(at: 107)
        clock.resume(at: 108)
        #expect(!clock.accepts(106.99))
        #expect(clock.accepts(107))
        #expect(!clock.accepts(.nan))
        #expect(!clock.accepts(.infinity))
        #expect(clock.seconds(at: 109) == 4)
        clock.pause(at: 110)
        clock.resume(at: 112)
        #expect(clock.seconds(at: 115) == 8)
    }

    /// If an internal stop (such as a mic timeout or recording limit) has already set
    /// `stopping = true`, calling `stop()` must still wait until file finalization finishes.
    @Test func stopAwaitsInProgressInternalFinalization() async throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = CaptureSession(
            options: CaptureOptions(title: "Test", screenVideo: true), directory: directory
        )
        try session.simulateInternalStopForTesting()

        async let firstStop: Void = session.stop()
        async let secondStop: Void = session.stop()
        await firstStop
        await secondStop

        var states: [CaptureState] = []
        for await event in session.events {
            if case .state(let state, _, _) = event { states.append(state) }
        }
        #expect(states == [.stopping, .stopped])
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("microphone.wav").path))

        // Calling stop() again after finalization has completed returns immediately.
        await session.stop()
    }

    /// Stopping while an audio-route stream replacement is in flight must cancel and await that
    /// replacement task before finalizing files and returning.
    @Test func stopAwaitsInFlightStreamReconfigure() async throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = CaptureSession(
            options: CaptureOptions(title: "Reconfigure Stop", systemAudio: true), directory: directory
        )
        let tracker = ReconfigureTracker()
        try session.simulateInFlightReconfigureForTesting {
            // Simulate a stream shutdown/restart that runs briefly even after cancellation.
            try? await Task.sleep(for: .milliseconds(80))
            await tracker.markFinished()
        }

        await session.stop()
        #expect(await tracker.finished)
    }
}

private actor ReconfigureTracker {
    var finished = false
    func markFinished() { finished = true }
}

@Suite struct AudioBufferTests {
    @Test func copiesEveryChannelLayoutWithoutLoss() throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cases: [(AVAudioCommonFormat, UInt32, Bool, Double)] = [
            (.pcmFormatFloat32, 1, false, 48000), (.pcmFormatInt16, 2, true, 44100),
            (.pcmFormatFloat32, 4, false, 48000),
        ]
        for (kind, channels, interleaved, rate) in cases {
            let layout = AVAudioChannelLayout(
                layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | channels
            )!
            let format = AVAudioFormat(
                commonFormat: kind, sampleRate: rate, interleaved: interleaved, channelLayout: layout
            )
            let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
            input.frameLength = 512
            for (index, buffer) in UnsafeMutableAudioBufferListPointer(input.mutableAudioBufferList).enumerated() {
                memset(buffer.mData!, Int32(index + 1), Int(buffer.mDataByteSize))
            }
            let sample = try makeSampleBuffer(input)
            let output = try #require(try audioPCMBuffer(from: sample))
            #expect(output.frameLength == input.frameLength)
            #expect(output.format.sampleRate == rate)
            #expect(output.format.channelCount == channels)
            #expect(output.format.isInterleaved == interleaved)
            for (left, right) in zip(
                UnsafeMutableAudioBufferListPointer(input.mutableAudioBufferList),
                UnsafeMutableAudioBufferListPointer(output.mutableAudioBufferList)
            ) {
                #expect(left.mDataByteSize == right.mDataByteSize)
                #expect(memcmp(left.mData!, right.mData!, Int(left.mDataByteSize)) == 0)
            }
            let writer = try PCMWriter(url: directory.appendingPathComponent("\(channels).wav"))
            _ = try writer.append(output, at: 0)
            #expect(writer.frames > 0)
            try writer.close()

            CMSampleBufferInvalidate(sample)
            #expect(try audioPCMBuffer(from: sample) == nil)
        }
    }

    /// Inconsistent layout metadata must not produce a null format and crash the
    /// allocator: the PCM description's channel count wins.
    @Test func prefersThePCMChannelCountOverLayoutMetadata() throws {
        let mono = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
        let input = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: 512)!
        input.frameLength = 512
        for index in 0..<512 { input.floatChannelData![0][index] = 0.25 }
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
        let output = try #require(try audioPCMBuffer(from: makeSampleBuffer(input, layout: &layout)))
        #expect(output.format.channelCount == 1)
        #expect(output.floatChannelData![0][511] == 0.25)
    }

    @Test func rejectsUnreadyAndEmptyBuffers() throws {
        let mono = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
        let input = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: 128)!
        input.frameLength = 128
        #expect(try audioPCMBuffer(from: makeSampleBuffer(input, ready: false)) == nil)

        var empty: CMSampleBuffer?
        #expect(CMSampleBufferCreate(
            allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: true, makeDataReadyCallback: nil,
            refcon: nil, formatDescription: nil, sampleCount: 0, sampleTimingEntryCount: 0,
            sampleTimingArray: nil, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &empty
        ) == noErr)
        #expect(try audioPCMBuffer(from: empty!) == nil)
    }
}

@Suite struct PCMWriterTests {
    /// Stereo input is resampled to mono 48 kHz, the gap before the first sample is
    /// silence, and the WAV is readable before the writer is closed.
    @Test func writesRecoverableMonoAudioWithAlignedSilence() throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("test.wav")
        let writer = try PCMWriter(url: url)
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 44100, channels: 2, interleaved: false
        )!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4410)!
        buffer.frameLength = 4410
        for channel in 0..<2 {
            for index in 0..<4410 { buffer.floatChannelData![channel][index] = 0.5 }
        }
        let levels = try writer.append(buffer, at: 0.2)
        #expect(levels.0 > 0.45 && levels.0 < 0.55)
        #expect(levels.1 >= 0.5)

        let input = try AVAudioFile(forReading: url)
        #expect(input.fileFormat.sampleRate == 48000)
        #expect(input.fileFormat.channelCount == 1)
        #expect(input.length > 14000 && input.length <= 14464)
        let read = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: UInt32(input.length))!
        try input.read(into: read)
        #expect(read.floatChannelData![0][9000] == 0)
        #expect(read.floatChannelData![0][11000] > 0.45)
        try writer.close()
    }

    @Test func preservesLeftOnlyRightOnlyAndBalancedStereoSignals() throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: false
        )!
        for (name, left, right) in [("left", Float(0.6), Float(0)), ("right", Float(0), Float(0.6)), ("both", Float(0.6), Float(0.6))] {
            let writer = try PCMWriter(url: directory.appendingPathComponent("\(name).wav"))
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024)!
            buffer.frameLength = 1024
            for index in 0..<1024 {
                buffer.floatChannelData![0][index] = left
                buffer.floatChannelData![1][index] = right
            }
            let levels = try writer.append(buffer, at: 0)
            #expect(levels.0 > 0.25)
            #expect(levels.1 > 0.25)
            #expect(writer.maxPeak > 0.25)
            #expect(writer.buffersWritten == 1)
            try writer.close()
        }
    }

    @Test func downmixesDiscreteMultichannelInputWithoutDroppingOuterChannels() throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 4)!
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 48000, interleaved: false, channelLayout: layout
        )
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024)!
        buffer.frameLength = 1024
        for channel in 0..<4 {
            let value: Float = channel == 3 ? 0.8 : 0
            buffer.floatChannelData![channel].update(repeating: value, count: 1024)
        }
        let writer = try PCMWriter(url: directory.appendingPathComponent("quad.wav"))
        let levels = try writer.append(buffer, at: 0)
        #expect(levels.1 > 0.15)
        #expect(levels.0 > 0.15)
        try writer.close()
    }

    /// Simulates Bluetooth A2DP (48 kHz stereo) -> HFP (16 kHz mono) -> A2DP -> wired/USB (44.1 kHz stereo)
    /// format transitions within a single recording.
    @Test func handlesMidStreamFormatTransitionsWithoutLosingSignal() throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("transitions.wav")
        let writer = try PCMWriter(url: url)

        let steps: [(Double, AVAudioChannelCount, Double, Float)] = [
            (48_000, 2, 0.0, 0.4),
            (16_000, 1, 0.1, 0.5),
            (48_000, 2, 0.2, 0.4),
            (44_100, 2, 0.3, 0.35),
        ]
        for (rate, channels, offset, amplitude) in steps {
            let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: channels, interleaved: false
            )!
            let count = AVAudioFrameCount(rate * 0.1)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count)!
            buffer.frameLength = count
            for ch in 0..<Int(channels) {
                for i in 0..<Int(count) {
                    buffer.floatChannelData![ch][i] = sin(Float(i) * 0.1) * amplitude
                }
            }
            let levels = try writer.append(buffer, at: offset)
            #expect(levels.1 > 0.25)
        }
        #expect(writer.buffersWritten == 4)
        #expect(writer.frames >= Int64(captureRate * 35 / 100))
        try writer.close()
    }
}

@Suite struct CaptureTimestampMapperTests {
    @Test func passesThroughHostAlignedTimestampsAndRejectsPreResumeBuffers() {
        var timeline = CaptureTimeline(start: 1000)
        var mapper = CaptureTimestampMapper()
        #expect(mapper.seconds(for: 1001.5, hostNow: 1001.6, timeline: timeline) == 1.5)
        timeline.pause(at: 1002)
        #expect(mapper.seconds(for: 1002.1, hostNow: 1002.1, timeline: timeline) == nil)
        timeline.resume(at: 1010)
        // Stale pre-resume buffer arriving >2s later must still be rejected, never re-anchored.
        #expect(mapper.seconds(for: 1001.9, hostNow: 1010.1, timeline: timeline) == nil)
        #expect(mapper.seconds(for: 1010.5, hostNow: 1010.6, timeline: timeline) == 2.5)
    }

    @Test func anchorsNonHostZeroBasedClocksAndRejectsPreResumeBuffersAcrossPause() {
        var timeline = CaptureTimeline(start: 50_000)
        var mapper = CaptureTimestampMapper()
        let first = mapper.seconds(for: 0.02, hostNow: 50_001.0, timeline: timeline)
        let second = mapper.seconds(for: 0.52, hostNow: 50_001.5, timeline: timeline)
        #expect(first != nil && abs(first! - 1.0) < 0.01)
        #expect(second != nil && abs(second! - 1.5) < 0.01)

        timeline.pause(at: 50_002.0)
        #expect(mapper.seconds(for: 1.5, hostNow: 50_002.5, timeline: timeline) == nil)
        timeline.resume(at: 50_010.0)
        // Stale pre-resume non-host buffer (maps to 50_001.88 < 50_010.0) is rejected.
        #expect(mapper.seconds(for: 0.9, hostNow: 50_010.2, timeline: timeline) == nil)
        // Fresh post-resume non-host buffer (maps to 50_010.48 >= 50_010.0) is placed at 2.48s.
        let resumed = mapper.seconds(for: 9.5, hostNow: 50_010.5, timeline: timeline)
        #expect(resumed != nil && abs(resumed! - 2.48) < 0.05)

        // Explicit reset (e.g. stream rebuilt on route change) re-anchors a new zero-based clock.
        mapper.reset()
        let rebuilt = mapper.seconds(for: 0.05, hostNow: 50_012.0, timeline: timeline)
        #expect(rebuilt != nil && abs(rebuilt! - 4.0) < 0.01)
    }
}

@Suite struct SystemAudioHealthTrackerTests {
    @Test func disabledTrackerNeverWarns() {
        var tracker = SystemAudioHealthTracker(enabled: false)
        tracker.record(peak: 0)
        #expect(tracker.status(elapsedActiveSeconds: 120) == .disabled)
        #expect(tracker.liveWarning(elapsedActiveSeconds: 120) == nil)
    }

    @Test func warnsAfterGracePeriodForMissingOrSilentBuffersAndClearsOnAudibleSignal() {
        var tracker = SystemAudioHealthTracker(enabled: true)
        #expect(tracker.status(elapsedActiveSeconds: 5) == .listening)
        #expect(tracker.liveWarning(elapsedActiveSeconds: 5) == nil)

        #expect(tracker.status(elapsedActiveSeconds: 10) == .silent)
        #expect(tracker.liveWarning(elapsedActiveSeconds: 10) == SystemAudioWarning.liveNoBuffersMessage)

        tracker.record(peak: 0)
        #expect(tracker.status(elapsedActiveSeconds: 12) == .silent)
        #expect(tracker.liveWarning(elapsedActiveSeconds: 12) == SystemAudioWarning.liveSilentBuffersMessage)

        // Low-volume remote speech (~-60 dBFS) clears the silence warning immediately.
        tracker.record(peak: 0.001)
        #expect(tracker.status(elapsedActiveSeconds: 12) == .active)
        #expect(tracker.liveWarning(elapsedActiveSeconds: 12) == nil)
    }

    @Test func dynamicallyEnablingAndDisablingTrackerTracksHeadphoneTransitions() {
        var tracker = SystemAudioHealthTracker(enabled: false)
        #expect(tracker.status(elapsedActiveSeconds: 30) == .disabled)
        tracker.setEnabled(true)
        #expect(tracker.status(elapsedActiveSeconds: 2) == .listening)
        #expect(tracker.status(elapsedActiveSeconds: 10) == .silent)
        tracker.setEnabled(false)
        #expect(tracker.status(elapsedActiveSeconds: 20) == .disabled)
        #expect(tracker.liveWarning(elapsedActiveSeconds: 20) == nil)
    }
}

@Suite struct AudioOutputDeviceInfoTests {
    @Test func classifiesBuiltInSpeakersAndHeadphonesAccurately() {
        let builtInSpeakers = AudioOutputDeviceInfo(
            name: "MacBook Pro Speakers",
            transportType: UInt32(kAudioDeviceTransportTypeBuiltIn),
            dataSource: AudioOutputDeviceInfo.internalSpeakerDataSourceCode,
            terminalTypes: [UInt32(kAudioStreamTerminalTypeSpeaker)]
        )
        #expect(!builtInSpeakers.isHeadphones)

        let wiredHeadphonesByTerminal = AudioOutputDeviceInfo(
            name: "External Headphones",
            transportType: UInt32(kAudioDeviceTransportTypeBuiltIn),
            dataSource: AudioOutputDeviceInfo.headphoneDataSourceCode,
            terminalTypes: [UInt32(kAudioStreamTerminalTypeHeadphones)]
        )
        #expect(wiredHeadphonesByTerminal.isHeadphones)

        let wiredHeadphonesByDataSourceOnly = AudioOutputDeviceInfo(
            name: "Built-in Output",
            transportType: UInt32(kAudioDeviceTransportTypeBuiltIn),
            dataSource: AudioOutputDeviceInfo.headphoneDataSourceCode,
            terminalTypes: []
        )
        #expect(wiredHeadphonesByDataSourceOnly.isHeadphones)

        let airPods = AudioOutputDeviceInfo(
            name: "Jason's AirPods Pro",
            transportType: UInt32(kAudioDeviceTransportTypeBluetooth),
            dataSource: nil,
            terminalTypes: [UInt32(kAudioStreamTerminalTypeUnknown)]
        )
        #expect(airPods.isHeadphones)

        let genericBluetoothHeadphones = AudioOutputDeviceInfo(
            name: "WH-1000XM5",
            transportType: UInt32(kAudioDeviceTransportTypeBluetooth),
            dataSource: nil,
            terminalTypes: []
        )
        #expect(genericBluetoothHeadphones.isHeadphones)

        let bluetoothSpeaker = AudioOutputDeviceInfo(
            name: "Living Room Speaker",
            transportType: UInt32(kAudioDeviceTransportTypeBluetooth),
            dataSource: nil,
            terminalTypes: [UInt32(kAudioStreamTerminalTypeSpeaker)]
        )
        #expect(!bluetoothSpeaker.isHeadphones)

        let usbHeadset = AudioOutputDeviceInfo(
            name: "Jabra Evolve2 65",
            transportType: UInt32(kAudioDeviceTransportTypeUSB),
            dataSource: nil,
            terminalTypes: [UInt32(kAudioStreamTerminalTypeHeadphones)]
        )
        #expect(usbHeadset.isHeadphones)

        let usbDongle = AudioOutputDeviceInfo(
            name: "USB-C to 3.5mm Headphone Jack Adapter",
            transportType: UInt32(kAudioDeviceTransportTypeUSB),
            dataSource: nil,
            terminalTypes: []
        )
        #expect(usbDongle.isHeadphones)

        let usbDesktopSpeakers = AudioOutputDeviceInfo(
            name: "Audioengine A2+ Speakers",
            transportType: UInt32(kAudioDeviceTransportTypeUSB),
            dataSource: nil,
            terminalTypes: [UInt32(kAudioStreamTerminalTypeSpeaker)]
        )
        #expect(!usbDesktopSpeakers.isHeadphones)

        let hdmiMonitor = AudioOutputDeviceInfo(
            name: "G24F 2",
            transportType: UInt32(kAudioDeviceTransportTypeHDMI),
            dataSource: nil,
            terminalTypes: [UInt32(kAudioStreamTerminalTypeHDMI)]
        )
        #expect(!hdmiMonitor.isHeadphones)

        let virtualDevice = AudioOutputDeviceInfo(
            name: "Microsoft Teams Audio",
            transportType: UInt32(kAudioDeviceTransportTypeVirtual),
            dataSource: nil,
            terminalTypes: []
        )
        #expect(!virtualDevice.isHeadphones)
    }
}

@Suite struct AudioMixerTests {
    /// Two sources mix at equal gain with headroom, and the result keeps the longer
    /// source's full length.
    @Test func mixesBothSourcesAtEqualGain() throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try write(tone: 1.0, frames: 48_000, to: directory.appendingPathComponent("microphone.wav"))
        try write(tone: 1.0, frames: 24_000, to: directory.appendingPathComponent("system.wav"))

        let destination = directory.appendingPathComponent("mixed.wav")
        let duration = try AudioMixer.mix(sessionDirectory: directory, to: destination)
        #expect(abs(duration - 1.0) < 0.001)

        let file = try AVAudioFile(forReading: destination)
        #expect(file.length == 48_000)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 48_000)!
        try file.read(into: buffer)
        let samples = buffer.floatChannelData![0]
        // Overlapping region: both sources at full scale still leave headroom.
        #expect(abs(samples[100] - 1.0) < 0.01)
        // Past the shorter source only the microphone contributes, at half gain.
        #expect(abs(samples[40_000] - 0.5) < 0.01)
    }

    @Test func refusesASessionWithNoAudio() throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(throws: AudioMixError.self) {
            try AudioMixer.mix(
                sessionDirectory: directory, to: directory.appendingPathComponent("mixed.wav")
            )
        }
    }

    @Test func mixWithReportDistinguishesEmptySilentLowVolumeAndAudibleSystemTracks() throws {
        // Empty header-only system.wav
        do {
            let directory = try scratchDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            try write(tone: 0.3, frames: 48_000, to: directory.appendingPathComponent("microphone.wav"))
            let emptySystem = try PCMWriter(url: directory.appendingPathComponent("system.wav"))
            try emptySystem.close()

            let report = try AudioMixer.mixWithReport(
                sessionDirectory: directory, to: directory.appendingPathComponent("mixed.wav")
            )
            #expect(report.microphone?.isSilent == false)
            #expect(report.system?.isEmpty == true)
            #expect(report.system?.isSilent == true)
        }

        // Zero-filled system.wav
        do {
            let directory = try scratchDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            try write(tone: 0.3, frames: 48_000, to: directory.appendingPathComponent("microphone.wav"))
            try write(tone: 0.0, frames: 48_000, to: directory.appendingPathComponent("system.wav"))

            let report = try AudioMixer.mixWithReport(
                sessionDirectory: directory, to: directory.appendingPathComponent("mixed.wav")
            )
            #expect(report.microphone?.isSilent == false)
            #expect(report.system?.isEmpty == false)
            #expect(report.system?.frames == 48_000)
            #expect(report.system?.isSilent == true)
        }

        // Low-volume audible system.wav (~-54 dBFS)
        do {
            let directory = try scratchDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            try write(tone: 0.3, frames: 48_000, to: directory.appendingPathComponent("microphone.wav"))
            try write(tone: 0.002, frames: 48_000, to: directory.appendingPathComponent("system.wav"))

            let report = try AudioMixer.mixWithReport(
                sessionDirectory: directory, to: directory.appendingPathComponent("mixed.wav")
            )
            #expect(report.system?.isSilent == false)
            #expect((report.system?.peak ?? 0) >= 0.0015)
        }

        // Microphone-only session (no system.wav on disk)
        do {
            let directory = try scratchDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            try write(tone: 0.3, frames: 48_000, to: directory.appendingPathComponent("microphone.wav"))

            let report = try AudioMixer.mixWithReport(
                sessionDirectory: directory, to: directory.appendingPathComponent("mixed.wav")
            )
            #expect(report.microphone?.isSilent == false)
            #expect(report.system == nil)
        }
    }

    private func write(tone: Float, frames: AVAudioFrameCount, to url: URL) throws {
        let writer = try PCMWriter(url: url)
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: Double(captureRate), channels: 1, interleaved: false
        )!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for index in 0..<Int(frames) { buffer.floatChannelData![0][index] = tone }
        _ = try writer.append(buffer, at: 0)
        try writer.close()
    }
}

@Suite struct AudioDecoderTests {
    /// Import decodes to the 16 kHz mono float32 stream MOSS expects, whatever the
    /// source rate and channel count were.
    @Test func decodesToSixteenKilohertzMono() async throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.wav")
        // Scoped so the writer is released and the file finalized before it is read.
        do {
            let file = try AVAudioFile(
                forWriting: source,
                settings: [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44100.0,
                    AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                ]
            )
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 44100)!
            buffer.frameLength = 44100
            for channel in 0..<2 {
                for index in 0..<44100 {
                    buffer.floatChannelData![channel][index] = sin(Float(index) * 0.05) * 0.5
                }
            }
            try file.write(from: buffer)
        }

        let decoded = try await AudioDecoder.decode(source, to: directory.appendingPathComponent("out.f32"))
        #expect(abs(decoded.duration - 1.0) < 0.05)
        #expect(abs(decoded.frames - AudioDecoder.sampleRate) < 800)
        #expect(decoded.peak > 0.4 && decoded.peak <= 1.0)
        let bytes = try Data(contentsOf: decoded.pcmURL)
        #expect(bytes.count == decoded.frames * MemoryLayout<Float>.size)
    }

    @Test func rejectsAFileWithoutAudio() async throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("notes.txt")
        try Data("not audio".utf8).write(to: source)
        await #expect(throws: SpeechError.self) {
            try await AudioDecoder.decode(source, to: directory.appendingPathComponent("out.f32"))
        }
    }
}

@Suite struct VideoMuxerTests {
    /// Finishing a recording copies the captured H.264 frames and interleaves the mixed
    /// meeting audio, so the saved movie plays with sound.
    @Test func combinesCapturedVideoWithTheMixedAudio() async throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let screen = directory.appendingPathComponent("screen.mp4")
        try await writeSilentVideo(to: screen, seconds: 2)
        let audio = directory.appendingPathComponent("mixed.wav")
        try writeTone(to: audio, seconds: 2)

        let destination = directory.appendingPathComponent("meeting.mp4")
        try await VideoMuxer.mux(screen: screen, audio: audio, to: destination)

        let asset = AVURLAsset(url: destination)
        let video = try await asset.loadTracks(withMediaType: .video)
        let sound = try await asset.loadTracks(withMediaType: .audio)
        #expect(video.count == 1)
        #expect(sound.count == 1)
        let duration = try await asset.load(.duration).seconds
        #expect(duration > 1.5 && duration < 3.0)
        // The video is copied, not re-encoded, so it keeps its original dimensions.
        let size = try await video[0].load(.naturalSize)
        #expect(size == CGSize(width: 320, height: 240))
    }

    @Test func refusesAScreenFileWithoutVideo() async throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let audio = directory.appendingPathComponent("mixed.wav")
        try writeTone(to: audio, seconds: 1)
        await #expect(throws: Error.self) {
            try await VideoMuxer.mux(
                screen: audio, audio: audio, to: directory.appendingPathComponent("out.mp4")
            )
        }
    }

    private func writeSilentVideo(to url: URL, seconds: Int) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 320,
            AVVideoHeightKey: 240,
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<(seconds * 15) {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, 320, 240, kCVPixelFormatType_32BGRA, nil, &buffer)
            guard let buffer else { continue }
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), Int32(frame % 255), CVPixelBufferGetDataSize(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 15))
        }
        input.markAsFinished()
        await writer.finishWriting()
    }

    private func writeTone(to url: URL, seconds: Int) throws {
        let writer = try PCMWriter(url: url)
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: Double(captureRate), channels: 1, interleaved: false
        )!
        let frames = AVAudioFrameCount(captureRate * seconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for index in 0..<Int(frames) {
            buffer.floatChannelData![0][index] = sin(Float(index) * 0.05) * 0.4
        }
        _ = try writer.append(buffer, at: 0)
        try writer.close()
    }
}
