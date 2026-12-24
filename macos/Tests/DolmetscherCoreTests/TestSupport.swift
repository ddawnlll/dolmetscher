import Foundation
import Testing
@testable import DolmetscherCore

final class LockedValue<T> {
    private let lock = NSLock()
    private var storage: T

    init(_ value: T) {
        self.storage = value
    }

    func get() -> T {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func set(_ value: T) {
        lock.lock()
        storage = value
        lock.unlock()
    }

    func update(_ body: (inout T) -> Void) {
        lock.lock()
        body(&storage)
        lock.unlock()
    }
}

struct MockRequest {
    let url: URL
    let method: String
    let headers: [String: String]
    let body: Data?
}

final class MockURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var handlerStorage: ((MockRequest) throws -> (Int, [String: String], Data))?
    private static var requestsStorage: [MockRequest] = []

    static func reset() {
        lock.lock()
        handlerStorage = nil
        requestsStorage = []
        lock.unlock()
    }

    static func setHandler(_ handler: @escaping (MockRequest) throws -> (Int, [String: String], Data)) {
        lock.lock()
        handlerStorage = handler
        lock.unlock()
    }

    static var requests: [MockRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requestsStorage
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let mockRequest = Self.makeMockRequest(request)
        Self.lock.lock()
        Self.requestsStorage.append(mockRequest)
        let handler = Self.handlerStorage
        Self.lock.unlock()

        guard let handler = handler else {
            let error = NSError(domain: "MockURLProtocol", code: 1, userInfo: [NSLocalizedDescriptionKey: "No mock handler configured"])
            client?.urlProtocol(self, didFailWithError: error)
            return
        }

        do {
            let (status, headers, data) = try handler(mockRequest)
            let response = HTTPURLResponse(
                url: request.url ?? URL(string: "https://example.invalid")!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private static func makeMockRequest(_ request: URLRequest) -> MockRequest {
        var body: Data?
        if let httpBody = request.httpBody {
            body = httpBody
        } else if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                data.append(buffer, count: read)
            }
            body = data
        }
        return MockRequest(
            url: request.url!,
            method: request.httpMethod ?? "GET",
            headers: request.allHTTPHeaderFields ?? [:],
            body: body
        )
    }
}

func makeMockSession() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [MockURLProtocol.self]
    configuration.timeoutIntervalForRequest = 2.0
    return URLSession(configuration: configuration)
}

