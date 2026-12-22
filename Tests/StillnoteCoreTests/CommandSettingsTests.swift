import Foundation
import Testing
@testable import StillnoteCore

@Suite struct CommandSettingsTests {
    @Test func installedCLIResolvesTheAppManifestThroughASymlink() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let contents = root.appendingPathComponent("Stillnote.app/Contents")
        let helper = contents.appendingPathComponent("Helpers/stillnote")
        try FileManager.default.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: helper)
        let link = root.appendingPathComponent("stillnote")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: helper)
        #expect(SpeechCatalog.helperManifest(for: link)?.path ==
            contents.resolvingSymlinksInPath().appendingPathComponent("Resources/speech_models.json").path)
        #expect(SpeechCatalog.helperManifest(for: root.appendingPathComponent("debug/StillnoteCLI")) == nil)
    }

    typealias Key = CommandSettings.Writable

    @Test func strictValuesAndNoOtherWritablePreferences() throws {
        #expect(Set(Key.allCases.map(\.rawValue)) == Set(["transcription.mode", "transcription.hot_words",
            "cleanup.trim_recording", "cleanup.suppress_non_speech", "cleanup.sensitivity"]))
        for name in ["summary.model", "summary.provider", "summary.agent_prompt", "cli.enabled", "hook",
                     "recording.include_system_audio", "tagging.auto_tag_after_summary", "transcription.language"] {
            #expect(Key(rawValue: name) == nil)
        }
        let settings = AppSettings()
        for (key, invalid) in [(Key.mode, "fast"), (.hotWords, "text"), (.hotWords, "[1]"),
                               (.hotWords, "null"), (.trimRecording, "1"), (.suppressNonSpeech, "False"),
                               (.sensitivity, "high")] {
            #expect(throws: CLIError.self) { try key.applying(invalid, to: settings) }
        }
        let changed = try Key.hotWords.applying(#"[" A ","B","A","", "a"]"#, to: settings)
        #expect(changed.transcription.hotWords == ["A", "B", "a"])
        #expect(try Key.hotWords.applying("[]", to: changed) == settings)
        #expect(throws: CLIError.self) { try Key.hotWords.confirmation(expected: changed, current: changed, persisted: settings) }
        #expect(throws: CLIError.self) { try Key.hotWords.confirmation(expected: changed, current: settings, persisted: changed) }
        let overrides: [(Key, String)] = [(.mode, "low-memory"), (.sensitivity, "conservative"),
                                           (.trimRecording, "false"), (.suppressNonSpeech, "true")]
        for (key, text) in overrides {
            let updated = try key.applying(text, to: settings)
            #expect(updated.summary == settings.summary && updated.tagging == settings.tagging && updated.cli == settings.cli)
            let confirmed = try key.confirmation(expected: updated, current: updated, persisted: updated)
            #expect(confirmed.message == "\(key.rawValue) = \(text)")
        }
    }

    @Test func settingsReportsOnlyPublicFieldsInBothModes() async throws {
        let paths = try temporaryPaths()
        defer { try? FileManager.default.removeItem(at: paths.dataDirectory.deletingLastPathComponent()) }
        let store = try Store(paths: paths)
        let reader = try Store(paths: paths, readOnly: true)
        var settings = AppSettings()
        settings.summary.agentPrompt = "SECRET-PROMPT"
        settings.transcription.speakerCount = 4
        settings.meetingReminders.enabled = true
        try await store.saveSettings(settings)
        for section in CommandSettings.sections(settings).keys {
            let request = CLIRequest(command: ["settings", "show"], values: ["section": section])
            let live = try #require(try await CommandRunner.read(request, store: store))
            #expect(try await CommandRunner.read(request, store: reader) == live)
            #expect(live.message.hasPrefix(section + "."))
            #expect(!live.message.contains("SECRET-PROMPT") && live.payload?.text.contains("SECRET-PROMPT") == false)
        }
    }
}
