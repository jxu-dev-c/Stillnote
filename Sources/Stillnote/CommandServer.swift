import Foundation
import StillnoteCore

/// Serves `stillnote` commands over a Unix domain socket in the library directory.
///
/// Every change arrives here rather than being written to SQLite by the CLI, for two reasons:
/// `Store.update` is a read-modify-write over a whole meeting document, so a second writer would
/// silently drop the app's concurrent edits; and `AppModel.meetings` is the interface's only
/// source of truth, with no file watcher, so an external write would stay invisible until relaunch.
/// Routing through `AppModel` means a correction made in the terminal appears in the open window.
@MainActor
final class CommandServer {
    private weak var model: AppModel?
    private var service: CommandService?
    // MainActor is reentrant. Hold one mutation permit across awaits so a second command
    // cannot act on data the first is still changing. Reads never occupy this permit.
    private let mutations = AgentJobLimiter(limit: 1)

    var socketPath: String? { service?.path }

    deinit { service?.stop() }

    /// Called once the app has a store and a recorder; commands that arrive before then are
    /// refused rather than reaching a half-built workspace.
    func start(model: AppModel) {
        guard service == nil, model.settings.cli.enabled else { return }
        let path = model.paths.commandSocketURL.path
        do {
            self.model = model
            service = try CommandService(path: path) { [weak self] request in
                guard let self else { return CLIError.unavailable("Stillnote is shutting down.").response }
                return await self.handle(request)
            }
        } catch {
            // A missing command socket must never stop the app from opening. The most likely
            // cause is a second instance, which is already serving this library.
            NSLog("Stillnote: the command interface is unavailable (%@)", error.localizedDescription)
        }
    }

    func stop() {
        service?.stop()
        service = nil
        model = nil
    }

    // MARK: - Dispatch

    func handle(_ request: CLIRequest) async -> CLIResponse {
        let response: CLIResponse
        let isRead = request.command == ["status"] || request.command == ["record", "status"]
            || request.command == ["devices"] || CommandCatalog.spec(for: request.command)?.requiresApp == false
        if isRead {
            response = await dispatch(request)
        } else {
            response = await mutations.run { await self.dispatch(request) }
        }
        return response.advising(request)
    }

    private func dispatch(_ request: CLIRequest) async -> CLIResponse {
        guard let model, !Task.isCancelled else {
            return CLIResponse(code: .unavailable, message: "Stillnote is shutting down.")
        }
        guard model.settings.cli.enabled else {
            return CLIResponse(
                code: .unavailable,
                message: "Stillnote's command interface is switched off in Settings → Command line."
            )
        }
        guard model.isReady else {
            return CLIResponse(
                code: .notReady,
                message: "Stillnote is still opening its library. Try again in a moment."
            )
        }
        do {
            if request.command == ["status"] || request.command == ["record", "status"] || request.command == ["devices"] {
                return try await run(request, model: model)
            }
            if CommandCatalog.spec(for: request.command)?.requiresApp == false,
               let response = try await CommandRunner.read(request, store: model.store) { return response }
            guard model.splittingMeetings.isEmpty else {
                throw CLIError.busy("Wait for recording splitting to finish before changing the library.")
            }
            return try await run(request, model: model)
        } catch {
            return CLIResponse.failure(error)
        }
    }

