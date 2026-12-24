import Foundation

public enum PipelineState: String, Sendable {
    case idle
    case waitingForDiscord
    case monitoringDiscord
    case connecting
    case transmitting
    case paused
    case reconnecting
    case error
    case limitReached
}

public struct SubtitleUpdate: Equatable, Sendable {
    public let germanText: String
    public let isPartial: Bool
    public let turkishText: String
    public let translationLatencyMs: Int64?

    public init(germanText: String, isPartial: Bool, turkishText: String, translationLatencyMs: Int64?) {
        self.germanText = germanText
        self.isPartial = isPartial
        self.turkishText = turkishText
        self.translationLatencyMs = translationLatencyMs
    }
}

public struct PipelineTiming: Sendable {
    public var speechRmsThreshold: Double = 0.0012
    public var preRollChunks: Int = 4
    public var chunkDurationMs: Int = 100
    public var silenceStandbyMs: Int = 12_000

    public init(
        speechRmsThreshold: Double = 0.0012,
        preRollChunks: Int = 4,
        chunkDurationMs: Int = 100,
        silenceStandbyMs: Int = 12_000
    ) {
        self.speechRmsThreshold = speechRmsThreshold
        self.preRollChunks = preRollChunks
        self.chunkDurationMs = chunkDurationMs
        self.silenceStandbyMs = silenceStandbyMs
    }
}

public final class PipelineCoordinator {
    private struct TranslationJob {
        let germanText: String
        let committedAtMs: Int64
    }

    private final class ActiveSession {
        let client: SpeechToTextClient
        let inputContinuation: AsyncStream<AudioChunk>.Continuation
        var task: Task<Void, Never>?
        private let lock = NSLock()
        private var inputFinished = false

        init(client: SpeechToTextClient, inputContinuation: AsyncStream<AudioChunk>.Continuation) {
            self.client = client
            self.inputContinuation = inputContinuation
        }

        func send(_ chunk: AudioChunk) {
            lock.lock()
            let finished = inputFinished
            lock.unlock()
            if !finished { inputContinuation.yield(chunk) }
        }

        func finishInput() {
            lock.lock()
            guard !inputFinished else { lock.unlock(); return }
            inputFinished = true
            lock.unlock()
            inputContinuation.finish()
        }

        func cancel() {
            finishInput()
            task?.cancel()
        }
    }

    private final class RunContext {
        private let lock = NSLock()
        private var cancelledStorage = false
        private var capture: AudioCaptureSource?
        private var captureContinuation: AsyncThrowingStream<AudioChunk, Error>.Continuation?
        private var activeSession: ActiveSession?
        private var translationContinuation: AsyncStream<TranslationJob>.Continuation?
        private var translationTask: Task<Void, Never>?

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelledStorage
        }

        func setCapture(
            _ capture: AudioCaptureSource,
            continuation: AsyncThrowingStream<AudioChunk, Error>.Continuation
        ) {
            lock.lock()
            if cancelledStorage {
                lock.unlock()
                capture.stop()
                continuation.finish()
                return
            }
            self.capture = capture
            self.captureContinuation = continuation
            lock.unlock()
        }

        func clearCapture(_ capture: AudioCaptureSource) {
            lock.lock()
            if self.capture === capture {
                self.capture = nil
                captureContinuation = nil
            }
            lock.unlock()
        }

        func setActiveSession(_ session: ActiveSession) {
            lock.lock()
            if cancelledStorage {
                lock.unlock()
                session.cancel()
                return
            }
            activeSession = session
            lock.unlock()
        }

        func clearActiveSession(_ session: ActiveSession) {
            lock.lock()
            if activeSession === session { activeSession = nil }
            lock.unlock()
        }

        func finishSession(_ session: ActiveSession) {
            lock.lock()
            if activeSession === session { activeSession = nil }
            lock.unlock()
            session.finishInput()
        }

        func setTranslation(
            continuation: AsyncStream<TranslationJob>.Continuation,
            task: Task<Void, Never>
        ) {
            lock.lock()
            if cancelledStorage {
                lock.unlock()
                continuation.finish()
                task.cancel()
                return
            }
            translationContinuation = continuation
            translationTask = task
            lock.unlock()
        }

