import Foundation
import Testing
@testable import DolmetscherCore

final class PipelineCoordinatorTests: XCTestCase {
    private let discord = DiscordProcessInfo(rootPid: 4242, processName: "Discord", childCount: 2, pids: [4242, 4243, 4244])

    private func pipelineSettings(limit: Double = 1.0, rate: Double = 0.40) -> AppSettings {
        var s = AppSettings()
        s.sttProvider = .deepgram
        s.translationProvider = .myMemory
        s.sessionSpendLimitUsd = limit
        s.elevenLabsHourlyRateUsd = rate
        return s
    }

    func testEndToEndPipelineWithAudioFixtureAndMockProviders() async throws {
        let capture = FixtureAudioCapture(
            chunks: silentChunk(count: 3) + (try fixtureAudioChunks()) + silentChunk(count: 3),
            intervalNanoseconds: 10_000_000,
            keepOpen: true
        )
        let sttRecorder = ScriptedSTTRecorder(committedText: "Hallo, wie geht es dir?")
        let translationFactory = ScriptedTranslationFactory { _ in "Merhaba, nasılsın?" }
        let pipeline = PipelineCoordinator(
            settings: pipelineSettings(),
            credentials: InMemoryCredentialStore(),
            processFinder: { [discord] in discord },
            audioCaptureFactory: { capture },
            sttFactory: { _, _ in sttRecorder.makeClient() },
            translationFactory: translationFactory
        )
        let updateExpectation = expectation(description: "translated subtitle")
        let finalUpdate = LockedValue<SubtitleUpdate?>(nil)
        let fulfilled = LockedValue(false)
        pipeline.subtitleUpdated = { update in
            if update.germanText == "Hallo, wie geht es dir?", update.turkishText == "Merhaba, nasılsın?" {
                finalUpdate.set(update)
                let first = !fulfilled.get()
                fulfilled.set(true)
                if first { updateExpectation.fulfill() }
            }
        }

        pipeline.start()
        await fulfillment(of: [updateExpectation], timeout: 5.0)

        let update = finalUpdate.get()
        XCTAssertEqual(update?.germanText, "Hallo, wie geht es dir?")
        XCTAssertEqual(update?.isPartial, false)
        XCTAssertEqual(update?.turkishText, "Merhaba, nasılsın?")
        XCTAssertEqual(capture.startedTargets.first?.pids, discord.pids)
        XCTAssertGreaterThanOrEqual(sttRecorder.totalStartedSessions, 1)
        XCTAssertTrue(translationFactory.requestedTexts.contains("Hallo, wie geht es dir?"))
        XCTAssertGreaterThan(pipeline.budget.snapshot().audioSeconds, 0.0)

        pipeline.stop()
        XCTAssertTrue(pipeline.state == .idle)
        let sessionsEnded = await eventually(timeout: 2.0) { sttRecorder.totalEndedSessions >= 1 }
        XCTAssertTrue(sessionsEnded)
        XCTAssertGreaterThanOrEqual(capture.stopCount, 1)
    }

    func testSpeechGatingDoesNotOpenSttOnSilence() async throws {
        let capture = FixtureAudioCapture(
            chunks: silentChunk(count: 6),
            intervalNanoseconds: 15_000_000,
            keepOpen: true
        )
        let sttRecorder = ScriptedSTTRecorder()
        let translationFactory = ScriptedTranslationFactory()
        let pipeline = PipelineCoordinator(
            settings: pipelineSettings(),
            credentials: InMemoryCredentialStore(),
            processFinder: { [discord] in discord },
            audioCaptureFactory: { capture },
            sttFactory: { _, _ in sttRecorder.makeClient() },
            translationFactory: translationFactory
        )
        pipeline.start()
        let monitoring = await eventually(timeout: 2.0) { pipeline.state == .monitoringDiscord }
        XCTAssertTrue(monitoring)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(sttRecorder.createdClients, 0)
        XCTAssertEqual(sttRecorder.totalStartedSessions, 0)
        XCTAssertTrue(translationFactory.requestedTexts.isEmpty)
        XCTAssertEqual(capture.startedTargets.first?.pids, discord.pids)
        pipeline.stop()
        XCTAssertTrue(pipeline.state == .idle)
    }

    func testStandbyClosesSttSessionAfterConfiguredSilence() async throws {
        let capture = FixtureAudioCapture(
            chunks: silentChunk(count: 3) + (try fixtureAudioChunks().prefix(2)) + silentChunk(count: 8),
            intervalNanoseconds: 10_000_000,
            keepOpen: true
        )
        let sttRecorder = ScriptedSTTRecorder()
        let pipeline = PipelineCoordinator(
            settings: pipelineSettings(),
            credentials: InMemoryCredentialStore(),
            processFinder: { [discord] in discord },
            audioCaptureFactory: { capture },
            sttFactory: { _, _ in sttRecorder.makeClient() },
            translationFactory: ScriptedTranslationFactory(),
            timing: PipelineTiming(preRollChunks: 4, chunkDurationMs: 100, silenceStandbyMs: 300)
        )
        pipeline.start()
        let wentToStandby = await eventually(timeout: 3.0) {
            pipeline.statusDetail.contains("STANDBY")
        }
        XCTAssertTrue(wentToStandby, "status was: \(pipeline.statusDetail)")
        XCTAssertEqual(sttRecorder.totalStartedSessions, 1)
        let sessionsEnded = await eventually(timeout: 2.0) { sttRecorder.totalEndedSessions >= 1 }
        XCTAssertTrue(sessionsEnded)
        XCTAssertTrue(pipeline.state == .monitoringDiscord)
        pipeline.stop()
        XCTAssertTrue(pipeline.state == .idle)
    }

