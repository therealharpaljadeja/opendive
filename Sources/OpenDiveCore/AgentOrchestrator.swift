import Foundation
import CoreGraphics

/// Coordinates the full Skydive-style voice/text -> hot ScreenCaptureKit frame + AX tree ->
/// Fireworks Nexus SSE streaming -> incremental CGEvent execution + Overlay rendering loop.
@MainActor
public final class AgentOrchestrator: ObservableObject {
    @Published public var phase: AgentPhase = .idle
    @Published public var isVoiceActive: Bool = false
    @Published public var liveTranscript: String = ""
    @Published public var audioLevel: Float = 0.0
    @Published public var lastMetrics: LatencyMetrics = LatencyMetrics()
    @Published public var actionLog: [String] = []
    @Published public var overlayItems: [OverlayItem] = []
    @Published public var pendingConfirmation: (action: ActionCommand, reason: String)?
    @Published public var config: OpenDiveConfig

    public let captureBuffer = ScreenCaptureBuffer()
    public let speechEngine = SpeechEngine()
    public let cloudSTTEngine = CloudSTTEngine()
    public let nexusClient = NexusClient()
    public let executor = ActionExecutor()
    public let inputMonitor = InputMonitor()

    private var currentTask: Task<Void, Never>?
    private var confirmationContinuation: CheckedContinuation<Bool, Never>?
    private var conversationHistory: [ChatTurn] = []
    private var lastFrameHash: UInt64?
    private var overlayCleanupTimer: Timer?

    public init(config: OpenDiveConfig = .load()) {
        self.config = config
        self.captureBuffer.configure(maxWidth: config.captureMaxWidth, jpegQuality: config.jpegQuality)
        setupOverlayCleanup()
    }

    public func updateConfig(_ newConfig: OpenDiveConfig) {
        self.config = newConfig
        newConfig.save()
        captureBuffer.configure(maxWidth: newConfig.captureMaxWidth, jpegQuality: newConfig.jpegQuality)
    }

    public func startServices(onToggleHotkey: @escaping @Sendable () -> Void) {
        _ = inputMonitor.start(callbacks: InputMonitor.Callbacks(
            onToggleHotkey: onToggleHotkey,
            onDoubleEscapeStop: { [weak self] in
                Task { @MainActor in self?.emergencyStop() }
            },
            onUserTakeover: { [weak self] in
                Task { @MainActor in self?.handleUserTakeover() }
            }
        ))
        Task {
            try? await captureBuffer.startHotStream()
        }
    }

    public func toggleVoice() {
        if isVoiceActive {
            stopVoice()
        } else {
            startVoice()
        }
    }

    public func startVoice() {
        let callbacks = SpeechEngine.Callbacks(
            onPartialTranscript: { [weak self] text in
                Task { @MainActor in
                    self?.liveTranscript = text
                }
            },
            onFinalUtterance: { [weak self] text, sttMs in
                Task { @MainActor in
                    self?.liveTranscript = text
                    self?.submitCommand(text, sttMs: sttMs)
                }
            },
            onAudioLevel: { [weak self] level in
                Task { @MainActor in
                    self?.audioLevel = level
                }
            },
            onError: { [weak self] err in
                Task { @MainActor in
                    self?.phase = .error(err)
                }
            }
        )

        do {
            if config.sttProvider == .appleSpeech {
                let (_, axNodes) = AccessibilityTree.frontmostAppSummary(maxElements: 35, maxDepth: 4, timeBudgetSeconds: 0.04)
                let screenHints = axNodes.map(\.title).filter { $0.count >= 2 && $0.count <= 32 }
                speechEngine.configure(
                    silenceEndpointSeconds: config.silenceEndpointSeconds,
                    preferOnDevice: false,
                    contextualStrings: screenHints,
                    callbacks: callbacks
                )
                try speechEngine.startListening()
            } else {
                guard let sttKey = KeychainStore.loadSTTAPIKey(for: config.sttProvider), !sttKey.isEmpty else {
                    phase = .error("Add \(config.sttProvider.label) key in Settings")
                    return
                }
                cloudSTTEngine.configure(
                    provider: config.sttProvider,
                    apiKey: sttKey,
                    silenceEndpointSeconds: config.silenceEndpointSeconds,
                    callbacks: callbacks
                )
                try cloudSTTEngine.startListening()
            }
            liveTranscript = ""
            isVoiceActive = true
            if case .idle = phase {
                phase = .listening
            }
        } catch {
            phase = .error(error.localizedDescription)
        }
    }

    public func stopVoice() {
        speechEngine.stopListening()
        cloudSTTEngine.stopListening()
        isVoiceActive = false
        audioLevel = 0
        if case .listening = phase {
            phase = .idle
        }
    }