func fixturePCMData() throws -> Data {
    if let url = Bundle.module.url(forResource: "german_sample", withExtension: "pcm", subdirectory: "Fixtures") {
        return try Data(contentsOf: url)
    }
    if let url = Bundle.module.url(forResource: "german_sample", withExtension: "pcm") {
        return try Data(contentsOf: url)
    }
    throw NSError(domain: "Fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "german_sample.pcm fixture missing"])
}

func fixtureAudioChunks() throws -> [AudioChunk] {
    let pcm = try fixturePCMData()
    var chunks: [AudioChunk] = []
    var offset = 0
    let chunkSize = 3200
    while offset < pcm.count {
        let end = min(offset + chunkSize, pcm.count)
        let slice = pcm.subdata(in: offset..<end)
        chunks.append(AudioChunk(pcm16kMono: slice))
        offset = end
    }
    return chunks
}

func silentChunk(count: Int = 1) -> [AudioChunk] {
    (0..<count).map { _ in AudioChunk(pcm16kMono: Data(repeating: 0, count: 3200)) }
}

func eventually(timeout: TimeInterval = 3.0, condition: @escaping () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

final class FixtureAudioCapture: AudioCaptureSource {
    var formatDescription: String = "Fixture 16kHz mono PCM16"
    let chunks: [AudioChunk]
    let intervalNanoseconds: UInt64
    let keepOpen: Bool
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var startedTargetsStorage: [DiscordProcessInfo] = []
    private var stopCountStorage = 0

    init(chunks: [AudioChunk], intervalNanoseconds: UInt64 = 5_000_000, keepOpen: Bool = false) {
        self.chunks = chunks
        self.intervalNanoseconds = intervalNanoseconds
        self.keepOpen = keepOpen
    }

    var startedTargets: [DiscordProcessInfo] {
        lock.lock()
        defer { lock.unlock() }
        return startedTargetsStorage
    }

    var stopCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return stopCountStorage
    }

    func start(targetProcess: DiscordProcessInfo, onChunk: @escaping (AudioChunk) -> Void) throws {
        lock.lock()
        startedTargetsStorage.append(targetProcess)
        lock.unlock()
        let chunks = self.chunks
        let interval = intervalNanoseconds
        let keepOpen = self.keepOpen
        task = Task {
            for chunk in chunks {
                if Task.isCancelled { return }
                onChunk(chunk)
                if interval > 0 {
                    try? await Task.sleep(nanoseconds: interval)
                }
            }
            if keepOpen {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
            }
        }
    }

    func stop() {
        lock.lock()
        stopCountStorage += 1
        let current = task
        task = nil
        lock.unlock()
        current?.cancel()
    }
}

final class ScriptedSTTClient: BaseSpeechToTextClient {
    let committedText: String
    private let lock = NSLock()
    private var startedCount = 0
    private var endedCount = 0
    private var chunkCount = 0
    private var emitted = false
    private var languageStorage = "de"

    init(committedText: String = "Hallo, wie geht es dir?") {
        self.committedText = committedText
        super.init()
    }

    var startedSessions: Int {
        lock.lock(); defer { lock.unlock() }; return startedCount
    }

    var endedSessions: Int {
        lock.lock(); defer { lock.unlock() }; return endedCount
    }

    var receivedChunks: Int {
        lock.lock(); defer { lock.unlock() }; return chunkCount
    }

    var lastLanguage: String {
        lock.lock(); defer { lock.unlock() }; return languageStorage
    }

    override func runSessionLoop(
        apiKeyProvider: @escaping () -> String?,
        commitStrategy: String,
        vadSilenceThresholdSecs: Double,
        language: String,
        audio: AsyncStream<AudioChunk>
    ) async {
        markSessionStarted(language: language)
        sessionStarted?("mock-session", "mock-model")
        stateChanged?(.connectedTransmitting, "LIVE · Mock STT")

        for await chunk in audio {
            if Task.isCancelled { break }
            let shouldEmit = recordChunk(chunk)
            audioStreamedSeconds?(Double(chunk.pcm16kMono.count) / 32000.0)
            if shouldEmit {
                committedTranscript?(committedText, language, Int64(Date().timeIntervalSince1970 * 1000))
            }
        }

        markSessionEnded()
    }

    private func markSessionStarted(language: String) {
        lock.lock()
        startedCount += 1
        languageStorage = language
        lock.unlock()
    }

    private func recordChunk(_ chunk: AudioChunk) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        chunkCount += 1
        if !emitted && chunk.rmsLevel >= 0.0012 {
            emitted = true
            return true
        }
        return false
    }

    private func markSessionEnded() {
        lock.lock()
        endedCount += 1
        lock.unlock()
    }
}

final class ScriptedSTTRecorder {
    private let lock = NSLock()
    private var clients: [ScriptedSTTClient] = []
    let committedText: String

    init(committedText: String = "Hallo, wie geht es dir?") {
        self.committedText = committedText
    }

    func makeClient() -> SpeechToTextClient {
        let client = ScriptedSTTClient(committedText: committedText)
        lock.lock()
        clients.append(client)
        lock.unlock()
        return client
    }

    var createdClients: Int {
        lock.lock(); defer { lock.unlock() }; return clients.count
    }

    var totalStartedSessions: Int {
        lock.lock()
        let copy = clients
        lock.unlock()
        return copy.reduce(0) { $0 + $1.startedSessions }
    }

    var totalEndedSessions: Int {
        lock.lock()
        let copy = clients
        lock.unlock()
        return copy.reduce(0) { $0 + $1.endedSessions }
    }

    var lastLanguage: String? {
        lock.lock()
        let copy = clients
        lock.unlock()
        return copy.last?.lastLanguage
    }
}

final class ScriptedTranslationFactory: TranslationProviding {
    private let lock = NSLock()
    private var cache: [String: String] = [:]
    private var requestedTextsStorage: [String] = []
    private var requestedPairsStorage: [(source: String, target: String)] = []
    private var createCountStorage = 0

    var translationHandler: (String) async throws -> String

    init(handler: @escaping (String) async throws -> String = { text in "TR: \(text)" }) {
        self.translationHandler = handler
    }

    var requestedTexts: [String] {
        lock.lock(); defer { lock.unlock() }; return requestedTextsStorage
    }

    var requestedPairs: [(source: String, target: String)] {
        lock.lock(); defer { lock.unlock() }; return requestedPairsStorage
    }

    var createCount: Int {
        lock.lock(); defer { lock.unlock() }; return createCountStorage
    }

    func create(_ settings: AppSettings) -> TranslationProvider {
        lock.lock()
        createCountStorage += 1
        lock.unlock()
        return ScriptedTranslationProvider(owner: self)
    }

    func cached(kind: TranslationProviderKind, sourceLang: String, targetLang: String, text: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return cache[key(kind: kind, sourceLang: sourceLang, targetLang: targetLang, text: text)]
    }

