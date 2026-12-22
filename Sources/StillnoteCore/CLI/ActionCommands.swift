import CryptoKit
import Foundation

/// The ordered, immutable part of this summary identifies the version. Checking off an item
/// does not change any reference, even when two items have identical text, owner and due date.
struct ActionReferences {
    private let version: String

    init(meetingID: String, summary: MeetingSummary) throws {
        var content = summary
        for index in content.actionItems.indices { content.actionItems[index].completed = nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var bytes = try encoder.encode(meetingID)
        bytes.append(try encoder.encode(content))
        version = SHA256.hash(data: bytes).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    func reference(at index: Int) -> String { "\(version)-\(index)" }
}

public struct ListedAction: Codable, Hashable, Sendable {
    public let meetingID: String
    public let title: String
    public let createdAt: String
    public let reference: String
    public let text: String
    public let owner: String?
    public let due: String?
    public let completed: Bool

    enum CodingKeys: String, CodingKey {
        case title, text, owner, due, completed
        case meetingID = "meeting_id"
        case createdAt = "created_at"
        case reference = "item_ref"
    }
}

public struct ActionsPayload: Codable, Hashable, Sendable {
    public let count: Int
    public let returned: Int
    public let total: Int
    public let hasMore: Bool
    public let items: [ListedAction]
    public let withoutSummary: Int

    enum CodingKeys: String, CodingKey {
        case count, returned, total, items
        case hasMore = "has_more"
        case withoutSummary = "meetings_without_summary"
    }
}

extension CommandRunner {
    static func actions(_ request: CLIRequest, store: Store) async throws -> CLIResponse {
        let (filter, limit) = try selection(request, defaultLimit: 50)
        let meetings: [Meeting]
        if let reference = request.value("meeting") {
            meetings = [try await store.resolveMeeting(reference)]
        } else {
            meetings = try await store.list()
        }
        let owner = request.value("owner")?.trimmingCharacters(in: .whitespacesAndNewlines)
        if owner?.isEmpty == true { throw CLIError.usage("--owner needs a name.") }
        var items: [ListedAction] = []
        var total = 0
        var withoutSummary = 0
        for meeting in MeetingQuery.filter(meetings, filter) {
            guard let summary = meeting.summary else {
                withoutSummary += 1
                continue
            }
            var references: ActionReferences?
            for (index, item) in summary.actionItems.enumerated() {
                if let owner, item.owner?.range(of: owner, options: .caseInsensitive) == nil { continue }
                total += 1
                guard items.count < limit else { continue }
                let version = try references ?? ActionReferences(meetingID: meeting.id, summary: summary)
                references = version
                items.append(ListedAction(
                    meetingID: meeting.id, title: meeting.title, createdAt: meeting.createdAt,
                    reference: version.reference(at: index), text: item.text, owner: item.owner,
                    due: item.due, completed: item.completed ?? false
                ))
            }
        }
        var lines = items.map { item in
            var text = "[\(item.completed ? "x" : " ")] \(item.text)"
            if let owner = item.owner { text += " (owner: \(owner))" }
            if let due = item.due { text += " (due: \(due))" }
            return text + "\n  \(item.title) · \(item.createdAt.prefix(10)) · \(item.meetingID) \(item.reference)"
        }
        lines.append("Showing \(items.count) of \(total) action item(s).")
        if withoutSummary > 0 { lines.append("\(withoutSummary) meeting(s) have no summary to extract actions from.") }
        let payload = ActionsPayload(count: items.count, returned: items.count, total: total,
                                     hasMore: items.count < total, items: items, withoutSummary: withoutSummary)
        return try .success(lines.joined(separator: "\n"), payload)
    }
}

extension Meeting {
    /// Validate on the current store document. A caller can address one duplicate without
    /// depending on a mutable checkbox or trusting a bare array index.
    public mutating func setActionStatus(_ reference: String, completed: Bool) throws {
        guard !status.isBusy else { throw CLIError.busy("The meeting is processing.") }
        guard let summary else { throw CLIError.notFound("This meeting has no saved summary.") }
        guard let suffix = reference.split(separator: "-").last, let index = Int(suffix),
              summary.actionItems.indices.contains(index),
              try ActionReferences(meetingID: id, summary: summary).reference(at: index) == reference else {
            throw CLIError.notFound("The action reference is missing or stale. Read the current action list.")
        }
        guard (summary.actionItems[index].completed ?? false) != completed else { return }
        self.summary?.actionItems[index].completed = completed
    }
}
