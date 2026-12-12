import Foundation

public enum SummaryProvider: String, Codable, CaseIterable, Sendable {
    case codex
    case claudeCode = "claude-code"

    public var label: String { self == .codex ? "Codex" : "Claude Code" }
    public var command: String { self == .codex ? "codex" : "claude" }
    public var environmentOverride: String { self == .codex ? "STILLNOTE_CODEX_BIN" : "STILLNOTE_CLAUDE_BIN" }
    public var defaultModel: String { self == .codex ? "gpt-5.6-luna" : "claude-sonnet-5" }
    /// The levels each CLI accepts. Claude Code ignores `none` and `minimal` and uses its default.
    public var reasoningEfforts: [ReasoningEffort] {
        self == .codex ? ReasoningEffort.allCases : [.low, .medium, .high, .xhigh, .max]
    }
}

public enum ReasoningEffort: String, Codable, CaseIterable, Sendable {
    case noReasoning = "none", minimal, low, medium, high, xhigh, max
    public var label: String { self == .xhigh ? "Extra High" : rawValue.capitalized }

    /// This level, or the nearest one `provider` accepts.
    public func supported(by provider: SummaryProvider) -> ReasoningEffort {
        provider.reasoningEfforts.contains(self) ? self : .low
    }
}

public enum TranscriptionMode: String, Codable, CaseIterable, Sendable {
    case quality, balanced
    case lowMemory = "low-memory"
    public var label: String { switch self { case .quality: "Quality"; case .balanced: "Balanced"; case .lowMemory: "Low Memory" } }
    public var detail: String { switch self {
    case .quality: "Prioritizes transcription accuracy and speaker consistency. Uses more memory."
    case .balanced: "Uses less memory while keeping the whole meeting in context. Recognition may differ."
    case .lowMemory: "Uses the least memory. Accuracy and speaker labels may differ."
    } }
    public var prefillStepSize: Int { switch self { case .quality: 512; case .balanced: 128; case .lowMemory: 64 } }
}

public struct TranscriptionSettings: Codable, Hashable, Sendable {
    public var model: String
    public var language: String
    public var speakerCount: Int?
    public var hotWords: [String]
    public var mode: TranscriptionMode

    enum CodingKeys: String, CodingKey {
        case model, language, mode
        case speakerCount = "speaker_count"
        case hotWords = "hot_words"
    }

    public init(model: String = SpeechCatalog.defaultModel, language: String = "auto", speakerCount: Int? = nil, hotWords: [String] = [], mode: TranscriptionMode = .quality) {
        self.mode = mode
        self.model = model
        self.language = language
        self.speakerCount = speakerCount
        self.hotWords = Self.normalizeHotWords(hotWords)
    }

    public static func normalizeHotWords(_ words: [String]) -> [String] {
        var seen = Set<String>()
        return words.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            model: try values.decode(String.self, forKey: .model),
            language: try values.decode(String.self, forKey: .language),
            speakerCount: try values.decodeIfPresent(Int.self, forKey: .speakerCount),
            hotWords: try values.decodeIfPresent([String].self, forKey: .hotWords) ?? [],
            mode: (try values.decodeIfPresent(String.self, forKey: .mode)).flatMap(TranscriptionMode.init(rawValue:)) ?? .quality
        )
    }
}

public enum CleanupSensitivity: String, Codable, CaseIterable, Sendable {
    case conservative, balanced, aggressive

    public var label: String { rawValue.capitalized }
    public var detail: String { switch self {
    case .conservative: "Keeps more audio. Quiet or distant speech is less likely to be cut."
    case .balanced: "The recommended balance between removing silence and keeping quiet speech."
    case .aggressive: "Removes the most silence. Very quiet speech may be cut."
    } }
    /// Silero's speech probability threshold. A higher value demands clearer speech.
    public var threshold: Double { switch self {
    case .conservative: 0.35
    case .balanced: 0.5
    case .aggressive: 0.65
    } }
}

/// Controls the silence trim applied when a recording is saved and the non-speech
/// suppression applied to the copy handed to the speech model. Speech itself is never
/// filtered: enhancing speech before recognition is known to cost accuracy, so the only
/// audio this touches is audio the detector found no speech in.
public struct AudioCleanupSettings: Codable, Hashable, Sendable {
    /// Rewrites a saved recording to drop leading and trailing silence.
    public var trimRecording: Bool
    /// Silences non-speech regions in the audio handed to the speech model.
    public var suppressNonSpeech: Bool
    public var sensitivity: CleanupSensitivity
    /// Audio kept before the first and after the last detected speech.
    public var leadPadding: Double
    public var trailPadding: Double
    /// A recording is only rewritten when at least this much would be removed.
    public var minimumTrimSeconds: Double
    /// Speech runs shorter than this do not move the trim boundaries, so a stray
    /// keystroke near the end of a file cannot defeat the trim.
    public var minimumSpeechRunSeconds: Double

