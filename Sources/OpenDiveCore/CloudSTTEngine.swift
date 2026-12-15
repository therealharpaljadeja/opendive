import Foundation
@preconcurrency import AVFoundation

/// High-accuracy Cloud Speech-to-Text engine supporting:
/// 1. Deepgram Nova-3 real-time WebSocket streaming (16kHz linear16 PCM, built-in neural VAD + UtteranceEnd)
/// 2. Groq Whisper (`whisper-large-v3-turbo`) & OpenAI (`gpt-4o-mini-transcribe`) with clean energy VAD
public final class CloudSTTEngine: @unchecked Sendable {
    private let lock = NSLock()
    private var provider: STTProvider = .deepgram
    private var apiKey: String = ""
    private var silenceEndpointSeconds: Double = 1.0
    private var callbacks = SpeechEngine.Callbacks()

    private var audioEngine: AVAudioEngine?
    private var isListening = false

    // Deepgram WebSocket state
    private var webSocketTask: URLSessionWebSocketTask?
    private let wsSession: URLSession
    private var deepgramFinalBuffer: String = ""
    private var deepgramUtteranceStart: CFAbsoluteTime?

    // Whisper VAD buffer state (16kHz Int16 mono PCM)
    private var pcmBuffer = Data()
    private var speechDetected = false
    private var lastVoiceTime: CFAbsoluteTime = 0
    private var utteranceStartTime: CFAbsoluteTime = 0
    private var isTranscribing = false