    public func submitCommand(_ text: String, sttMs: Double? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        guard let apiKey = KeychainStore.loadAPIKey(), !apiKey.isEmpty else {
            phase = .error("Missing Fireworks API key")
            return
        }

        // Interrupt any running turn so the user can steer mid-flight!
        currentTask?.cancel()
        resolveConfirmation(approved: false)

        let configSnapshot = self.config
        currentTask = Task { [weak self] in
            guard let self else { return }
            await self.runCommandLoop(command: trimmed, apiKey: apiKey, config: configSnapshot, sttMs: sttMs)
        }
    }

    public func emergencyStop() {
        currentTask?.cancel()
        currentTask = nil
        resolveConfirmation(approved: false)
        inputMonitor.setAgentActive(false)
        stopVoice()
        overlayItems.removeAll()
        phase = .idle
    }

    public func handleUserTakeover() {
        guard currentTask != nil else { return }
        currentTask?.cancel()
        currentTask = nil
        resolveConfirmation(approved: false)
        inputMonitor.setAgentActive(false)
        phase = .userTookOver
    }

    public func resolveConfirmation(approved: Bool) {
        pendingConfirmation = nil
        if let cont = confirmationContinuation {
            confirmationContinuation = nil
            cont.resume(returning: approved)
        }
    }

    public func clearOverlay() {
        overlayItems.removeAll()
    }

    public func resetMemory() {
        conversationHistory.removeAll()
        actionLog.removeAll()
        lastFrameHash = nil
    }

    /// Executes a single command (potentially multi-step) and returns the measured LatencyMetrics.
    @discardableResult
    public func runCommandLoop(
        command: String,
        apiKey: String,
        config: OpenDiveConfig,
        sttMs: Double? = nil
    ) async -> LatencyMetrics {
        let turnStart = CFAbsoluteTimeGetCurrent()
        var metrics = LatencyMetrics(sttMs: sttMs)
        phase = .thinking
        inputMonitor.setAgentActive(true)
        defer {
            inputMonitor.setAgentActive(false)
            if !Task.isCancelled {
                if case .userTookOver = phase {
                    // keep takeover notice
                } else if case .error = phase {
                    // keep error notice
                } else {
                    phase = isVoiceActive ? .listening : .idle
                }
            }
        }

        // Instant local fast-path (<15ms, zero network round-trip) for unambiguous OS commands
        if let fastAction = Self.matchFastPath(command) {
            await performSingleAction(fastAction, config: config)
            metrics.firstActionMs = (CFAbsoluteTimeGetCurrent() - turnStart) * 1000.0
            metrics.totalMs = metrics.firstActionMs
            metrics.actionCount = 1
            metrics.servedModel = "local-fast-path"
            self.lastMetrics = metrics
            return metrics
        }

        var stepPrompt = command
        for step in 0..<config.maxStepsPerTurn {
            if Task.isCancelled { break }

            // 1. Grab hot frame + AX tree IN PARALLEL off MainActor
            let capT0 = CFAbsoluteTimeGetCurrent()
            let captureBuf = self.captureBuffer
            async let frameTask: ScreenFrame? = try? await captureBuf.grabLatestFrame()
            async let axTask: String = Task.detached(priority: .userInitiated) {
                AccessibilityTree.formattedContext()
            }.value

            let (frame, axContext) = await (frameTask, axTask)
            let prepMs = (CFAbsoluteTimeGetCurrent() - capT0) * 1000.0
            if step == 0 {
                metrics.captureMs = prepMs
                metrics.axMs = 0
            }

            // Frame-diff check: skip resending identical pixels on follow-up steps
            var frameToSend = frame
            if step > 0, let f = frame, let prevHash = lastFrameHash,
               ScreenCaptureBuffer.hammingDistance(f.perceptualHash, prevHash) <= 1 {
                frameToSend = nil
            }
            if let f = frame {
                lastFrameHash = f.perceptualHash
            }

            // 2. Stream Nexus SSE turn and execute each tool call incrementally
            let stepTracker = StepTracker()
            do {
                let result = try await nexusClient.streamTurn(
                    apiKey: apiKey,
                    config: config,
                    userCommand: stepPrompt,
                    frame: frameToSend,
                    axContext: axContext,
                    history: conversationHistory,
                    onAction: { [weak self] cmd in
                        guard let self else { return }
                        if case .done(let summary) = cmd {
                            await MainActor.run {
                                stepTracker.sawDone = true
                                self.appendLog("Done: \(summary)")
                            }
                            return
                        }
                        await self.performSingleAction(cmd, config: config)
                        await MainActor.run {
                            stepTracker.executedDescriptions.append(cmd.shortDescription)
                        }
                    }
                )

                if step == 0 {
                    metrics.ttftMs = result.ttftMs
                    metrics.firstActionMs = result.firstActionMs
                    metrics.servedModel = result.servedModel
                }
                metrics.actionCount += result.actions.count

                // Keep compact rolling history (last 8 messages) for multi-turn steering
                conversationHistory.append(ChatTurn(role: "user", content: stepPrompt))
                let executedDescriptions = stepTracker.executedDescriptions
                let summaryText = executedDescriptions.isEmpty
                    ? (result.assistantText.isEmpty ? "No action taken." : result.assistantText)
                    : "Executed: " + executedDescriptions.joined(separator: ", ")
                conversationHistory.append(ChatTurn(role: "assistant", content: summaryText))
                if conversationHistory.count > 8 {
                    conversationHistory.removeFirst(conversationHistory.count - 8)
                }

                // Stop loop if model called done, took no actions, or only drew overlays
                let onlyVisualOrDone = result.actions.allSatisfy {
                    switch $0 {
                    case .annotate, .overlayText, .clearOverlay, .done: return true
                    default: return false
                    }
                }
                if stepTracker.sawDone || result.actions.isEmpty || onlyVisualOrDone {
                    break
                }

                // Short settle before capturing next frame for multi-step continuation
                try? await Task.sleep(for: .milliseconds(80))
                stepPrompt = "Continue fulfilling: \"\(command)\". Actions just executed: \(executedDescriptions.joined(separator: ", ")). Call `done` if finished."
            } catch {
                if !Task.isCancelled {
                    phase = .error(error.localizedDescription)
                    appendLog("Error: \(error.localizedDescription)")
                }
                break
            }
        }

        metrics.totalMs = (CFAbsoluteTimeGetCurrent() - turnStart) * 1000.0
        self.lastMetrics = metrics
        return metrics
    }

