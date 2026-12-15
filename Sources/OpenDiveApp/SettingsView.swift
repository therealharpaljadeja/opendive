import SwiftUI
import AppKit
import OpenDiveCore

struct SettingsView: View {
    @ObservedObject var orchestrator: AgentOrchestrator
    @State private var apiKeyInput: String = KeychainStore.loadAPIKey() ?? ""
    @State private var modelInput: String = ""
    @State private var customInstructions: String = ""
    @State private var mouseSpeed: MouseSpeed = .fast
    @State private var reasoningEffort: ReasoningEffort = .low
    @State private var confirmDestructive: Bool = true
    @State private var savedFlash: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("OpenDive")
                    .font(.custom("Intern-SemiBold", size: 14))
                Spacer()
                if let served = orchestrator.lastMetrics.servedModel {
                    Text(served)
                        .font(.custom("Intern-Regular", size: 10))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }

            Divider()

            // Fireworks Nexus API Key
            VStack(alignment: .leading, spacing: 4) {
                Text("Fireworks Nexus API Key")
                    .font(.custom("Intern-Medium", size: 11))
                    .foregroundColor(.secondary)
                HStack(spacing: 6) {
                    SecureField("fw_...", text: $apiKeyInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.custom("Intern-Regular", size: 12))
                    Button("Paste") {
                        if let str = NSPasteboard.general.string(forType: .string) {
                            apiKeyInput = str.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    }
                    .font(.custom("Intern-Medium", size: 11))
                }
            }

            // Model + Reasoning Effort
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Model")
                        .font(.custom("Intern-Medium", size: 11))
                        .foregroundColor(.secondary)
                    TextField("auto", text: $modelInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.custom("Intern-Regular", size: 12))
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Reasoning")
                        .font(.custom("Intern-Medium", size: 11))
                        .foregroundColor(.secondary)
                    Picker("", selection: $reasoningEffort) {
                        ForEach(ReasoningEffort.allCases, id: \.self) { eff in
                            Text(eff.label).tag(eff)
                        }
                    }
                    .labelsHidden()
                }
            }

            // Mouse speed
            VStack(alignment: .leading, spacing: 4) {
                Text("Mouse Speed")
                    .font(.custom("Intern-Medium", size: 11))
                    .foregroundColor(.secondary)
                Picker("", selection: $mouseSpeed) {
                    ForEach(MouseSpeed.allCases, id: \.self) { speed in
                        Text(speed.label).tag(speed)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            // Custom instructions
            VStack(alignment: .leading, spacing: 4) {
                Text("Custom Instructions")
                    .font(.custom("Intern-Medium", size: 11))
                    .foregroundColor(.secondary)
                TextField("Optional rules for OpenDive...", text: $customInstructions)
                    .textFieldStyle(.roundedBorder)
                    .font(.custom("Intern-Regular", size: 12))
            }

            Toggle("Pause before destructive actions", isOn: $confirmDestructive)
                .font(.custom("Intern-Regular", size: 12))

            Divider()

            // Permissions quick-check
            HStack(spacing: 8) {
                permBadge("Screen", ok: ScreenCaptureBuffer.hasScreenRecordingPermission())
                permBadge("Accessibility", ok: AccessibilityTree.isTrusted())
                let auth = SpeechEngine.authorizationStatus()
                permBadge("Voice", ok: auth.speech == .authorized && auth.mic == .authorized)
            }

            HStack {
                Button("Reset Memory") {
                    orchestrator.resetMemory()
                }
                .font(.custom("Intern-Regular", size: 11))

                Spacer()

                Button(savedFlash ? "Saved" : "Save") {
                    KeychainStore.saveAPIKey(apiKeyInput)
                    var updated = orchestrator.config
                    updated.model = modelInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "auto" : modelInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    updated.reasoningEffort = reasoningEffort
                    updated.mouseSpeed = mouseSpeed
                    updated.customInstructions = customInstructions
                    updated.confirmDestructiveActions = confirmDestructive
                    orchestrator.updateConfig(updated)
                    savedFlash = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { savedFlash = false }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 320)
        .onAppear {
            modelInput = orchestrator.config.model
            reasoningEffort = orchestrator.config.reasoningEffort
            mouseSpeed = orchestrator.config.mouseSpeed
            customInstructions = orchestrator.config.customInstructions
            confirmDestructive = orchestrator.config.confirmDestructiveActions
        }
    }

    private func permBadge(_ title: String, ok: Bool) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(ok ? Color.primary : Color.secondary.opacity(0.35))
                .frame(width: 6, height: 6)
            Text(title)
                .font(.custom("Intern-Regular", size: 10))
                .foregroundColor(ok ? .primary : .secondary)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule().fill(Color.primary.opacity(0.06)))
    }
}
