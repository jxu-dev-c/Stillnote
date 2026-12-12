import AVFoundation
import Foundation
import Testing
@testable import StillnoteCore

@Suite @MainActor struct RecordingRecoveryTests {
    @Test(arguments: [true, false])
    func savingARecordingPreservesTitleOwnership(automatic: Bool) async throws {
        let paths = try temporaryPaths()
        defer { try? FileManager.default.removeItem(at: paths.dataDirectory.deletingLastPathComponent()) }
        let store = try Store(paths: paths)
        let title = CaptureOptions.defaultTitle()
        try writeSession(
            id: "title", paths: paths, options: CaptureOptions(title: title, automaticTitle: automatic)
        )
        let recorder = RecordingCoordinator(store: store, paths: paths)
        await recorder.recover()
        let meeting = try await recorder.finish()
        #expect(meeting.automaticTitle == automatic)
        let saved = try await Store(paths: paths).get(meeting.id)
        #expect(saved.title == title)
        #expect(saved.automaticTitle == automatic)
    }

    @Test func aSavedRecordingIsPlacedWhenCaptureStartedNotWhenItWasSaved() async throws {
        let paths = try temporaryPaths()
        defer { try? FileManager.default.removeItem(at: paths.dataDirectory.deletingLastPathComponent()) }
        let store = try Store(paths: paths)
        // Recovered the next day: the save time is far from when the meeting happened.
        let started = "2026-09-30T09:00:00.000+00:00"
        try writeSession(id: "dated", paths: paths, startedAt: started)
        try writeSession(id: "legacy", paths: paths)
        let recorder = RecordingCoordinator(store: store, paths: paths)

        await recorder.recover()
        let first = try await recorder.finish()
        await recorder.recover()
        let second = try await recorder.finish()
        let dated = try #require([first, second].first { $0.id == "dated" })
        let legacy = try #require([first, second].first { $0.id == "legacy" })

        #expect(dated.recordedAt == started)
        #expect(try await Store(paths: paths).get("dated").startDate == Meeting.parseTimestamp(started))
        // A session written before the start was recorded falls back to its save time.
        #expect(legacy.recordedAt == nil)
        #expect(abs(legacy.startDate.timeIntervalSince(legacy.createdDate) + legacy.duration) < 0.01)
    }

