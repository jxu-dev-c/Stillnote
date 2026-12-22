import Foundation

/// Builds every response the CLI can print, so the app over the socket and the CLI's own
/// read-only path render identically. Human-readable text is the response `message`; `--json`
/// prints the payload.
public enum CommandRunner {
    // MARK: - Read commands

    /// Handles the commands that only read. Returns nil for anything that needs the app.
    ///
    /// The same code serves both transports: the app calls it with its live store, and the CLI
    /// calls it with a read-only handle when the app is closed.
    public static func read(_ request: CLIRequest, store: Store) async throws -> CLIResponse? {
        if request.command == ["help"] { return help(request) }
        // A disabled server leaves no socket. Never mistake that for permission to read the
        // library directly. Check on each call, including long-lived clients.
        let settings = try await store.commandSettings()
        guard settings.cli.enabled else {
            throw CLIError.unavailable("Stillnote's command interface is switched off in Settings → Command line.")
        }
        switch request.command {
        case ["settings", "show"]:
            return try CommandSettings.show(settings, section: request.value("section"))
        case ["status"] where store.readOnly:
            return try offlineStatus(paths: store.paths, meetings: try await store.queryMetadata().count)
        case ["list"]:
            return try await list(request, store: store)
        case ["show"]:
            return try await show(request, store: store)
        case ["search"]:
            return try await search(request, store: store)
        case ["stats"]:
            return try await stats(request, store: store)
        case ["speaker", "talk-time"]:
            return try await talkTime(request, store: store)
        case ["actions", "list"]:
            return try await actions(request, store: store)
        case ["export"]:
            return try await export(request, store: store)
        case ["summary", "show"]:
            return try await summaryShow(request, store: store)
        case ["notes", "show"]:
            return try await notesShow(request, store: store)
        case ["speaker", "list"]:
            return try await speakerList(store: store)
        case ["speaker", "show"]:
            return try await speakerShow(request, store: store)
        case ["speaker", "voices"]:
            return try await speakerVoices(store: store)
        case ["tag", "list"]:
            return try await tagList(store: store)
        case ["tag", "show"]:
            return try await tagShow(request, store: store)
        default:
            return nil
        }
    }

    public static func help(_ request: CLIRequest) -> CLIResponse {
        let requested = request.positionals.first
        let commands = requested.flatMap { name in
            CommandCatalog.commands.filter { $0.name == name || $0.path.first == name }
        } ?? CommandCatalog.commands
        if let requested, commands.isEmpty {
            return CLIError.usage("Unknown help topic '\(requested)'. Run 'stillnote help'.").response
        }
        return CLIResponse(
            code: .ok,
            message: CommandCatalog.help(command: requested),
            payload: try? CLIJSON(HelpPayload(commands: commands))
        )
    }

    public static func filter(_ request: CLIRequest) throws -> MeetingFilter {
        var filter = MeetingFilter()
        if let since = request.value("since") { filter.since = try MeetingQuery.range(since).start }
        if let until = request.value("until") { filter.until = try MeetingQuery.range(until).end }
        if let raw = request.value("updated-since") {
            guard let instant = MeetingQuery.instant(raw) else {
                throw CLIError.usage("--updated-since needs an ISO-8601 instant with a timezone, e.g. 2026-09-08T12:00:00Z.")
            }
            filter.updatedSince = instant
        }
        if let raw = request.value("status") {
            guard let status = MeetingStatus(rawValue: raw.lowercased()) else {
                let known = ["ready", "transcribing", "transcribed", "summarizing", "complete", "error"]
                throw CLIError.usage("Unknown status '\(raw)'. Use one of: \(known.joined(separator: ", ")).")
            }
            filter.status = status
        }
        filter.speaker = request.value("speaker")
        if let limit = try request.integer("limit") {
            guard limit > 0 else { throw CLIError.usage("--limit needs a positive number.") }
            filter.limit = limit
        }
        return filter
    }

