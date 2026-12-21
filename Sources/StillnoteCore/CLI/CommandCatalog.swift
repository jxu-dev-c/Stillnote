import Foundation

/// One command's shape. The catalog is the single description of the CLI: it drives parsing,
/// `--help`, and `stillnote help --json`, which `scripts/check-skill.sh` reads to prove the
/// published skill documents only commands that exist.
public struct CommandSpec: Codable, Hashable, Sendable {
    public var path: [String]
    public var summary: String
    /// Positional names in order; a trailing `?` marks one as optional.
    public var positionals: [String]
    /// Long option names that consume the following token.
    public var valueOptions: [String]
    /// Long option names that stand alone.
    public var booleanOptions: [String]
    /// Whether the command needs the running app: it writes, or it drives capture.
    public var requiresApp: Bool
    /// How long the CLI waits for a reply. Saving a recording mixes and trims audio.
    public var timeout: Double

    enum CodingKeys: String, CodingKey {
        case path, summary, positionals
        case valueOptions = "value_options"
        case booleanOptions = "boolean_options"
        case requiresApp = "requires_app"
        case timeout
    }

    public init(
        path: [String], summary: String, positionals: [String] = [], valueOptions: [String] = [],
        booleanOptions: [String] = [], requiresApp: Bool = false, timeout: Double = 60
    ) {
        self.path = path
        self.summary = summary
        self.positionals = positionals
        self.valueOptions = valueOptions
        self.booleanOptions = booleanOptions
        self.requiresApp = requiresApp
        self.timeout = timeout
    }

    public var name: String { path.joined(separator: " ") }

    public var requiredPositionals: Int { positionals.filter { !$0.hasSuffix("?") }.count }

    public var usage: String {
        var parts = ["stillnote", name]
        parts += positionals.map { $0.hasSuffix("?") ? "[<\($0.dropLast())>]" : "<\($0)>" }
        parts += valueOptions.sorted().map { "[--\($0) <value>]" }
        parts += booleanOptions.sorted().map { "[--\($0)]" }
        return parts.joined(separator: " ")
    }
}

/// A parsed invocation: which command, its arguments, and the presentation choices that stay
/// on the client side.
public struct CLIInvocation: Sendable {
    public var spec: CommandSpec
    public var request: CLIRequest
    public var wantsJSON: Bool
    public var projection: FieldProjection?
    public var waitForTranscription = false
    public var timeout: Double

    public init(spec: CommandSpec, request: CLIRequest, wantsJSON: Bool, timeout: Double) {
        self.spec = spec
        self.request = request
        self.wantsJSON = wantsJSON
        self.timeout = timeout
    }
}

public enum CommandCatalog {
    /// Options every command accepts. `--json` and `--timeout` are handled by the client and
    /// never reach the app.
    public static let globalBooleans = ["json", "help"]
    public static let globalValues = ["timeout"]

