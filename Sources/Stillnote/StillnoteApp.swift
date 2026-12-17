import StillnoteCore
import SwiftUI

@main
struct StillnoteApp: App {
    init() {
        // `Stillnote --diagnose` reports where the app resolved its data, model, and
        // MOSS runtime paths, which is the fastest way to check a fresh install.
        if CommandLine.arguments.contains("--diagnose") {
            print(Diagnostics.report())
            exit(0)
        }
    }

    /// A single main window, so the menu bar's Open Stillnote brings it forward rather than
    /// opening another. The menu bar extra keeps the app running once it is closed.
    static let mainWindowID = "main"

    @Environment(\.openWindow) private var openWindow
    @State private var model = AppModel()
    @State private var sheet: RootSheet?

    var body: some Scene {
        Window("Stillnote", id: Self.mainWindowID) {
            RootView(sheet: $sheet)
                .environment(model)
                .task { await model.load() }
                // The sidebar, the 300-point meeting list, and a readable meeting.
                .frame(minWidth: 1040, minHeight: 600)
        }
        .defaultSize(width: 1400, height: 860)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Recording…") { sheet = .record }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(!model.isReady || model.isRecording)
                Button("Import Audio…") { sheet = .importAudio }
                    .keyboardShortcut("o", modifiers: .command)
                    .disabled(!model.isReady)
            }
            CommandGroup(replacing: .help) {
                Button("Set Up Stillnote…") {
                    if model.setupStep == nil { model.showSetup(.welcome) }
                    openWindow(id: Self.mainWindowID)
                }
                .disabled(!model.isReady || model.isRecording || sheet != nil)
                Divider()
                Link("MOSS speech model", destination: URL(string: "https://huggingface.co/OpenMOSS-Team/MOSS-Transcribe-Diarize")!)
            }
        }

        MenuBarExtra {
            MenuBarMenu()
                .environment(model)
        } label: {
            MenuBarLabel()
                .environment(model)
        }
        #if STILLNOTE_LIVE_ACTIVITIES
        .onChange(of: model.recordingMenuStatus, initial: true) {
            if #available(macOS 27.3, *) {
                RecordingActivityController.shared.sync(model)
            }
        }
        #endif

        Settings {
            Group {
                if model.isReady {
                    SettingsView()
                } else {
                    Text("Your library is still opening. Return to the main window for status.")
                        .padding()
                        .frame(width: 420)
                }
            }
                .environment(model)
        }
        // The settings rail draws under the window controls, as the main window's sidebar does.
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
    }
}

enum RootSheet: String, Identifiable {
    case record, importAudio
    var id: String { rawValue }
}
