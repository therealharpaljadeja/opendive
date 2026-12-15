import Foundation
import CoreGraphics

public enum MouseSpeed: String, Codable, CaseIterable, Sendable {
    case slow
    case normal
    case fast
    case instant

    public var label: String {
        switch self {
        case .slow: return "Slow"
        case .normal: return "Normal"
        case .fast: return "Fast"
        case .instant: return "Instant"
        }
    }

    public var moveDuration: TimeInterval {
        switch self {
        case .slow: return 0.28
        case .normal: return 0.12
        case .fast: return 0.04
        case .instant: return 0.0
        }
    }
}

public enum ReasoningEffort: String, Codable, CaseIterable, Sendable {
    case none
    case low
    case medium

    public var label: String {
        switch self {
        case .none: return "None (Fastest)"
        case .low: return "Low"
        case .medium: return "Medium"
        }
    }
}

public enum STTProvider: String, Codable, CaseIterable, Sendable {
    case deepgram
    case groqWhisper
    case openAIWhisper
    case appleSpeech

    public var label: String {
        switch self {
        case .deepgram: return "Deepgram Nova-3 (Live)"
        case .groqWhisper: return "Groq Whisper v3 Turbo"
        case .openAIWhisper: return "OpenAI Transcribe"
        case .appleSpeech: return "Apple Speech (Built-in)"
        }
    }

    public var needsAPIKey: Bool {
        self != .appleSpeech
    }

    public var keyPlaceholder: String {
        switch self {
        case .deepgram: return "Deepgram API key"
        case .groqWhisper: return "gsk_..."
        case .openAIWhisper: return "sk-..."
        case .appleSpeech: return ""
        }
    }
}

public struct OpenDiveConfig: Codable, Sendable, Equatable {
    public var baseURL: String
    public var model: String
    public var reasoningEffort: ReasoningEffort
    public var mouseSpeed: MouseSpeed
    public var sttProvider: STTProvider
    public var customInstructions: String
    public var confirmDestructiveActions: Bool
    public var captureMaxWidth: Int
    public var jpegQuality: Double
    public var silenceEndpointSeconds: Double
    public var maxStepsPerTurn: Int

    public static let `default` = OpenDiveConfig(
        baseURL: "https://api.fireworks.ai/inference/v1",
        model: "auto",
        reasoningEffort: .none,
        mouseSpeed: .fast,
        sttProvider: .deepgram,
        customInstructions: "",
        confirmDestructiveActions: true,
        captureMaxWidth: 1024,
        jpegQuality: 0.42,
        silenceEndpointSeconds: 0.7,
        maxStepsPerTurn: 12
    )

    public init(
        baseURL: String = "https://api.fireworks.ai/inference/v1",
        model: String = "auto",
        reasoningEffort: ReasoningEffort = .none,
        mouseSpeed: MouseSpeed = .fast,
        sttProvider: STTProvider = .deepgram,
        customInstructions: String = "",
        confirmDestructiveActions: Bool = true,
        captureMaxWidth: Int = 1024,
        jpegQuality: Double = 0.42,
        silenceEndpointSeconds: Double = 0.7,
        maxStepsPerTurn: Int = 12
    ) {
        self.baseURL = baseURL
        self.model = model
        self.reasoningEffort = reasoningEffort
        self.mouseSpeed = mouseSpeed
        self.sttProvider = sttProvider
        self.customInstructions = customInstructions
        self.confirmDestructiveActions = confirmDestructiveActions
        self.captureMaxWidth = captureMaxWidth
        self.jpegQuality = jpegQuality
        self.silenceEndpointSeconds = silenceEndpointSeconds
        self.maxStepsPerTurn = maxStepsPerTurn
    }

    private static let defaultsKey = "com.harpaljadeja.opendive.config"

    public static func load() -> OpenDiveConfig {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(OpenDiveConfig.self, from: data) else {
            return .default
        }
        return decoded
    }

    public func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}

public enum AgentPhase: Equatable, Sendable {
    case idle
    case listening
    case thinking
    case acting(String)
    case awaitingConfirmation(String)
    case userTookOver
    case error(String)

    public var label: String {
        switch self {
        case .idle: return "Ready"
        case .listening: return "Listening"
        case .thinking: return "Thinking"
        case .acting(let desc): return desc
        case .awaitingConfirmation(let desc): return "Confirm: \(desc)"
        case .userTookOver: return "Paused (you took over)"
        case .error(let msg): return "Error: \(msg)"
        }
    }
}

public struct LatencyMetrics: Sendable, Equatable {
    public var sttMs: Double?
    public var captureMs: Double?
    public var axMs: Double?
    public var ttftMs: Double?
    public var firstActionMs: Double?
    public var totalMs: Double?
    public var servedModel: String?
    public var actionCount: Int

