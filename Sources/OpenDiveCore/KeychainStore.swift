import Foundation

/// Stores API keys in user-only (0600) files under `~/.config/opendive/`
/// with optional environment variable overrides — zero macOS Keychain prompts.
public enum KeychainStore {
    private static var configDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/opendive")
    }

    private static var keyFileURL: URL { configDir.appendingPathComponent("api_key") }
    private static var sttKeyFileURL: URL { configDir.appendingPathComponent("stt_api_key") }

    public static func loadAPIKey() -> String? {
        if let env = ProcessInfo.processInfo.environment["FIREWORKS_API_KEY"], !env.isEmpty {
            return env
        }
        return readFile(keyFileURL)
    }

    @discardableResult
    public static func saveAPIKey(_ key: String) -> Bool {
        writeFile(key, to: keyFileURL)
    }

    public static func loadSTTAPIKey(for provider: STTProvider) -> String? {
        let envNames: [String]
        switch provider {
        case .deepgram: envNames = ["DEEPGRAM_API_KEY"]
        case .groqWhisper: envNames = ["GROQ_API_KEY"]
        case .openAIWhisper: envNames = ["OPENAI_API_KEY"]
        case .appleSpeech: return nil
        }
        for name in envNames {
            if let env = ProcessInfo.processInfo.environment[name], !env.isEmpty {
                return env
            }
        }
        return readFile(sttKeyFileURL)
    }

    @discardableResult
    public static func saveSTTAPIKey(_ key: String) -> Bool {
        writeFile(key, to: sttKeyFileURL)
    }

    private static func readFile(_ url: URL) -> String? {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func writeFile(_ value: String, to url: URL) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let fm = FileManager.default
        if trimmed.isEmpty {
            try? fm.removeItem(at: url)
            return true
        }
        do {
            try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
            try trimmed.write(to: url, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return true
        } catch {
            return false
        }
    }
}
