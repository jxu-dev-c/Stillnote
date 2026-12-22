import Foundation
import Testing
@testable import StillnoteCore

@Suite struct MeetingReadTests {
    private func sample(_ id: String = "m") -> Meeting {
        var m = Meeting(id: id, title: "Call", audioName: "a.wav", language: "en", speakerCount: 3,
                        duration: 50, automaticTitle: true, source: .import)
        m.createdAt = "2026-09-08T12:00:00Z"
        m.speakers = ["s1": "Ada", "s2": "Jo"]
        for i in 0..<5 {
            let start = Double(i) * 10
            m.segments.append(Segment(id: "z\(i)", start: start, end: start + 10,
                    speaker: i == 2 ? "s2" : "s1", text: "Passage \(i)"))
        }
        m.summary = MeetingSummary(
            overview: "Plan", keyPoints: [], decisions: [],
            actionItems: [ActionItem(text: "Book", owner: "Ada", due: "next Tuesday"),
                          ActionItem(text: "Book", owner: "Ada", due: "next Tuesday", completed: true),
                          ActionItem(text: "Draft", completed: false)],
            provider: "local", model: "test", generatedAt: m.createdAt,
            contextFingerprint: Summarizer.contextFingerprint(m)
        )
        return m
    }

    private func read(_ argv: [String], _ store: Store) async throws -> CLIResponse {
        let request = try CommandCatalog.parse(argv).request
        let live = try #require(try await CommandRunner.read(request, store: store))
        let offline = try await CommandRunner.read(request, store: Store(paths: store.paths, readOnly: true))
        #expect(live == offline)
        return live
    }

