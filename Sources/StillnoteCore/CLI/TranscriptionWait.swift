import Foundation

/// Client-only polling. Decode just the stable fields shared with older app versions.
/// Use the saved ID, never "latest", and never resend the mutating request.
public enum TranscriptionWait {
    private struct Receipt: Decodable {
        var id: String?
        var meeting_id: String?
        var transcribing: Bool?
        var warning: String?
    }

    private struct Snapshot: Decodable {
        let id: String
        let status: MeetingStatus
        let stage: String
        let error: String?
        let segment_count: Int
    }

    public static func finish(
        _ initial: CLIResponse, until deadline: ContinuousClock.Instant,
        interval: Duration = .milliseconds(500),
        poll: (CLIRequest, Double) async throws -> CLIResponse
    ) async -> CLIResponse {
        guard initial.isSuccess else { return initial }
        guard let receipt = try? initial.payload?.decoded(Receipt.self),
              let id = receipt.meeting_id ?? receipt.id, !id.isEmpty else {
            return CLIError.failed("No meeting ID in the app reply. Check the library before repeating the operation.").response
        }
        // A saved import or recording with no speech model is still a successful save.
        if receipt.transcribing == false { return initial }

        let request = CLIRequest(command: ["show"], positionals: [id])
        let timedOut = CLIError.failed(
            "Timed out waiting for \(id). This only stops the wait. Check 'stillnote show \(id)' for progress."
        ).response
        do {
            while !Task.isCancelled {
                let remaining = ContinuousClock.now.duration(to: deadline)
                guard remaining > .zero else { return timedOut }
                let seconds = Double(remaining.components.seconds) + Double(remaining.components.attoseconds) / 1e18
                let result = try await poll(request, seconds)
                guard ContinuousClock.now < deadline else { return timedOut }
                guard result.isSuccess else { return result }
                guard let meeting = try result.payload?.decoded(Snapshot.self), meeting.id == id else {
                    throw CLIError.notFound("Meeting \(id) is no longer available.")
                }
                if meeting.stage == "Transcription stopped" {
                    throw CLIError.failed("Transcription of \(id) was cancelled. The recording and previous results are saved.")
                }
                switch meeting.status {
                case .transcribing:
                    try await Task.sleep(until: min(deadline, ContinuousClock.now.advanced(by: interval)), clock: .continuous)
                case .error:
                    throw CLIError.failed("Transcription of \(id) failed. \(meeting.error ?? meeting.stage)")
                case .ready:
                    throw CLIError.failed("Transcription of \(id) stopped without a transcript.")
                case .transcribed, .complete, .summarizing:
                    guard meeting.segment_count > 0 else { throw CLIError.failed("No transcript was saved for \(id).") }
                    var final = result
                    if let warning = receipt.warning { final.message += "\nWarning: \(warning)" }
                    return final
                }
            }
            return CLIError.failed("Stopped waiting for \(id).").response
        } catch {
            if ContinuousClock.now >= deadline { return timedOut }
            let failure = CLIResponse.failure(error)
            if failure.code == .unavailable {
                return CLIError.unavailable("Lost contact with Stillnote while waiting for \(id). Check the saved meeting.").response
            }
            return failure
        }
    }
}
