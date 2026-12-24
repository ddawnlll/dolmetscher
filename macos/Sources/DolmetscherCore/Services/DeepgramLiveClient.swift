import Foundation

public enum DeepgramProtocol {
    public static func makeRequest(
        apiKey: String,
        model: String,
        commitStrategy: String,
        vadSilenceThresholdSecs: Double,
        language: String
    ) -> URLRequest {
        let endpointingMs = Int(clampValue((vadSilenceThresholdSecs * 1000.0).rounded(), 250, 1500))
        let trimmedLanguage = language.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedLanguage = trimmedLanguage.isEmpty ? "de" : trimmedLanguage
        var components = URLComponents(string: "wss://api.deepgram.com/v1/listen")!
        components.queryItems = [
            URLQueryItem(name: "model", value: model.isEmpty ? "nova-3" : model),
            URLQueryItem(name: "language", value: selectedLanguage),
            URLQueryItem(name: "encoding", value: "linear16"),
            URLQueryItem(name: "sample_rate", value: "16000"),
            URLQueryItem(name: "channels", value: "1"),
            URLQueryItem(name: "interim_results", value: "true"),
            URLQueryItem(name: "smart_format", value: "true"),
            URLQueryItem(name: "punctuate", value: "true"),
            URLQueryItem(name: "endpointing", value: String(endpointingMs)),
            URLQueryItem(name: "utterance_end_ms", value: "1000")
        ]
        var request = URLRequest(url: components.url!)
        request.setValue("Token \(apiKey)", forHTTPHeaderField: "Authorization")
        return request
    }

    public static func classifyConnectionError(_ error: Error) -> (type: String, message: String, fatal: Bool) {
        let message = (error as NSError).localizedDescription
        let lower = message.lowercased()
        if lower.contains("402") {
            return (
                "payment_required",
                "Deepgram HTTP 402: Project has insufficient credits (activate free credits or add funds at console.deepgram.com).",
                true
            )
        }
        if lower.contains("401") || lower.contains("403") {
            return (
                "auth_error",
                "Deepgram authentication failed (HTTP 401/403). Check API key in Settings.",
                true
            )
        }
        return ("connection_error", message, false)
    }
}

public enum DeepgramParserEvent: Equatable {
    case partial(text: String, language: String, timestampMs: Int64)
    case committed(text: String, language: String, timestampMs: Int64)
    case error(String)
}

public struct DeepgramStreamParser {
    public let language: String
    private var finalSegments: [String] = []

    public init(sourceLanguage: String = "de") {
        let trimmed = sourceLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        self.language = trimmed.isEmpty ? "de" : trimmed
    }

    public mutating func consume(raw: Data, timestampMs: Int64) -> [DeepgramParserEvent] {
        var events: [DeepgramParserEvent] = []
        guard let root = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
            return events
        }
        let type = root["type"] as? String ?? ""

        switch type {
        case "Results":
            let isFinal = root["is_final"] as? Bool ?? false
            let speechFinal = root["speech_final"] as? Bool ?? false
            var transcript = ""
            if let channel = root["channel"] as? [String: Any],
               let alternatives = channel["alternatives"] as? [[String: Any]],
               let first = alternatives.first {
                transcript = (first["transcript"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            }

            if !transcript.isEmpty {
                if isFinal {
                    finalSegments.append(transcript)
                    let combined = finalSegments.joined(separator: " ")
                    if speechFinal {
                        events.append(.committed(text: combined, language: language, timestampMs: timestampMs))
                        finalSegments.removeAll()
                    } else {
                        events.append(.committed(text: combined, language: language, timestampMs: timestampMs))
                        if finalSegments.count >= 3 {
                            finalSegments.removeFirst()
                        }
                    }
                } else {
                    let combined: String
                    if finalSegments.isEmpty {
                        combined = transcript
                    } else {
                        combined = finalSegments.joined(separator: " ") + " " + transcript
                    }
                    events.append(.partial(text: combined, language: language, timestampMs: timestampMs))
                }
            } else if speechFinal {
                if let flushed = flushCommitted(timestampMs: timestampMs) {
                    events.append(flushed)
                }
            }

        case "UtteranceEnd":
            if let flushed = flushCommitted(timestampMs: timestampMs) {
                events.append(flushed)
            }

        case "Error":
            let message = root["message"] as? String
                ?? String(data: raw, encoding: .utf8)
                ?? "Deepgram error"
            events.append(.error(message))

        default:
            break
        }
        return events
    }

    public mutating func flushCommitted(language: String? = nil, timestampMs: Int64) -> DeepgramParserEvent? {
        guard !finalSegments.isEmpty else { return nil }
        let full = finalSegments.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        finalSegments.removeAll()
        guard !full.isEmpty else { return nil }
        return .committed(text: full, language: language ?? self.language, timestampMs: timestampMs)
    }
}

public final class DeepgramLiveClient: BaseSpeechToTextClient {
    private let model: String
    private let webSocketFactory: WebSocketFactory

