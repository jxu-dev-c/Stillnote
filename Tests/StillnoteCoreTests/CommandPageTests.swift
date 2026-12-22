import Foundation
import Testing
@testable import StillnoteCore

@Suite struct CommandPageTests {
    private func row(_ id: String) -> Meeting {
        var m = Meeting(id: id, title: "Budget", audioName: "a.wav", language: "en", speakerCount: nil, duration: 60)
        m.createdAt = "2021-06-11T15:12:00Z"
        m.updatedAt = "2026-09-01T13:00:00.123456Z"
        m.speakers = ["p1": "Sam", "p2": "Ada"]
        m.notes = "Private budget"
        m.tagIDs = ["t"]
        m.segments = [
            Segment(id: "a1", start: 0, end: 4, speaker: "p1", text: "Budget budget"),
            Segment(id: "a2", start: 0, end: 3, speaker: "p2", text: "Budget"),
            Segment(id: "a3", start: 9, end: 14, speaker: "p1", text: "Budget")
        ]
        return m
    }

    private func read(_ argv: [String], _ store: Store) async throws -> CLIResponse {
        let invocation = try CommandCatalog.parse(argv)
        let request = invocation.request
        let live = try #require(try await CommandRunner.read(request, store: store))
        let offline = try await CommandRunner.read(request, store: Store(paths: store.paths, readOnly: true))
        #expect(live == offline)
        if let projection = invocation.projection {
            #expect(request.value("fields") == nil)
            return try projection.apply(to: live)
        }
        return live
    }

    @Test(arguments: [false, true])
    func stableMeetingBoundarySurvivesInsertAndDelete(search: Bool) async throws {
        let paths = try temporaryPaths()
        defer { try? FileManager.default.removeItem(at: paths.dataDirectory.deletingLastPathComponent()) }
        let store = try Store(paths: paths)
        for i in 1...7 { try await store.insert(row("m\(i)")) }
        let command = search ? ["search", "budget", "--speaker", "sam"] : ["list"]
        var cursor: String?
        var ids: [String] = []
        for page in 0..<4 {
            let args = command + ["--limit", "2"] + (cursor.map { ["--cursor", $0] } ?? [])
            let response = try await read(args, store)
            let expectedCount = page == 3 ? 1 : 2
            if search {
                let payload = try #require(try response.payload?.decoded(SearchPayload.self))
                #expect(payload.total == 7 && payload.count == expectedCount && payload.hasMore == (page < 3))
                #expect(payload.results.allSatisfy { $0.matches == 3 && $0.hits.map(\.segmentID) == ["a1", "a3"] })
                #expect(response.message.contains("[00:00:00] [a1]"))
                ids += payload.results.map(\.id)
                cursor = payload.nextCursor
            } else {
                let payload = try #require(try response.payload?.decoded(ListPayload.self))
                #expect(payload.total == 7 && payload.returned == expectedCount && payload.hasMore == (page < 3))
                ids += payload.meetings.map(\.id)
                cursor = payload.nextCursor
            }
            #expect((cursor != nil) == (page < 3))
            if page == 0 {
                try await store.delete("m6")
                try await store.insert(row("m8"))
                let token = try #require(cursor)
                await #expect(throws: CLIError.self) { try await read(command + ["--cursor", token, "--all"], store) }
            }
        }
        #expect(ids == ["m7", "m6", "m5", "m4", "m3", "m2", "m1"])
        for bad in ["", "wrong", "e30="] {
            await #expect(throws: CLIError.self) { try await read(command + ["--cursor", bad], store) }
        }
    }