    public static let commands: [CommandSpec] = [
        CommandSpec(
            path: ["help"],
            summary: "List every command, or describe one.",
            positionals: ["command?"]
        ),
        CommandSpec(path: ["mcp"], summary: "Serve six read-only meeting tools over standard input and output."),
        CommandSpec(
            path: ["status"],
            summary: "Report whether the app is running, and what it is doing."
        ),
        CommandSpec(
            path: ["list"],
            summary: "List meetings, newest first.",
            valueOptions: ["limit", "cursor", "since", "until", "updated-since", "status", "speaker", "tag", "fields"],
            booleanOptions: ["all"]
        ),
        CommandSpec(
            path: ["show"],
            summary: "Show one meeting: its summary, notes, speakers, and optionally its transcript.",
            positionals: ["meeting"],
            valueOptions: ["speaker", "from", "to", "max-chars", "offset", "fields"],
            booleanOptions: ["segments", "paths"]
        ),
        CommandSpec(
            path: ["search"],
            summary: "Search titles, transcripts, summaries, and notes.",
            positionals: ["query"],
            valueOptions: ["in", "speaker", "since", "until", "updated-since", "limit", "cursor", "context"],
            booleanOptions: ["all"]
        ),
        CommandSpec(
            path: ["export"],
            summary: "Export a document, or a WAV excerpt with --audio --from --to --out.",
            positionals: ["meeting"],
            valueOptions: ["format", "out", "from", "to"], booleanOptions: ["audio"]
        ),
        CommandSpec(path: ["settings", "show"], summary: CommandSettings.help, valueOptions: ["section"]),
        CommandSpec(
            path: ["settings", "set"],
            summary: "Change one local preference. Keys: " + CommandSettings.Writable.allCases.map(\.rawValue).joined(separator: ", "),
            positionals: ["key", "value"], requiresApp: true
        ),
        CommandSpec(
            path: ["stats"],
            summary: "Total saved meeting time by local creation date, optionally grouped by day, week or month.",
            valueOptions: ["since", "until", "speaker", "by"]
        ),
        CommandSpec(
            path: ["speaker", "talk-time"],
            summary: "Measure attributed speech in one meeting or across a date range.",
            positionals: ["meeting?"], valueOptions: ["since", "until"]
        ),
        CommandSpec(
            path: ["actions", "list"],
            summary: "List saved action items, including checked items, by meeting creation date.",
            valueOptions: ["meeting", "owner", "since", "until", "limit"],
            booleanOptions: ["all"]
        ),
        CommandSpec(
            path: ["actions", "set-status"],
            summary: "Set one existing summary checkbox to done or open using an item reference.",
            positionals: ["meeting", "item-ref", "status"], requiresApp: true
        ),
        CommandSpec(
            path: ["summary", "show"],
            summary: "Show one meeting's summary.",
            positionals: ["meeting"]
        ),
        CommandSpec(
            path: ["meeting", "rename"],
            summary: "Set a saved meeting's title without a provider.",
            positionals: ["meeting"], valueOptions: ["title"], requiresApp: true
        ),
        CommandSpec(
            path: ["meeting", "delete"],
            summary: "Move one saved meeting to Recently Deleted for five days. Requires --yes.",
            positionals: ["meeting"], booleanOptions: ["yes"], requiresApp: true
        ),
        CommandSpec(
            path: ["link", "add"],
            summary: "Attach an HTTP(S) link. A blank title requests the page title.",
            positionals: ["meeting", "url"], valueOptions: ["title"], requiresApp: true
        ),
        CommandSpec(
            path: ["link", "remove"],
            summary: "Remove a saved context link.",
            positionals: ["meeting", "url"], requiresApp: true
        ),
        CommandSpec(
            path: ["summary", "set"],
            summary: "Replace a summary's overview, or the whole summary from JSON on stdin.",
            positionals: ["meeting"],
            valueOptions: ["overview"],
            booleanOptions: ["json-stdin"],
            requiresApp: true
        ),
        CommandSpec(
            path: ["notes", "show"],
            summary: "Show one meeting's notes.",
            positionals: ["meeting"]
        ),
        CommandSpec(
            path: ["notes", "set"],
            summary: "Replace one meeting's notes.",
            positionals: ["meeting"],
            valueOptions: ["text"],
            booleanOptions: ["stdin"],
            requiresApp: true
        ),
        CommandSpec(
            path: ["transcript", "replace"],
            summary: "Replace text across transcripts. Needs --meeting or --all.",
            positionals: ["find", "replacement"],
            valueOptions: ["meeting"],
            booleanOptions: ["all", "regex", "ignore-case", "whole-word", "dry-run"],
            requiresApp: true
        ),
        CommandSpec(
            path: ["transcript", "set"],
            summary: "Replace one transcript segment's text, and optionally its speaker.",
            positionals: ["meeting"],
            valueOptions: ["segment", "text", "speaker"],
            requiresApp: true
        ),
        CommandSpec(
            path: ["speaker", "rename"],
            summary: "Rename a speaker in one meeting.",
            positionals: ["meeting"],
            valueOptions: ["speaker", "name"],
            requiresApp: true
        ),
        CommandSpec(
            path: ["speaker", "list"],
            summary: "List saved speaker profiles and how many meetings each appears in."
        ),
        CommandSpec(
            path: ["speaker", "show"],
            summary: "Show one speaker profile's contact details and the meetings it is linked to.",
            positionals: ["profile"]
        ),
        CommandSpec(
            path: ["speaker", "add"],
            summary: "Save a new speaker profile.",
            valueOptions: ["name", "email", "phone"],
            requiresApp: true
        ),
        CommandSpec(
            path: ["speaker", "update"],
            summary: "Change a speaker profile's name, email, or phone. An empty value clears email or phone.",
            positionals: ["profile"],
            valueOptions: ["name", "email", "phone"],
            requiresApp: true
        ),
        CommandSpec(
            path: ["speaker", "delete"],
            summary: "Delete a speaker profile. Meetings keep the names they show.",
            positionals: ["profile"],
            requiresApp: true
        ),
        CommandSpec(
            path: ["speaker", "assign"],
            summary: "Link a meeting's speaker to a saved profile, or unlink it with --none.",
            positionals: ["meeting"],
            valueOptions: ["speaker", "profile"],
            booleanOptions: ["none"],
            requiresApp: true
        ),
        CommandSpec(
            path: ["speaker", "voices"],
            summary: "Show what Learn Voices learned and how accurate it was against your own tags."
        ),
        CommandSpec(
            path: ["speaker", "learn"],
            summary: "Learn each profile's voice from the speakers already linked to it. --wait waits for it to finish.",
            booleanOptions: ["wait"],
            requiresApp: true,
            timeout: 3600
        ),
        CommandSpec(
            path: ["speaker", "autotag"],
            summary: "Link a meeting's untagged speakers to the profiles their voices match, or every meeting's with --all.",
            positionals: ["meeting?"],
            booleanOptions: ["all", "dry-run"],
            requiresApp: true,
            timeout: 3600
        ),
        CommandSpec(
            path: ["tag", "list"],
            summary: "List tags in sidebar order and how many meetings carry each."
        ),
        CommandSpec(
            path: ["tag", "show"],
            summary: "Show one tag and every meeting that carries it, newest first.",
            positionals: ["tag"]
        ),
        CommandSpec(
            path: ["tag", "create"],
            summary: "Create a tag. --color picks one of the sidebar colors.",
            valueOptions: ["name", "color"],
            requiresApp: true
        ),
        CommandSpec(
            path: ["tag", "apply"],
            summary: "Add a tag to one meeting. A meeting can carry several tags.",
            positionals: ["meeting"],
            valueOptions: ["tag"],
            requiresApp: true
        ),
        CommandSpec(
            path: ["tag", "remove"],
            summary: "Take a tag off one meeting.",
            positionals: ["meeting"],
            valueOptions: ["tag"],
            requiresApp: true
        ),
        CommandSpec(
            path: ["tag", "auto"],
            summary: "Ask OpenAI which existing tags fit a meeting, or every untagged meeting with --all, "
                + "and add them. Needs --allow-remote.",
            positionals: ["meeting?"],
            booleanOptions: ["all", "allow-remote", "dry-run"],
            requiresApp: true,
            timeout: 3600
        ),
        CommandSpec(
            path: ["import"],
            summary: "Copy a local audio or movie file and queue transcription if available.",
            positionals: ["file"], valueOptions: ["title", "language", "speakers"],
            booleanOptions: ["wait"], requiresApp: true, timeout: 900
        ),
        CommandSpec(
            path: ["transcribe"],
            summary: "Queue local transcription for one meeting.",
            positionals: ["meeting"],
            valueOptions: ["language", "speakers"], booleanOptions: ["wait"],
            requiresApp: true
        ),
        CommandSpec(
            path: ["transcribe", "cancel"],
            summary: "Request cancellation of this meeting's queued or running transcription.",
            positionals: ["meeting"], requiresApp: true
        ),
        CommandSpec(
            path: ["summarize"],
            summary: "Summarize one meeting with the configured agent. --model and --effort apply once. Needs --allow-remote.",
            positionals: ["meeting"],
            valueOptions: ["model", "effort"],
            booleanOptions: ["allow-remote"],
            requiresApp: true
        ),
        CommandSpec(
            path: ["name"],
            summary: "Title one meeting from its transcript with the configured agent. Needs --allow-remote.",
            positionals: ["meeting"],
            booleanOptions: ["allow-remote"],
            requiresApp: true,
            // The agent itself may run for AgentRunner.timeout (600 s).
            timeout: 660
        ),
        CommandSpec(
            path: ["process"],
            summary: "Queue meetings through to the end: split long recordings, transcribe, summarize, and name. "
                + "One meeting or --all. Needs --allow-remote.",
            positionals: ["meeting?"],
            valueOptions: ["status", "since", "until", "limit"],
            booleanOptions: ["all", "allow-remote", "dry-run", "no-split", "keep-title"],
            requiresApp: true,
            // Splits write each long recording's parts before its transcription is queued.
            timeout: 3600
        ),
        CommandSpec(
            path: ["record", "status"],
            summary: "Report the current recording session.",
            requiresApp: true
        ),
        CommandSpec(
            path: ["record", "start"],
            summary: "Start a recording.",
            valueOptions: ["title", "mic", "screen", "language", "speakers"],
            booleanOptions: ["no-system-audio", "screen-video"],
            requiresApp: true
        ),
        CommandSpec(
            path: ["record", "stop"],
            summary: "Stop and save the current recording, then queue transcription.",
            booleanOptions: ["no-transcribe", "wait"],
            requiresApp: true,
            // Saving mixes both sources and runs the silence detector over the whole capture.
            timeout: 900
        ),
        CommandSpec(path: ["record", "pause"], summary: "Pause the current recording.", requiresApp: true),
        CommandSpec(path: ["record", "resume"], summary: "Resume the current recording.", requiresApp: true),
        CommandSpec(
            path: ["record", "discard"],
            summary: "Discard the current recording without saving it.",
            requiresApp: true
        ),
        CommandSpec(
            path: ["devices"],
            summary: "List microphones and displays available for recording.",
            requiresApp: true
        ),
    ]