        func enqueueTranslation(_ job: TranslationJob) {
            lock.lock()
            let continuation = translationContinuation
            lock.unlock()
            continuation?.yield(job)
        }

        func cancel() {
            lock.lock()
            if cancelledStorage {
                lock.unlock()
                return
            }
            cancelledStorage = true
            let currentCapture = capture
            capture = nil
            let currentCaptureContinuation = captureContinuation
            captureContinuation = nil
            let currentSession = activeSession
            activeSession = nil
            let currentTranslationContinuation = translationContinuation
            translationContinuation = nil
            let currentTranslationTask = translationTask
            translationTask = nil
            lock.unlock()

            currentCaptureContinuation?.finish()
            currentCapture?.stop()
            currentSession?.cancel()
            currentTranslationContinuation?.finish()
            currentTranslationTask?.cancel()
        }
    }

    private let stateLock = NSLock()
    private var settings: AppSettings
    public let budget: SessionBudgetTracker

    private let credentials: CredentialStore
    private let processFinder: () -> DiscordProcessInfo?
    private let audioCaptureFactory: () -> AudioCaptureSource
    private let sttFactory: (SttProviderKind, String) -> SpeechToTextClient
    private let translationFactory: TranslationProviding
    private let timing: PipelineTiming

    private var runTask: Task<Void, Never>?
    private var activeContext: RunContext?
    private var currentState: PipelineState = .idle
    private var currentDetail = "Ready"

    private var latestGerman = ""
    private var latestTurkish = ""
    private var latestIsPartial = false
    private var lastTranslatedGerman = ""
    private var previewTask: Task<Void, Never>?
    private var lastPartialPreviewAtMs: Int64 = 0

    public var stateChanged: ((PipelineState, String) -> Void)?
    public var subtitleUpdated: ((SubtitleUpdate) -> Void)?
    public var audioLevelUpdated: ((Double) -> Void)?

    public init(
        settings: AppSettings,
        credentials: CredentialStore = KeychainCredentialStore(),
        processFinder: @escaping () -> DiscordProcessInfo? = { DiscordProcessFinder().findDiscordRoot() },
        audioCaptureFactory: @escaping () -> AudioCaptureSource = { CoreAudioProcessTapCapture() },
        sttFactory: @escaping (SttProviderKind, String) -> SpeechToTextClient = PipelineCoordinator.defaultSttClient,
        translationFactory: TranslationProviding? = nil,
        timing: PipelineTiming = PipelineTiming()
    ) {
        self.settings = settings
        self.credentials = credentials
        self.processFinder = processFinder
        self.audioCaptureFactory = audioCaptureFactory
        self.sttFactory = sttFactory
        self.translationFactory = translationFactory ?? TranslationProviderFactory(credentials: credentials)
        self.timing = timing
        let tracker = SessionBudgetTracker(settings: settings)
        self.budget = tracker
        tracker.limitExceeded = { [weak self] spend, limit in
            self?.handleBudgetExceeded(spend: spend, limit: limit)
        }
    }

    public static func defaultSttClient(kind: SttProviderKind, deepgramModel: String) -> SpeechToTextClient {
        switch kind {
        case .deepgram: return DeepgramLiveClient(model: deepgramModel)
        case .groqCloud: return GroqCloudSttClient()
        case .elevenLabs: return ElevenLabsScribeClient()
        }
    }

    public var state: PipelineState {
        stateLock.lock()
        defer { stateLock.unlock() }
        return currentState
    }

    public var statusDetail: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return currentDetail
    }

    public var isTransmitting: Bool { state == .transmitting }

    public var isRunning: Bool {
        switch state {
        case .waitingForDiscord, .monitoringDiscord, .connecting, .transmitting, .reconnecting:
            return true
        default:
            return false
        }
    }

    public func updateSettings(_ newSettings: AppSettings) {
        var needsRestart = false
        var wasError = false
        stateLock.lock()
        let old = settings
        wasError = currentState == .error
        if isRunningInternal &&
            (old.commitStrategy != newSettings.commitStrategy ||
             old.sttProvider != newSettings.sttProvider ||
             old.deepgramModel != newSettings.deepgramModel ||
             old.sourceLanguage != newSettings.sourceLanguage ||
             old.targetLanguage != newSettings.targetLanguage) {
            needsRestart = true
        }
        settings = newSettings
        stateLock.unlock()

        budget.updateConfig(newSettings)
        if needsRestart || wasError {
            stop(clearSubtitles: false)
            start()
        }
    }

    private var isRunningInternal: Bool {
        switch currentState {
        case .waitingForDiscord, .monitoringDiscord, .connecting, .transmitting, .reconnecting:
            return true
        default:
            return false
        }
    }

    public func start() {
        stateLock.lock()
        if let task = runTask, !task.isCancelled {
            stateLock.unlock()
            return
        }
        if budget.isLimitReached {
            budget.reset()
        }
        let ctx = RunContext()
        activeContext = ctx
        let task = Task { [weak self] in
            guard let self = self else { return }
            await self.run(ctx)
        }
        runTask = task
        stateLock.unlock()
    }

    public func pause() {
        cancelActive()
        setState(.paused, "Paused — audio & API stopped")
    }

    public func stop(clearSubtitles: Bool = true) {
        cancelActive()
        translationFactory.clearSessionCache()
        if clearSubtitles {
            clearSubtitleState()
        }
        setState(.idle, "Stopped — no audio transmitted")
    }

    private func cancelActive() {
        stateLock.lock()
        let ctx = activeContext
        activeContext = nil
        let task = runTask
        runTask = nil
        previewTask?.cancel()
        previewTask = nil
        stateLock.unlock()
        ctx?.cancel()
        task?.cancel()
        audioLevelUpdated?(0.0)
    }

    private func clearSubtitleState() {
        stateLock.lock()
        latestGerman = ""
        latestTurkish = ""
        latestIsPartial = false
        lastTranslatedGerman = ""
        previewTask?.cancel()
        previewTask = nil
        stateLock.unlock()
        subtitleUpdated?(SubtitleUpdate(germanText: "", isPartial: false, turkishText: "", translationLatencyMs: nil))
    }

    private func handleBudgetExceeded(spend: Double, limit: Double) {
        cancelActive()
        let detail = String(format: "Session limit reached ($%.2f / $%.2f) — API stopped", spend, limit)
        setState(.limitReached, detail)
    }

    private func setState(_ state: PipelineState, _ detail: String) {
        stateLock.lock()
        currentState = state
        currentDetail = detail
        stateLock.unlock()
        stateChanged?(state, detail)
    }

    private func currentSettings() -> AppSettings {
        stateLock.lock()
        defer { stateLock.unlock() }
        return settings
    }

    private func sttKeyProvider(for kind: SttProviderKind) -> () -> String? {
        switch kind {
        case .deepgram: return { [weak self] in self?.credentials.read(.deepgram) }
        case .groqCloud: return { [weak self] in self?.credentials.read(.groq) }
        case .elevenLabs: return { [weak self] in self?.credentials.read(.elevenLabs) }
        }
    }

    private func run(_ ctx: RunContext) async {
        var translationContinuation: AsyncStream<TranslationJob>.Continuation?
        let translationStream = AsyncStream<TranslationJob>(bufferingPolicy: .bufferingNewest(1)) { continuation in
            translationContinuation = continuation
        }
        let worker = Task { [weak self] in
            guard let self = self else { return }
            await self.translationLoop(translationStream)
        }
        if let continuation = translationContinuation {
            ctx.setTranslation(continuation: continuation, task: worker)
        } else {
            worker.cancel()
        }

        defer {
            ctx.cancel()
            cancelPreview()
            finishRun(ctx)
            audioLevelUpdated?(0.0)
        }

        while !Task.isCancelled && !ctx.isCancelled {
            guard let discord = processFinder() else {
                setState(.waitingForDiscord, "Waiting for Discord (Discord-only capture)...")
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                continue
            }

            let capture = audioCaptureFactory()
            var streamContinuation: AsyncThrowingStream<AudioChunk, Error>.Continuation!
            let stream = AsyncThrowingStream<AudioChunk, Error> { continuation in
                streamContinuation = continuation
            }
            ctx.setCapture(capture, continuation: streamContinuation)
            do {
                try capture.start(targetProcess: discord) { chunk in
                    streamContinuation.yield(chunk)
                }
            } catch {
                ctx.clearCapture(capture)
                streamContinuation.finish(throwing: error)
                let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                setState(.error, detail)
                subtitleUpdated?(SubtitleUpdate(
                    germanText: detail,
                    isPartial: false,
                    turkishText: "Grant audio capture permission or check Discord, then click Start.",
                    translationLatencyMs: nil
                ))
                return
            }

            setState(.monitoringDiscord, "MONITORING DISCORD (PID \(discord.rootPid)) · WAITING FOR SPEECH · NO TX")

            let watchTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    if Task.isCancelled { break }
                    let current = self?.processFinder()
                    if current == nil || current?.rootPid != discord.rootPid {
                        streamContinuation.finish()
                        capture.stop()
                        break
                    }
                }
            }

            await processCaptureStream(stream, discord: discord, ctx: ctx)
            watchTask.cancel()
            capture.stop()
            ctx.clearCapture(capture)

            if Task.isCancelled || ctx.isCancelled { break }
            let currentStateSnapshot = state
            if currentStateSnapshot == .error || currentStateSnapshot == .limitReached { break }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    private func finishRun(_ ctx: RunContext) {
        stateLock.lock()
        if activeContext === ctx {
            activeContext = nil
            runTask = nil
        }
        stateLock.unlock()
    }

    private func processCaptureStream(
        _ stream: AsyncThrowingStream<AudioChunk, Error>,
        discord: DiscordProcessInfo,
        ctx: RunContext
    ) async {
        var preRoll: [AudioChunk] = []
        var active: ActiveSession?
        var silentMs = 0

        do {
            for try await chunk in stream {
                if Task.isCancelled || ctx.isCancelled { break }
                audioLevelUpdated?(chunk.rmsLevel)
                if budget.isLimitReached { break }

                let hasAudio = chunk.rmsLevel >= timing.speechRmsThreshold
                if let session = active {
                    session.send(chunk)
                    if hasAudio {
                        silentMs = 0
                    } else {
                        silentMs += timing.chunkDurationMs
                        if silentMs >= timing.silenceStandbyMs {
                            session.cancel()
                            ctx.clearActiveSession(session)
                            active = nil
                            if !Task.isCancelled && !ctx.isCancelled {
                                setState(.monitoringDiscord, "MONITORING DISCORD (PID \(discord.rootPid)) · STANDBY · NO TX")
                            }
                        }
                    }
                } else {
                    preRoll.append(chunk)
                    if preRoll.count > timing.preRollChunks {
                        preRoll.removeFirst(preRoll.count - timing.preRollChunks)
                    }
                    if hasAudio {
                        let session = startSession(ctx: ctx, discord: discord)
                        active = session
                        silentMs = 0
                        for prerolled in preRoll {
                            session.send(prerolled)
                        }
                        preRoll.removeAll()

                        let providerKind = currentSettings().translationProvider
                        if providerKind == .googleFast || providerKind == .myMemory {
                            Task { [weak self] in
                                await self?.translationFactory.warmUp(providerKind)
                            }
                        }
                    }
                }
            }
        } catch {
            if !Task.isCancelled && !ctx.isCancelled {
                let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                setState(.error, detail)
                subtitleUpdated?(SubtitleUpdate(
                    germanText: detail,
                    isPartial: false,
                    turkishText: "Check macOS audio-capture permissions, then click Start.",
                    translationLatencyMs: nil
                ))
            }
        }

        if let session = active {
            session.cancel()
            ctx.clearActiveSession(session)
        }
    }

    private func startSession(ctx: RunContext, discord: DiscordProcessInfo) -> ActiveSession {
        let cfg = currentSettings()
        let client = sttFactory(cfg.sttProvider, cfg.deepgramModel)
        var inputContinuation: AsyncStream<AudioChunk>.Continuation!
        let audioStream = AsyncStream<AudioChunk>(bufferingPolicy: .bufferingNewest(30)) { continuation in
            inputContinuation = continuation
        }
        let session = ActiveSession(client: client, inputContinuation: inputContinuation)
        let keyProvider = sttKeyProvider(for: cfg.sttProvider)

        client.stateChanged = { [weak self, weak ctx] connState, detail in
            guard let self = self, let ctx = ctx, !ctx.isCancelled else { return }
            switch connState {
            case .connecting:
                self.setState(.connecting, detail)
            case .connectedTransmitting:
                self.setState(.transmitting, "LIVE TX · Discord PID \(discord.rootPid) · \(detail)")
            case .reconnecting:
                self.setState(.reconnecting, detail)
            case .fatalError:
                self.setState(.error, detail)
            case .disconnected:
                break
            }
        }

        client.partialTranscript = { [weak self, weak ctx] text, _, _, _ in
            guard let self = self, let ctx = ctx, !ctx.isCancelled else { return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            self.stateLock.lock()
            self.latestGerman = trimmed
            self.latestIsPartial = true
            let turkish = self.latestTurkish
            self.stateLock.unlock()
            self.subtitleUpdated?(SubtitleUpdate(
                germanText: trimmed,
                isPartial: true,
                turkishText: turkish,
                translationLatencyMs: nil
            ))
            self.maybeStartPreview(for: trimmed, ctx: ctx)
        }

        client.committedTranscript = { [weak self, weak ctx] text, _, timestampMs in
            guard let self = self, let ctx = ctx, !ctx.isCancelled else { return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            self.stateLock.lock()
            self.latestGerman = trimmed
            self.latestIsPartial = false
            let turkish = self.latestTurkish
            self.previewTask?.cancel()
            self.previewTask = nil
            self.stateLock.unlock()
            self.subtitleUpdated?(SubtitleUpdate(
                germanText: trimmed,
                isPartial: false,
                turkishText: turkish,
                translationLatencyMs: nil
            ))
            ctx.enqueueTranslation(TranslationJob(germanText: trimmed, committedAtMs: timestampMs))
        }

        client.audioStreamedSeconds = { [weak self] seconds in
            _ = self?.budget.recordAudioSeconds(seconds)
        }

        client.errorReceived = { [weak self, weak ctx] errorType, message, isFatal in
            guard let self = self, let ctx = ctx, !ctx.isCancelled, isFatal else { return }
            let friendly = "\(errorType): \(message)"
            self.setState(.error, friendly)
            self.stateLock.lock()
            self.latestGerman = friendly
            self.latestIsPartial = false
            self.latestTurkish = "Right-click menu bar icon -> Settings to switch STT provider or update key."
            let update = SubtitleUpdate(
                germanText: friendly,
                isPartial: false,
                turkishText: self.latestTurkish,
                translationLatencyMs: nil
            )
            self.previewTask?.cancel()
            self.previewTask = nil
            self.stateLock.unlock()
            self.subtitleUpdated?(update)
            ctx.cancel()
        }

        session.task = Task { [weak ctx] in
            await client.runSessionLoop(
                apiKeyProvider: keyProvider,
                commitStrategy: cfg.commitStrategy,
                vadSilenceThresholdSecs: cfg.vadSilenceThresholdSecs,
                language: cfg.sourceLanguage.rawValue,
                audio: audioStream
            )
            ctx?.finishSession(session)
            return
        }
        ctx.setActiveSession(session)
        return session
    }

    private func maybeStartPreview(for text: String, ctx: RunContext) {
        let cfg = currentSettings()
        guard cfg.translationProvider == .googleFast || cfg.translationProvider == .myMemory else { return }
        let now = currentTimestampMs()
        stateLock.lock()
        let eligible = text.count >= 3 &&
            text.caseInsensitiveCompare(lastTranslatedGerman) != .orderedSame &&
            now - lastPartialPreviewAtMs >= 260
        if eligible {
            lastPartialPreviewAtMs = now
            previewTask?.cancel()
            previewTask = Task { [weak self] in
                await self?.runPreview(
                    text: text,
                    providerKind: cfg.translationProvider,
                    sourceLang: cfg.sourceLanguage.rawValue,
                    targetLang: cfg.targetLanguage.rawValue
                )
            }
        }
        stateLock.unlock()
    }

    private func runPreview(
        text: String,
        providerKind: TranslationProviderKind,
        sourceLang: String,
        targetLang: String
    ) async {
        if Task.isCancelled { return }
        do {
            let translated: String
            if let cached = translationFactory.cached(
                kind: providerKind,
                sourceLang: sourceLang,
                targetLang: targetLang,
                text: text
            ) {
                translated = cached
            } else {
                let cfg = currentSettings()
                guard cfg.translationProvider == providerKind else { return }
                let provider = translationFactory.create(cfg)
                translated = try await provider.translate(text, sourceLang: sourceLang, targetLang: targetLang)
                if !Task.isCancelled && !translated.isEmpty {
                    translationFactory.putCached(
                        kind: providerKind,
                        sourceLang: sourceLang,
                        targetLang: targetLang,
                        text: text,
                        translated: translated
                    )
                }
            }
            guard !Task.isCancelled, !translated.isEmpty else { return }
            if let update = applyPreviewIfCurrent(text: text, translated: translated) {
                subtitleUpdated?(update)
            }
        } catch {
            // Best-effort preview only.
        }
    }

    private func applyPreviewIfCurrent(text: String, translated: String) -> SubtitleUpdate? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard latestIsPartial, latestGerman == text else { return nil }
        lastTranslatedGerman = text
        latestTurkish = translated
        return SubtitleUpdate(
            germanText: latestGerman,
            isPartial: true,
            turkishText: latestTurkish,
            translationLatencyMs: nil
        )
    }

    private func applyCommittedTranslation(jobText: String, translated: String, latencyMs: Int64) -> SubtitleUpdate {
        stateLock.lock()
        defer { stateLock.unlock() }
        lastTranslatedGerman = jobText
        latestTurkish = translated
        return SubtitleUpdate(
            germanText: latestGerman,
            isPartial: latestIsPartial,
            turkishText: translated,
            translationLatencyMs: latencyMs
        )
    }

    private func applyTranslationError(_ error: Error) -> SubtitleUpdate {
        stateLock.lock()
        defer { stateLock.unlock() }
        latestTurkish = "[Translation error: \(error.localizedDescription)]"
        return SubtitleUpdate(
            germanText: latestGerman,
            isPartial: latestIsPartial,
            turkishText: latestTurkish,
            translationLatencyMs: nil
        )
    }

    private func cancelPreview() {
        stateLock.lock()
        previewTask?.cancel()
        previewTask = nil
        stateLock.unlock()
    }

    private func translationLoop(_ stream: AsyncStream<TranslationJob>) async {
        for await job in stream {
            if Task.isCancelled { break }
            let cfg = currentSettings()
            let providerKind = cfg.translationProvider
            let sourceLang = cfg.sourceLanguage.rawValue
            let targetLang = cfg.targetLanguage.rawValue
            let startedMs = currentTimestampMs()
            do {
                let translated: String
                if let cached = translationFactory.cached(
                    kind: providerKind,
                    sourceLang: sourceLang,
                    targetLang: targetLang,
                    text: job.germanText
                ) {
                    translated = cached
                } else {
                    let provider = translationFactory.create(cfg)
                    translated = try await provider.translate(
                        job.germanText,
                        sourceLang: sourceLang,
                        targetLang: targetLang
                    )
                    if !translated.isEmpty {
                        translationFactory.putCached(
                            kind: providerKind,
                            sourceLang: sourceLang,
                            targetLang: targetLang,
                            text: job.germanText,
                            translated: translated
                        )
                        budget.recordTranslation(charCount: job.germanText.count, provider: providerKind)
                    }
                }
                let latency = max(0, currentTimestampMs() - startedMs)
                if Task.isCancelled || translated.isEmpty { continue }
                let update = applyCommittedTranslation(jobText: job.germanText, translated: translated, latencyMs: latency)
                subtitleUpdated?(update)
            } catch is CancellationError {
                break
            } catch {
                if !Task.isCancelled {
                    subtitleUpdated?(applyTranslationError(error))
                }
            }
        }
    }

    deinit {
        stateLock.lock()
        let ctx = activeContext
        let task = runTask
        activeContext = nil
        runTask = nil
        previewTask?.cancel()
        previewTask = nil
        stateLock.unlock()
        ctx?.cancel()
        task?.cancel()
    }
}
