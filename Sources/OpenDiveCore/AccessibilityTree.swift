import Foundation
import ApplicationServices
import AppKit

/// Extracts a compact list of interactive UI elements (buttons, text fields, links, menu items, etc.)
/// from the frontmost macOS application with exact screen coordinates so Nexus can ground clicks
/// accurately without guessing pixels.
public enum AccessibilityTree {
    private static let interactiveRoles: Set<String> = [
        "AXButton", "AXTextField", "AXTextArea", "AXSearchField",
        "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXComboBox",
        "AXMenuItem", "AXMenuButton", "AXLink", "AXTab", "AXSlider",
        "AXStaticText", "AXRow", "AXCell", "AXToolbar"
    ]

    public static func isTrusted(prompt: Bool = false) -> Bool {
        if prompt {
            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }
        return AXIsProcessTrusted()
    }

    public static func frontmostAppSummary(
        maxElements: Int = 45,
        maxDepth: Int = 4,
        timeBudgetSeconds: Double = 0.06
    ) -> (appName: String, elements: [AXElementNode]) {
        guard let app = NSWorkspace.shared.frontmostApplication else {
            return ("Unknown", [])
        }
        let appName = app.localizedName ?? "Unknown"
        guard AXIsProcessTrusted() else {
            return (appName, [])
        }

        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        // Set short IPC timeout so slow apps never stall the real-time loop
        AXUIElementSetMessagingTimeout(appElement, 0.05)

        var focusedWindowRef: CFTypeRef?
        let root: AXUIElement
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focusedWindowRef) == .success,
           let win = focusedWindowRef {
            root = (win as! AXUIElement)
        } else {
            root = appElement
        }

        let deadline = CFAbsoluteTimeGetCurrent() + timeBudgetSeconds
        var results: [AXElementNode] = []
        results.reserveCapacity(maxElements)
        traverse(element: root, depth: 0, maxDepth: maxDepth, maxElements: maxElements, deadline: deadline, results: &results)
        return (appName, results)
    }

    public static func formattedContext(maxElements: Int = 45) -> String {
        let (appName, elements) = frontmostAppSummary(maxElements: maxElements)
        if elements.isEmpty {
            return "Frontmost app: \(appName) (no AX elements available)"
        }
        let lines = elements.map(\.compactLine).joined(separator: "\n")
        return "Frontmost app: \(appName)\nInteractive UI elements (exact screen coordinates):\n\(lines)"
    }

    private static func traverse(
        element: AXUIElement,
        depth: Int,
        maxDepth: Int,
        maxElements: Int,
        deadline: CFAbsoluteTime,
        results: inout [AXElementNode]
    ) {
        guard depth <= maxDepth, results.count < maxElements, CFAbsoluteTimeGetCurrent() < deadline else { return }

        let role = stringAttr(element, kAXRoleAttribute) ?? ""
        let title = firstNonEmpty(
            stringAttr(element, kAXTitleAttribute),
            stringAttr(element, kAXDescriptionAttribute),
            stringAttr(element, kAXPlaceholderValueAttribute),
            stringAttr(element, kAXValueAttribute)
        )

        if interactiveRoles.contains(role), !title.isEmpty, let frame = frameAttr(element),
           frame.width >= 4, frame.height >= 4, frame.origin.x >= -10, frame.origin.y >= -10 {
            let shortRole = role.replacingOccurrences(of: "AX", with: "")
            results.append(AXElementNode(
                role: shortRole,
                title: title,
                x: Int(frame.origin.x),
                y: Int(frame.origin.y),
                width: Int(frame.width),
                height: Int(frame.height)
            ))
        }

        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement] else {
            return
        }

        for child in children.prefix(25) {
            if results.count >= maxElements || CFAbsoluteTimeGetCurrent() >= deadline { break }
            traverse(element: child, depth: depth + 1, maxDepth: maxDepth, maxElements: maxElements, deadline: deadline, results: &results)
        }
    }

    private static func stringAttr(_ element: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success,
              let str = ref as? String else {
            return nil
        }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func frameAttr(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef, let sizeVal = sizeRef else {
            return nil
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &point),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: point, size: size)
    }

    private static func firstNonEmpty(_ values: String?...) -> String {
        for v in values {
            if let s = v, !s.isEmpty { return s }
        }
        return ""
    }
}