    private func run(_ request: CLIRequest, model: AppModel) async throws -> CLIResponse {
        switch request.command {
        case ["status"]:
            return try CommandRunner.statusResponse(StatusPayload(
                running: true, ready: model.isReady,
                version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
                dataDirectory: model.paths.dataDirectory.path,
                socket: socketPath ?? model.paths.commandSocketURL.path,
                meetings: model.meetings.count, speechReady: model.speech.ready,
                speechDetail: model.speech.detail, recording: model.recorder.session?.status.isActive ?? false,
                transcribing: model.isTranscribing, summaryProvider: model.settings.summary.provider.rawValue,
                captureAvailable: model.capabilities.available
            ))
        case ["devices"]:
            return try .success(render(model.capabilities), DevicesPayload(model.capabilities))
        case ["settings", "set"]:
            guard request.positionals.count == 2, request.values.isEmpty, request.flags.isEmpty,
                  let key = CommandSettings.Writable(rawValue: request.positionals[0]) else {
                throw CLIError.usage("Choose one writable preference from 'stillnote settings set --help'.")
            }
            return try await model.setPreference(key, value: request.positionals[1])
        case ["actions", "set-status"]:
            guard request.positionals.count == 3, ["open", "done"].contains(request.positionals[2]) else {
                throw CLIError.usage("Give a meeting, an item reference and either done or open.")
            }
            let meeting = try await resolve(request, model: model)
            try requireIdle(meeting)
            let target = request.positionals[2]
            let saved = try await model.editChecked(meeting.id, skipUnchanged: true) {
                try $0.setActionStatus(request.positionals[1], completed: target == "done")
            }
            return try meetingResponse("Action item is \(target) in '\(saved.title)'.", saved)
        case ["meeting", "delete"]:
            guard request.has("yes"), request.positionals.count == 1 else {
                throw CLIError.usage("Confirm one saved meeting with --yes to move it to Recently Deleted.")
            }
            let meeting = try await resolve(request, model: model)
            if let blocker = model.deletionBlocker(meeting.id) { throw CLIError.busy(blocker) }
            guard await model.delete(meeting.id) else {
                throw CLIError.failed(model.alertMessage ?? "Moving the meeting to Recently Deleted failed.")
            }
            struct Recovery: Encodable { let id: String; let location: String; let retention_days: Int }
            let days = Int(DeletedMeeting.retention / 86400)
            return try .success("Moved \(meeting.id) to Recently Deleted. Restore it there within \(days) days.",
                                Recovery(id: meeting.id, location: "Recently Deleted", retention_days: days))
        case ["meeting", "rename"], ["link", "add"], ["link", "remove"]:
            return try await editMeeting(request, model: model)
        case ["transcript", "replace"]:
            return try await replace(request, model: model)
        case ["transcript", "set"]:
            return try await setSegment(request, model: model)
        case ["speaker", "rename"]:
            return try await renameSpeaker(request, model: model)
        case ["speaker", "add"]:
            return try await addSpeaker(request, model: model)
        case ["speaker", "update"]:
            return try await updateSpeaker(request, model: model)
        case ["speaker", "delete"]:
            return try await deleteSpeaker(request, model: model)
        case ["speaker", "assign"]:
            return try await assignSpeaker(request, model: model)
        case ["speaker", "learn"]:
            return try await learnVoices(request, model: model)
        case ["speaker", "autotag"]:
            return try await autoTag(request, model: model)
        case ["tag", "create"]:
            return try await createTag(request, model: model)
        case ["tag", "apply"]:
            return try await applyTag(request, model: model, adding: true)
        case ["tag", "remove"]:
            return try await applyTag(request, model: model, adding: false)
        case ["tag", "auto"]:
            return try await suggestTags(request, model: model)
        case ["summary", "set"]:
            return try await setSummary(request, model: model)
        case ["notes", "set"]:
            return try await setNotes(request, model: model)
        case ["import"]:
            return try await importFile(request, model: model)
        case ["transcribe", "cancel"]:
            let meeting = try await resolve(request, model: model)
            let accepted = await model.cancelTranscription(meeting.id)
            struct Cancellation: Encodable { let id: String; let accepted: Bool }
            let message = accepted
                ? "Cancellation requested. Check 'stillnote show \(meeting.id)' for completion."
                : "No active transcription for \(meeting.id)."
            return try .success(message, Cancellation(id: meeting.id, accepted: accepted))
        case ["transcribe"]:
            return try await transcribe(request, model: model)
        case ["summarize"]:
            return try await summarize(request, model: model)
        case ["name"]:
            return try await name(request, model: model)
        case ["process"]:
            return try await process(request, model: model)
        case ["record", "status"]:
            let payload = RecordPayload(session: model.recorder.session)
            return try CommandRunner.recordResponse(CommandRunner.render(payload), payload)
        case ["record", "start"]:
            return try await recordStart(request, model: model)
        case ["record", "stop"]:
            return try await recordStop(request, model: model)
        case ["record", "pause"], ["record", "resume"], ["record", "discard"]:
            return try await recordTransition(request, model: model)
        default:
            throw CLIError.usage("'\(request.command.joined(separator: " "))' is not a command this app serves.")
        }
    }

    // MARK: - Helpers

    /// A meeting's details, with its tag names.
    private func meetingResponse(_ message: String, _ meeting: Meeting) throws -> CLIResponse {
        try CommandRunner.meetingResponse(message, meeting, tags: model?.tags ?? [])
    }

    private func resolve(_ request: CLIRequest, model: AppModel) async throws -> Meeting {
        guard let reference = request.positionals.first else {
            throw CLIError.usage("Name a meeting, or use 'latest'.")
        }
        return try await model.store.resolveMeeting(reference)
    }

    private func requireIdle(_ meeting: Meeting) throws {
        guard !meeting.status.isBusy else {
            throw CLIError.busy("'\(meeting.title)' is \(meeting.status.rawValue). Wait for it to finish.")
        }
    }

    /// `AppModel.edit` reports failures through the interface's alert rather than throwing, so a
    /// nil result here means the store rejected the change.
    private func edited(_ meeting: Meeting?, _ what: String) throws -> Meeting {
        guard let meeting else { throw CLIError.failed("\(what) could not be saved.") }
        return meeting
    }

    private func render(_ capabilities: CaptureCapabilities) -> String {
        var lines: [String] = []
        if !capabilities.available {
            lines.append(capabilities.reason ?? "Recording is unavailable on this Mac.")
        }
        lines.append("Microphones:")
        lines += capabilities.microphones.isEmpty
            ? ["  (none found)"]
            : capabilities.microphones.map { "  \($0.id)  \($0.name)" }
        lines.append("Displays:")
        lines += capabilities.displays.isEmpty
            ? ["  (none found)"]
            : capabilities.displays.map { "  \($0.id)  \($0.name)" }
        return lines.joined(separator: "\n")
    }

    private func editMeeting(_ request: CLIRequest, model: AppModel) async throws -> CLIResponse {
        let meeting = try await resolve(request, model: model)
        do {
            if request.command == ["meeting", "rename"] {
                guard let title = request.value("title") else { throw CLIError.usage("Give --title <text>.") }
                let saved = try await model.renameMeeting(meeting.id, title: title)
                return try meetingResponse("Renamed the meeting to '\(saved.title)'.", saved)
            }
            guard request.positionals.count == 2 else { throw CLIError.usage("Give a meeting and link URL.") }
            let address = request.positionals[1]
            if request.command == ["link", "add"] {
                let saved = try await model.saveLink(meeting, address: address, title: request.value("title") ?? "")
                return try meetingResponse("Added the link to '\(saved.title)'.", saved)
            }
            let saved = try await model.removeLink(meeting.id, address: address)
            return try meetingResponse("Removed the link from '\(saved.title)'.", saved)
        } catch let error as ValidationError {
            throw CLIError.usage(error.message)
        }
    }

