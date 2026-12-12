import AVFoundation
import CoreAudio
import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit

public struct CaptureOptions: Codable, Hashable, Sendable {
    public var title: String
    public var language: String
    public var speakerCount: Int?
    public var microphoneID: String
    public var displayID: UInt32?
    public var systemAudio: Bool
    /// Automatically capture system audio whenever the Mac's default output is headphones
    /// (wired, USB, or Bluetooth), even when `systemAudio` is off.
    public var autoSystemAudioForHeadphones: Bool
    public var screenVideo: Bool
    /// True when nobody named the recording, so its summary may give it a better title.
    public var automaticTitle: Bool

    enum CodingKeys: String, CodingKey {
        case title, language
        case speakerCount = "speaker_count"
        case microphoneID = "microphone_id"
        case displayID = "display_id"
        case systemAudio = "system_audio"
        case autoSystemAudioForHeadphones = "auto_system_audio_for_headphones"
        case screenVideo = "screen_video"
        case automaticTitle = "automatic_title"
    }

    public init(
        title: String, language: String = "auto", speakerCount: Int? = nil, microphoneID: String = "",
        displayID: UInt32? = nil, systemAudio: Bool = false,
        autoSystemAudioForHeadphones: Bool = true, screenVideo: Bool = false,
        automaticTitle: Bool = false
    ) {
        self.title = title
        self.language = language
        self.speakerCount = speakerCount
        self.microphoneID = microphoneID
        self.displayID = displayID
        self.systemAudio = systemAudio
        self.autoSystemAudioForHeadphones = autoSystemAudioForHeadphones
        self.screenVideo = screenVideo
        self.automaticTitle = automaticTitle
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        title = try values.decode(String.self, forKey: .title)
        language = try values.decode(String.self, forKey: .language)
        speakerCount = try values.decodeIfPresent(Int.self, forKey: .speakerCount)
        microphoneID = try values.decode(String.self, forKey: .microphoneID)
        displayID = try values.decodeIfPresent(UInt32.self, forKey: .displayID)
        systemAudio = try values.decode(Bool.self, forKey: .systemAudio)
        autoSystemAudioForHeadphones =
            try values.decodeIfPresent(Bool.self, forKey: .autoSystemAudioForHeadphones) ?? true
        screenVideo = try values.decode(Bool.self, forKey: .screenVideo)
        // Sessions interrupted before this field existed were always named by the user.
        automaticTitle = try values.decodeIfPresent(Bool.self, forKey: .automaticTitle) ?? false
    }

    /// The placeholder a recording carries until its summary suggests something better.
    public static func defaultTitle(for date: Date = Date()) -> String {
        "Meeting · " + date.formatted(.dateTime.month(.abbreviated).day())
    }
}

public enum CaptureState: String, Codable, Sendable {
    case starting, recording, paused, stopping, stopped

    public var isActive: Bool { self != .stopped }
}

public struct CaptureLevel: Codable, Hashable, Sendable {
    public var rms: Double
    public var peak: Double
    public static let silent = CaptureLevel(rms: 0, peak: 0)
}

public enum CaptureEvent: Sendable {
    case state(CaptureState, elapsed: Double, error: String?)
    case levels(microphone: CaptureLevel?, system: CaptureLevel?, elapsed: Double)
    case systemAudio(status: SystemAudioStatus, warning: String?)
}

func captureHostTime() -> Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

/// Observes Core Audio default output device changes and active output format/sample-rate
/// transitions (such as connecting wired/USB/Bluetooth headphones or switching between A2DP
/// and HFP). All callbacks run on the caller's serial queue.
private final class AudioOutputRouteMonitor: @unchecked Sendable {
    private let queue: DispatchQueue
    private let onChange: () -> Void
    private var defaultOutputListener: AudioObjectPropertyListenerBlock?
    private var watchedDevice: AudioObjectID = kAudioObjectUnknown
    private var deviceListeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var running = false

