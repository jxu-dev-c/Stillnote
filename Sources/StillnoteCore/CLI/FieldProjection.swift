import Foundation

/// Client-side only. Validate against the schema, including absent optional fields and empty
/// lists, then select from the successful JSON. Never forward this option or the rendered prose.
public struct FieldProjection: Sendable {
    private let list: Bool
    private let fields: [[String]]

    init(_ raw: String, command: [String]) throws {
        list = command == ["list"]
        let keys = list ? MeetingDigest.CodingKeys.allCases.map(\.rawValue)
            : MeetingPayload.CodingKeys.allCases.filter { $0 != .queuedSummary }.map(\.rawValue)
        var paths = Set(keys)
        if !list {
            func include(_ prefix: String, _ children: [String]) {
                for name in children { paths.insert("\(prefix).\(name)") }
            }
            include("speakers", SpeakerLine.CodingKeys.allCases.map(\.rawValue))
            include("segments", TranscriptLine.CodingKeys.allCases.map(\.rawValue))
            include("summary", MeetingSummary.CodingKeys.allCases.map(\.rawValue) + ["stale"])
            include("summary.action_items", ["text", "owner", "due", "completed"])
            include("cleanup", MeetingCleanup.CodingKeys.allCases.map(\.rawValue))
            include("context_links", ["url", "title"])
            include("paths", ["path", "kind", "exists"])
        }
        fields = try raw.split(separator: ",", omittingEmptySubsequences: false).map {
            let field = $0.trimmingCharacters(in: .whitespaces)
            guard paths.contains(field) else { throw CLIError.usage("Unknown field '\(field)' for \(command[0]).") }
            return field.components(separatedBy: ".")
        }
    }

    public func apply(to response: CLIResponse) throws -> CLIResponse {
        guard response.isSuccess else { return response }
        guard let payload = response.payload,
              var result = try JSONSerialization.jsonObject(with: Data(payload.text.utf8)) as? [String: Any] else {
            throw CLIError.failed("Missing result for field selection.")
        }
        let selected: Any
        if list {
            guard let rows = result["meetings"] as? [[String: Any]] else {
                throw CLIError.failed("Missing meeting list for field selection.")
            }
            result["meetings"] = project(rows, fields)
            selected = result
        } else {
            selected = project(result, fields)
        }
        let encoded = try JSONSerialization.data(withJSONObject: selected, options: [.sortedKeys, .withoutEscapingSlashes])
        return CLIResponse(message: "Selected fields.", payload: CLIJSON(text: String(decoding: encoded, as: UTF8.self)))
    }

    private func project(_ value: Any, _ paths: [[String]]) -> Any {
        if paths.contains(where: \.isEmpty) { return value }
        if let array = value as? [Any] { return array.map { project($0, paths) } }
        var selected: [String: Any] = [:]
        if let object = value as? [String: Any] {
            for (key, children) in Dictionary(grouping: paths, by: { $0[0] }) {
                if let child = object[key] { selected[key] = project(child, children.map { Array($0.dropFirst()) }) }
            }
        }
        return selected
    }
}