    // MARK: - Transcript

    private func replace(_ request: CLIRequest, model: AppModel) async throws -> CLIResponse {
        guard request.positionals.count == 2 else {
            throw CLIError.usage("Give the text to find and the text to put in its place.")
        }
        let scoped = request.value("meeting")
        guard scoped != nil || request.has("all") else {
            throw CLIError.usage(
                "Choose a scope: --meeting <id> for one meeting, or --all for every transcript."
            )
        }
        guard !(scoped != nil && request.has("all")) else {
            throw CLIError.usage("Use either --meeting or --all, not both.")
        }
        let options = ReplaceOptions(
            find: request.positionals[0], replacement: request.positionals[1],
            regex: request.has("regex"), ignoreCase: request.has("ignore-case"),
            wholeWord: request.has("whole-word")
        )
        let targets: [Meeting]
        if let scoped {
            let meeting = try await model.store.resolveMeeting(scoped)
            try requireIdle(meeting)
            targets = [meeting]
        } else {
            // A busy meeting is skipped rather than failing the whole sweep: its transcript is
            // about to be rewritten by the job that owns it.
            targets = try await model.store.list().filter { !$0.status.isBusy }
        }
        let dryRun = request.has("dry-run")
        var changes: [ReplaceChange] = []
        var invalidated = false
        for meeting in targets {
            let outcome = try TranscriptEdit.preview(meeting, options: options)
            guard !outcome.isEmpty else { continue }
            guard !dryRun else {
                if meeting.summary != nil { invalidated = true }
                changes.append(ReplaceChange(id: meeting.id, title: meeting.title, outcome: outcome))
                continue
            }
            // The store's mutation closure cannot throw, so carry the result out rather than
            // discarding an error the preview did not already catch.
            var applied: Result<ReplaceOutcome, Error>?
            let saved = await model.edit(meeting.id) { meeting in
                applied = Result { try TranscriptEdit.replace(in: &meeting, options: options) }
            }
            _ = try edited(saved, "The transcript correction")
            guard let applied = try applied?.get(), !applied.isEmpty else { continue }
            if meeting.summary != nil { invalidated = true }
            changes.append(ReplaceChange(id: meeting.id, title: meeting.title, outcome: applied))
        }
        return try CommandRunner.replaceResponse(ReplacePayload(
            find: options.find, replacement: options.replacement, dryRun: dryRun, changes: changes,
            summaryInvalidated: invalidated
        ))
    }

    private func setSegment(_ request: CLIRequest, model: AppModel) async throws -> CLIResponse {
        let meeting = try await resolve(request, model: model)
        try requireIdle(meeting)
        guard let segmentID = request.value("segment") else {
            throw CLIError.usage("Name the segment with --segment. 'stillnote show <id> --segments' lists them.")
        }
        guard let index = meeting.segments.firstIndex(where: { $0.id == segmentID }) else {
            throw CLIError.notFound("'\(meeting.title)' has no segment '\(segmentID)'.")
        }
        let text = request.value("text")
        let speaker = request.value("speaker")
        guard text != nil || speaker != nil else {
            throw CLIError.usage("Give --text, --speaker, or both.")
        }
        if let speaker, meeting.speakers[speaker] == nil {
            let known = meeting.orderedSpeakerIDs().joined(separator: ", ")
            throw CLIError.usage("'\(speaker)' is not a speaker in this meeting. Known speakers: \(known).")
        }
        if let text, text.count > Validation.maxSegmentTextLength {
            throw CLIError.usage("That segment text is too long to save.")
        }
        let saved = try edited(
            await model.editTranscriptReturning(meeting.id) { meeting in
                if let text { meeting.segments[index].text = text }
                if let speaker { meeting.segments[index].speaker = speaker }
            },
            "The segment"
        )
        return try meetingResponse(
            "Updated segment \(segmentID) in '\(saved.title)'."
                + (saved.summary == nil && meeting.summary != nil
                    ? " Its summary was cleared; run 'stillnote summarize \(saved.id) --allow-remote' to rebuild one."
                    : ""),
            saved
        )
    }

    private func renameSpeaker(_ request: CLIRequest, model: AppModel) async throws -> CLIResponse {
        let meeting = try await resolve(request, model: model)
        try requireIdle(meeting)
        guard let speakerID = request.value("speaker"), let name = request.value("name") else {
            throw CLIError.usage("Give --speaker <id> and --name <name>. 'stillnote show <id>' lists speakers.")
        }
        guard meeting.speakers[speakerID] != nil else {
            let known = meeting.orderedSpeakerIDs().joined(separator: ", ")
            throw CLIError.notFound("'\(speakerID)' is not a speaker in this meeting. Known speakers: \(known).")
        }
        // Reuses the store's own rename path, which validates the name and clears a summary that
        // quoted the old one in exactly the way the interface does.
        try await model.assignSpeakerProfile(
            nil, meetingID: meeting.id, speakerID: speakerID, localName: name
        )
        guard let saved = try? await model.store.get(meeting.id) else {
            throw CLIError.failed("The speaker rename could not be read back.")
        }
        return try meetingResponse(
            "Renamed \(speakerID) to '\(saved.speakerName(speakerID))' in '\(saved.title)'.", saved
        )
    }