    func putCached(kind: TranslationProviderKind, sourceLang: String, targetLang: String, text: String, translated: String) {
        lock.lock()
        cache[key(kind: kind, sourceLang: sourceLang, targetLang: targetLang, text: text)] = translated
        lock.unlock()
    }

    func clearSessionCache() {
        lock.lock()
        cache.removeAll()
        lock.unlock()
    }

    func warmUp(_ kind: TranslationProviderKind) async {}

    fileprivate func performTranslation(_ text: String, sourceLang: String, targetLang: String) async throws -> String {
        let handler = recordRequest(text, sourceLang: sourceLang, targetLang: targetLang)
        return try await handler(text)
    }

    private func recordRequest(_ text: String, sourceLang: String, targetLang: String) -> (String) async throws -> String {
        lock.lock()
        requestedTextsStorage.append(text)
        requestedPairsStorage.append((source: sourceLang, target: targetLang))
        let handler = translationHandler
        lock.unlock()
        return handler
    }

    private func key(kind: TranslationProviderKind, sourceLang: String, targetLang: String, text: String) -> String {
        "\(kind.rawValue):\(sourceLang):\(targetLang):\(text)"
    }
}

private struct ScriptedTranslationProvider: TranslationProvider {
    let owner: ScriptedTranslationFactory
    var displayName: String { "Scripted" }

    func translate(_ text: String, sourceLang: String, targetLang: String) async throws -> String {
        try await owner.performTranslation(text, sourceLang: sourceLang, targetLang: targetLang)
    }
}

final class StaticProcessListProvider: ProcessListProviding {
    let entries: [ProcessEntry]
    init(entries: [ProcessEntry]) { self.entries = entries }
    func listProcesses() -> [ProcessEntry] { entries }
}

func translationSettings(
    provider: TranslationProviderKind = .myMemory,
    openAiModel: String = "gpt-4o-mini"
) -> AppSettings {
    var s = AppSettings()
    s.translationProvider = provider
    s.openAiModel = openAiModel
    return s
}

final class FakeWebSocket: WebSocketConnection {
    let request: URLRequest
    private let lock = NSLock()
    private var queue: [URLSessionWebSocketTask.Message] = []
    private var pending: CheckedContinuation<URLSessionWebSocketTask.Message, Error>?
    private var failure: Error?
    private var sentStorage: [URLSessionWebSocketTask.Message] = []

    init(request: URLRequest) {
        self.request = request
    }

    var sentMessages: [URLSessionWebSocketTask.Message] {
        lock.lock(); defer { lock.unlock() }; return sentStorage
    }

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }; return failure != nil
    }

    func push(_ message: URLSessionWebSocketTask.Message) {
        lock.lock()
        if let continuation = pending {
            pending = nil
            lock.unlock()
            continuation.resume(returning: message)
            return
        }
        queue.append(message)
        lock.unlock()
    }

    func resume() {}

    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        try sendSync(message)
    }

    private func sendSync(_ message: URLSessionWebSocketTask.Message) throws {
        lock.lock()
        defer { lock.unlock() }
        if let failure = failure { throw failure }
        sentStorage.append(message)
    }

    func receive() async throws -> URLSessionWebSocketTask.Message {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if !queue.isEmpty {
                let message = queue.removeFirst()
                lock.unlock()
                continuation.resume(returning: message)
                return
            }
            if let failure = failure {
                lock.unlock()
                continuation.resume(throwing: failure)
                return
            }
            pending = continuation
            lock.unlock()
        }
    }

    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        lock.lock()
        let error = URLError(.cancelled)
        failure = error
        let waiter = pending
        pending = nil
        lock.unlock()
        waiter?.resume(throwing: error)
    }
}

final class WebSocketRecorder {
    private let lock = NSLock()
    private var sockets: [FakeWebSocket] = []
    private var requests: [URLRequest] = []
    var messagesToPush: [URLSessionWebSocketTask.Message] = []

    func factory() -> WebSocketFactory {
        return { [weak self] request in
            let socket = FakeWebSocket(request: request)
            let messages = self?.messagesToPush ?? []
            for message in messages {
                socket.push(message)
            }
            self?.lock.lock()
            self?.sockets.append(socket)
            self?.requests.append(request)
            self?.lock.unlock()
            return socket
        }
    }

    var lastSocket: FakeWebSocket? {
        lock.lock(); defer { lock.unlock() }; return sockets.last
    }

    var lastRequest: URLRequest? {
        lock.lock(); defer { lock.unlock() }; return requests.last
    }
}
