import AppKit
import StillnoteCore
import SwiftUI

extension AppModel {
    /// The menu is busy from the moment a save is claimed through the final commit,
    /// including the interval when capture has stopped but the audio is still mixing.
    var recordingMenuStatus: CaptureState? {
        guard isReady else { return nil }
        return recorder.isSaving ? .stopping : recorder.status
    }
}

/// A stable, icon-only status item. Recording actions never bring a window forward.
struct MenuBarLabel: View {
    @Environment(AppModel.self) private var model

    // A bare SwiftPM run has no app bundle or template image.
    private static let idleIcon = NSImage(named: "StillnoteTemplate").map(Image.init(nsImage:))
        ?? Image(systemName: "waveform")

    var body: some View {
        switch model.recordingMenuStatus {
        case .starting, .recording:
            Image(systemName: "record.circle.fill")
                .accessibilityLabel("Stillnote, recording")
        case .paused:
            Image(systemName: "pause.circle.fill")
                .accessibilityLabel("Stillnote, recording paused")
        case .stopping:
            Image(systemName: "hourglass")
                .accessibilityLabel("Stillnote, saving recording")
        case .stopped:
            Image(systemName: "stop.circle.fill")
                .accessibilityLabel("Stillnote, ready to save")
        case nil where model.alertMessage != nil:
            Image(systemName: "exclamationmark.triangle")
                .accessibilityLabel("Stillnote, needs attention")
        case nil:
            Self.idleIcon
                .accessibilityLabel("Stillnote")
        }
    }
}

/// Start or stop a recording, and reach the app or its settings, without the main window.
/// Only Open Stillnote and Settings… bring a window forward: recording actions leave the app
/// hidden, and a failure is shown here and in the icon until it is read in the main window.
struct MenuBarMenu: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let status = model.recordingMenuStatus
        if status == .recording || status == .paused || status == .stopped {
            if status == .recording {
                Button("Pause Recording") { model.recorder.pause() }
            } else if status == .paused {
                Button("Resume Recording") { model.recorder.resume() }
            }
            // An interrupted session can still be saved.
            Button("Stop Recording") { Task { await model.stopRecording(summarize: false) } }
            if model.speech.ready {
                Button("Stop, Transcribe & Summarize") { Task { await model.stopRecording(summarize: true) } }
            }
        } else {
            Button("Start Recording") { Task { await start() } }
                .disabled(!model.isReady || status != nil || !model.capabilities.available)
                .help(model.quickRecordingSources)
        }

        Divider()

        Button("Open Stillnote") { showMainWindow() }
        Button("Settings…") {
            NSApp.activate()
            openSettings()
        }
        .keyboardShortcut(",")
        .disabled(!model.isReady)

        if let message = model.alertMessage {
            Text("⚠︎ \(message)")
            Text("Open Stillnote to review")
        } else if status == .recording, let warning = model.recorder.systemAudioWarning {
            Text("⚠︎ " + warning)
        } else if let error = model.startupError {
            Text(error)
        } else if status == nil, !model.capabilities.available, let reason = model.capabilities.reason {
            Text(reason)
        }

        Divider()

        Button("Quit Stillnote") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    // A failure sets `alertMessage`, which this menu and its icon show without raising a window.
    private func start() async {
        await model.refreshEnvironment()
        await model.startQuickRecording()
    }

    private func showMainWindow() {
        NSApp.activate()
        openWindow(id: StillnoteApp.mainWindowID)
    }
}
