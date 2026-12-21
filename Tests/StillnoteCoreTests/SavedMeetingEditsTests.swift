import Foundation
import Testing
@testable import StillnoteCore

@Suite struct SavedMeetingEditsTests {
    private func call() -> Meeting {
        var m = Meeting(id: "test", title: "Meeting", audioName: "a.wav", language: "en",
                        speakerCount: nil, duration: 50, automaticTitle: true)
        m.notes = "Private"
        m.summary = MeetingSummary(overview: "Plan", keyPoints: [], decisions: [], actionItems: [],
                                   provider: "sample", model: "dev", generatedAt: m.createdAt,
                                   contextFingerprint: Summarizer.contextFingerprint(m))
        return m
    }

    @Test func manualTitleWinsOverLateNamingAndPreservesSummary() throws {
        let original = call()
        var meeting = original
        #expect(throws: ValidationError.self) { try meeting.setManualTitle("  ") }
        #expect(throws: ValidationError.self) { try meeting.setManualTitle(String(repeating: "a", count: 241)) }
        try meeting.setManualTitle("  Planning \n")
        #expect(meeting.title == "Planning" && !meeting.automaticTitle)
        #expect(throws: ValidationError.self) { try meeting.finishNaming("Too late", suffix: "", startedWith: original) }
        #expect(meeting.title == "Planning" && meeting.summary == original.summary)
        var unchanged = original
        try unchanged.setManualTitle(original.title)
        #expect(throws: ValidationError.self) { try unchanged.finishNaming("Late", suffix: "", startedWith: original) }
        try meeting.finishNaming("New request", suffix: "", startedWith: meeting)
        #expect(meeting.automaticTitle && meeting.title == "New request")
    }

    @Test func savedLinksRevalidateAfterConcurrentChanges() throws {
        var meeting = call()
        let original = meeting
        for address in ["ftp://example.com", "https://name:secret@example.com", "file:///tmp/x", ""] {
            #expect(throws: ValidationError.self) { try meeting.validatedLink(address, title: "Label") }
        }
        #expect(throws: ValidationError.self) {
            try meeting.validatedLink("example.test", title: String(repeating: "x", count: 241))
        }
        let pending = try meeting.validatedLink(" example.test ", title: "Agenda")
        try meeting.saveLink(pending)
        #expect(meeting.contextLinks.first?.url == "https://example.test")
        #expect(meeting.summaryContextChanged && meeting.summary == original.summary && meeting.notes == "Private")
        #expect(throws: ValidationError.self) { try meeting.saveLink(pending) }
        #expect(throws: CLIError.self) { try meeting.removeLink("other.test") }
        try meeting.removeLink("example.test")
        #expect(!meeting.summaryContextChanged)
        #expect(throws: ValidationError.self) { try meeting.saveLink(pending, replacing: pending) }
        meeting.contextLinks = (0..<Validation.maxContextLinks).map { ContextLink(url: "https://example.test/\($0)") }
        #expect(throws: ValidationError.self) { try meeting.saveLink(pending) }
    }
}
