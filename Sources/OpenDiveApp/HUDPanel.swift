import SwiftUI
import AppKit
import OpenDiveCore

private final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Minimal monochrome floating HUD pill with Intern typography.
/// Generous transparent padding ensures the soft drop shadow is never clipped by the window edge.
@MainActor
public final class HUDPanelController {
    private let panel: KeyablePanel
    private let orchestrator: AgentOrchestrator

    public init(orchestrator: AgentOrchestrator) {
        self.orchestrator = orchestrator

        let hudView = HUDPillView(orchestrator: orchestrator)
        let hosting = NSHostingView(rootView: hudView)

        let width: CGFloat = 600
        let height: CGFloat = 168
        let screen = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = CGPoint(
            x: screen.midX - width / 2,
            y: screen.minY + 14
        )

        let p = KeyablePanel(
            contentRect: CGRect(origin: origin, size: CGSize(width: width, height: height)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = .floating
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.isMovableByWindowBackground = true
        p.becomesKeyOnlyIfNeeded = false
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.sharingType = .readOnly
        p.contentView = hosting
        self.panel = p
    }

    public func show() {
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    public func toggle() {
        if panel.isVisible {
            panel.orderOut(nil)
        } else {
            panel.orderFrontRegardless()
            panel.makeKey()
        }
    }
}

struct HUDPillView: View {
    @ObservedObject var orchestrator: AgentOrchestrator
    @State private var inputText: String = ""
    @State private var showSettings: Bool = false

    var body: some View {
        VStack(spacing: 8) {
            if let confirm = orchestrator.pendingConfirmation {
                confirmationBanner(reason: confirm.reason)
            }

            HStack(spacing: 10) {
                // Mic / live waveform button
                Button {
                    orchestrator.toggleVoice()
                } label: {
                    ZStack {
                        Circle()
                            .fill(orchestrator.isVoiceActive ? Color.white : Color(white: 0.16))
                            .frame(width: 32, height: 32)
                        if orchestrator.isVoiceActive {
                            MiniWaveform(level: orchestrator.audioLevel)
                        } else {
                            Image(systemName: "mic.fill")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(.white.opacity(0.9))
                        }
                    }
                }
                .buttonStyle(.plain)
                .help("Toggle Voice")

                // Main input / crisp live transcript area
                if orchestrator.isVoiceActive && inputText.isEmpty {
                    Text(orchestrator.liveTranscript.isEmpty ? "Listening..." : orchestrator.liveTranscript)
                        .font(.custom("Intern-Regular", size: 13.5))
                        .foregroundColor(orchestrator.liveTranscript.isEmpty ? Color(white: 0.5) : .white)
                        .lineLimit(1)
                        .truncationMode(.head)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    TextField("Talk or type...", text: $inputText)
                        .textFieldStyle(.plain)
                        .font(.custom("Intern-Regular", size: 13.5))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .onSubmit {
                            let cmd = inputText
                            inputText = ""
                            orchestrator.submitCommand(cmd)
                        }
                }

                // Compact status / latency pill
                statusPill

                // Stop button when busy
                if isBusy {
                    Button {
                        orchestrator.emergencyStop()
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(.black)
                            .frame(width: 24, height: 24)
                            .background(Circle().fill(Color.white))
                    }
                    .buttonStyle(.plain)
                    .help("Stop (Esc twice)")
                }

                // Settings button
                Button {
                    showSettings.toggle()
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(Color(white: 0.6))
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showSettings, arrowEdge: .top) {
                    SettingsView(orchestrator: orchestrator)
                }
            }
            .padding(.leading, 8)
            .padding(.trailing, 12)
            .padding(.vertical, 8)
            .frame(width: 520)
            .background(
                Capsule()
                    .fill(Color(white: 0.07))
                    .overlay(
                        Capsule()
                            .stroke(Color.white.opacity(0.12), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.38), radius: 14, y: 6)
            )
        }
        // Generous transparent padding so the soft drop shadow never clips against the NSPanel bounds
        .padding(.horizontal, 32)
        .padding(.bottom, 26)
        .padding(.top, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }

    private var isBusy: Bool {
        switch orchestrator.phase {
        case .thinking, .acting, .awaitingConfirmation: return true
        default: return false
        }
    }

    @ViewBuilder
    private var statusPill: some View {
        HStack(spacing: 5) {
            if isBusy {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.75)
                    .colorScheme(.dark)
            }
            Text(statusText)
                .font(.custom("Intern-Medium", size: 11))
                .foregroundColor(statusColor)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            Capsule()
                .fill(Color.white.opacity(0.06))
        )
        .frame(maxWidth: 165, alignment: .trailing)
    }

    private var statusColor: Color {
        if case .error = orchestrator.phase {
            return Color.white.opacity(0.9)
        }
        return Color(white: 0.65)
    }

    private var statusText: String {
        switch orchestrator.phase {
        case .idle:
            if let ms = orchestrator.lastMetrics.firstActionMs ?? orchestrator.lastMetrics.ttftMs {
                return "\(Int(ms)) ms"
            }
            return "⌃Space"
        case .listening:
            return orchestrator.config.sttProvider == .appleSpeech ? "Apple" : "Live"
        case .thinking:
            return "Nexus"
        case .acting(let desc):
            return desc
        case .awaitingConfirmation:
            return "Confirm"
        case .userTookOver:
            return "Paused"
        case .error(let msg):
            return msg
        }
    }

    private func confirmationBanner(reason: String) -> some View {
        HStack(spacing: 10) {
            Text(reason)
                .font(.custom("Intern-Medium", size: 12))
                .foregroundColor(.white)
                .lineLimit(1)
            Spacer()
            Button("Allow") {
                orchestrator.resolveConfirmation(approved: true)
            }
            .buttonStyle(.plain)
            .font(.custom("Intern-SemiBold", size: 11))
            .foregroundColor(.black)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.white))

            Button("Cancel") {
                orchestrator.resolveConfirmation(approved: false)
            }
            .buttonStyle(.plain)
            .font(.custom("Intern-Medium", size: 11))
            .foregroundColor(Color(white: 0.7))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .frame(width: 520)
        .background(
            Capsule()
                .fill(Color(white: 0.11))
                .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
                .shadow(color: .black.opacity(0.3), radius: 10, y: 4)
        )
    }
}

struct MiniWaveform: View {
    let level: Float
    private let multipliers: [CGFloat] = [0.45, 0.9, 1.0, 0.7]

    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(0..<multipliers.count, id: \.self) { idx in
                let h = max(3.5, min(15, 3.5 + CGFloat(level) * 13 * multipliers[idx]))
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.black)
                    .frame(width: 2.5, height: h)
                    .animation(.easeOut(duration: 0.08), value: level)
            }
        }
    }
}
