import Foundation
import Testing
@testable import DolmetscherCore

final class SttClientTests: XCTestCase {
    private func finishedAudioStream(_ chunks: [AudioChunk]) -> AsyncStream<AudioChunk> {
        var continuation: AsyncStream<AudioChunk>.Continuation!
        let stream = AsyncStream<AudioChunk> { continuation = $0 }
        for chunk in chunks { continuation.yield(chunk) }
        continuation.finish()
        return stream
    }

    private func emptyAudioStream() -> AsyncStream<AudioChunk> {
        finishedAudioStream([])
    }

    func testDeepgramRequestBuilder() async throws {
        let request = DeepgramProtocol.makeRequest(
            apiKey: "dg-key",
            model: "nova-3",
            commitStrategy: "turn_prediction",
            vadSilenceThresholdSecs: 0.35,
            language: "en"
        )
        XCTAssertEqual(request.url?.host, "api.deepgram.com")
        XCTAssertEqual(request.url?.path, "/v1/listen")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Token dg-key")
        let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let dict = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(dict["model"], "nova-3")
        XCTAssertEqual(dict["language"], "en")
        XCTAssertEqual(dict["encoding"], "linear16")
        XCTAssertEqual(dict["sample_rate"], "16000")
        XCTAssertEqual(dict["channels"], "1")
        XCTAssertEqual(dict["interim_results"], "true")
        XCTAssertEqual(dict["smart_format"], "true")
        XCTAssertEqual(dict["punctuate"], "true")
        XCTAssertEqual(dict["endpointing"], "350")
        XCTAssertEqual(dict["utterance_end_ms"], "1000")

        let germanOnly = DeepgramProtocol.makeRequest(
            apiKey: "dg",
            model: "custom",
            commitStrategy: "vad",
            vadSilenceThresholdSecs: 0.1,
            language: "de"
        )
        let dict2 = Dictionary(uniqueKeysWithValues: (URLComponents(url: germanOnly.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(dict2["language"], "de")
        XCTAssertEqual(dict2["model"], "custom")
        XCTAssertEqual(dict2["endpointing"], "250")
    }

    func testDeepgramStreamParserPartialCommittedAndErrors() async throws {
        var parser = DeepgramStreamParser()
        let partial = #"{"type":"Results","is_final":false,"speech_final":false,"channel":{"alternatives":[{"transcript":"Hallo","languages":["de"]}]}}"#
        let finalNotSpeech = #"{"type":"Results","is_final":true,"speech_final":false,"channel":{"alternatives":[{"transcript":"Hallo","languages":["de"]}]}}"#
        let finalSpeech = #"{"type":"Results","is_final":true,"speech_final":true,"channel":{"alternatives":[{"transcript":"Welt","languages":["de"]}]}}"#
        let utteranceEnd = #"{"type":"UtteranceEnd"}"#
        let error = #"{"type":"Error","message":"bad key"}"#

        XCTAssertEqual(parser.consume(raw: Data(partial.utf8), timestampMs: 10), [
            .partial(text: "Hallo", language: "de", timestampMs: 10)
        ])
        XCTAssertEqual(parser.consume(raw: Data(finalNotSpeech.utf8), timestampMs: 20), [
            .committed(text: "Hallo", language: "de", timestampMs: 20)
        ])
        XCTAssertEqual(parser.consume(raw: Data(finalSpeech.utf8), timestampMs: 30), [
            .committed(text: "Hallo Welt", language: "de", timestampMs: 30)
        ])
        XCTAssertEqual(parser.consume(raw: Data(utteranceEnd.utf8), timestampMs: 40), [])

        let more = #"{"type":"Results","is_final":true,"speech_final":false,"channel":{"alternatives":[{"transcript":"Wie geht es dir","languages":["de"]}]}}"#
        XCTAssertEqual(parser.consume(raw: Data(more.utf8), timestampMs: 50), [
            .committed(text: "Wie geht es dir", language: "de", timestampMs: 50)
        ])
        XCTAssertEqual(parser.consume(raw: Data(utteranceEnd.utf8), timestampMs: 60), [
            .committed(text: "Wie geht es dir", language: "de", timestampMs: 60)
        ])
        XCTAssertEqual(parser.consume(raw: Data(error.utf8), timestampMs: 70), [.error("bad key")])

        // Server-reported language metadata must not override the configured source language.
        let autoDetectMetadata = #"{"type":"Results","is_final":false,"channel":{"alternatives":[{"transcript":"Merhaba","languages":["tr"]}]}}"#
        XCTAssertEqual(parser.consume(raw: Data(autoDetectMetadata.utf8), timestampMs: 80), [
            .partial(text: "Merhaba", language: "de", timestampMs: 80)
        ])
        var turkishParser = DeepgramStreamParser(sourceLanguage: "tr")
        let turkish = #"{"type":"Results","is_final":false,"channel":{"alternatives":[{"transcript":"Merhaba","languages":["de"]}]}}"#
        XCTAssertEqual(turkishParser.consume(raw: Data(turkish.utf8), timestampMs: 90), [
            .partial(text: "Merhaba", language: "tr", timestampMs: 90)
        ])
        XCTAssertEqual(turkishParser.consume(raw: Data("{not json".utf8), timestampMs: 100), [])
    }

    func testDeepgramClientStreamsAudioAndEmitsTranscripts() async throws {
        let recorder = WebSocketRecorder()
        recorder.messagesToPush = [
            .string(#"{"type":"Results","is_final":false,"speech_final":false,"channel":{"alternatives":[{"transcript":"Hallo","languages":["de"]}]}}"#),
            .string(#"{"type":"Results","is_final":true,"speech_final":true,"channel":{"alternatives":[{"transcript":"Hallo Welt","languages":["de"]}]}}"#)
        ]
        let client = DeepgramLiveClient(model: "nova-3", webSocketFactory: recorder.factory())
        let partialExpectation = expectation(description: "partial")
        let committedExpectation = expectation(description: "committed")
        client.partialTranscript = { text, language, _, _ in
            if text == "Hallo", language == "de" { partialExpectation.fulfill() }
        }
        client.committedTranscript = { text, language, _ in
            if text == "Hallo Welt", language == "de" { committedExpectation.fulfill() }
        }

        let pcm = Data(repeating: 0x11, count: 3200)
        let audio = finishedAudioStream([AudioChunk(pcm16kMono: pcm)])
        let task = Task {
            await client.runSessionLoop(
                apiKeyProvider: { "dg-key" },
                commitStrategy: "turn_prediction",
                vadSilenceThresholdSecs: 0.35,
                language: "de",
                audio: audio
            )
        }
        await fulfillment(of: [partialExpectation, committedExpectation], timeout: 3.0)
        let socket = try XCTUnwrap(recorder.lastSocket)
        let sentAudio = await eventually(timeout: 2.0) {
            socket.sentMessages.contains(where: {
                if case .data = $0 { return true }
                return false
            })
        }
        XCTAssertTrue(sentAudio)
        task.cancel()
        await task.value

        let request = try XCTUnwrap(recorder.lastRequest)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Token dg-key")
        XCTAssertEqual(request.url?.host, "api.deepgram.com")
        let sent = socket.sentMessages
        XCTAssertTrue(sent.contains(where: {
            if case .data(let data) = $0 { return data == pcm }
            return false
        }))
        XCTAssertTrue(sent.contains(where: {
            if case .string(let string) = $0 { return string.contains("CloseStream") }
            return false
        }))
    }

    func testDeepgramErrorClassification() async throws {
        let payment = DeepgramProtocol.classifyConnectionError(NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "server returned HTTP 402"]))
        XCTAssertEqual(payment.type, "payment_required")
        XCTAssertTrue(payment.fatal)
        let auth = DeepgramProtocol.classifyConnectionError(NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "HTTP 401 unauthorized"]))
        XCTAssertEqual(auth.type, "auth_error")
        XCTAssertTrue(auth.fatal)
        let transient = DeepgramProtocol.classifyConnectionError(NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "network lost"]))
        XCTAssertEqual(transient.type, "connection_error")
        XCTAssertFalse(transient.fatal)
    }

    func testGroqWavAndMultipartRequestBuilder() async throws {
        let pcm = Data(repeating: 0x7F, count: 3200)
        let wav = GroqProtocol.wrapPcm16kAsWav(pcm)
        XCTAssertEqual(wav.count, 44 + 3200)
        XCTAssertEqual(String(data: wav.prefix(4), encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: wav.subdata(in: 8..<12), encoding: .ascii), "WAVE")
        XCTAssertEqual(String(data: wav.subdata(in: 36..<40), encoding: .ascii), "data")

        let request = GroqProtocol.makeRequest(apiKey: "gsk-test", pcm16kMono: pcm)
        XCTAssertEqual(request.url?.absoluteString, "https://api.groq.com/openai/v1/audio/transcriptions")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer gsk-test")
        XCTAssertTrue(request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") ?? false)
        let body = try XCTUnwrap(request.httpBody)
        let text = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(text.contains("name=\"file\"; filename=\"chunk.wav\""))
        XCTAssertTrue(text.contains("name=\"model\"\r\n\r\nwhisper-large-v3-turbo"))
        XCTAssertTrue(text.contains("name=\"language\"\r\n\r\nde"))
        XCTAssertTrue(text.contains("name=\"response_format\"\r\n\r\njson"))
        XCTAssertTrue(text.contains("name=\"temperature\"\r\n\r\n0"))
        XCTAssertNotNil(body.range(of: Data("RIFF".utf8)))

        let englishRequest = GroqProtocol.makeRequest(apiKey: "gsk-test", pcm16kMono: pcm, language: "en")
        let englishBody = try XCTUnwrap(englishRequest.httpBody)
        XCTAssertTrue(String(decoding: englishBody, as: UTF8.self).contains("name=\"language\"\r\n\r\nen"))
    }

    func testGroqClientTranscribesSpeechAndSilence() async throws {
        MockURLProtocol.reset()
        defer { MockURLProtocol.reset() }
        let streamedSeconds = LockedValue(0.0)

        MockURLProtocol.setHandler { request in
            XCTAssertEqual(request.method, "POST")
            XCTAssertEqual(request.url.host, "api.groq.com")
            XCTAssertEqual(request.url.path, "/openai/v1/audio/transcriptions")
            XCTAssertEqual(request.headers.first(where: { $0.key.caseInsensitiveCompare("Authorization") == .orderedSame })?.value, "Bearer gsk-test")
            let text = String(decoding: request.body ?? Data(), as: UTF8.self)
            XCTAssertTrue(text.contains("filename=\"chunk.wav\""))
            return (200, [:], Data(#"{"text":"Hallo"}"#.utf8))
        }

        let client = GroqCloudSttClient(session: makeMockSession())
        let committedExpectation = expectation(description: "groq committed")
        let audioExpectation = expectation(description: "groq audio seconds")
        client.committedTranscript = { text, language, _ in
            if text == "Hallo", language == "de" { committedExpectation.fulfill() }
        }
        client.audioStreamedSeconds = { seconds in
            streamedSeconds.update { $0 += seconds }
            audioExpectation.fulfill()
        }

        let chunks = try fixtureAudioChunks() + silentChunk(count: 6)
        await client.runSessionLoop(
            apiKeyProvider: { "gsk-test" },
            commitStrategy: "turn_prediction",
            vadSilenceThresholdSecs: 0.35,
            language: "de",
            audio: finishedAudioStream(chunks)
        )
        await fulfillment(of: [committedExpectation, audioExpectation], timeout: 3.0)
        let seconds = streamedSeconds.get()
        XCTAssertEqual(seconds, 1.3, accuracy: 0.01)
        XCTAssertEqual(MockURLProtocol.requests.count, 1)
    }

    func testGroqMissingKeyReportsFatalAuthError() async throws {
        let client = GroqCloudSttClient(session: makeMockSession())
        let expectation = expectation(description: "missing key")
        client.errorReceived = { type, _, fatal in
            if type == "auth_error", fatal { expectation.fulfill() }
        }
        await client.runSessionLoop(
            apiKeyProvider: { nil },
            commitStrategy: "turn_prediction",
            vadSilenceThresholdSecs: 0.35,
            language: "de",
            audio: emptyAudioStream()
        )
        await fulfillment(of: [expectation], timeout: 2.0)
        XCTAssertTrue(MockURLProtocol.requests.isEmpty)
    }

    func testGroqHTTP401IsFatal() async throws {
        MockURLProtocol.reset()
        defer { MockURLProtocol.reset() }
        MockURLProtocol.setHandler { _ in
            (401, [:], Data(#"{"error":"bad key"}"#.utf8))
        }
        let client = GroqCloudSttClient(session: makeMockSession())
        let authExpectation = expectation(description: "auth fatal")
        let stateExpectation = expectation(description: "fatal state")
        client.errorReceived = { type, _, fatal in
            if type == "auth_error", fatal { authExpectation.fulfill() }
        }
        client.stateChanged = { state, _ in
            if state == .fatalError { stateExpectation.fulfill() }
        }
        let chunks = try fixtureAudioChunks() + silentChunk(count: 6)
        await client.runSessionLoop(
            apiKeyProvider: { "bad-key" },
            commitStrategy: "turn_prediction",
            vadSilenceThresholdSecs: 0.35,
            language: "de",
            audio: finishedAudioStream(chunks)
        )
        await fulfillment(of: [authExpectation, stateExpectation], timeout: 3.0)
    }

    func testElevenLabsRequestBuilder() async throws {
        let request = ElevenLabsProtocol.makeRequest(
            apiKey: "xi-key",
            commitStrategy: "vad",
            vadSilenceThresholdSecs: 0.35,
            language: "es"
        )
        XCTAssertEqual(request.url?.host, "api.elevenlabs.io")
        XCTAssertEqual(request.url?.path, "/v1/speech-to-text/realtime")
        XCTAssertEqual(request.value(forHTTPHeaderField: "xi-api-key"), "xi-key")
        let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let dict = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(dict["model_id"], "scribe_v3_live")
        XCTAssertEqual(dict["language_code"], "es")
        XCTAssertEqual(dict["audio_format"], "pcm_16000")
        XCTAssertEqual(dict["commit_strategy"], "vad")
        XCTAssertEqual(dict["vad_silence_threshold_secs"], "0.4")
    }

    func testElevenLabsMessageParser() async throws {
        var parser = ElevenLabsMessageParser()
        let started = #"{"message_type":"session_started","session_id":"sess-1","config":{"model_id":"scribe_v3_live"}}"#
        XCTAssertEqual(parser.consume(raw: Data(started.utf8), timestampMs: 1), [
            .sessionStarted(sessionId: "sess-1", model: "scribe_v3_live")
        ])
        let partial = #"{"message_type":"partial_transcript","text":"Hallo","turn_probability":0.75}"#
        XCTAssertEqual(parser.consume(raw: Data(partial.utf8), timestampMs: 2), [
            .partial(text: "Hallo", probability: 0.75, timestampMs: 2)
        ])
        let committed = #"{"message_type":"committed_transcript","text":" Hallo Welt "}"#
        XCTAssertEqual(parser.consume(raw: Data(committed.utf8), timestampMs: 3), [
            .committed(text: "Hallo Welt", timestampMs: 3)
        ])
        let timestamped = #"{"message_type":"committed_transcript_with_timestamps","text":"Servus"}"#
        XCTAssertEqual(parser.consume(raw: Data(timestamped.utf8), timestampMs: 4), [
            .committed(text: "Servus", timestampMs: 4)
        ])
        let fatalError = #"{"message_type":"auth_error","error":"bad key"}"#
        XCTAssertEqual(parser.consume(raw: Data(fatalError.utf8), timestampMs: 5), [
            .error(type: "auth_error", message: "bad key", fatal: true)
        ])
        let nonfatal = #"{"message_type":"rate_limited","error":"slow down"}"#
        XCTAssertEqual(parser.consume(raw: Data(nonfatal.utf8), timestampMs: 6), [
            .error(type: "rate_limited", message: "slow down", fatal: false)
        ])
        let mismatch = #"{"message_type":"session_started","session_id":"s","config":{"model_id":"other"}}"#
        let mismatchEvents = parser.consume(raw: Data(mismatch.utf8), timestampMs: 7)
        if case .fatal(let message)? = mismatchEvents.first {
            XCTAssertTrue(message.contains("unexpected model"))
        } else {
            XCTFail("expected fatal model mismatch")
        }
        XCTAssertEqual(parser.consume(raw: Data("{}".utf8), timestampMs: 8), [])
    }

    func testElevenLabsClientHandshakeAudioAndTranscripts() async throws {
        let recorder = WebSocketRecorder()
        recorder.messagesToPush = [
            .string(#"{"message_type":"session_started","session_id":"sess-42","config":{"model_id":"scribe_v3_live"}}"#),
            .string(#"{"message_type":"partial_transcript","text":"Hallo","turn_probability":0.8}"#),
            .string(#"{"message_type":"committed_transcript","text":"Hallo Welt"}"#)
        ]
        let client = ElevenLabsScribeClient(webSocketFactory: recorder.factory())
        let partialExpectation = expectation(description: "eleven partial")
        let committedExpectation = expectation(description: "eleven committed")
        client.partialTranscript = { text, language, prob, _ in
            if text == "Hallo", language == "de", prob == 0.8 { partialExpectation.fulfill() }
        }
        client.committedTranscript = { text, language, _ in
            if text == "Hallo Welt", language == "de" { committedExpectation.fulfill() }
        }

        let pcm = Data(repeating: 0x22, count: 3200)
        let audio = finishedAudioStream([AudioChunk(pcm16kMono: pcm)])
        let task = Task {
            await client.runSessionLoop(
                apiKeyProvider: { "xi-key" },
                commitStrategy: "turn_prediction",
                vadSilenceThresholdSecs: 0.35,
                language: "de",
                audio: audio
            )
        }
        await fulfillment(of: [partialExpectation, committedExpectation], timeout: 4.0)
        let socket = try XCTUnwrap(recorder.lastSocket)
        let sentAudio = await eventually(timeout: 2.0) { !socket.sentMessages.isEmpty }
        XCTAssertTrue(sentAudio)
        task.cancel()
        await task.value

        let request = try XCTUnwrap(recorder.lastRequest)
        XCTAssertEqual(request.value(forHTTPHeaderField: "xi-api-key"), "xi-key")
        let audioMessages = socket.sentMessages.compactMap { message -> [String: Any]? in
            guard case .string(let string) = message else { return nil }
            return try? JSONSerialization.jsonObject(with: Data(string.utf8)) as? [String: Any]
        }
        let first = try XCTUnwrap(audioMessages.first)
        XCTAssertEqual(first["message_type"] as? String, "input_audio_chunk")
        XCTAssertEqual(first["sample_rate"] as? Int, 16000)
        XCTAssertEqual(first["audio_base_64"] as? String, pcm.base64EncodedString())
    }

    func testElevenLabsMissingKeyReportsFatalAuthError() async throws {
        let client = ElevenLabsScribeClient(webSocketFactory: { _ in FakeWebSocket(request: URLRequest(url: URL(string: "wss://example.invalid")!)) })
        let expectation = expectation(description: "eleven missing key")
        client.errorReceived = { type, _, fatal in
            if type == "auth_error", fatal { expectation.fulfill() }
        }
        await client.runSessionLoop(
            apiKeyProvider: { "" },
            commitStrategy: "turn_prediction",
            vadSilenceThresholdSecs: 0.35,
            language: "de",
            audio: emptyAudioStream()
        )
        await fulfillment(of: [expectation], timeout: 2.0)
    }
}
