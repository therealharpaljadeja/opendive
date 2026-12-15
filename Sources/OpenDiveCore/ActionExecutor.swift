import Foundation
import CoreGraphics
import AppKit
import Carbon.HIToolbox

/// Executes macOS mouse, keyboard, scroll, and app-launch actions via CGEvent.
/// Tags every synthetic event with `syntheticEventTag` so InputMonitor can cleanly
/// distinguish agent actions from human takeover input.
public final class ActionExecutor: @unchecked Sendable {
    public static let syntheticEventTag: Int64 = 0x4F504456 // 'OPDV'

    private let source: CGEventSource?

    public init() {
        self.source = CGEventSource(stateID: .hidSystemState)
    }

    public func execute(_ action: ActionCommand, mouseSpeed: MouseSpeed) async throws {
        switch action {
        case .move(let x, let y):
            try await moveCursor(to: CGPoint(x: x, y: y), speed: mouseSpeed)

        case .click(let x, let y, let button, let clicks):
            let pt = CGPoint(x: x, y: y)
            try await moveCursor(to: pt, speed: mouseSpeed)
            let isRight = button.lowercased() == "right"
            let downType: CGEventType = isRight ? .rightMouseDown : .leftMouseDown
            let upType: CGEventType = isRight ? .rightMouseUp : .leftMouseUp
            let mouseBtn: CGMouseButton = isRight ? .right : .left

            for clickIdx in 1...max(1, clicks) {
                postMouse(type: downType, point: pt, button: mouseBtn, clickState: Int64(clickIdx))
                try await Task.sleep(for: .milliseconds(18))
                postMouse(type: upType, point: pt, button: mouseBtn, clickState: Int64(clickIdx))
                if clickIdx < clicks {
                    try await Task.sleep(for: .milliseconds(35))
                }
            }

        case .drag(let fx, let fy, let tx, let ty):
            let start = CGPoint(x: fx, y: fy)
            let end = CGPoint(x: tx, y: ty)
            try await moveCursor(to: start, speed: mouseSpeed)
            postMouse(type: .leftMouseDown, point: start, button: .left, clickState: 1)
            let steps = 16
            let duration = max(0.08, mouseSpeed.moveDuration)
            for i in 1...steps {
                let t = Double(i) / Double(steps)
                let cur = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
                postMouse(type: .leftMouseDragged, point: cur, button: .left, clickState: 1)
                try await Task.sleep(for: .milliseconds(Int((duration / Double(steps)) * 1000)))
            }
            postMouse(type: .leftMouseUp, point: end, button: .left, clickState: 1)

        case .typeText(let text):
            try await typeUnicodeString(text)

        case .pressKey(let key, let modifiers):
            try await pressKeyCombo(key: key, modifiers: modifiers)

        case .scroll(let x, let y, let deltaX, let deltaY):
            try await moveCursor(to: CGPoint(x: x, y: y), speed: .instant)
            if let ev = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: Int32(deltaY), wheel2: Int32(deltaX), wheel3: 0) {
                ev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
                ev.post(tap: .cghidEventTap)
            }

        case .openApp(let name):
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            process.arguments = ["-a", name]
            try process.run()
            process.waitUntilExit()
            try await Task.sleep(for: .milliseconds(180))

        case .wait(let ms):
            let clamped = max(10, min(3000, ms))
            try await Task.sleep(for: .milliseconds(clamped))

        case .annotate, .overlayText, .clearOverlay, .done:
            // Handled by AgentOrchestrator / OverlayWindow
            break
        }
    }

    private func moveCursor(to target: CGPoint, speed: MouseSpeed) async throws {
        let duration = speed.moveDuration
        if duration <= 0.001 {
            postMouse(type: .mouseMoved, point: target, button: .left, clickState: 0)
            return
        }

        let current = CGEvent(source: nil)?.location ?? target
        let dist = hypot(target.x - current.x, target.y - current.y)
        if dist < 4 {
            postMouse(type: .mouseMoved, point: target, button: .left, clickState: 0)
            return
        }

        let steps = max(4, min(28, Int(duration * 120)))
        let stepMs = max(2, Int((duration / Double(steps)) * 1000))
        for i in 1...steps {
            if Task.isCancelled { return }
            let rawT = Double(i) / Double(steps)
            // Ease-out cubic for natural Skydive-like glide
            let t = 1.0 - pow(1.0 - rawT, 3)
            let p = CGPoint(
                x: current.x + (target.x - current.x) * t,
                y: current.y + (target.y - current.y) * t
            )
            postMouse(type: .mouseMoved, point: p, button: .left, clickState: 0)
            try await Task.sleep(for: .milliseconds(stepMs))
        }
    }

    private func postMouse(type: CGEventType, point: CGPoint, button: CGMouseButton, clickState: Int64) {
        guard let ev = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button) else { return }
        if clickState > 0 {
            ev.setIntegerValueField(.mouseEventClickState, value: clickState)
        }
        ev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
        ev.post(tap: .cghidEventTap)
    }

    private func typeUnicodeString(_ text: String) async throws {
        for scalar in text.unicodeScalars {
            if Task.isCancelled { return }
            if scalar == "\n" {
                try await pressKeyCombo(key: "return", modifiers: [])
                continue
            }
            var chars = Array(String(scalar).utf16)
            if let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
               let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) {
                down.keyboardSetUnicodeString(stringLength: chars.count, unicodeString: &chars)
                up.keyboardSetUnicodeString(stringLength: chars.count, unicodeString: &chars)
                down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
                up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
            try await Task.sleep(for: .milliseconds(4))
        }
    }

    private func pressKeyCombo(key: String, modifiers: [String]) async throws {
        guard let keyCode = Self.virtualKeyCode(for: key) else { return }
        var flags: CGEventFlags = []
        for mod in modifiers {
            switch mod.lowercased() {
            case "cmd", "command", "super": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "alt", "option": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            default: break
            }
        }
        if let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
           let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) {
            down.flags = flags
            up.flags = flags
            down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
            up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
            down.post(tap: .cghidEventTap)
            try await Task.sleep(for: .milliseconds(15))
            up.post(tap: .cghidEventTap)
        }
    }

    public static func virtualKeyCode(for key: String) -> CGKeyCode? {
        switch key.lowercased() {
        case "return", "enter": return CGKeyCode(kVK_Return)
        case "escape", "esc": return CGKeyCode(kVK_Escape)
        case "tab": return CGKeyCode(kVK_Tab)
        case "space", " ": return CGKeyCode(kVK_Space)
        case "delete", "backspace": return CGKeyCode(kVK_Delete)
        case "forwarddelete": return CGKeyCode(kVK_ForwardDelete)
        case "up", "arrowup": return CGKeyCode(kVK_UpArrow)
        case "down", "arrowdown": return CGKeyCode(kVK_DownArrow)
        case "left", "arrowleft": return CGKeyCode(kVK_LeftArrow)
        case "right", "arrowright": return CGKeyCode(kVK_RightArrow)
        case "a": return CGKeyCode(kVK_ANSI_A)
        case "b": return CGKeyCode(kVK_ANSI_B)
        case "c": return CGKeyCode(kVK_ANSI_C)
        case "d": return CGKeyCode(kVK_ANSI_D)
        case "e": return CGKeyCode(kVK_ANSI_E)
        case "f": return CGKeyCode(kVK_ANSI_F)
        case "g": return CGKeyCode(kVK_ANSI_G)
        case "h": return CGKeyCode(kVK_ANSI_H)
        case "i": return CGKeyCode(kVK_ANSI_I)
        case "j": return CGKeyCode(kVK_ANSI_J)
        case "k": return CGKeyCode(kVK_ANSI_K)
        case "l": return CGKeyCode(kVK_ANSI_L)
        case "m": return CGKeyCode(kVK_ANSI_M)
        case "n": return CGKeyCode(kVK_ANSI_N)
        case "o": return CGKeyCode(kVK_ANSI_O)
        case "p": return CGKeyCode(kVK_ANSI_P)
        case "q": return CGKeyCode(kVK_ANSI_Q)
        case "r": return CGKeyCode(kVK_ANSI_R)
        case "s": return CGKeyCode(kVK_ANSI_S)
        case "t": return CGKeyCode(kVK_ANSI_T)
        case "u": return CGKeyCode(kVK_ANSI_U)
        case "v": return CGKeyCode(kVK_ANSI_V)
        case "w": return CGKeyCode(kVK_ANSI_W)
        case "x": return CGKeyCode(kVK_ANSI_X)
        case "y": return CGKeyCode(kVK_ANSI_Y)
        case "z": return CGKeyCode(kVK_ANSI_Z)
        case "0": return CGKeyCode(kVK_ANSI_0)
        case "1": return CGKeyCode(kVK_ANSI_1)
        case "2": return CGKeyCode(kVK_ANSI_2)
        case "3": return CGKeyCode(kVK_ANSI_3)
        case "4": return CGKeyCode(kVK_ANSI_4)
        case "5": return CGKeyCode(kVK_ANSI_5)
        case "6": return CGKeyCode(kVK_ANSI_6)
        case "7": return CGKeyCode(kVK_ANSI_7)
        case "8": return CGKeyCode(kVK_ANSI_8)
        case "9": return CGKeyCode(kVK_ANSI_9)
        case "-": return CGKeyCode(kVK_ANSI_Minus)
        case "=": return CGKeyCode(kVK_ANSI_Equal)
        case "[": return CGKeyCode(kVK_ANSI_LeftBracket)
        case "]": return CGKeyCode(kVK_ANSI_RightBracket)
        case ";": return CGKeyCode(kVK_ANSI_Semicolon)
        case "'": return CGKeyCode(kVK_ANSI_Quote)
        case ",": return CGKeyCode(kVK_ANSI_Comma)
        case ".": return CGKeyCode(kVK_ANSI_Period)
        case "/": return CGKeyCode(kVK_ANSI_Slash)
        default: return nil
        }
    }
}