    private func performSingleAction(_ action: ActionCommand, config: OpenDiveConfig) async {
        if Task.isCancelled { return }

        let verdict = SafetyGuard.evaluate(action, enabled: config.confirmDestructiveActions)
        if verdict.requiresConfirmation {
            let reason = verdict.reason ?? action.shortDescription
            // Pause user-takeover detection so moving the mouse to click Allow/Cancel doesn't abort!
            inputMonitor.setAgentActive(false)
            phase = .awaitingConfirmation(reason)
            let approved = await withCheckedContinuation { cont in
                self.pendingConfirmation = (action, reason)
                self.confirmationContinuation = cont
            }
            guard approved else {
                appendLog("Cancelled: \(reason)")
                return
            }
            inputMonitor.setAgentActive(true)
        }

        phase = .acting(action.shortDescription)
        appendLog(action.shortDescription)

        switch action {
        case .click(let x, let y, _, _):
            addOverlayItem(OverlayItem(
                kind: .clickRipple(point: CGPoint(x: x, y: y)),
                expiresAt: Date().addingTimeInterval(0.75)
            ))
            try? await executor.execute(action, mouseSpeed: config.mouseSpeed)

        case .annotate(let kind, let x, let y, let width, let height, let toX, let toY, let label, let color):
            let hex = color ?? "#FFFFFF"
            let expires = Date().addingTimeInterval(8.0)
            switch kind.lowercased() {
            case "box":
                addOverlayItem(OverlayItem(kind: .box(rect: CGRect(x: x, y: y, width: width, height: height), label: label, colorHex: hex), expiresAt: expires))
            case "arrow":
                let dest = CGPoint(x: toX ?? (x + width), y: toY ?? (y + height))
                addOverlayItem(OverlayItem(kind: .arrow(from: CGPoint(x: x, y: y), to: dest, label: label, colorHex: hex), expiresAt: expires))
            default:
                addOverlayItem(OverlayItem(kind: .circle(rect: CGRect(x: x - width / 2, y: y - height / 2, width: width, height: height), label: label, colorHex: hex), expiresAt: expires))
            }

        case .overlayText(let text, let x, let y, let bg, let fg, let duration):
            let pt = (x != nil && y != nil) ? CGPoint(x: x!, y: y!) : nil
            addOverlayItem(OverlayItem(
                kind: .textCallout(text: text, point: pt, bgHex: bg ?? "#111111", fgHex: fg ?? "#FFFFFF"),
                expiresAt: Date().addingTimeInterval(max(1.5, min(30.0, duration)))
            ))

        case .clearOverlay:
            overlayItems.removeAll()

        default:
            try? await executor.execute(action, mouseSpeed: config.mouseSpeed)
        }
    }

