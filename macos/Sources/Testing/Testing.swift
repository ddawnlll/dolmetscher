import Foundation
#if canImport(Darwin)
import Darwin
#endif

public struct TestFailure: Error, CustomStringConvertible, Sendable {
    public let message: String
    public let file: StaticString
    public let line: UInt

    public init(message: String, file: StaticString, line: UInt) {
        self.message = message
        self.file = file
        self.line = line
    }

    public var description: String { "\(file):\(line): error: \(message)" }
}

private final class TestContext {
    let suite: String
    let method: String
    private let lock = NSLock()
    private var failuresStorage: [String] = []
    private var finished = false

    init(suite: String, method: String) {
        self.suite = suite
        self.method = method
    }

    var failures: [String] {
        lock.lock()
        defer { lock.unlock() }
        return failuresStorage
    }

    func recordFailure(_ message: String, file: StaticString, line: UInt) {
        let formatted = "\(file):\(line): error: \(message)"
        lock.lock()
        if !finished {
            failuresStorage.append(formatted)
        }
        let isFinished = finished
        lock.unlock()
        if isFinished {
            FileHandle.standardError.write(Data("\(formatted) (reported after test finished)\n".utf8))
        }
    }

    func finish() -> [String] {
        lock.lock()
        finished = true
        let result = failuresStorage
        lock.unlock()
        return result
    }
}

private enum TestRuntime {
    private static let lock = NSLock()
    private static weak var currentContext: TestContext?

    static func setCurrent(_ context: TestContext?) {
        lock.lock()
        currentContext = context
        lock.unlock()
    }

    static func clearCurrent(_ context: TestContext) {
        lock.lock()
        if currentContext === context {
            currentContext = nil
        }
        lock.unlock()
    }

    static func recordFailure(_ message: String, file: StaticString, line: UInt) {
        lock.lock()
        let context = currentContext
        lock.unlock()
        if let context = context {
            context.recordFailure(message, file: file, line: line)
        } else {
            FileHandle.standardError.write(Data("\(file):\(line): error: \(message) (no active test)\n".utf8))
        }
    }

    static func waitForExpectations(
        _ expectations: [XCTestExpectation],
        timeout: TimeInterval,
        file: StaticString,
        line: UInt
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if expectations.allSatisfy({ $0.isFulfilled }) {
                return
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        if expectations.allSatisfy({ $0.isFulfilled }) {
            return
        }
        let pending = expectations.filter { !$0.isFulfilled }.map(\.description)
        recordFailure(
            "Timed out after \(timeout)s waiting for expectation(s): \(pending.joined(separator: ", "))",
            file: file,
            line: line
        )
    }
}

public final class XCTestExpectation {
    public let description: String
    public var assertForOverFulfill: Bool = false
    private let lock = NSLock()
    private var fulfilledStorage = false

    public init(description: String) {
        self.description = description
    }

    public var isFulfilled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fulfilledStorage
    }

    public func fulfill() {
        lock.lock()
        if fulfilledStorage {
            lock.unlock()
            if assertForOverFulfill {
                TestRuntime.recordFailure(
                    "API violation - multiple calls made to -[XCTestExpectation fulfill] for \(description).",
                    file: #filePath,
                    line: #line
                )
            }
            return
        }
        fulfilledStorage = true
        lock.unlock()
    }
}

open class XCTestCase {
    public init() {}

    open func setUp() {}
    open func tearDown() {}

    public func expectation(description: String) -> XCTestExpectation {
        XCTestExpectation(description: description)
    }

    public func fulfillment(
        of expectations: [XCTestExpectation],
        timeout: TimeInterval,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await TestRuntime.waitForExpectations(expectations, timeout: timeout, file: file, line: line)
    }
}

public final class TestRegistry {
    private struct Descriptor {
        let suite: String
        let method: String
        let run: () async -> (failures: [String], passed: Bool)
    }

    private var descriptors: [Descriptor] = []

    public init() {}

