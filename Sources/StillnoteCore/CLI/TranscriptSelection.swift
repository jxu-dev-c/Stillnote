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
        let maxChars = try request.integer("max-chars")
        let offset = try request.integer("offset")
        guard request.has("segments") else {
            if bounded || maxChars != nil || offset != nil {
                throw CLIError.usage("--from, --to, --max-chars and --offset require --segments.")
            }
            return
        }
        if let maxChars, maxChars <= 0 { throw CLIError.usage("--max-chars needs a positive number.") }
        if let offset, maxChars == nil || offset < 0 {
            throw CLIError.usage("--offset needs a nonnegative index and --max-chars.")
        }
        let window = try MediaWindow(request)
        let speaker = request.value("speaker") ?? ""
        let start = offset ?? 0
        var remaining = maxChars
        var index = 0
        var selected: [TranscriptLine] = []
        for segment in meeting.segments {
            if bounded && (segment.end <= window.from || segment.start >= window.to || segment.start >= segment.end) {
                continue
            }
            if !speaker.isEmpty && !MeetingQuery.mentions(speaker, for: segment, in: meeting) { continue }
            defer { index += 1 }
            if index < start { continue }
            if let budget = remaining {
                let count = segment.text.count
                guard count <= budget else {
                    guard !selected.isEmpty else {
                        throw CLIError.usage("Segment at offset \(index) needs at least --max-chars \(count).")
                    }
                    nextOffset = index
                    break
                }
                remaining = budget - count
            }
            selected.append(TranscriptLine(segment, in: meeting))
        }
        guard start <= index else { throw CLIError.usage("--offset exceeds the filtered segment count.") }
        truncated = nextOffset != nil
        segments = selected
    }
}
