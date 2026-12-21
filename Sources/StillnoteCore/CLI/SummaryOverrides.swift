import Foundation

extension CLIRequest {
    /// Freeze the configured provider, prompt and defaults before the job waits for a slot.
    /// Provider availability is decided by the actual invocation, never by a model fallback.
    public func summarySettings(over configured: SummarySettings) throws -> SummarySettings {
        guard values.keys.allSatisfy({ $0 == "model" || $0 == "effort" }) else {
            throw CLIError.usage("Only --model and --effort can override the configured summary settings.")
        }
        var copy = configured
        if let name = value("model") { copy.model = name }
        do { copy.model = try Summarizer.resolvedModel(copy) }
        catch { throw CLIError.usage("Enter a valid summary model ID.") }
        if let raw = value("effort") {
            let allowed = configured.provider.reasoningEfforts
            guard let effort = ReasoningEffort(rawValue: raw), allowed.contains(effort) else {
                throw CLIError.usage("For \(configured.provider.label), use --effort \(allowed.map(\.rawValue).joined(separator: ", ")).")
            }
            copy.reasoningEffort = effort
        }
        return copy
    }
}

public struct QueuedSummary: Codable, Hashable, Sendable {
    public let provider: String
    public let model: String
    public let effort: String

    public init(_ settings: SummarySettings) {
        provider = settings.provider.rawValue
        model = settings.model
        effort = settings.resolvedReasoningEffort.rawValue
    }
}
