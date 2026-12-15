import Foundation

/// Incremental SSE parser for OpenAI-compatible Chat Completions tool calls.
/// Emits each ActionCommand as soon as its tool call completes in the stream,
/// rather than waiting for the entire HTTP response to finish.
public final class SSEToolCallAssembler {
    private struct PartialCall {
        var id: String = ""
        var name: String = ""
        var arguments: String = ""
        var emitted: Bool = false
    }

    private var calls: [Int: PartialCall] = [:]
    private var orderedIndices: [Int] = []
    public private(set) var servedModel: String?
    public private(set) var assistantText: String = ""
    public private(set) var sawFirstToken: Bool = false

    public init() {}

    /// Processes a single SSE `data: ...` JSON payload and returns any newly completed ActionCommands.
    public func ingest(jsonLine: String) -> [ActionCommand] {
        let trimmed = jsonLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("data:") else { return [] }
        let body = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if body == "[DONE]" {
            return flushRemaining()
        }
        guard let data = body.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }

        if servedModel == nil, let m = obj["model"] as? String {
            servedModel = m
        }

        guard let choices = obj["choices"] as? [[String: Any]], let first = choices.first else {
            return []
        }

        var newlyCompleted: [ActionCommand] = []

        if let delta = first["delta"] as? [String: Any] {
            if let text = delta["content"] as? String, !text.isEmpty {
                sawFirstToken = true
                assistantText += text
            }
            if let reasoning = delta["reasoning_content"] as? String, !reasoning.isEmpty {
                sawFirstToken = true
            }
            if let toolCalls = delta["tool_calls"] as? [[String: Any]] {
                sawFirstToken = true
                for tc in toolCalls {
                    let index = tc["index"] as? Int ?? 0
                    // When a brand-new tool call index starts, any earlier unemitted tool call is complete!
                    if calls[index] == nil {
                        for prevIdx in orderedIndices where prevIdx < index {
                            if let cmd = emitIfReady(index: prevIdx) {
                                newlyCompleted.append(cmd)
                            }
                        }
                        calls[index] = PartialCall()
                        orderedIndices.append(index)
                    }
                    if let id = tc["id"] as? String, !id.isEmpty {
                        calls[index]?.id = id
                    }
                    if let fn = tc["function"] as? [String: Any] {
                        if let name = fn["name"] as? String, !name.isEmpty {
                            calls[index]?.name += name
                        }
                        if let args = fn["arguments"] as? String, !args.isEmpty {
                            calls[index]?.arguments += args
                        }
                    }
                }
            }
        }

        if let finishReason = first["finish_reason"] as? String, !finishReason.isEmpty {
            newlyCompleted.append(contentsOf: flushRemaining())
        }

        return newlyCompleted
    }

    public func flushRemaining() -> [ActionCommand] {
        var result: [ActionCommand] = []
        for idx in orderedIndices {
            if let cmd = emitIfReady(index: idx) {
                result.append(cmd)
            }
        }
        return result
    }

    private func emitIfReady(index: Int) -> ActionCommand? {
        guard var partial = calls[index], !partial.emitted, !partial.name.isEmpty else { return nil }
        partial.emitted = true
        calls[index] = partial
        return Self.parseAction(name: partial.name, argumentsJSON: partial.arguments)
    }

    public static func parseAction(name: String, argumentsJSON: String) -> ActionCommand? {
        let args: [String: Any]
        if argumentsJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            args = [:]
        } else if let data = argumentsJSON.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            args = parsed
        } else {
            return nil
        }

        func num(_ key: String, default fallback: Double = 0) -> Double {
            if let d = args[key] as? Double { return d }
            if let i = args[key] as? Int { return Double(i) }
            if let s = args[key] as? String, let d = Double(s) { return d }
            return fallback
        }

        func optNum(_ key: String) -> Double? {
            if let d = args[key] as? Double { return d }
            if let i = args[key] as? Int { return Double(i) }
            if let s = args[key] as? String, let d = Double(s) { return d }
            return nil
        }

        switch name {
        case "click":
            return .click(
                x: num("x"),
                y: num("y"),
                button: (args["button"] as? String) ?? "left",
                clicks: Int(num("clicks", default: 1))
            )
        case "move":
            return .move(x: num("x"), y: num("y"))
        case "drag":
            return .drag(fromX: num("from_x"), fromY: num("from_y"), toX: num("to_x"), toY: num("to_y"))
        case "type_text":
            return .typeText(text: (args["text"] as? String) ?? "")
        case "press_key":
            return .pressKey(
                key: (args["key"] as? String) ?? "",
                modifiers: (args["modifiers"] as? [String]) ?? []
            )
        case "scroll":
            return .scroll(
                x: num("x"),
                y: num("y"),
                deltaX: Int(num("delta_x", default: 0)),
                deltaY: Int(num("delta_y", default: 0))
            )
        case "open_app":
            return .openApp(name: (args["name"] as? String) ?? "")
        case "wait":
            return .wait(ms: Int(num("ms", default: 250)))
        case "annotate":
            return .annotate(
                kind: (args["kind"] as? String) ?? "circle",
                x: num("x"),
                y: num("y"),
                width: num("width", default: 80),
                height: num("height", default: 44),
                toX: optNum("to_x"),
                toY: optNum("to_y"),
                label: args["label"] as? String,
                color: args["color"] as? String
            )
        case "overlay_text":
            return .overlayText(
                text: (args["text"] as? String) ?? "",
                x: optNum("x"),
                y: optNum("y"),
                background: args["background"] as? String,
                foreground: args["foreground"] as? String,
                durationSeconds: num("duration_seconds", default: 4.5)
            )
        case "clear_overlay":
            return .clearOverlay
        case "done":
            return .done(summary: (args["summary"] as? String) ?? "")
        default:
            return nil
        }
    }
}