    public init(
        model: String = "nova-3",
        webSocketFactory: @escaping WebSocketFactory = { URLSessionWebSocketConnection(request: $0) }
    ) {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = trimmed.isEmpty ? "nova-3" : trimmed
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
            guard let rawKey = apiKeyProvider()?.trimmingCharacters(in: .whitespacesAndNewlines), !rawKey.isEmpty else {
                stateChanged?(.fatalError, "Deepgram API key missing in macOS Keychain.")
                errorReceived?("auth_error", "Deepgram API key not configured.", true)
                return
            }

            var connectedOnce = false
            var fatalStop = false
            stateChanged?(.connecting, "Connecting to Deepgram (\(model))...")
            let request = DeepgramProtocol.makeRequest(
                apiKey: rawKey,
                model: model,
                commitStrategy: commitStrategy,
                vadSilenceThresholdSecs: vadSilenceThresholdSecs,
                language: language
            )
            let ws = webSocketFactory(request)
            ws.resume()
            connectedOnce = true
            backoffMs = 1000
            sessionStarted?("deepgram", model)
            stateChanged?(.connectedTransmitting, "LIVE · Deepgram \(model)")

            let fatal = ProtectedFlag()
            let parserBox = ParserBox(sourceLanguage: language)
            let currentModel = model

            await withTaskGroup(of: Void.self) { group in
                group.addTask { [weak self] in
                    guard let self = self else { return }
                    for await chunk in audio {
                        if Task.isCancelled || fatal.value { break }
                        do {
                            try await ws.send(.data(chunk.pcm16kMono))
                            self.audioStreamedSeconds?(Double(chunk.pcm16kMono.count) / 32000.0)
                        } catch {
                            if !Task.isCancelled && !fatal.value {
                                let classified = DeepgramProtocol.classifyConnectionError(error)
                                if classified.fatal {
                                    fatal.set()
                                    self.stateChanged?(.fatalError, classified.message)
                                    self.errorReceived?(classified.type, classified.message, true)
                                    ws.cancel(with: .normalClosure, reason: nil)
                                } else {
                                    self.errorReceived?(classified.type, classified.message, false)
                                }
                            }
                            break
                        }
                    }
                    if !fatal.value && !Task.isCancelled {
                        _ = try? await ws.send(.string("{\"type\":\"CloseStream\"}"))
                    }
                    ws.cancel(with: .normalClosure, reason: nil)
                }

                group.addTask { [weak self] in
                    guard let self = self else { return }
                    while !Task.isCancelled && !fatal.value {
                        do {
                            let message = try await ws.receive()
                            guard let data = WebSocketMessageCoding.data(from: message) else { continue }
                            let timestamp = currentTimestampMs()
                            let events = parserBox.consume(raw: data, timestampMs: timestamp)
                            for event in events {
                                switch event {
                                case .partial(let text, let language, let timestampMs):
                                    self.partialTranscript?(text, language, nil, timestampMs)
                                case .committed(let text, let language, let timestampMs):
                                    self.committedTranscript?(text, language, timestampMs)
                                case .error(let message):
                                    fatal.set()
                                    self.stateChanged?(.fatalError, message)
                                    self.errorReceived?("deepgram_error", message, true)
                                    ws.cancel(with: .normalClosure, reason: nil)
                                }
                            }
                        } catch {
                            if !Task.isCancelled && !fatal.value {
                                let classified = DeepgramProtocol.classifyConnectionError(error)
                                if classified.fatal {
                                    fatal.set()
                                    self.stateChanged?(.fatalError, classified.message)
                                    self.errorReceived?(classified.type, classified.message, true)
                                } else {
                                    self.errorReceived?(classified.type, classified.message, false)
                                }
                            }
                            break
                        }
                    }
                    ws.cancel(with: .normalClosure, reason: nil)
                }

                await group.waitForAll()
            }

            if fatal.value {
                fatalStop = true
            }
            _ = connectedOnce

            if Task.isCancelled || fatalStop { break }
            let jitter = Int.random(in: 0..<250)
            let delayMs = min(backoffMs, maxBackoffMs) + jitter
            stateChanged?(.reconnecting, String(format: "Reconnecting Deepgram in %.1fs...", Double(delayMs) / 1000.0))
            try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
            if Task.isCancelled { break }
            backoffMs = connectedOnce ? 2000 : min(backoffMs * 2, maxBackoffMs)
            _ = currentModel
        }
    }

    private final class ParserBox {
        private let lock = NSLock()
        private var parser: DeepgramStreamParser

        init(sourceLanguage: String) {
            parser = DeepgramStreamParser(sourceLanguage: sourceLanguage)
        }

        func consume(raw: Data, timestampMs: Int64) -> [DeepgramParserEvent] {
            lock.lock()
            defer { lock.unlock() }
            return parser.consume(raw: raw, timestampMs: timestampMs)
        }
    }
}