    enum CodingKeys: String, CodingKey {
        case sensitivity
        case trimRecording = "trim_recording"
        case suppressNonSpeech = "suppress_non_speech"
        case leadPadding = "lead_padding"
        case trailPadding = "trail_padding"
        case minimumTrimSeconds = "minimum_trim_seconds"
        case minimumSpeechRunSeconds = "minimum_speech_run_seconds"
    }

    public init(
        trimRecording: Bool = true, suppressNonSpeech: Bool = true,
        sensitivity: CleanupSensitivity = .balanced,
        leadPadding: Double = 2, trailPadding: Double = 3,
        minimumTrimSeconds: Double = 60, minimumSpeechRunSeconds: Double = 0.5
    ) {
        self.trimRecording = trimRecording
        self.suppressNonSpeech = suppressNonSpeech
        self.sensitivity = sensitivity
        self.leadPadding = max(0, leadPadding)
        self.trailPadding = max(0, trailPadding)
        self.minimumTrimSeconds = max(0, minimumTrimSeconds)
        self.minimumSpeechRunSeconds = max(0, minimumSpeechRunSeconds)
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = AudioCleanupSettings()
        self.init(
            trimRecording: try values.decodeIfPresent(Bool.self, forKey: .trimRecording) ?? fallback.trimRecording,
            suppressNonSpeech: try values.decodeIfPresent(Bool.self, forKey: .suppressNonSpeech) ?? fallback.suppressNonSpeech,
            sensitivity: (try values.decodeIfPresent(String.self, forKey: .sensitivity))
                .flatMap(CleanupSensitivity.init(rawValue:)) ?? fallback.sensitivity,
            leadPadding: try values.decodeIfPresent(Double.self, forKey: .leadPadding) ?? fallback.leadPadding,
            trailPadding: try values.decodeIfPresent(Double.self, forKey: .trailPadding) ?? fallback.trailPadding,
            minimumTrimSeconds: try values.decodeIfPresent(Double.self, forKey: .minimumTrimSeconds) ?? fallback.minimumTrimSeconds,
            minimumSpeechRunSeconds: try values.decodeIfPresent(Double.self, forKey: .minimumSpeechRunSeconds) ?? fallback.minimumSpeechRunSeconds
        )
    }
}

public struct SummarySettings: Codable, Hashable, Sendable {
    public var provider: SummaryProvider
    public var model: String
    public var reasoningEffort: ReasoningEffort
    public var agentPrompt: String
    /// How many summaries and Name Meeting requests run at once (`AgentJobLimiter.limits`).
    public var concurrency: Int

    public var resolvedAgentPrompt: String {
        agentPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? Summarizer.defaultAgentPrompt : agentPrompt
    }

    public var resolvedReasoningEffort: ReasoningEffort { reasoningEffort.supported(by: provider) }

    enum CodingKeys: String, CodingKey {
        case provider, model
        case reasoningEffort = "reasoning_effort"
        case agentPrompt = "agent_prompt"
        case concurrency
    }

    public init(
        provider: SummaryProvider = .codex, model: String? = nil, reasoningEffort: ReasoningEffort = .high,
        agentPrompt: String = Summarizer.defaultAgentPrompt, concurrency: Int = AgentJobLimiter.defaultLimit
    ) {
        self.provider = provider
        self.model = model ?? provider.defaultModel
        self.reasoningEffort = reasoningEffort
        self.agentPrompt = agentPrompt
        self.concurrency = AgentJobLimiter.clamp(concurrency)
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        provider = try values.decode(SummaryProvider.self, forKey: .provider)
        model = try values.decode(String.self, forKey: .model)
        reasoningEffort = try values.decode(ReasoningEffort.self, forKey: .reasoningEffort)
        agentPrompt = try values.decodeIfPresent(String.self, forKey: .agentPrompt) ?? Summarizer.defaultAgentPrompt
        concurrency = AgentJobLimiter.clamp(
            try values.decodeIfPresent(Int.self, forKey: .concurrency) ?? AgentJobLimiter.defaultLimit
        )
    }
}

/// Whether the running app accepts `stillnote` commands. Anything running as this macOS
/// user could otherwise start a recording through the socket, so the surface that can switch
/// on the microphone gets an explicit off switch.
public struct CLISettings: Codable, Hashable, Sendable {
    public var enabled: Bool

    enum CodingKeys: String, CodingKey { case enabled }

    public init(enabled: Bool = true) {
        self.enabled = enabled
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(enabled: try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? true)
    }
}

/// Whether Stillnote offers to record when a meeting app or browser starts using the microphone.
/// It is opt-in: watching which apps use the microphone is off until the user turns it on.
public struct MeetingReminderSettings: Codable, Hashable, Sendable {
    public var enabled: Bool

