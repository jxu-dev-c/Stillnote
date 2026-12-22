import Foundation
import Testing
@testable import StillnoteCore

@Suite struct SummaryOverrideTests {
    @Test func providerSpecificEffortsAndRequestSnapshots() throws {
        for provider in SummaryProvider.allCases {
            let original = SummarySettings(provider: provider, model: "configured", reasoningEffort: .medium,
                                           agentPrompt: "Private", concurrency: 2)
            let normal = CLIRequest(command: ["summarize"])
            #expect(try normal.summarySettings(over: original) == original)
            for effort in ReasoningEffort.allCases {
                let request = CLIRequest(command: ["summarize"], values: ["effort": effort.rawValue, "model": " other "])
                if provider.reasoningEfforts.contains(effort) {
                    let settings = try request.summarySettings(over: original)
                    #expect(settings.model == "other" && settings.reasoningEffort == effort)
                    #expect(settings.agentPrompt == original.agentPrompt && settings.provider == provider)
                    #expect(try !CLIJSON(QueuedSummary(settings)).text.contains("Private"))
                } else {
                    #expect(throws: CLIError.self) { try request.summarySettings(over: original) }
                }
            }
            for values in [["model": "line\nbreak"], ["model": String(repeating: "X", count: 201)],
                           ["provider": "other"], ["effort": "extreme"]] {
                let request = CLIRequest(command: ["summarize"], values: values)
                #expect(throws: CLIError.self) { try request.summarySettings(over: original) }
            }
            let model = CLIRequest(command: ["summarize"], values: ["model": "one"])
            #expect(try model.summarySettings(over: original).reasoningEffort == .medium)
            #expect(original.model == "configured" && original.reasoningEffort == .medium)
        }
        for args in [["summarize", "a", "--provider", "claude-code"], ["name", "a", "--model", "one"],
                     ["process", "a", "--effort", "low"]] {
            #expect(throws: CLIError.self) { try CommandCatalog.parse(args) }
        }
    }
}
