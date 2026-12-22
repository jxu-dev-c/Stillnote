// Design exercise only. No subprocess, setting or executable selection is built into the app.
import Foundation
import SQLite3
import StillnoteCore

extension ModelCheck {
    private static func receive(_ event: AppModel.TranscriptReady, in directory: URL) throws -> Int32 {
        let input = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", URL(fileURLWithPath: "scripts/tests/fixtures/transcript_receiver.py").path]
        process.currentDirectoryURL = directory
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(event))
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        return process.terminationStatus
    }

    @MainActor static func checkTranscriptReady(_ root: URL) async throws {
        let paths = Paths(dataDirectory: root, modelDirectory: root.appendingPathComponent("models"))
        setenv("STILLNOTE_DATA_DIR", paths.dataDirectory.path, 1)
        setenv("STILLNOTE_MODEL_DIR", paths.modelDirectory.path, 1)
        let store = try Store(paths: paths)
        var source = Meeting(id: "original", title: "Private title", audioName: "private.wav", language: "en",
                             speakerCount: nil, duration: 1202)
        source.notes = "Private note"
        source.status = .transcribing
        try await store.insert(source)
        let parts = try RecordingSplit.parts(source)
        for part in parts { try await store.insert(part) }

        let channel = AsyncStream<AppModel.TranscriptReady>.makeStream(bufferingPolicy: .bufferingOldest(8))
        let model = AppModel(transcriptReady: channel.continuation)
        await model.load()
        require(model.isReady && model.libraryItem(source.id)?.status == .error) // launch recovery
        let receiver = Task.detached {
            var received: [AppModel.TranscriptReady] = []
            for await event in channel.stream {
                let status = try receive(event, in: root)
                require(status == (received.isEmpty ? 23 : 0))
                received.append(event)
            }
            return received
        }

        let successful: AppModel.TranscriptionOperation = { progress in
            progress(10, "Working")
            progress(85, "More work")
            return try MossParser.parse("[0][S01]Private words[1]", duration: 2, language: "en")
        }
        func run(_ id: String, _ work: @escaping AppModel.TranscriptionOperation) async throws {
            require(await model.enqueueTranscription(id, speakerCount: nil, thenSummarize: false,
                                                      thenName: nil, operation: work) != nil)
            let deadline = ContinuousClock.now + .seconds(5)
            while model.isTranscribing, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            require(!model.isTranscribing && model.libraryItem(id)?.status != .transcribing)
        }

        try await run(source.id, successful)
        let entered = root.appendingPathComponent("entered")
        let deadline = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: entered.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        require(FileManager.default.fileExists(atPath: entered.path))
        require(try await store.get(source.id).segments.first?.text == "Private words")
        try await run(source.id, successful)
        for part in parts { try await run(part.id, successful) }
        // The blocked receiver neither holds the job queue nor prevents commits.
        require(try await store.get(parts[1].id).status == .transcribed)
        try Data().write(to: root.appendingPathComponent("release"))
        await model.edit(source.id) {
            $0.summary = MeetingSummary(overview: "Private summary", keyPoints: [], decisions: [], actionItems: [],
                                        provider: "local", model: "sample", generatedAt: Meeting.now())
            $0.status = .complete
            $0.title = "A later rename"
        }
        try await run(source.id) { _ in throw CancellationError() }
        require(try await store.get(source.id).status == .complete)
        try await run(parts[0].id) { _ in throw SpeechError.message("Synthetic inference failure") }
        require(try await store.get(parts[0].id).status == .error)
        var db: OpaquePointer?
        require(sqlite3_open(paths.databaseURL.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        require(sqlite3_exec(db, """
            CREATE TRIGGER reject_transcript BEFORE UPDATE ON meetings
            WHEN json_extract(NEW.data, '$.stage') = 'Transcript ready'
            BEGIN SELECT RAISE(ABORT, 'synthetic persistence failure'); END
            """, nil, nil, nil) == SQLITE_OK)
        try await run(parts[1].id, successful)
        require(try await store.get(parts[1].id).status == .error)
        require(sqlite3_exec(db, "DROP TRIGGER reject_transcript", nil, nil, nil) == SQLITE_OK)
        require(await model.delete(source.id))
        await model.restoreDeleted(source.id)
        require(try await store.get(source.id).summary?.overview == "Private summary")
        await model.shutdown()
        channel.continuation.finish()
        let events = try await receiver.value
        require(events.map(\.meetingID) == [source.id, source.id] + parts.map(\.id))
        require(Set(events.map(\.runID)).count == 4)
        print("PASS: transcript commit timing, split IDs, retries, cancellation, failed saves, recovery and a slow failing receiver")
    }
}