    @Test func metadataAndSummaryContextAreSeparateFromTheStoredShape() async throws {
        let paths = try temporaryPaths()
        defer { try? FileManager.default.removeItem(at: paths.dataDirectory.deletingLastPathComponent()) }
        let store = try Store(paths: paths)
        var m = sample()
        m.status = .transcribing
        m.progress = 34.5
        try await store.insert(m)
        let row = try #require(try await read(["list"], store).payload?.decoded(ListPayload.self).meetings.first)
        #expect(row.source == .import && row.recordedAt == nil && row.automaticTitle)
        #expect(row.progress == 34.5 && row.updatedAt == m.updatedAt && row.speakerCount == 3)
        #expect(row.speakers.count == 2)
        for step in 0...4 {
            let current = try await store.update("m") { value in
                switch step {
                case 1: value.notes = "Changed"
                case 2: value.notes = ""; value.contextLinks = [ContextLink(url: "https://example.test")]
                case 3: value.summary?.contextFingerprint = nil
                case 4: TranscriptEdit.finish(&value)
                default: break
                }
            }
            let stale = step == 1 || step == 2
            let responses = [
                try await read(["show", "m"], store), try await read(["summary", "show", "m"], store),
                try CommandRunner.meetingResponse("Saved", current)
            ]
            for response in responses {
                let detail = try #require(try response.payload?.decoded(MeetingPayload.self))
                #expect(detail.summary?.stale == (step == 4 ? nil : stale))
                #expect(response.message.contains(CommandRunner.staleWarning) == stale)
                #expect(detail.automaticTitle && detail.source == .import && detail.speakerCount == 3)
                if step != 4 { #expect(detail.summary?.value.actionItems[1].completed == true) }
            }
            #expect(try !CLIJSON(current).text.contains("\"stale\""))
        }
    }

    @Test func elapsedWindowsIntersectSpeakersAndKeepWholeSegments() async throws {
        let paths = try temporaryPaths()
        defer { try? FileManager.default.removeItem(at: paths.dataDirectory.deletingLastPathComponent()) }
        let store = try Store(paths: paths)
        try await store.insert(sample())
        for (options, ids) in [
            (["--to", "10"], ["z0"]), (["--from", "00:40"], ["z4"]),
            (["--from", "15.4", "--to", "00:00:32"], ["z1", "z2", "z3"]),
            (["--from", "10", "--to", "30", "--speaker", "ada"], ["z1"]), (["--from", "50"], [])
        ] {
            let response = try await read(["show", "m", "--segments"] + options, store)
            let detail = try #require(try response.payload?.decoded(MeetingPayload.self))
            #expect(detail.segmentCount == 5 && detail.segments?.map(\.id) == ids)
            for i in 0..<5 { #expect(response.message.contains("Passage \(i)") == ids.contains("z\(i)")) }
        }
        #expect(try MediaWindow.seconds("01:23:45.5") == 5025.5)
        #expect(try MediaWindow.seconds("85:03") == 5103)
        for bad in ["", "-1", "nan", "inf", "1e400", "1:-2", "12:3", "1:60", "2:60:00", "1::02", "1.2:30", "1:2:3:4"] {
            #expect(throws: CLIError.self) { try MediaWindow.seconds(bad) }
        }
        for args in [["--to", "10"], ["--segments", "--to", "0"],
                     ["--segments", "--from", "6", "--to", "5"], ["--segments", "--from", "5", "--to", "5"]] {
            await #expect(throws: CLIError.self) { try await read(["show", "m"] + args, store) }
        }
    }

    @Test func checkboxReferencesAreScopedAndSurviveOnlyCompletionEdits() async throws {
        let paths = try temporaryPaths()
        defer { try? FileManager.default.removeItem(at: paths.dataDirectory.deletingLastPathComponent()) }
        let store = try Store(paths: paths)
        let original = sample()
        try await store.insert(original)
        let actions = try #require(try await read(["actions", "list"], store).payload?.decoded(ActionsPayload.self))
        let reference = actions.items[0].reference
        let stillOpen = try await store.update("m", skipUnchanged: true) { try $0.setActionStatus(reference, completed: false) }
        #expect(stillOpen == original)
        let done = try await store.update("m", skipUnchanged: true) { try $0.setActionStatus(reference, completed: true) }
        #expect(done.summary?.actionItems.map(\.completed) == [true, true, false])
        #expect(done.summary?.contextFingerprint == original.summary?.contextFingerprint)
        let again = try await store.update("m", skipUnchanged: true) { try $0.setActionStatus(reference, completed: true) }
        #expect(again == done)
        let opened = try await store.update("m") { try $0.setActionStatus(actions.items[1].reference, completed: false) }
        #expect(opened.summary?.actionItems.map(\.completed) == [true, false, false])
        var other = sample("another")
        #expect(throws: CLIError.self) { try other.setActionStatus(reference, completed: true) }
        for change in 0...3 {
            var replacement = original
            switch change {
            case 0: replacement.status = .summarizing
            case 1: replacement.summary?.actionItems.swapAt(0, 2)
            case 2: replacement.summary?.generatedAt = "2026-10-01T08:00:00Z"
            default: replacement.summary = nil
            }
            let current = try await store.update("m") { $0 = replacement }
            await #expect(throws: CLIError.self) {
                try await store.update("m") { try $0.setActionStatus(reference, completed: true) }
            }
            #expect(try await store.get("m") == current)
        }
    }

    @Test func actionsLimitItemsAfterMeetingAndOwnerFilters() async throws {
        let paths = try temporaryPaths()
        defer { try? FileManager.default.removeItem(at: paths.dataDirectory.deletingLastPathComponent()) }
        let store = try Store(paths: paths)
        for i in 10...61 {
            var meeting = sample("m\(i)")
            if i == 61 { meeting.summary = nil }
            try await store.insert(meeting)
        }
        let all = try await read(["actions", "list", "--since", "2026-09"], store)
        let page = try #require(try all.payload?.decoded(ActionsPayload.self))
        #expect(page.count == 50 && page.returned == 50 && page.total == 153 && page.hasMore)
        #expect(page.withoutSummary == 1 && page.items[0].meetingID == "m60")
        #expect(page.items.prefix(3).map(\.completed) == [false, true, false])
        #expect(page.items[0].reference != page.items[1].reference && page.items[2].owner == nil)
        #expect(page.items[0].due == "next Tuesday" && all.message.contains("[x] Book"))
        let filtered = try await read(["actions", "list", "--owner", "DA", "--all"], store)
        #expect(try filtered.payload?.decoded(ActionsPayload.self).count == 102)
        let one = try await read(["actions", "list", "--meeting", "m10", "--limit", "1"], store)
        #expect(try one.payload?.decoded(ActionsPayload.self).total == 3)
        let empty = try await read(["actions", "list", "--until", "2026-08"], store)
        #expect(try empty.payload?.decoded(ActionsPayload.self).items.isEmpty == true)
    }
}