    public static func spec(for path: [String]) -> CommandSpec? {
        commands.first { $0.path == path }
    }

    /// Longest match wins, so `summary show` never resolves to a bare `summary`.
    static func match(_ tokens: [String]) -> CommandSpec? {
        for length in stride(from: min(2, tokens.count), through: 1, by: -1) {
            if let spec = spec(for: Array(tokens.prefix(length))) { return spec }
        }
        return nil
    }

    public static func help(command: String? = nil) -> String {
        if let command {
            let group = commands.filter { $0.path.first == command }
            if group.count <= 1, let spec = commands.first(where: { $0.name == command }) ?? group.first {
                var lines = [spec.summary, "", spec.usage]
                if !spec.requiresApp && spec.path != ["help"] {
                    lines += ["", "Works while Stillnote is closed when the command interface is enabled."]
                }
                return lines.joined(separator: "\n")
            }
            // A group such as `speaker` or `record`: show each subcommand's usage.
            if !group.isEmpty {
                return group.map { "\($0.summary)\n  \($0.usage)" }.joined(separator: "\n\n")
            }
        }
        var lines = [
            "stillnote — read and correct your Stillnote meetings, and drive recording.",
            "",
            "Usage: stillnote <command> [options]",
            "",
            "Commands:",
        ]
        let width = commands.map(\.name.count).max() ?? 0
        for spec in commands {
            let name = spec.name.padding(toLength: width, withPad: " ", startingAt: 0)
            lines.append("  \(name)  \(spec.summary)")
        }
        lines += [
            "",
            "Use --json for structured replies (mcp uses stdio JSON-RPC). Commands that change data or record need the app running.",
            "Dates accept YYYY-MM-DD or YYYY-MM.",
        ]
        return lines.joined(separator: "\n")
    }

