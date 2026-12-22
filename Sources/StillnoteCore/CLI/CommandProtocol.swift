import Foundation

/// One `stillnote` invocation, as the CLI parsed it. The running app is the only writer, so
/// the CLI sends this and renders whatever comes back rather than deciding anything itself.
public struct CLIRequest: Codable, Hashable, Sendable {
    /// The matched command path, for example `["transcript", "replace"]`.
    public var command: [String]
    public var positionals: [String]
    public var values: [String: String]
    public var flags: Set<String>
    /// Piped payload, for the commands that read a body from stdin.
    public var standardInput: String?

    enum CodingKeys: String, CodingKey {
        case command, positionals, values, flags
        case standardInput = "standard_input"
    }

    public init(
        command: [String], positionals: [String] = [], values: [String: String] = [:],
        flags: Set<String> = [], standardInput: String? = nil
    ) {
        self.command = command
        self.positionals = positionals
        self.values = values
        self.flags = flags
        self.standardInput = standardInput
    }

    public func value(_ name: String) -> String? { values[name] }
    public func has(_ flag: String) -> Bool { flags.contains(flag) }

    public func integer(_ name: String) throws -> Int? {
        guard let raw = values[name] else { return nil }
        guard let value = Int(raw) else { throw CLIError.usage("--\(name) needs a whole number.") }
        return value
    }
}

/// Pre-encoded JSON. The result shapes belong to the commands, not to the envelope, so the
/// payload travels as encoded text and `--json` prints it back verbatim. That keeps one
/// renderer for both transports: the app over the socket, and the CLI's own read-only path.
public struct CLIJSON: Codable, Hashable, Sendable {
    public let text: String

    public init(text: String) { self.text = text }

    public init<Value: Encodable>(_ value: Value) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        self.text = String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    public func decoded<Value: Decodable>(_ type: Value.Type) throws -> Value {
        try JSONDecoder().decode(type, from: Data(text.utf8))
    }

    public init(from decoder: Decoder) throws {
        text = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(text)
    }
}

/// Machine-readable outcome, so an agent can branch without parsing prose.
public enum CLICode: String, Codable, Sendable {
    case ok
    /// The app is not running, or its command interface is switched off.
    case unavailable
    /// The app is still opening its library.
    case notReady = "not_ready"
    /// This command changes data or drives capture, which only the running app can do.
    case requiresApp = "requires_app"
    case notFound = "not_found"
    case ambiguous
    case busy
    case usage
    case failed
}

public struct CLIResponse: Codable, Hashable, Sendable {
    public var code: CLICode
    /// What a person reads when `--json` was not passed.
    public var message: String
    public var payload: CLIJSON?
    public var hint: String?

    public var isSuccess: Bool { code == .ok }

    public init(code: CLICode = .ok, message: String, payload: CLIJSON? = nil) {
        self.code = code
        self.message = message
        self.payload = payload
    }

    /// Add guidance at dispatch boundaries. This also covers direct responses and older
    /// servers that return only code and message. Never infer consent or replay a write.
    public func advising(_ request: CLIRequest) -> CLIResponse {
        guard !isSuccess, hint == nil else { return self }
        var result = self
        switch code {
        case .requiresApp:
            result.hint = "Open Stillnote and check its status before making changes."
        case .notReady:
            result.hint = "Wait until 'stillnote status --json' reports ready."
        case .unavailable:
            result.hint = "Check the library and Settings → Command line in Stillnote."
        case .busy:
            result.hint = request.command == ["settings", "set"]
                ? "Read the saved value with 'stillnote settings show'."
                : "Wait for the current job to finish and check 'stillnote status' before continuing."
        case .notFound, .ambiguous:
            switch request.command {
            case ["tag", "show"], ["list"]:
                result.hint = "Choose a full tag ID from 'stillnote tag list'."
            case ["tag", "apply"], ["tag", "remove"]:
                result.hint = "Check the meeting in 'stillnote list' and the tag in 'stillnote tag list'."
            case ["speaker", "show"], ["speaker", "delete"], ["speaker", "update"]:
                result.hint = "Choose a full profile ID from 'stillnote speaker list'."
            case ["speaker", "assign"]:
                result.hint = "Check speakers with 'stillnote show <id>' and profiles with 'stillnote speaker list'."
            case ["speaker", "rename"], ["transcript", "set"]:
                result.hint = "Check the meeting ID and local speaker or segment IDs with 'stillnote show <id> --segments'."
            case ["link", "remove"]:
                result.hint = "Check the meeting ID and saved links with 'stillnote show <id>'."
            case ["actions", "set-status"]:
                result.hint = "Read the current item references with 'stillnote actions list --meeting <id>'."
            case ["record", "stop"], ["record", "pause"], ["record", "resume"], ["record", "discard"]:
                result.hint = "Check the current capture with 'stillnote record status'."
            case ["import"], ["record", "start"], ["devices"]:
                break
            default:
                result.hint = "Choose a full meeting ID from 'stillnote list'."
            }
        case .ok, .usage, .failed:
            break
        }
        return result
    }

    public static func success<Value: Encodable>(_ message: String, _ payload: Value) throws -> CLIResponse {
        CLIResponse(code: .ok, message: message, payload: try CLIJSON(payload))
    }

    /// Renders an error the same way whichever side produced it.
    public static func failure(_ error: Error) -> CLIResponse {
        if let error = error as? CLIError { return error.response }
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        return CLIResponse(code: .failed, message: message)
    }
}

public enum CLIError: LocalizedError {
    case usage(String)
    case notFound(String)
    case ambiguous(String)
    case busy(String)
    case unavailable(String)
    case notReady(String)
    case requiresApp(String)
    case failed(String)

    public var message: String {
        switch self {
        case .usage(let text), .notFound(let text), .ambiguous(let text), .busy(let text),
             .unavailable(let text), .notReady(let text), .requiresApp(let text), .failed(let text):
            return text
        }
    }

    public var code: CLICode {
        switch self {
        case .usage: return .usage
        case .notFound: return .notFound
        case .ambiguous: return .ambiguous
        case .busy: return .busy
        case .unavailable: return .unavailable
        case .notReady: return .notReady
        case .requiresApp: return .requiresApp
        case .failed: return .failed
        }
    }

    public var errorDescription: String? { message }
    public var response: CLIResponse { CLIResponse(code: code, message: message) }
}