    /// A limit on these commands counts rows *after* matching. Other commands such as
    /// process --all retain their own selection semantics.
    static func selection(_ request: CLIRequest, defaultLimit: Int) throws -> (MeetingFilter, Int) {
        var filter = try filter(request)
        guard !request.has("all") || filter.limit == nil else {
            throw CLIError.usage("Choose either --all or --limit.")
        }
        let limit = request.has("all") ? Int.max : filter.limit ?? defaultLimit
        filter.limit = nil
        return (filter, limit)
    }

    static func list(_ request: CLIRequest, store: Store) async throws -> CLIResponse {
        var (filter, limit) = try selection(request, defaultLimit: 50)
        let tags = try await store.tags()
        if let reference = request.value("tag") { filter.tagID = try TagQuery.resolve(reference, in: tags).id }
        let meetings = MeetingQuery.filter(try await store.list(), filter)
        let page = try MeetingPage(meetings, request: request, limit: limit)
        let digests = page.rows.map { MeetingDigest($0, tags: tags) }
        var lines: [String]
        if digests.isEmpty {
            lines = ["No meetings match."]
        } else {
            lines = digests.map { digest in
                let speakers = digest.speakers.isEmpty ? "no speakers yet" : digest.speakers.joined(separator: ", ")
                return "\(digest.id)  \(digest.createdAt.prefix(10))  "
                    + "\(Formatting.duration(digest.duration).padding(toLength: 8, withPad: " ", startingAt: 0))"
                    + "\(digest.status.rawValue.padding(toLength: 13, withPad: " ", startingAt: 0))"
                    + "\(digest.title) — \(speakers)"
                    + (digest.tags.isEmpty ? "" : "  #" + digest.tags.joined(separator: " #"))
            }
            lines.append("")
        }
        lines.append("Showing \(digests.count) of \(meetings.count) meeting(s).")
        if let cursor = page.next { lines.append("Continue with --cursor \(cursor)") }
        let payload = ListPayload(digests, total: meetings.count, nextCursor: page.next)
        return try .success(lines.joined(separator: "\n"), payload)
    }

    static func meeting(_ request: CLIRequest, store: Store) async throws -> Meeting {
        guard let reference = request.positionals.first else {
            throw CLIError.usage("Name a meeting, or use 'latest'.")
        }
        return try await store.resolveMeeting(reference)
    }

    static func show(_ request: CLIRequest, store: Store) async throws -> CLIResponse {
        let meeting = try await meeting(request, store: store)
        var payload = MeetingPayload(meeting, tags: try await store.tags())
        if request.has("paths") { payload.paths = mediaPaths(meeting, paths: store.paths) }
        try payload.selectSegments(request, in: meeting)
        return try .success(render(payload), payload)
    }

    public static func render(_ payload: MeetingPayload) -> String {
        var lines = [
            payload.title,
            "\(payload.id)  \(payload.createdAt)  \(Formatting.duration(payload.duration))  \(payload.status.rawValue)",
        ]
        if let error = payload.error { lines.append("Error: \(error)") }
        let speakers = payload.speakers.map { $0.profile ? "\($0.name) [\($0.id), profile]" : "\($0.name) [\($0.id)]" }
        lines.append("Speakers: \(speakers.isEmpty ? "none yet" : speakers.joined(separator: ", "))")
        lines.append("Tags: \(payload.tags.isEmpty ? "none" : payload.tags.joined(separator: ", "))")
        lines.append("Transcript: \(payload.segmentCount) segment(s)")
        if let cleanup = payload.cleanup, cleanup.removedDuration > 0 {
            lines.append(
                "Silence trimmed: \(Formatting.duration(cleanup.head)) head, "
                    + "\(Formatting.duration(cleanup.tail)) tail"
            )
        }
        if let files = payload.paths {
            lines += files.map { "\($0.kind): \($0.path)" + ($0.exists ? "" : " (missing)") }
        }
        if let summary = payload.summary?.value {
            if payload.summary?.stale == true { lines.append(staleWarning) }
            lines += ["", "Summary (\(summary.provider), \(summary.model)):", summary.overview]
            if !summary.keyPoints.isEmpty {
                lines += ["", "Key points:"] + summary.keyPoints.map { "  - \($0)" }
            }
            if !summary.decisions.isEmpty {
                lines += ["", "Decisions:"] + summary.decisions.map { "  - \($0)" }
            }
            if !summary.actionItems.isEmpty {
                lines += ["", "Action items:"] + summary.actionItems.map { item in
                    var text = "  [\(item.completed == true ? "x" : " ")] \(item.text)"
                    if let owner = item.owner { text += " (owner: \(owner))" }
                    if let due = item.due { text += " (due: \(due))" }
                    return text
                }
            }
        } else {
            lines += ["", "No summary yet."]
        }
        if !payload.notes.isEmpty { lines += ["", "Notes:", payload.notes] }
        if !payload.contextLinks.isEmpty {
            lines += ["", "Links:"] + payload.contextLinks.map {
                "  - \($0.title.isEmpty ? $0.url : "\($0.title): \($0.url)")"
            }
        }
        if let segments = payload.segments {
            lines += ["", "Transcript:"]
            lines += segments.map { "[\(Formatting.timestamp($0.start))] [\($0.id)] \($0.speakerName): \($0.text)" }
            if segments.isEmpty { lines.append("  (nothing matched)") }
            if let offset = payload.nextOffset {
                lines.append("More transcript available. Continue with the same filters and --offset \(offset).")
            }
        }
        return lines.joined(separator: "\n")
    }

