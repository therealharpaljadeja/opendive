import Foundation

/// Stores the Fireworks Nexus API key in a user-only (0600) file at `~/.config/opendive/api_key`
/// with optional `FIREWORKS_API_KEY` environment override — no macOS Keychain prompts.
public enum KeychainStore {
    private static var keyFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/opendive/api_key")
    }

    public static func loadAPIKey() -> String? {
        if let env = ProcessInfo.processInfo.environment["FIREWORKS_API_KEY"], !env.isEmpty {
            return env
        }
        guard let raw = try? String(contentsOf: keyFileURL, encoding: .utf8) else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    @discardableResult
    public static func saveAPIKey(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let fm = FileManager.default
        if trimmed.isEmpty {
            try? fm.removeItem(at: keyFileURL)
            return true
        }
        let dir = keyFileURL.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try trimmed.write(to: keyFileURL, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyFileURL.path)
            return true
        } catch {
            return false
        }
    }
}
