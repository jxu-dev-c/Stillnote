import Foundation

/// Elapsed playback time in the saved media, never a calendar timestamp or a raw capture offset.
struct MediaWindow {
    let from: Double
    let to: Double

    init(_ request: CLIRequest) throws {
        from = try request.value("from").map(Self.seconds) ?? 0
        to = try request.value("to").map(Self.seconds) ?? .infinity
        guard from < to else { throw CLIError.usage("The end time must be after the start time.") }
    }

    static func seconds(_ raw: String) throws -> Double {
        let usage = CLIError.usage("Use nonnegative seconds, MM:SS or HH:MM:SS for elapsed time.")
        let parts = raw.split(separator: ":", omittingEmptySubsequences: false)
        func digits(_ value: Substring) -> Bool {
            !value.isEmpty && value.utf8.allSatisfy { (48...57).contains($0) }
        }
        guard (1...3).contains(parts.count), let last = parts.last else { throw usage }
        let decimal = last.split(separator: ".", omittingEmptySubsequences: false)
        guard decimal.count <= 2, decimal.allSatisfy(digits),
              let seconds = Double(last), seconds.isFinite else { throw usage }
        if parts.count == 1 { return seconds }
        guard decimal[0].count == 2, seconds < 60, parts.dropLast().allSatisfy(digits),
              let minutes = Double(parts[parts.count - 2]), let first = Double(parts[0]) else { throw usage }
        let hours = parts.count == 3 ? first : 0
        if parts.count == 3 && (parts[1].count != 2 || minutes >= 60) { throw usage }
        let result = hours * 3600 + minutes * 60 + seconds
        guard result.isFinite else { throw usage }
        return result
    }
}

extension MeetingPayload {
    mutating func selectSegments(_ request: CLIRequest, in meeting: Meeting) throws {
        let bounded = request.value("from") != nil || request.value("to") != nil
        guard request.has("segments") else {
            if bounded { throw CLIError.usage("--from and --to require --segments.") }
            return
        }
        let window = try MediaWindow(request)
        let speaker = request.value("speaker") ?? ""
        segments = meeting.segments.compactMap { segment in
            if bounded && (segment.end <= window.from || segment.start >= window.to || segment.start >= segment.end) {
                return nil
            }
            if !speaker.isEmpty && !MeetingQuery.mentions(speaker, for: segment, in: meeting) { return nil }
            return TranscriptLine(segment, in: meeting)
        }
    }
}
