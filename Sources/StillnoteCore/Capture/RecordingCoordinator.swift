import AVFoundation
import Foundation
import Observation

public struct RecordingSessionState: Codable, Hashable, Sendable {
    public var id: String
    public var status: CaptureState
    public var elapsed: Double
    public var error: String?
    /// Nonfatal warning persisted across interruptions (such as lost system audio after a route switch).
    public var captureWarning: String? = nil
    /// True if system audio capture was engaged at any point (explicitly or automatically for headphones).
    public var systemAudioActivated: Bool = false
    public var options: CaptureOptions
    /// When capture began. Sessions written before this field existed decode as nil.
    public var startedAt: String? = nil
    public var notes: String = ""
    public var contextLinks: [ContextLink] = []

    enum CodingKeys: String, CodingKey {
        case id, status, elapsed, error, captureWarning, systemAudioActivated, options, startedAt, notes, contextLinks
    }

    public init(
        id: String, status: CaptureState, elapsed: Double, error: String? = nil,
        captureWarning: String? = nil, systemAudioActivated: Bool = false,
        options: CaptureOptions, startedAt: String? = nil,
        notes: String = "", contextLinks: [ContextLink] = []
    ) {
        self.id = id
        self.status = status
        self.elapsed = elapsed
        self.error = error
        self.captureWarning = captureWarning
        self.systemAudioActivated = systemAudioActivated
        self.options = options
        self.startedAt = startedAt
        self.notes = notes
        self.contextLinks = contextLinks
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        status = try values.decode(CaptureState.self, forKey: .status)
        elapsed = try values.decode(Double.self, forKey: .elapsed)
        error = try values.decodeIfPresent(String.self, forKey: .error)
        captureWarning = try values.decodeIfPresent(String.self, forKey: .captureWarning)
        systemAudioActivated = try values.decodeIfPresent(Bool.self, forKey: .systemAudioActivated) ?? false
        options = try values.decode(CaptureOptions.self, forKey: .options)
        startedAt = try values.decodeIfPresent(String.self, forKey: .startedAt)
        notes = try values.decodeIfPresent(String.self, forKey: .notes) ?? ""
        contextLinks = try values.decodeIfPresent([ContextLink].self, forKey: .contextLinks) ?? []
    }
}

/// What a coordinator needs to trim silence from a saved recording. Passing `nil` to
/// `finish` keeps the whole capture, which is also what happens when the detector is
/// unavailable or fails.
public struct RecordingCleanup: Sendable {
    public let settings: AudioCleanupSettings
    public let detector: SpeechActivityService

    public init(settings: AudioCleanupSettings, detector: SpeechActivityService) {
        self.settings = settings
        self.detector = detector
    }
}

public enum RecordingError: LocalizedError {
    case message(String)
    public var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

/// Owns at most one capture session: its files on disk, its live state, and the
/// save/discard transition into a stored meeting. A session that outlives the app is
/// recovered on the next launch so its audio can still be saved.
@MainActor
@Observable
public final class RecordingCoordinator {
    public private(set) var session: RecordingSessionState?
    public private(set) var microphoneLevel: CaptureLevel?
    public private(set) var systemLevel: CaptureLevel?
    public private(set) var systemAudioStatus: SystemAudioStatus = .disabled
    public private(set) var systemAudioWarning: String?
    /// When `session.elapsed` was last reported, so a clock can run smoothly between reports.
    @ObservationIgnored public private(set) var elapsedReportedAt = Date()

    private let store: Store
    private let paths: Paths
    private var capture: (any AnyObject)?
    private var eventTask: Task<Void, Never>?
    private var finishTask: Task<Meeting, Error>?
    private var discarding = false

    public init(store: Store, paths: Paths) {
        self.store = store
        self.paths = paths
    }