    public init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        self.wsSession = URLSession(configuration: cfg)
    }

    public func configure(
        provider: STTProvider,
        apiKey: String,
        silenceEndpointSeconds: Double,
        callbacks: SpeechEngine.Callbacks
    ) {
        lock.withLock {
            self.provider = provider
            self.apiKey = apiKey
            self.silenceEndpointSeconds = max(0.5, min(2.5, silenceEndpointSeconds))
            self.callbacks = callbacks
        }
    }

    public func startListening() throws {
        let (prov, key) = lock.withLock { () -> (STTProvider, String) in
            guard !isListening else { return (provider, apiKey) }
            isListening = true
            deepgramFinalBuffer = ""
            deepgramUtteranceStart = nil
            pcmBuffer = Data()
            speechDetected = false
            isTranscribing = false
            return (provider, apiKey)
        }

        guard !key.isEmpty else {
            stopListening()
            throw NSError(domain: "OpenDive.STT", code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing \(prov.label) API key in Settings"])
        }

        if prov == .deepgram {
            startDeepgramWebSocket(apiKey: key)
        }

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard let targetFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: hwFormat, to: targetFormat) else {
            stopListening()
            throw NSError(domain: "OpenDive.STT", code: 2, userInfo: [NSLocalizedDescriptionKey: "Unable to initialize 16kHz audio converter"])
        }

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1600, format: hwFormat) { [weak self] buffer, _ in
            self?.processInputBuffer(buffer, converter: converter, targetFormat: targetFormat)
        }

        engine.prepare()
        try engine.start()

        lock.withLock {
            self.audioEngine = engine
        }
    }

    public func stopListening() {
        let (engine, ws) = lock.withLock { () -> (AVAudioEngine?, URLSessionWebSocketTask?) in
            isListening = false
            let e = audioEngine
            let w = webSocketTask
            audioEngine = nil
            webSocketTask = nil
            return (e, w)
        }

        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        ws?.cancel(with: .normalClosure, reason: nil)
    }

    /// Manually flushes any recorded audio (e.g. when user taps the mic button to send immediately).
    public func flushNow() {
        let (prov, key, data, start) = lock.withLock { () -> (STTProvider, String, Data, CFAbsoluteTime) in
            let d = pcmBuffer
            let s = utteranceStartTime
            pcmBuffer = Data()
            speechDetected = false
            return (provider, apiKey, d, s)
        }
        if prov == .deepgram {
            let buffered = lock.withLock { () -> String in
                let t = deepgramFinalBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                deepgramFinalBuffer = ""
                return t
            }
            if !buffered.isEmpty {
                let cb = lock.withLock { callbacks.onFinalUtterance }
                cb(buffered, 150)
            }
        } else if data.count > 6400 {
            transcribeWhisperPCM(data, provider: prov, apiKey: key, startedAt: start)
        }
    }

    // MARK: - Audio Processing

    private func processInputBuffer(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter, targetFormat: AVAudioFormat) {
        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let outFrames = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outFrames) else { return }

        var error: NSError?
        nonisolated(unsafe) var provided = false
        let status = converter.convert(to: converted, error: &error) { _, outStatus in
            if provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, error == nil, let int16Ptr = converted.int16ChannelData?[0] else { return }

        let count = Int(converted.frameLength)
        guard count > 0 else { return }

        // Compute RMS level for waveform & VAD
        var sumSq: Float = 0
        for i in 0..<count {
            let s = Float(int16Ptr[i]) / 32768.0
            sumSq += s * s
        }
        let rms = sqrt(sumSq / Float(count))
        let level = min(1.0, max(0.0, rms * 14.0))

        let (active, prov, ws, cbLevel) = lock.withLock {
            (isListening, provider, webSocketTask, callbacks.onAudioLevel)
        }
        guard active else { return }
        cbLevel(level)

        let pcmChunk = Data(bytes: int16Ptr, count: count * MemoryLayout<Int16>.size)

        if prov == .deepgram {
            ws?.send(.data(pcmChunk)) { _ in }
        } else {
            handleWhisperVAD(chunk: pcmChunk, rms: rms)
        }
    }

    // MARK: - Deepgram Nova-3 WebSocket

    private func startDeepgramWebSocket(apiKey: String) {
        let urlStr = "wss://api.deepgram.com/v1/listen?model=nova-3&encoding=linear16&sample_rate=16000&channels=1&smart_format=true&interim_results=true&vad_events=true&endpointing=300&utterance_end_ms=750"
        guard let url = URL(string: urlStr) else { return }
        var req = URLRequest(url: url)
        req.setValue("Token \(apiKey)", forHTTPHeaderField: "Authorization")

        let ws = wsSession.webSocketTask(with: req)
        lock.withLock { self.webSocketTask = ws }
        ws.resume()
        receiveDeepgramLoop(ws)
    }

    private func receiveDeepgramLoop(_ ws: URLSessionWebSocketTask) {
        ws.receive { [weak self] result in
            guard let self else { return }
            let stillActive = self.lock.withLock { self.isListening && self.webSocketTask === ws }
            guard stillActive else { return }

            switch result {
            case .success(let message):
                if case .string(let text) = message {
                    self.handleDeepgramMessage(text)
                }
                self.receiveDeepgramLoop(ws)
            case .failure(let err):
                let cb = self.lock.withLock { self.callbacks.onError }
                cb("Deepgram: \(err.localizedDescription)")
            }
        }
    }

    private func handleDeepgramMessage(_ jsonStr: String) {
        guard let data = jsonStr.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else { return }

        if type == "UtteranceEnd" {
            let (text, latency, cb) = lock.withLock { () -> (String, Double, @Sendable (String, Double) -> Void) in
                let t = deepgramFinalBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                deepgramFinalBuffer = ""
                let ms = deepgramUtteranceStart.map { (CFAbsoluteTimeGetCurrent() - $0) * 1000.0 } ?? 180
                deepgramUtteranceStart = nil
                return (t, ms, callbacks.onFinalUtterance)
            }
            if !text.isEmpty { cb(text, latency) }
            return
        }

        guard type == "Results",
              let channel = obj["channel"] as? [String: Any],
              let alts = channel["alternatives"] as? [[String: Any]],
              let transcript = alts.first?["transcript"] as? String else { return }

        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let isFinal = (obj["is_final"] as? Bool) ?? false
        let speechFinal = (obj["speech_final"] as? Bool) ?? false

        if !trimmed.isEmpty {
            let (display, cbPartial) = lock.withLock { () -> (String, @Sendable (String) -> Void) in
                if deepgramUtteranceStart == nil { deepgramUtteranceStart = CFAbsoluteTimeGetCurrent() }
                if isFinal {
                    deepgramFinalBuffer = deepgramFinalBuffer.isEmpty ? trimmed : "\(deepgramFinalBuffer) \(trimmed)"
                    return (deepgramFinalBuffer, callbacks.onPartialTranscript)
                } else {
                    let combined = deepgramFinalBuffer.isEmpty ? trimmed : "\(deepgramFinalBuffer) \(trimmed)"
                    return (combined, callbacks.onPartialTranscript)
                }
            }
            cbPartial(display)
        }

        if speechFinal {
            let (text, latency, cbFinal) = lock.withLock { () -> (String, Double, @Sendable (String, Double) -> Void) in
                let t = deepgramFinalBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                deepgramFinalBuffer = ""
                let ms = deepgramUtteranceStart.map { (CFAbsoluteTimeGetCurrent() - $0) * 1000.0 } ?? 180
                deepgramUtteranceStart = nil
                return (t, ms, callbacks.onFinalUtterance)
            }
            if !text.isEmpty { cbFinal(text, latency) }
        }
    }

    // MARK: - Groq / OpenAI Whisper with Clean Energy VAD

    private func handleWhisperVAD(chunk: Data, rms: Float) {
        let now = CFAbsoluteTimeGetCurrent()
        let speechThreshold: Float = 0.015

        let flushPayload: (Data, STTProvider, String, CFAbsoluteTime)? = lock.withLock {
            if isTranscribing { return nil }
            if rms >= speechThreshold {
                if !speechDetected {
                    speechDetected = true
                    utteranceStartTime = now
                    pcmBuffer = Data()
                }
                lastVoiceTime = now
                pcmBuffer.append(chunk)
                return nil
            } else if speechDetected {
                pcmBuffer.append(chunk)
                let silenceDur = now - lastVoiceTime
                // Wait for real silence pause so we never cut off mid-sentence
                if silenceDur >= silenceEndpointSeconds {
                    let captured = pcmBuffer
                    let started = utteranceStartTime
                    pcmBuffer = Data()
                    speechDetected = false
                    if captured.count >= 9600 { // >= 0.3s of audio
                        isTranscribing = true
                        return (captured, provider, apiKey, started)
                    }
                }
                return nil
            }
            return nil
        }

        if let (captured, prov, key, started) = flushPayload {
            let cbPartial = lock.withLock { callbacks.onPartialTranscript }
            cbPartial("Transcribing...")
            transcribeWhisperPCM(captured, provider: prov, apiKey: key, startedAt: started)
        }
    }

    private func transcribeWhisperPCM(_ pcm: Data, provider: STTProvider, apiKey: String, startedAt: CFAbsoluteTime) {
        let wav = Self.wrapWAV(pcm16Mono16k: pcm)
        let endpoint: String
        let modelName: String
        switch provider {
        case .groqWhisper:
            endpoint = "https://api.groq.com/openai/v1/audio/transcriptions"
            modelName = "whisper-large-v3-turbo"
        case .openAIWhisper:
            endpoint = "https://api.openai.com/v1/audio/transcriptions"
            modelName = "gpt-4o-mini-transcribe"
        default:
            lock.withLock { isTranscribing = false }
            return
        }

        guard let url = URL(string: endpoint) else {
            lock.withLock { isTranscribing = false }
            return
        }

        let boundary = "OpenDiveBoundary-\(UUID().uuidString)"
        var body = Data()
        func appendField(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(value)\r\n".data(using: .utf8)!)
        }
        appendField("model", modelName)
        appendField("language", "en")
        appendField("response_format", "json")

        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"speech.wav\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(wav)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body

        let t0 = CFAbsoluteTimeGetCurrent()
        wsSession.dataTask(with: req) { [weak self] data, resp, err in
            guard let self else { return }
            self.lock.withLock { self.isTranscribing = false }

            if let err {
                let cbErr = self.lock.withLock { self.callbacks.onError }
                cbErr("STT: \(err.localizedDescription)")
                return
            }
            if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                let msg = data.flatMap { String(data: $0, encoding: .utf8) } ?? "HTTP \(http.statusCode)"
                let cbErr = self.lock.withLock { self.callbacks.onError }
                cbErr("STT \(http.statusCode): \(msg.prefix(80))")
                return
            }
            guard let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let text = (json["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else {
                return
            }
            let sttMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            let cbFinal = self.lock.withLock { self.callbacks.onFinalUtterance }
            cbFinal(text, sttMs)
        }.resume()
    }

    public static func wrapWAV(pcm16Mono16k pcm: Data) -> Data {
        var header = Data()
        let sampleRate: UInt32 = 16000
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate: UInt32 = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = channels * (bitsPerSample / 8)
        let dataSize = UInt32(pcm.count)
        let chunkSize = 36 + dataSize

        header.append("RIFF".data(using: .ascii)!)
        header.append(contentsOf: withUnsafeBytes(of: chunkSize.littleEndian) { Array($0) })
        header.append("WAVE".data(using: .ascii)!)
        header.append("fmt ".data(using: .ascii)!)
        header.append(contentsOf: withUnsafeBytes(of: UInt32(16).littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: channels.littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: sampleRate.littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: byteRate.littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: blockAlign.littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: bitsPerSample.littleEndian) { Array($0) })
        header.append("data".data(using: .ascii)!)
        header.append(contentsOf: withUnsafeBytes(of: dataSize.littleEndian) { Array($0) })
        header.append(pcm)
        return header
    }
}
