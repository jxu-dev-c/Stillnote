import Foundation
import Testing
@testable import StillnoteCore

@Suite struct MeetingStatisticsTests {
    private func meeting(_ id: String, seconds: Double = 60, created: String = "2026-03-08T15:00:00Z") -> Meeting {
        var m = Meeting(id: id, title: "Test", audioName: "a.wav", language: "en", speakerCount: nil,
                        duration: seconds, recordedAt: "2025-01-01T00:00:00Z", source: .recording)
        m.createdAt = created
        return m
    }

    private func read(_ argv: [String], _ store: Store) async throws -> CLIResponse {
        let request = try CommandCatalog.parse(argv).request
        let response = try #require(try await CommandRunner.read(request, store: store))
        let offline = try await CommandRunner.read(request, store: Store(paths: store.paths, readOnly: true))
        #expect(response == offline)
        return response
    }

    @Test func contributorFixtureAndDST() throws {
        let first = meeting("one", seconds: 450, created: "2026-03-08T09:59:00Z")
        let next = meeting("two", seconds: 900, created: "2026-03-08T10:00:00Z")
        let last = meeting("three", seconds: 0, created: "2026-03-09T07:00:00Z")
        let zone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let rows = [first, next, first, last]
        let day = try StatsPayload(rows, by: "day", timeZone: zone)
        #expect(day.count == 3 && day.seconds / 60 == 22.5 && day.unknownDuration == 1)
        #expect(day.buckets.map(\.start) == ["2026-03-08", "2026-03-09"])
        #expect(day.buckets.map(\.count) == [2, 1])
        let week = try StatsPayload(rows, by: "week", timeZone: zone)
        #expect(week.buckets.map(\.start) == ["2026-03-02", "2026-03-09"])
        #expect(try StatsPayload(rows, by: "month", timeZone: zone).buckets.map(\.start) == ["2026-03"])
    }

    @Test func aggregateIncludesUnsummarizedLiveRecordingsAndImportsBeyondListLimit() async throws {
        let paths = try temporaryPaths()
        defer { try? FileManager.default.removeItem(at: paths.dataDirectory.deletingLastPathComponent()) }
        let store = try Store(paths: paths)
        for i in 0..<55 {
            var m = meeting("m\(i)")
            if i == 0 { m.source = .import; m.status = .error; m.speakers = ["p": "Sam"] }
            try await store.insert(m)
        }
        try await store.moveToRecentlyDeleted("m54")
        for unit in ["day", "week", "month"] {
            let result = try await read(["stats", "--since", "2026-03", "--until", "2026-03", "--by", unit], store)
            let stats = try #require(try result.payload?.decoded(StatsPayload.self))
            #expect(stats.count == 54 && stats.seconds == 3240)
            #expect(stats.buckets.reduce(0) { $0 + $1.seconds } == stats.seconds)
            #expect(stats.buckets.reduce(0) { $0 + $1.count } == stats.count)
        }
        let sam = try await read(["stats", "--speaker", "sam"], store)
        #expect(try sam.payload?.decoded(StatsPayload.self).seconds == 60)
        let empty = try await read(["stats", "--until", "2025-02"], store)
        #expect(try empty.payload?.decoded(StatsPayload.self).count == 0)
        await #expect(throws: CLIError.self) { try await read(["stats", "--by", "year"], store) }
    }

    @Test func speakerIdentityIsLocalUntilLinkedAndTimeIsUnionedPerMeeting() async throws {
        let paths = try temporaryPaths()
        defer { try? FileManager.default.removeItem(at: paths.dataDirectory.deletingLastPathComponent()) }
        let store = try Store(paths: paths)
        for id in ["a", "b"] {
            var m = meeting(id)
            m.speakers = ["s1": "Sam", "s2": "Sam", "s3": "Other"]
            m.speakerProfiles = ["s1": "p", "s3": "p"]
            if id == "a" { m.autoSpeakerProfiles["s1"] = 0.85 }
            m.segments = [
                Segment(id: "2", start: 4, end: 10, speaker: "s3", text: "Yes"),
                Segment(id: "1", start: 0, end: 7, speaker: "s1", text: "Hi"),
                Segment(id: "3", start: 0, end: 5, speaker: "s2", text: "Hey"),
                Segment(id: "4", start: 20, end: 10, speaker: "s2", text: "Invalid"),
                Segment(id: "5", start: 15, end: 30, speaker: "s2", text: "  "),
                Segment(id: "6", start: -2, end: 20, speaker: "s2", text: "Invalid")
            ]
            try await store.insert(m)
        }
        try await store.insert(meeting("empty"))
        try await store.insert(meeting("early", created: "2026-02-11T12:00:00Z"))
        let result = try await read(["speaker", "talk-time", "--since", "2026-03"], store)
        let total = try #require(try result.payload?.decoded(TalkTimePayload.self))
        #expect(total.meetings == 3 && total.withoutTranscript == ["empty"])
        #expect(total.seconds == 30 && total.speakers.map(\.seconds) == [20, 5, 5])
        #expect(total.speakers.first?.profileID == "p" && total.speakers.first?.share == 2.0 / 3.0)
        #expect(total.speakers.compactMap(\.meetingID) == ["a", "b"])
        try await store.update("a") { $0.speakerProfiles.removeAll() }
        let one = try await read(["speaker", "talk-time", "a"], store)
        #expect(try one.payload?.decoded(TalkTimePayload.self).speakers.count == 3)
        let empty = try await read(["speaker", "talk-time", "empty"], store)
        #expect(try empty.payload?.decoded(TalkTimePayload.self).speakers == [])
        await #expect(throws: CLIError.self) { try await read(["speaker", "talk-time", "b", "--since", "2026-03"], store) }
    }
}