    /// The recorded time at `date`: the last reported time, plus the time since while recording.
    /// Reports arrive every 200 ms; the estimate never runs more than half a second ahead.
    public func liveElapsed(at date: Date) -> Double {
        guard let session else { return 0 }
        guard session.status == .recording else { return session.elapsed }
        return session.elapsed + min(0.5, max(0, date.timeIntervalSince(elapsedReportedAt)))
    }

    public var isRecoveredSession: Bool { session?.status == .stopped && capture == nil }
    public var isSaving: Bool { finishTask != nil }

    // MARK: - Recovery

    /// Adopts an interrupted session whose meeting was never created. Sessions whose
    /// meeting already exists were saved successfully and are removed.
    public func recover() async {
        guard session == nil else { return }
        let recordingsDirectory = paths.recordingsDirectory
        let candidates = await Task.detached {
            let directories = (try? FileManager.default.contentsOfDirectory(
                at: recordingsDirectory, includingPropertiesForKeys: nil
            )) ?? []
            return directories.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
                .compactMap { directory -> (URL, RecordingSessionState)? in
                    let descriptor = directory.appendingPathComponent("session.json")
                    guard let data = try? Data(contentsOf: descriptor),
                          let state = try? JSONDecoder().decode(RecordingSessionState.self, from: data),
                          state.id == directory.lastPathComponent else { return nil }
                    return (directory, state)
                }
        }.value
        for (directory, candidate) in candidates {
            // Recovery can suspend for disk I/O; do not replace a session started meanwhile.
            guard session == nil else { return }
            if await store.exists(candidate.id) {
                await Task.detached {
                    try? FileManager.default.removeItem(at: directory)
                }.value
            } else {
                guard session == nil else { return }
                var state = candidate
                state.status = .stopped
                state.error = "Recording was interrupted. Save the captured audio or discard it."
                session = state
                microphoneLevel = nil
                systemLevel = nil
                systemAudioStatus = .disabled
                systemAudioWarning = nil
                return
            }
        }
    }

    // MARK: - Lifecycle

    public func start(options: CaptureOptions) async throws {
        guard session == nil, !isSaving, !discarding else {
            throw RecordingError.message("Save or discard the current recording before starting another.")
        }
        guard #available(macOS 15.0, *) else {
            throw RecordingError.message("Native capture requires macOS 15 or newer.")
        }
        let capabilities = CaptureDeviceCatalog.capabilities()
        guard capabilities.available else {
            throw RecordingError.message(capabilities.reason ?? "Recording is unavailable on this Mac.")
        }
        var options = options
        if !options.microphoneID.isEmpty,
           !capabilities.microphones.contains(where: { $0.id == options.microphoneID }) {
            throw RecordingError.message("That microphone is no longer available. Refresh devices and retry.")
        }
        options.displayID = options.displayID ?? capabilities.defaultDisplayID
        guard let displayID = options.displayID,
              capabilities.displays.contains(where: { $0.id == displayID })
        else {
            throw RecordingError.message("That display is no longer available. Refresh devices and retry.")
        }

        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let directory = paths.recordingsDirectory.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let state = RecordingSessionState(
            id: id, status: .starting, elapsed: 0, error: nil, options: options, startedAt: Meeting.now()
        )
        session = state
        systemAudioStatus = options.systemAudio ? .listening : .disabled
        systemAudioWarning = nil
        persist(state)

        let capture = CaptureSession(options: options, directory: directory)
        self.capture = capture
        eventTask = Task { @MainActor [weak self] in
            for await event in capture.events {
                self?.apply(event, sessionID: id)
            }
            self?.captureEnded(sessionID: id)
        }
        do {
            try await capture.start()
        } catch {
            self.capture = nil
            eventTask?.cancel()
            eventTask = nil
            session = nil
            systemAudioStatus = .disabled
            systemAudioWarning = nil
            try? FileManager.default.removeItem(at: directory)
            throw RecordingError.message(
                "Capture could not start. Allow Stillnote in System Settings → Privacy & Security → "
                    + "Screen & System Audio Recording and Microphone, then retry. \(error.localizedDescription)"
            )
        }
        if var current = session, current.id == id {
            current.status = .recording
            session = current
            persist(current)
        }
    }

