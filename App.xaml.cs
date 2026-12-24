using System;
using System.Diagnostics;
using System.IO;
using System.Threading;
using System.Threading.Channels;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Threading;
using Dolmetscher.Models;
using Dolmetscher.Services;
using Dolmetscher.UI;

namespace Dolmetscher;

public partial class App : Application
{
    private AppSettings _settings = null!;
    private PipelineCoordinator _pipeline = null!;
    private OverlayWindow _overlay = null!;
    private TrayController _tray = null!;
    private SettingsWindow? _settingsWindow;
    private DispatcherTimer? _spendTimer;
    private Mutex? _singleInstanceMutex;

    protected override void OnStartup(StartupEventArgs e)
    {
        // Software-only WPF rendering avoids allocating D3D9 GPU surfaces for a lightweight text overlay.
        RenderOptions.ProcessRenderMode = RenderMode.SoftwareOnly;
        base.OnStartup(e);

        // Optional CLI modes for automated verification and credential seeding
        if (e.Args.Length > 0 && e.Args[0] == "--import-key-from-file" && e.Args.Length >= 2)
        {
            string target = e.Args.Length >= 3 ? e.Args[2] : CredentialStore.ElevenLabsTarget;
            RunImportKeyFromFile(e.Args[1], target);
            Shutdown(0);
            return;
        }

        if (e.Args.Length > 0 && e.Args[0] == "--self-test")
        {
            string? pcmPath = e.Args.Length >= 2 ? e.Args[1] : null;
            string? reportPath = e.Args.Length >= 3 ? e.Args[2] : null;
            int code = Task.Run(() => RunSelfTestAsync(pcmPath, reportPath)).GetAwaiter().GetResult();
            Shutdown(code);
            return;
        }

        if (e.Args.Length >= 4 && e.Args[0] == "--test-loopback-pid")
        {
            uint pid = uint.Parse(e.Args[1]);
            int durMs = int.Parse(e.Args[2]);
            int code = Task.Run(() => RunLoopbackIsolationTestAsync(pid, durMs, e.Args[3])).GetAwaiter().GetResult();
            Shutdown(code);
            return;
        }

        _singleInstanceMutex = new Mutex(true, "Local\\DolmetscherSingleInstance", out bool createdNew);
        if (!createdNew)
        {
            Shutdown(0);
            return;
        }

        _settings = AppSettings.Load();
        _pipeline = new PipelineCoordinator(_settings);
        _overlay = new OverlayWindow(_settings);
        _tray = new TrayController();

        _overlay.BoundsChanged += () => _settings.Save();

        _tray.StartRequested += () => _pipeline.Start();
        _tray.PauseRequested += () => _pipeline.Pause();
        _tray.StopRequested += () => _pipeline.Stop(clearSubtitles: true);
        _tray.ToggleVisibilityRequested += ToggleOverlayVisibility;
        _tray.ToggleUnlockRequested += ToggleOverlayUnlock;
        _tray.ToggleStartPauseRequested += () =>
        {
            if (_pipeline.IsRunning) _pipeline.Pause();
            else _pipeline.Start();
        };
        _tray.SettingsRequested += OpenSettings;
        _tray.ExitRequested += ExitApplication;

        _pipeline.StateChanged += (state, detail) => Dispatcher.BeginInvoke(() =>
        {
            var snap = _pipeline.Budget.Snapshot();
            _overlay.UpdatePipelineState(state, detail, snap.SpendUsd, snap.LimitUsd);
            _tray.UpdateMenuState(state, _overlay.IsVisible, _overlay.IsUnlocked, $"Dolmetscher — {detail}");
        });

        _pipeline.SubtitleUpdated += update => Dispatcher.BeginInvoke(() =>
        {
            _overlay.UpdateSubtitle(update);
        });

        _pipeline.AudioLevelUpdated += rms => Dispatcher.BeginInvoke(() =>
        {
            _overlay.UpdateAudioLevel(rms);
        });

        _spendTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1) };
        _spendTimer.Tick += (_, _) =>
        {
            if (_pipeline.IsTransmitting)
            {
                var snap = _pipeline.Budget.Snapshot();
                _overlay.UpdatePipelineState(_pipeline.State, _pipeline.StatusDetail, snap.SpendUsd, snap.LimitUsd);
            }
        };
        _spendTimer.Start();

        _overlay.Show();
        _tray.UpdateMenuState(PipelineState.Idle, true, false, "Dolmetscher — Idle (Right-click to Start)");

        // Auto-start local Discord monitoring if ElevenLabs credentials are stored
        // (speech-gated: zero audio transmitted and zero API usage until Discord audio is detected)
        bool hasSttKey = _settings.SttProvider switch
        {
            SttProviderKind.Deepgram => CredentialStore.Has(CredentialStore.DeepgramTarget),
            SttProviderKind.GroqCloud => CredentialStore.Has(CredentialStore.GroqTarget),
            _ => CredentialStore.Has(CredentialStore.ElevenLabsTarget)
        };
        if (hasSttKey)
        {
            _pipeline.Start();
        }

        // Trim one-time startup JIT/XAML working set pages once idle
        var trimTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1.5) };
        trimTimer.Tick += (_, _) =>
        {
            trimTimer.Stop();
            NativeMethods.TrimWorkingSet();
        };
        trimTimer.Start();
    }

    private void ToggleOverlayVisibility()
    {
        if (_overlay.IsVisible)
            _overlay.Hide();
        else
            _overlay.Show();

        _tray.UpdateMenuState(_pipeline.State, _overlay.IsVisible, _overlay.IsUnlocked, $"Dolmetscher — {_pipeline.StatusDetail}");
    }

    private void ToggleOverlayUnlock()
    {
        _overlay.SetUnlocked(!_overlay.IsUnlocked);
        if (!_overlay.IsUnlocked)
            _settings.Save();

        _tray.UpdateMenuState(_pipeline.State, _overlay.IsVisible, _overlay.IsUnlocked, $"Dolmetscher — {_pipeline.StatusDetail}");
    }

    private void OpenSettings()
    {
        if (_settingsWindow != null && _settingsWindow.IsLoaded)
        {
            _settingsWindow.Activate();
            return;
        }

        _settingsWindow = new SettingsWindow(_settings, _pipeline, updated =>
        {
            _overlay.ApplySettings(updated);
            _pipeline.UpdateSettings(updated);
        });
        _settingsWindow.Closed += (_, _) => _settingsWindow = null;
        _settingsWindow.Show();
    }

    private void ExitApplication()
    {
        _spendTimer?.Stop();
        _pipeline.Dispose();
        _tray.Dispose();
        _overlay.Close();
        _singleInstanceMutex?.Dispose();
        Shutdown(0);
    }

    protected override void OnExit(ExitEventArgs e)
    {
        _pipeline?.Dispose();
        _tray?.Dispose();
        _singleInstanceMutex?.Dispose();
        base.OnExit(e);
    }

    private static void RunImportKeyFromFile(string path, string target)
    {
        if (!File.Exists(path)) return;
        var key = File.ReadAllText(path).Trim();
        if (!string.IsNullOrWhiteSpace(key))
        {
            CredentialStore.Write(target, key);
        }
    }

    private static async Task<int> RunSelfTestAsync(string? pcmPath, string? reportPath)
    {
        var lines = new System.Collections.Generic.List<string>();
        void Log(string s) => lines.Add(s);

        try
        {
            Log($"CredentialStore.Has(ElevenLabs)={CredentialStore.Has(CredentialStore.ElevenLabsTarget)}");

            // 1. Verify Discord root process discovery + WASAPI process loopback activation on live Discord
            var discord = DiscordProcessFinder.FindDiscordRoot();
            Log(discord.HasValue
                ? $"DiscordFound: {discord.Value.ProcessName} RootPid={discord.Value.RootPid} ChildCount={discord.Value.ChildCount}"
                : "DiscordFound: NONE");

            if (discord.HasValue)
            {
                var ch = Channel.CreateBounded<AudioChunk>(20);
                using var lb = new WasapiProcessLoopback();
                using var cts = new CancellationTokenSource(TimeSpan.FromMilliseconds(800));
                await lb.StartAsync(discord.Value.RootPid, ch.Writer, cts.Token);
                int chunks = 0;
                double maxRms = 0;
                try
                {
                    await foreach (var c in ch.Reader.ReadAllAsync(cts.Token))
                    {
                        chunks++;
                        if (c.RmsLevel > maxRms) maxRms = c.RmsLevel;
                        if (chunks >= 4) break;
                    }
                }
                catch (OperationCanceledException) { }
                lb.Stop();
                Log($"DiscordLoopback: OK Format='{lb.CaptureFormatDescription}' Chunks={chunks} MaxRms={maxRms:F6}");
            }

            // 2. End-to-end controlled German audio -> ElevenLabs scribe_v3_live -> Turkish translation + immediate Stop verification
            if (!string.IsNullOrEmpty(pcmPath) && File.Exists(pcmPath))
            {
                byte[] pcm = await File.ReadAllBytesAsync(pcmPath);
                var audioCh = Channel.CreateBounded<AudioChunk>(new BoundedChannelOptions(30) { FullMode = BoundedChannelFullMode.DropOldest });
                var scribe = new ElevenLabsScribeClient();
                var settings = AppSettings.Load();
                var translator = TranslationProviderFactory.Create(settings);
                var sw = Stopwatch.StartNew();

                long streamStartMs = 0;
                long speechEndMs = 0;
                long? firstPartialMs = null;
                long? committedMs = null;
                long? translatedMs = null;
                string? committedGerman = null;
                string? translatedTurkish = null;
                string? sessionModel = null;
                var readyTcs = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
                var doneTcs = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);

                using var runCts = new CancellationTokenSource(TimeSpan.FromSeconds(18));

                scribe.SessionStarted += (sid, model) =>
                {
                    sessionModel = model;
                    Log($"E2E SessionStarted: sid={sid} model={model} at {sw.ElapsedMilliseconds}ms");
                    readyTcs.TrySetResult(true);
                };
                scribe.PartialTranscript += (txt, language, prob, tsMs) =>
                {
                    if (!firstPartialMs.HasValue && !string.IsNullOrWhiteSpace(txt))
                    {
                        firstPartialMs = sw.ElapsedMilliseconds;
                        Log($"E2E FirstPartial at {firstPartialMs}ms: '{txt}' (turnProb={prob})");
                    }
                };
                scribe.CommittedTranscript += (txt, language, tsMs) =>
                {
                    committedMs = sw.ElapsedMilliseconds;
                    committedGerman = txt;
                    Log($"E2E Committed at {committedMs}ms: '{txt}'");
                    _ = Task.Run(async () =>
                    {
                        try
                        {
                            var tSw = Stopwatch.StartNew();
                            translatedTurkish = await translator.TranslateGermanToTurkishAsync(txt, CancellationToken.None);
                            tSw.Stop();
                            translatedMs = sw.ElapsedMilliseconds;
                            Log($"E2E Translated ({translator.DisplayName}) in {tSw.ElapsedMilliseconds}ms -> '{translatedTurkish}'");
                        }
                        catch (Exception ex) { Log($"E2E TranslateError: {ex.Message}"); }
                        finally { doneTcs.TrySetResult(true); }
                    });
                };
                scribe.ErrorReceived += (type, msg, fatal) =>
                {
                    Log($"E2E Error: {type} fatal={fatal} msg={msg}");
                    if (fatal) { readyTcs.TrySetResult(false); doneTcs.TrySetResult(false); }
                };

                var loopTask = scribe.RunSessionLoopAsync(
                    () => CredentialStore.Read(CredentialStore.ElevenLabsTarget),
                    "turn_prediction",
                    settings.VadSilenceThresholdSecs,
                    settings.AutoBidirectional,
                    audioCh.Reader,
                    runCts.Token);

                await TranslationProviderFactory.WarmUpAsync(settings.TranslationProvider, runCts.Token);

                bool ready = await readyTcs.Task.WaitAsync(TimeSpan.FromSeconds(8));
                if (ready)
                {
                    streamStartMs = sw.ElapsedMilliseconds;
                    int chunk = 3200;
                    int off = 0, idx = 0;
                    while (off < pcm.Length && !runCts.IsCancellationRequested)
                    {
                        int len = Math.Min(chunk, pcm.Length - off);
                        var slice = new byte[len];
                        Buffer.BlockCopy(pcm, off, slice, 0, len);
                        audioCh.Writer.TryWrite(new AudioChunk(slice, WasapiProcessLoopback.ComputeRmsPcm16(slice), Environment.TickCount64));
                        off += len; idx++;
                        long wait = streamStartMs + idx * 100L - sw.ElapsedMilliseconds;
                        if (wait > 0) await Task.Delay((int)wait, runCts.Token);
                    }
                    speechEndMs = sw.ElapsedMilliseconds;
                    var sil = new byte[chunk];
                    for (int i = 0; i < 25 && !doneTcs.Task.IsCompleted && !runCts.IsCancellationRequested; i++)
                    {
                        audioCh.Writer.TryWrite(new AudioChunk(sil, 0.0, Environment.TickCount64));
                        await Task.Delay(100, runCts.Token);
                    }
                    try { await doneTcs.Task.WaitAsync(TimeSpan.FromSeconds(4)); } catch { }
                }

                // Verify immediate stop terminates WebSocket/API loop cleanly
                var stopSw = Stopwatch.StartNew();
                runCts.Cancel();
                audioCh.Writer.TryComplete();
                try { await loopTask.WaitAsync(TimeSpan.FromSeconds(3)); } catch { }
                stopSw.Stop();

                Log($"E2E StopTerminationMs={stopSw.ElapsedMilliseconds}");
                Log($"E2E Summary: Model={sessionModel} FirstPartialMs={(firstPartialMs.HasValue ? firstPartialMs.Value - streamStartMs : -1)} CommitAfterSpeechEndMs={(committedMs.HasValue ? committedMs.Value - speechEndMs : -1)} EndToEndAfterSpeechEndMs={(translatedMs.HasValue ? translatedMs.Value - speechEndMs : -1)}");
            }

            return 0;
        }
        catch (Exception ex)
        {
            Log($"SelfTestException: {ex}");
            return 1;
        }
        finally
        {
            if (!string.IsNullOrEmpty(reportPath))
                await File.WriteAllLinesAsync(reportPath, lines);
        }
    }

    private static async Task<int> RunLoopbackIsolationTestAsync(uint pid, int durationMs, string reportPath)
    {
        try
        {
            var ch = Channel.CreateBounded<AudioChunk>(64);
            using var lb = new WasapiProcessLoopback();
            using var cts = new CancellationTokenSource(TimeSpan.FromMilliseconds(durationMs));
            await lb.StartAsync(pid, ch.Writer, cts.Token);
            int chunks = 0;
            double maxRms = 0;
            double sumRms = 0;
            long totalBytes = 0;
            try
            {
                await foreach (var c in ch.Reader.ReadAllAsync(cts.Token))
                {
                    chunks++;
                    totalBytes += c.Pcm16kMono.Length;
                    sumRms += c.RmsLevel;
                    if (c.RmsLevel > maxRms) maxRms = c.RmsLevel;
                }
            }
            catch (OperationCanceledException) { }
            lb.Stop();
            double avgRms = chunks > 0 ? sumRms / chunks : 0;
            await File.WriteAllTextAsync(reportPath,
                $"PID={pid} Format='{lb.CaptureFormatDescription}' Chunks={chunks} Bytes={totalBytes} AvgRms={avgRms:F6} MaxRms={maxRms:F6}");
            return 0;
        }
        catch (Exception ex)
        {
            await File.WriteAllTextAsync(reportPath, $"ERROR: {ex.Message}");
            return 1;
        }
    }
}
