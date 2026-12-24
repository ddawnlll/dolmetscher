using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Channels;
using System.Threading.Tasks;

namespace Dolmetscher.Services;

public enum ScribeConnectionState
{
    Disconnected,
    Connecting,
    ConnectedTransmitting,
    Reconnecting,
    FatalError
}

public interface ISpeechToTextClient
{
    event Action<ScribeConnectionState, string>? StateChanged;
    event Action<string, string>? SessionStarted;
    event Action<string, string, double?, long>? PartialTranscript;
    event Action<string, string, long>? CommittedTranscript;
    event Action<string, string, bool>? ErrorReceived;
    event Action<double>? AudioStreamedSeconds;

    Task RunSessionLoopAsync(
        Func<string?> apiKeyProvider,
        string commitStrategy,
        double vadSilenceThresholdSecs,
        bool autoBidirectional,
        ChannelReader<AudioChunk> audioReader,
        CancellationToken ct);
}

public sealed class ElevenLabsScribeClient : ISpeechToTextClient
{
    public const string RequiredModelId = "scribe_v3_live";
    private const string EndpointBase = "wss://api.elevenlabs.io/v1/speech-to-text/realtime";

    private static readonly HashSet<string> FatalServerErrors = new(StringComparer.OrdinalIgnoreCase)
    {
        "auth_error",
        "quota_exceeded",
        "unaccepted_terms",
        "invalid_request"
    };

    public event Action<ScribeConnectionState, string>? StateChanged;
    public event Action<string, string>? SessionStarted;
    public event Action<string, string, double?, long>? PartialTranscript;
    public event Action<string, string, long>? CommittedTranscript;
    public event Action<string, string, bool>? ErrorReceived;
    public event Action<double>? AudioStreamedSeconds;

    public async Task RunSessionLoopAsync(
        Func<string?> apiKeyProvider,
        string commitStrategy,
        double vadSilenceThresholdSecs,
        bool autoBidirectional,
        ChannelReader<AudioChunk> audioReader,
        CancellationToken ct)
    {
        int backoffMs = 1000;
        const int maxBackoffMs = 30_000;

        while (!ct.IsCancellationRequested)
        {
            var apiKey = apiKeyProvider();
            if (string.IsNullOrWhiteSpace(apiKey))
            {
                StateChanged?.Invoke(ScribeConnectionState.FatalError, "ElevenLabs API key missing in Windows Credential Manager.");
                ErrorReceived?.Invoke("auth_error", "ElevenLabs API key not configured.", true);
                return;
            }

            bool fatalStop = false;
            bool connectedOnce = false;

            try
            {
                StateChanged?.Invoke(ScribeConnectionState.Connecting, "Connecting to ElevenLabs Scribe v3 Live...");

                using var ws = new ClientWebSocket();
                ws.Options.SetRequestHeader("xi-api-key", apiKey);
                ws.Options.KeepAliveInterval = TimeSpan.FromSeconds(15);

                var strategy = commitStrategy == "vad" ? "vad" : "turn_prediction";
                var vadSec = Math.Clamp(vadSilenceThresholdSecs, 0.3, 3.0).ToString("0.0", CultureInfo.InvariantCulture);
                var uri = new Uri($"{EndpointBase}?model_id={RequiredModelId}&language_code=de&audio_format=pcm_16000&commit_strategy={strategy}&vad_silence_threshold_secs={vadSec}");

                await ws.ConnectAsync(uri, ct).ConfigureAwait(false);
                connectedOnce = true;
                backoffMs = 1000;

                using var sessionCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                var sessionReady = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);

                var receiveTask = ReceiveLoopAsync(ws, sessionReady, isFatal =>
                {
                    if (isFatal) fatalStop = true;
                    try { sessionCts.Cancel(); } catch { }
                }, sessionCts.Token);

                // Wait for session_started (or closure/error)
                using var readyTimeout = new CancellationTokenSource(TimeSpan.FromSeconds(10));
                using var readyLinked = CancellationTokenSource.CreateLinkedTokenSource(sessionCts.Token, readyTimeout.Token);
                bool started = false;
                try
                {
                    started = await sessionReady.Task.WaitAsync(readyLinked.Token).ConfigureAwait(false);
                }
                catch (OperationCanceledException) when (!ct.IsCancellationRequested)
                {
                    started = false;
                }

                if (started && !fatalStop && ws.State == WebSocketState.Open)
                {
                    StateChanged?.Invoke(ScribeConnectionState.ConnectedTransmitting, $"LIVE · {RequiredModelId} ({strategy})");
                    await SendLoopAsync(ws, audioReader, sessionCts.Token).ConfigureAwait(false);
                }

                // Immediate clean shutdown of WebSocket so billing/usage ends right away
                if (ws.State == WebSocketState.Open || ws.State == WebSocketState.CloseReceived)
                {
                    using var closeCts = new CancellationTokenSource(TimeSpan.FromMilliseconds(500));
                    try
                    {
                        await ws.CloseOutputAsync(WebSocketCloseStatus.NormalClosure, "client_stop", closeCts.Token).ConfigureAwait(false);
                    }
                    catch { }
                }

                try { await receiveTask.WaitAsync(TimeSpan.FromMilliseconds(500)).ConfigureAwait(false); } catch { }
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested)
            {
                break;
            }
            catch (Exception ex)
            {
                if (!ct.IsCancellationRequested)
                {
                    ErrorReceived?.Invoke("connection_error", ex.Message, false);
                }
            }

            if (ct.IsCancellationRequested || fatalStop)
                break;

            int jitterMs = Random.Shared.Next(0, 250);
            int delayMs = Math.Min(backoffMs, maxBackoffMs) + jitterMs;
            StateChanged?.Invoke(ScribeConnectionState.Reconnecting, $"Reconnecting in {delayMs / 1000.0:0.0}s...");
            try
            {
                await Task.Delay(delayMs, ct).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                break;
            }

            backoffMs = connectedOnce ? 2000 : Math.Min(backoffMs * 2, maxBackoffMs);
        }

