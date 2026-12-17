import SwiftUI

/// An interactive, entirely illustrative meeting. No capture stream, files,
/// model, or agent are involved, including when the user tries the controls.
struct MeetingPreview: View {
    private enum Part: String, CaseIterable {
        case audio = "Audio", transcript = "Transcript", summary = "Summary"
    }

    let step: SetupStep
    let systemAudio: Bool
    @State private var part = Part.transcript
    @State private var done = false
    @State private var presented = false
    @Namespace private var selection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var tint: Color {
        switch part {
        case .audio: DS.record
        case .transcript: DS.wave
        case .summary: DS.Accent.orange.color
        }
    }

    var body: some View {
        ZStack {
            backdrop
            ZStack {
                paper.fill(DS.menuSolid.opacity(0.6))
                    .rotationEffect(.degrees(!presented ? 0 : part == .summary ? -8 : 7))
                    .offset(y: -8)
                paper.fill(tint.opacity(0.19))
                    .rotationEffect(.degrees(!presented ? 0 : part == .audio ? 7 : -6))
                    .offset(y: -4)
                notebook
                    .background(DS.menuSolid, in: paper)
                    .overlay { paper.strokeBorder(DS.menuBorder, lineWidth: 1) }
                    .shadow(color: DS.text.opacity(0.08), radius: 2, y: 2)
                    .shadow(color: tint.opacity(0.16), radius: 20, y: 14)
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .frame(width: 84, height: 84)
                    .rotationEffect(.degrees(part == .audio ? 6 : -9))
                    .scaleEffect(presented ? 1 : 0.7)
                    .offset(x: -126, y: -169)
                    .accessibilityHidden(true)
                badge
                    .scaleEffect(presented ? 1 : 0.7)
                    .opacity(presented ? 1 : 0)
                    .offset(x: 88, y: 151)
            }
            .frame(width: 306, height: 302)
            .offset(y: -16)
            tabs.frame(maxHeight: .infinity, alignment: .bottom).padding(.bottom, 28)
        }
        .animation(reduceMotion ? nil : .spring(duration: 0.46, bounce: 0.2), value: part)
        .animation(reduceMotion ? nil : .smooth, value: systemAudio)
        .animation(reduceMotion ? nil : .smooth, value: done)
        .onAppear {
            withAnimation(reduceMotion ? nil : .spring(duration: 0.63, bounce: 0.26)) { presented = true }
        }
        .onChange(of: step, initial: true) {
            switch step {
            case .welcome, .transcribe: part = .transcript
            case .record: part = .audio
            case .summary, .review: part = .summary
            }
        }
    }

    private let paper = RoundedRectangle(cornerRadius: 22, style: .continuous)

    private var backdrop: some View {
        ZStack {
            RadialGradient(colors: [tint.opacity(0.18), tint.opacity(0.035)], center: .center,
                           startRadius: 100, endRadius: 316)
            Canvas { context, size in
                for y in stride(from: 8, to: size.height, by: 16) {
                    for x in stride(from: 11, to: size.width, by: 16) {
                        let dot = CGRect(x: x, y: y, width: 1.6, height: 1.6)
                        context.fill(Path(ellipseIn: dot), with: .color(DS.text.opacity(0.095)))
                    }
                }
            }
        }
        .clipShape(.rect(cornerRadius: 28, style: .continuous))
        .accessibilityHidden(true)
    }

