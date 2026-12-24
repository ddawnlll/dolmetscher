using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Threading;
using System.Threading.Channels;
using System.Threading.Tasks;
using Dolmetscher.Models;

namespace Dolmetscher.Services;

public enum PipelineState
{
    Idle,
    WaitingForDiscord,
    MonitoringDiscord,
    Connecting,
    Transmitting,
    Paused,
    Reconnecting,
    Error,
    LimitReached
}

public readonly record struct SubtitleUpdate(
    string GermanText,
    bool IsPartial,
    string TurkishText,
    long? TranslationLatencyMs);

public sealed class PipelineCoordinator : IDisposable
{
    private readonly record struct TranslationJob(string GermanText, long CommittedAtMs);

    private const double SpeechRmsThreshold = 0.0012;
    private const int PreRollChunks = 4;        // 400 ms pre-roll so first syllable is never clipped
    private const int SilenceStandbyMs = 12000; // Close WS after 12s continuous silence to save credits

    private readonly object _stateLock = new();
    private AppSettings _settings;
    private readonly SessionBudgetTracker _budget;

    private CancellationTokenSource? _runCts;
    private WasapiProcessLoopback? _loopback;
    private Task? _runnerTask;

    private string _latestGerman = string.Empty;
    private string _latestTurkish = string.Empty;
    private bool _latestIsPartial;
    private readonly object _trLock = new();
    private CancellationTokenSource? _activePartialTrCts;
    private long _lastPartialTrStartedMs;
    private string _lastTranslatedGerman = string.Empty;

    public PipelineState State { get; private set; } = PipelineState.Idle;
    public string StatusDetail { get; private set; } = "Ready";
    public bool IsTransmitting => State == PipelineState.Transmitting;
    public bool IsRunning => State is PipelineState.WaitingForDiscord or PipelineState.MonitoringDiscord or PipelineState.Connecting or PipelineState.Transmitting or PipelineState.Reconnecting;
    public SessionBudgetTracker Budget => _budget;

    public event Action<PipelineState, string>? StateChanged;
    public event Action<SubtitleUpdate>? SubtitleUpdated;
    public event Action<double>? AudioLevelUpdated;

    public PipelineCoordinator(AppSettings settings)
    {
        _settings = settings;
        _budget = new SessionBudgetTracker(settings);
        _budget.LimitExceeded += OnBudgetLimitExceeded;
    }

    public void UpdateSettings(AppSettings settings)
    {
        bool needsRestart = false;
        bool wasError = false;
        lock (_stateLock)
        {
            if (_settings.CommitStrategy != settings.CommitStrategy
                || _settings.SttProvider != settings.SttProvider
                || _settings.DeepgramModel != settings.DeepgramModel)
                needsRestart = IsRunning;
            wasError = State == PipelineState.Error;
            _settings = settings;
        }
        _budget.UpdateConfig(settings);
        if (needsRestart || wasError)
        {
            Stop(clearSubtitles: false);
            Start();
        }
    }

    public void Start()
    {
        lock (_stateLock)
        {
            if (_runCts != null && !_runCts.IsCancellationRequested)
                return;

            if (_budget.IsLimitReached)
                _budget.Reset();

            _runCts = new CancellationTokenSource();
            var token = _runCts.Token;
            _runnerTask = Task.Run(() => RunPipelineAsync(token), token);
        }
    }

    public void Pause()
    {
        CancelActiveRun();
        SetState(PipelineState.Paused, "Paused — audio & API stopped");
    }

    public void Stop(bool clearSubtitles = true)
    {
        CancelActiveRun();
        TranslationProviderFactory.ClearSessionCache();
        if (clearSubtitles)
        {
            _latestGerman = string.Empty;
            _latestTurkish = string.Empty;
            _latestIsPartial = false;
            _lastTranslatedGerman = string.Empty;
            SubtitleUpdated?.Invoke(new SubtitleUpdate(string.Empty, false, string.Empty, null));
        }
        SetState(PipelineState.Idle, "Stopped — no audio transmitted");
    }

    private void OnBudgetLimitExceeded(double spend, double limit)
    {
        CancelActiveRun();
        SetState(PipelineState.LimitReached, $"Session limit reached (${spend:0.00} / ${limit:0.00}) — API stopped");
    }

    private void CancelActiveRun()
    {
        CancellationTokenSource? cts;
        WasapiProcessLoopback? loopback;
        lock (_stateLock)
        {
            cts = _runCts;
            _runCts = null;
            loopback = _loopback;
            _loopback = null;
        }

        try { cts?.Cancel(); } catch { }
        try { loopback?.Dispose(); } catch { }
        try { cts?.Dispose(); } catch { }
        AudioLevelUpdated?.Invoke(0.0);
    }

