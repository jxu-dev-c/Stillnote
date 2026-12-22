import Foundation
import Testing
@testable import StillnoteCore

/// Both sides of the socket must see the same live documents and the same page boundaries.
@Suite struct CommandCoverageTests {
    @Test func countsMeetingsAfterMatchingAndBeforePaging() async throws {
        let paths = try temporaryPaths()
        defer { try? FileManager.default.removeItem(at: paths.dataDirectory.deletingLastPathComponent()) }
        let writer = try Store(paths: paths)
        let reader = try Store(paths: paths, readOnly: true)
        try await writer.saveTag(MeetingTag(id: "work", name: "Work", color: .blue, position: 0))
        for i in 0..<51 {
            var meeting = Meeting(id: "m\(i)", title: "Call \(i)", audioName: "a.wav", language: "en",
                                  speakerCount: nil, duration: 60)
            meeting.createdAt = "2026-09-12T12:00:00Z"
            meeting.speakers = ["s": "Ada", "t": "Sam"]
            meeting.tagIDs = i < 50 ? ["work"] : []
            meeting.segments = (0..<10).map {
                Segment(id: "s\($0)", start: 3, end: 4, speaker: i < 21 ? "s" : "t", text: "hit hit \($0)")
            }
            try await writer.insert(meeting)
        }
        func read(_ argv: [String]) async throws -> CLIResponse {
            let request = try CommandCatalog.parse(argv).request
            let live = try #require(try await CommandRunner.read(request, store: writer))
            let offline = try await CommandRunner.read(request, store: reader)
            #expect(live == offline)
            return live
        }
        for (flags, total, returned) in [
            ([], 51, 50), (["--limit", "3"], 51, 3), (["--tag", "Work", "--since", "2026-09"], 50, 50),
            (["--until", "2026-08"], 0, 0), (["--all"], 51, 51)
        ] {
            let response = try await read(["list"] + flags)
            let page = try #require(try response.payload?.decoded(ListPayload.self))
            #expect(page.total == total && page.returned == returned && page.hasMore == (returned < total))
            #expect(page.count == returned && page.meetings.count == returned)
            #expect(response.message.contains("Showing \(returned) of \(total)"))
        }
        for (flags, total, returned) in [
            ([], 21, 20), (["--limit", "21"], 21, 21), (["--limit", "1"], 21, 1),
            (["--since", "2026-10"], 0, 0), (["--all"], 21, 21)
        ] {
            let response = try await read(["search", "hit", "--speaker", "ada"] + flags)
            let page = try #require(try response.payload?.decoded(SearchPayload.self))
            #expect(page.total == total && page.returned == returned && page.hasMore == (returned < total))
            #expect(page.count == returned && page.results.count == returned)
            #expect(page.results.allSatisfy { $0.matches == 20 && $0.hits.count == 10 })
            #expect(response.message.contains("Showing \(returned) of \(total)"))
            if returned > 0 {
                #expect(response.message.contains("hit hit 7"))
                #expect(!response.message.contains("hit hit 8"))
                #expect(response.message.contains("2 more in this meeting"))
            }
        }
        for command in [["list"], ["search", "hit"]] {
            await #expect(throws: CLIError.self) { try await read(command + ["--all", "--limit", "2"]) }
        }
    }

    @Test func disabledInterfaceBlocksLiveAndOfflineReadsEvenOnExistingHandles() async throws {
        let paths = try temporaryPaths()
        defer { try? FileManager.default.removeItem(at: paths.dataDirectory.deletingLastPathComponent()) }
        let store = try Store(paths: paths)
        let reader = try Store(paths: paths, readOnly: true)
        for enabled in [true, false, true] {
            try await store.saveSettings(AppSettings(cli: CLISettings(enabled: enabled)))
            for source in [store, reader] {
                for command in [["list"], ["status"], ["speaker", "list"]] {
                    do {
                        _ = try await CommandRunner.read(CLIRequest(command: command), store: source)
                        #expect(enabled)
                    } catch let error as CLIError {
                        #expect(!enabled && error.code == .unavailable)
                    }
                }
            }
        }
    }
}
