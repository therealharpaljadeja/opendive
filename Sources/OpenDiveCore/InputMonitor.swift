import Foundation
import CoreGraphics
import Carbon.HIToolbox

/// Global listen-only CGEvent tap that handles:
/// 1. Double-Escape emergency stop (within 0.7s)
/// 2. Ctrl+Space global toggle hotkey
/// 3. Instant user takeover detection (human mouse movement or key press while agent is acting)
public final class InputMonitor: @unchecked Sendable {
    public struct Callbacks: Sendable {
        public var onToggleHotkey: @Sendable () -> Void
        public var onDoubleEscapeStop: @Sendable () -> Void
        public var onUserTakeover: @Sendable () -> Void

        public init(
            onToggleHotkey: @escaping @Sendable () -> Void = {},
            onDoubleEscapeStop: @escaping @Sendable () -> Void = {},
            onUserTakeover: @escaping @Sendable () -> Void = {}
        ) {
            self.onToggleHotkey = onToggleHotkey
            self.onDoubleEscapeStop = onDoubleEscapeStop
            self.onUserTakeover = onUserTakeover
        }
    }

    private let lock = NSLock()
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var callbacks = Callbacks()
    private var lastEscTime: CFAbsoluteTime = 0
    private var agentIsActive = false

    public init() {}

    public func setAgentActive(_ active: Bool) {
        lock.lock()
        agentIsActive = active
        lock.unlock()
    }

    @discardableResult
    public func start(callbacks: Callbacks) -> Bool {
        lock.lock()
        self.callbacks = callbacks
        if eventTap != nil {
            lock.unlock()
            return true
        }
        lock.unlock()

        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.mouseMoved.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue)

        let unmanaged = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let monitor = Unmanaged<InputMonitor>.fromOpaque(refcon).takeUnretainedValue()
                monitor.handle(type: type, event: event)
                return Unmanaged.passUnretained(event)
            },
            userInfo: unmanaged
        ) else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        lock.lock()
        self.eventTap = tap
        self.runLoopSource = source
        lock.unlock()
        return true
    }

    public func stop() {
        lock.lock()
        let tap = eventTap
        let src = runLoopSource
        eventTap = nil
        runLoopSource = nil
        lock.unlock()

        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let src {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
        }
    }

    private func handle(type: CGEventType, event: CGEvent) {
        // Ignore our own synthetic events
        if event.getIntegerValueField(.eventSourceUserData) == ActionExecutor.syntheticEventTag {
            return
        }

        lock.lock()
        let cb = callbacks
        let active = agentIsActive
        lock.unlock()

        if type == .keyDown {
            let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags

            // Ctrl+Space global toggle
            if keyCode == CGKeyCode(kVK_Space) && flags.contains(.maskControl) && !flags.contains(.maskCommand) {
                cb.onToggleHotkey()
                return
            }

            // Double-Escape within 0.7s -> immediate stop
            if keyCode == CGKeyCode(kVK_Escape) {
                let now = CFAbsoluteTimeGetCurrent()
                lock.lock()
                let delta = now - lastEscTime
                lastEscTime = now
                lock.unlock()
                if delta <= 0.7 {
                    cb.onDoubleEscapeStop()
                    return
                }
            }

            if active {
                cb.onUserTakeover()
            }
        } else if (type == .mouseMoved || type == .leftMouseDown) && active {
            cb.onUserTakeover()
        }
    }
}
