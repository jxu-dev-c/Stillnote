// Exercises AppModel without showing an application window or using private meeting data.
import AVFoundation
import Foundation
import SwiftUI
import StillnoteCore

enum StillnoteApp { static let mainWindowID = "main" }

enum RootSheet: String, Identifiable { case record, importAudio; var id: String { rawValue } }

@main struct ModelCheck {
    static func require(_ condition: Bool, line: Int = #line) {
        if !condition { FileHandle.standardError.write(Data("Failed check at line \(line)\n".utf8)) }
        precondition(condition)
    }
    @MainActor static func main() async throws {
        // Hover presentation must cancel stale work and keep only the latest control visible.
        let help = ToolbarHelpState()
        let firstHelp = UUID(), secondHelp = UUID()
        help.show(firstHelp, immediately: false)
        require(help.active == nil)
        help.leave(firstHelp)
        try await Task.sleep(for: .milliseconds(550))
        require(help.active == nil)
        help.show(firstHelp, immediately: false)
        help.show(secondHelp, immediately: true)
        help.leave(firstHelp)
        require(help.active == secondHelp)
        try await Task.sleep(for: .milliseconds(550))
        require(help.active == secondHelp)
        help.dismiss()
        require(help.active == nil)
        help.show(firstHelp, immediately: false)
        // The presentation task may start late on a busy CI runner. Wait for the
        // observable result rather than assuming both tasks resume within 50 ms.
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while help.active != firstHelp && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        require(help.active == firstHelp)
        help.dismiss()
        let root = URL(fileURLWithPath: "/tmp/stillnote-model-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        setenv("STILLNOTE_DATA_DIR", root.path, 1)
        setenv("STILLNOTE_MODEL_DIR", root.appendingPathComponent("models").path, 1)
        // Keep this unsigned, rebuilt-every-run binary away from the login Keychain.
        setenv("STILLNOTE_DISABLE_KEYCHAIN", "1", 1)
        let paths = Paths(dataDirectory: root, modelDirectory: root.appendingPathComponent("models"))
        // A brand-new library gets setup once, even if setup spans several launches.
        let firstRun = AppModel()
        await firstRun.load()
        require(firstRun.isReady && firstRun.setupStep == .welcome)
        firstRun.showSetup(.transcribe)
        await firstRun.shutdown()
        let resumed = AppModel()
        await resumed.load()
        require(resumed.setupStep == .transcribe)
        resumed.showSetup(nil)
        await resumed.shutdown()
        let skipped = AppModel()
        await skipped.load()
        require(skipped.isReady && skipped.setupStep == nil && skipped.meetings.isEmpty)
        // Help can replay setup without changing settings by itself.
        let original = skipped.settings
        skipped.showSetup(.welcome)
        skipped.showSetup(.summary)
        require(skipped.setupStep == .summary && skipped.settings == original)
        skipped.showSetup(nil)
        await skipped.shutdown()
        let store = try Store(paths: paths)
        for id in ["a", "b"] {
            var m = Meeting(id: id, title: "Meeting \(id)", audioName: "synthetic.wav", language: "en", speakerCount: nil, duration: 60)
            m.segments = [Segment(id: "1", start: 0, end: 1, speaker: "s", text: "Transcript \(id)")]
            try await store.insert(m)
        }
        // A notch, an unknown model, or a second display must not put a clock in the menu bar.
        for mac in ["Mac17,10", "Mac17,11", "Mac17,12", "Mac17,13"] {
            require(RecordingIsland.supportsTimer(model: mac, singleBuiltInDisplay: true))
            require(!RecordingIsland.supportsTimer(model: mac, singleBuiltInDisplay: false))
        }
        require(!RecordingIsland.supportsTimer(model: "Mac17,9", singleBuiltInDisplay: true))
        require(!RecordingIsland.supportsTimer(model: "", singleBuiltInDisplay: true))
        let model = AppModel()
        require(model.recordingMenuStatus == nil)
        await model.load()
        FileHandle.standardError.write(Data("startup: \(model.startupError ?? "ready")\n".utf8))
        require(model.isReady && model.meetings.count == 2 && model.setupStep == nil)
        require(model.selectedMeeting == nil)
        model.selectSummaryProvider(.claudeCode)
        require(model.settings.summary.provider == .claudeCode)
        require(model.settings.summary.model == SummaryProvider.claudeCode.defaultModel)
        model.selectSummaryProvider(.codex)
        await model.loadDetail("a")
        require(model.selectedMeeting?.segments.first?.text == "Transcript a")
        let revision = model.meetingSearchRevision
        await model.edit("b") { $0.progress = 42 }
        require(model.meetingSearchRevision == revision)
        require(model.selectedMeeting?.id == "a")
        try await checkSavedEdits(model)
        require(model.meetingSearchRevision > revision)
        let matches = try await model.searchMeetings("renamed")
        require(matches == ["b"])
        let found = try await send(["search", "Transcript b", "--in", "transcript"], to: model)
        guard let hit = try found.payload?.decoded(SearchPayload.self).results.first,
              let segmentID = hit.hits.first?.segmentID else { preconditionFailure("No addressable transcript hit") }
        require(hit.id == "b" && segmentID == "1")
        let response = try await send(["transcript", "set", hit.id, "--segment", segmentID,
                                       "--text", "Corrected through CLI"], to: model)
        require(response.code == .ok)
        require(model.selectedMeeting?.id == "a")
        let corrected = try await model.searchMeetings("corrected through cli")
        require(corrected == ["b"])
        let first = Task { @MainActor in await model.loadDetail("a") }
        await Task.yield()
        let last = Task { @MainActor in await model.loadDetail("b") }
        await first.value; await last.value
        require(model.selectedMeeting?.id == "b")
        require(model.selectedMeeting?.title == "Renamed")
        require(model.selectedMeeting?.segments.first?.text == "Corrected through CLI")
        await model.edit("b") { $0.notes = "Live edit" }
        require(model.selectedMeeting?.notes == "Live edit")
        try await checkCommandJobs(model)
        await model.loadDetail(nil)
        require(model.selectedMeeting == nil)
        await model.loadDetail("a")
        await model.delete("a")
        require(model.libraryItem("a") == nil && model.selectedMeeting == nil)
        require(model.recentlyDeleted.contains { $0.id == "a" })
        await model.restoreDeleted("a")
        require(model.libraryItem("a") != nil && model.recentlyDeleted.isEmpty)
        await model.loadDetail("a")
        require(model.selectedMeeting?.id == "a")
        await model.loadDetail("missing")
        require(model.detailError != nil && model.selectedMeeting == nil)
        // A recording in progress is deleted as a meeting is: saved, then moved to Recently
        // Deleted, from where it can be restored. Discarding leaves nothing behind.
        require(!model.canDeleteRecording)
        require(await model.deleteRecording() == nil)
        try writeSession("deleted", paths: paths)
        await model.recorder.recover()
        require(model.canDeleteRecording)
        require(model.recordingMenuStatus == .stopped)
        model.showSetup(.welcome)
        require(model.setupStep == nil) // Never cover the recovery controls.
        let deleted = await model.deleteRecording()
        require(deleted?.id == "deleted" && model.recorder.session == nil)
        require(model.libraryItem("deleted") == nil)
        require(model.recentlyDeleted.contains { $0.id == "deleted" })
        await model.restoreDeleted("deleted")
        require(model.libraryItem("deleted")?.duration == 1)
        require(FileManager.default.fileExists(atPath: paths.audioURL("deleted").path))
        try await checkImportAndRecovery(model)
        try await checkCommandSettings(model)
        try await checkSummaryOverrides(model)
        try writeSession("discarded", paths: paths)
        await model.recorder.recover()
        // A confirmation left open for an earlier recording must not discard this one.
        await model.discardRecording("deleted")
        require(model.recorder.session?.id == "discarded")
        await model.discardRecording("discarded")
        require(model.recorder.session == nil && !model.canDeleteRecording)
        require(model.recordingMenuStatus == nil)
        require(model.libraryItem("discarded") == nil)
        require(!model.recentlyDeleted.contains { $0.id == "discarded" })
        require(!FileManager.default.fileExists(
            atPath: paths.recordingsDirectory.appendingPathComponent("discarded").path))
        // Concurrent changeSettings calls must not let an earlier in-flight save clobber
        // a newer edit on MainActor or in SQLite.
        model.changeSettings { $0.cleanup.trimRecording = false }
        await Task.yield()
        model.changeSettings { $0.cleanup.suppressNonSpeech = false }
        require(model.settings.cleanup.trimRecording == false)
        require(model.settings.cleanup.suppressNonSpeech == false)
        model.changeSettings { $0.cleanup.sensitivity = .aggressive }
        let settingsDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while (try await store.settings().cleanup.sensitivity) != .aggressive
            && ContinuousClock.now < settingsDeadline
        {
            try await Task.sleep(for: .milliseconds(20))
        }
        let persistedCleanup = try await store.settings().cleanup
        require(model.settings.cleanup == persistedCleanup)
        require(persistedCleanup.trimRecording == false)
        require(persistedCleanup.suppressNonSpeech == false)
        require(persistedCleanup.sensitivity == .aggressive)
        try await checkPeopleLayout(model)
        await model.shutdown()
        try await checkTranscriptReady(root.appendingPathComponent("event-test"))
        print("PASS: first-run and resumed setup, settings, metadata-only load, on-demand detail, background search, CLI edits to unopened meetings, revisions, rapid selection, edit refresh, eviction, deletion, missing detail, and deleting or discarding a recording")
    }

    /// A selected profile used to make the split view taller than the Settings window,
    /// pushing both the sidebar and the editor offscreen even with only three people.
    @MainActor static func checkPeopleLayout(_ model: AppModel) async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: SettingsView.width, height: 640),
                              styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: SettingsView().environment(model))
        window.contentView = host
        func splitView(in view: NSView) -> NSSplitView? {
            if let split = view as? NSSplitView { return split }
            return view.subviews.lazy.compactMap { splitView(in: $0) }.first
        }

        for count in [3, 50] {
            for index in model.speakerProfiles.count..<count {
                try await model.saveSpeakerProfile(SpeakerProfile(name: "Person \(index)"))
            }
            model.settingsPage = .record
            host.layoutSubtreeIfNeeded()
            model.settingsPage = .people
            host.layoutSubtreeIfNeeded()
            // Let onAppear select the first profile and lay out its editor.
            await Task.yield()
            host.layoutSubtreeIfNeeded()
            guard let split = splitView(in: host) else { preconditionFailure("Missing Settings split view") }
            require(split.fittingSize.height <= host.bounds.height)
            require(host.bounds.contains(split.convert(split.bounds, to: host)))
        }
    }

    /// One second of synthetic microphone audio, as an interrupted capture leaves it.
    static func writeSession(_ id: String, paths: Paths) throws {
        let directory = paths.recordingsDirectory.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // The session state has no public initializer; write the descriptor capture leaves.
        let options = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(CaptureOptions(title: "Synthetic recording")))
        let state: [String: Any] = [
            "id": id, "status": CaptureState.stopped.rawValue, "elapsed": 1, "options": options,
            "startedAt": Meeting.now(),
        ]
        try JSONSerialization.data(withJSONObject: state)
            .write(to: directory.appendingPathComponent("session.json"))
        let writer = try PCMWriter(url: directory.appendingPathComponent("microphone.wav"))
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(captureRate),
                                   channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(captureRate))!
        buffer.frameLength = buffer.frameCapacity
        buffer.floatChannelData![0].update(repeating: 0.25, count: Int(buffer.frameLength))
        _ = try writer.append(buffer, at: 0)
        try writer.close()
    }
}
