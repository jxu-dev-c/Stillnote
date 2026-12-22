import Foundation

struct DurationBucket: Codable, Hashable, Sendable {
    let start: String
    var count = 0
    var seconds = 0.0
    var unknownDuration = 0

    enum CodingKeys: String, CodingKey {
        case start, count, seconds
        case unknownDuration = "unknown_duration"
    }

    mutating func include(_ meeting: Meeting) {
        count += 1
        if meeting.duration > 0, meeting.duration.isFinite { seconds += meeting.duration }
        else { unknownDuration += 1 }
    }
}

struct StatsPayload: Codable, Hashable, Sendable {
    let count: Int
    let seconds: Double
    let unknownDuration: Int
    let by: String?
    let buckets: [DurationBucket]

    enum CodingKeys: String, CodingKey {
        case count, seconds, by, buckets
        case unknownDuration = "unknown_duration"
    }

    init(_ meetings: [Meeting], by: String?, timeZone: TimeZone = .current) throws {
        if let by, !["day", "week", "month"].contains(by) {
            throw CLIError.usage("--by takes day, week or month.")
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.firstWeekday = 2
        func label(_ date: Date) -> String {
            guard date != .distantPast else { return "unknown" }
            var date = date
            if by == "week", let week = calendar.dateInterval(of: .weekOfYear, for: date) { date = week.start }
            let parts = calendar.dateComponents([.year, .month, .day], from: date)
            let month = String(format: "%04d-%02d", parts.year!, parts.month!)
            return by == "month" ? month : month + String(format: "-%02d", parts.day!)
        }
        var seen = Set<String>()
        var totals = DurationBucket(start: "")
        var grouped: [String: DurationBucket] = [:]
        for meeting in meetings where seen.insert(meeting.id).inserted {
            totals.include(meeting)
            if by != nil {
                let start = label(meeting.createdDate)
                grouped[start, default: DurationBucket(start: start)].include(meeting)
            }
        }
        count = totals.count
        seconds = totals.seconds
        unknownDuration = totals.unknownDuration
        self.by = by
        buckets = grouped.values.sorted { $0.start < $1.start }
    }
}

struct SpeakerTime: Codable, Hashable, Sendable {
    let profileID: String?
    let meetingID: String?
    let speakerID: String?
    let name: String
    var seconds: Double
    var share: Double

    enum CodingKeys: String, CodingKey {
        case name, seconds, share
        case profileID = "profile_id"
        case meetingID = "meeting_id"
        case speakerID = "speaker_id"
    }

    var identity: String { profileID ?? "\(meetingID ?? "")/\(speakerID ?? "")" }
}

struct TalkTimePayload: Codable, Hashable, Sendable {
    let meetings: Int
    let seconds: Double
    let speakers: [SpeakerTime]
    let withoutTranscript: [String]

    enum CodingKeys: String, CodingKey {
        case meetings, seconds, speakers
        case withoutTranscript = "meetings_without_speech"
    }

    private enum Identity: Hashable {
        case profile(String)
        case local(meeting: String, speaker: String)
    }

    init(_ selection: [Meeting]) {
        var rows: [Identity: SpeakerTime] = [:]
        var missing: [String] = []
        for meeting in selection {
            var intervals: [Identity: [Range<Double>]] = [:]
            for segment in meeting.segments {
                let start = segment.start
                let end = meeting.duration > 0 ? min(segment.end, meeting.duration) : segment.end
                guard start.isFinite, segment.end.isFinite, start >= 0, end > start,
                      !segment.speaker.isEmpty, !segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else { continue }
                let profile = meeting.speakerProfiles[segment.speaker]
                let key = profile.map(Identity.profile) ?? .local(meeting: meeting.id, speaker: segment.speaker)
                intervals[key, default: []].append(start..<end)
                if rows[key] == nil {
                    rows[key] = SpeakerTime(profileID: profile, meetingID: profile == nil ? meeting.id : nil,
                                            speakerID: profile == nil ? segment.speaker : nil,
                                            name: meeting.speakerName(segment.speaker), seconds: 0, share: 0)
                }
            }
            if intervals.isEmpty { missing.append(meeting.id) }
            for (key, ranges) in intervals {
                // Union only this speaker's intervals within this recording. Two people
                // speaking simultaneously each contribute to attributed speaker-seconds.
                var through = 0.0
                var duration = 0.0
                for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
                    duration += max(0, range.upperBound - max(through, range.lowerBound))
                    through = max(through, range.upperBound)
                }
                rows[key]?.seconds += duration
            }
        }
        let ordered = rows.values.sorted {
            $0.seconds == $1.seconds ? $0.identity < $1.identity : $0.seconds > $1.seconds
        }
        let total = ordered.reduce(0) { $0 + $1.seconds }
        speakers = ordered.map { row in
            var row = row
            row.share = total > 0 ? row.seconds / total : 0
            return row
        }
        meetings = selection.count
        seconds = total
        withoutTranscript = missing
    }
}

extension CommandRunner {
    static func stats(_ request: CLIRequest, store: Store) async throws -> CLIResponse {
        let selection = try MeetingQuery.filter(await store.queryMetadata(), filter(request))
        let payload = try StatsPayload(selection, by: request.value("by"))
        func describe(_ count: Int, _ seconds: Double, _ unknown: Int) -> String {
            "\(count) meeting(s), \(Formatting.duration(seconds))" + (unknown > 0 ? ", \(unknown) unknown duration" : "")
        }
        var lines = [describe(payload.count, payload.seconds, payload.unknownDuration)]
        lines += payload.buckets.map { "\($0.start)  " + describe($0.count, $0.seconds, $0.unknownDuration) }
        return try .success(lines.joined(separator: "\n"), payload)
    }

    static func talkTime(_ request: CLIRequest, store: Store) async throws -> CLIResponse {
        let meetings: [Meeting]
        if let reference = request.positionals.first {
            guard request.value("since") == nil, request.value("until") == nil else {
                throw CLIError.usage("Choose one meeting or a date range for talk time.")
            }
            meetings = [try await store.resolveMeeting(reference)]
        } else {
            meetings = try MeetingQuery.filter(await store.list(), filter(request))
        }
        let payload = TalkTimePayload(meetings)
        var lines = ["\(payload.meetings) meeting(s), \(payload.seconds) attributed speaker-seconds."]
        for speaker in payload.speakers {
            let percent = String(format: "%.1f%%", speaker.share * 100)
            lines.append("\(speaker.name) [\(speaker.identity)]  \(speaker.seconds) s  \(percent)")
        }
        if !payload.withoutTranscript.isEmpty {
            lines.append("No usable speech: " + payload.withoutTranscript.joined(separator: ", "))
        }
        return try .success(lines.joined(separator: "\n"), payload)
    }
}