    // MARK: - Speaker profiles

    private func profile(_ request: CLIRequest, model: AppModel) throws -> SpeakerProfile {
        guard let reference = request.positionals.first else {
            throw CLIError.usage("Name a speaker profile. 'stillnote speaker list' lists them.")
        }
        return try SpeakerQuery.resolve(reference, in: model.speakerProfiles)
    }

    /// Profile validation speaks to whoever typed the value, so it is a usage error, not a failure.
    private func saving<Value>(_ body: () async throws -> Value) async throws -> Value {
        do {
            return try await body()
        } catch let error as ValidationError {
            throw CLIError.usage(error.message)
        }
    }

    private func addSpeaker(_ request: CLIRequest, model: AppModel) async throws -> CLIResponse {
        guard let name = request.value("name") else {
            throw CLIError.usage("Give the new speaker a --name.")
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // Resolving by name must stay unambiguous, so a second profile with the same name is refused.
        if let existing = model.speakerProfiles.first(where: { $0.name.lowercased() == trimmed.lowercased() }) {
            throw CLIError.usage(
                "A speaker profile called '\(existing.name)' already exists (\(existing.id)). "
                    + "Change it with 'stillnote speaker update \(existing.id)'."
            )
        }
        let draft = SpeakerProfile(
            name: name, email: request.value("email") ?? "", phone: request.value("phone") ?? ""
        )
        let saved = try await saving { try await model.saveSpeakerProfile(draft) }
        return try CommandRunner.speakerResponse(
            "Saved speaker profile '\(saved.name)'.", saved, meetings: try await model.store.list()
        )
    }

    private func updateSpeaker(_ request: CLIRequest, model: AppModel) async throws -> CLIResponse {
        var profile = try profile(request, model: model)
        let name = request.value("name"), email = request.value("email"), phone = request.value("phone")
        guard name != nil || email != nil || phone != nil else {
            throw CLIError.usage("Give --name, --email, --phone, or any of them. An empty value clears email or phone.")
        }
        if let name {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if let clash = model.speakerProfiles.first(where: {
                $0.id != profile.id && $0.name.lowercased() == trimmed.lowercased()
            }) {
                throw CLIError.usage("Another speaker profile is already called '\(clash.name)' (\(clash.id)).")
            }
            profile.name = name
        }
        if let email { profile.email = email }
        if let phone { profile.phone = phone }
        let saved = try await saving { try await model.saveSpeakerProfile(profile) }
        var message = "Updated speaker profile '\(saved.name)'."
        if name != nil {
            // Matches the settings screen: meetings keep the names they were saved with.
            message += " Meetings keep the speaker names they already show; "
                + "'stillnote speaker assign' relinks one to pick up the new name."
        }
        return try CommandRunner.speakerResponse(message, saved, meetings: try await model.store.list())
    }

    private func deleteSpeaker(_ request: CLIRequest, model: AppModel) async throws -> CLIResponse {
        let profile = try profile(request, model: model)
        let unlinked = try await model.deleteSpeakerProfile(profile.id)
        var message = "Deleted speaker profile '\(profile.name)'."
        if !unlinked.isEmpty {
            message += " It was unlinked from \(unlinked.count) meeting(s), which keep the name '\(profile.name)'."
        }
        let payload = SpeakerProfilePayload(
            profile, appearances: SpeakerQuery.appearances(of: profile.id, in: unlinked), includeMeetings: true
        )
        return try .success(message, payload)
    }

    private func assignSpeaker(_ request: CLIRequest, model: AppModel) async throws -> CLIResponse {
        let meeting = try await resolve(request, model: model)
        try requireIdle(meeting)
        guard let speakerID = request.value("speaker") else {
            throw CLIError.usage("Give --speaker <id>. 'stillnote show <id>' lists a meeting's speakers.")
        }
        guard meeting.speakers[speakerID] != nil else {
            let known = meeting.orderedSpeakerIDs().joined(separator: ", ")
            throw CLIError.notFound("'\(speakerID)' is not a speaker in this meeting. Known speakers: \(known).")
        }
        let reference = request.value("profile")
        guard (reference != nil) != request.has("none") else {
            throw CLIError.usage("Give either --profile <profile> to link a saved profile, or --none to unlink.")
        }
        let profile = try reference.map { try SpeakerQuery.resolve($0, in: model.speakerProfiles) }
        try await saving {
            try await model.assignSpeakerProfile(profile?.id, meetingID: meeting.id, speakerID: speakerID)
        }
        guard let saved = try? await model.store.get(meeting.id) else {
            throw CLIError.failed("The speaker change could not be read back.")
        }
        var message = profile.map { "Linked \(speakerID) in '\(saved.title)' to '\($0.name)'." }
            ?? "Unlinked \(speakerID) in '\(saved.title)' from its speaker profile. It keeps the name '\(saved.speakerName(speakerID))'."
        if meeting.summary != nil, saved.summary == nil {
            message += " Its summary was cleared; run 'stillnote summarize \(saved.id) --allow-remote' to rebuild one."
        }
        return try meetingResponse(message, saved)
    }

    // MARK: - Voice recognition

    private func learnVoices(_ request: CLIRequest, model: AppModel) async throws -> CLIResponse {
        guard model.learnVoices() else {
            throw CLIError.busy("Stillnote is already learning voices or auto-tagging. Try again when it finishes.")
        }
        guard request.has("wait") else {
            return try CommandRunner.voicesResponse(
                "Learning voices in the background. Run 'stillnote speaker voices' to see the result.",
                try await model.store.voiceModel(), settings: model.settings
            )
        }
        await model.voiceTask?.value
        return try CommandRunner.voicesResponse(
            model.voiceStatusMessage, try await model.store.voiceModel(), settings: model.settings
        )
    }

    private func autoTag(_ request: CLIRequest, model: AppModel) async throws -> CLIResponse {
        let all = request.has("all")
        guard all != (request.positionals.first != nil) else {
            throw CLIError.usage("Name one meeting, or use --all for every meeting with untagged speakers.")
        }
        guard model.voiceModel != nil else {
            throw CLIError.failed("No voices learned yet. Run 'stillnote speaker learn --wait' first.")
        }
        guard model.voiceJob == nil else {
            throw CLIError.busy("Stillnote is already learning voices or auto-tagging. Try again when it finishes.")
        }
        let dryRun = request.has("dry-run")
        let ids: [String]
        if all {
            ids = try await model.autoTagCandidates()
        } else {
            let meeting = try await resolve(request, model: model)
            try requireIdle(meeting)
            ids = [meeting.id]
        }
        let names = Dictionary(uniqueKeysWithValues: model.speakerProfiles.map { ($0.id, $0.name) })
        var meetings: [AutoTagMeetingPayload] = []
        var skipped: [AutoTagSkip] = []
        for id in ids {
            do {
                let before = try await model.store.get(id)
                let outcome = try await model.autoTag(id, dryRun: dryRun)
                let after = try await model.store.get(id)
                meetings.append(AutoTagMeetingPayload(
                    outcome, title: after.title, summaryCleared: before.summary != nil && after.summary == nil, names: names
                ))
            } catch where all && !Task.isCancelled {
                // A meeting deleted meanwhile is simply gone; any other failure is reported.
                guard let meeting = try? await model.store.get(id) else { continue }
                skipped.append(AutoTagSkip(
                    id: id, title: meeting.title,
                    reason: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                ))
            }
        }
        return try CommandRunner.autoTagResponse(AutoTagPayload(dryRun: dryRun, meetings: meetings, skipped: skipped))
    }

    // MARK: - Summary and notes

    private func setSummary(_ request: CLIRequest, model: AppModel) async throws -> CLIResponse {
        let meeting = try await resolve(request, model: model)
        try requireIdle(meeting)
        if request.has("json-stdin") {
            guard let body = request.standardInput, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw CLIError.usage("--json-stdin expects a summary document on stdin.") }
            let replacement: MeetingSummary
            do {
                replacement = try JSONDecoder().decode(MeetingSummary.self, from: Data(body.utf8))
            } catch {
                throw CLIError.usage(
                    "That is not a summary document. It needs overview, key_points, decisions, "
                        + "action_items, provider, model, and generated_at."
                )
            }
            let saved = try edited(
                await model.edit(meeting.id) { $0.summary = replacement; $0.status = .complete },
                "The summary"
            )
            return try meetingResponse("Replaced the summary of '\(saved.title)'.", saved)
        }
        guard let overview = request.value("overview") else {
            throw CLIError.usage("Give --overview <text>, or --json-stdin with a full summary document.")
        }
        guard var summary = meeting.summary else {
            throw CLIError.usage(
                "'\(meeting.title)' has no summary to edit. Use --json-stdin to write a whole one, or "
                    + "'stillnote summarize \(meeting.id) --allow-remote' to generate it."
            )
        }
        summary.overview = overview
        let saved = try edited(await model.edit(meeting.id) { $0.summary = summary }, "The summary")
        return try meetingResponse("Updated the overview of '\(saved.title)'.", saved)
    }

