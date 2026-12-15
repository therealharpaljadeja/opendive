import AppKit
import CoreText
import OpenDiveCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private let orchestrator = AgentOrchestrator()
    private var hudController: HUDPanelController?
    private var overlayController: OverlayWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        registerBundledFonts()
        NSApp.setActivationPolicy(.accessory)
        setupMainMenu()

        let overlay = OverlayWindowController(orchestrator: orchestrator)
        overlay.show()
        self.overlayController = overlay

        let hud = HUDPanelController(orchestrator: orchestrator)
        hud.show()
        self.hudController = hud

        setupMenuBar()

        orchestrator.startServices { [weak self] in
            Task { @MainActor in
                self?.hudController?.toggle()
            }
        }

        // Request permissions asynchronously if not yet granted
        Task {
            if !ScreenCaptureBuffer.hasScreenRecordingPermission() {
                ScreenCaptureBuffer.requestScreenRecordingPermission()
            }
            if !AccessibilityTree.isTrusted() {
                _ = AccessibilityTree.isTrusted(prompt: true)
            }
            let auth = SpeechEngine.authorizationStatus()
            if auth.speech == .notDetermined || auth.mic == .notDetermined {
                _ = await SpeechEngine.requestPermissions()
            }
        }
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit OpenDive", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu

        NSApp.mainMenu = mainMenu
    }

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "cursorarrow.motionlines", accessibilityDescription: "OpenDive")
        }

        let menu = NSMenu()
        menu.addItem(withTitle: "Show / Hide HUD (⌃Space)", action: #selector(toggleHUD), keyEquivalent: "")
        menu.addItem(withTitle: "Toggle Voice", action: #selector(toggleVoice), keyEquivalent: "")
        menu.addItem(withTitle: "Clear Overlay", action: #selector(clearOverlay), keyEquivalent: "")
        menu.addItem(withTitle: "Stop Immediately (Esc×2)", action: #selector(stopAgent), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit OpenDive", action: #selector(quitApp), keyEquivalent: "q")
        item.menu = menu
        self.statusItem = item
    }

    @objc private func toggleHUD() {
        hudController?.toggle()
    }

    @objc private func toggleVoice() {
        orchestrator.toggleVoice()
    }

    @objc private func clearOverlay() {
        orchestrator.clearOverlay()
    }

    @objc private func stopAgent() {
        orchestrator.emergencyStop()
    }

    @objc private func quitApp() {
        orchestrator.emergencyStop()
        NSApp.terminate(nil)
    }

    private func registerBundledFonts() {
        guard let fontsURL = Bundle.main.resourceURL?.appendingPathComponent("Fonts") else { return }
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: fontsURL, includingPropertiesForKeys: nil) else { return }
        for url in files where url.pathExtension.lowercased() == "ttf" || url.pathExtension.lowercased() == "otf" {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }
}

@main
struct OpenDiveMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
