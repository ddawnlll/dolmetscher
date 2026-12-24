import Foundation

public enum ElevenLabsProtocol {
    public static let requiredModelId = "scribe_v3_live"

    public static func makeRequest(
        apiKey: String,
        commitStrategy: String,
        vadSilenceThresholdSecs: Double,
        language: String = "de"
    ) -> URLRequest {
        let strategy = commitStrategy == "vad" ? "vad" : "turn_prediction"
        let trimmedLanguage = language.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedLanguage = trimmedLanguage.isEmpty ? "de" : trimmedLanguage
        let vadSeconds = clampValue(vadSilenceThresholdSecs, 0.3, 3.0)
        let vadString = String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), vadSeconds)
        var components = URLComponents(string: "wss://api.elevenlabs.io/v1/speech-to-text/realtime")!
        components.queryItems = [
            URLQueryItem(name: "model_id", value: requiredModelId),
            URLQueryItem(name: "language_code", value: selectedLanguage),
            URLQueryItem(name: "audio_format", value: "pcm_16000"),
            URLQueryItem(name: "commit_strategy", value: strategy),
            URLQueryItem(name: "vad_silence_threshold_secs", value: vadString)
        ]
        var request = URLRequest(url: components.url!)
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        return request
    }

    public static func makeAudioMessage(pcm16kMono: Data) -> String {
        let payload: [String: Any] = [
            "message_type": "input_audio_chunk",
            "audio_base_64": pcm16kMono.base64EncodedString(),
            "commit": false,
            "sample_rate": 16000
        ]
        let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        return String(data: data, encoding: .utf8) ?? "{}"
    }
}

public enum ElevenLabsParserEvent: Equatable {
    case sessionStarted(sessionId: String, model: String)
    case partial(text: String, probability: Double?, timestampMs: Int64)
    case committed(text: String, timestampMs: Int64)
    case error(type: String, message: String, fatal: Bool)
    case fatal(String)
}

public struct ElevenLabsMessageParser {
    private static let fatalServerErrors: Set<String> = [
        "auth_error", "quota_exceeded", "unaccepted_terms", "invalid_request"
    ]

    public init() {}

