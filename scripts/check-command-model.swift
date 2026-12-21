// Exercise the running app's command path with the synthetic library from check-library-model.
import Foundation
import StillnoteCore

extension ModelCheck {
    @MainActor static func send(_ argv: [String], to model: AppModel) async throws -> CLIResponse {
        let path = model.paths.commandSocketURL.path
        let request = try CommandCatalog.parse(argv).request
        return try await Task.detached {
            try CommandClient.send(request, to: path, timeout: 10)
        }.value
    }

    @MainActor static func checkSavedEdits(_ model: AppModel) async throws {
        let tag = try await model.addTag(name: "Planning")
        await model.edit("b") {
            $0.automaticTitle = true
            $0.tagIDs = [tag.id]
            $0.summary = MeetingSummary(overview: "Plan", keyPoints: [], decisions: [], actionItems: [],
                                        provider: "local", model: "test", generatedAt: $0.createdAt,
                                        contextFingerprint: Summarizer.contextFingerprint($0))
        }
        require(try await send(["meeting", "rename", "b", "--title", " "], to: model).code == .usage)
        let result = try await send(["meeting", "rename", "Meeting b", "--title", " Renamed "], to: model)
        let detail = try result.payload?.decoded(MeetingPayload.self)
        require(detail?.tags == ["Planning"] && detail?.summary?.stale == false && detail?.automaticTitle == false)
        require(try await model.store.get("b").title == "Renamed")
        require(model.libraryItem("b")?.title == "Renamed" && model.selectedMeeting?.id == "a")

        let added = try await send(["link", "add", "b", "example.test", "--title", "Agenda"], to: model)
        require(try added.payload?.decoded(MeetingPayload.self).summary?.stale == true)
        require(try await send(["link", "add", "b", "example.test", "--title", "Duplicate"], to: model).code == .usage)
        let beforeLookup = try await model.store.get("b")
        let saved = try await model.saveLink(beforeLookup, address: "example.test/page", title: "") { _ in
            await model.edit("b") {
                $0.notes = "Saved while looking up the page"
                $0.contextLinks.append(ContextLink(url: "https://example.test/other"))
            }
            return "" // A failed lookup must not prevent the save.
        }
        require(saved.notes == "Saved while looking up the page" && saved.contextLinks.count == 3)
        let removed = try await send(["link", "remove", "b", "example.test"], to: model)
        require(try removed.payload?.decoded(MeetingPayload.self).contextLinks.count == 2)
        require(try await send(["link", "remove", "b", "example.test"], to: model).code == .notFound)
        require(model.selectedMeeting?.id == "a")
    }
}

extension ModelCheck {
    @MainActor static func checkCommandJobs(_ model: AppModel) async throws {
        struct Cancellation: Decodable { let id: String; let accepted: Bool }
        func cancel(_ id: String, accepted: Bool) async throws {
            let result = try await send(["transcribe", "cancel", id], to: model)
            let answer = try result.payload?.decoded(Cancellation.self)
            require(answer?.id == id && answer?.accepted == accepted)
        }
        func drained() async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while model.isTranscribing, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            require(!model.isTranscribing)
        }

        model.splittingMeetings.insert("b")
        for read in [["status"], ["record", "status"], ["list"], ["show", "a"]] {
            require(try await send(read, to: model).isSuccess)
        }
        require(try await !send(["notes", "set", "b", "--text", "blocked"], to: model).isSuccess)
        model.splittingMeetings.remove("b")
        async let first = send(["link", "add", "b", "example.test/first", "--title", "One"], to: model)
        async let second = send(["link", "add", "b", "example.test/second", "--title", "Two"], to: model)
        let replies = try await [first, second]
        require(replies.allSatisfy(\.isSuccess))
        let links = try await model.store.get("b").contextLinks
        require(links.contains { $0.title == "One" } && links.contains { $0.title == "Two" })