    /// Zero-latency local router for unambiguous single-step OS commands.
    /// Anything requiring visual understanding or multi-step reasoning goes straight to Nexus.
    public static func matchFastPath(_ raw: String) -> ActionCommand? {
        let cleaned = raw
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!?,"))

        // Reject compound multi-step commands so Nexus handles them end-to-end
        if cleaned.contains(" and ") || cleaned.contains(" then ") || cleaned.contains(",") {
            return nil
        }

        // Direct keyboard shortcuts
        switch cleaned {
        case "new tab", "open a new tab", "open new tab":
            return .pressKey(key: "t", modifiers: ["cmd"])
        case "close tab", "close this tab":
            return .pressKey(key: "w", modifiers: ["cmd"])
        case "refresh", "reload", "refresh page", "reload page", "reload this page":
            return .pressKey(key: "r", modifiers: ["cmd"])
        case "go back", "back":
            return .pressKey(key: "[", modifiers: ["cmd"])
        case "go forward", "forward":
            return .pressKey(key: "]", modifiers: ["cmd"])
        case "copy", "copy that", "copy this":
            return .pressKey(key: "c", modifiers: ["cmd"])
        case "paste", "paste it", "paste that":
            return .pressKey(key: "v", modifiers: ["cmd"])
        case "undo", "undo that":
            return .pressKey(key: "z", modifiers: ["cmd"])
        case "redo", "redo that":
            return .pressKey(key: "z", modifiers: ["cmd", "shift"])
        case "select all":
            return .pressKey(key: "a", modifiers: ["cmd"])
        case "quit", "quit app", "close app", "close this app", "quit this app":
            return .pressKey(key: "q", modifiers: ["cmd"])
        case "hide", "hide app", "hide this app":
            return .pressKey(key: "h", modifiers: ["cmd"])
        case "minimize", "minimize window", "minimize this window":
            return .pressKey(key: "m", modifiers: ["cmd"])
        case "clear overlay", "clear annotations", "clear screen":
            return .clearOverlay
        case "scroll down", "scroll down a bit", "page down":
            let loc = CGEvent(source: nil)?.location ?? CGPoint(x: 720, y: 450)
            return .scroll(x: loc.x, y: loc.y, deltaX: 0, deltaY: -420)
        case "scroll up", "scroll up a bit", "page up":
            let loc = CGEvent(source: nil)?.location ?? CGPoint(x: 720, y: 450)
            return .scroll(x: loc.x, y: loc.y, deltaX: 0, deltaY: 420)
        default:
            break
        }

        // Direct app launch: "open safari", "launch cursor", "switch to slack"
        let prefixes = ["open ", "launch ", "switch to ", "go to "]
        for prefix in prefixes where cleaned.hasPrefix(prefix) {
            let target = String(cleaned.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            let knownApps: [String: String] = [
                "safari": "Safari",
                "chrome": "Google Chrome",
                "google chrome": "Google Chrome",
                "arc": "Arc",
                "cursor": "Cursor",
                "vscode": "Visual Studio Code",
                "vs code": "Visual Studio Code",
                "visual studio code": "Visual Studio Code",
                "terminal": "Terminal",
                "iterm": "iTerm",
                "ghostty": "Ghostty",
                "warp": "Warp",
                "finder": "Finder",
                "notes": "Notes",
                "slack": "Slack",
                "spotify": "Spotify",
                "messages": "Messages",
                "mail": "Mail",
                "calendar": "Calendar",
                "textedit": "TextEdit",
                "text edit": "TextEdit",
                "settings": "System Settings",
                "system settings": "System Settings",
                "xcode": "Xcode",
                "figma": "Figma",
                "notion": "Notion",
                "linear": "Linear",
                "discord": "Discord",
                "whatsapp": "WhatsApp",
                "zoom": "zoom.us"
            ]
            if let appName = knownApps[target] {
                return .openApp(name: appName)
            }
        }

        return nil
    }

    private func addOverlayItem(_ item: OverlayItem) {
        overlayItems.append(item)
        if overlayItems.count > 20 {
            overlayItems.removeFirst(overlayItems.count - 20)
        }
    }

    private func appendLog(_ entry: String) {
        actionLog.append(entry)
        if actionLog.count > 40 {
            actionLog.removeFirst(actionLog.count - 40)
        }
    }

    private func setupOverlayCleanup() {
        overlayCleanupTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let now = Date()
                self.overlayItems.removeAll { item in
                    if let exp = item.expiresAt { return exp <= now }
                    return false
                }
            }
        }
    }
}

@MainActor
private final class StepTracker {
    var sawDone = false
    var executedDescriptions: [String] = []
}