    func testBudgetCapStopsPipelineAtLimitReached() async throws {
        let capture = FixtureAudioCapture(
            chunks: try fixtureAudioChunks(),
            intervalNanoseconds: 10_000_000,
            keepOpen: true
        )
        let sttRecorder = ScriptedSTTRecorder()
        let pipeline = PipelineCoordinator(
            settings: pipelineSettings(limit: 0.001, rate: 50.0),
            credentials: InMemoryCredentialStore(),
            processFinder: { [discord] in discord },
            audioCaptureFactory: { capture },
            sttFactory: { _, _ in sttRecorder.makeClient() },
            translationFactory: ScriptedTranslationFactory()
        )
        pipeline.start()
        let reached = await eventually(timeout: 3.0) { pipeline.state == .limitReached }
        XCTAssertTrue(reached, "state was \(pipeline.state), detail: \(pipeline.statusDetail)")
        XCTAssertTrue(pipeline.statusDetail.contains("Session limit reached"))
        XCTAssertTrue(pipeline.budget.isLimitReached)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(pipeline.state == .limitReached)
        XCTAssertGreaterThanOrEqual(capture.stopCount, 1)
    }

    func testFatalSttErrorSetsErrorStateAndSubtitle() async throws {
        let capture = FixtureAudioCapture(
            chunks: try fixtureAudioChunks(),
            intervalNanoseconds: 10_000_000,
            keepOpen: true
        )
        let pipeline = PipelineCoordinator(
            settings: pipelineSettings(),
            credentials: InMemoryCredentialStore(),
            processFinder: { [discord] in discord },
            audioCaptureFactory: { capture },
            sttFactory: { _, _ in FatalAuthSttClient() },
            translationFactory: ScriptedTranslationFactory()
        )
        let exp = expectation(description: "error subtitle")
        let seen = LockedValue(false)
        pipeline.subtitleUpdated = { update in
            if update.germanText.contains("auth_error") {
                let first = !seen.get()
                seen.set(true)
                if first { exp.fulfill() }
            }
        }
        pipeline.start()
        await fulfillment(of: [exp], timeout: 3.0)
        let failed = await eventually(timeout: 1.0) { pipeline.state == .error }
        XCTAssertTrue(failed)
        pipeline.stop()
        XCTAssertTrue(pipeline.state == .idle)
    }
    func testPipelineUsesConfiguredSourceAndTargetLanguages() async throws {
        let capture = FixtureAudioCapture(
            chunks: try fixtureAudioChunks(),
            intervalNanoseconds: 10_000_000,
            keepOpen: true
        )
        let sttRecorder = ScriptedSTTRecorder(committedText: "Hello there")
        let translationFactory = ScriptedTranslationFactory { _ in "Hallo zusammen" }
        var settings = pipelineSettings()
        settings.sourceLanguage = .english
        settings.targetLanguage = .german
        let pipeline = PipelineCoordinator(
            settings: settings,
            credentials: InMemoryCredentialStore(),
            processFinder: { [discord] in discord },
            audioCaptureFactory: { capture },
            sttFactory: { _, _ in sttRecorder.makeClient() },
            translationFactory: translationFactory
        )
        let exp = expectation(description: "configured language translation")
        let fulfilled = LockedValue(false)
        pipeline.subtitleUpdated = { update in
            if update.turkishText == "Hallo zusammen" {
                let first = !fulfilled.get()
                fulfilled.set(true)
                if first { exp.fulfill() }
            }
        }
        pipeline.start()
        await fulfillment(of: [exp], timeout: 5.0)
        XCTAssertEqual(sttRecorder.lastLanguage, "en")
        let pairs = translationFactory.requestedPairs
        XCTAssertFalse(pairs.isEmpty)
        XCTAssertTrue(pairs.allSatisfy { $0.source == "en" && $0.target == "de" })
        XCTAssertTrue(translationFactory.requestedTexts.contains("Hello there"))
        pipeline.stop()
        XCTAssertTrue(pipeline.state == .idle)
    }
}

private final class FatalAuthSttClient: BaseSpeechToTextClient {
    override func runSessionLoop(
        apiKeyProvider: @escaping () -> String?,
        commitStrategy: String,
        vadSilenceThresholdSecs: Double,
        language: String,
        audio: AsyncStream<AudioChunk>
    ) async {
        sessionStarted?("mock", "mock")
        stateChanged?(.fatalError, "Invalid API key")
        errorReceived?("auth_error", "Invalid API key", true)
    }
}
