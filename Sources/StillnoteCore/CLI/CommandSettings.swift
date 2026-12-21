import Foundation

/// A deliberate output allowlist. Adding a stored property never makes it readable over
/// the command interface. In particular, never encode SummarySettings or provider probes.
public enum CommandSettings {
    public enum Value: Encodable, Equatable, Sendable {
        case text(String)
        case integer(Int)
        case flag(Bool)
        case words([String])

        public func encode(to encoder: Encoder) throws {
            var value = encoder.singleValueContainer()
            switch self {
            case .text(let string): try value.encode(string)
            case .integer(let number): try value.encode(number)
            case .flag(let flag): try value.encode(flag)
            case .words(let words): try value.encode(words)
            }
        }

        var label: String {
            switch self {
            case .text(let text): return text
            case .integer(let number): return String(number)
            case .flag(let flag): return String(flag)
            case .words(let words): return words.isEmpty ? "[]" : words.joined(separator: ", ")
            }
        }
    }

    static let help = "Show saved settings. --section selects transcription (model, language, speaker_count, hot_words, mode), "
        + "summary (provider, model, reasoning_effort, concurrency), cleanup (trim_recording, suppress_non_speech, sensitivity), "
        + "cli or meeting_reminders (enabled), recording (include_system_audio, split_threshold_minutes), "
        + "speaker_recognition (auto_tag_after_transcription) or tagging (auto_tag_after_summary, model)."

    static func sections(_ settings: AppSettings) -> [String: [String: Value]] {
        let transcription = settings.transcription
        var speech: [String: Value] = [
            "model": .text(transcription.model), "language": .text(transcription.language),
            "hot_words": .words(transcription.hotWords), "mode": .text(transcription.mode.rawValue)
        ]
        if let count = transcription.speakerCount { speech["speaker_count"] = .integer(count) }
        return [
            "transcription": speech,
            "summary": [
                "model": .text(settings.summary.model), "provider": .text(settings.summary.provider.rawValue),
                "reasoning_effort": .text(settings.summary.reasoningEffort.rawValue),
                "concurrency": .integer(settings.summary.concurrency)
            ],
            "cleanup": [
                "trim_recording": .flag(settings.cleanup.trimRecording),
                "suppress_non_speech": .flag(settings.cleanup.suppressNonSpeech),
                "sensitivity": .text(settings.cleanup.sensitivity.rawValue)
            ],
            "cli": ["enabled": .flag(settings.cli.enabled)],
            "meeting_reminders": ["enabled": .flag(settings.meetingReminders.enabled)],
            "recording": [
                "include_system_audio": .flag(settings.includeSystemAudio),
                "split_threshold_minutes": .integer(settings.splitThresholdMinutes)
            ],
            "speaker_recognition": ["auto_tag_after_transcription": .flag(settings.speakerRecognition.autoTagAfterTranscription)],
            "tagging": ["auto_tag_after_summary": .flag(settings.tagging.autoTagAfterSummary), "model": .text(settings.tagging.model)]
        ]
    }

    static func show(_ settings: AppSettings, section: String?) throws -> CLIResponse {
        var result = sections(settings)
        if let section {
            guard let selected = result[section] else { throw CLIError.usage("Unknown settings section. \(help)") }
            result = [section: selected]
        }
        let lines = result.keys.sorted().flatMap { section in
            (result[section] ?? [:]).sorted { $0.key < $1.key }.map { "\(section).\($0.key) = \($0.value.label)" }
        }
        return try .success(lines.joined(separator: "\n"), result)
    }
}

extension CommandSettings {
    /// CLI writes intentionally cover fewer settings than reads. A new app preference
    /// cannot become writable unless it is listed and validated here.
    public enum Writable: String, CaseIterable, Sendable {
        case mode = "transcription.mode"
        case hotWords = "transcription.hot_words"
        case trimRecording = "cleanup.trim_recording"
        case suppressNonSpeech = "cleanup.suppress_non_speech"
        case sensitivity = "cleanup.sensitivity"

        public func applying(_ text: String, to original: AppSettings) throws -> AppSettings {
            var settings = original
            switch self {
            case .mode:
                guard let mode = TranscriptionMode(rawValue: text) else {
                    throw CLIError.usage("Use quality, balanced or low-memory for transcription.mode.")
                }
                settings.transcription.mode = mode
            case .hotWords:
                guard let words = try? JSONDecoder().decode([String].self, from: Data(text.utf8)) else {
                    throw CLIError.usage("Use a JSON array of strings for transcription.hot_words.")
                }
                settings.transcription.hotWords = TranscriptionSettings.normalizeHotWords(words)
            case .trimRecording, .suppressNonSpeech:
                guard text == "true" || text == "false" else { throw CLIError.usage("Use true or false for \(rawValue).") }
                if self == .trimRecording { settings.cleanup.trimRecording = text == "true" }
                else { settings.cleanup.suppressNonSpeech = text == "true" }
            case .sensitivity:
                guard let sensitivity = CleanupSensitivity(rawValue: text) else {
                    throw CLIError.usage("Use conservative, balanced or aggressive for cleanup.sensitivity.")
                }
                settings.cleanup.sensitivity = sensitivity
            }
            return settings
        }

        public func confirmation(expected: AppSettings, current: AppSettings, persisted: AppSettings) throws -> CLIResponse {
            let keys = rawValue.components(separatedBy: ".")
            func value(_ settings: AppSettings) -> Value? { sections(settings)[keys[0]]?[keys[1]] }
            guard let saved = value(persisted), saved == value(expected), saved == value(current) else {
                throw CLIError.busy("This setting changed during the save. Check the current value in Settings.")
            }
            return try .success("\(rawValue) = \(saved.label)", ["key": Value.text(rawValue), "value": saved])
        }
    }
}