    private func setNotes(_ request: CLIRequest, model: AppModel) async throws -> CLIResponse {
        let meeting = try await resolve(request, model: model)
        let text: String
        if request.has("stdin") {
            guard let body = request.standardInput else { throw CLIError.usage("--stdin expects notes on stdin.") }
            text = body
        } else if let value = request.value("text") {
            text = value
        } else {
            throw CLIError.usage("Give --text <notes>, or --stdin to read them from a pipe.")
        }
        guard text.count <= Validation.maxNotesLength else {
            throw CLIError.usage("Notes must be at most \(Validation.maxNotesLength) characters.")
        }
        let saved = try edited(await model.edit(meeting.id) { $0.notes = text }, "The notes")
        // The window keeps an unsaved draft in UserDefaults; leaving it would let a stale draft
        // overwrite this on the next autosave.
        model.discardNotesDraft(saved.id)
        return try .success(
            text.isEmpty ? "Cleared the notes on '\(saved.title)'." : "Saved notes on '\(saved.title)'.",
            TextPayload(id: saved.id, text: text)
        )
    }

    // MARK: - Jobs

    private func importFile(_ request: CLIRequest, model: AppModel) async throws -> CLIResponse {
        guard let path = request.positionals.first, path.hasPrefix("/"), !path.utf8.contains(0) else {
            throw CLIError.usage("Provide the absolute path to a local recording.")
        }
        let defaults = model.settings.transcription
        do {
            let saved = try await model.importRecording(
                from: URL(fileURLWithPath: path), title: request.value("title") ?? "",
                language: request.value("language") ?? defaults.language,
                speakerCount: try request.integer("speakers") ?? defaults.speakerCount
            )
            struct Receipt: Encodable { let id: String; let title: String; let transcribing: Bool }
            let meeting = saved.meeting
            let note = saved.transcribing ? "Transcription is queued."
                : "Transcription was skipped. Check the local speech model, then transcribe this saved ID."
            return try .success("Imported '\(meeting.title)' as \(meeting.id). \(note)",
                                Receipt(id: meeting.id, title: meeting.title, transcribing: saved.transcribing))
        } catch let error as ValidationError {
            throw CLIError.usage(error.message)
        }
    }

