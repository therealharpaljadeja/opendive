import XCTest
@testable import OpenDiveCore

final class OpenDiveCoreTests: XCTestCase {
    func testSSEToolCallAssemblerStreamsIncrementally() {
        let assembler = SSEToolCallAssembler()

        let chunk1 = #"data: {"model":"deepseek-v4p1-flash-1214-ultrafast","choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","function":{"name":"click","arguments":"{\"x\":420"}}]}}]}"#
        let chunk2 = #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":",\"y\":310}"}}]}}]}"#
        let chunk3 = #"data: {"choices":[{"delta":{"tool_calls":[{"index":1,"id":"call_2","function":{"name":"type_text","arguments":"{\"text\":\"hello\"}"}}]}}]}"#
        let chunk4 = #"data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#

        XCTAssertTrue(assembler.ingest(jsonLine: chunk1).isEmpty)
        XCTAssertEqual(assembler.servedModel, "deepseek-v4p1-flash-1214-ultrafast")
        XCTAssertTrue(assembler.sawFirstToken)

        XCTAssertTrue(assembler.ingest(jsonLine: chunk2).isEmpty)

        // Starting index 1 immediately emits completed index 0 before the stream ends!
        let emittedOnChunk3 = assembler.ingest(jsonLine: chunk3)
        XCTAssertEqual(emittedOnChunk3, [.click(x: 420, y: 310, button: "left", clicks: 1)])

        // finish_reason flushes index 1
        let emittedOnChunk4 = assembler.ingest(jsonLine: chunk4)
        XCTAssertEqual(emittedOnChunk4, [.typeText(text: "hello")])
    }

    func testSafetyGuardFlagsDestructiveActions() {
        let trash = ActionCommand.pressKey(key: "delete", modifiers: ["cmd"])
        XCTAssertTrue(SafetyGuard.evaluate(trash, enabled: true).requiresConfirmation)
        XCTAssertFalse(SafetyGuard.evaluate(trash, enabled: false).requiresConfirmation)

        let rmrf = ActionCommand.typeText(text: "rm -rf ~/Desktop")
        XCTAssertTrue(SafetyGuard.evaluate(rmrf, enabled: true).requiresConfirmation)

        let safeType = ActionCommand.typeText(text: "hello world")
        XCTAssertFalse(SafetyGuard.evaluate(safeType, enabled: true).requiresConfirmation)

        let safeClick = ActionCommand.click(x: 100, y: 200, button: "left", clicks: 1)
        XCTAssertFalse(SafetyGuard.evaluate(safeClick, enabled: true).requiresConfirmation)
    }

    func testSpeechUtteranceDeltaExtraction() {
        XCTAssertEqual(
            SpeechEngine.extractNewUtterance(fullText: "open Safari", previouslyCommitted: ""),
            "open Safari"
        )
        XCTAssertEqual(
            SpeechEngine.extractNewUtterance(fullText: "open Safari, search for Fireworks", previouslyCommitted: "open Safari"),
            "search for Fireworks"
        )
    }

    func testFrameDiffHammingDistance() {
        XCTAssertEqual(ScreenCaptureBuffer.hammingDistance(0b1010, 0b1010), 0)
        XCTAssertEqual(ScreenCaptureBuffer.hammingDistance(0b1010, 0b1011), 1)
        XCTAssertEqual(ScreenCaptureBuffer.hammingDistance(0x0, 0xFFFF), 16)
    }

    func testVirtualKeyCodeMapping() {
        XCTAssertNotNil(ActionExecutor.virtualKeyCode(for: "return"))
        XCTAssertNotNil(ActionExecutor.virtualKeyCode(for: "escape"))
        XCTAssertNotNil(ActionExecutor.virtualKeyCode(for: "a"))
        XCTAssertNil(ActionExecutor.virtualKeyCode(for: "nonexistent_key"))
    }

    @MainActor
    func testFastPathAndWAVHeader() {
        XCTAssertEqual(AgentOrchestrator.matchFastPath("Open Safari."), .openApp(name: "Safari"))
        XCTAssertEqual(AgentOrchestrator.matchFastPath("new tab"), .pressKey(key: "t", modifiers: ["cmd"]))
        XCTAssertNil(AgentOrchestrator.matchFastPath("Open Safari and go to github.com"))
        XCTAssertNil(AgentOrchestrator.matchFastPath("Click the blue Sign In button"))

        let wav = CloudSTTEngine.wrapWAV(pcm16Mono16k: Data(repeating: 0, count: 320))
        XCTAssertEqual(wav.count, 44 + 320)
        XCTAssertEqual(String(data: wav.prefix(4), encoding: .ascii), "RIFF")
    }

    func testLiveNexusStreamingToolCallWhenKeyPresent() async throws {
        guard let apiKey = ProcessInfo.processInfo.environment["FIREWORKS_API_KEY"], !apiKey.isEmpty else {
            throw XCTSkip("FIREWORKS_API_KEY not set")
        }

        let client = NexusClient()
        let config = OpenDiveConfig.default
        let result = try await client.streamTurn(
            apiKey: apiKey,
            config: config,
            userCommand: "Show an on-screen text overlay saying OpenDive Ready",
            frame: nil,
            axContext: "Frontmost app: Finder",
            history: [],
            onAction: { _ in }
        )

        XCTAssertFalse(result.actions.isEmpty, "Expected Nexus to emit at least one tool call")
        XCTAssertNotNil(result.servedModel)
        XCTAssertNotNil(result.ttftMs)
    }
}