    init(queue: DispatchQueue, onChange: @escaping () -> Void) {
        self.queue = queue
        self.onChange = onChange
    }

    func start() {
        guard !running else { return }
        running = true
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.running else { return }
            self.watchCurrentDefaultOutput()
            self.onChange()
        }
        if AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, queue, listener
        ) == noErr {
            defaultOutputListener = listener
        }
        watchCurrentDefaultOutput()
    }

    func stop() {
        guard running else { return }
        running = false
        if let listener = defaultOutputListener {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &address, queue, listener
            )
            defaultOutputListener = nil
        }
        clearDeviceListeners()
    }

    private func watchCurrentDefaultOutput() {
        let device = Self.defaultOutputDeviceID()
        guard device != watchedDevice else { return }
        clearDeviceListeners()
        guard device != kAudioObjectUnknown else { return }
        watchedDevice = device
        let addresses = [
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDataSource,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            ),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyNominalSampleRate,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            ),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreamConfiguration,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            ),
        ]
        for var address in addresses {
            let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self, self.running else { return }
                self.onChange()
            }
            if AudioObjectAddPropertyListenerBlock(device, &address, queue, listener) == noErr {
                deviceListeners.append((address, listener))
            }
        }
    }

    private func clearDeviceListeners() {
        if watchedDevice != kAudioObjectUnknown {
            for (var address, listener) in deviceListeners {
                AudioObjectRemovePropertyListenerBlock(watchedDevice, &address, queue, listener)
            }
        }
        deviceListeners = []
        watchedDevice = kAudioObjectUnknown
    }

    private static func defaultOutputDeviceID() -> AudioObjectID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device
        ) == noErr else {
            return AudioObjectID(kAudioObjectUnknown)
        }
        return device
    }
}