    /// Updates the active or recovered recording's live notes and persists them to `session.json`.
    @discardableResult
    public func updateNotes(_ notes: String) throws -> RecordingSessionState {
        guard var state = session else {
            throw RecordingError.message("This recording session was not found.")
        }
        guard notes.count <= Validation.maxNotesLength else {
            throw ValidationError("Notes must be at most \(Validation.maxNotesLength.formatted()) characters.")
        }
        state.notes = notes
        session = state
        persist(state)
        return state
    }

    /// Adds or updates a context link on the active or recovered recording and persists it to `session.json`.
    @discardableResult
    public func saveContextLink(_ link: ContextLink, replacing existingURL: String? = nil) throws -> RecordingSessionState {
        guard var state = session else {
            throw RecordingError.message("This recording session was not found.")
        }
        let others = state.contextLinks.filter { $0.url != existingURL }
        let url = try Validation.contextLinkURL(link.url, existing: others)
        let normalized = ContextLink(
            url: url,
            title: String(link.title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Validation.maxLinkTitleLength))
        )
        if let existingURL, let index = state.contextLinks.firstIndex(where: { $0.url == existingURL }) {
            state.contextLinks[index] = normalized
        } else {
            guard state.contextLinks.count < Validation.maxContextLinks else {
                throw ValidationError("You can attach at most \(Validation.maxContextLinks) links to a meeting.")
            }
            state.contextLinks.append(normalized)
        }
        session = state
        persist(state)
        return state
    }

    /// Convenience for adding a new context link to the recording session.
    @discardableResult
    public func addContextLink(_ link: ContextLink) throws -> RecordingSessionState {
        try saveContextLink(link, replacing: nil)
    }

    /// Removes a context link by URL from the active or recovered recording and persists `session.json`.
    @discardableResult
    public func removeContextLink(_ url: String) -> RecordingSessionState? {
        guard var state = session else { return nil }
        state.contextLinks.removeAll { $0.url == url }
        session = state
        persist(state)
        return state
    }

    public func pause() {
        guard #available(macOS 15.0, *), let capture = capture as? CaptureSession else { return }
        capture.pause()
    }

    public func resume() {
        guard #available(macOS 15.0, *), let capture = capture as? CaptureSession else { return }
        capture.resume()
    }

    /// Stops capture, mixes the sources, trims silence, muxes optional video, and stores the
    /// meeting. Repeating a successful save returns the same meeting instead of duplicating it.
    public func finish(cleanup: RecordingCleanup? = nil) async throws -> Meeting {
        // Main-actor methods can interleave at every await. Claim the save before any
        // suspension so stops from the menu, window, and CLI share one file/DB commit.
        if let finishTask { return try await finishTask.value }
        guard !discarding else { throw RecordingError.message("This recording is being discarded.") }
        guard let state = session else { throw RecordingError.message("This recording session was not found.") }
        let task = Task { try await save(state: state, cleanup: cleanup) }
        finishTask = task
        defer { finishTask = nil }
        return try await task.value
    }

    /// The kept audio begins after any silence trimmed from the head, so the meeting is
    /// placed where its speech starts rather than where capture started.
    static func keptAudioStart(startedAt: String?, head: Double) -> String? {
        guard let startedAt, let start = Meeting.parseTimestamp(startedAt) else { return nil }
        return Meeting.timestamp(start.addingTimeInterval(head))
    }

    private func save(state: RecordingSessionState, cleanup: RecordingCleanup?) async throws -> Meeting {
        if let existing = try? await store.get(state.id) { return existing }
        await stopCapture()
        let directory = paths.recordingsDirectory.appendingPathComponent(state.id, isDirectory: true)
        let mixed = directory.appendingPathComponent("mixed.wav")
        try? FileManager.default.removeItem(at: mixed)
        let mixResult = try AudioMixer.mixWithReport(sessionDirectory: directory, to: mixed)
        var duration = mixResult.duration

        let currentState = session?.id == state.id ? session! : state
        var warning = currentState.error
        let captureWarning: String?
        if let persistedWarning = currentState.captureWarning {
            captureWarning = persistedWarning
        } else if currentState.options.systemAudio || currentState.systemAudioActivated,
                  mixResult.system?.isSilent ?? true {
            captureWarning = SystemAudioWarning.savedSilenceMessage
        } else {
            captureWarning = nil
        }

        // Trim before muxing: video takes its audio from this file, and cutting afterwards
        // would leave the two tracks a silence apart.
        var record: MeetingCleanup?
        var keptRange: CMTimeRange?
        if let cleanup, cleanup.settings.trimRecording, cleanup.detector.isAvailable {
            do {
                let plan = try await Self.trimSilence(
                    mixed: mixed, directory: directory, duration: duration, cleanup: cleanup,
                    // A compressed video passthrough cannot start mid-GOP, so sessions with
                    // video only ever lose their tail.
                    allowHeadCut: !state.options.screenVideo
                )
                if let plan {
                    duration = plan.keptDuration
                    keptRange = plan.keptTimeRange
                    record = MeetingCleanup(plan: plan)
                }
            } catch {
                // A recording is worth far more than the seconds of silence on its end.
                warning = warning ?? "Silence could not be trimmed. Your full recording was saved."
            }
        }

        var videoName: String?
        if state.options.screenVideo {
            let screen = directory.appendingPathComponent("screen.mp4")
            do {
                try await VideoMuxer.mux(
                    screen: screen, audio: mixed, to: paths.videoURL(state.id), timeRange: keptRange
                )
                videoName = "screen.mp4"
            } catch {
                try? FileManager.default.removeItem(at: paths.videoURL(state.id))
                videoName = nil
                warning = "Screen video could not be recovered. Your audio was saved."
            }
        }
        let audio = paths.audioURL(state.id)
        try? FileManager.default.removeItem(at: audio)
        try FileManager.default.moveItem(at: mixed, to: audio)

        let current = session?.id == state.id ? session! : state
        var meeting = Meeting(
            id: state.id, title: current.options.title, audioName: "recording.wav",
            language: current.options.language, speakerCount: current.options.speakerCount,
            duration: duration, videoName: videoName, error: warning, captureWarning: captureWarning,
            cleanup: record, automaticTitle: current.options.automaticTitle,
            recordedAt: Self.keptAudioStart(startedAt: current.startedAt, head: record?.head ?? 0),
            source: .recording
        )
        meeting.notes = current.notes
        meeting.contextLinks = current.contextLinks
        do {
            _ = try await store.insert(meeting)
        } catch {
            // Keep the source session available for a retry if database persistence fails.
            try? FileManager.default.removeItem(at: audio)
            try? FileManager.default.removeItem(at: paths.videoURL(state.id))
            throw error
        }
        UserDefaults.standard.removeObject(forKey: NotesDraft.key(state.id))
        session = nil
        microphoneLevel = nil
        systemLevel = nil
        systemAudioStatus = .disabled
        systemAudioWarning = nil
        try? FileManager.default.removeItem(at: directory)
        await recover()
        return meeting
    }

    public func discard() async {
        guard !discarding, let state = session else { return }
        // A discard queued during a save must not remove its sources or accidentally
        // discard the next interrupted session adopted by recovery.
        if let finishTask {
            _ = try? await finishTask.value
            guard session?.id == state.id, !discarding else { return }
        }
        discarding = true
        defer { discarding = false }
        await stopCapture()
        try? FileManager.default.removeItem(
            at: paths.recordingsDirectory.appendingPathComponent(state.id, isDirectory: true)
        )
        UserDefaults.standard.removeObject(forKey: NotesDraft.key(state.id))
        session = nil
        microphoneLevel = nil
        systemLevel = nil
        systemAudioStatus = .disabled
        systemAudioWarning = nil
        await recover()
    }

    public func shutdown() async {
        await stopCapture()
    }

    // MARK: - Internals

    /// Decodes the mix, locates the speech, and rewrites `mixed` without its silent head and
    /// tail. Returns `nil` when the policy decides nothing should be removed.
    ///
    /// This is `nonisolated` on purpose: the decode, the detector process, and the sample copy
    /// all run off the main actor. It deliberately does not go through `JobQueue` either —
    /// saving a recording must not wait behind an unrelated transcription, and a 2 MB detector
    /// is not the GPU contention that queue exists to prevent.
    private nonisolated static func trimSilence(
        mixed: URL, directory: URL, duration: Double, cleanup: RecordingCleanup, allowHeadCut: Bool
    ) async throws -> CleanupPlan? {
        let scratch = directory.appendingPathComponent("cleanup.f32")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let decoded = try await AudioDecoder.decode(mixed, to: scratch)
        guard decoded.peak >= 1e-5 else { return nil }
        let ranges = try await cleanup.detector.detect(pcmURL: scratch, settings: cleanup.settings)
        let plan = AudioCleanup.plan(
            ranges: ranges, duration: duration, settings: cleanup.settings, allowHeadCut: allowHeadCut
        )
        guard plan.trimsAnything else { return nil }

        let trimmed = directory.appendingPathComponent("trimmed.wav")
        try? FileManager.default.removeItem(at: trimmed)
        _ = try AudioCleanup.trim(wav: mixed, to: trimmed, plan: plan)
        try FileManager.default.removeItem(at: mixed)
        try FileManager.default.moveItem(at: trimmed, to: mixed)
        return plan
    }

    private func stopCapture() async {
        if #available(macOS 15.0, *), let capture = capture as? CaptureSession {
            await capture.stop()
        }
        eventTask?.cancel()
        eventTask = nil
        capture = nil
        if var state = session, state.status != .stopped {
            state.status = .stopped
            session = state
            persist(state)
        }
        microphoneLevel = nil
        systemLevel = nil
        systemAudioStatus = .disabled
        systemAudioWarning = nil
    }

    private func apply(_ event: CaptureEvent, sessionID: String) {
        guard var state = session, state.id == sessionID else { return }
        switch event {
        case .state(let status, let elapsed, let error):
            state.status = status
            state.elapsed = elapsed
            elapsedReportedAt = Date()
            if let error { state.error = error }
            session = state
            persist(state)
        case .levels(let microphone, let system, let elapsed):
            microphoneLevel = microphone
            systemLevel = system
            state.elapsed = elapsed
            elapsedReportedAt = Date()
            session = state
        case .systemAudio(let status, let warning):
            systemAudioStatus = status
            systemAudioWarning = warning
            var changed = false
            if status != .disabled, !state.systemAudioActivated {
                state.systemAudioActivated = true
                changed = true
            }
            if let warning,
               warning == SystemAudioWarning.lostAfterRouteChangeMessage
                || warning == SystemAudioWarning.headphoneStartFailedMessage,
               state.captureWarning != warning {
                state.captureWarning = warning
                changed = true
            }
            if changed {
                session = state
                persist(state)
            }
        }
    }

    private func captureEnded(sessionID: String) {
        guard var state = session, state.id == sessionID, capture != nil else { return }
        if state.status != .stopped {
            state.status = .stopped
            state.error = state.error
                ?? "Native capture exited unexpectedly. Save the captured audio or discard it."
        }
        session = state
        microphoneLevel = nil
        systemLevel = nil
        systemAudioStatus = .disabled
        systemAudioWarning = nil
        persist(state)
    }

    private func persist(_ state: RecordingSessionState) {
        let directory = paths.recordingsDirectory.appendingPathComponent(state.id, isDirectory: true)
        let target = directory.appendingPathComponent("session.json")
        let temporary = directory.appendingPathComponent("session.tmp")
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: temporary, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        try? FileManager.default.removeItem(at: target)
        try? FileManager.default.moveItem(at: temporary, to: target)
    }
}