    private func transcribe(_ request: CLIRequest, model: AppModel) async throws -> CLIResponse {
        let meeting = try await resolve(request, model: model)
        try requireIdle(meeting)
        guard model.speech.ready else { throw CLIError.failed(model.speech.detail) }
        let language = try request.value("language").map { try Validation.language($0) }
        // Int?? distinguishes "leave the meeting's own setting alone" (outer nil) from "set it",
        // including setting it back to automatic. Spell that out rather than leaning on inference.
        let speakers = try Validation.speakerCount(try request.integer("speakers"))
        let speakerOverride: Int?? = request.value("speakers") == nil ? nil : .some(speakers)
        guard let queued = await model.transcribe(meeting.id, language: language, speakerCount: speakerOverride) else {
            throw CLIError.failed(model.alertMessage ?? "Transcription could not be queued.")
        }
        return try meetingResponse(
            "Queued local transcription for '\(queued.title)'. Check 'stillnote show \(queued.id)' for progress.",
            queued
        )
    }

    private func summarize(_ request: CLIRequest, model: AppModel) async throws -> CLIResponse {
        let meeting = try await resolve(request, model: model)
        try requireIdle(meeting)
        guard meeting.segments.isEmpty == false else {
            throw CLIError.usage("Transcribe '\(meeting.title)' before summarizing it.")
        }
        // In the window, the person choosing a provider in Settings is the consent. A command may
        // come from an agent instead, so the flag keeps a summary from being sent on its behalf.
        try requireConsent(request, model: model, "Summarizing sends this transcript")
        let options = try request.summarySettings(over: model.settings.summary)
        guard let queued = await model.summarize(meeting.id, allowRemote: true, requestSettings: options) else {
            throw CLIError.failed(model.alertMessage ?? "The summary could not be queued.")
        }
        let receipt = QueuedSummary(options)
        return try CommandRunner.meetingResponse(
            "Queued a summary for '\(queued.title)' via \(receipt.provider) (\(receipt.model), \(receipt.effort)). "
                + "Check 'stillnote summary show \(queued.id)' shortly.",
            queued, tags: model.tags, queuedSummary: receipt
        )
    }

    private func requireConsent(_ request: CLIRequest, model: AppModel, _ what: String) throws {
        guard request.has("allow-remote") else {
            throw CLIError.usage(
                "\(what) to the configured agent CLI (\(model.settings.summary.provider.rawValue)). "
                    + "Pass --allow-remote to consent."
            )
        }
    }

    private func name(_ request: CLIRequest, model: AppModel) async throws -> CLIResponse {
        let meeting = try await resolve(request, model: model)
        try requireIdle(meeting)
        guard !meeting.segments.isEmpty else {
            throw CLIError.usage("Transcribe '\(meeting.title)' before naming it.")
        }
        try requireConsent(request, model: model, "Naming sends this transcript")
        let named: Meeting?
        do {
            named = try await model.nameMeeting(meeting.id, allowRemote: true)
        } catch let error as SummaryError {
            throw CLIError.failed(error.message)
        } catch let error as ValidationError {
            throw CLIError.failed(error.message)
        }
        guard let named else {
            throw CLIError.busy("'\(meeting.title)' is already being named or split. Try again when it finishes.")
        }
        return try meetingResponse("Named '\(meeting.title)' as '\(named.title)'.", named)
    }

    /// Stop, Transcribe & Summarize for meetings already in the library. Each meeting resumes
    /// where it stopped (see `ProcessPlan`) and goes through the same `AppModel` calls as the
    /// window's pipeline, so splitting, auto-tagging, and naming behave identically.
    private func process(_ request: CLIRequest, model: AppModel) async throws -> CLIResponse {
        let all = request.has("all")
        guard all != (request.positionals.first != nil) else {
            throw CLIError.usage("Name one meeting, or use --all for every meeting not yet summarized.")
        }
        if !all, let option = ["status", "since", "until", "limit"].first(where: { request.value($0) != nil }) {
            throw CLIError.usage("--\(option) narrows --all; it does not apply to one named meeting.")
        }
        let dryRun = request.has("dry-run")
        if !dryRun { try requireConsent(request, model: model, "Processing sends each transcript") }
        let split = !request.has("no-split")
        let name = !request.has("keep-title")
        let threshold = model.settings.splitThresholdMinutes

        var steps: [ProcessStep] = []
        var skipped: [ProcessSkip] = []
        if all {
            let statuses = try ProcessPlan.statuses(request.value("status"))
            let candidates = ProcessPlan.candidates(
                try await model.store.list(), statuses: statuses, filter: try CommandRunner.filter(request)
            )
            for meeting in candidates {
                do {
                    steps.append(try ProcessPlan.step(meeting, splitThresholdMinutes: threshold, split: split, name: name))
                } catch {
                    skipped.append(ProcessSkip(id: meeting.id, title: meeting.title, reason: error.localizedDescription))
                }
            }
        } else {
            let meeting = try await resolve(request, model: model)
            steps = [try ProcessPlan.step(meeting, splitThresholdMinutes: threshold, split: split, name: name)]
        }
        if dryRun {
            return try CommandRunner.processResponse(ProcessPayload(dryRun: true, meetings: steps, skipped: skipped))
        }
        if steps.contains(where: { $0.stage == .transcribe }), !model.speech.ready {
            throw CLIError.failed(model.speech.detail)
        }

        var queued: [ProcessStep] = []
        for var step in steps {
            // Read again: the window may have changed or deleted it while earlier ones were split.
            guard let meeting = try? await model.store.get(step.id) else { continue }
            let alertBefore = model.alertMessage
            let targets: [String]
            if (try? ProcessPlan.stage(for: meeting)) != step.stage {
                targets = []
            } else if step.stage == .transcribe {
                targets = await model.processRecording(meeting, split: split, name: name).map(\.id)
            } else {
                await model.summarize(meeting.id, allowRemote: true, thenNameWithSuffix: name ? "" : nil)
                targets = [meeting.id]
            }
            step.parts = max(1, targets.count)
            step.queued = targets.filter { model.libraryItem($0)?.status.isBusy == true }
            if step.queued.isEmpty {
                let reason = model.alertMessage != alertBefore ? model.alertMessage : nil
                skipped.append(ProcessSkip(
                    id: step.id, title: step.title,
                    reason: reason ?? "It changed while the batch was being queued, or could not be queued."
                ))
            } else {
                queued.append(step)
            }
        }
        if !all, queued.isEmpty, let skip = skipped.first {
            throw CLIError.failed(skip.reason)
        }
        return try CommandRunner.processResponse(ProcessPayload(dryRun: false, meetings: queued, skipped: skipped))
    }

