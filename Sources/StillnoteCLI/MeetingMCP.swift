import Foundation
import MCP
import StillnoteCore

/// A fixed set of typed reads. There is no argv, command, path or shell supplied by a client.
enum MeetingMCP {
    static func serve(timeout: Double) async throws {
        let server = Server(name: "stillnote", version: StillnoteCLI.version(), configuration: .strict)
        for read in Read.allCases {
            await server.addTool(read.tool) { arguments, _ in
                do {
                    let invocation = try read.invocation(arguments, timeout: timeout)
                    let response = await StillnoteCLI.run(invocation).advising(invocation.request)
                    guard response.isSuccess, let payload = response.payload else { return failure(response) }
                    let value = try read.output(payload)
                    let data = try JSONEncoder().encode(value)
                    guard data.count <= 2 * 1024 * 1024 else {
                        return failure(CLIError.failed("Result exceeds 2 MiB. Narrow the query or request a smaller page.").response)
                    }
                    return CallTool.Result(content: [.text(String(decoding: data, as: UTF8.self))], structuredContent: value)
                } catch let error as CLIError {
                    return failure(error.response)
                } catch {
                    return failure(CLIError.failed("The meeting result could not be read.").response)
                }
            }
        }
        try await server.start(transport: StdioTransport(maximumMessageLength: 128 * 1024))
        try await server.waitUntilFinished()
    }

    private static func failure(_ response: CLIResponse) -> CallTool.Result {
        var fields: [String: Value] = ["code": .string(response.code.rawValue), "message": .string(response.message)]
        if let hint = response.hint { fields["hint"] = .string(hint) }
        let value = Value.object(fields)
        let text = (try? JSONEncoder().encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "Read failed."
        return CallTool.Result(content: [.text(text)], structuredContent: value, isError: true)
    }

    private enum Input {
        case text
        case integer(ClosedRange<Int>)

        var schema: Value {
            switch self {
            case .text: return ["type": "string", "minLength": 1]
            case .integer(let range):
                return ["type": "integer", "minimum": .int(range.lowerBound), "maximum": .int(range.upperBound)]
            }
        }

        func argument(_ value: Value, name: String) throws -> String {
            switch (self, value) {
            case (.text, .string(let text)) where !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
                return text
            case (.integer(let range), .int(let number)) where range.contains(number):
                return String(number)
            default: throw CLIError.usage("Invalid value for \(name). Check the tool's input schema.")
            }
        }
    }

    private enum Read: String, CaseIterable, Sendable {
        case list = "list_meetings"
        case search = "search_meetings"
        case detail = "get_meeting"
        case segments = "get_segments"
        case speakers = "list_speakers"
        case actions = "list_actions"

        var command: [String] {
            switch self {
            case .list: return ["list"]
            case .search: return ["search"]
            case .detail, .segments: return ["show"]
            case .speakers: return ["speaker", "list"]
            case .actions: return ["actions", "list"]
            }
        }

        var positional: String? {
            switch self {
            case .search: return "query"
            case .detail, .segments: return "meeting"
            default: return nil
            }
        }

        var inputs: [String: Input] {
            let page: [String: Input] = [
                "since": .text, "until": .text, "limit": .integer(1...100),
                "cursor": .text, "speaker": .text, "updated_since": .text
            ]
            switch self {
            case .list: return page.merging(["status": .text, "tag": .text]) { _, new in new }
            case .search:
                return page.merging(["query": .text, "in": .text, "context": .integer(1...500)]) { _, new in new }
            case .detail: return ["meeting": .text]
            case .segments:
                return ["meeting": .text, "speaker": .text, "from": .text, "to": .text,
                        "max_chars": .integer(1...100_000), "offset": .integer(0...Int.max)]
            case .speakers: return [:]
            case .actions: return ["meeting": .text, "owner": .text, "since": .text, "until": .text, "limit": .integer(1...100)]
            }
        }

        var description: String {
            switch self {
            case .list: return "List saved meetings by creation date (YYYY-MM-DD or YYYY-MM). Continue with next_cursor."
            case .search: return "Find matching meetings and snippets. Speaker restricts results to that speaker's words."
            case .detail: return "Read a saved meeting's summary, notes, links and speakers without transcript lines."
            case .segments: return "Get transcript lines. Use elapsed seconds or MM:SS for from/to, and next_offset to continue."
            case .speakers: return "List saved speaker names, IDs and meeting counts without contact details."
            case .actions: return "Read open and completed summary action items in meeting order. Check has_more."
            }
        }

        var tool: Tool {
            let schema: Value = [
                "type": "object", "properties": .object(inputs.mapValues(\.schema)),
                "required": .array(positional.map { [.string($0)] } ?? []), "additionalProperties": false
            ]
            return Tool(name: rawValue, description: description, inputSchema: schema,
                        annotations: [.readOnly, .nonDestructive, .idempotent, .closedWorld])
        }

        func invocation(_ arguments: [String: Value], timeout: Double) throws -> CLIInvocation {
            guard let spec = CommandCatalog.spec(for: command), !spec.requiresApp else {
                throw CLIError.unavailable("This read is unavailable.")
            }
            var request = CLIRequest(command: command)
            let allowed = inputs
            if let positional, arguments[positional] == nil { throw CLIError.usage("Missing \(positional).") }
            for (key, raw) in arguments {
                guard let input = allowed[key] else { throw CLIError.usage("Unsupported tool argument.") }
                let value = try input.argument(raw, name: key)
                if key == positional { request.positionals = [value] }
                else { request.values[key.replacingOccurrences(of: "_", with: "-")] = value }
            }
            if self == .segments {
                request.flags.insert("segments")
                if request.value("max-chars") == nil { request.values["max-chars"] = "12000" }
            }
            return CLIInvocation(spec: spec, request: request, wantsJSON: true, timeout: timeout)
        }

        func output(_ payload: CLIJSON) throws -> Value {
            let value = try payload.decoded(Value.self)
            switch self {
            case .speakers:
                guard case .object(let result) = value, case .array(let profiles) = result["speakers"] else {
                    throw CLIError.failed("Missing speaker list.")
                }
                let rows = try profiles.map { profile -> Value in
                    guard case .object(let row) = profile else { throw CLIError.failed("Missing speaker.") }
                    return .object(row.filter { ["id", "name", "meeting_count"].contains($0.key) })
                }
                return ["count": .int(rows.count), "speakers": .array(rows)]
            case .segments:
                guard case .object(let result) = value, result["truncated"] != nil else {
                    throw CLIError.unavailable("This app version does not support bounded transcript reads.")
                }
                let keys = ["id", "updated_at", "segment_count", "segments", "truncated", "next_offset"]
                return .object(result.filter { keys.contains($0.key) })
            default: return value
            }
        }
    }
}
