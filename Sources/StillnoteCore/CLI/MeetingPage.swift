import Foundation

protocol MeetingRow {
    var createdAt: String { get }
    var id: String { get }
}

extension Meeting: MeetingRow {}
extension SearchResult: MeetingRow {}

/// A keyset boundary, independent of the row's continued existence and of newer insertions.
/// The key order must be identical to MeetingQuery.filter's order.
private struct MeetingCursor: Codable {
    let version: Int
    let created: String
    let id: String

    static func decode(_ token: String) throws -> Self {
        guard token.utf8.count <= 4096, let data = Data(base64Encoded: token),
              let cursor = try? JSONDecoder().decode(Self.self, from: data),
              cursor.version == 1, !cursor.id.isEmpty, !cursor.created.isEmpty else {
            throw CLIError.usage("Invalid --cursor. Use next_cursor from the preceding page.")
        }
        return cursor
    }

    static func encode(_ row: some MeetingRow) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(Self(version: 1, created: row.createdAt, id: row.id)).base64EncodedString()
    }
}

struct MeetingPage<Row: MeetingRow> {
    let rows: ArraySlice<Row>
    let next: String?

    init(_ matches: [Row], request: CLIRequest, limit: Int) throws {
        var remaining = matches[...]
        if let token = request.value("cursor") {
            guard !request.has("all") else { throw CLIError.usage("Choose either --cursor or --all.") }
            let cursor = try MeetingCursor.decode(token)
            remaining = remaining.drop { ($0.createdAt, $0.id) >= (cursor.created, cursor.id) }
        }
        rows = remaining.prefix(limit)
        if remaining.count > rows.count, let last = rows.last {
            next = try MeetingCursor.encode(last)
        } else {
            next = nil
        }
    }
}