    // MARK: - Tags

    private func createTag(_ request: CLIRequest, model: AppModel) async throws -> CLIResponse {
        guard let name = request.value("name") else { throw CLIError.usage("Give the new tag a --name.") }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // Resolving by name must stay unambiguous, so a second tag with the same name is refused.
        if let existing = model.tags.first(where: { $0.name.lowercased() == trimmed.lowercased() }) {
            throw CLIError.usage("A tag called '\(existing.name)' already exists (\(existing.id)).")
        }
        let color = try request.value("color").map(TagQuery.color)
        let saved = try await saving { try await model.addTag(name: name, color: color) }
        return try CommandRunner.tagResponse(
            "Created tag '\(saved.name)'.", saved, tags: model.tags, meetings: try await model.store.list()
        )
    }

    private func applyTag(_ request: CLIRequest, model: AppModel, adding: Bool) async throws -> CLIResponse {
        guard let reference = request.value("tag") else {
            throw CLIError.usage("Name the tag with --tag. 'stillnote tag list' lists them.")
        }
        let tag = try TagQuery.resolve(reference, in: model.tags)
        let meeting = try await resolve(request, model: model)
        let has = meeting.tagIDs.contains(tag.id)
        if has == adding {
            return try meetingResponse(
                "'\(meeting.title)' \(adding ? "already carries" : "doesn't carry") '\(tag.name)'.", meeting
            )
        }
        let saved = try edited(await model.edit(meeting.id) { meeting in
            if adding { meeting.addTags([tag.id]) } else { meeting.removeTag(tag.id) }
        }, "The tag")
        return try meetingResponse(
            adding ? "Tagged '\(saved.title)' with '\(tag.name)'." : "Removed '\(tag.name)' from '\(saved.title)'.",
            saved
        )
    }

    /// `tag auto`: OpenAI picks from the existing tags. `--all` covers every untagged, transcribed
    /// meeting; `--dry-run` reports the picks without saving them but still sends the meetings.
    private func suggestTags(_ request: CLIRequest, model: AppModel) async throws -> CLIResponse {
        let all = request.has("all")
        guard all != (request.positionals.first != nil) else {
            throw CLIError.usage("Name one meeting, or use --all for every untagged meeting.")
        }
        guard request.has("allow-remote") else {
            throw CLIError.usage(
                "Suggesting tags sends each meeting's title and summary, or the opening of its transcript, "
                    + "to OpenAI (\(model.settings.tagging.model)). Pass --allow-remote to consent."
            )
        }
        guard !model.tags.isEmpty else {
            throw CLIError.usage("There are no tags to choose from. Create one with 'stillnote tag create --name <name>'.")
        }
        let dryRun = request.has("dry-run")
        var targets: [Meeting]
        if all {
            let ids = Set(model.untaggedMeetingIDs)
            targets = try await model.store.list().filter { ids.contains($0.id) }.sorted { $0.createdAt > $1.createdAt }
        } else {
            let meeting = try await resolve(request, model: model)
            try requireIdle(meeting)
            guard !meeting.segments.isEmpty else {
                throw CLIError.usage("Transcribe '\(meeting.title)' before suggesting tags for it.")
            }
            targets = [meeting]
        }
        var results: [TagSuggestionPayload] = []
        for meeting in targets {
            do {
                guard let suggestion = try await model.tagMeeting(meeting.id, allowRemote: true, dryRun: dryRun) else {
                    results.append(TagSuggestionPayload(
                        id: meeting.id, title: meeting.title, suggested: [], added: [],
                        tags: MeetingTag.names(of: meeting.tagIDs, in: model.tags),
                        error: "It is already being tagged or split, or was deleted."
                    ))
                    continue
                }
                results.append(TagSuggestionPayload(
                    id: meeting.id, title: suggestion.meeting.title,
                    suggested: MeetingTag.names(of: suggestion.suggested, in: model.tags),
                    added: MeetingTag.names(of: suggestion.added, in: model.tags),
                    tags: MeetingTag.names(of: suggestion.meeting.tagIDs, in: model.tags)
                ))
            } catch {
                let message = AppModel.taggingMessage(error)
                // One meeting asked for by name reports its failure directly; so does a failure
                // every remaining meeting would repeat, such as a missing or rejected key.
                if !all || Self.repeats(message) { throw CLIError.failed(message) }
                results.append(TagSuggestionPayload(
                    id: meeting.id, title: meeting.title, suggested: [], added: [],
                    tags: MeetingTag.names(of: meeting.tagIDs, in: model.tags), error: message
                ))
            }
        }
        return try CommandRunner.tagAutoResponse(TagAutoPayload(
            dryRun: dryRun, model: (try? model.settings.tagging.resolvedModel()) ?? model.settings.tagging.model,
            meetings: results
        ))
    }

