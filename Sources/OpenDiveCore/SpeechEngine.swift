import Foundation
import AVFoundation
import Speech

/// Ultra-low-latency on-device streaming speech recognizer with fast VAD/endpointing
/// and an audio-file injection path for deterministic Audio-to-Action E2E testing.
public final class SpeechEngine: @unchecked Sendable {
    public struct Callbacks: Sendable {
        public var onPartialTranscript: @Sendable (String) -> Void
        public var onFinalUtterance: @Sendable (String, Double) -> Void // (text, sttLatencyMs)
        public var onAudioLevel: @Sendable (Float) -> Void
        public var onError: @Sendable (String) -> Void

        public init(
            onPartialTranscript: @escaping @Sendable (String) -> Void = { _ in },
            onFinalUtterance: @escaping @Sendable (String, Double) -> Void = { _, _ in },
            onAudioLevel: @escaping @Sendable (Float) -> Void = { _ in },
            onError: @escaping @Sendable (String) -> Void = { _ in }
        ) {
            self.onPartialTranscript = onPartialTranscript
            self.onFinalUtterance = onFinalUtterance
            self.onAudioLevel = onAudioLevel
            self.onError = onError
        }
    }

    private let lock = NSLock()
    private let recognizer: SFSpeechRecognizer?
    private var audioEngine: AVAudioEngine?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var callbacks = Callbacks()

    private var silenceEndpointSeconds: Double = 0.75
    private var preferOnDevice: Bool = false
    private var contextualHints: [String] = []
    private var isListening = false
    private var currentTranscript = ""
    private var lastCommittedTranscript = ""
    private var utteranceStartTime: CFAbsoluteTime?
    private var endpointTimer: DispatchSourceTimer?
    private let timerQueue = DispatchQueue(label: "com.harpaljadeja.opendive.speech.timer")

    private static let defaultContextualStrings: [String] = [
        "Cursor", "GitHub", "Safari", "Chrome", "Finder", "Terminal", "Xcode",
        "Slack", "Linear", "Notion", "Figma", "VS Code", "TextEdit", "Notes",
        "OpenDive", "Fireworks", "Nexus", "ChatGPT", "Claude", "Devin",
        "pull request", "repo", "repository", "tab", "scroll", "click"
    ]

    public init(locale: Locale = Locale.autoupdatingCurrent) {
        self.recognizer = SFSpeechRecognizer(locale: locale)
            ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
            ?? SFSpeechRecognizer()
    }

    public func configure(
        silenceEndpointSeconds: Double,
        preferOnDevice: Bool = false,
        contextualStrings: [String] = [],
        callbacks: Callbacks
    ) {
        lock.lock()
        self.silenceEndpointSeconds = max(0.35, min(2.0, silenceEndpointSeconds))
        self.preferOnDevice = preferOnDevice
        self.contextualHints = contextualStrings
        self.callbacks = callbacks
        lock.unlock()
    }

    public static func authorizationStatus() -> (speech: SFSpeechRecognizerAuthorizationStatus, mic: AVAuthorizationStatus) {
        (SFSpeechRecognizer.authorizationStatus(), AVCaptureDevice.authorizationStatus(for: .audio))
    }