/// In-process capture of the selected microphone (via `AVCaptureSession`), optional system
/// audio (via stereo `ScreenCaptureKit`), and optional screen video, all serialized on `queue`.
/// Isolating microphone capture from `SCStream` prevents headset/Bluetooth profile switches from
/// silencing system audio, and a Core Audio route monitor rebinds `SCStream` across output switches.
@available(macOS 15.0, *)
public final class CaptureSession: NSObject, SCStreamOutput, SCStreamDelegate,
    AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable
{
    public let options: CaptureOptions
    public let directory: URL
    public let events: AsyncStream<CaptureEvent>

    private let queue = DispatchQueue(label: "stillnote.capture")
    private let continuation: AsyncStream<CaptureEvent>.Continuation
    private var micSession: AVCaptureSession?
    private var micErrorObserver: NSObjectProtocol?
    private var stream: SCStream?
    private var streamFilter: SCContentFilter?
    private var streamConfig: SCStreamConfiguration?
    private var routeMonitor: AudioOutputRouteMonitor?
    private var routeReconfigureWorkItem: DispatchWorkItem?
    private var reconfigureTask: Task<Void, Never>?
    private var streamGeneration = 0
    private var reconfiguringStream = false
    private var pendingStreamReconfigure = false
    private var reconfigureRetryCount = 0
    private var systemAudioEngaged = false
    private var systemAudioHadActiveStream = false
    private var systemAudioActiveSeconds = 0.0
    private var lastTickHostTime: Double?
    private var systemAudioLostWarning: String?
    private var timeline = CaptureTimeline(start: 0)
    private var micTimestamps = CaptureTimestampMapper()
    private var systemTimestamps = CaptureTimestampMapper()
    private var systemHealth: SystemAudioHealthTracker
    private let outputIsHeadphones: @Sendable () -> Bool
    private var lastReportedSystemStatus: SystemAudioStatus?
    private var lastReportedSystemWarning: String?
    private var microphone: PCMWriter?
    private var system: PCMWriter?
    private var video: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var timer: DispatchSourceTimer?
    private var stopping = false
    private var stopped = false
    private var failure: String?
    private var lastMic = 0.0
    private var lastSystem = 0.0
    private var microphoneLevel: CaptureLevel?
    private var systemLevel: CaptureLevel?
    private var lastVideoPTS = CMTime.invalid
    private var finished: [CheckedContinuation<Void, Never>] = []

    public init(options: CaptureOptions, directory: URL) {
        self.options = options
        self.directory = directory
        self.systemHealth = SystemAudioHealthTracker(enabled: options.systemAudio)
        self.outputIsHeadphones = { CaptureDeviceCatalog.defaultOutputDevice()?.isHeadphones ?? false }
        var sink: AsyncStream<CaptureEvent>.Continuation!
        events = AsyncStream(bufferingPolicy: .bufferingNewest(32)) { sink = $0 }
        continuation = sink
        super.init()
    }

    // MARK: - Lifecycle

    private func shouldCaptureSystemAudioNow() -> Bool {
        options.systemAudio || (options.autoSystemAudioForHeadphones && outputIsHeadphones())
    }

    private func buildScreenCaptureSpec(capturesAudio: Bool) async throws -> (SCContentFilter, SCStreamConfiguration) {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let displayID = options.displayID ?? CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw CaptureError.message("The selected display is disconnected. Refresh the device list and retry.")
        }
        let screen = options.screenVideo
        let config = SCStreamConfiguration()
        // Keep microphone capture out of SCStream so headset/Bluetooth mic activation
        // cannot stall or silence the system audio tap.
        config.captureMicrophone = false
        config.capturesAudio = capturesAudio
        config.sampleRate = captureRate
        // Request ScreenCaptureKit's native stereo mixdown and normalize to mono in PCMWriter.
        config.channelCount = 2
        config.excludesCurrentProcessAudio = true
        // Audio-only mode never installs a screen output or writes screen frames.
        let scale = min(1, 1920.0 / Double(display.width))
        config.width = screen ? max(2, Int(Double(display.width) * scale) / 2 * 2) : 2
        config.height = screen ? max(2, Int(Double(display.height) * scale) / 2 * 2) : 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: screen ? 15 : 1)
        config.showsCursor = screen
        config.queueDepth = 5
        return (SCContentFilter(display: display, excludingWindows: []), config)
    }

    public func start() async throws {
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            throw CaptureError.message(
                "Allow microphone access for Stillnote in System Settings → Privacy & Security → Microphone, then retry."
            )
        }
        let micDevice = try resolveMicrophone()
        let captureSystemAtStart = shouldCaptureSystemAudioNow()
        let needsSCStream = captureSystemAtStart || options.screenVideo
        var resolvedFilter: SCContentFilter?
        var resolvedConfig: SCStreamConfiguration?
        if needsSCStream {
            // Enumeration and start deliberately happen only after the user starts a recording.
            let spec = try await buildScreenCaptureSpec(capturesAudio: captureSystemAtStart)
            resolvedFilter = spec.0
            resolvedConfig = spec.1
        }

        let builtMicSession = try makeMicrophoneSession(for: micDevice)
        do {
            microphone = try PCMWriter(url: directory.appendingPathComponent("microphone.wav"))
            if captureSystemAtStart {
                system = try PCMWriter(url: directory.appendingPathComponent("system.wav"))
            }
            if options.screenVideo, let config = resolvedConfig {
                try startVideoWriter(width: config.width, height: config.height)
            }

            let builtStream: SCStream?
            if let filter = resolvedFilter, let config = resolvedConfig {
                builtStream = try makeScreenCaptureStream(
                    filter: filter, config: config, capturesAudio: captureSystemAtStart
                )
            } else {
                builtStream = nil
            }

            let startTime = captureHostTime()
            queue.sync {
                self.streamFilter = resolvedFilter
                self.streamConfig = resolvedConfig
                self.stream = builtStream
                self.micSession = builtMicSession
                self.systemAudioEngaged = captureSystemAtStart
                self.systemAudioHadActiveStream = captureSystemAtStart
                self.systemAudioActiveSeconds = 0
                self.lastTickHostTime = startTime
                self.systemHealth = SystemAudioHealthTracker(enabled: captureSystemAtStart)
                self.timeline = CaptureTimeline(start: startTime)
                self.micTimestamps = CaptureTimestampMapper()
                self.systemTimestamps = CaptureTimestampMapper()
                self.lastMic = startTime
                self.lastSystem = startTime
                self.micErrorObserver = NotificationCenter.default.addObserver(
                    forName: AVCaptureSession.runtimeErrorNotification, object: builtMicSession, queue: nil
                ) { [weak self] notification in
                    let error = notification.userInfo?[AVCaptureSessionErrorKey] as? NSError
                    let detail = error?.localizedDescription ?? "Unknown microphone error"
                    self?.queue.async {
                        guard let self, !self.stopping else { return }
                        self.failure = "Microphone capture stopped: \(detail)"
                        self.finish()
                    }
                }
            }

            builtMicSession.startRunning()
            if let builtStream {
                try await builtStream.startCapture()
            }
        } catch {
            builtMicSession.stopRunning()
            cleanupFailedStart()
            throw error
        }

        queue.async {
            guard !self.stopping else { return }
            let now = captureHostTime()
            self.lastMic = now
            self.lastSystem = now
            self.lastTickHostTime = now
            if self.options.systemAudio || self.options.autoSystemAudioForHeadphones {
                let monitor = AudioOutputRouteMonitor(queue: self.queue) { [weak self] in
                    guard let self else { return }
                    self.reconfigureRetryCount = 0
                    self.scheduleSystemStreamReconfigure()
                }
                monitor.start()
                self.routeMonitor = monitor
            }
            self.emitState(.recording)
            self.emitSystemAudioStatusIfChanged()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(200))
            timer.setEventHandler { [weak self] in self?.tick() }
            self.timer = timer
            timer.resume()
        }
    }

    private func resolveMicrophone() throws -> AVCaptureDevice {
        if options.microphoneID.isEmpty {
            guard let fallback = AVCaptureDevice.default(for: .audio) else {
                throw CaptureError.message("No microphone is available. Connect an input and retry.")
            }
            return fallback
        }
        let devices = CaptureDeviceCatalog.microphones()
        guard devices.contains(where: { $0.id == options.microphoneID }),
              let selected = AVCaptureDevice(uniqueID: options.microphoneID)
        else {
            throw CaptureError.message(
                "The selected microphone is disconnected. Choose an available input and retry."
            )
        }
        return selected
    }

    private func makeMicrophoneSession(for device: AVCaptureDevice) throws -> AVCaptureSession {
        let session = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            throw CaptureError.message("Could not open the selected microphone.")
        }
        session.addInput(input)
        let output = AVCaptureAudioDataOutput()
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else {
            throw CaptureError.message("Could not configure microphone capture.")
        }
        session.addOutput(output)
        return session
    }

    private func makeScreenCaptureStream(
        filter: SCContentFilter, config: SCStreamConfiguration, capturesAudio: Bool
    ) throws -> SCStream {
        let capture = SCStream(filter: filter, configuration: config, delegate: self)
        if capturesAudio { try capture.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue) }
        if options.screenVideo { try capture.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue) }
        return capture
    }

    private func cleanupFailedStart() {
        queue.sync {
            if let observer = micErrorObserver {
                NotificationCenter.default.removeObserver(observer)
                micErrorObserver = nil
            }
            routeMonitor?.stop()
            routeMonitor = nil
            stream = nil
            micSession = nil
            try? microphone?.close()
            try? system?.close()
            microphone = nil
            system = nil
            video?.cancelWriting()
            video = nil
            videoInput = nil
        }
    }

    private func startVideoWriter(width: Int, height: Int) throws {
        let writer = try AVAssetWriter(
            outputURL: directory.appendingPathComponent("screen.mp4"), fileType: .mp4
        )
        // Fragmented output permits recovery of completed fragments after an interruption.
        writer.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
        // Keep decode and presentation order aligned across removed pauses. Reordered
        // H.264 frames can prevent fragmented MP4 finalization.
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 2_000_000,
                AVVideoMaxKeyFrameIntervalKey: 30,
                AVVideoAllowFrameReorderingKey: false,
            ],
        ])
        input.expectsMediaDataInRealTime = true
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? CaptureError.message("Could not start saving screen video.")
        }
        writer.startSession(atSourceTime: .zero)
        video = writer
        videoInput = input
    }

    public func pause() {
        queue.async {
            guard !self.stopping, self.timeline.pausedAt == nil else { return }
            self.timeline.pause(at: captureHostTime())
            self.emitState(.paused)
        }
    }

    public func resume() {
        queue.async {
            guard !self.stopping, self.timeline.pausedAt != nil else { return }
            let now = captureHostTime()
            self.timeline.resume(at: now)
            self.lastMic = now
            self.lastSystem = now
            self.emitState(.recording)
        }
    }

    /// Stops capture, flushes both WAVs, finalizes any screen video, and returns once
    /// every file on disk is complete.
    public func stop() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                if self.stopped {
                    continuation.resume()
                    return
                }
                self.finished.append(continuation)
                self.finish()
            }
        }
    }

    public var elapsed: Double { timeline.seconds(at: captureHostTime()) }

    // MARK: - Output route recovery

    /// Debounces rapid Core Audio device/format updates (such as plugging in headphones or
    /// Bluetooth A2DP ↔ HFP transitions) before engaging, stopping, or rebinding `SCStream`.
    private func scheduleSystemStreamReconfigure(delay: DispatchTimeInterval = .milliseconds(400)) {
        guard !stopping, options.systemAudio || options.autoSystemAudioForHeadphones else { return }
        routeReconfigureWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.reconfigureSystemStream()
        }
        routeReconfigureWorkItem = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func reconfigureSystemStream() {
        guard !stopping, options.systemAudio || options.autoSystemAudioForHeadphones else { return }
        let wantSystemAudio = shouldCaptureSystemAudioNow()
        // Ignore speaker-only Core Audio notifications when system audio is neither running nor wanted.
        guard wantSystemAudio || systemAudioEngaged else { return }
        if reconfiguringStream {
            pendingStreamReconfigure = true
            return
        }
        reconfiguringStream = true
        pendingStreamReconfigure = false
        streamGeneration += 1
        let generation = streamGeneration
        let previous = stream
        stream = nil
        systemTimestamps.reset()

        let hadActiveSystemStream = systemAudioHadActiveStream
        if wantSystemAudio {
            if system == nil {
                do {
                    system = try PCMWriter(url: directory.appendingPathComponent("system.wav"))
                } catch {
                    reconfiguringStream = false
                    failure = error.localizedDescription
                    finish()
                    return
                }
            }
            systemAudioEngaged = true
            systemAudioLostWarning = nil
            systemHealth.setEnabled(true)
            emitSystemAudioStatusIfChanged()
        } else {
            systemAudioEngaged = false
            systemAudioLostWarning = nil
            systemLevel = .silent
            systemHealth.setEnabled(false)
            emitSystemAudioStatusIfChanged()
        }

        let needsStream = wantSystemAudio || options.screenVideo
        let cachedFilter = streamFilter
        let cachedConfig = streamConfig

        reconfigureTask = Task { [weak self] in
            try? await previous?.stopCapture()
            guard let self else { return }
            let shouldContinue = self.queue.sync {
                !self.stopping && self.streamGeneration == generation && !Task.isCancelled
            }
            guard shouldContinue else { return }
            guard needsStream else {
                self.queue.async {
                    guard self.streamGeneration == generation else { return }
                    self.reconfiguringStream = false
                    self.reconfigureTask = nil
                    self.reconfigureRetryCount = 0
                    if self.pendingStreamReconfigure {
                        self.pendingStreamReconfigure = false
                        self.reconfigureSystemStream()
                    }
                }
                return
            }
            do {
                let filter: SCContentFilter
                let config: SCStreamConfiguration
                if let cachedFilter, let cachedConfig {
                    cachedConfig.capturesAudio = wantSystemAudio
                    filter = cachedFilter
                    config = cachedConfig
                } else {
                    let spec = try await self.buildScreenCaptureSpec(capturesAudio: wantSystemAudio)
                    filter = spec.0
                    config = spec.1
                }
                let replacement = try self.makeScreenCaptureStream(
                    filter: filter, config: config, capturesAudio: wantSystemAudio
                )
                try await replacement.startCapture()
                let adopted = self.queue.sync { () -> Bool in
                    guard !self.stopping, self.streamGeneration == generation, !Task.isCancelled else {
                        return false
                    }
                    self.streamFilter = filter
                    self.streamConfig = config
                    self.stream = replacement
                    if wantSystemAudio { self.systemAudioHadActiveStream = true }
                    self.reconfiguringStream = false
                    self.reconfigureTask = nil
                    self.reconfigureRetryCount = 0
                    self.lastSystem = captureHostTime()
                    if self.pendingStreamReconfigure {
                        self.pendingStreamReconfigure = false
                        self.reconfigureSystemStream()
                    }
                    return true
                }
                if !adopted {
                    try? await replacement.stopCapture()
                }
            } catch {
                self.queue.async {
                    guard self.streamGeneration == generation else { return }
                    self.reconfiguringStream = false
                    self.reconfigureTask = nil
                    guard !self.stopping else { return }
                    if self.reconfigureRetryCount < 1 {
                        self.reconfigureRetryCount += 1
                        self.scheduleSystemStreamReconfigure(delay: .seconds(1))
                    } else if self.options.screenVideo {
                        self.failure = "Native capture stopped after an audio output change: \(error.localizedDescription)"
                        self.finish()
                    } else {
                        self.systemAudioLostWarning = hadActiveSystemStream
                            ? SystemAudioWarning.lostAfterRouteChangeMessage
                            : SystemAudioWarning.headphoneStartFailedMessage
                        self.emitSystemAudioStatusIfChanged()
                    }
                }
            }
        }
    }

    // MARK: - Events

    private func emitState(_ state: CaptureState) {
        continuation.yield(.state(state, elapsed: timeline.seconds(at: captureHostTime()), error: failure))
    }

    private func emitSystemAudioStatusIfChanged() {
        let status: SystemAudioStatus
        let warning: String?
        if let lostWarning = systemAudioLostWarning {
            status = .silent
            warning = lostWarning
        } else {
            status = systemHealth.status(elapsedActiveSeconds: systemAudioActiveSeconds)
            warning = systemHealth.liveWarning(elapsedActiveSeconds: systemAudioActiveSeconds)
        }
        guard status != lastReportedSystemStatus || warning != lastReportedSystemWarning else { return }
        lastReportedSystemStatus = status
        lastReportedSystemWarning = warning
        continuation.yield(.systemAudio(status: status, warning: warning))
    }

    private func tick() {
        guard !stopping else { return }
        let now = captureHostTime()
        let elapsed = timeline.seconds(at: now)
        if timeline.pausedAt == nil, systemAudioEngaged {
            let delta = max(0, min(1.0, now - (lastTickHostTime ?? now)))
            systemAudioActiveSeconds += delta
        }
        lastTickHostTime = now
        if timeline.pausedAt != nil || now - lastMic > 0.6 { microphoneLevel = .silent }
        if timeline.pausedAt != nil || !systemAudioEngaged || now - lastSystem > 0.6 { systemLevel = .silent }
        continuation.yield(
            .levels(microphone: microphoneLevel, system: systemLevel, elapsed: elapsed)
        )
        if timeline.pausedAt == nil {
            emitSystemAudioStatusIfChanged()
        }
        if timeline.pausedAt == nil, now - lastMic > 8 {
            failure = "Microphone input stopped. The captured audio is available to save. "
                + "Reconnect your microphone before recording again."
            finish()
        } else if elapsed >= Validation.maxRecordingSeconds {
            failure = "The 90-minute recording limit was reached. Save this recording and start another."
            finish()
        }
    }

    // MARK: - Microphone (AVCaptureAudioDataOutputSampleBufferDelegate)

    public func captureOutput(
        _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection
    ) {
        guard !stopping, timeline.pausedAt == nil, sampleBuffer.isValid, CMSampleBufferDataIsReady(sampleBuffer) else {
            return
        }
        let hostNow = captureHostTime()
        let rawPTS = sampleBuffer.presentationTimeStamp
        let hostPTS: Double
        if let clock = connection.inputPorts.first?.clock ?? micSession?.synchronizationClock {
            hostPTS = CMSyncConvertTime(rawPTS, from: clock, to: CMClockGetHostTimeClock()).seconds
        } else {
            hostPTS = rawPTS.seconds
        }
        guard let seconds = micTimestamps.seconds(for: hostPTS, hostNow: hostNow, timeline: timeline) else {
            return
        }
        guard seconds < Validation.maxRecordingSeconds + 2 else {
            failure = "Capture timestamps became invalid. Save the captured audio and retry."
            finish()
            return
        }
        do {
            guard let buffer = try audioPCMBuffer(from: sampleBuffer) else { return }
            let meter = try microphone?.append(buffer, at: seconds) ?? (0, 0)
            microphoneLevel = CaptureLevel(rms: meter.0, peak: meter.1)
            lastMic = hostNow
        } catch {
            failure = error.localizedDescription
            finish()
        }
    }

    // MARK: - System audio & screen video (SCStream)

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async {
            guard stream === self.stream, !self.stopping, !self.reconfiguringStream else { return }
            if self.systemAudioEngaged && !self.options.screenVideo && self.reconfigureRetryCount < 1 {
                self.reconfigureRetryCount += 1
                self.scheduleSystemStreamReconfigure(delay: .milliseconds(400))
                return
            }
            self.failure = "Native capture stopped: \(error.localizedDescription)"
            self.finish()
        }
    }

    public func stream(
        _ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType
    ) {
        guard stream === self.stream, !stopping, timeline.pausedAt == nil,
              sample.isValid, CMSampleBufferDataIsReady(sample)
        else {
            return
        }
        let hostNow = captureHostTime()
        do {
            if type == .screen {
                // Reject buffers queued before resume, so paused frames cannot overwrite earlier ones.
                guard timeline.accepts(sample.presentationTimeStamp.seconds) else { return }
                let seconds = timeline.seconds(at: sample.presentationTimeStamp.seconds)
                guard seconds < Validation.maxRecordingSeconds + 2 else {
                    failure = "Capture timestamps became invalid. Save the captured audio and retry."
                    finish()
                    return
                }
                try appendVideo(sample, at: seconds)
            } else if type == .audio {
                guard let seconds = systemTimestamps.seconds(
                    for: sample.presentationTimeStamp.seconds, hostNow: hostNow, timeline: timeline
                ) else { return }
                guard seconds < Validation.maxRecordingSeconds + 2 else {
                    failure = "Capture timestamps became invalid. Save the captured audio and retry."
                    finish()
                    return
                }
                guard let buffer = try audioPCMBuffer(from: sample) else { return }
                let meter = try system?.append(buffer, at: seconds) ?? (0, 0)
                let level = CaptureLevel(rms: meter.0, peak: meter.1)
                systemLevel = level
                lastSystem = hostNow
                systemHealth.record(peak: level.peak)
                emitSystemAudioStatusIfChanged()
            }
        } catch {
            failure = error.localizedDescription
            finish()
        }
    }

    private func appendVideo(_ sample: CMSampleBuffer, at seconds: Double) throws {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
            as? [[SCStreamFrameInfo: Any]],
            attachments.first?[.status] as? Int == SCFrameStatus.complete.rawValue,
            let input = videoInput, input.isReadyForMoreMediaData
        else { return }
        let pts = CMTime(seconds: seconds, preferredTimescale: 60000)
        guard !lastVideoPTS.isValid || pts > lastVideoPTS else { return }
        var timing = CMSampleTimingInfo(
            duration: sample.duration, presentationTimeStamp: pts, decodeTimeStamp: .invalid
        )
        var shifted: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault, sampleBuffer: sample, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleBufferOut: &shifted
        ) == noErr, let shifted, input.append(shifted) else {
            throw video?.error
                ?? CaptureError.message("Screen video could not be written. The audio captured so far can be saved.")
        }
        lastVideoPTS = pts
    }

    // MARK: - Finalization

    private func finish() {
        guard !stopping else { return }
        stopping = true
        streamGeneration += 1
        routeReconfigureWorkItem?.cancel()
        routeReconfigureWorkItem = nil
        routeMonitor?.stop()
        routeMonitor = nil
        if let observer = micErrorObserver {
            NotificationCenter.default.removeObserver(observer)
            micErrorObserver = nil
        }
        timer?.cancel()
        timeline.pause(at: captureHostTime())
        emitState(.stopping)
        let capture = stream
        let mic = micSession
        let inFlightReconfigure = reconfigureTask
        stream = nil
        micSession = nil
        reconfigureTask = nil
        reconfiguringStream = false
        pendingStreamReconfigure = false
        inFlightReconfigure?.cancel()
        Task {
            mic?.stopRunning()
            await inFlightReconfigure?.value
            try? await capture?.stopCapture()
            self.queue.async { self.finalizeFiles() }
        }
    }

    private func finalizeFiles() {
        do {
            try microphone?.close()
            try system?.close()
        } catch {
            failure = "Could not flush the recording to disk: \(error.localizedDescription)"
        }
        let complete = { [self] in
            if let video, video.status == .failed, failure == nil {
                failure = "Screen video could not be finalized: "
                    + "\(video.error?.localizedDescription ?? "Unknown error"). Your audio can still be saved."
            }
            stopped = true
            emitState(.stopped)
            continuation.finish()
            let waiters = finished
            finished.removeAll()
            for waiter in waiters { waiter.resume() }
            stream = nil
            micSession = nil
        }
        if let writer = video, writer.status == .writing {
            writer.endSession(
                atSourceTime: CMTime(
                    seconds: timeline.seconds(at: captureHostTime()), preferredTimescale: 60000
                )
            )
            videoInput?.markAsFinished()
            writer.finishWriting { self.queue.async(execute: complete) }
        } else {
            complete()
        }
    }

    func simulateInternalStopForTesting() throws {
        try queue.sync {
            timeline = CaptureTimeline(start: captureHostTime())
            microphone = try PCMWriter(url: directory.appendingPathComponent("microphone.wav"))
            if options.screenVideo { try startVideoWriter(width: 320, height: 240) }
            failure = "Simulated internal stop"
            finish()
        }
    }

    func simulateInFlightReconfigureForTesting(_ work: @escaping @Sendable () async -> Void) throws {
        try queue.sync {
            timeline = CaptureTimeline(start: captureHostTime())
            microphone = try PCMWriter(url: directory.appendingPathComponent("microphone.wav"))
            reconfiguringStream = true
            reconfigureTask = Task {
                await work()
            }
        }
    }
}