    enum CodingKeys: String, CodingKey { case enabled }

    public init(enabled: Bool = false) {
        self.enabled = enabled
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(enabled: try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? false)
    }
}

/// Voice recognition preferences. Auto-tagging after transcription is opt-in.
public struct SpeakerRecognitionSettings: Codable, Hashable, Sendable {
    public var autoTagAfterTranscription: Bool

    enum CodingKeys: String, CodingKey { case autoTagAfterTranscription = "auto_tag_after_transcription" }

    public init(autoTagAfterTranscription: Bool = false) {
        self.autoTagAfterTranscription = autoTagAfterTranscription
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(autoTagAfterTranscription: try values.decodeIfPresent(Bool.self, forKey: .autoTagAfterTranscription) ?? false)
    }
}

/// Meeting tags suggested by OpenAI. The API key is not stored here; see `OpenAICredentials`.
public struct TaggingSettings: Codable, Hashable, Sendable {
    public static let defaultModel = "gpt-6-luna"

    /// Suggest tags for a meeting once its summary is saved. Opt-in: it sends meeting text to OpenAI.
    public var autoTagAfterSummary: Bool
    /// The OpenAI model; empty means `defaultModel`.
    public var model: String

    enum CodingKeys: String, CodingKey {
        case model
        case autoTagAfterSummary = "auto_tag_after_summary"
    }

    public init(autoTagAfterSummary: Bool = false, model: String = TaggingSettings.defaultModel) {
        self.autoTagAfterSummary = autoTagAfterSummary
        self.model = model == "gpt-5.4-mini" ? Self.defaultModel : model
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            autoTagAfterSummary: try values.decodeIfPresent(Bool.self, forKey: .autoTagAfterSummary) ?? false,
            model: try values.decodeIfPresent(String.self, forKey: .model) ?? TaggingSettings.defaultModel
        )
    }

    public func resolvedModel() throws -> String {
        let model = model.trimmingCharacters(in: .whitespaces)
        guard model.isEmpty || model == Self.defaultModel else {
            throw SummaryError("The Decisions API requires the model name gpt-6-luna in Settings → Summarize.")
        }
        return Self.defaultModel
    }
}

public struct AppSettings: Codable, Hashable, Sendable {
    public var includeSystemAudio = true
    public var splitThresholdMinutes: Int = 50
    public var transcription: TranscriptionSettings
    public var summary: SummarySettings
    public var cleanup: AudioCleanupSettings
    public var cli: CLISettings
    public var meetingReminders: MeetingReminderSettings
    public var speakerRecognition: SpeakerRecognitionSettings
    public var tagging: TaggingSettings

    enum CodingKeys: String, CodingKey {
        case transcription, summary, cleanup, cli, tagging
        case includeSystemAudio = "include_system_audio"
        case splitThresholdMinutes = "split_threshold_minutes"
        case meetingReminders = "meeting_reminders"
        case speakerRecognition = "speaker_recognition"
    }