    @Test func updatedSinceIsAnInstantAndSegmentIDsOnlyIdentifySpeech() async throws {
        let paths = try temporaryPaths()
        defer { try? FileManager.default.removeItem(at: paths.dataDirectory.deletingLastPathComponent()) }
        let store = try Store(paths: paths)
        try await store.saveTag(MeetingTag(id: "t", name: "Work", color: .blue, position: 0))
        var valid = row("m")
        valid.summary = MeetingSummary(overview: "Budget", keyPoints: [], decisions: [], actionItems: [],
                                       provider: "local", model: "test", generatedAt: valid.createdAt)
        try await store.insert(valid)
        var invalid = row("old")
        invalid.updatedAt = "unknown"
        try await store.insert(invalid)
        let flags = ["--since", "2021-06", "--until", "2021-06", "--updated-since", "2026-09-01T09:00:00.123456-04:00"]
        let list = try await read(["list", "--tag", "Work", "--speaker", "Ada"] + flags, store)
        #expect(try list.payload?.decoded(ListPayload.self).meetings.map(\.id) == ["m"])
        let search = try await read(["search", "budget", "--in", "transcript,notes,summary,title"] + flags, store)
        let result = try #require(try search.payload?.decoded(SearchPayload.self).results.first)
        #expect(result.updatedAt == valid.updatedAt && result.matches == 7)
        #expect(result.hits.compactMap(\.segmentID) == valid.segments.map(\.id))
        #expect(result.hits.allSatisfy { ($0.field == .transcript) == ($0.segmentID != nil) })
        let next = try await read(["list", "--updated-since", "2026-09-01T13:00:00.123457Z"], store)
        #expect(try next.payload?.decoded(ListPayload.self).total == 0)
        for invalid in ["now", "2026-09-01", "2026-09-01T12:00:00", "2026-02-31T12:00:00Z", "2026-09-01T12:00:00Zmore"] {
            await #expect(throws: CLIError.self) { try await read(["list", "--updated-since", invalid], store) }
        }
        let oldHit = try CLIJSON(text: #"{"field":"transcript","snippet":"hello","start":0}"#).decoded(SearchHit.self)
        #expect(oldHit.segmentID == nil)
    }

    @Test func transcriptBudgetCountsWholeCharactersAndResumesAfterFilters() async throws {
        let paths = try temporaryPaths()
        defer { try? FileManager.default.removeItem(at: paths.dataDirectory.deletingLastPathComponent()) }
        let store = try Store(paths: paths)
        var m = row("m")
        m.segments[0].text = "👩‍💻e\u{301}"
        m.segments[2].text = "AB"
        try await store.insert(m)
        let args = ["show", "m", "--segments", "--speaker", "sam", "--from", "2", "--max-chars"]
        let first = try await read(args + ["2"], store)
        let part = try #require(try first.payload?.decoded(MeetingPayload.self))
        #expect(part.truncated == true && part.nextOffset == 1 && part.segmentCount == 3)
        #expect(first.message.contains("--offset 1") && !first.message.contains("AB"))
        let second = try await read(args + ["2", "--offset", "1"], store)
        let last = try #require(try second.payload?.decoded(MeetingPayload.self))
        #expect(last.truncated == false && last.nextOffset == nil)
        #expect((part.segments ?? []) + (last.segments ?? []) == [m.segments[0], m.segments[2]].map { TranscriptLine($0, in: m) })
        let exact = try await read(args + ["4"], store)
        #expect(try exact.payload?.decoded(MeetingPayload.self).truncated == false)
        let empty = try await read(["show", "m", "--segments", "--from", "50", "--max-chars", "1"], store)
        #expect(try empty.payload?.decoded(MeetingPayload.self).segments == [])
        for invalid in [["--max-chars", "3"], ["--segments", "--max-chars", "0"],
                        ["--segments", "--offset", "1"], ["--segments", "--max-chars", "5", "--offset", "-1"],
                        ["--segments", "--max-chars", "1", "--offset", "4"]] {
            await #expect(throws: CLIError.self) { try await read(["show", "m"] + invalid, store) }
        }
        do {
            _ = try await read(args + ["1"], store)
            Issue.record("An oversized first segment must not yield a nonadvancing page.")
        } catch let error as CLIError { #expect(error.code == .usage && error.message.contains("--max-chars 2")) }
    }

    @Test func projectionPreservesNestingAndOmitsContentEverywhere() async throws {
        let paths = try temporaryPaths()
        defer { try? FileManager.default.removeItem(at: paths.dataDirectory.deletingLastPathComponent()) }
        let store = try Store(paths: paths)
        for argv in [["list", "--json", "--fields", "nope"], ["show", "m", "--json", "--fields", "summary.missing"],
                     ["list", "--fields", "id"], ["search", "b", "--json", "--fields", "id"],
                     ["list", "--json", "--fields", "id,"], ["notes", "set", "m", "--json", "--fields", "id"]] {
            #expect(throws: CLIError.self) { try CommandCatalog.parse(argv) }
        }
        try await store.insert(row("m"))
        try await store.insert(row("n"))
        let detail = try await read(["show", "m", "--segments", "--json", "--fields", "summary.overview,speakers.name,segments.id"], store)
        let text = try #require(detail.payload?.text)
        #expect(!(text + detail.message).contains("Budget") && !(text + detail.message).contains("Private"))
        #expect(!text.contains("summary") && !text.contains("profile") && text.contains("Ada"))
        let list = try await read(["list", "--limit", "1", "--json", "--fields", "id,title"], store)
        let page = try #require(try list.payload?.decoded(ProjectedList.self))
        #expect(page.total == 2 && page.has_more && !page.next_cursor.isEmpty)
        #expect(page.meetings == [["id": "n", "title": "Budget"]])
    }

    private struct ProjectedList: Decodable {
        let total: Int
        let has_more: Bool
        let next_cursor: String
        let meetings: [[String: String]]
    }
}
