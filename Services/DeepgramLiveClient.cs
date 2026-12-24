using System;
using System.Collections.Generic;
using System.IO;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Channels;
using System.Threading.Tasks;

namespace Dolmetscher.Services;

public sealed class DeepgramLiveClient : ISpeechToTextClient
{
    private readonly string _model;

    public event Action<ScribeConnectionState, string>? StateChanged;
    public event Action<string, string>? SessionStarted;
    public event Action<string, string, double?, long>? PartialTranscript;
    public event Action<string, string, long>? CommittedTranscript;
    public event Action<string, string, bool>? ErrorReceived;
    public event Action<double>? AudioStreamedSeconds;

    public DeepgramLiveClient(string model = "nova-3")
    {
        _model = string.IsNullOrWhiteSpace(model) ? "nova-3" : model.Trim();
    }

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
                StateChanged?.Invoke(ScribeConnectionState.FatalError, "Deepgram API key missing in Windows Credential Manager.");
                ErrorReceived?.Invoke("auth_error", "Deepgram API key not configured.", true);
                return;
            }

            bool fatalStop = false;
            bool connectedOnce = false;

            try
            {
                StateChanged?.Invoke(ScribeConnectionState.Connecting, $"Connecting to Deepgram ({_model})...");

                using var ws = new ClientWebSocket();
                ws.Options.SetRequestHeader("Authorization", "Token " + apiKey);
                ws.Options.KeepAliveInterval = TimeSpan.FromSeconds(15);

                int endpointingMs = (int)Math.Clamp(Math.Round(vadSilenceThresholdSecs * 1000), 250, 1500);
                string langParam = autoBidirectional ? "multi" : "de";
                var uri = new Uri($"wss://api.deepgram.com/v1/listen?model={Uri.EscapeDataString(_model)}&language={langParam}&encoding=linear16&sample_rate=16000&channels=1&interim_results=true&smart_format=true&punctuate=true&endpointing={endpointingMs}&utterance_end_ms=1000");

                await ws.ConnectAsync(uri, ct).ConfigureAwait(false);
                connectedOnce = true;
                backoffMs = 1000;

                SessionStarted?.Invoke("deepgram", _model);
                StateChanged?.Invoke(ScribeConnectionState.ConnectedTransmitting, $"LIVE · Deepgram {_model}");

                using var sessionCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                var recvTask = ReceiveLoopAsync(ws, isFatal =>
                {
                    if (isFatal) fatalStop = true;
                    try { sessionCts.Cancel(); } catch { }
                }, sessionCts.Token);

                await SendLoopAsync(ws, audioReader, sessionCts.Token).ConfigureAwait(false);

                if (ws.State == WebSocketState.Open)
                {
                    using var closeCts = new CancellationTokenSource(TimeSpan.FromMilliseconds(500));
                    try
                    {
                        var closeMsg = Encoding.UTF8.GetBytes("{\"type\":\"CloseStream\"}");
                        await ws.SendAsync(new ArraySegment<byte>(closeMsg), WebSocketMessageType.Text, true, closeCts.Token).ConfigureAwait(false);
                        await ws.CloseOutputAsync(WebSocketCloseStatus.NormalClosure, "client_stop", closeCts.Token).ConfigureAwait(false);
                    }
                    catch { }
                }

                try { await recvTask.WaitAsync(TimeSpan.FromMilliseconds(500)).ConfigureAwait(false); } catch { }
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested)
            {
                break;
            }
            catch (WebSocketException wex)
            {
                string msg = wex.Message;
                bool is402 = msg.Contains("402", StringComparison.OrdinalIgnoreCase);
                bool isAuth = msg.Contains("401", StringComparison.OrdinalIgnoreCase) || msg.Contains("403", StringComparison.OrdinalIgnoreCase);
                if (is402)
                {
                    fatalStop = true;
                    string detail = "Deepgram HTTP 402: Project has insufficient credits (activate free credits or add funds at console.deepgram.com).";
                    StateChanged?.Invoke(ScribeConnectionState.FatalError, detail);
                    ErrorReceived?.Invoke("payment_required", detail, true);
                }
                else if (isAuth)
                {
                    fatalStop = true;
                    string detail = "Deepgram authentication failed (HTTP 401/403). Check API key in Settings.";
                    StateChanged?.Invoke(ScribeConnectionState.FatalError, detail);
                    ErrorReceived?.Invoke("auth_error", detail, true);
                }
                else if (!ct.IsCancellationRequested)
                {
                    ErrorReceived?.Invoke("connection_error", msg, false);
                }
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

            int delayMs = Math.Min(backoffMs, maxBackoffMs) + Random.Shared.Next(0, 250);
            StateChanged?.Invoke(ScribeConnectionState.Reconnecting, $"Reconnecting Deepgram in {delayMs / 1000.0:0.0}s...");
            try { await Task.Delay(delayMs, ct).ConfigureAwait(false); } catch (OperationCanceledException) { break; }
            backoffMs = connectedOnce ? 2000 : Math.Min(backoffMs * 2, maxBackoffMs);
        }
    }

    private async Task SendLoopAsync(ClientWebSocket ws, ChannelReader<AudioChunk> reader, CancellationToken ct)
    {
        await foreach (var chunk in reader.ReadAllAsync(ct).ConfigureAwait(false))
        {
            if (ws.State != WebSocketState.Open || ct.IsCancellationRequested)
                break;

            await ws.SendAsync(new ArraySegment<byte>(chunk.Pcm16kMono), WebSocketMessageType.Binary, true, ct).ConfigureAwait(false);
            AudioStreamedSeconds?.Invoke(chunk.Pcm16kMono.Length / 32000.0);
        }
    }

    private async Task ReceiveLoopAsync(ClientWebSocket ws, Action<bool> onTerminated, CancellationToken ct)
    {
        var buf = new byte[32768];
        var finalSegments = new List<string>();
        string lastLang = "de";

        void FlushCommitted(long nowMs)
        {
            if (finalSegments.Count == 0) return;
            string full = string.Join(" ", finalSegments).Trim();
            finalSegments.Clear();
            if (!string.IsNullOrWhiteSpace(full))
                CommittedTranscript?.Invoke(full, lastLang, nowMs);
        }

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
                        FlushCommitted(Environment.TickCount64);
                        onTerminated(false);
                        return;
                    }
                    ms.Write(buf, 0, res.Count);
                } while (!res.EndOfMessage);

                string raw = Encoding.UTF8.GetString(ms.ToArray());
                using var doc = JsonDocument.Parse(raw);
                var root = doc.RootElement;
                string type = root.TryGetProperty("type", out var tp) ? (tp.GetString() ?? string.Empty) : string.Empty;
                long nowMs = Environment.TickCount64;

                if (type == "Results")
                {
                    bool isFinal = root.TryGetProperty("is_final", out var fp) && fp.GetBoolean();
                    bool speechFinal = root.TryGetProperty("speech_final", out var sf) && sf.GetBoolean();
                    string transcript = string.Empty;
                    string detectedLang = lastLang;
                    if (root.TryGetProperty("channel", out var ch)
                        && ch.TryGetProperty("alternatives", out var alts)
                        && alts.GetArrayLength() > 0)
                    {
                        var alt0 = alts[0];
                        if (alt0.TryGetProperty("transcript", out var tr))
                            transcript = (tr.GetString() ?? string.Empty).Trim();
                        if (alt0.TryGetProperty("languages", out var langs) && langs.ValueKind == JsonValueKind.Array && langs.GetArrayLength() > 0)
                        {
                            string rawLang = (langs[0].GetString() ?? "de").ToLowerInvariant();
                            detectedLang = rawLang.StartsWith("tr") ? "tr" : "de";
                            lastLang = detectedLang;
                        }
                    }

                    if (!string.IsNullOrEmpty(transcript))
                    {
                        if (isFinal)
                        {
                            finalSegments.Add(transcript);
                            string combined = string.Join(" ", finalSegments);
                            if (speechFinal)
                            {
                                FlushCommitted(nowMs);
                            }
                            else
                            {
                                // Emit immediately on every finalized clause so long Discord turns translate right away
                                CommittedTranscript?.Invoke(combined, detectedLang, nowMs);
                                // Keep rolling window concise during long monologues
                                if (finalSegments.Count >= 3)
                                    finalSegments.RemoveAt(0);
                            }
                        }
                        else
                        {
                            string combined = finalSegments.Count > 0
                                ? string.Join(" ", finalSegments) + " " + transcript
                                : transcript;
                            PartialTranscript?.Invoke(combined, detectedLang, null, nowMs);
                        }
                    }
                    else if (speechFinal)
                    {
                        FlushCommitted(nowMs);
                    }
                }
                else if (type == "UtteranceEnd")
                {
                    FlushCommitted(nowMs);
                }
                else if (type == "Error")
                {
                    string errMsg = root.TryGetProperty("message", out var mp) ? (mp.GetString() ?? "Deepgram error") : raw;
                    StateChanged?.Invoke(ScribeConnectionState.FatalError, errMsg);
                    ErrorReceived?.Invoke("deepgram_error", errMsg, true);
                    onTerminated(true);
                    return;
                }
            }
        }
        catch (OperationCanceledException) { }
        catch (Exception ex)
        {
            if (!ct.IsCancellationRequested)
            {
                ErrorReceived?.Invoke("receive_error", ex.Message, false);
                onTerminated(false);
            }
        }
    }
}