    // MARK: - Parsing

    private static func localPath(_ raw: String) throws -> String {
        guard !raw.isEmpty, !raw.utf8.contains(0) else { throw CLIError.usage("Give a local file path.") }
        return URL(fileURLWithPath: (raw as NSString).expandingTildeInPath).standardizedFileURL.path
    }

    private enum Argument {
        case positional(String)
        case option(String, String?)
    }

    /// Tokenize even an invalid invocation so a parse failure uses the requested stream.
    /// "--json" consumed as an option value or following "--" is ordinary user data.
    private static func arguments(_ argv: [String], spec: CommandSpec?) -> [Argument] {
        let valueOptions = Set((spec?.valueOptions ?? []) + globalValues)
        var tokens = argv.dropFirst(spec?.path.count ?? 0).makeIterator()
        var result: [Argument] = []
        var literal = false
        while let token = tokens.next() {
            if literal || !token.hasPrefix("--") {
                result.append(.positional(token))
            } else if token == "--" {
                literal = true
            } else {
                let parts = token.dropFirst(2).split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let name = String(parts[0])
                let value = parts.count == 2 ? String(parts[1]) : (valueOptions.contains(name) ? tokens.next() : nil)
                result.append(.option(name, value))
            }
        }
        return result
    }

    public static func requestsJSON(_ argv: [String]) -> Bool {
        arguments(argv, spec: match(argv)).contains {
            if case .option("json", nil) = $0 { return true }
            return false
        }
    }