    public init(
        transcription: TranscriptionSettings = .init(), summary: SummarySettings = .init(),
        cleanup: AudioCleanupSettings = .init(), cli: CLISettings = .init(),
        meetingReminders: MeetingReminderSettings = .init(),
        speakerRecognition: SpeakerRecognitionSettings = .init(),
        tagging: TaggingSettings = .init()
    ) {
        self.transcription = transcription
        self.summary = summary
        self.cleanup = cleanup
        self.cli = cli
        self.meetingReminders = meetingReminders
        self.speakerRecognition = speakerRecognition
        self.tagging = tagging
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            transcription: try values.decode(TranscriptionSettings.self, forKey: .transcription),
            summary: try values.decode(SummarySettings.self, forKey: .summary),
            // Records written before recording cleanup existed carry no key.
            cleanup: try values.decodeIfPresent(AudioCleanupSettings.self, forKey: .cleanup) ?? .init(),
            // Records written before the command interface existed carry no key either.
            cli: try values.decodeIfPresent(CLISettings.self, forKey: .cli) ?? .init(),
            // Meeting reminders are opt-in, so records written before them decode as off.
            meetingReminders: try values.decodeIfPresent(MeetingReminderSettings.self, forKey: .meetingReminders) ?? .init(),
            // Auto-tagging is opt-in as well.
            speakerRecognition: try values.decodeIfPresent(SpeakerRecognitionSettings.self, forKey: .speakerRecognition) ?? .init(),
            // Records written before meeting tags carry no key; suggesting tags is opt-in.
            tagging: try values.decodeIfPresent(TaggingSettings.self, forKey: .tagging) ?? .init()
        )
        includeSystemAudio = try values.decodeIfPresent(Bool.self, forKey: .includeSystemAudio) ?? true
        let threshold = try values.decodeIfPresent(Int.self, forKey: .splitThresholdMinutes) ?? 50
        splitThresholdMinutes = threshold > 0 ? threshold : 50
    }

    /// Speech models retired before MOSS became the only supported engine.
    static let retiredSpeechModels: Set<String> = [
        "tiny", "base", "small", "tiny.en", "base.en", "small.en", "vibevoice-1.5b", "vibevoice-7b",
    ]

    /// Reads settings leniently so a record written by the Python app — including one
    /// holding retired providers and API credentials — loads and migrates in place.
    public static func migrating(from object: [String: Any]) -> (settings: AppSettings, changed: Bool) {
        var settings = AppSettings()
        settings.includeSystemAudio = object["include_system_audio"] as? Bool ?? true
        if let threshold = object["split_threshold_minutes"] as? Int, threshold > 0 {
            settings.splitThresholdMinutes = threshold
        }
        var changed = false

        let transcription = object["transcription"] as? [String: Any] ?? [:]
        var model = transcription["model"] as? String ?? SpeechCatalog.defaultModel
        if retiredSpeechModels.contains(model) || SpeechCatalog.transcriptionModels[model] == nil {
            model = SpeechCatalog.defaultModel
            changed = true
        }
        settings.transcription = TranscriptionSettings(
            model: model,
            language: transcription["language"] as? String ?? "auto",
            speakerCount: transcription["speaker_count"] as? Int,
            hotWords: transcription["hot_words"] as? [String] ?? [],
            mode: (transcription["mode"] as? String).flatMap(TranscriptionMode.init(rawValue:)) ?? .quality
        )

        let summary = object["summary"] as? [String: Any] ?? [:]
        let rawProvider = summary["provider"] as? String ?? SummaryProvider.codex.rawValue
        let provider: SummaryProvider
        var resetModel = false
        if let known = SummaryProvider(rawValue: rawProvider) {
            provider = known
        } else {
            // Retired API providers migrate to the closest coding agent and lose their
            // saved model, endpoint, and credential fields.
            provider = rawProvider == "anthropic" ? .claudeCode : .codex
            resetModel = true
            changed = true
        }
        var storedPrompt = summary["agent_prompt"] as? String
        if let prompt = storedPrompt, Summarizer.retiredAgentPrompts.contains(prompt) {
            // Saving settings stores the default prompt verbatim; nobody chose that text.
            storedPrompt = Summarizer.defaultAgentPrompt
            changed = true
        }
        let storedModel = resetModel ? nil : (summary["model"] as? String)
        let storedEffort = resetModel ? nil : (summary["reasoning_effort"] as? String)
        settings.summary = SummarySettings(
            provider: provider,
            model: (storedModel?.isEmpty == false) ? storedModel : provider.defaultModel,
            reasoningEffort: storedEffort.flatMap(ReasoningEffort.init(rawValue:)) ?? .high,
            agentPrompt: storedPrompt ?? Summarizer.defaultAgentPrompt,
            concurrency: summary["concurrency"] as? Int ?? AgentJobLimiter.defaultLimit
        )
        if let stored = summary["concurrency"] as? Int, stored != settings.summary.concurrency { changed = true }
        if let cleanup = object["cleanup"] as? [String: Any] {
            // Reuse the Codable path so the per-field defaults live in one place.
            if let data = try? JSONSerialization.data(withJSONObject: cleanup),
               let decoded = try? JSONDecoder().decode(AudioCleanupSettings.self, from: data) {
                settings.cleanup = decoded
            } else {
                changed = true
            }
        } else {
            changed = true
        }
        if let cli = object["cli"] as? [String: Any] {
            settings.cli = CLISettings(enabled: cli["enabled"] as? Bool ?? true)
        }
        if let reminders = object["meeting_reminders"] as? [String: Any] {
            settings.meetingReminders = MeetingReminderSettings(enabled: reminders["enabled"] as? Bool ?? false)
        }
        if let recognition = object["speaker_recognition"] as? [String: Any] {
            settings.speakerRecognition = SpeakerRecognitionSettings(
                autoTagAfterTranscription: recognition["auto_tag_after_transcription"] as? Bool ?? false
            )
        }

        if let tagging = object["tagging"] as? [String: Any] {
            settings.tagging = TaggingSettings(
                autoTagAfterSummary: tagging["auto_tag_after_summary"] as? Bool ?? false,
                model: tagging["model"] as? String ?? TaggingSettings.defaultModel
            )
        }

        // Obsolete keys such as api_key, base_url, and the retired permission and shell options
        // are dropped by re-encoding.
        if summary["agent_prompt"] as? String == nil || (summary.keys.contains { !["provider", "model", "reasoning_effort", "agent_prompt", "concurrency"].contains($0) }) {
            changed = true
        }
        if transcription["model"] as? String != settings.transcription.model { changed = true }
        return (settings, changed)
    }
}
