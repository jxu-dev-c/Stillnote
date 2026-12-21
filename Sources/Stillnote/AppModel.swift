import Foundation
import Observation
import StillnoteCore

enum SetupStep: String, CaseIterable {
    case welcome, record, transcribe, summary, review
}

/// The app's single source of truth. Background jobs write through the store actor and
/// hand back the updated meeting, so a job's progress can never overwrite an edit the
/// user made while it was running.
@MainActor
@Observable
final class AppModel {
    private(set) var meetings: [MeetingListItem] = []
    private(set) var recentlyDeleted: [DeletedMeeting] = []
    @ObservationIgnored private var retentionTask: Task<Void, Never>?
    private(set) var selectedMeeting: Meeting?
    private(set) var detailError: String?
    @ObservationIgnored private var detailID: String?
    @ObservationIgnored private var detailRequest = 0
    @ObservationIgnored private var removedMeetingIDs: Set<String> = []
    private(set) var meetingSearchRevision = 0
    private(set) var speakerProfiles: [SpeakerProfile] = []
    /// Sidebar tags in manual order. The workflow lives in AppModel+Tags.swift.
    var tags: [MeetingTag] = []
    private(set) var setupStep: SetupStep?
    var settingsPage = SettingsPage.record
    var requestedSpeakerProfileID: String?
    var settings = AppSettings()
    private(set) var speech = SpeechStatus.unknown
    private(set) var agents: [AgentAvailability] = []
    private(set) var capabilities = CaptureCapabilities(
        available: false, reason: nil, microphones: [], displays: [], defaultDisplayID: nil
    )
    private(set) var startupStage = "Preparing your library…"
    private(set) var isReady = false
    private var isLoading = false
    var startupError: String?
    var alertMessage: String?
    /// Meetings waiting on a suggested title. Naming leaves the meeting's status alone, so a
    /// failed request never marks the meeting as failed.
    private(set) var namingMeetings: Set<String> = []
    /// Meetings waiting on suggested tags from OpenAI. Like naming, this leaves status alone.
    var taggingMeetings: Set<String> = []
    /// Where the OpenAI key for meeting tags comes from, or nil when none was found.
    var openAIKeySource: OpenAICredentials.Source?

    // Voice recognition. The workflow lives in AppModel+Voices.swift.
    /// What Learn Voices last produced; nil until voices have been learned.
    var voiceModel: VoiceModel?
    /// Learn Voices or a library-wide auto-tag while it runs.
    var voiceJob: VoiceJob?
    /// How the last library-wide voice job ended, for Settings.
    var voiceStatusMessage: String?
    /// Meetings being auto-tagged. Like naming, this leaves the meeting's status alone.
    var autoTaggingMeetings: Set<String> = []
    /// The latest auto-tag result per meeting, shown beside its speakers.
    var autoTagResults: [String: AutoTagOutcome] = [:]
    /// Every meeting's result from the last library-wide auto-tag.
    var lastBulkAutoTag: [AutoTagOutcome] = []
    @ObservationIgnored var voiceTask: Task<Void, Never>?
    @ObservationIgnored var voiceStep: Task<Void, Never>?

    /// Everything that needs the filesystem. It is built in `load()`, never in `init`:
    /// resolving paths can touch a folder macOS guards, and the permission prompt for
    /// that cannot appear until the app has a window. Probing during launch deadlocks.
    private var workspace: Workspace?

    var paths: Paths { workspace!.paths }
    var store: Store { workspace!.store }
    var recorder: RecordingCoordinator { workspace!.recorder }
    var installer: ModelInstaller { workspace!.installer }

    /// Local GPU and memory heavy work: transcription, voice recognition, model downloads.
    let queue = JobQueue()
    /// Agent CLI work: summaries and Name Meeting, a few at a time, never behind `queue`.
    let agentJobs = AgentJobLimiter()
    private let commands = CommandServer()
    @ObservationIgnored let meetingReminder = MeetingReminder()
    /// An internal, nonblocking seam for the transcript-ready design review. The shipped
    /// app supplies no receiver. There is no executable or user configuration here.
    struct TranscriptReady: Encodable, Sendable {
        let version = 1
        let event = "transcript_ready"
        let meetingID: String
        let runID: UUID
        enum CodingKeys: String, CodingKey {
            case version, event
            case meetingID = "meeting_id"
            case runID = "run_id"
        }
    }
    private let transcriptReady: AsyncStream<TranscriptReady>.Continuation?

    @MainActor private final class TranscriptionRun {
        let id = UUID()
        var task: Task<Void, Never>?
        var cancellationRequested = false
        var finishing = false
    }
    private var transcriptions: [String: TranscriptionRun] = [:]
    private var startingTranscriptions: Set<String> = []
    private var startingSummaries: Set<String> = []
    private var installTask: Task<Void, Never>?
    private var installProgress = 0.0
    private var installDetail: String?
    private var installError: String?
    private var installing = false

    private struct Workspace {
        let paths: Paths
        let store: Store
        let installer: ModelInstaller
        let recorder: RecordingCoordinator
    }

    init(transcriptReady: AsyncStream<TranscriptReady>.Continuation? = nil) {
        self.transcriptReady = transcriptReady
    }

    // MARK: - First run

    private var setupKey: String { "pendingSetup." + paths.databaseURL.standardizedFileURL.path }

