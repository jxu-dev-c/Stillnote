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