    public static func requestPermissions() async -> Bool {
        let speechOK = await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status == .authorized)
            }
        }
        let micOK = await withCheckedContinuation { cont in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                cont.resume(returning: granted)
            }
        }
        return speechOK && micOK
    }

    public func startListening() throws {
        lock.lock()
        if isListening {
            lock.unlock()
            return
        }
        isListening = true
        currentTranscript = ""
        lastCommittedTranscript = ""
        utteranceStartTime = nil
        lock.unlock()

        guard let recognizer, recognizer.isAvailable else {
            stopListening()
            throw NSError(domain: "OpenDive.Speech", code: 1, userInfo: [NSLocalizedDescriptionKey: "Speech recognizer unavailable"])
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        let (useOnDevice, extraHints) = lock.withLock { (preferOnDevice, contextualHints) }
        if useOnDevice && recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        request.taskHint = .search
        request.addsPunctuation = true
        request.contextualStrings = Array(Set(Self.defaultContextualStrings + extraHints)).prefix(80).map { $0 }

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            request.append(buffer)
            self?.emitAudioLevel(from: buffer)
        }

        engine.prepare()
        try engine.start()

        let task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            if let result {
                let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                self.handleTranscriptUpdate(text, isFinal: result.isFinal)
            }
            if let error {
                let nsErr = error as NSError
                // Ignore benign cancellation errors when stopping/restarting
                if nsErr.code != 216 && nsErr.code != 1110 {
                    self.lock.lock()
                    let cb = self.callbacks.onError
                    let active = self.isListening
                    self.lock.unlock()
                    if active {
                        cb(error.localizedDescription)
                    }
                }
            }
        }

        lock.lock()
        self.audioEngine = engine
        self.recognitionRequest = request
        self.recognitionTask = task
        lock.unlock()
    }

    public func stopListening() {
        lock.lock()
        isListening = false
        let engine = audioEngine
        let req = recognitionRequest
        let task = recognitionTask
        let timer = endpointTimer
        audioEngine = nil
        recognitionRequest = nil
        recognitionTask = nil
        endpointTimer = nil
        lock.unlock()

        timer?.cancel()
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        req?.endAudio()
        task?.cancel()
    }

    /// Transcribes a local audio file (e.g., generated via macOS `say -o`) using the same
    /// on-device SFSpeechRecognizer for automated Audio-to-Action E2E testing.
    public func transcribeAudioFile(url: URL) async throws -> (transcript: String, latencyMs: Double) {
        guard let recognizer, recognizer.isAvailable else {
            throw NSError(domain: "OpenDive.Speech", code: 2, userInfo: [NSLocalizedDescriptionKey: "Speech recognizer unavailable"])
        }

        let start = CFAbsoluteTimeGetCurrent()
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }

        return try await withCheckedThrowingContinuation { continuation in
            let stateLock = NSLock()
            nonisolated(unsafe) var resumed = false
            nonisolated(unsafe) var bestSoFar = ""

            @Sendable func finish(_ result: Result<(transcript: String, latencyMs: Double), Error>) {
                stateLock.withLock {
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume(with: result)
                }
            }

            nonisolated(unsafe) let task = recognizer.recognitionTask(with: request) { result, error in
                if let result {
                    let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        stateLock.withLock { bestSoFar = text }
                    }
                    if result.isFinal {
                        let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
                        let finalText = stateLock.withLock { bestSoFar }
                        finish(.success((transcript: finalText, latencyMs: elapsed)))
                    }
                }
                if let error {
                    let fallback = stateLock.withLock { bestSoFar }
                    if !fallback.isEmpty {
                        let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
                        finish(.success((transcript: fallback, latencyMs: elapsed)))
                    } else {
                        finish(.failure(error))
                    }
                }
            }

            timerQueue.asyncAfter(deadline: .now() + 10.0) {
                task.cancel()
                let fallback = stateLock.withLock { bestSoFar }
                if !fallback.isEmpty {
                    let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
                    finish(.success((transcript: fallback, latencyMs: elapsed)))
                } else {
                    finish(.failure(NSError(domain: "OpenDive.Speech", code: 3, userInfo: [NSLocalizedDescriptionKey: "Audio transcription timed out"])))
                }
            }
        }
    }

    /// Computes the delta text beyond what was already committed in the continuous recognition stream.
    public static func extractNewUtterance(fullText: String, previouslyCommitted: String) -> String {
        let trimmedFull = fullText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPrev = previouslyCommitted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrev.isEmpty else { return trimmedFull }
        if trimmedFull.lowercased().hasPrefix(trimmedPrev.lowercased()) {
            let suffix = String(trimmedFull.dropFirst(trimmedPrev.count))
            return suffix.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        }
        return trimmedFull
    }

    private func handleTranscriptUpdate(_ fullText: String, isFinal: Bool) {
        lock.lock()
        guard isListening else {
            lock.unlock()
            return
        }
        let delta = Self.extractNewUtterance(fullText: fullText, previouslyCommitted: lastCommittedTranscript)
        if !delta.isEmpty && utteranceStartTime == nil {
            utteranceStartTime = CFAbsoluteTimeGetCurrent()
        }
        currentTranscript = fullText
        let partialCb = callbacks.onPartialTranscript
        let silenceSec = silenceEndpointSeconds
        lock.unlock()

        if !delta.isEmpty {
            partialCb(delta)
            if isFinal {
                commitCurrentUtterance()
            } else {
                scheduleEndpointTimer(after: silenceSec)
            }
        }
    }

    private func scheduleEndpointTimer(after seconds: Double) {
        lock.lock()
        endpointTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        timer.schedule(deadline: .now() + seconds)
        timer.setEventHandler { [weak self] in
            self?.commitCurrentUtterance()
        }
        endpointTimer = timer
        lock.unlock()
        timer.resume()
    }

    private func commitCurrentUtterance() {
        lock.lock()
        endpointTimer?.cancel()
        endpointTimer = nil
        let delta = Self.extractNewUtterance(fullText: currentTranscript, previouslyCommitted: lastCommittedTranscript)
        guard !delta.isEmpty else {
            lock.unlock()
            return
        }
        lastCommittedTranscript = currentTranscript
        let latencyMs: Double
        if let start = utteranceStartTime {
            latencyMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        } else {
            latencyMs = 0
        }
        utteranceStartTime = nil
        let finalCb = callbacks.onFinalUtterance
        lock.unlock()

        finalCb(delta, latencyMs)
    }

    private func emitAudioLevel(from buffer: AVAudioPCMBuffer) {
        guard let channelData = buffer.floatChannelData?[0] else { return }
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return }

        var sum: Float = 0
        for i in 0..<frameLength {
            let sample = channelData[i]
            sum += sample * sample
        }
        let rms = sqrt(sum / Float(frameLength))
        let normalized = min(1.0, max(0.0, rms * 14.0))

        lock.lock()
        let cb = callbacks.onAudioLevel
        lock.unlock()
        cb(normalized)
    }
}