public struct ChatTurn: Sendable, Codable, Equatable {
    public let role: String
    public let content: String

    public init(role: String, content: String) {
        self.role = role
        self.content = content
    }
}

/// High-speed persistent SSE client for Fireworks Nexus (`https://api.fireworks.ai/inference/v1`).
public final class NexusClient: @unchecked Sendable {
    private let session: URLSession

    public struct StreamResult: Sendable {
        public let actions: [ActionCommand]
        public let assistantText: String
        public let servedModel: String?
        public let ttftMs: Double?
        public let firstActionMs: Double?
        public let totalMs: Double
    }

    public init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 60
        cfg.httpMaximumConnectionsPerHost = 4
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg)
    }

    /// Static system prompt placed first for Fireworks prompt-cache hits (up to 80% lower TTFT).
    public static let staticSystemPrompt = """
    You are OpenDive, an ultra-fast real-time macOS computer use agent (like OpenAI Skydive).
    You see a screenshot of the user's Mac desktop plus a compact list of interactive AXUIElement coordinates for the frontmost app.

    Rules for maximum speed and accuracy:
    1. ALWAYS respond with tool calls to act immediately. Do NOT write long prose.
    2. Use exact screen coordinates (in macOS logical points, matching the AX elements and screen dimensions provided).
    3. Batch obvious sequential micro-actions in one turn when safe (e.g. click a text field -> type_text -> press_key Return).
    4. When the user asks to show, highlight, point out, or teach something on screen, use `annotate` (circle/box/arrow) and/or `overlay_text` instead of clicking.
    5. When the task is complete, call `done` with a concise 3-8 word summary (and optionally `overlay_text` if the user asked a question).
    6. Never guess coordinates blindly if an AX element matches the target — use its exact @(x,y).
    """

    /// Static tool definitions (immutable prefix for Fireworks prompt caching).
    public nonisolated(unsafe) static let toolDefinitions: [[String: Any]] = [
        tool("click", "Click at macOS screen coordinates (x, y).", [
            "x": ["type": "number", "description": "Screen X in logical points"],
            "y": ["type": "number", "description": "Screen Y in logical points"],
            "button": ["type": "string", "enum": ["left", "right"], "description": "Mouse button (default left)"],
            "clicks": ["type": "integer", "description": "Click count: 1=single, 2=double (default 1)"]
        ], required: ["x", "y"]),
        tool("move", "Move the cursor to (x, y) without clicking.", [
            "x": ["type": "number"], "y": ["type": "number"]
        ], required: ["x", "y"]),
        tool("drag", "Drag from (from_x, from_y) to (to_x, to_y).", [
            "from_x": ["type": "number"], "from_y": ["type": "number"],
            "to_x": ["type": "number"], "to_y": ["type": "number"]
        ], required: ["from_x", "from_y", "to_x", "to_y"]),
        tool("type_text", "Type text into the currently focused field.", [
            "text": ["type": "string"]
        ], required: ["text"]),
        tool("press_key", "Press a keyboard key or shortcut (e.g. key='return', or key='c' with modifiers=['cmd']).", [
            "key": ["type": "string", "description": "Key name: return, escape, tab, space, delete, up, down, left, right, or a single character like a, c, v, l, t, w"],
            "modifiers": ["type": "array", "items": ["type": "string", "enum": ["cmd", "shift", "alt", "ctrl"]]]
        ], required: ["key"]),
        tool("scroll", "Scroll at (x, y) by (delta_x, delta_y) pixels (negative delta_y scrolls down).", [
            "x": ["type": "number"], "y": ["type": "number"],
            "delta_x": ["type": "integer"], "delta_y": ["type": "integer"]
        ], required: ["x", "y", "delta_y"]),
        tool("open_app", "Launch or bring a macOS application to the front by name (e.g. 'Safari', 'TextEdit', 'Notes', 'Finder').", [
            "name": ["type": "string"]
        ], required: ["name"]),
        tool("wait", "Wait briefly for UI animations or page loads.", [
            "ms": ["type": "integer", "description": "Milliseconds (100-2000)"]
        ], required: ["ms"]),
        tool("annotate", "Draw a visual overlay annotation on the user's screen (circle, box, or arrow) without clicking.", [
            "kind": ["type": "string", "enum": ["circle", "box", "arrow"]],
            "x": ["type": "number"], "y": ["type": "number"],
            "width": ["type": "number"], "height": ["type": "number"],
            "to_x": ["type": "number"], "to_y": ["type": "number"],
            "label": ["type": "string"],
            "color": ["type": "string", "description": "Hex color like #FFFFFF or #FF3B30"]
        ], required: ["kind", "x", "y"]),
        tool("overlay_text", "Show a concise floating on-screen text response (like Skydive's on-screen text).", [
            "text": ["type": "string"],
            "x": ["type": "number"], "y": ["type": "number"],
            "background": ["type": "string", "description": "Hex background color, default #111111"],
            "foreground": ["type": "string", "description": "Hex text color, default #FFFFFF"],
            "duration_seconds": ["type": "number"]
        ], required: ["text"]),
        tool("clear_overlay", "Clear all overlay annotations and text from the screen.", [:], required: []),
        tool("done", "Signal that the user's request is complete.", [
            "summary": ["type": "string", "description": "Short 3-8 word summary of what was done"]
        ], required: ["summary"])
    ]

    private static func tool(_ name: String, _ description: String, _ properties: [String: Any], required: [String]) -> [String: Any] {
        [
            "type": "function",
            "function": [
                "name": name,
                "description": description,
                "parameters": [
                    "type": "object",
                    "properties": properties,
                    "required": required
                ]
            ]
        ]
    }

    /// Streams a single turn to Fireworks Nexus and invokes `onAction` incrementally as each tool call arrives.
    public func streamTurn(
        apiKey: String,
        config: OpenDiveConfig,
        userCommand: String,
        frame: ScreenFrame?,
        axContext: String,
        history: [ChatTurn],
        onAction: @escaping @Sendable (ActionCommand) async -> Void
    ) async throws -> StreamResult {
        let endpointStr = config.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/chat/completions"
        guard let url = URL(string: endpointStr) else {
            throw NSError(domain: "OpenDive.Nexus", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid Nexus base URL"])
        }

        var systemText = Self.staticSystemPrompt
        if !config.customInstructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            systemText += "\n\nUser custom instructions:\n\(config.customInstructions)"
        }

        var messages: [[String: Any]] = [
            ["role": "system", "content": systemText]
        ]
        for turn in history {
            messages.append(["role": turn.role, "content": turn.content])
        }

        var userParts: [[String: Any]] = []
        var contextText = "User command: \(userCommand)\n"
        if let frame {
            contextText += "Screen logical size: \(Int(frame.screenWidth))x\(Int(frame.screenHeight)) pts (screenshot scaled to \(frame.imageWidth)x\(frame.imageHeight)). Output coordinates in logical points (0..\(Int(frame.screenWidth)), 0..\(Int(frame.screenHeight))).\n"
        }
        contextText += axContext
        userParts.append(["type": "text", "text": contextText])

        if let frame {
            let b64 = frame.jpegData.base64EncodedString()
            userParts.append([
                "type": "image_url",
                "image_url": ["url": "data:image/jpeg;base64,\(b64)"]
            ])
        }

        messages.append(["role": "user", "content": userParts])

        let payload: [String: Any] = [
            "model": config.model,
            "stream": true,
            "max_tokens": 512,
            "temperature": 0.1,
            "reasoning_effort": config.reasoningEffort.rawValue,
            "messages": messages,
            "tools": Self.toolDefinitions,
            "tool_choice": "auto"
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let t0 = CFAbsoluteTimeGetCurrent()
        let (bytes, response) = try await session.bytes(for: request)

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            var errorBody = ""
            for try await line in bytes.lines {
                errorBody += line
                if errorBody.count > 500 { break }
            }
            throw NSError(
                domain: "OpenDive.Nexus",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "Nexus HTTP \(http.statusCode): \(errorBody)"]
            )
        }

        let assembler = SSEToolCallAssembler()
        var allActions: [ActionCommand] = []
        var ttftMs: Double?
        var firstActionMs: Double?

        for try await line in bytes.lines {
            if Task.isCancelled { break }
            let completed = assembler.ingest(jsonLine: line)
            if ttftMs == nil && assembler.sawFirstToken {
                ttftMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            }
            for cmd in completed {
                if firstActionMs == nil {
                    firstActionMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                }
                allActions.append(cmd)
                await onAction(cmd)
            }
        }

        for cmd in assembler.flushRemaining() {
            if firstActionMs == nil {
                firstActionMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            }
            allActions.append(cmd)
            await onAction(cmd)
        }

        let totalMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        return StreamResult(
            actions: allActions,
            assistantText: assembler.assistantText,
            servedModel: assembler.servedModel,
            ttftMs: ttftMs,
            firstActionMs: firstActionMs,
            totalMs: totalMs
        )
    }
}