    private async Task RunPipelineAsync(CancellationToken ct)
    {
        // Bounded translation queue prevents unbounded memory growth
        // Capacity 1 + DropOldest = latest-wins (zero stale translation backlog!)
        var translationChannel = Channel.CreateBounded<TranslationJob>(new BoundedChannelOptions(1)
        {
            FullMode = BoundedChannelFullMode.DropOldest,
            SingleReader = true,
            SingleWriter = false
        });

        SttProviderKind activeSttKind;
        string dgModel;
        lock (_stateLock)
        {
            activeSttKind = _settings.SttProvider;
            dgModel = _settings.DeepgramModel;
        }

        ISpeechToTextClient scribe = activeSttKind switch
        {
            SttProviderKind.Deepgram => new DeepgramLiveClient(dgModel),
            SttProviderKind.GroqCloud => new GroqCloudSttClient(),
            _ => new ElevenLabsScribeClient()
        };
        Func<string?> sttKeyProvider = activeSttKind switch
        {
            SttProviderKind.Deepgram => () => CredentialStore.Read(CredentialStore.DeepgramTarget),
            SttProviderKind.GroqCloud => () => CredentialStore.Read(CredentialStore.GroqTarget),
            _ => () => CredentialStore.Read(CredentialStore.ElevenLabsTarget)
        };
        DiscordProcessInfo? activeDiscord = null;
        bool fatalOccurred = false;

        scribe.StateChanged += (connState, detail) =>
        {
            if (ct.IsCancellationRequested || fatalOccurred) return;
            switch (connState)
            {
                case ScribeConnectionState.Connecting:
                    SetState(PipelineState.Connecting, detail);
                    break;
                case ScribeConnectionState.ConnectedTransmitting:
                    var pidInfo = activeDiscord.HasValue ? $"Discord PID {activeDiscord.Value.RootPid}" : "Discord";
                    SetState(PipelineState.Transmitting, $"LIVE TX · {pidInfo} · {detail}");
                    break;
                case ScribeConnectionState.Reconnecting:
                    SetState(PipelineState.Reconnecting, detail);
                    break;
                case ScribeConnectionState.FatalError:
                    fatalOccurred = true;
                    SetState(PipelineState.Error, detail);
                    break;
                case ScribeConnectionState.Disconnected:
                    break;
            }
        };

        scribe.PartialTranscript += (text, language, turnProbability, timestampMs) =>
        {
            if (ct.IsCancellationRequested || string.IsNullOrWhiteSpace(text)) return;
            var trimmed = text.Trim();
            _latestGerman = trimmed;
            _latestIsPartial = true;
            SubtitleUpdated?.Invoke(new SubtitleUpdate(_latestGerman, true, _latestTurkish, null));

            // Live mid-sentence Turkish preview (debounced every 260ms, latest-wins, cancels stale preview)
            long nowMs = Environment.TickCount64;
            bool shouldPreview = false;
            CancellationTokenSource? previewCts = null;
            lock (_trLock)
            {
                if (trimmed.Length >= 3
                    && !string.Equals(trimmed, _lastTranslatedGerman, StringComparison.OrdinalIgnoreCase)
                    && nowMs - _lastPartialTrStartedMs >= 260)
                {
                    _lastPartialTrStartedMs = nowMs;
                    try { _activePartialTrCts?.Cancel(); } catch { }
                    _activePartialTrCts?.Dispose();
                    _activePartialTrCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                    previewCts = _activePartialTrCts;
                    shouldPreview = true;
                }
            }

            if (shouldPreview && previewCts != null)
            {
                var pToken = previewCts.Token;
                _ = Task.Run(async () =>
                {
                    try
                    {
                        AppSettings cfg;
                        lock (_stateLock) cfg = _settings;
                        // Only run speculative live partial translations on fast/free providers to avoid extra paid API cost
                        if (cfg.TranslationProvider != TranslationProviderKind.GoogleFast && cfg.TranslationProvider != TranslationProviderKind.MyMemory)
                            return;

                        string translated;
                        if (!TranslationProviderFactory.TryGetCached(cfg.TranslationProvider, "de", "tr", trimmed, out translated!))
                        {
                            var provider = TranslationProviderFactory.Create(cfg);
                            translated = await provider.TranslateGermanToTurkishAsync(trimmed, pToken).ConfigureAwait(false);
                            if (!string.IsNullOrWhiteSpace(translated))
                                TranslationProviderFactory.PutCached(cfg.TranslationProvider, "de", "tr", trimmed, translated);
                        }

                        if (!pToken.IsCancellationRequested && !string.IsNullOrWhiteSpace(translated))
                        {
                            _lastTranslatedGerman = trimmed;
                            _latestTurkish = translated;
                            SubtitleUpdated?.Invoke(new SubtitleUpdate(_latestGerman, _latestIsPartial, _latestTurkish, null));
                        }
                    }
                    catch { }
                }, pToken);
            }
        };

        scribe.CommittedTranscript += (text, language, tsMs) =>
        {
            if (ct.IsCancellationRequested || string.IsNullOrWhiteSpace(text)) return;
            var trimmed = text.Trim();
            _latestGerman = trimmed;
            _latestIsPartial = false;
            lock (_trLock)
            {
                try { _activePartialTrCts?.Cancel(); } catch { }
            }
            SubtitleUpdated?.Invoke(new SubtitleUpdate(_latestGerman, false, _latestTurkish, null));
            translationChannel.Writer.TryWrite(new TranslationJob(trimmed, tsMs));
        };

        scribe.AudioStreamedSeconds += seconds =>
        {
            _budget.RecordAudioSeconds(seconds);
        };

        scribe.ErrorReceived += (errType, msg, isFatal) =>
        {
            if (ct.IsCancellationRequested) return;
            if (isFatal)
            {
                fatalOccurred = true;
                string friendly = $"{errType}: {msg}";
                SetState(PipelineState.Error, friendly);
                SubtitleUpdated?.Invoke(new SubtitleUpdate(friendly, false, "Right-click tray icon -> Settings to switch STT provider or update key.", null));
                CancelActiveRun();
            }
        };

        // Translation worker reading from bounded translationChannel
        var translationTask = Task.Run(async () =>
        {
            await foreach (var job in translationChannel.Reader.ReadAllAsync(ct).ConfigureAwait(false))
            {
                if (ct.IsCancellationRequested) break;
                try
                {
                    AppSettings cfg;
                    lock (_stateLock) cfg = _settings;
                    var sw = Stopwatch.StartNew();
                    string translated;
                    if (!TranslationProviderFactory.TryGetCached(cfg.TranslationProvider, "de", "tr", job.GermanText, out translated!))
                    {
                        var provider = TranslationProviderFactory.Create(cfg);
                        translated = await provider.TranslateGermanToTurkishAsync(job.GermanText, ct).ConfigureAwait(false);
                        if (!string.IsNullOrWhiteSpace(translated))
                            TranslationProviderFactory.PutCached(cfg.TranslationProvider, "de", "tr", job.GermanText, translated);
                        _budget.RecordTranslation(job.GermanText.Length, cfg.TranslationProvider);
                    }
                    sw.Stop();
                    if (!string.IsNullOrWhiteSpace(translated) && !ct.IsCancellationRequested)
                    {
                        _lastTranslatedGerman = job.GermanText;
                        _latestTurkish = translated;
                        SubtitleUpdated?.Invoke(new SubtitleUpdate(_latestGerman, _latestIsPartial, _latestTurkish, sw.ElapsedMilliseconds));
                    }
                }
                catch (OperationCanceledException) when (ct.IsCancellationRequested)
                {
                    break;
                }
                catch (Exception ex)
                {
                    if (!ct.IsCancellationRequested)
                    {
                        _latestTurkish = $"[Translation error: {ex.Message}]";
                        SubtitleUpdated?.Invoke(new SubtitleUpdate(_latestGerman, _latestIsPartial, _latestTurkish, null));
                    }
                }
            }
        }, ct);

        // Wait until Discord process is found (never capture microphone or unrelated apps)
        while (!ct.IsCancellationRequested)
        {
            activeDiscord = DiscordProcessFinder.FindDiscordRoot();
            if (activeDiscord.HasValue) break;
            SetState(PipelineState.WaitingForDiscord, "Waiting for Discord.exe (Discord-only capture)...");
            try { await Task.Delay(2000, ct).ConfigureAwait(false); } catch (OperationCanceledException) { return; }
        }

        if (ct.IsCancellationRequested || !activeDiscord.HasValue) return;

        // Start WASAPI process loopback restricted to Discord's process tree
        var loopback = new WasapiProcessLoopback();
        lock (_stateLock) _loopback = loopback;

        // Forward audio chunks + publish RMS meter without blocking capture
        var meteredChannel = Channel.CreateBounded<AudioChunk>(new BoundedChannelOptions(30)
        {
            FullMode = BoundedChannelFullMode.DropOldest,
            SingleReader = true,
            SingleWriter = true
        });

        try
        {
            await loopback.StartAsync(activeDiscord.Value.RootPid, meteredChannel.Writer, ct).ConfigureAwait(false);
        }
        catch (Exception ex)
        {
            SetState(PipelineState.Error, $"WASAPI Discord loopback error: {ex.Message}");
            return;
        }

        SetState(PipelineState.MonitoringDiscord, $"MONITORING DISCORD (PID {activeDiscord.Value.RootPid}) · WAITING FOR SPEECH · NO TX");

        // Monitor Discord PID so if Discord restarts we re-attach cleanly
        var watchTask = Task.Run(async () =>
        {
            while (!ct.IsCancellationRequested)
            {
                try { await Task.Delay(3000, ct).ConfigureAwait(false); } catch (OperationCanceledException) { break; }
                var current = DiscordProcessFinder.FindDiscordRoot();
                if (current.HasValue && activeDiscord.HasValue && current.Value.RootPid != activeDiscord.Value.RootPid)
                {
                    activeDiscord = current;
                    try
                    {
                        await loopback.StartAsync(current.Value.RootPid, meteredChannel.Writer, ct).ConfigureAwait(false);
                    }
                    catch { }
                }
            }
        }, ct);

        // Speech-gated streaming: monitor Discord locally at $0 cost while silent,
        // open ElevenLabs Scribe v3 Live with 400ms pre-roll the instant Discord audio appears,
        // and return to standby after 12s of continuous silence.
        var preRoll = new Queue<AudioChunk>(PreRollChunks + 1);
        Channel<AudioChunk>? activeAudioChannel = null;
        CancellationTokenSource? sessionCts = null;
        Task? sessionTask = null;
        int silentMs = 0;

        async Task CloseActiveSessionAsync()
        {
            if (sessionCts != null)
            {
                try { sessionCts.Cancel(); } catch { }
                activeAudioChannel?.Writer.TryComplete();
                if (sessionTask != null)
                {
                    try { await sessionTask.WaitAsync(TimeSpan.FromMilliseconds(800)).ConfigureAwait(false); } catch { }
                }
                sessionCts.Dispose();
                sessionCts = null;
                activeAudioChannel = null;
                sessionTask = null;
            }
        }

        try
        {
            await foreach (var chunk in meteredChannel.Reader.ReadAllAsync(ct).ConfigureAwait(false))
            {
                AudioLevelUpdated?.Invoke(chunk.RmsLevel);
                if (fatalOccurred) break;

                bool hasAudio = chunk.RmsLevel >= SpeechRmsThreshold;

                if (activeAudioChannel == null)
                {
                    preRoll.Enqueue(chunk);
                    while (preRoll.Count > PreRollChunks) preRoll.Dequeue();

                    if (hasAudio)
                    {
                        string strategy;
                        double vadSec;
                        bool autoBidirectional;
                        TranslationProviderKind providerKind;
                        lock (_stateLock)
                        {
                            strategy = _settings.CommitStrategy;
                            vadSec = _settings.VadSilenceThresholdSecs;
                            autoBidirectional = _settings.AutoBidirectional;
                            providerKind = _settings.TranslationProvider;
                        }
                        _ = TranslationProviderFactory.WarmUpAsync(providerKind, ct);

                        activeAudioChannel = Channel.CreateBounded<AudioChunk>(new BoundedChannelOptions(30)
                        {
                            FullMode = BoundedChannelFullMode.DropOldest,
                            SingleReader = true,
                            SingleWriter = true
                        });
                        while (preRoll.Count > 0)
                            activeAudioChannel.Writer.TryWrite(preRoll.Dequeue());

                        sessionCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                        var reader = activeAudioChannel.Reader;
                        var sToken = sessionCts.Token;
                        silentMs = 0;
                        sessionTask = Task.Run(() => scribe.RunSessionLoopAsync(
                            sttKeyProvider,
                            strategy,
                            vadSec,
                            autoBidirectional,
                            reader,
                            sToken), sToken);
                    }
                }
                else
                {
                    activeAudioChannel.Writer.TryWrite(chunk);
                    if (hasAudio)
                    {
                        silentMs = 0;
                    }
                    else
                    {
                        silentMs += 100;
                        if (silentMs >= SilenceStandbyMs)
                        {
                            await CloseActiveSessionAsync().ConfigureAwait(false);
                            if (!ct.IsCancellationRequested && !fatalOccurred && activeDiscord.HasValue)
                            {
                                SetState(PipelineState.MonitoringDiscord, $"MONITORING DISCORD (PID {activeDiscord.Value.RootPid}) · STANDBY · NO TX");
                            }
                        }
                    }
                }
            }
        }
        finally
        {
            loopback.Stop();
            await CloseActiveSessionAsync().ConfigureAwait(false);
            meteredChannel.Writer.TryComplete();
            translationChannel.Writer.TryComplete();
            try { await Task.WhenAll(translationTask, watchTask).WaitAsync(TimeSpan.FromMilliseconds(500)); } catch { }
        }
    }

    private void SetState(PipelineState state, string detail)
    {
        State = state;
        StatusDetail = detail;
        StateChanged?.Invoke(state, detail);
    }

    public void Dispose()
    {
        Stop(clearSubtitles: false);
    }
}
