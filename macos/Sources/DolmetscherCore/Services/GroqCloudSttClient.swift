import Foundation

public enum GroqProtocol {
    public static let modelId = "whisper-large-v3-turbo"
    public static let endpoint = URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!

    public static func wrapPcm16kAsWav(_ pcm: Data) -> Data {
        var wav = Data()
        wav.reserveCapacity(44 + pcm.count)
        wav.appendASCII("RIFF")
        appendLE32(&wav, UInt32(36 + pcm.count))
        wav.appendASCII("WAVE")
        wav.appendASCII("fmt ")
        appendLE32(&wav, 16)
        appendLE16(&wav, 1)      // PCM
        appendLE16(&wav, 1)      // mono
        appendLE32(&wav, 16000)
        appendLE32(&wav, 32000)
        appendLE16(&wav, 2)
        appendLE16(&wav, 16)
        wav.appendASCII("data")
        appendLE32(&wav, UInt32(pcm.count))
        wav.append(pcm)
        return wav
    }

    public static func makeRequest(apiKey: String, pcm16kMono: Data, language: String = "de") -> URLRequest {
        let boundary = "DolmetscherBoundary-\(UUID().uuidString)"
        let trimmedLanguage = language.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedLanguage = trimmedLanguage.isEmpty ? "de" : trimmedLanguage
        let wav = wrapPcm16kAsWav(pcm16kMono)
        var body = Data()

        func appendField(name: String, value: String) {
            body.appendASCII("--\(boundary)\r\n")
            body.appendASCII("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            body.appendASCII(value)
            body.appendASCII("\r\n")
        }

        body.appendASCII("--\(boundary)\r\n")
        body.appendASCII("Content-Disposition: form-data; name=\"file\"; filename=\"chunk.wav\"\r\n")
        body.appendASCII("Content-Type: audio/wav\r\n\r\n")
        body.append(wav)
        body.appendASCII("\r\n")
        appendField(name: "model", value: modelId)
        appendField(name: "language", value: selectedLanguage)
        appendField(name: "response_format", value: "json")
        appendField(name: "temperature", value: "0")
        body.appendASCII("--\(boundary)--\r\n")

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    public static func parseResponse(_ data: Data) throws -> String {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = root["text"] as? String else {
            throw TranslationError.invalidResponse("Groq")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func appendLE16(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
    }

    private static func appendLE32(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }
}

private extension Data {
    mutating func appendASCII(_ string: String) {
        append(string.data(using: .ascii) ?? Data())
    }
}

public final class GroqCloudSttClient: BaseSpeechToTextClient {
    private static let speechThreshold = 0.0012
    private let session: URLSession

    public init(session: URLSession = TranslationHTTP.makeSession(timeout: 12.0)) {
        self.session = session
        super.init()
    }

    public override func runSessionLoop(
        apiKeyProvider: @escaping () -> String?,
        commitStrategy: String,
        vadSilenceThresholdSecs: Double,
        language: String,
        audio: AsyncStream<AudioChunk>
    ) async {
        guard let apiKey = apiKeyProvider()?.trimmingCharacters(in: .whitespacesAndNewlines), !apiKey.isEmpty else {
            stateChanged?(.fatalError, "Groq API key missing. Get a free key at console.groq.com and save in Settings.")
            errorReceived?("auth_error", "Groq API key not configured.", true)
            return
        }

        let trimmedLanguage = language.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedLanguage = trimmedLanguage.isEmpty ? "de" : trimmedLanguage

        sessionStarted?("groq", GroqProtocol.modelId)
        stateChanged?(.connectedTransmitting, "LIVE · Groq Cloud (Free Tier)")

        let pauseCommitMs = Int(clampValue((vadSilenceThresholdSecs * 1000.0).rounded(), 400, 2000))
        var speechBuffer = Data()
        speechBuffer.reserveCapacity(32_000 * 15)
        var inSpeech = false
        var silentMs = 0
        var speechMs = 0
        var sincePartialMs = 0

        for await chunk in audio {
            if Task.isCancelled { break }
            let hasAudio = chunk.rmsLevel >= Self.speechThreshold
            if hasAudio {
                if !inSpeech { inSpeech = true }
                silentMs = 0
                speechMs += 100
                sincePartialMs += 100
                speechBuffer.append(chunk.pcm16kMono)

                if sincePartialMs >= 1400 && speechMs >= 1000 && speechMs < 14000 {
                    sincePartialMs = 0
                    let snapshot = speechBuffer
                    Task { [weak self] in
                        guard let self = self else { return }
                        await self.transcribe(apiKey: apiKey, pcm: snapshot, isFinal: false, language: selectedLanguage)
                    }
                }

                if speechMs >= 12000 {
                    let pcm = speechBuffer
                    speechBuffer.removeAll(keepingCapacity: true)
                    speechMs = 0
                    sincePartialMs = 0
                    await transcribe(apiKey: apiKey, pcm: pcm, isFinal: true, language: selectedLanguage)
                }
            } else if inSpeech {
                silentMs += 100
                speechBuffer.append(chunk.pcm16kMono)
                if silentMs >= pauseCommitMs {
                    let pcm = speechBuffer
                    speechBuffer.removeAll(keepingCapacity: true)
                    inSpeech = false
                    silentMs = 0
                    speechMs = 0
                    sincePartialMs = 0
                    if pcm.count >= 9600 {
                        await transcribe(apiKey: apiKey, pcm: pcm, isFinal: true, language: selectedLanguage)
                    }
                }
            }
        }

        if inSpeech && speechBuffer.count >= 9600 && !Task.isCancelled {
            await transcribe(apiKey: apiKey, pcm: speechBuffer, isFinal: true, language: selectedLanguage)
        }
    }

    private func transcribe(apiKey: String, pcm: Data, isFinal: Bool, language: String) async {
        do {
            let request = GroqProtocol.makeRequest(apiKey: apiKey, pcm16kMono: pcm, language: language)
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                errorReceived?("groq_error", "Groq returned a non-HTTP response.", false)
                return
            }
            if !(200..<300).contains(http.statusCode) {
                let raw = String(data: data, encoding: .utf8) ?? ""
                let truncated = raw.count > 180 ? String(raw.prefix(180)) : raw
                let message = "Groq HTTP \(http.statusCode): \(truncated)"
                let fatal = http.statusCode == 401 || http.statusCode == 403
                if fatal {
                    stateChanged?(.fatalError, message)
                }
                errorReceived?(fatal ? "auth_error" : "groq_error", message, fatal)
                return
            }

            if isFinal {
                audioStreamedSeconds?(Double(pcm.count) / 32000.0)
            }
            let text = try GroqProtocol.parseResponse(data)
            if text.isEmpty { return }
            if isFinal {
                committedTranscript?(text, language, currentTimestampMs())
            } else {
                partialTranscript?(text, language, nil, currentTimestampMs())
            }
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled {
                errorReceived?("groq_error", error.localizedDescription, false)
            }
        }
    }
}
