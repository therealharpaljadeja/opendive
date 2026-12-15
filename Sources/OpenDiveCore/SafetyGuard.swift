import Foundation

/// Evaluates whether an ActionCommand could be destructive (e.g. deleting files, sending messages,
/// quitting apps, or running destructive shortcuts) so OpenDive can pause for user confirmation.
public enum SafetyGuard {
    public struct Verdict: Sendable, Equatable {
        public let requiresConfirmation: Bool
        public let reason: String?

        public static let safe = Verdict(requiresConfirmation: false, reason: nil)
    }

    private static let destructiveTextPatterns: [String] = [
        "rm -rf", "sudo rm", "drop table", "delete from", "format ", "shutdown", "reboot"
    ]

    public static func evaluate(_ action: ActionCommand, enabled: Bool) -> Verdict {
        guard enabled else { return .safe }

        switch action {
        case .pressKey(let key, let mods):
            let lowerKey = key.lowercased()
            let lowerMods = Set(mods.map { $0.lowercased() })
            if lowerMods.contains("cmd") && (lowerKey == "delete" || lowerKey == "backspace") {
                return Verdict(requiresConfirmation: true, reason: "Move to Trash (Cmd+Delete)")
            }
            if lowerMods.contains("cmd") && lowerMods.contains("shift") && (lowerKey == "delete" || lowerKey == "backspace") {
                return Verdict(requiresConfirmation: true, reason: "Empty Trash (Cmd+Shift+Delete)")
            }
            if lowerMods.contains("cmd") && lowerKey == "q" {
                return Verdict(requiresConfirmation: true, reason: "Quit application (Cmd+Q)")
            }
            if lowerMods.contains("cmd") && lowerKey == "return" {
                return Verdict(requiresConfirmation: true, reason: "Send / Submit (Cmd+Return)")
            }
            return .safe

        case .typeText(let text):
            let lower = text.lowercased()
            for pattern in destructiveTextPatterns {
                if lower.contains(pattern) {
                    return Verdict(requiresConfirmation: true, reason: "Potentially destructive command: \"\(pattern)\"")
                }
            }
            return .safe

        default:
            return .safe
        }
    }
}