        if (ct.IsCancellationRequested)
        {
            StateChanged?.Invoke(ScribeConnectionState.Disconnected, "Stopped");
        }
    }

    private async Task SendLoopAsync(ClientWebSocket ws, ChannelReader<AudioChunk> reader, CancellationToken ct)
    {
        await foreach (var chunk in reader.ReadAllAsync(ct).ConfigureAwait(false))
        {
            if (ws.State != WebSocketState.Open || ct.IsCancellationRequested)
                break;

            var payload = JsonSerializer.Serialize(new
            {
                message_type = "input_audio_chunk",
                audio_base_64 = Convert.ToBase64String(chunk.Pcm16kMono),
                commit = false,
                sample_rate = 16000
            });

            var bytes = Encoding.UTF8.GetBytes(payload);
            await ws.SendAsync(new ArraySegment<byte>(bytes), WebSocketMessageType.Text, true, ct).ConfigureAwait(false);
            AudioStreamedSeconds?.Invoke(chunk.Pcm16kMono.Length / 32000.0);
        }
    }

    private async Task ReceiveLoopAsync(
        ClientWebSocket ws,
        TaskCompletionSource<bool> sessionReady,
        Action<bool> onSessionTerminated,
        CancellationToken ct)
    {
        var buf = new byte[32768];
        try
        {
            while ((ws.State == WebSocketState.Open || ws.State == WebSocketState.CloseSent) && !ct.IsCancellationRequested)
            {
                using var ms = new MemoryStream();
                WebSocketReceiveResult res;
                do
                {
                    res = await ws.ReceiveAsync(new ArraySegment<byte>(buf), ct).ConfigureAwait(false);
                    if (res.MessageType == WebSocketMessageType.Close)
                    {
                        string desc = res.CloseStatusDescription ?? string.Empty;
                        bool fatal = desc.Contains("insufficient_funds", StringComparison.OrdinalIgnoreCase)
                                     || desc.Contains("auth", StringComparison.OrdinalIgnoreCase);
                        if (fatal)
                        {
                            StateChanged?.Invoke(ScribeConnectionState.FatalError, $"ElevenLabs closed session: {desc}");
                            ErrorReceived?.Invoke("ws_close", desc, true);
                        }
                        sessionReady.TrySetResult(false);
                        onSessionTerminated(fatal);
                        return;
                    }
                    ms.Write(buf, 0, res.Count);
                } while (!res.EndOfMessage);

                string json = Encoding.UTF8.GetString(ms.ToArray());
                HandleServerMessage(json, sessionReady, onSessionTerminated);
            }
        }
        catch (OperationCanceledException)
        {
            sessionReady.TrySetResult(false);
        }
        catch (Exception ex)
        {
            sessionReady.TrySetResult(false);
            if (!ct.IsCancellationRequested)
            {
                ErrorReceived?.Invoke("receive_error", ex.Message, false);
                onSessionTerminated(false);
            }
        }
    }

    private void HandleServerMessage(string json, TaskCompletionSource<bool> sessionReady, Action<bool> onSessionTerminated)
    {
        try
        {
            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement;
            if (!root.TryGetProperty("message_type", out var mtProp))
                return;

            string msgType = mtProp.GetString() ?? string.Empty;
            long nowMs = Environment.TickCount64;

            switch (msgType)
            {
                case "session_started":
                {
                    string sid = root.TryGetProperty("session_id", out var sp) ? (sp.GetString() ?? string.Empty) : string.Empty;
                    string model = string.Empty;
                    if (root.TryGetProperty("config", out var cfg) && cfg.TryGetProperty("model_id", out var mp))
                        model = mp.GetString() ?? string.Empty;

                    if (!string.Equals(model, RequiredModelId, StringComparison.OrdinalIgnoreCase))
                    {
                        string msg = $"Server returned unexpected model '{model}' instead of '{RequiredModelId}'.";
                        StateChanged?.Invoke(ScribeConnectionState.FatalError, msg);
                        ErrorReceived?.Invoke("model_mismatch", msg, true);
                        sessionReady.TrySetResult(false);
                        onSessionTerminated(true);
                        return;
                    }

                    SessionStarted?.Invoke(sid, model);
                    sessionReady.TrySetResult(true);
                    break;
                }
                case "partial_transcript":
                {
                    string text = root.TryGetProperty("text", out var tp) ? (tp.GetString() ?? string.Empty) : string.Empty;
                    double? turnProb = root.TryGetProperty("turn_probability", out var prob) && prob.ValueKind == JsonValueKind.Number
                        ? prob.GetDouble()
                        : null;
                    PartialTranscript?.Invoke(text, "de", turnProb, nowMs);
                    break;
                }
                case "committed_transcript":
                case "committed_transcript_with_timestamps":
                {
                    string text = root.TryGetProperty("text", out var tp) ? (tp.GetString() ?? string.Empty) : string.Empty;
                    if (!string.IsNullOrWhiteSpace(text))
                    {
                        CommittedTranscript?.Invoke(text.Trim(), "de", nowMs);
                    }
                    break;
                }
                default:
                {
                    if (root.TryGetProperty("error", out var ep))
                    {
                        string errMsg = ep.GetString() ?? msgType;
                        bool fatal = FatalServerErrors.Contains(msgType);
                        if (fatal)
                        {
                            StateChanged?.Invoke(ScribeConnectionState.FatalError, $"{msgType}: {errMsg}");
                        }
                        ErrorReceived?.Invoke(msgType, errMsg, fatal);
                        if (fatal)
                        {
                            sessionReady.TrySetResult(false);
                            onSessionTerminated(true);
                        }
                    }
                    break;
                }
            }
        }
        catch
        {
            // Ignore malformed non-JSON frames
        }
    }
}