    private var notebook: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Kai and Mia")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(DS.text2)
                    Text("Team offsite")
                        .font(.system(size: 21, weight: .semibold))
                        .letterSpacing(-0.025, size: 21)
                }
                Spacer()
                HStack(spacing: -7) {
                    avatar("K", .purple)
                    avatar("M", .blue)
                }
            }
            if part == .audio {
                track("Microphone", .microphone, DS.record, on: true)
                track("System audio", .waveform, DS.wave, on: systemAudio)
            } else {
                SampleWave(color: DS.wave, active: true).frame(height: 48)
                Hairline()
                if part == .transcript {
                    quote("Kai", "Can we catch the 9:30 ferry?", .purple)
                    quote("Mia", "Yep. I’ll grab the tickets.", .blue)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Decision").font(SettingsMetrics.headingFont).foregroundStyle(DS.text2)
                        Text("Take the 9:30 ferry.").font(.system(size: 16, weight: .medium))
                    }
                    Button { done.toggle() } label: {
                        HStack(spacing: 9) {
                            Icon(done ? .checkCircle : .circle, size: 19)
                                .foregroundStyle(done ? DS.okInk : DS.accentInk)
                            Text("Mia: Buy the ferry tickets").strikethrough(done)
                        }
                        .font(.system(size: 14, weight: .medium))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(done ? DS.okTint : DS.iconTint, in: .rect(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(done ? "Completed" : "Not completed")
                }
            }
        }
        .padding(.horizontal, 22)
        .padding(.top, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func avatar(_ initial: String, _ accent: DS.Accent) -> some View {
        Text(initial)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(accent.ink)
            .frame(width: 31, height: 31)
            .background(accent.tint, in: Circle())
            .background(DS.menuSolid, in: Circle())
            .overlay { Circle().strokeBorder(DS.menuSolid, lineWidth: 2) }
            .accessibilityHidden(true)
    }

    private func track(_ title: String, _ icon: DesignIcon, _ color: Color, on: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Icon(icon, size: 15).foregroundStyle(on ? color : DS.text3)
                Text(title).font(SettingsMetrics.headingFont)
                if !on { Text("Off").foregroundStyle(DS.text2) }
            }
            SampleWave(color: color, active: on, phase: icon == .microphone ? 2 : 0).frame(height: 53)
        }
    }

    private func quote(_ name: String, _ line: String, _ accent: DS.Accent) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).font(SettingsMetrics.headingFont).foregroundStyle(accent.ink)
            Text(line).font(.system(size: 15))
        }
    }

    private var badge: some View {
        HStack(spacing: 7) {
            switch part {
            case .audio:
                Icon(.microphone, size: 16).foregroundStyle(DS.record)
                Text(systemAudio ? "Mic + Mac audio" : "Mic only")
            case .transcript:
                Icon(.voice, size: 16).foregroundStyle(DS.accentInk)
                Text("2 speakers")
            case .summary:
                Icon(done ? .check : .sparkle, size: 16)
                    .foregroundStyle(done ? DS.okInk : DS.Accent.orange.ink)
                Text(done ? "Completed" : "1 next step")
            }
        }
        .font(.system(size: 13, weight: .semibold))
        .padding(.horizontal, 14)
        .frame(height: 37)
        .background(DS.menuSolid, in: Capsule())
        .overlay { Capsule().strokeBorder(DS.buttonBorder, lineWidth: 0.5) }
        .shadow(color: .black.opacity(0.11), radius: 7, y: 4)
    }

    private var tabs: some View {
        HStack(spacing: 2) {
            ForEach(Part.allCases, id: \.self) { item in
                Button { part = item } label: {
                    Text(item.rawValue)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(part == item ? DS.text : DS.text2)
                        .padding(.horizontal, 14)
                        .frame(height: 29)
                        .background {
                            if part == item {
                                Capsule().fill(DS.segmentSelected)
                                    .shadow(color: .black.opacity(0.1), radius: 1, y: 1)
                                    .matchedGeometryEffect(id: "part", in: selection)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(part == item ? .isSelected : [])
            }
        }
        .padding(3)
        .background(DS.segment, in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Explore Kai and Mia’s offsite plans")
    }
}

/// Animate just this small canvas. Reduce Motion keeps a static waveform.
private struct SampleWave: View {
    let color: Color
    let active: Bool
    var phase: Double = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 24, paused: reduceMotion || !active)) { timeline in
            let time = phase + (reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate * 3)
            Canvas { context, size in
                let count = 55
                let pitch = size.width / CGFloat(count)
                for index in 0..<count {
                    let x = Double(index)
                    let envelope = 0.55 + 0.38 * sin(0.32 * x + phase + sin(time * 0.6))
                    let level = envelope * (0.65 + 0.35 * sin(x * 2.1 + time))
                    let height = active ? max(3, size.height * level) : 3
                    let bar = CGRect(x: pitch * x, y: (size.height - height) / 2, width: 3, height: height)
                    context.fill(Path(roundedRect: bar, cornerRadius: 1.5),
                                 with: .color(active ? color : DS.track))
                }
            }
        }
        .accessibilityHidden(true)
    }
}