    @Test func trimmedSilenceMovesTheStartToTheKeptAudio() {
        #expect(RecordingCoordinator.keptAudioStart(startedAt: "2026-09-30T09:00:00.000+00:00", head: 90)
            == "2026-09-30T09:01:30.000+00:00")
        #expect(RecordingCoordinator.keptAudioStart(startedAt: nil, head: 90) == nil)
    }

    @Test func savedAudioSurvivesInterruptedTranscription() async throws {
        let paths = try temporaryPaths()
        defer { try? FileManager.default.removeItem(at: paths.dataDirectory.deletingLastPathComponent()) }
        let store = try Store(paths: paths)
        try writeSession(id: "saved", paths: paths)
        let recorder = RecordingCoordinator(store: store, paths: paths)
        await recorder.recover()
        let meeting = try await recorder.finish()
        let audio = MediaFile.audioURL(for: meeting, paths: paths)
        #expect(try AVAudioFile(forReading: audio).length == Int64(captureRate))

        try await store.update(meeting.id) { $0.status = .transcribing }
        await recorder.shutdown()
        let reopened = try Store(paths: paths)
        try await reopened.markInterruptedJobs()
        let recovered = RecordingCoordinator(store: reopened, paths: paths)
        await recovered.recover()
        #expect(recovered.session == nil)
        #expect(try await reopened.get(meeting.id).status == .error)
        let decoded = try await AudioDecoder.decode(audio, to: paths.dataDirectory.appendingPathComponent("test.f32"))
        #expect(abs(decoded.duration - 1) < 0.01)
        #expect(decoded.peak > 0.2)
    }

    @Test func overlappingSavesKeepOneMeetingAndItsAudio() async throws {
        let paths = try temporaryPaths()
        defer { try? FileManager.default.removeItem(at: paths.dataDirectory.deletingLastPathComponent()) }
        let store = try Store(paths: paths)
        try writeSession(id: "overlap", paths: paths)
        let recorder = RecordingCoordinator(store: store, paths: paths)
        await recorder.recover()

        let first = Task { try await recorder.finish() }
        let second = Task { try await recorder.finish() }
        let results = await [first.result, second.result]
        for result in results {
            #expect((try? result.get().id) == "overlap")
        }
        #expect(try await store.list().count == 1)
        #expect(FileManager.default.fileExists(atPath: paths.audioURL("overlap").path))
        let meeting = try await store.get("overlap")
        #expect(try AVAudioFile(forReading: MediaFile.audioURL(for: meeting, paths: paths)).length == Int64(captureRate))
        #expect(!recorder.isSaving)
    }

    @Test func discardDuringSavePreservesAudioAndTheNextRecoveredSession() async throws {
        let paths = try temporaryPaths()
        defer { try? FileManager.default.removeItem(at: paths.dataDirectory.deletingLastPathComponent()) }
        let store = try Store(paths: paths)
        try writeSession(id: "first", paths: paths)
        try writeSession(id: "next", paths: paths)
        let recorder = RecordingCoordinator(store: store, paths: paths)
        await recorder.recover()

        let saving = Task { try await recorder.finish() }
        let discarding = Task { await recorder.discard() }
        let meeting = try await saving.value
        await discarding.value
        #expect(meeting.id == "first")
        #expect(try AVAudioFile(forReading: MediaFile.audioURL(for: meeting, paths: paths)).length == Int64(captureRate))
        #expect(recorder.session?.id == "next")
        #expect(FileManager.default.fileExists(atPath: paths.recordingsDirectory.appendingPathComponent("next/session.json").path))
    }

    @Test func failedSaveKeepsTheSourcesAndCanBeRetried() async throws {
        let paths = try temporaryPaths()
        defer { try? FileManager.default.removeItem(at: paths.dataDirectory.deletingLastPathComponent()) }
        let writable = try Store(paths: paths)
        let readOnly = try Store(paths: paths, readOnly: true)
        try writeSession(id: "retry", paths: paths)
        let recorder = RecordingCoordinator(store: readOnly, paths: paths)
        await recorder.recover()
        // Refuse the database commit after the audio has been written.
        await #expect(throws: StoreError.self) { try await recorder.finish() }
        #expect(!recorder.isSaving)
        #expect(recorder.session?.id == "retry")
        #expect(try await writable.list().isEmpty)
        let source = paths.recordingsDirectory.appendingPathComponent("retry/microphone.wav")
        #expect(try AVAudioFile(forReading: source).length == Int64(captureRate))

        let reopened = RecordingCoordinator(store: writable, paths: paths)
        await reopened.recover()
        let meeting = try await reopened.finish()
        #expect(try AVAudioFile(forReading: MediaFile.audioURL(for: meeting, paths: paths)).length == Int64(captureRate))
    }

    @Test func recoversInterruptedSessionAndPreservesItOnRepeatedLoad() async throws {
        let paths = try temporaryPaths()
        defer { try? FileManager.default.removeItem(at: paths.dataDirectory.deletingLastPathComponent()) }
        let store = try Store(paths: paths)
        let directory = paths.recordingsDirectory.appendingPathComponent("interrupted")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let state = RecordingSessionState(
            id: "interrupted", status: .recording, elapsed: 42, error: nil,
            options: CaptureOptions(title: "Recovered meeting")
        )
        try JSONEncoder().encode(state).write(to: directory.appendingPathComponent("session.json"))
        let recorder = RecordingCoordinator(store: store, paths: paths)
        await recorder.recover()
        #expect(recorder.isRecoveredSession)
        #expect(recorder.session?.id == state.id)
        #expect(recorder.session?.elapsed == 42)
        #expect(recorder.session?.error != nil)
        let recovered = recorder.session
        await recorder.recover()
        #expect(recorder.session == recovered)
        #expect(FileManager.default.fileExists(atPath: directory.path))
    }

    @Test func legacySessionJSONWithoutNotesOrLinksDecodesWithDefaults() async throws {
        let paths = try temporaryPaths()
        defer { try? FileManager.default.removeItem(at: paths.dataDirectory.deletingLastPathComponent()) }
        let store = try Store(paths: paths)
        let directory = paths.recordingsDirectory.appendingPathComponent("legacy-json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let options = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(CaptureOptions(title: "Legacy session"))
        )
        let raw: [String: Any] = [
            "id": "legacy-json",
            "status": CaptureState.stopped.rawValue,
            "elapsed": 12,
            "options": options,
        ]
        try JSONSerialization.data(withJSONObject: raw)
            .write(to: directory.appendingPathComponent("session.json"))

        let recorder = RecordingCoordinator(store: store, paths: paths)
        await recorder.recover()
        #expect(recorder.session?.id == "legacy-json")
        #expect(recorder.session?.notes == "")
        #expect(recorder.session?.contextLinks == [])
    }

    @Test func liveNotesAndContextLinksPersistAcrossRecoveryAndSaveIntoMeeting() async throws {
        let paths = try temporaryPaths()
        defer { try? FileManager.default.removeItem(at: paths.dataDirectory.deletingLastPathComponent()) }
        let store = try Store(paths: paths)
        try writeSession(id: "live-context", paths: paths)
        let recorder = RecordingCoordinator(store: store, paths: paths)
        await recorder.recover()

        try recorder.updateNotes("Action: review latency benchmarks")
        try recorder.addContextLink(ContextLink(url: "https://example.com/pr/130", title: "PR #130"))
        try recorder.addContextLink(ContextLink(url: "https://example.com/temp", title: "Temp"))
        try recorder.saveContextLink(
            ContextLink(url: "https://example.com/pr/130", title: "Updated PR #130"),
            replacing: "https://example.com/pr/130"
        )
        _ = recorder.removeContextLink("https://example.com/temp")

        #expect(recorder.session?.notes == "Action: review latency benchmarks")
        #expect(recorder.session?.contextLinks == [ContextLink(url: "https://example.com/pr/130", title: "Updated PR #130")])

        // Simulate app restart before saving the recording.
        let reopened = RecordingCoordinator(store: store, paths: paths)
        await reopened.recover()
        #expect(reopened.session?.notes == "Action: review latency benchmarks")
        #expect(reopened.session?.contextLinks == [ContextLink(url: "https://example.com/pr/130", title: "Updated PR #130")])

        let meeting = try await reopened.finish()
        #expect(meeting.notes == "Action: review latency benchmarks")
        #expect(meeting.contextLinks == [ContextLink(url: "https://example.com/pr/130", title: "Updated PR #130")])

        let stored = try await store.get("live-context")
        #expect(stored.notes == "Action: review latency benchmarks")
        #expect(stored.contextLinks == [ContextLink(url: "https://example.com/pr/130", title: "Updated PR #130")])
    }

    @Test func silentOrEmptySystemAudioProducesNonfatalCaptureWarningWithoutBlockingSave() async throws {
        let paths = try temporaryPaths()
        defer { try? FileManager.default.removeItem(at: paths.dataDirectory.deletingLastPathComponent()) }
        let store = try Store(paths: paths)

        // Case 1: system audio enabled, empty (header-only) system.wav
        try writeSession(
            id: "empty-system", paths: paths,
            options: CaptureOptions(title: "Empty system", systemAudio: true),
            systemTone: .empty
        )
        // Case 2: system audio enabled, zero-filled system.wav
        try writeSession(
            id: "silent-system", paths: paths,
            options: CaptureOptions(title: "Silent system", systemAudio: true),
            systemTone: .level(0)
        )
        // Case 3: system audio enabled, audible system.wav
        try writeSession(
            id: "audible-system", paths: paths,
            options: CaptureOptions(title: "Audible system", systemAudio: true),
            systemTone: .level(0.2)
        )
        // Case 4: microphone-only control (system audio disabled)
        try writeSession(
            id: "mic-only", paths: paths,
            options: CaptureOptions(title: "Mic only", systemAudio: false),
            systemTone: .missing
        )
        // Case 5: audible system audio earlier, then lost after route recovery failed
        try writeSession(
            id: "lost-mid-call", paths: paths,
            options: CaptureOptions(title: "Lost mid-call", systemAudio: true),
            systemTone: .level(0.2),
            captureWarning: SystemAudioWarning.lostAfterRouteChangeMessage
        )
        // Case 6: system audio off in options, but auto-activated for headphones and yielded silence
        try writeSession(
            id: "auto-headphone-silent", paths: paths,
            options: CaptureOptions(title: "Auto headphone silent", systemAudio: false),
            systemTone: .empty,
            systemAudioActivated: true
        )

        let recorder = RecordingCoordinator(store: store, paths: paths)
        var saved: [String: Meeting] = [:]
        for _ in 0..<6 {
            await recorder.recover()
            let meeting = try await recorder.finish()
            saved[meeting.id] = meeting
        }

        let empty = try #require(saved["empty-system"])
        #expect(empty.status == .ready)
        #expect(empty.captureWarning == SystemAudioWarning.savedSilenceMessage)

        let silent = try #require(saved["silent-system"])
        #expect(silent.status == .ready)
        #expect(silent.captureWarning == SystemAudioWarning.savedSilenceMessage)

        let audible = try #require(saved["audible-system"])
        #expect(audible.status == .ready)
        #expect(audible.captureWarning == nil)

        let micOnly = try #require(saved["mic-only"])
        #expect(micOnly.status == .ready)
        #expect(micOnly.captureWarning == nil)

        let lostMidCall = try #require(saved["lost-mid-call"])
        #expect(lostMidCall.status == .ready)
        #expect(lostMidCall.captureWarning == SystemAudioWarning.lostAfterRouteChangeMessage)

        let autoHeadphoneSilent = try #require(saved["auto-headphone-silent"])
        #expect(autoHeadphoneSilent.status == .ready)
        #expect(autoHeadphoneSilent.captureWarning == SystemAudioWarning.savedSilenceMessage)

        // Capture warning survives clearing `error` (as transcription does) and splitting.
        let updated = try await store.update(empty.id) {
            $0.error = nil
            $0.duration = 2_500
        }
        #expect(updated.captureWarning == SystemAudioWarning.savedSilenceMessage)
        let parts = try RecordingSplit.parts(updated)
        #expect(parts.count == 3)
        #expect(parts.allSatisfy { $0.captureWarning == SystemAudioWarning.savedSilenceMessage })
    }

    private enum SystemTrackFixture { case missing, empty, level(Float) }

    private func writeSession(
        id: String, paths: Paths, options: CaptureOptions = CaptureOptions(title: "Synthetic meeting"),
        startedAt: String? = nil, systemTone: SystemTrackFixture = .missing,
        captureWarning: String? = nil, systemAudioActivated: Bool = false
    ) throws {
        let directory = paths.recordingsDirectory.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let state = RecordingSessionState(
            id: id, status: .stopped, elapsed: 1, error: nil,
            captureWarning: captureWarning, systemAudioActivated: systemAudioActivated,
            options: options, startedAt: startedAt
        )
        try JSONEncoder().encode(state).write(to: directory.appendingPathComponent("session.json"))
        let writer = try PCMWriter(url: directory.appendingPathComponent("microphone.wav"))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: writer.target, frameCapacity: UInt32(captureRate)))
        buffer.frameLength = buffer.frameCapacity
        buffer.floatChannelData![0].update(repeating: 0.25, count: Int(buffer.frameLength))
        _ = try writer.append(buffer, at: 0)
        try writer.close()

        switch systemTone {
        case .missing:
            break
        case .empty:
            let systemWriter = try PCMWriter(url: directory.appendingPathComponent("system.wav"))
            try systemWriter.close()
        case .level(let amplitude):
            let systemWriter = try PCMWriter(url: directory.appendingPathComponent("system.wav"))
            let systemBuffer = try #require(
                AVAudioPCMBuffer(pcmFormat: systemWriter.target, frameCapacity: UInt32(captureRate))
            )
            systemBuffer.frameLength = systemBuffer.frameCapacity
            systemBuffer.floatChannelData![0].update(repeating: amplitude, count: Int(systemBuffer.frameLength))
            _ = try systemWriter.append(systemBuffer, at: 0)
            try systemWriter.close()
        }
    }
}
