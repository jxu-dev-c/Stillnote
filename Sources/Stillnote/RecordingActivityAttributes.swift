#if STILLNOTE_LIVE_ACTIVITIES
import ActivityKit
import Foundation

/// Shared with the widget extension. No title, audio, notes, or other meeting data.
@available(macOS 27.3, *)
struct RecordingActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        let startedAt: Date
        let pausedAt: Date?
    }
}
#endif