    public static func parse(
        _ argv: [String], standardInput: @autoclosure () -> String? = nil
    ) throws -> CLIInvocation {
        guard let first = argv.first else { throw CLIError.usage(help()) }
        guard let spec = match(argv) else {
            throw CLIError.usage("Unknown command '\(first)'. Run 'stillnote help'.")
        }

        var positionals: [String] = []
        var values: [String: String] = [:]
        var flags: Set<String> = []
        let valueOptions = Set(spec.valueOptions + globalValues)
        let booleanOptions = Set(spec.booleanOptions + globalBooleans)

        for argument in arguments(argv, spec: spec) {
            switch argument {
            case .positional(let value):
                positionals.append(value)
            case .option(let name, let value):
                guard values[name] == nil, !flags.contains(name) else {
                    throw CLIError.usage("Option '--\(name)' may only be given once.")
                }
                if valueOptions.contains(name) {
                    guard let value else { throw CLIError.usage("--\(name) needs a value.") }
                    values[name] = value
                } else if booleanOptions.contains(name) {
                    guard value == nil else { throw CLIError.usage("--\(name) does not take a value.") }
                    flags.insert(name)
                } else {
                    throw CLIError.usage("Unknown option '--\(name)' for '\(spec.name)'.\n\n\(spec.usage)")
                }
            }
        }

        let wantsJSON = flags.contains("json")
        let wantsHelp = flags.contains("help")
        flags.remove("json")
        flags.remove("help")
        var timeout = spec.timeout
        if let raw = values.removeValue(forKey: "timeout") {
            guard let parsed = Double(raw), parsed > 0, parsed.isFinite, parsed < Double(Int.max) else {
                throw CLIError.usage("--timeout needs a positive number of seconds.")
            }
            timeout = parsed
        }

        if wantsHelp && spec.path != ["help"] {
            return CLIInvocation(
                spec: CommandCatalog.spec(for: ["help"])!,
                request: CLIRequest(command: ["help"], positionals: [spec.name]),
                wantsJSON: wantsJSON, timeout: timeout
            )
        }

        guard positionals.count >= spec.requiredPositionals else {
            throw CLIError.usage("'\(spec.name)' needs \(spec.requiredPositionals) argument(s).\n\n\(spec.usage)")
        }
        guard positionals.count <= spec.positionals.count else {
            throw CLIError.usage("'\(spec.name)' takes at most \(spec.positionals.count) argument(s).\n\n\(spec.usage)")
        }

        if spec.path == ["mcp"] && wantsJSON { throw CLIError.usage("mcp uses JSON-RPC and does not accept --json.") }
        // The app's current directory is unrelated to the caller's.
        if spec.path == ["import"] { positionals[0] = try localPath(positionals[0]) }
        if spec.path == ["export"], let out = values["out"] { values["out"] = try localPath(out) }

        if spec.path == ["export"], !flags.contains("audio"), values["from"] != nil || values["to"] != nil {
            throw CLIError.usage("Export time bounds require --audio.")
        }
        if spec.path == ["export"], flags.contains("audio") {
            guard values["format"] == nil, values["out"] != nil, values["from"] != nil, values["to"] != nil else {
                throw CLIError.usage("Use --audio --from <time> --to <time> --out <file.wav> without --format.")
            }
            // Older servers ignore unfamiliar flags. An unsupported format makes them
            // reject this request before they could write a default Markdown export.
            values["format"] = "wav"
        }

        let waitForTranscription = (spec.path == ["transcribe"] || spec.path == ["record", "stop"] || spec.path == ["import"])
            && flags.remove("wait") != nil
        if waitForTranscription && flags.contains("no-transcribe") {
            throw CLIError.usage("Choose either --no-transcribe or --wait.")
        }
        let projection = try values.removeValue(forKey: "fields").map {
            guard wantsJSON else { throw CLIError.usage("--fields requires --json.") }
            return try FieldProjection($0, command: spec.path)
        }

        // Only the commands that say they read a body pay the cost of draining stdin.
        let readsStandardInput = flags.contains("stdin") || flags.contains("json-stdin")
        var invocation = CLIInvocation(
            spec: spec,
            request: CLIRequest(
                command: spec.path, positionals: positionals, values: values, flags: flags,
                standardInput: readsStandardInput ? standardInput() : nil
            ),
            wantsJSON: wantsJSON,
            timeout: timeout
        )
        invocation.waitForTranscription = waitForTranscription
        invocation.projection = projection
        return invocation
    }
}