        let prior = try await model.store.get("a")
        await model.edit("a") { $0.status = .summarizing }
        try await cancel("a", accepted: false)
        require(try await model.store.get("a").status == .summarizing)
        await model.edit("a") { $0.status = .transcribed }
        await model.edit("b") {
            $0.status = .complete
            $0.summary = MeetingSummary(overview: "Existing", keyPoints: [], decisions: [], actionItems: [],
                                        provider: "local", model: "synthetic", generatedAt: Meeting.now())
        }
        await model.edit("b") { $0.summary?.actionItems = [ActionItem(text: "Review"), ActionItem(text: "Review")] }
        let list = try await send(["actions", "list", "--meeting", "b"], to: model)
        guard let item = try list.payload?.decoded(ActionsPayload.self).items.last else { preconditionFailure() }
        let check = ["actions", "set-status", "b", item.reference, "done"]
        require(try await send(check, to: model).isSuccess)
        require(model.selectedMeeting?.summary?.actionItems.map(\.completed) == [nil, true])
        let updated = try await send(["show", "b"], to: model)
        require(try updated.payload?.decoded(MeetingPayload.self).summary?.value.actionItems.last?.completed == true)
        let actions = try await send(["actions", "list", "--meeting", "b"], to: model)
        require(try actions.payload?.decoded(ActionsPayload.self).items.map(\.completed) == [false, true])
        await model.edit("b") { $0.summary?.overview = "A replacement" }
        require(try await send(check, to: model).code == .notFound)
        let before = try await model.store.get("b")
        let running: AppModel.TranscriptionOperation = { progress in
            progress(15, "Synthetic active run")
            try await Task.sleep(for: .seconds(30))
            throw CancellationError()
        }
        await model.enqueueTranscription("a", speakerCount: nil, thenSummarize: true, thenName: "", operation: running)
        let deadline = ContinuousClock.now + .seconds(5)
        while try await model.store.get("a").stage != "Synthetic active run", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        require(try await model.store.get("a").stage == "Synthetic active run")
        await model.enqueueTranscription("b", speakerCount: nil, thenSummarize: true, thenName: "") { _ in
            preconditionFailure("A cancelled queued transcription reached the worker")
        }
        try await cancel("b", accepted: true)
        require(try await model.store.get("a").stage == "Synthetic active run")
        try await cancel("a", accepted: true)
        try await drained()
        let a = try await model.store.get("a")
        let b = try await model.store.get("b")
        require(a.status == .transcribed && a.stage == "Transcription stopped" && a.segments == prior.segments)
        require(b.status == .complete && b.notes == before.notes && b.summary == before.summary && b.segments == before.segments)
        require(model.namingMeetings.isEmpty)
        try await cancel("b", accepted: false)
        await model.edit("b") { $0.segments = []; $0.summary = nil; $0.status = .ready }
        await model.enqueueTranscription("b", speakerCount: nil, thenSummarize: false, thenName: nil, operation: running)
        try await cancel("b", accepted: true)
        try await drained()
        require(try await model.store.get("b").status == .ready)
        await model.enqueueTranscription("b", speakerCount: nil, thenSummarize: false, thenName: nil) { _ in
            try MossParser.parse("[0][S01]New result[1]", duration: 1, language: "en")
        }
        try await drained()
        require(try await model.store.get("b").status == .transcribed)
        try await cancel("b", accepted: false)
    }
}

extension ModelCheck {
    @MainActor static func checkImportAndRecovery(_ model: AppModel) async throws {
        struct Receipt: Decodable { let id: String; let transcribing: Bool }
        struct Recovery: Decodable { let id: String; let location: String; let retention_days: Int }
        let original = model.paths.audioURL("deleted")
        let source = model.paths.dataDirectory.appendingPathComponent("Test import.wav")
        try FileManager.default.copyItem(at: original, to: source)
        let imported = try await send(["import", source.path, "--language", "en", "--speakers", "2"], to: model)
        guard let receipt = try imported.payload?.decoded(Receipt.self) else { preconditionFailure(imported.message) }
        let id = receipt.id
        require(!receipt.transcribing)
        let saved = try await model.store.get(id)
        require(saved.source == .import && !saved.hasVideo && saved.title == "Test import" && saved.automaticTitle)
        require(saved.speakerCount == 2 && saved.language == "en" && saved.status == .ready)
        let delete = ["meeting", "delete", id]
        require(try await send(delete, to: model).code == .usage)
        require(try await send(["meeting", "delete", "missing", "--yes"], to: model).code == .notFound)
        model.splittingMeetings.insert(id)
        require(try await send(delete + ["--yes"], to: model).code == .busy)
        model.splittingMeetings.remove(id)
        model.autoTaggingMeetings.insert(id)
        require(try await send(delete + ["--yes"], to: model).code == .busy)
        model.autoTaggingMeetings.remove(id)
        await model.edit(id) { $0.status = .transcribing }
        require(try await send(delete + ["--yes"], to: model).code == .busy)
        await model.edit(id) { $0.status = .ready }
        for selected in [false, true] {
            await model.loadDetail(selected ? id : "a")
            let archived = try await send(delete + ["--yes"], to: model)
            let result = try archived.payload?.decoded(Recovery.self)
            require(result?.id == id && result?.location == "Recently Deleted" && result?.retention_days == 5)
            require(model.libraryItem(id) == nil && model.selectedMeeting?.id == (selected ? nil : "a"))
            require(model.recentlyDeleted.contains { $0.id == id })
            require(try await send(["show", id], to: model).code == .notFound)
            require(try await send(["search", "Test import"], to: model).payload?.decoded(SearchPayload.self).total == 0)
            require(try await send(["list"], to: model).payload?.decoded(ListPayload.self).meetings.contains { $0.id == id } == false)
            require(await model.edit(id) { $0.title = "Late" } == nil)
            await model.restoreDeleted(id)
            require(try await model.store.get(id).title == "Test import")
            require(try Data(contentsOf: model.paths.audioURL(id)) == Data(contentsOf: source))
        }
    }
}
