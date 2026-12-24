import Foundation

public enum ScribeConnectionState: Sendable {
    case disconnected
    case connecting
    case connectedTransmitting
    case reconnecting
    case fatalError
}

public protocol WebSocketConnection: AnyObject {
    func resume()
    func send(_ message: URLSessionWebSocketTask.Message) async throws
    func receive() async throws -> URLSessionWebSocketTask.Message
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
}

public typealias WebSocketFactory = (URLRequest) -> WebSocketConnection

public final class URLSessionWebSocketConnection: WebSocketConnection {
    private let session: URLSession
    private let task: URLSessionWebSocketTask

    public init(request: URLRequest, session: URLSession = .shared) {
        self.session = session
        self.task = session.webSocketTask(with: request)
    }

    public func resume() {
        task.resume()
    }

    public func send(_ message: URLSessionWebSocketTask.Message) async throws {
        try await task.send(message)
    }

    public func receive() async throws -> URLSessionWebSocketTask.Message {
        try await task.receive()
    }

    public func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        task.cancel(with: closeCode, reason: reason)
    }
}

public enum WebSocketMessageCoding {
    public static func data(from message: URLSessionWebSocketTask.Message) -> Data? {
        switch message {
        case .data(let data): return data
        case .string(let string): return Data(string.utf8)
        @unknown default: return nil
        }
    }

    public static func string(from message: URLSessionWebSocketTask.Message) -> String? {
        switch message {
        case .data(let data): return String(data: data, encoding: .utf8)
        case .string(let string): return string
        @unknown default: return nil
        }
    }
}

public protocol SpeechToTextClient: AnyObject {
    var stateChanged: ((ScribeConnectionState, String) -> Void)? { get set }
    var sessionStarted: ((String, String) -> Void)? { get set }
    var partialTranscript: ((String, String, Double?, Int64) -> Void)? { get set }
    var committedTranscript: ((String, String, Int64) -> Void)? { get set }
    var errorReceived: ((String, String, Bool) -> Void)? { get set }
    var audioStreamedSeconds: ((Double) -> Void)? { get set }

    func runSessionLoop(
        apiKeyProvider: @escaping () -> String?,
        commitStrategy: String,
        vadSilenceThresholdSecs: Double,
        language: String,
        audio: AsyncStream<AudioChunk>
    ) async
}

open class BaseSpeechToTextClient: SpeechToTextClient {
    public var stateChanged: ((ScribeConnectionState, String) -> Void)?
    public var sessionStarted: ((String, String) -> Void)?
    public var partialTranscript: ((String, String, Double?, Int64) -> Void)?
    public var committedTranscript: ((String, String, Int64) -> Void)?
    public var errorReceived: ((String, String, Bool) -> Void)?
    public var audioStreamedSeconds: ((Double) -> Void)?

    public init() {}

    open func runSessionLoop(
        apiKeyProvider: @escaping () -> String?,
        commitStrategy: String,
        vadSilenceThresholdSecs: Double,
        language: String,
        audio: AsyncStream<AudioChunk>
    ) async {
        fatalError("Subclasses must override runSessionLoop")
    }
}

func currentTimestampMs() -> Int64 {
    Int64(Date().timeIntervalSince1970 * 1000)
}

func clampValue(_ value: Double, _ low: Double, _ high: Double) -> Double {
    min(max(value, low), high)
}

final class ProtectedFlag {
    private let lock = NSLock()
    private var valueStorage = false

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return valueStorage
    }

    func set() {
        lock.lock()
        valueStorage = true
        lock.unlock()
    }

    func testAndSet() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let old = valueStorage
        valueStorage = true
        return old
    }
}

final class SessionStateBox {
    private let lock = NSLock()
    private var startedStorage = false
    private var finishedStorage = false
    private var fatalStorage = false

    var started: Bool {
        lock.lock(); defer { lock.unlock() }; return startedStorage
    }
    var finished: Bool {
        lock.lock(); defer { lock.unlock() }; return finishedStorage
    }
    var fatal: Bool {
        lock.lock(); defer { lock.unlock() }; return fatalStorage
    }
    func markStarted() {
        lock.lock(); startedStorage = true; lock.unlock()
    }
    func markFinished() {
        lock.lock(); finishedStorage = true; lock.unlock()
    }
    func markFatal() {
        lock.lock(); fatalStorage = true; lock.unlock()
    }
}