    static func search(_ request: CLIRequest, store: Store) async throws -> CLIResponse {
        guard let query = request.positionals.first else { throw CLIError.usage("Give something to search for.") }
        let (filter, limit) = try selection(request, defaultLimit: 20)
        let context = try request.integer("context") ?? 80
        let matched = try MeetingQuery.search(
            try await store.list(), query: query, fields: try MeetingQuery.fields(request.value("in")),
            filter: filter, context: context
        )
        let page = try MeetingPage(matched, request: request, limit: limit)
        let results = Array(page.rows)
        var lines: [String]
        if results.isEmpty {
            lines = ["Nothing matched '\(query)'."]
        } else {
            lines = []
            for result in results {
                lines.append("\(result.title) — \(result.createdAt.prefix(10)) — \(result.id)")
                lines.append("  \(result.matches) match(es); speakers: \(result.speakers.joined(separator: ", "))")
                for hit in result.hits.prefix(8) {
                    let where_ = hit.start.map { "[\(Formatting.timestamp($0))]" } ?? "[\(hit.field.rawValue)]"
                    let who = hit.speaker.map { "\($0): " } ?? ""
                    let segment = hit.segmentID.map { " [\($0)]" } ?? ""
                    lines.append("  \(where_)\(segment) \(who)\(hit.snippet)")
                }
                if result.hits.count > 8 { lines.append("  … \(result.hits.count - 8) more in this meeting") }
                lines.append("")
            }
        }
        lines.append("Showing \(results.count) of \(matched.count) matching meeting(s).")
        if let cursor = page.next { lines.append("Continue with --cursor \(cursor)") }
        let payload = SearchPayload(query: query, results: results, total: matched.count, nextCursor: page.next)
        return try .success(lines.joined(separator: "\n"), payload)
    }