    func showSetup(_ step: SetupStep?) {
        guard isReady, step == nil || !isRecording else { return }
        setupStep = step
        // Only an unfinished first run persists. Replaying setup from Help is transient.
        if UserDefaults.standard.string(forKey: setupKey) != nil {
            UserDefaults.standard.set(step?.rawValue, forKey: setupKey)
        }
    }

    func selectSummaryProvider(_ provider: SummaryProvider) {
        guard provider != settings.summary.provider else { return }
        changeSettings {
            $0.summary.provider = provider
            $0.summary.model = provider.defaultModel
            $0.summary.reasoningEffort = $0.summary.reasoningEffort.supported(by: provider)
        }
    }

    // MARK: - Loading

    func load() async {
        // Every window shares this model. Never rerun recovery over active jobs.
        guard !isLoading, !isReady else { return }
        isLoading = true
        startupError = nil
        defer { isLoading = false }
        do {
            if workspace == nil {
                startupStage = "Preparing your library folders…"
                let paths = try await Task.detached { try Paths.standard() }.value
                startupStage = "Opening the meeting database…"
                // Actor initializers run synchronously on their caller. SQLite can
                // wait for a lock, so constructing Store must also leave the UI thread.
                // Paths.standard() has already adopted any legacy checkout. Check before
                // opening SQLite: even an empty pre-existing library belongs to a returning user.
                let (store, newLibrary) = try await Task.detached {
                    let isNew = !FileManager.default.fileExists(atPath: paths.databaseURL.path)
                    return (try Store(paths: paths), isNew)
                }.value
                workspace = Workspace(
                    paths: paths,
                    store: store,
                    installer: ModelInstaller(modelDirectory: paths.modelDirectory),
                    recorder: RecordingCoordinator(store: store, paths: paths)
                )
                if newLibrary {
                    UserDefaults.standard.set(SetupStep.welcome.rawValue, forKey: setupKey)
                }
            }
            startupStage = "Loading meetings and settings…"
            try? await RecordingSplitJournal.recover(paths: paths, store: store)
            try await store.markInterruptedJobs()
            try await store.migrateNamedSpeakers()
            startupStage = "Preparing library search…"
            try await store.prepareLibrarySearch()
            try await refreshRecentlyDeleted()
            meetings = try await store.libraryItems()
            meetingSearchRevision += 1
            settings = try await store.settings()
            await agentJobs.setLimit(settings.summary.concurrency)
            speakerProfiles = try await store.profiles()
            tags = try await store.tags()
            voiceModel = try? await store.voiceModel()
            startupStage = "Recovering interrupted recordings…"
            await recorder.recover()
            isReady = true
            if let pending = UserDefaults.standard.string(forKey: setupKey) {
                // Never cover an interrupted recording or meetings created outside this window.
                showSetup(isRecording || !meetings.isEmpty ? nil : SetupStep(rawValue: pending))
            }
            retentionTask = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(60)) } catch { return }
                    guard let self else { return }
                    do { try await self.refreshRecentlyDeleted() } catch { self.report(error) }
                }
            }
            // Only now is there a store and a recorder for a command to reach.
            commands.start(model: self)
            meetingReminder.sync(model: self)
        } catch {
            startupError = error.localizedDescription
            return
        }
        await refreshEnvironment()
    }

    /// Probes the model, MOSS runtime, agent CLIs, and capture devices off the main
    /// actor. Each of those touches the filesystem, and a folder macOS guards can hold
    /// that read until the user answers a prompt — which must never freeze the window.
    func refreshEnvironment() async {
        guard isReady else { return }
        let modelDirectory = paths.modelDirectory
        let model = settings.transcription.model
        let state = (installing, installProgress, installDetail, installError)
        let probe = await Task.detached(priority: .userInitiated) {
            (
                SpeechStatus.current(
                    modelDirectory: modelDirectory, model: model, installing: state.0,
                    progress: state.1, installDetail: state.2, error: state.3
                ),
                AgentRunner.availability(),
                CaptureDeviceCatalog.capabilities()
            )
        }.value
        speech = probe.0
        agents = probe.1
        capabilities = probe.2
        await refreshOpenAIKey()
    }

    func meeting(_ id: String) -> Meeting? {
        selectedMeeting?.id == id ? selectedMeeting : nil
    }

    func libraryItem(_ id: String) -> MeetingListItem? { meetings.first { $0.id == id } }

    func loadDetail(_ id: String?) async {
        detailRequest += 1
        let request = detailRequest
        detailID = id
        selectedMeeting = nil
        detailError = nil
        guard let id else { return }
        do {
            var snapshot = try await store.snapshot(id)
            // A CLI edit can land while this read returns to the main actor.
            while let current = libraryItem(id), snapshot.item.revision < current.revision {
                try Task.checkCancellation()
                snapshot = try await store.snapshot(id)
            }
            try Task.checkCancellation()
            guard detailID == id, detailRequest == request else { return }
            guard accept(snapshot.item) else { return }
            selectedMeeting = snapshot.meeting
        } catch is CancellationError {
        } catch {
            guard detailID == id, detailRequest == request else { return }
            detailError = error.localizedDescription
        }
    }

    func searchMeetings(_ query: String) async throws -> Set<String> {
        let paths = paths
        let worker = Task.detached(priority: .userInitiated) {
            let reader = try Store(paths: paths, readOnly: true)
            return try await reader.searchLibrary(query)
        }
        return try await withTaskCancellationHandler {
            let result = try await worker.value
            try Task.checkCancellation()
            return result
        } onCancel: { worker.cancel() }
    }

    @discardableResult
    private func accept(_ item: MeetingListItem) -> Bool {
        guard !removedMeetingIDs.contains(item.id) else { return false }
        let previousRevision = libraryItem(item.id)?.searchRevision
        guard MeetingLibrary.apply(item, to: &meetings) else { return false }
        if previousRevision != item.searchRevision { meetingSearchRevision += 1 }
        return true
    }

    func apply(_ meeting: Meeting) async {
        do {
            if detailID == meeting.id {
                let snapshot = try await store.snapshot(meeting.id)
                if accept(snapshot.item), detailID == meeting.id {
                    selectedMeeting = snapshot.meeting
                }
            } else {
                accept(try await store.libraryItem(meeting.id))
            }
        } catch StoreError.notFound {
            // A concurrent delete won; never resurrect a removed row or detail.
        } catch { report(error) }
    }

    func report(_ error: Error) {
        alertMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    /// Returns the meetings the profile was unlinked from.
    @discardableResult
    func deleteSpeakerProfile(_ id: String) async throws -> [Meeting] {
        guard splittingMeetings.isEmpty else { throw ValidationError("Wait for recording splitting to finish.") }
        let changed = try await store.deleteProfile(id)
        for meeting in changed { await apply(meeting) }
        speakerProfiles.removeAll { $0.id == id }
        return changed
    }

    @discardableResult
    func saveSpeakerProfile(_ profile: SpeakerProfile) async throws -> SpeakerProfile {
        let saved = try await store.saveProfile(profile)
        rememberProfile(saved)
        return saved
    }

    private func rememberProfile(_ profile: SpeakerProfile) {
        speakerProfiles.removeAll { $0.id == profile.id }
        speakerProfiles.append(profile)
        speakerProfiles.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func createSpeakerProfile(_ profile: SpeakerProfile, meetingID: String, speakerID: String) async throws {
        guard splittingMeetings.isEmpty else { throw ValidationError("Wait for recording splitting to finish.") }
        let validated = try profile.validated()
        await apply(try await store.createProfile(validated, meetingID: meetingID, speakerID: speakerID))
        rememberProfile(validated)
    }

    func assignSpeakerProfile(_ profileID: String?, meetingID: String, speakerID: String,
                              localName: String? = nil) async throws {
        guard !splittingMeetings.contains(meetingID) else { throw ValidationError("Wait for recording splitting to finish.") }
        await apply(try await store.assignProfile(profileID, meetingID: meetingID,
                                            speakerID: speakerID, localName: localName))
    }

    // MARK: - Meeting edits

    @discardableResult
    func edit(_ id: String, _ mutate: @escaping (inout Meeting) -> Void) async -> Meeting? {
        guard !splittingMeetings.contains(id) else { return nil }
        do {
            return try await editChecked(id, mutate)
        } catch StoreError.notFound where removedMeetingIDs.contains(id) {
            // Deleted while a job was working on it; its result is dropped, not reported.
            return nil
        } catch {
            report(error)
            return nil
        }
    }

    /// Validate against the current document on the store actor. A rejected edit neither
    /// advances updated_at nor sends a success response to the client.
    @discardableResult
    func editChecked(_ id: String, skipUnchanged: Bool = false, _ mutate: @escaping (inout Meeting) throws -> Void) async throws -> Meeting {
        guard !splittingMeetings.contains(id) else { throw CLIError.busy("Wait for recording splitting to finish.") }
        let updated = try await store.update(id, skipUnchanged: skipUnchanged, mutate)
        await apply(updated)
        return updated
    }

    @discardableResult
    func renameMeeting(_ id: String, title: String) async throws -> Meeting {
        try await editChecked(id) { try $0.setManualTitle(title) }
    }

    @discardableResult
    func saveLink(_ meeting: Meeting, address: String, title: String, replacing original: ContextLink? = nil,
                  lookup: (String) async -> String = LinkMetadata.pageTitle) async throws -> Meeting {
        var link = try meeting.validatedLink(address, title: title, replacing: original)
        if link.title.isEmpty {
            link.title = String(await lookup(link.url).prefix(Validation.maxLinkTitleLength))
        }
        return try await editChecked(meeting.id) { try $0.saveLink(link, replacing: original) }
    }

    @discardableResult
    func removeLink(_ id: String, address: String) async throws -> Meeting {
        try await editChecked(id) { try $0.removeLink(address) }
    }

    /// Transcript and speaker corrections invalidate the summary they were drawn from. The
    /// policy itself lives in `TranscriptEdit` so the `stillnote` CLI applies the same one.
    func editTranscript(_ id: String, _ mutate: @escaping (inout Meeting) -> Void) async {
        await editTranscriptReturning(id, mutate)
    }

    @discardableResult
    func editTranscriptReturning(
        _ id: String, _ mutate: @escaping (inout Meeting) -> Void
    ) async -> Meeting? {
        await edit(id) { meeting in
            mutate(&meeting)
            TranscriptEdit.finish(&meeting)
        }
    }

    /// Drops the window's unsaved notes draft for a meeting whose notes were replaced elsewhere,
    /// so a stale draft cannot overwrite the new text on the next autosave.
    func discardNotesDraft(_ id: String) {
        UserDefaults.standard.removeObject(forKey: NotesDraft.key(id))
    }

    /// Why the meeting `id` can't be deleted right now, or nil when it can. Naming and tag
    /// suggestions don't block deletion: both discard their result when the meeting is gone.
    func deletionBlocker(_ id: String) -> String? {
        if splittingMeetings.contains(id) { return "Wait for recording splitting to finish." }
        if autoTaggingMeetings.contains(id) { return "Wait for speaker auto-tagging to finish." }
        if startingTranscriptions.contains(id) || startingSummaries.contains(id)
            || transcriptions[id] != nil || libraryItem(id)?.status.isBusy != false {
            return "This meeting is processing. Wait for it to finish."
        }
        return nil
    }

    @discardableResult
    func delete(_ id: String) async -> Bool {
        // Callers hide the row while this runs, so a refusal must be explained, never silent:
        // a silent one makes the meeting vanish and then reappear.
        if let blocker = deletionBlocker(id) {
            alertMessage = blocker
            return false
        }
        do {
            try await store.moveToRecentlyDeleted(id)
            removedMeetingIDs.insert(id)
            meetings.removeAll { $0.id == id }
            if selectedMeeting?.id == id { selectedMeeting = nil }
            meetingSearchRevision += 1
            recentlyDeleted = try await store.recentlyDeleted()
            return true
        } catch {
            report(error)
            return false
        }
    }

    func refreshRecentlyDeleted() async throws {
        for id in try await store.purgeExpiredDeleted() { discardNotesDraft(id) }
        recentlyDeleted = try await store.recentlyDeleted()
    }

    func restoreDeleted(_ id: String) async {
        do {
            let meeting = try await store.restoreDeleted(id)
            removedMeetingIDs.remove(id)
            await apply(meeting)
            recentlyDeleted = try await store.recentlyDeleted()
        } catch { report(error) }
    }

    var splittingMeetings: Set<String> = []
    var splitProgress: [String: String] = [:]

    func canSplit(_ meeting: Meeting) -> Bool {
        RecordingSplit.eligible(meeting, thresholdMinutes: settings.splitThresholdMinutes)
    }

    func splitRecording(_ id: String) async -> [Meeting]? {
        guard !namingMeetings.contains(id), !startingTranscriptions.contains(id),
              !startingSummaries.contains(id), splittingMeetings.isEmpty else { return nil }
        splittingMeetings.insert(id)
        splitProgress[id] = "Preparing audio…"
        defer { splittingMeetings.remove(id); splitProgress[id] = nil }
        guard let saved = try? await store.get(id), canSplit(saved), !saved.status.isBusy else { return nil }
        do {
            let flushed = await NotesDraft.flush(meetingID: id, savedText: saved.notes) { pending in
                do {
                    await self.apply(try await self.store.update(id) { $0.notes = pending })
                    return true
                } catch { return false }
            }
            guard flushed else { throw ValidationError("Save your latest notes before splitting this recording.") }
            let original = try await store.get(id)
            guard !original.status.isBusy, !namingMeetings.contains(id) else {
                throw ValidationError("Wait for this meeting's current task to finish.")
            }
            let parts = try RecordingSplit.parts(original)
            let paths = paths
            let store = store
            let journal = RecordingSplitJournal(originalID: id, partIDs: parts.map(\.id))
            let directory = try journal.prepare(paths: paths)
            let source = MediaFile.audioURL(for: original, paths: paths)
            do {
                try await Task.detached(priority: .userInitiated) {
                    try RecordingSplit.writeAudio(source: source, parts: parts, directory: directory) { completed in
                        Task { @MainActor in
                            self.splitProgress[id] = "Saved part \(completed) of \(parts.count)…"
                        }
                    }
                    for part in parts {
                        try FileManager.default.moveItem(at: directory.appendingPathComponent(part.id + ".wav"),
                                                         to: paths.audioURL(part.id))
                    }
                }.value
                try await store.replaceWithSplit(original: original, parts: parts)
            } catch {
                // This operation is serialized; recovery removes only its uncommitted outputs.
                try? await RecordingSplitJournal.recover(paths: paths, store: store)
                throw error
            }
            removedMeetingIDs.insert(id)
            meetings.removeAll { $0.id == id }
            if selectedMeeting?.id == id { selectedMeeting = nil }
            meetingSearchRevision += 1
            for part in parts { await apply(part) }
            discardNotesDraft(id)
            // A failed deletion leaves the journal for next launch; committed parts stay usable.
            try? await RecordingSplitJournal.recover(paths: paths, store: store)
            return parts
        } catch {
            report(error)
            return nil
        }
    }

    // MARK: - Import

    func importRecording(from url: URL, title: String, language: String, speakerCount: Int?) async throws
        -> (meeting: Meeting, transcribing: Bool) {
        let meeting = try await RecordingImport.save(from: url, title: title, language: language,
                                                     speakerCount: speakerCount, store: store)
        await apply(meeting)
        let queued = speech.ready ? await transcribe(meeting.id) : nil
        return (meeting, queued != nil)
    }

    // MARK: - Recording

    var isRecording: Bool { isReady && recorder.session != nil }

    var quickRecordingSources: String {
        settings.includeSystemAudio ? "Microphone and system audio" : "Microphone only"
    }

    /// One-click recordings use the saved audio and transcription defaults, with video off.
    @discardableResult
    func startQuickRecording() async -> Bool {
        guard isReady, recorder.session == nil else { return false }
        do {
            let options = CaptureOptions(
                title: CaptureOptions.defaultTitle(),
                language: try Validation.language(settings.transcription.language),
                speakerCount: try Validation.speakerCount(settings.transcription.speakerCount),
                systemAudio: settings.includeSystemAudio, automaticTitle: true
            )
            try await recorder.start(options: options)
            return true
        } catch {
            report(error)
            return false
        }
    }

    /// Saves the current recording. With `summarize` it then runs the whole Stop, Transcribe &
    /// Summarize pipeline (see `processRecording`); without, it waits to be transcribed later
    /// (Stop Recording).
    @discardableResult
    func stopRecording(summarize: Bool) async -> Meeting? {
        guard isReady, recorder.session != nil, let meeting = await finishRecording() else { return nil }
        if let warning = meeting.captureWarning { alertMessage = warning }
        if summarize { await processRecording(meeting) }
        return meeting
    }

    /// The rest of Stop, Transcribe & Summarize for a saved recording: a recording at or above
    /// the split threshold is split first, then each meeting is transcribed, summarized, and
    /// named. Split parts keep their ` partN` suffix. A split that fails or is refused leaves the recording whole and processes it as
    /// is. `stillnote process` can turn off the split and the naming. Returns the meetings it
    /// queued: the parts, or the recording itself.
    @discardableResult
    func processRecording(_ meeting: Meeting, split: Bool = true, name: Bool = true) async -> [Meeting] {
        var targets = [meeting]
        if split, canSplit(meeting), let parts = await splitRecording(meeting.id) { targets = parts }
        for (index, target) in targets.enumerated() {
            let suffix = targets.count > 1 ? " part\(index + 1)" : ""
            await transcribeThenSummarize(target.id, thenNameWithSuffix: name ? suffix : nil)
        }
        return targets
    }

    /// Queues transcription and, once its transcript is saved, a summary with the provider from
    /// Settings, then a title unless `suffix` is nil. A transcription that never
    /// starts, fails, finds no speech, or is stopped drops the summary and the title with it,
    /// and a failed summary drops the title.
    func transcribeThenSummarize(_ id: String, thenNameWithSuffix suffix: String?) async {
        await transcribe(id, thenSummarize: true, thenName: suffix)
    }

    /// Whether the recording in progress can be deleted or discarded now: not while it is
    /// starting, stopping, or being saved.
    var canDeleteRecording: Bool {
        guard isRecording, !recorder.isSaving, let status = recorder.session?.status else { return false }
        return status != .starting && status != .stopping
    }

    /// Deletes the recording in progress as a saved meeting is deleted: it is stopped and saved,
    /// then moved to Recently Deleted, where it can be restored. Returns the deleted meeting, or
    /// nil when it could not be saved or deleted; a failure is reported.
    @discardableResult
    func deleteRecording() async -> Meeting? {
        guard canDeleteRecording, let meeting = await finishRecording() else { return nil }
        await delete(meeting.id)
        return recentlyDeleted.contains { $0.id == meeting.id } ? meeting : nil
    }

    /// Discards the recording `id` for good. A confirmation can outlive the recording it asked
    /// about, so a recording that has since replaced it is left alone.
    func discardRecording(_ id: String) async {
        guard recorder.session?.id == id else { return }
        await recorder.discard()
    }

    func finishRecording() async -> Meeting? {
        do {
            if let current = recorder.session {
                let flushed = await NotesDraft.flush(meetingID: current.id, savedText: current.notes) { pending in
                    (try? self.recorder.updateNotes(pending)) != nil
                }
                guard flushed else {
                    throw ValidationError("Save your latest notes before stopping this recording.")
                }
            }
            let meeting = try await recorder.finish(
                cleanup: RecordingCleanup(
                    settings: settings.cleanup,
                    detector: SpeechActivityService(modelDirectory: paths.modelDirectory)
                )
            )
            // Other stop callers share this save; do not reset a meeting that one
            // of them has already queued for transcription.
            if self.libraryItem(meeting.id) == nil { await apply(meeting) }
            return meeting
        } catch {
            report(error)
            return nil
        }
    }

    @discardableResult
    func updateRecordingNotes(_ notes: String) -> Bool {
        do {
            _ = try recorder.updateNotes(notes)
            return true
        } catch {
            report(error)
            return false
        }
    }

    @discardableResult
    func saveRecordingContextLink(_ link: ContextLink, replacing existingURL: String? = nil) throws -> RecordingSessionState {
        try recorder.saveContextLink(link, replacing: existingURL)
    }

    @discardableResult
    func addRecordingContextLink(_ link: ContextLink) throws -> RecordingSessionState {
        try recorder.addContextLink(link)
    }

    func removeRecordingContextLink(_ url: String) {
        _ = recorder.removeContextLink(url)
    }

    func dismissCaptureWarning(_ id: String) async {
        await edit(id) { $0.captureWarning = nil }
    }

    // MARK: - Transcription

    var isTranscribing: Bool { !startingTranscriptions.isEmpty || !transcriptions.isEmpty }

    @discardableResult
    func transcribe(_ id: String, language: String? = nil, speakerCount: Int?? = nil,
                    thenSummarize: Bool = false, thenName: String? = nil) async -> Meeting? {
        guard !splittingMeetings.contains(id) else { return nil }
        guard !startingTranscriptions.contains(id), !startingSummaries.contains(id), transcriptions[id] == nil else { return nil }
        startingTranscriptions.insert(id)
        defer { startingTranscriptions.remove(id) }
        guard let meeting = try? await store.get(id) else { return nil }
        guard !splittingMeetings.contains(id), !meeting.status.isBusy else {
            alertMessage = "This meeting is processing. Wait for it to finish."
            return nil
        }
        guard !installing else {
            alertMessage = "Wait for model setup to finish."
            return nil
        }
        guard speech.ready else {
            alertMessage = speech.detail
            return nil
        }
        let language = language ?? (meeting.language.isEmpty ? settings.transcription.language : meeting.language)
        let count = speakerCount ?? meeting.speakerCount
        let hotWords = settings.transcription.hotWords
        let mode = settings.transcription.mode
        let cleanup = settings.cleanup
        let service = TranscriptionService(modelDirectory: paths.modelDirectory)
        let audioURL = MediaFile.audioURL(for: meeting, paths: paths)
        let model = settings.transcription.model
        return await enqueueTranscription(id, speakerCount: count, thenSummarize: thenSummarize, thenName: thenName) { progress in
            try await service.transcribe(
                audioURL: audioURL, model: model, language: language, speakerCount: count,
                hotWords: hotWords, mode: mode, cleanup: cleanup, progress: progress
            )
        }
    }

    typealias TranscriptionOperation = @Sendable (@escaping @Sendable (Double, String) -> Void) async throws -> TranscriptionResult

    /// Capture follow-on work with this exact run. A rejected or cancelled request cannot
    /// leave a summary or title pending for the next transcription of the same meeting.
    @discardableResult
    func enqueueTranscription(_ id: String, speakerCount: Int?, thenSummarize: Bool, thenName: String?,
                              operation: @escaping TranscriptionOperation) async -> Meeting? {
        guard transcriptions[id] == nil, let queued = await edit(id, { meeting in
            meeting.status = .transcribing
            meeting.progress = 0
            meeting.stage = "Queued for local transcription"
            meeting.error = nil
            meeting.speakerCount = speakerCount
        }) else { return nil }
        let run = TranscriptionRun()
        transcriptions[id] = run
        let task = await queue.enqueue { [weak self] in
            await self?.runTranscription(id: id, run: run, thenSummarize: thenSummarize, thenName: thenName,
                                         operation: operation)
        }
        run.task = task
        if run.cancellationRequested { task.cancel() }
        return queued
    }

    private func runTranscription(id: String, run: TranscriptionRun, thenSummarize: Bool, thenName: String?,
                                  operation: TranscriptionOperation) async {
        defer { transcriptions[id] = nil }
        if Task.isCancelled || run.cancellationRequested {
            await markTranscriptionStopped(id)
            return
        }
        do {
            let result = try await operation { [weak self] progress, stage in
                Task { @MainActor in
                    guard let self, self.transcriptions[id] === run, !run.finishing, !run.cancellationRequested else { return }
                    await self.edit(id) {
                        $0.progress = max(0, min(100, progress))
                        $0.stage = stage
                    }
                }
            }
            run.finishing = true
            if Task.isCancelled || run.cancellationRequested {
                await markTranscriptionStopped(id)
                return
            }
            if result.segments.isEmpty {
                await edit(id) {
                    $0.duration = result.duration
                    $0.language = result.language
                    $0.status = .error
                    $0.progress = 100
                    $0.stage = "No speech detected"
                    $0.error = "No speech was detected. Your audio is saved. Check the microphone, "
                        + "language, or try a clearer recording."
                }
                return
            }
            guard await edit(id, {
                $0.duration = result.duration
                $0.language = result.language
                $0.speakerProfiles = [:]
                $0.autoSpeakerProfiles = [:]
                $0.speakers = result.speakers
                $0.segments = result.segments
                $0.status = .transcribed
                $0.progress = 100
                $0.stage = "Transcript ready"
                $0.summary = nil
                $0.error = nil
            }) != nil else { throw ValidationError("The transcript could not be saved.") }
            // Only the successful transcript commit produces an event. Never derive it from
            // status, queue idleness, progress, recovery, or a follow-on summary.
            transcriptReady?.yield(TranscriptReady(meetingID: id, runID: run.id))
            afterTranscription(id, summarize: thenSummarize, nameWithSuffix: thenName)
        } catch is CancellationError {
            await markTranscriptionStopped(id)
        } catch SpeechError.cancelled {
            await markTranscriptionStopped(id)
        } catch {
            run.finishing = true
            if Task.isCancelled || run.cancellationRequested {
                await markTranscriptionStopped(id)
                return
            }
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            await edit(id) {
                $0.status = .error
                $0.stage = "Transcription failed"
                $0.error = String(message.prefix(1000))
            }
        }
    }

    /// What follows a fresh transcript: opt-in auto-tagging first, so that a summary requested
    /// by Stop, Transcribe & Summarize, and the title named from it, use the recognized names.
    /// Auto-tagging waits on the job queue, so both run outside the transcription's own job.
    private func afterTranscription(_ id: String, summarize: Bool, nameWithSuffix suffix: String?) {
        Task { [weak self] in
            await self?.autoTagAfterTranscription(id)
            if summarize { await self?.summarize(id, allowRemote: true, thenNameWithSuffix: suffix) }
        }
    }

    /// Stopping preserves the recording, notes, previous transcript, and summary.
    private func markTranscriptionStopped(_ id: String) async {
        transcriptions[id]?.finishing = true
        await edit(id) { meeting in
            meeting.status = meeting.summary != nil
                ? .complete : (meeting.segments.isEmpty ? .ready : .transcribed)
            meeting.stage = "Transcription stopped"
            meeting.progress = 0
            meeting.error = nil
        }
    }

    @discardableResult
    func cancelTranscription(_ id: String) async -> Bool {
        guard let run = transcriptions[id], !run.finishing else { return false }
        if run.cancellationRequested { return true }
        run.cancellationRequested = true
        run.task?.cancel()
        await edit(id) { if $0.status == .transcribing { $0.stage = "Stopping transcription…" } }
        return true
    }

    // MARK: - Summary

    /// With `thenNameWithSuffix`, a saved summary is followed by automatic naming (see
    /// `suggestTitle`); a summary that never starts or fails leaves the title alone.
    @discardableResult
    func summarize(_ id: String, allowRemote: Bool, thenNameWithSuffix suffix: String? = nil,
                   requestSettings: SummarySettings? = nil) async -> Meeting? {
        guard !splittingMeetings.contains(id), !startingSummaries.contains(id),
              !startingTranscriptions.contains(id) else { return nil }
        startingSummaries.insert(id)
        defer { startingSummaries.remove(id) }
        guard let saved = try? await store.get(id) else { return nil }
        // Notes autosave shortly after typing stops. A summary started sooner, or after a failed
        // save, must not quietly use older notes.
        let notesSaved = await NotesDraft.flush(meetingID: id, savedText: saved.notes) { pending in
            await self.edit(id) { $0.notes = pending } != nil
        }
        guard notesSaved else {
            alertMessage = "Your latest notes couldn't be saved, so the summary would miss them. "
                + "Save them on the Context tab, then retry."
            return nil
        }
        guard let meeting = try? await store.get(id), !splittingMeetings.contains(id) else { return nil }
        guard !meeting.status.isBusy else {
            alertMessage = "This meeting is processing. Wait for it to finish."
            return nil
        }
        guard !meeting.segments.isEmpty else {
            alertMessage = "Create a transcript before generating a summary."
            return nil
        }
        let videoPath = meeting.hasVideo ? paths.videoURL(id) : nil
        guard let queued = await edit(id, {
            $0.status = .summarizing
            $0.progress = 0
            $0.stage = "Queued for summary"
            $0.error = nil
        }) else { return nil }
        let settings = requestSettings ?? settings.summary
        let snapshot = meeting
        let resolvedVideoPath = videoPath
        // Agent jobs don't touch the GPU, so they take an agent slot instead of waiting behind
        // transcriptions on the job queue.
        let agentJobs = agentJobs
        Task { [weak self] in
            guard let self else { return }
            await agentJobs.run { [self] in
                await self.runSummary(
                    id: id, meeting: snapshot, settings: settings, allowRemote: allowRemote,
                    videoPath: resolvedVideoPath, thenNameWithSuffix: suffix
                )
            }
        }
        return queued
    }

    private func runSummary(
        id: String, meeting: Meeting, settings: SummarySettings, allowRemote: Bool, videoPath: URL?,
        thenNameWithSuffix suffix: String?
    ) async {
        await edit(id) {
            $0.progress = 30
            $0.stage = "Preparing summary"
        }
        do {
            let summary = try await Task.detached(priority: .userInitiated) {
                try Summarizer.summarize(
                    meeting: meeting, settings: settings, allowRemote: allowRemote, videoPath: videoPath
                )
            }.value
            // A meeting deleted meanwhile stays deleted, and nothing follows its summary.
            guard await edit(id, {
                $0.summary = summary
                $0.status = .complete
                $0.progress = 100
                $0.stage = "Summary ready"
                $0.error = nil
            }) != nil else { return }
            // Naming takes its own agent slot; a new task frees this one for the next job first.
            if let suffix {
                Task { [weak self] in
                    await self?.suggestTitle(id, allowRemote: allowRemote, suffix: suffix)
                }
            }
            // Turning this on in Settings is the consent to send the meeting to OpenAI.
            if self.settings.tagging.autoTagAfterSummary, !tags.isEmpty, openAIKeySource != nil {
                Task { [weak self] in await self?.suggestTags(id) }
            }
        } catch {
            let message = (error as? SummaryError)?.message
                ?? "Summary failed. Check the provider configuration and try again."
            await edit(id) {
                $0.status = .error
                $0.stage = "Summary failed"
                $0.error = String(message.prefix(1000))
            }
        }
    }

    // MARK: - Naming

    /// Asks the summary provider for a title, separately from summaries so a custom summary
    /// prompt cannot leave meetings unnamed. Runs from Name Meeting and after Stop, Transcribe &
    /// Summarize, which passes a split part's ` partN` `suffix`. A failure shows in the window's
    /// alert.
    func suggestTitle(_ id: String, allowRemote: Bool, suffix: String = "") async {
        do {
            _ = try await nameMeeting(id, allowRemote: allowRemote, suffix: suffix)
        } catch {
            alertMessage = (error as? SummaryError)?.message
                ?? (error as? ValidationError)?.message
                ?? "Naming failed. Check the provider configuration and try again."
        }
    }

    /// `suggestTitle` for callers that report the failure themselves, such as `stillnote name`.
    /// Returns the meeting as named, or nil without throwing when it is already being named or
    /// split, or was deleted — cases the window passes over quietly.
    func nameMeeting(_ id: String, allowRemote: Bool, suffix: String = "") async throws -> Meeting? {
        guard !splittingMeetings.contains(id) else { return nil }
        guard !namingMeetings.contains(id) else { return nil }
        namingMeetings.insert(id)
        defer { namingMeetings.remove(id) }
        guard let meeting = try? await store.get(id), !splittingMeetings.contains(id) else { return nil }
        guard !meeting.status.isBusy else {
            throw ValidationError("This meeting is processing. Wait for it to finish.")
        }
        guard !meeting.segments.isEmpty else {
            throw ValidationError("Create a transcript before naming this meeting.")
        }
        let settings = settings.summary
        let title = try await agentJobs.run {
            try await Task.detached(priority: .userInitiated) {
                try MeetingNamer.suggestTitle(meeting: meeting, settings: settings, allowRemote: allowRemote)
            }.value
        }
        // The meeting may have been deleted while the provider was working.
        guard self.libraryItem(id) != nil else { return nil }
        do {
            return try await editChecked(id) { try $0.finishNaming(title, suffix: suffix, startedWith: meeting) }
        } catch StoreError.notFound { return nil }
    }

    // MARK: - Settings and models

    @ObservationIgnored private var settingsRevision = 0

    @discardableResult
    func saveSettings(_ updated: AppSettings) async -> Bool {
        let previousModel = settings.transcription.model
        settingsRevision += 1
        return await saveSettings(updated, revision: settingsRevision, previousModel: previousModel)
    }

    private func saveSettings(_ updated: AppSettings, revision: Int, previousModel: String) async -> Bool {
        guard settingsRevision == revision else { return true }
        do {
            let saved = try await store.saveSettings(updated)
            guard settingsRevision == revision else { return true }
            settings = saved
            await agentJobs.setLimit(saved.summary.concurrency)
            guard settingsRevision == revision else { return true }
            syncCommandServer()
            meetingReminder.sync(model: self)
            if saved.transcription.model != previousModel {
                await refreshEnvironment()
            }
            return true
        } catch {
            if settingsRevision == revision { report(error) }
            return false
        }
    }

    /// Publish the delta immediately like a UI edit, so subsequent edits include it. The
    /// ordinary save path treats a superseded revision as success for a UI caller. A command
    /// must additionally verify its own revision and read back the exact normalized value.
    func setPreference(_ key: CommandSettings.Writable, value: String) async throws -> CLIResponse {
        let previous = settings
        let updated = try key.applying(value, to: previous)
        settings = updated
        settingsRevision += 1
        let revision = settingsRevision
        guard await saveSettings(updated, revision: revision, previousModel: previous.transcription.model) else {
            if revision == settingsRevision { settings = previous }
            throw CLIError.failed("The preference could not be saved.")
        }
        let persisted = try await store.settings()
        guard revision == settingsRevision else {
            throw CLIError.busy("Another settings edit superseded this save. Check the current value in Settings.")
        }
        return try key.confirmation(expected: updated, current: settings, persisted: persisted)
    }

    /// Shows a settings change at once, then saves it. A failed save puts the earlier value back.
    func changeSettings(_ change: (inout AppSettings) -> Void) {
        let previous = settings
        var updated = settings
        change(&updated)
        guard updated != previous else { return }
        settings = updated
        settingsRevision += 1
        let revision = settingsRevision
        Task {
            let saved = await saveSettings(updated, revision: revision, previousModel: previous.transcription.model)
            if !saved, settingsRevision == revision { settings = previous }
        }
    }

    func installModel() async {
        guard !installing, !meetings.contains(where: { $0.status.isBusy }) else {
            alertMessage = "Wait for current processing to finish before installing models."
            return
        }
        installing = true
        installProgress = 0
        installError = nil
        installDetail = "Preparing local model download"
        await refreshEnvironment()
        let model = settings.transcription.model
        let installer = workspace!.installer
        installTask = await queue.enqueue { [self] in
            do {
                // The detector is 2 MB against the engine's 1.26 GB, so it downloads first
                // and its progress occupies only the first slice of the bar.
                try await installer.install(model: SpeechCatalog.vadModel) { update in
                    Task { @MainActor [self] in
                        self.installProgress = update.fraction * 2
                        self.installDetail = update.detail
                        self.speech.progress = self.installProgress
                        self.speech.detail = update.detail
                    }
                }
                try await installer.install(model: model) { update in
                    Task { @MainActor [self] in
                        self.installProgress = 2 + update.fraction * 98
                        self.installDetail = update.detail
                        self.speech.progress = self.installProgress
                        self.speech.detail = update.detail
                    }
                }
                await MainActor.run { [self] in
                    self.installing = false
                    self.installProgress = 100
                    self.installError = nil
                    self.installDetail = nil
                    Task { await self.refreshEnvironment() }
                }
            } catch {
                await MainActor.run { [self] in
                    self.installing = false
                    self.installError = (error as? LocalizedError)?.errorDescription
                        ?? error.localizedDescription
                    self.installDetail = "Model setup failed. Try again."
                    Task { await self.refreshEnvironment() }
                }
            }
        }
    }

    func shutdown() async {
        retentionTask?.cancel()
        retentionTask = nil
        commands.stop()
        for run in transcriptions.values {
            run.cancellationRequested = true
            run.task?.cancel()
        }
        cancelVoiceJob()
        await workspace?.recorder.shutdown()
    }

    /// Settings → Command line can switch the command interface on and off without a relaunch.
    private func syncCommandServer() {
        guard isReady else { return }
        if settings.cli.enabled {
            commands.start(model: self)
        } else {
            commands.stop()
        }
    }
}