    public init(
        sttMs: Double? = nil,
        captureMs: Double? = nil,
        axMs: Double? = nil,
        ttftMs: Double? = nil,
        firstActionMs: Double? = nil,
        totalMs: Double? = nil,
        servedModel: String? = nil,
        actionCount: Int = 0
    ) {
        self.sttMs = sttMs
        self.captureMs = captureMs
        self.axMs = axMs
        self.ttftMs = ttftMs
        self.firstActionMs = firstActionMs
        self.totalMs = totalMs
        self.servedModel = servedModel
        self.actionCount = actionCount
    }
}

public enum ActionCommand: Sendable, Equatable {
    case click(x: Double, y: Double, button: String, clicks: Int)
    case move(x: Double, y: Double)
    case drag(fromX: Double, fromY: Double, toX: Double, toY: Double)
    case typeText(text: String)
    case pressKey(key: String, modifiers: [String])
    case scroll(x: Double, y: Double, deltaX: Int, deltaY: Int)
    case openApp(name: String)
    case wait(ms: Int)
    case annotate(kind: String, x: Double, y: Double, width: Double, height: Double, toX: Double?, toY: Double?, label: String?, color: String?)
    case overlayText(text: String, x: Double?, y: Double?, background: String?, foreground: String?, durationSeconds: Double)
    case clearOverlay
    case done(summary: String)

    public var shortDescription: String {
        switch self {
        case .click(let x, let y, let button, let clicks):
            let kind = clicks >= 2 ? "Double-click" : (button == "right" ? "Right-click" : "Click")
            return "\(kind) (\(Int(x)), \(Int(y)))"
        case .move(let x, let y):
            return "Move (\(Int(x)), \(Int(y)))"
        case .drag(let fx, let fy, let tx, let ty):
            return "Drag (\(Int(fx)),\(Int(fy))) -> (\(Int(tx)),\(Int(ty)))"
        case .typeText(let text):
            let preview = text.count > 24 ? String(text.prefix(24)) + "..." : text
            return "Type \"\(preview)\""
        case .pressKey(let key, let mods):
            let combo = (mods + [key]).joined(separator: "+")
            return "Key \(combo)"
        case .scroll(_, _, let dx, let dy):
            return "Scroll (\(dx), \(dy))"
        case .openApp(let name):
            return "Open \(name)"
        case .wait(let ms):
            return "Wait \(ms)ms"
        case .annotate(let kind, _, _, _, _, _, _, let label, _):
            return "Annotate \(kind)" + (label.map { ": \($0)" } ?? "")
        case .overlayText(let text, _, _, _, _, _):
            let preview = text.count > 28 ? String(text.prefix(28)) + "..." : text
            return "Show \"\(preview)\""
        case .clearOverlay:
            return "Clear overlay"
        case .done(let summary):
            return summary.isEmpty ? "Done" : summary
        }
    }
}

public struct OverlayItem: Identifiable, Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case circle(rect: CGRect, label: String?, colorHex: String)
        case box(rect: CGRect, label: String?, colorHex: String)
        case arrow(from: CGPoint, to: CGPoint, label: String?, colorHex: String)
        case clickRipple(point: CGPoint)
        case textCallout(text: String, point: CGPoint?, bgHex: String, fgHex: String)
    }

    public let id: UUID
    public let kind: Kind
    public let createdAt: Date
    public let expiresAt: Date?

    public init(id: UUID = UUID(), kind: Kind, createdAt: Date = Date(), expiresAt: Date? = nil) {
        self.id = id
        self.kind = kind
        self.createdAt = createdAt
        self.expiresAt = expiresAt
    }
}

public struct ScreenFrame: Sendable {
    public let jpegData: Data
    public let imageWidth: Int
    public let imageHeight: Int
    public let screenWidth: Double
    public let screenHeight: Double
    public let perceptualHash: UInt64
    public let capturedAt: Date

    public init(
        jpegData: Data,
        imageWidth: Int,
        imageHeight: Int,
        screenWidth: Double,
        screenHeight: Double,
        perceptualHash: UInt64,
        capturedAt: Date = Date()
    ) {
        self.jpegData = jpegData
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.screenWidth = screenWidth
        self.screenHeight = screenHeight
        self.perceptualHash = perceptualHash
        self.capturedAt = capturedAt
    }
}

public struct AXElementNode: Sendable, Codable, Equatable {
    public let role: String
    public let title: String
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int

    public init(role: String, title: String, x: Int, y: Int, width: Int, height: Int) {
        self.role = role
        self.title = title
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var centerX: Int { x + width / 2 }
    public var centerY: Int { y + height / 2 }

    public var compactLine: String {
        let cleanTitle = title.replacingOccurrences(of: "\n", with: " ").prefix(48)
        return "\(role) \"\(cleanTitle)\" @(\(centerX),\(centerY)) [\(width)x\(height)]"
    }
}