    static func export(_ request: CLIRequest, store: Store) async throws -> CLIResponse {
        let meeting = try await meeting(request, store: store)
        if request.has("audio") { return try exportAudio(request, meeting: meeting, paths: store.paths) }
        guard request.value("from") == nil, request.value("to") == nil else {
            throw CLIError.usage("Export time bounds require --audio.")
        }
        let raw = request.value("format") ?? ExportFormat.markdown.rawValue
        guard let format = ExportFormat(rawValue: raw.lowercased()) else {
            let known = ExportFormat.allCases.map(\.rawValue).joined(separator: ", ")
            throw CLIError.usage("Unknown format '\(raw)'. Use one of: \(known).")
        }
        let text = Exporter.text(meeting, format: format)
        guard let out = request.value("out") else {
            return try .success(text, ExportPayload(id: meeting.id, format: format, path: nil, text: text))
        }
        var destination = URL(fileURLWithPath: (out as NSString).expandingTildeInPath)
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: destination.path, isDirectory: &isDirectory),
           isDirectory.boolValue {
            destination.appendPathComponent(Exporter.suggestedFilename(meeting, format: format))
        }
        do {
            try Data(text.utf8).write(to: destination, options: .atomic)
        } catch {
            throw CLIError.failed("Could not write \(destination.path): \(error.localizedDescription)")
        }
        return try .success(
            "Exported \(meeting.title) to \(destination.path)",
            ExportPayload(id: meeting.id, format: format, path: destination.path, text: nil)
        )
    }

    static func summaryShow(_ request: CLIRequest, store: Store) async throws -> CLIResponse {
        let meeting = try await meeting(request, store: store)
        let payload = MeetingPayload(meeting, tags: try await store.tags())
        let message = meeting.summary == nil ? "\(meeting.title) has no summary yet." : render(payload)
        return try .success(message, payload)
    }

    static func notesShow(_ request: CLIRequest, store: Store) async throws -> CLIResponse {
        let meeting = try await meeting(request, store: store)
        return try .success(
            meeting.notes.isEmpty ? "\(meeting.title) has no notes." : meeting.notes,
            TextPayload(id: meeting.id, text: meeting.notes)
        )
    }

    // MARK: - Speaker profiles

    static func speakerList(store: Store) async throws -> CLIResponse {
        let meetings = try await store.list()
        let speakers = try await store.profiles().map {
            SpeakerProfilePayload(
                $0, appearances: SpeakerQuery.appearances(of: $0.id, in: meetings), includeMeetings: false
            )
        }
        var lines: [String]
        if speakers.isEmpty {
            lines = ["No speaker profiles yet. Add one with 'stillnote speaker add --name <name>'."]
        } else {
            lines = speakers.map { speaker in
                var line = "\(speaker.id)  \(speaker.name)"
                let contact = [speaker.email, speaker.phone].filter { !$0.isEmpty }
                if !contact.isEmpty { line += " <\(contact.joined(separator: ", "))>" }
                return line + " — \(speaker.meetingCount) meeting(s)"
            }
            lines.append("")
            lines.append("\(speakers.count) speaker profile(s).")
        }
        return try .success(lines.joined(separator: "\n"), SpeakerListPayload(speakers))
    }

    static func speakerShow(_ request: CLIRequest, store: Store) async throws -> CLIResponse {
        guard let reference = request.positionals.first else {
            throw CLIError.usage("Name a speaker profile. 'stillnote speaker list' lists them.")
        }
        let profile = try SpeakerQuery.resolve(reference, in: try await store.profiles())
        return try speakerResponse(nil, profile, meetings: try await store.list())
    }

    /// A profile's details with every meeting it is linked to, optionally led by what changed.
    public static func speakerResponse(
        _ message: String?, _ profile: SpeakerProfile, meetings: [Meeting]
    ) throws -> CLIResponse {
        let payload = SpeakerProfilePayload(
            profile, appearances: SpeakerQuery.appearances(of: profile.id, in: meetings), includeMeetings: true
        )
        return try .success(([message].compactMap { $0 } + [render(payload)]).joined(separator: "\n\n"), payload)
    }

    public static func render(_ payload: SpeakerProfilePayload) -> String {
        var lines = [payload.name, "Id: \(payload.id)"]
        lines.append("Email: \(payload.email.isEmpty ? "—" : payload.email)")
        lines.append("Phone: \(payload.phone.isEmpty ? "—" : payload.phone)")
        let meetings = payload.meetings ?? []
        if meetings.isEmpty {
            lines.append("Not linked to any meeting.")
        } else {
            lines.append("Meetings (\(payload.meetingCount)):")
            lines += meetings.map { "  \($0.id)  \($0.createdAt.prefix(10))  \($0.title) [\($0.speaker)]" }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Tags

    static func tagList(store: Store) async throws -> CLIResponse {
        let tags = try await store.tags()
        let meetings = try await store.list()
        let payloads = tags.map { TagPayload($0, meetings: meetings, allTags: tags, includeMeetings: false) }
        var lines: [String]
        if payloads.isEmpty {
            lines = ["No tags yet. Add one with 'stillnote tag create --name <name>'."]
        } else {
            lines = payloads.map { "\($0.id)  \($0.name) (\($0.color.rawValue)) — \($0.meetingCount) meeting(s)" }
            lines.append("")
            lines.append("\(payloads.count) tag(s).")
        }
        return try .success(lines.joined(separator: "\n"), TagListPayload(payloads))
    }

    static func tagShow(_ request: CLIRequest, store: Store) async throws -> CLIResponse {
        guard let reference = request.positionals.first else {
            throw CLIError.usage("Name a tag. 'stillnote tag list' lists them.")
        }
        let tags = try await store.tags()
        return try tagResponse(nil, try TagQuery.resolve(reference, in: tags), tags: tags, meetings: try await store.list())
    }

    /// A tag with every meeting carrying it, optionally led by what changed.
    public static func tagResponse(
        _ message: String?, _ tag: MeetingTag, tags: [MeetingTag], meetings: [Meeting]
    ) throws -> CLIResponse {
        let payload = TagPayload(tag, meetings: meetings, allTags: tags, includeMeetings: true)
        return try .success(([message].compactMap { $0 } + [render(payload)]).joined(separator: "\n\n"), payload)
    }

    public static func render(_ payload: TagPayload) -> String {
        var lines = [payload.name, "Id: \(payload.id)", "Color: \(payload.color.rawValue)"]
        let meetings = payload.meetings ?? []
        if meetings.isEmpty {
            lines.append("No meetings carry this tag.")
        } else {
            lines.append("Meetings (\(payload.meetingCount)):")
            lines += meetings.map { meeting in
                let others = meeting.tags.filter { $0 != payload.name }
                return "  \(meeting.id)  \(meeting.createdAt.prefix(10))  \(meeting.title)"
                    + (others.isEmpty ? "" : "  #" + others.joined(separator: " #"))
            }
        }
        return lines.joined(separator: "\n")
    }

    public static func tagAutoResponse(_ payload: TagAutoPayload) throws -> CLIResponse {
        var lines: [String] = []
        if payload.meetings.isEmpty { lines.append("No meetings to tag.") }
        for meeting in payload.meetings {
            if let error = meeting.error {
                lines.append("\(meeting.title): \(error)")
            } else if meeting.suggested.isEmpty {
                lines.append("\(meeting.title): no tag fits.")
            } else if meeting.added.isEmpty {
                lines.append("\(meeting.title): already tagged \(meeting.suggested.joined(separator: ", ")).")
            } else {
                let verb = payload.dryRun ? "would add" : "added"
                lines.append("\(meeting.title): \(verb) \(meeting.added.joined(separator: ", ")).")
            }
        }
        if payload.dryRun, payload.meetings.contains(where: { !$0.added.isEmpty }) {
            lines += ["", "Nothing was saved. Run the same command without --dry-run to apply it."]
        }
        return try .success(lines.joined(separator: "\n"), payload)
    }

    static func speakerVoices(store: Store) async throws -> CLIResponse {
        try voicesResponse(nil, try await store.voiceModel(), settings: try await store.settings())
    }

    /// What Learn Voices produced, optionally led by what just happened.
    public static func voicesResponse(_ message: String?, _ model: VoiceModel?, settings: AppSettings) throws -> CLIResponse {
        let payload = VoiceStatusPayload(model, settings: settings)
        var lines = [message].compactMap { $0 }
        if let model {
            lines.append(
                "Voices learned \(model.learnedAt.prefix(10)) from \(model.meetingCount) meeting(s): "
                    + "\(model.profileCount) profile(s), \(model.sampleCount) tagged speaker(s)."
            )
            if model.calibrated {
                lines.append(String(
                    format: "Checked against your own tags: %.1f%% of matches were right and %.1f%% of speakers were tagged.",
                    model.metrics.precision * 100, model.metrics.coverage * 100
                ))
            } else {
                lines.append("Too few people appear in more than one meeting to measure accuracy, so a conservative rule applies.")
            }
            if model.skippedMeetings > 0 {
                lines.append("\(model.skippedMeetings) tagged meeting(s) could not be read and were skipped.")
            }
        } else {
            lines.append("No voices learned yet. Run 'stillnote speaker learn' or use Settings → Speakers → Learn Voices.")
        }
        lines.append("Auto-tag after transcription: \(settings.speakerRecognition.autoTagAfterTranscription ? "on" : "off").")
        return try .success(lines.joined(separator: "\n"), payload)
    }

    public static func autoTagResponse(_ payload: AutoTagPayload) throws -> CLIResponse {
        var lines: [String] = []
        for meeting in payload.meetings {
            lines.append("\(meeting.title) [\(meeting.id)]")
            if meeting.matches.isEmpty { lines.append("  Every speaker already has a profile.") }
            for match in meeting.matches {
                let score = match.score.map { String(format: "%.2f", $0) } ?? ""
                let line: String
                switch match.decision {
                case VoiceMatch.Decision.assigned.rawValue:
                    let verb = payload.dryRun ? "would link" : (match.applied ? "linked" : "left alone")
                    line = "\(match.speaker) → \(match.profileName ?? "?") (\(score)) \(verb)"
                case VoiceMatch.Decision.uncertain.rawValue:
                    let next = match.runnerUpScore.map { String(format: "%.2f", $0) } ?? ""
                    line = "\(match.speaker) uncertain: \(match.profileName ?? "?") (\(score)) or \(match.runnerUpName ?? "?") (\(next))"
                case VoiceMatch.Decision.unrecognized.rawValue:
                    line = "\(match.speaker) not recognized" + (match.profileName.map { " (closest: \($0), \(score))" } ?? "")
                default:
                    line = "\(match.speaker) has too little clear speech to recognize"
                }
                lines.append("  " + line)
            }
            if meeting.summaryCleared {
                lines.append("  Its summary was cleared; run 'stillnote summarize \(meeting.id) --allow-remote' to rebuild one.")
            }
        }
        if !payload.skipped.isEmpty {
            lines.append("Skipped \(payload.skipped.count) meeting(s):")
            for skip in payload.skipped { lines.append("  \(skip.title) [\(skip.id)]: \(skip.reason)") }
        }
        if payload.meetings.isEmpty && payload.skipped.isEmpty {
            lines.append("No transcribed meetings have untagged speakers.")
        }
        lines.append("")
        lines.append(payload.dryRun
            ? "Dry run: nothing was written. Run the same command without --dry-run to link these."
            : "Tagged \(payload.tagged) speaker(s). Speakers you had already tagged were not changed.")
        return try .success(lines.joined(separator: "\n"), payload)
    }

    // MARK: - Shared response builders for the commands only the app can run

    public static func replaceResponse(_ payload: ReplacePayload) throws -> CLIResponse {
        var lines: [String] = []
        if payload.matches == 0 {
            lines.append("No transcript contains '\(payload.find)'. Nothing changed.")
        } else {
            let verb = payload.dryRun ? "would change" : "changed"
            lines.append(
                "\(payload.dryRun ? "Dry run: " : "")\(verb) \(payload.matches) occurrence(s) of "
                    + "'\(payload.find)' to '\(payload.replacement)' "
                    + "across \(payload.segments) segment(s) in \(payload.meetings.count) meeting(s):"
            )
            lines += payload.meetings.map { "  \($0.matches)× in \($0.title) [\($0.id)]" }
            if payload.dryRun {
                lines += ["", "Nothing was written. Run the same command without --dry-run to apply it."]
            } else if payload.summaryInvalidated {
                lines += [
                    "",
                    "The summaries drawn from that text were cleared. Run 'stillnote summarize <id> "
                        + "--allow-remote' to rebuild one.",
                ]
            }
        }
        return CLIResponse(code: .ok, message: lines.joined(separator: "\n"), payload: try CLIJSON(payload))
    }

    static let staleWarning = "Notes or links changed since this summary was made."

    public static func meetingResponse(_ message: String, _ meeting: Meeting, tags: [MeetingTag] = [],
                                       queuedSummary: QueuedSummary? = nil) throws -> CLIResponse {
        var payload = MeetingPayload(meeting, tags: tags)
        payload.queuedSummary = queuedSummary
        return try .success(payload.summary?.stale == true ? message + "\n" + staleWarning : message, payload)
    }

    public static func processResponse(_ payload: ProcessPayload) throws -> CLIResponse {
        var lines: [String] = []
        for step in payload.meetings {
            var actions: [String] = []
            if step.parts > 1 { actions.append("split into \(step.parts) parts") }
            if step.stage == .transcribe { actions.append("transcribe") }
            actions.append("summarize")
            if step.named { actions.append("name") }
            lines.append("\(step.title) [\(step.id)]: \(payload.dryRun ? "would" : "queued to") "
                + actions.joined(separator: ", "))
            if !payload.dryRun, step.queued != [step.id], !step.queued.isEmpty {
                lines.append("  as \(step.queued.joined(separator: ", "))")
            }
        }
        if !payload.skipped.isEmpty {
            lines.append("Skipped \(payload.skipped.count) meeting(s):")
            for skip in payload.skipped { lines.append("  \(skip.title) [\(skip.id)]: \(skip.reason)") }
        }
        if payload.meetings.isEmpty && payload.skipped.isEmpty {
            lines.append("No meetings match. Nothing was queued.")
            return try .success(lines.joined(separator: "\n"), payload)
        }
        lines.append("")
        if payload.dryRun {
            lines.append("Dry run: nothing was queued. Run the same command with --allow-remote and without --dry-run to queue these.")
        } else if !payload.meetings.isEmpty {
            let queued = payload.meetings.reduce(0) { $0 + $1.queued.count }
            lines.append(
                "Queued \(queued) meeting(s). Each is summarized and named with the configured agent once its "
                    + "transcript is ready; 'stillnote list' shows progress."
            )
        }
        return try .success(lines.joined(separator: "\n"), payload)
    }

    public static func recordResponse(_ message: String, _ payload: RecordPayload) throws -> CLIResponse {
        try .success(message, payload)
    }

    public static func render(_ payload: RecordPayload) -> String {
        guard let state = payload.state else { return "Nothing is recording." }
        var text = "Recording session \(payload.sessionID ?? "?") is \(state)"
        if let elapsed = payload.elapsed { text += " after \(Formatting.duration(elapsed))" }
        if let error = payload.error { text += "\nError: \(error)" }
        return text + "."
    }

    public static func statusResponse(_ payload: StatusPayload) throws -> CLIResponse {
        var lines: [String] = []
        if payload.running {
            lines.append("Stillnote is running\(payload.ready ? "" : " and still opening its library")." )
        } else {
            lines.append("Stillnote is not running. Reads work; changes and recording need the app open.")
        }
        lines.append("Library: \(payload.dataDirectory)")
        if let meetings = payload.meetings { lines.append("Meetings: \(meetings)") }
        if let ready = payload.speechReady {
            lines.append("Speech model: \(ready ? "ready" : payload.speechDetail ?? "not installed")")
        }
        if let provider = payload.summaryProvider { lines.append("Summary provider: \(provider)") }
        if let recording = payload.recording, recording { lines.append("A recording is in progress.") }
        if let transcribing = payload.transcribing, transcribing { lines.append("A transcription is running.") }
        return CLIResponse(code: .ok, message: lines.joined(separator: "\n"), payload: try CLIJSON(payload))
    }

    /// The status the CLI reports on its own when nothing is listening.
    public static func offlineStatus(paths: Paths, meetings: Int?) throws -> CLIResponse {
        try statusResponse(StatusPayload(
            running: false, ready: false, dataDirectory: paths.dataDirectory.path,
            socket: paths.commandSocketURL.path, meetings: meetings
        ))
    }
}