    public mutating func consume(raw: Data, timestampMs: Int64) -> [ElevenLabsParserEvent] {
        guard let root = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let messageType = root["message_type"] as? String else {
            return []
        }
        switch messageType {
        case "session_started":
            let sessionId = root["session_id"] as? String ?? ""
            let config = root["config"] as? [String: Any]
            let model = config?["model_id"] as? String ?? ""
            if model.caseInsensitiveCompare(ElevenLabsProtocol.requiredModelId) != .orderedSame {
                let message = "Server returned unexpected model '\(model)' instead of '\(ElevenLabsProtocol.requiredModelId)'."
                return [.fatal(message)]
            }
            return [.sessionStarted(sessionId: sessionId, model: model)]

        case "partial_transcript":
            let text = root["text"] as? String ?? ""
            let probability = root["turn_probability"] as? Double
            return [.partial(text: text, probability: probability, timestampMs: timestampMs)]

        case "committed_transcript", "committed_transcript_with_timestamps":
            let text = (root["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return [] }
            return [.committed(text: text, timestampMs: timestampMs)]

        default:
            if let errorMessage = root["error"] as? String {
                let fatal = Self.fatalServerErrors.contains(messageType)
                if fatal {
                    return [.error(type: messageType, message: errorMessage, fatal: true)]
                }
                return [.error(type: messageType, message: errorMessage, fatal: false)]
            }
            return []
        }
    }
}

public final class ElevenLabsScribeClient: BaseSpeechToTextClient {
    private let webSocketFactory: WebSocketFactory

    public init(webSocketFactory: @escaping WebSocketFactory = { URLSessionWebSocketConnection(request: $0) }) {
        self.webSocketFactory = webSocketFactory
        super.init()
    }

    public override func runSessionLoop(
        apiKeyProvider: @escaping () -> String?,
        commitStrategy: String,
        vadSilenceThresholdSecs: Double,
        language: String,
        audio: AsyncStream<AudioChunk>
    ) async {
        var backoffMs = 1000
        let maxBackoffMs = 30_000

        while !Task.isCancelled {
            guard let apiKey = apiKeyProvider()?.trimmingCharacters(in: .whitespacesAndNewlines), !apiKey.isEmpty else {
                stateChanged?(.fatalError, "ElevenLabs API key missing in macOS Keychain.")
                errorReceived?("auth_error", "ElevenLabs API key not configured.", true)
                return
            }

            var fatalStop = false
            var connectedOnce = false
            let trimmedLanguage = language.trimmingCharacters(in: .whitespacesAndNewlines)
            let selectedLanguage = trimmedLanguage.isEmpty ? "de" : trimmedLanguage
            stateChanged?(.connecting, "Connecting to ElevenLabs Scribe v3 Live...")

            let request = ElevenLabsProtocol.makeRequest(
                apiKey: apiKey,
                commitStrategy: commitStrategy,
                vadSilenceThresholdSecs: vadSilenceThresholdSecs,
                language: selectedLanguage
            )
            let ws = webSocketFactory(request)
            ws.resume()

            let stateBox = SessionStateBox()
            let receiveTask = Task { [weak self] in
                guard let self = self else { return }
                var parser = ElevenLabsMessageParser()
                while !Task.isCancelled && !stateBox.finished {
                    do {
                        let message = try await ws.receive()
                        guard let data = WebSocketMessageCoding.data(from: message) else { continue }
                        let events = parser.consume(raw: data, timestampMs: currentTimestampMs())
                        for event in events {
                            switch event {
                            case .sessionStarted(let sessionId, let model):
                                stateBox.markStarted()
                                self.sessionStarted?(sessionId, model)
                            case .partial(let text, let probability, let timestampMs):
                                self.partialTranscript?(text, selectedLanguage, probability, timestampMs)
                            case .committed(let text, let timestampMs):
                                self.committedTranscript?(text, selectedLanguage, timestampMs)
                            case .error(let type, let message, let fatal):
                                self.errorReceived?(type, message, fatal)
                                if fatal {
                                    self.stateChanged?(.fatalError, "\(type): \(message)")
                                    stateBox.markFatal()
                                    ws.cancel(with: .normalClosure, reason: nil)
                                }
                            case .fatal(let message):
                                self.stateChanged?(.fatalError, message)
                                self.errorReceived?("model_mismatch", message, true)
                                stateBox.markFatal()
                                ws.cancel(with: .normalClosure, reason: nil)
                            }
                        }
                    } catch {
                        if !Task.isCancelled && !stateBox.finished && !stateBox.fatal {
                            self.errorReceived?("receive_error", error.localizedDescription, false)
                        }
                        break
                    }
                }
                stateBox.markFinished()
                ws.cancel(with: .normalClosure, reason: nil)
            }

            var waitedMs = 0
            while !stateBox.started && !stateBox.finished && !stateBox.fatal && !Task.isCancelled && waitedMs < 10_000 {
                try? await Task.sleep(nanoseconds: 20_000_000)
                waitedMs += 20
            }

            if stateBox.started && !stateBox.fatal && !Task.isCancelled {
                connectedOnce = true
                backoffMs = 1000
                stateChanged?(.connectedTransmitting, "LIVE · \(ElevenLabsProtocol.requiredModelId) (\(commitStrategy == "vad" ? "vad" : "turn_prediction"))")
                for await chunk in audio {
                    if Task.isCancelled || stateBox.fatal || stateBox.finished { break }
                    let payload = ElevenLabsProtocol.makeAudioMessage(pcm16kMono: chunk.pcm16kMono)
                    do {
                        try await ws.send(.string(payload))
                        audioStreamedSeconds?(Double(chunk.pcm16kMono.count) / 32000.0)
                    } catch {
                        if !Task.isCancelled && !stateBox.fatal {
                            errorReceived?("connection_error", error.localizedDescription, false)
                        }
                        break
                    }
                }
            }

            ws.cancel(with: .normalClosure, reason: Data("client_stop".utf8))
            receiveTask.cancel()
            _ = await receiveTask.value

            if stateBox.fatal {
                fatalStop = true
            }
            if Task.isCancelled || fatalStop { break }

            let jitter = Int.random(in: 0..<250)
            let delayMs = min(backoffMs, maxBackoffMs) + jitter
            stateChanged?(.reconnecting, String(format: "Reconnecting in %.1fs...", Double(delayMs) / 1000.0))
            try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
            if Task.isCancelled { break }
            backoffMs = connectedOnce ? 2000 : min(backoffMs * 2, maxBackoffMs)
        }

        if Task.isCancelled {
            stateChanged?(.disconnected, "Stopped")
        }
    }
}