    public func register<C: XCTestCase>(
        _ suite: String,
        _ method: String,
        factory: @escaping () -> C,
        body: @escaping (C) async throws -> Void
    ) {
        descriptors.append(Descriptor(suite: suite, method: method) {
            let context = TestContext(suite: suite, method: method)
            TestRuntime.setCurrent(context)
            let instance = factory()
            instance.setUp()
            do {
                try await body(instance)
            } catch let failure as TestFailure {
                context.recordFailure(failure.message, file: failure.file, line: failure.line)
            } catch {
                context.recordFailure("Unhandled error: \(error)", file: #filePath, line: #line)
            }
            instance.tearDown()
            let failures = context.finish()
            TestRuntime.clearCurrent(context)
            return (failures, failures.isEmpty)
        })
    }

    public func runAll() async -> Int32 {
        print("Running \(descriptors.count) tests")
        var totalFailures = 0
        var failedTests = 0
        for descriptor in descriptors {
            let started = Date()
            let (failures, passed) = await descriptor.run()
            let elapsed = String(format: "%.3fs", Date().timeIntervalSince(started))
            if passed {
                print("Test Case '\(descriptor.suite).\(descriptor.method)' passed (\(elapsed))")
            } else {
                failedTests += 1
                totalFailures += failures.count
                print("Test Case '\(descriptor.suite).\(descriptor.method)' failed (\(elapsed))")
                for failure in failures {
                    print("  \(failure)")
                }
            }
        }
        print("Executed \(descriptors.count) tests, \(descriptors.count - failedTests) passed, \(failedTests) failed, \(totalFailures) failure(s)")
        return failedTests == 0 ? 0 : 1
    }
}

public func XCTFail(_ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
    TestRuntime.recordFailure(message.isEmpty ? "XCTFail" : message, file: file, line: line)
}

public func XCTAssertTrue(_ expression: @autoclosure () throws -> Bool, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
    do {
        if try !expression() {
            let detail = message.isEmpty ? "" : " - \(message)"
            TestRuntime.recordFailure("XCTAssertTrue failed\(detail)", file: file, line: line)
        }
    } catch {
        TestRuntime.recordFailure("XCTAssertTrue threw error: \(error)", file: file, line: line)
    }
}

public func XCTAssertFalse(_ expression: @autoclosure () throws -> Bool, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
    do {
        if try expression() {
            let detail = message.isEmpty ? "" : " - \(message)"
            TestRuntime.recordFailure("XCTAssertFalse failed\(detail)", file: file, line: line)
        }
    } catch {
        TestRuntime.recordFailure("XCTAssertFalse threw error: \(error)", file: file, line: line)
    }
}

public func XCTAssertNil<T>(_ expression: @autoclosure () throws -> T?, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
    do {
        if let value = try expression() {
            let detail = message.isEmpty ? "" : " - \(message)"
            TestRuntime.recordFailure("XCTAssertNil failed: value was \(value)\(detail)", file: file, line: line)
        }
    } catch {
        TestRuntime.recordFailure("XCTAssertNil threw error: \(error)", file: file, line: line)
    }
}

public func XCTAssertNotNil<T>(_ expression: @autoclosure () throws -> T?, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
    do {
        if try expression() == nil {
            let detail = message.isEmpty ? "" : " - \(message)"
            TestRuntime.recordFailure("XCTAssertNotNil failed\(detail)", file: file, line: line)
        }
    } catch {
        TestRuntime.recordFailure("XCTAssertNotNil threw error: \(error)", file: file, line: line)
    }
}

public func XCTAssertEqual<T: Equatable>(
    _ expression1: @autoclosure () throws -> T,
    _ expression2: @autoclosure () throws -> T,
    _ message: String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    do {
        let first = try expression1()
        let second = try expression2()
        if first != second {
            let detail = message.isEmpty ? "" : " - \(message)"
            TestRuntime.recordFailure("XCTAssertEqual failed: '\(first)' is not equal to '\(second)'\(detail)", file: file, line: line)
        }
    } catch {
        TestRuntime.recordFailure("XCTAssertEqual threw error: \(error)", file: file, line: line)
    }
}

public func XCTAssertEqual(
    _ expression1: @autoclosure () throws -> Double,
    _ expression2: @autoclosure () throws -> Double,
    accuracy: Double,
    _ message: String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    do {
        let first = try expression1()
        let second = try expression2()
        if abs(first - second) > accuracy {
            let detail = message.isEmpty ? "" : " - \(message)"
            TestRuntime.recordFailure(
                "XCTAssertEqual failed: '\(first)' is not equal to '\(second)' +/- \(accuracy)\(detail)",
                file: file,
                line: line
            )
        }
    } catch {
        TestRuntime.recordFailure("XCTAssertEqual threw error: \(error)", file: file, line: line)
    }
}

public func XCTAssertEqual(
    _ expression1: @autoclosure () throws -> Float,
    _ expression2: @autoclosure () throws -> Float,
    accuracy: Float,
    _ message: String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    do {
        let first = try expression1()
        let second = try expression2()
        if abs(first - second) > accuracy {
            let detail = message.isEmpty ? "" : " - \(message)"
            TestRuntime.recordFailure(
                "XCTAssertEqual failed: '\(first)' is not equal to '\(second)' +/- \(accuracy)\(detail)",
                file: file,
                line: line
            )
        }
    } catch {
        TestRuntime.recordFailure("XCTAssertEqual threw error: \(error)", file: file, line: line)
    }
}

public func XCTAssertGreaterThan<T: Comparable>(
    _ expression1: @autoclosure () throws -> T,
    _ expression2: @autoclosure () throws -> T,
    _ message: String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    do {
        let first = try expression1()
        let second = try expression2()
        if !(first > second) {
            let detail = message.isEmpty ? "" : " - \(message)"
            TestRuntime.recordFailure("XCTAssertGreaterThan failed: '\(first)' is not greater than '\(second)'\(detail)", file: file, line: line)
        }
    } catch {
        TestRuntime.recordFailure("XCTAssertGreaterThan threw error: \(error)", file: file, line: line)
    }
}

public func XCTAssertGreaterThanOrEqual<T: Comparable>(
    _ expression1: @autoclosure () throws -> T,
    _ expression2: @autoclosure () throws -> T,
    _ message: String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    do {
        let first = try expression1()
        let second = try expression2()
        if !(first >= second) {
            let detail = message.isEmpty ? "" : " - \(message)"
            TestRuntime.recordFailure("XCTAssertGreaterThanOrEqual failed: '\(first)' is not greater than or equal to '\(second)'\(detail)", file: file, line: line)
        }
    } catch {
        TestRuntime.recordFailure("XCTAssertGreaterThanOrEqual threw error: \(error)", file: file, line: line)
    }
}

public func XCTAssertLessThan<T: Comparable>(
    _ expression1: @autoclosure () throws -> T,
    _ expression2: @autoclosure () throws -> T,
    _ message: String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    do {
        let first = try expression1()
        let second = try expression2()
        if !(first < second) {
            let detail = message.isEmpty ? "" : " - \(message)"
            TestRuntime.recordFailure("XCTAssertLessThan failed: '\(first)' is not less than '\(second)'\(detail)", file: file, line: line)
        }
    } catch {
        TestRuntime.recordFailure("XCTAssertLessThan threw error: \(error)", file: file, line: line)
    }
}

public func XCTAssertThrowsError<T>(
    _ expression: @autoclosure () throws -> T,
    _ message: String = "",
    file: StaticString = #filePath,
    line: UInt = #line,
    _ errorHandler: (Error) -> Void = { _ in }
) {
    do {
        _ = try expression()
        let detail = message.isEmpty ? "" : " - \(message)"
        TestRuntime.recordFailure("XCTAssertThrowsError failed: expression did not throw\(detail)", file: file, line: line)
    } catch {
        errorHandler(error)
    }
}

public func XCTAssertNoThrow<T>(
    _ expression: @autoclosure () throws -> T,
    _ message: String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    do {
        _ = try expression()
    } catch {
        let detail = message.isEmpty ? "" : " - \(message)"
        TestRuntime.recordFailure("XCTAssertNoThrow failed: threw error \(error)\(detail)", file: file, line: line)
    }
}

public func XCTUnwrap<T>(
    _ expression: @autoclosure () throws -> T?,
    _ message: String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) throws -> T {
    let value: T?
    do {
        value = try expression()
    } catch {
        throw TestFailure(message: "XCTUnwrap threw error: \(error)", file: file, line: line)
    }
    guard let unwrapped = value else {
        let detail = message.isEmpty ? "XCTUnwrap failed: value is nil" : "XCTUnwrap failed: \(message)"
        throw TestFailure(message: detail, file: file, line: line)
    }
    return unwrapped
}

@_silgen_name("dolmetscher_run_registered_tests")
private func dolmetscherRunRegisteredTestsHook() -> Int32

public func __swiftPMEntryPoint() async -> Never {
    let code = dolmetscherRunRegisteredTestsHook()
    exit(code)
}
