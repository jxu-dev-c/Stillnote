import Foundation
import Testing
@testable import StillnoteCore

@Suite struct TranscriptionWaitTests {
    @Test func flagsStayOnTheClientAndCancelIsASeparateCommand() throws {
        for args in [["record", "stop"], ["transcribe", "meeting"]] {
            let normal = try CommandCatalog.parse(args)
            let waiting = try CommandCatalog.parse(args + ["--wait"])
            #expect(waiting.waitForTranscription && !normal.waitForTranscription)
            #expect(normal.request == waiting.request)
        }
        #expect(throws: CLIError.self) { try CommandCatalog.parse(["record", "stop", "--no-transcribe", "--wait"]) }
        let voice = try CommandCatalog.parse(["speaker", "learn", "--wait"])
        #expect(!voice.waitForTranscription && voice.request.has("wait"))
        #expect(try CommandCatalog.parse(["transcribe", "cancel", "one"]).spec.path == ["transcribe", "cancel"])
        let literal = try CommandCatalog.parse(["transcribe", "--", "cancel"])
        #expect(literal.request.command == ["transcribe"] && literal.request.positionals == ["cancel"])
    }

    private func reply(_ status: String, _ stage: String = "Processing") throws -> CLIResponse {
        struct Snapshot: Encodable {
            let status: String
            let stage: String
            let id = "a"
            let segment_count = 2
        }
        return try CLIResponse.success("Meeting", Snapshot(status: status, stage: stage))
    }

    @Test func pollsOnlyTheReturnedIDAndHandlesOlderAppSnapshots() async throws {
        let queued = try reply("transcribing")
        let complete = try reply("transcribed")
        for initial in [queued, try CLIResponse.success("Saved", RecordPayload(session: nil, meetingID: "a", transcribing: true))] {
            var polls = 0
            let result = await TranscriptionWait.finish(initial, until: .now + .seconds(3), interval: .zero) { request, time in
                #expect(request.command == ["show"] && request.positionals == ["a"])
                #expect(time > 0 && time <= 3)
                polls += 1
                return polls == 1 ? queued : complete
            }
            #expect(result == complete && polls == 2)
        }
    }

    @Test func failureDeletionCancellationSkipAndDeadline() async throws {
        let queued = try reply("transcribing")
        for status in ["complete", "transcribed", "ready", "error"] {
            let stopped = try reply(status, status == "error" ? "Failed" : "Transcription stopped")
            let result = await TranscriptionWait.finish(queued, until: .now + .seconds(2)) { _, _ in stopped }
            #expect(result.code == .failed && result.payload == nil)
            #expect(result.message.contains(status == "error" ? "failed" : "cancelled"))
        }
        let missing = CLIError.notFound("Deleted").response
        #expect(await TranscriptionWait.finish(queued, until: .now + .seconds(1)) { _, _ in missing } == missing)
        let skipped = try CLIResponse.success("Saved without transcription", RecordPayload(session: nil, meetingID: "a", transcribing: false))
        #expect(await TranscriptionWait.finish(skipped, until: .now) { _, _ in Issue.record("Polled skipped"); return queued } == skipped)
        var polls = 0
        let timeout = await TranscriptionWait.finish(queued, until: .now + .milliseconds(100)) { request, _ in
            #expect(request.command == ["show"])
            polls += 1
            return queued
        }
        #expect(timeout.code == .failed && timeout.message.contains("Timed out") && polls == 1)
    }
}
