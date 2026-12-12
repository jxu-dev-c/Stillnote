import AppKit
import StillnoteCore

enum RecordingIsland {
    /// ActivityKit also targets the menu bar. Only use a known Dynamic Island display,
    /// with no other screen to receive the compact presentation. A notch isn't enough.
    /// Apple model identifiers: https://support.apple.com/en-us/108052
    static func supportsTimer(model: String, singleBuiltInDisplay: Bool) -> Bool {
        singleBuiltInDisplay && ["Mac17,10", "Mac17,11", "Mac17,12", "Mac17,13"].contains(model)
    }
}

#if STILLNOTE_LIVE_ACTIVITIES
import ActivityKit

@available(macOS 27.3, *)
@MainActor
final class RecordingActivityController {
    static let shared = RecordingActivityController()
    private typealias TimerActivity = Activity<RecordingActivityAttributes>
    private weak var model: AppModel?
    private var pending: Task<Void, Never>?
    private let hardware: String = {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &bytes, &size, nil, 0) == 0 else { return "" }
        return String(cString: bytes)
    }()

    private init() {
        NotificationCenter.default.addObserver(
            self, selector: #selector(displayChanged), name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    @objc private func displayChanged(_ notification: Notification) {
        if let model { sync(model) }
    }

    /// Serialize transitions so a late pause cannot overtake a stop. WidgetKit runs the
    /// clock between changes, including when the main window is closed.
    func sync(_ model: AppModel) {
        self.model = model
        let previous = pending
        pending = Task {
            await previous?.value
            let activities = TimerActivity.activities
            let status = model.recordingMenuStatus
            guard status == .recording || status == .paused,
                  RecordingIsland.supportsTimer(
                    model: hardware,
                    singleBuiltInDisplay: NSScreen.screens.count == 1 && CGDisplayIsBuiltin(CGMainDisplayID()) != 0
                  ), ActivityAuthorizationInfo().areActivitiesEnabled else {
                for activity in activities { await activity.end(nil, dismissalPolicy: .immediate) }
                return
            }
            let now = Date()
            let state = RecordingActivityAttributes.ContentState(
                startedAt: now.addingTimeInterval(-model.recorder.liveElapsed(at: now)),
                pausedAt: status == .paused ? now : nil
            )
            let content = ActivityContent(state: state, staleDate: nil)
            if let activity = activities.first {
                await activity.update(content)
            } else {
                // The system may decline a Live Activity. Recording must continue either way.
                _ = try? TimerActivity.request(attributes: RecordingActivityAttributes(), content: content)
            }
        }
    }
}
#endif
