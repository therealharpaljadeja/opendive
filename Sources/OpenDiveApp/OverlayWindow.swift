import SwiftUI
import AppKit
import OpenDiveCore

/// Full-screen transparent click-through overlay window that renders Skydive-style
/// circles, boxes, arrows, click ripples, and customizable on-screen text responses.
@MainActor
public final class OverlayWindowController {
    private let window: NSWindow
    private let hostingView: NSHostingView<OverlayCanvasView>

    public init(orchestrator: AgentOrchestrator) {
        let screenFrame = NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let view = OverlayCanvasView(orchestrator: orchestrator, screenHeight: screenFrame.height)
        self.hostingView = NSHostingView(rootView: view)
        self.hostingView.frame = CGRect(origin: .zero, size: screenFrame.size)

        let win = NSWindow(
            contentRect: screenFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.level = .screenSaver
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.ignoresMouseEvents = true
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        win.sharingType = .readOnly // Excluded from OpenDive's own SCContentFilter, visible in demos/recordings
        win.contentView = hostingView
        self.window = win
    }

    public func show() {
        if let screen = NSScreen.main {
            window.setFrame(screen.frame, display: true)
        }
        window.orderFrontRegardless()
    }
}

struct OverlayCanvasView: View {
    @ObservedObject var orchestrator: AgentOrchestrator
    let screenHeight: CGFloat

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(orchestrator.overlayItems) { item in
                itemView(item)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func itemView(_ item: OverlayItem) -> some View {
        switch item.kind {
        case .clickRipple(let point):
            ClickRippleView()
                .position(x: point.x, y: point.y)

        case .circle(let rect, let label, let colorHex):
            ZStack(alignment: .top) {
                Ellipse()
                    .stroke(Color(hex: colorHex), lineWidth: 2.5)
                    .shadow(color: .black.opacity(0.45), radius: 4)
                    .frame(width: max(28, rect.width), height: max(28, rect.height))
                if let label, !label.isEmpty {
                    overlayBadge(text: label, bg: "#111111", fg: "#FFFFFF")
                        .offset(y: -28)
                }
            }
            .position(x: rect.midX, y: rect.midY)

        case .box(let rect, let label, let colorHex):
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color(hex: colorHex), lineWidth: 2.5)
                    .shadow(color: .black.opacity(0.45), radius: 4)
                    .frame(width: max(24, rect.width), height: max(24, rect.height))
                if let label, !label.isEmpty {
                    overlayBadge(text: label, bg: "#111111", fg: "#FFFFFF")
                        .offset(y: -26)
                }
            }
            .position(x: rect.midX, y: rect.midY)

        case .arrow(let from, let to, let label, let colorHex):
            ZStack(alignment: .topLeading) {
                ArrowShape(from: from, to: to)
                    .stroke(Color(hex: colorHex), style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round))
                    .shadow(color: .black.opacity(0.45), radius: 4)
                if let label, !label.isEmpty {
                    overlayBadge(text: label, bg: "#111111", fg: "#FFFFFF")
                        .position(x: (from.x + to.x) / 2, y: (from.y + to.y) / 2 - 20)
                }
            }

        case .textCallout(let text, let point, let bgHex, let fgHex):
            let pos = point ?? CGPoint(x: (NSScreen.main?.frame.width ?? 1280) / 2, y: 120)
            overlayBadge(text: text, bg: bgHex, fg: fgHex, fontSize: 15)
                .position(x: pos.x, y: pos.y)
        }
    }

    private func overlayBadge(text: String, bg: String, fg: String, fontSize: CGFloat = 12) -> some View {
        Text(text)
            .font(.custom("Intern-Medium", size: fontSize))
            .foregroundColor(Color(hex: fg))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color(hex: bg).opacity(0.92))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Color.white.opacity(0.14), lineWidth: 1)
                    )
            )
            .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
    }
}

struct ClickRippleView: View {
    @State private var expanded = false

    var body: some View {
        Circle()
            .stroke(Color.white.opacity(expanded ? 0.0 : 0.9), lineWidth: expanded ? 1 : 3)
            .frame(width: expanded ? 48 : 10, height: expanded ? 48 : 10)
            .shadow(color: .black.opacity(0.5), radius: 2)
            .onAppear {
                withAnimation(.easeOut(duration: 0.45)) {
                    expanded = true
                }
            }
    }
}

struct ArrowShape: Shape {
    let from: CGPoint
    let to: CGPoint

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: from)
        path.addLine(to: to)

        let angle = atan2(to.y - from.y, to.x - from.x)
        let headLen: CGFloat = 18
        let spread: CGFloat = 0.42
        let p1 = CGPoint(x: to.x - headLen * cos(angle - spread), y: to.y - headLen * sin(angle - spread))
        let p2 = CGPoint(x: to.x - headLen * cos(angle + spread), y: to.y - headLen * sin(angle + spread))
        path.move(to: to)
        path.addLine(to: p1)
        path.move(to: to)
        path.addLine(to: p2)
        return path
    }
}

extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        let r, g, b: Double
        if cleaned.count == 6 {
            r = Double((int >> 16) & 0xFF) / 255.0
            g = Double((int >> 8) & 0xFF) / 255.0
            b = Double(int & 0xFF) / 255.0
        } else {
            r = 1; g = 1; b = 1
        }
        self.init(red: r, green: g, blue: b)
    }
}
