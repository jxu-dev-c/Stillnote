import StillnoteCore
import SwiftUI

/// Setup is an alternate main-window surface, not a second library or a modal
/// wizard. All choices use the same bindings and jobs as Settings.
struct OnboardingView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AccessibilityFocusState private var headingFocused: Bool
    let step: SetupStep
    @Binding var sheet: RootSheet?
    @State private var editingFromReview = false
    @State private var permissions: CapturePermissions?
    @State private var requesting = false
    @State private var requested = false

    private var index: Int { SetupStep.allCases.firstIndex(of: step) ?? 0 }
    private var provider: SummaryProvider { model.settings.summary.provider }
    private var agent: AgentAvailability? { model.agents.first { $0.provider == provider } }

    var body: some View {
        HStack(spacing: 54) {
            MeetingPreview(step: step, systemAudio: model.settings.includeSystemAudio)
                .frame(width: 406)
            VStack(alignment: .leading, spacing: 22) {
                progress
                ScrollView {
                    page
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(2)
                }
                .scrollBounceBehavior(.basedOnSize)
                .id(step)
                .transition(.opacity.combined(with: .offset(y: 9)))
                navigation
            }
            .padding(.vertical, 16)
            .frame(width: 420)
        }
        .frame(height: 528)
        .animation(reduceMotion ? nil : .smooth(duration: 0.32), value: step)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DS.windowSolid.ignoresSafeArea())
        .foregroundStyle(DS.text)
        .onChange(of: step, initial: true) {
            headingFocused = true
            checkPermissions()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            checkPermissions()
        }
    }

    private var progress: some View {
        HStack(spacing: 5) {
            ForEach(SetupStep.allCases, id: \.self) { item in
                Capsule()
                    .fill(item == step ? DS.accent : DS.track)
                    .frame(width: item == step ? 24 : 6, height: 6)
            }
            .accessibilityHidden(true)
            Text("Step \(index + 1) of \(SetupStep.allCases.count)")
                .font(SettingsMetrics.captionFont)
                .foregroundStyle(DS.text2)
                .padding(.leading, 6)
            Spacer()
            if step != .review {
                Button("Skip Setup") { model.showSetup(nil) }
                    .buttonStyle(.settingsLink)
                    .keyboardShortcut(.cancelAction)
                    .help("Your choices will be saved. You can finish setup later from the Help menu.")
            }
        }
        .frame(height: 28)
    }

    @ViewBuilder private var page: some View {
        VStack(alignment: .leading, spacing: 20) {
            switch step {
            case .welcome:
                heading("Welcome to Stillnote", "Kai and Mia are planning a team offsite. Open Summary on the left to see who’s buying the tickets.")
                steps
            case .record:
                heading("What gets recorded?", "Stillnote records your mic. When you start a recording, you can choose to record your screen too.")
                recording
            case .transcribe:
                heading("Transcribe on your Mac", "Download the speech model once to see who said what, even offline. Your audio stays on your Mac.")
                transcription
            case .summary:
                heading("Summaries are optional", "When you ask for a summary or title, Stillnote sends the meeting text to \(provider.label) without a second prompt.")
                summaries
            case .review:
                heading("Review your setup", "Click a row to change it. You can come back anytime from Help → Set Up Stillnote…")
                steps
                HStack {
                    Button("New Recording…") { sheet = .record }
                    Button("Import Audio…") { sheet = .importAudio }
                }
                .buttonStyle(.settings)
            }
        }
    }

    private func heading(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title)
                .font(StillnoteTheme.detailTitleFont)
                .letterSpacing(-0.03, size: 32)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($headingFocused)
            Text(detail)
                .font(StillnoteTheme.detailSupportingFont)
                .foregroundStyle(DS.text2)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var navigation: some View {
        HStack {
            if index > 0, !editingFromReview {
                Button {
                    model.showSetup(SetupStep.allCases[index - 1])
                } label: {
                    HStack(spacing: 4) {
                        Icon(.previous, size: 14)
                        Text("Back")
                    }
                }
                .buttonStyle(.settingsLink)
            }
            Spacer()
            Button {
                if editingFromReview {
                    editingFromReview = false
                    model.showSetup(.review)
                } else {
                    model.showSetup(step == .review ? nil : SetupStep.allCases[index + 1])
                }
            } label: {
                HStack(spacing: 7) {
                    Text(nextTitle)
                    Icon(step == .review || editingFromReview ? .check : .next, size: 15, lineWidth: 2.3)
                }
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 19)
                .frame(minWidth: 126, minHeight: 38)
                .background(DS.selection, in: .capsule)
                .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.defaultAction)
        }
    }

    private var nextTitle: String {
        if editingFromReview { return "Done" }
        switch step {
        case .welcome: return "Get Started"
        case .review: return "Open Library"
        default: return "Continue"
        }
    }

    // MARK: - Welcome and review

    private var steps: some View {
        SettingsCard {
            shortcut(.record, .record, "Record", "Choose what to record on calls.",
                     permissions?.granted == true
                     ? (model.settings.includeSystemAudio ? "Microphone and system audio" : "Microphone only")
                     : "Recording access needed")
            shortcut(.transcribe, .transcribe, "Transcribe", "Read the conversation without uploading the audio.", speechState)
            shortcut(.summary, .summarize, "Summarize", "Use AI to pull out decisions and next steps.", agentState)
        }
    }

    private func shortcut(_ target: SetupStep, _ page: SettingsPage, _ title: String, _ detail: String,
                          _ status: String) -> some View {
        Button {
            editingFromReview = step == .review
            model.showSetup(target)
        } label: {
            HStack(spacing: 13) {
                Icon(page.icon, size: 18, lineWidth: 2)
                    .foregroundStyle(.white)
                    .frame(width: 31, height: 31)
                    .background(LinearGradient(colors: page.tile, startPoint: .top, endPoint: .bottom),
                                in: .rect(cornerRadius: 9, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 14, weight: .semibold))
                    SettingsCaption(step == .review ? status : detail)
                }
                Spacer()
                Icon(.next, size: 15).foregroundStyle(DS.text3)
            }
            .padding(16)
            .contentShape(.rect)
            .hoverFill(.rect(cornerRadius: 12), color: DS.settingsHover)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Recording

    private var recording: some View {
        VStack(spacing: 12) {
            SettingsCard {
                SettingsRow("Include system audio", caption: model.settings.includeSystemAudio
                            ? "Record callers and notification sounds, too."
                            : "With headphones, you’ll record only your side of the call.") {
                    recordingSwitch("Include system audio", model.setting(\.includeSystemAudio))
                }
                SettingsRow("Offer to record", caption: "Show a reminder when a call uses your mic.") {
                    recordingSwitch("Offer to record", model.setting(\.meetingReminders.enabled))
                }
            }
            SettingsCard {
                SettingsRow("Recording access", caption: permissionDetail) {
                    if permissions?.granted == true {
                        SettingsBadge(text: "Allowed", tone: .ok)
                    } else if requesting {
                        ProgressView().controlSize(.small)
                    } else if needsSettings {
                        Button("Open Settings") { openPrivacySettings() }.buttonStyle(.settings)
                    } else {
                        Button("Allow Access") {
                            requesting = true
                            Task {
                                permissions = await CaptureDeviceCatalog.requestPermissions()
                                requested = true
                                requesting = false
                            }
                        }
                        .buttonStyle(.settings)
                    }
                }
            }
        }
    }

    /// AppKit desaturates the native switch when the window loses focus, including
    /// during a permission prompt. Keep the on-state blue without replacing the control.
    private func recordingSwitch(_ title: String, _ isOn: Binding<Bool>) -> some View {
        SettingsSwitch(title, isOn: isOn)
            .background(isOn.wrappedValue ? DS.accent : .clear, in: .capsule)
    }

    private var needsSettings: Bool {
        requested || permissions?.microphone == .denied || permissions?.microphone == .restricted
    }

    private var permissionDetail: String {
        if permissions?.granted == true { return "Stillnote can record your mic and audio from other apps." }
        if needsSettings {
            return permissions?.microphone == .authorized
                ? "Turn on Screen & System Audio Recording for Stillnote. You may need to reopen the app."
                : "Turn on Microphone for Stillnote in Privacy & Security, then come back here."
        }
        return "Even for mic-only recordings, macOS requires access to Microphone and Screen & System Audio Recording."
    }

    private func checkPermissions() {
        guard step == .record || step == .review else { return }
        permissions = CaptureDeviceCatalog.permissions()
    }

    private func openPrivacySettings() {
        let pane = permissions?.microphone == .authorized ? "ScreenCapture" : "Microphone"
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Transcription and summaries

    private var speechState: String {
        let speech = model.speech
        if speech == .unknown { return "Checking your speech model…" }
        if speech.installing { return "Downloading · \(Int(speech.progress))%" }
        if !speech.runtimeReady { return "Reinstall Stillnote to repair the speech engine." }
        if speech.error != nil { return "The download failed. Open Transcribe to try again." }
        return speech.ready ? "\(speech.modelName) is ready on this Mac." : "Download the speech model to get transcripts."
    }

    private var transcription: some View {
        let speech = model.speech
        return VStack(spacing: 12) {
            SettingsCard {
                SettingsRow(speech.modelName, caption: speech.installing || speech == .unknown
                            ? speechState : "\(speech.downloadMegabytes.formatted()) MB · runs locally") {
                    if speech == .unknown {
                        ProgressView().controlSize(.small)
                    } else if speech.installing {
                        ProgressView(value: speech.progress, total: 100).frame(width: 114)
                    } else if !speech.runtimeReady {
                        checkAgain
                    } else if speech.error != nil || !speech.modelInstalled {
                        Button(speech.error == nil ? "Download" : "Try Again") {
                            Task { await model.installModel() }
                        }
                        .buttonStyle(.settings)
                    } else {
                        SettingsBadge(text: "Ready", tone: .ok)
                    }
                }
                if let error = speech.error {
                    SettingsNotice(text: error).padding(12)
                } else if speech != .unknown, !speech.runtimeReady {
                    SettingsNotice(text: SpeechWorkerLocator.repairMessage).padding(12)
                } else if speech.installing {
                    SettingsCaption("You can finish setup while the model downloads.").padding(12)
                }
            }
            SettingsCard {
                SettingsRow("Language") {
                    Picker("Language", selection: model.setting(\.transcription.language)) {
                        ForEach(transcriptionLanguages, id: \.code) { Text($0.name).tag($0.code) }
                    }
                    .labelsHidden().fixedSize()
                }
                SettingsRow("Mode", caption: modeDescription) {
                    Picker("Mode", selection: model.setting(\.transcription.mode)) {
                        ForEach(TranscriptionMode.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .labelsHidden().fixedSize()
                }
            }
        }
    }

    private var modeDescription: String {
        switch model.settings.transcription.mode {
        case .quality: "Uses more memory to better recognize words and speakers."
        case .balanced: "Uses less memory. A few words may come out differently."
        case .lowMemory: "Uses the least memory. Check the transcript and speaker labels for mistakes."
        }
    }

    private var agentState: String {
        guard let agent else { return "Checking \(provider.label)…" }
        return agent.installed ? "\(provider.label) CLI installed" : "\(provider.label) CLI not found"
    }

    private var summaries: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsCard {
                SettingsRow("Provider") {
                    Picker("Provider", selection: Binding(get: { provider }, set: model.selectSummaryProvider)) {
                        ForEach(SummaryProvider.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize()
                }
                SettingsRow(agentState, caption: agent?.installed == true
                            ? "Open Terminal, run \(provider.command), and sign in if prompted."
                            : "Follow the guide below to install \(provider.command) and sign in. Then check again.") {
                    checkAgain
                }
            }
            Link(destination: provider == .codex
                 ? URL(string: "https://developers.openai.com/codex/cli/")!
                 : URL(string: "https://code.claude.com/docs/en/quickstart")!) {
                HStack(spacing: 4) {
                    Text("\(provider.label) setup guide")
                    Icon(.arrowOut, size: 13)
                }
            }
            .buttonStyle(.settingsLink)
            SettingsCaption("You can record and transcribe without signing in. Set up summaries later in Settings → Summarize.")
        }
    }

    private var checkAgain: some View {
        Button("Check Again") { Task { await model.refreshEnvironment() } }
            .buttonStyle(.settings)
    }
}
