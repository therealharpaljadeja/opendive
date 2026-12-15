import Foundation
import OpenDiveCore

@main
struct OpenDiveCLI {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let subcommand = args.first else {
            printUsage()
            exit(1)
        }

        let rest = Array(args.dropFirst())
        let dryRun = rest.contains("--dry-run")
        var model = "auto"
        if let idx = rest.firstIndex(of: "--model"), idx + 1 < rest.count {
            model = rest[idx + 1]
        }
        var audioFile: String?
        if let idx = rest.firstIndex(of: "--audio-file"), idx + 1 < rest.count {
            audioFile = rest[idx + 1]
        }

        let positional = extractPositional(from: rest)
        let prompt = positional.joined(separator: " ")

        guard let apiKey = KeychainStore.loadAPIKey(), !apiKey.isEmpty else {
            fputs("Error: FIREWORKS_API_KEY not set in environment or Keychain.\n", stderr)
            exit(2)
        }

        var config = OpenDiveConfig.default
        config.model = model
        config.confirmDestructiveActions = false

        switch subcommand {
        case "test-audio":
            await runAudioToAction(
                spokenText: prompt.isEmpty ? "Move the cursor to the center of the screen and show an overlay saying OpenDive is live" : prompt,
                audioFilePath: audioFile,
                apiKey: apiKey,
                config: config,
                dryRun: dryRun
            )

        case "run":
            guard !prompt.isEmpty else {
                fputs("Error: provide a command string after `run`.\n", stderr)
                exit(1)
            }
            await runTextToAction(command: prompt, apiKey: apiKey, config: config, dryRun: dryRun, sttMs: nil)

        default:
            printUsage()
            exit(1)
        }
    }

    private static func runAudioToAction(
        spokenText: String,
        audioFilePath: String?,
        apiKey: String,
        config: OpenDiveConfig,
        dryRun: Bool
    ) async {
        let wavURL: URL
        var tempURL: URL?

        if let path = audioFilePath {
            wavURL = URL(fileURLWithPath: path)
        } else {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("opendive-cmd-\(UUID().uuidString).aiff")
            tempURL = tmp
            print("[1/4] Synthesizing spoken command via macOS `say`: \"\(spokenText)\"")
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            proc.arguments = ["-o", tmp.path, spokenText]
            do {
                try proc.run()
                proc.waitUntilExit()
                guard proc.terminationStatus == 0 else {
                    fputs("Error: `say` exited with \(proc.terminationStatus)\n", stderr)
                    exit(3)
                }
            } catch {
                fputs("Error running `say`: \(error.localizedDescription)\n", stderr)
                exit(3)
            }
            wavURL = tmp
        }

        defer {
            if let tempURL { try? FileManager.default.removeItem(at: tempURL) }
        }

        print("[2/4] Running on-device SpeechEngine transcription on \(wavURL.lastPathComponent)...")
        let speech = SpeechEngine()
        let transcript: String
        let sttMs: Double
        do {
            let result = try await speech.transcribeAudioFile(url: wavURL)
            transcript = result.transcript
            sttMs = result.latencyMs
            print("      Transcript: \"\(transcript)\" (\(String(format: "%.0f", sttMs))ms)")
        } catch {
            fputs("      Warning: on-device SFSpeechRecognizer unavailable in headless CLI (\(error.localizedDescription)).\n", stderr)
            fputs("      Falling back to synthesized command text to verify Capture -> Nexus -> Action loop.\n", stderr)
            transcript = spokenText
            sttMs = 0
        }

        await runTextToAction(command: transcript, apiKey: apiKey, config: config, dryRun: dryRun, sttMs: sttMs)
    }

    private static func runTextToAction(
        command: String,
        apiKey: String,
        config: OpenDiveConfig,
        dryRun: Bool,
        sttMs: Double?
    ) async {
        let capture = ScreenCaptureBuffer()
        capture.configure(maxWidth: config.captureMaxWidth, jpegQuality: config.jpegQuality)

        print("[3/4] Capturing desktop frame + AXUIElement tree...")
        let capT0 = CFAbsoluteTimeGetCurrent()
        let frame: ScreenFrame?
        do {
            frame = try await capture.captureOnce()
        } catch {
            fputs("      Warning: ScreenCaptureKit capture failed (\(error.localizedDescription)); running AX/text-only.\n", stderr)
            frame = nil
        }
        let capMs = (CFAbsoluteTimeGetCurrent() - capT0) * 1000.0

        let axT0 = CFAbsoluteTimeGetCurrent()
        let axContext = AccessibilityTree.formattedContext()
        let axMs = (CFAbsoluteTimeGetCurrent() - axT0) * 1000.0

        if let f = frame {
            print("      Frame: \(f.imageWidth)x\(f.imageHeight) JPEG (\(f.jpegData.count / 1024)KB) in \(Int(capMs))ms | AX in \(Int(axMs))ms")
        } else {
            print("      Frame: skipped | AX in \(Int(axMs))ms")
        }

        print("[4/4] Streaming to Fireworks Nexus (model=\(config.model), effort=\(config.reasoningEffort.rawValue))...")
        let client = NexusClient()
        let executor = ActionExecutor()

        do {
            let result = try await client.streamTurn(
                apiKey: apiKey,
                config: config,
                userCommand: command,
                frame: frame,
                axContext: axContext,
                history: [],
                onAction: { action in
                    print("      -> [ACTION] \(action.shortDescription)" + (dryRun ? " (dry-run)" : ""))
                    if !dryRun {
                        try? await executor.execute(action, mouseSpeed: config.mouseSpeed)
                    }
                }
            )

            print("\n=== OpenDive E2E Latency Report ===")
            if let sttMs, sttMs > 0 {
                print("  STT (on-device) : \(Int(sttMs)) ms")
            }
            print("  Capture (JPEG)  : \(Int(capMs)) ms")
            print("  AX Tree         : \(Int(axMs)) ms")
            print("  Nexus TTFT      : \(result.ttftMs.map { "\(Int($0)) ms" } ?? "n/a")")
            print("  First Action    : \(result.firstActionMs.map { "\(Int($0)) ms" } ?? "n/a")")
            print("  Nexus Total     : \(Int(result.totalMs)) ms")
            print("  Served Model    : \(result.servedModel ?? "unknown")")
            print("  Actions Emitted : \(result.actions.count)")
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            exit(4)
        }
    }

    private static func extractPositional(from args: [String]) -> [String] {
        var out: [String] = []
        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg == "--dry-run" {
                i += 1
            } else if arg == "--model" || arg == "--audio-file" {
                i += 2
            } else {
                out.append(arg)
                i += 1
            }
        }
        return out
    }

    private static func printUsage() {
        print("""
        Usage:
          opendive-cli test-audio "<spoken command>" [--audio-file path.wav] [--model auto] [--dry-run]
          opendive-cli run "<text command>" [--model auto] [--dry-run]
        """)
    }
}
