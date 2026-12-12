import ActivityKit
import SwiftUI
import WidgetKit

@main
struct RecordingWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingActivityAttributes.self) { context in
            // The menu bar's expanded presentation never includes elapsed time.
            Label(context.state.pausedAt == nil ? "Recording" : "Paused", systemImage: "waveform")
        } dynamicIsland: { context in
            let state = context.state
            let symbol = state.pausedAt == nil ? "record.circle.fill" : "pause.circle.fill"
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(state.pausedAt == nil ? "Recording" : "Paused", systemImage: symbol)
                }
                DynamicIslandExpandedRegion(.trailing) { timer(state) }
            } compactLeading: {
                Image(systemName: symbol).foregroundStyle(.red)
            } compactTrailing: {
                timer(state)
            } minimal: {
                Image(systemName: symbol).foregroundStyle(.red)
            }
        }
    }

    private func timer(_ state: RecordingActivityAttributes.ContentState) -> some View {
        Text(timerInterval: state.startedAt...Date.distantFuture, pauseTime: state.pausedAt, countsDown: false)
            .monospacedDigit()
            .multilineTextAlignment(.trailing)
            .frame(width: 68)
    }
}