    private static func repeats(_ message: String) -> Bool {
        ["API key", "OPENAI_API_KEY", "model name", "rate limiting", "Couldn't reach"].contains { message.contains($0) }
    }

    // MARK: - Recording

    private func recordStart(_ request: CLIRequest, model: AppModel) async throws -> CLIResponse {
        guard model.recorder.session == nil else {
            throw CLIError.busy(
                "A recording is already open. Save it with 'stillnote record stop' or drop it with "
                    + "'stillnote record discard'."
            )
        }
        let named = request.value("title")
        let title = try Validation.title(named ?? CaptureOptions.defaultTitle())
        var options = CaptureOptions(
            title: String(title.prefix(Validation.maxRecordingTitleLength)), automaticTitle: named == nil
        )
        options.language = try Validation.language(request.value("language") ?? model.settings.transcription.language)
        options.speakerCount = try Validation.speakerCount(
            try request.integer("speakers") ?? model.settings.transcription.speakerCount
        )
        options.systemAudio = !request.has("no-system-audio")
        options.screenVideo = request.has("screen-video")
        if let mic = request.value("mic") {
            guard let device = matchDevice(mic, in: model.capabilities.microphones) else {
                throw CLIError.notFound(
                    "No microphone matches '\(mic)'. Run 'stillnote devices' to list them."
                )
            }
            options.microphoneID = device.id
        }
        if let screen = request.value("screen") {
            guard let display = model.capabilities.displays.first(where: {
                String($0.id) == screen || $0.name.lowercased().contains(screen.lowercased())
            }) else {
                throw CLIError.notFound("No display matches '\(screen)'. Run 'stillnote devices' to list them.")
            }
            options.displayID = display.id
        }
        do {
            try await model.recorder.start(options: options)
        } catch {
            throw CLIError.failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
        let payload = RecordPayload(session: model.recorder.session)
        return try CommandRunner.recordResponse(
            "Recording '\(options.title)'. Stop it with 'stillnote record stop'.", payload
        )
    }

    private func recordStop(_ request: CLIRequest, model: AppModel) async throws -> CLIResponse {
        guard !request.has("no-transcribe") || !request.has("wait") else {
            throw CLIError.usage("Choose either --no-transcribe or --wait.")
        }
        guard model.recorder.session != nil else { throw CLIError.notFound("Nothing is recording.") }
        guard let meeting = await model.finishRecording() else {
            throw CLIError.failed(model.alertMessage ?? "The recording could not be saved.")
        }
        var transcribing = false
        if !request.has("no-transcribe"), model.speech.ready {
            transcribing = await model.transcribe(meeting.id) != nil
        }
        var message = "Saved '\(meeting.title)' as \(meeting.id) (\(Formatting.duration(meeting.duration)))."
        if transcribing {
            message += " Transcription is queued."
        } else if !request.has("no-transcribe") {
            message += " Transcription was skipped: \(model.speech.detail)"
        }
        if let warning = meeting.captureWarning {
            message += "\nWarning: \(warning)"
        }
        let payload = RecordPayload(
            session: nil, meetingID: meeting.id, transcribing: transcribing, warning: meeting.captureWarning
        )
        return try CommandRunner.recordResponse(message, payload)
    }

    private func recordTransition(_ request: CLIRequest, model: AppModel) async throws -> CLIResponse {
        guard let session = model.recorder.session else { throw CLIError.notFound("Nothing is recording.") }
        let action = request.command[1]
        switch action {
        case "pause":
            guard session.status == .recording else {
                throw CLIError.usage("This recording is \(session.status.rawValue), not recording.")
            }
            model.recorder.pause()
        case "resume":
            guard session.status == .paused else {
                throw CLIError.usage("This recording is \(session.status.rawValue), not paused.")
            }
            model.recorder.resume()
        default:
            guard !model.recorder.isSaving else {
                throw CLIError.busy("The recording is being saved. Wait for it to finish.")
            }
            await model.recorder.discard()
            return try CommandRunner.recordResponse(
                "Discarded the recording. Its audio was deleted.", RecordPayload(session: nil)
            )
        }
        let payload = RecordPayload(session: model.recorder.session)
        return try CommandRunner.recordResponse(CommandRunner.render(payload), payload)
    }

    private func matchDevice(_ reference: String, in devices: [CaptureDevice]) -> CaptureDevice? {
        devices.first { $0.id == reference }
            ?? devices.first { $0.name.lowercased().contains(reference.lowercased()) }
    }
}
