import SwiftUI
import AppKit
import OpenDiveCore

private final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Minimal black/white/grey floating Skydive HUD pill with Intern typography.
/// Excluded from OpenDive's own ScreenCaptureKit filter so it never obscures the desktop for Nexus.
@MainActor
public final class HUDPanelController {
    private let panel: KeyablePanel
    private let orchestrator: AgentOrchestrator

    public init(orchestrator: AgentOrchestrator) {
        self.orchestrator = orchestrator

        let hudView = HUDPillView(orchestrator: orchestrator)
        let hosting = NSHostingView(rootView: hudView)

        let width: CGFloat = 520
        let height: CGFloat = 112
        let screen = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = CGPoint(
            x: screen.midX - width / 2,
            y: screen.minY + 36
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
                // Voice toggle / live waveform button
                Button {
                    orchestrator.toggleVoice()
                } label: {
                    ZStack {
                        Circle()
                            .fill(orchestrator.isVoiceActive ? Color.white : Color.white.opacity(0.10))
                            .frame(width: 34, height: 34)
                        if orchestrator.isVoiceActive {
                            MiniWaveform(level: orchestrator.audioLevel)
                        } else {
                            Image(systemName: "mic.fill")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(.white)
                        }
                    }
                }
                .buttonStyle(.plain)
                .help("Toggle Voice (or press Ctrl+Space)")

                // Seamless voice transcript / text input field
                TextField(
                    orchestrator.isVoiceActive ? (orchestrator.liveTranscript.isEmpty ? "Listening..." : orchestrator.liveTranscript) : "Talk or type...",
                    text: $inputText
                )
                .textFieldStyle(.plain)
                .font(.custom("Intern-Regular", size: 14))
                .foregroundColor(.white)
                .onSubmit {
                    let cmd = inputText
                    inputText = ""
                    orchestrator.submitCommand(cmd)
                }

                // Compact status + latency badge
                statusBadge

                // Stop button (also double-Esc)
                if isBusy {
                    Button {
                        orchestrator.emergencyStop()
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.black)
                            .frame(width: 24, height: 24)
                            .background(Circle().fill(Color.white))
                    }
                    .buttonStyle(.plain)
                    .help("Stop immediately (Esc twice)")
                }

                // Settings popover button
                Button {
                    showSettings.toggle()
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.white.opacity(0.65))
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showSettings, arrowEdge: .top) {
                    SettingsView(orchestrator: orchestrator)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                Capsule()
                    .fill(Color(white: 0.08).opacity(0.95))
                    .overlay(
                        Capsule()
                            .stroke(Color.white.opacity(0.14), lineWidth: 1)
                    )
            )
            .shadow(color: .black.opacity(0.45), radius: 18, y: 8)
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }

    private var isBusy: Bool {
        switch orchestrator.phase {
        case .thinking, .acting, .awaitingConfirmation: return true
        default: return false
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        HStack(spacing: 5) {
            if isBusy {
                ProgressView()
                    .controlSize(.mini)
                    .colorScheme(.dark)
            }
            Text(statusText)
                .font(.custom("Intern-Medium", size: 11))
                .foregroundColor(.white.opacity(0.65))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 145, alignment: .trailing)
        }
    }

    private var statusText: String {
        switch orchestrator.phase {
        case .idle:
            if let ms = orchestrator.lastMetrics.firstActionMs ?? orchestrator.lastMetrics.ttftMs {
                return "\(Int(ms))ms"
            }
            return "⌃Space"
        case .listening:
            return "Listening"
        case .thinking:
            return "Nexus..."
        case .acting(let desc):
            return desc
        case .awaitingConfirmation:
            return "Confirm"
        case .userTookOver:
            return "You took over"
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
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.white))

            Button("Cancel") {
                orchestrator.resolveConfirmation(approved: false)
            }
            .buttonStyle(.plain)
            .font(.custom("Intern-Medium", size: 11))
            .foregroundColor(.white.opacity(0.7))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(
            Capsule()
                .fill(Color(white: 0.14).opacity(0.96))
                .overlay(Capsule().stroke(Color.white.opacity(0.22), lineWidth: 1))
        )
    }
}

struct MiniWaveform: View {
    let level: Float
    private let multipliers: [CGFloat] = [0.45, 0.9, 1.0, 0.7]

    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(0..<multipliers.count, id: \.self) { idx in
                let h = max(4, min(16, 4 + CGFloat(level) * 14 * multipliers[idx]))
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.black)
                    .frame(width: 2.5, height: h)
                    .animation(.easeOut(duration: 0.08), value: level)
            }
        }
    }
}
