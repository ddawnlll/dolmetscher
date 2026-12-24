using System;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Channels;
using System.Threading.Tasks;

namespace Dolmetscher.Services;

/// <summary>
/// Free-tier cloud German STT using Groq's hosted Whisper Large v3 Turbo API (no local model, no credit card required at console.groq.com).
/// Segments utterances via local RMS VAD and streams WAV chunks over HTTP/2 keep-alive.
/// </summary>
public sealed class GroqCloudSttClient : ISpeechToTextClient
{
    private const string Endpoint = "https://api.groq.com/openai/v1/audio/transcriptions";
    private const string ModelId = "whisper-large-v3-turbo";
    private const double SpeechThreshold = 0.0012;

    private static readonly HttpClient SharedHttp = new(new SocketsHttpHandler
    {
        PooledConnectionLifetime = TimeSpan.FromMinutes(5),
        AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate
    })
    {
        Timeout = TimeSpan.FromSeconds(12)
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
        var apiKey = apiKeyProvider();
        if (string.IsNullOrWhiteSpace(apiKey))
        {
            StateChanged?.Invoke(ScribeConnectionState.FatalError, "Groq API key missing. Get a free key at console.groq.com and save in Settings.");
            ErrorReceived?.Invoke("auth_error", "Groq API key not configured.", true);
            return;
        }

        SessionStarted?.Invoke("groq", ModelId);
        StateChanged?.Invoke(ScribeConnectionState.ConnectedTransmitting, "LIVE · Groq Cloud (Free Tier)");

        int pauseCommitMs = (int)Math.Clamp(Math.Round(vadSilenceThresholdSecs * 1000), 400, 2000);
        using var speechBuf = new MemoryStream(32000 * 15);
        bool inSpeech = false;
        int silentMs = 0;
        int speechMs = 0;
        int sincePartialMs = 0;

        await foreach (var chunk in audioReader.ReadAllAsync(ct).ConfigureAwait(false))
        {
            bool hasAudio = chunk.RmsLevel >= SpeechThreshold;
            if (hasAudio)
            {
                inSpeech = true;
                silentMs = 0;
                speechMs += 100;
                sincePartialMs += 100;
                speechBuf.Write(chunk.Pcm16kMono, 0, chunk.Pcm16kMono.Length);

                // Send interim preview on long utterances every 1.4s
                if (sincePartialMs >= 1400 && speechMs >= 1000 && speechMs < 14000)
                {
                    sincePartialMs = 0;
                    var snapshot = speechBuf.ToArray();
                    _ = TranscribeAsync(apiKey, snapshot, isFinal: false, ct);
                }

                // Hard flush at 12 seconds so continuous speech never stalls
                if (speechMs >= 12000)
                {
                    var pcm = speechBuf.ToArray();
                    speechBuf.SetLength(0);
                    speechMs = 0; sincePartialMs = 0;
                    await TranscribeAsync(apiKey, pcm, isFinal: true, ct).ConfigureAwait(false);
                }
            }
            else if (inSpeech)
            {
                silentMs += 100;
                speechBuf.Write(chunk.Pcm16kMono, 0, chunk.Pcm16kMono.Length);
                if (silentMs >= pauseCommitMs)
                {
                    var pcm = speechBuf.ToArray();
                    speechBuf.SetLength(0);
                    inSpeech = false; silentMs = 0; speechMs = 0; sincePartialMs = 0;
                    if (pcm.Length >= 9600) // >= 300ms
                    {
                        await TranscribeAsync(apiKey, pcm, isFinal: true, ct).ConfigureAwait(false);
                    }
                }
            }
        }
    }

    private async Task TranscribeAsync(string apiKey, byte[] pcm16kMono, bool isFinal, CancellationToken ct)
    {
        try
        {
            byte[] wav = WrapPcm16kAsWav(pcm16kMono);
            using var form = new MultipartFormDataContent();
            var audioContent = new ByteArrayContent(wav);
            audioContent.Headers.ContentType = MediaTypeHeaderValue.Parse("audio/wav");
            form.Add(audioContent, "file", "chunk.wav");
            form.Add(new StringContent(ModelId), "model");
            form.Add(new StringContent("de"), "language");
            form.Add(new StringContent("json"), "response_format");
            form.Add(new StringContent("0"), "temperature");

            using var req = new HttpRequestMessage(HttpMethod.Post, Endpoint);
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", apiKey);
            req.Content = form;

            using var resp = await SharedHttp.SendAsync(req, ct).ConfigureAwait(false);
            var raw = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
            if (!resp.IsSuccessStatusCode)
            {
                int code = (int)resp.StatusCode;
                bool fatal = code == 401 || code == 403;
                string msg = $"Groq HTTP {code}: {(raw.Length > 180 ? raw[..180] : raw)}";
                if (fatal) StateChanged?.Invoke(ScribeConnectionState.FatalError, msg);
                ErrorReceived?.Invoke(fatal ? "auth_error" : "groq_error", msg, fatal);
                return;
            }

            if (isFinal)
                AudioStreamedSeconds?.Invoke(pcm16kMono.Length / 32000.0);

            using var doc = JsonDocument.Parse(raw);
            string text = doc.RootElement.TryGetProperty("text", out var tp) ? (tp.GetString() ?? string.Empty).Trim() : string.Empty;
            if (string.IsNullOrWhiteSpace(text)) return;

            long now = Environment.TickCount64;
            if (isFinal)
                CommittedTranscript?.Invoke(text, "de", now);
            else
                PartialTranscript?.Invoke(text, "de", null, now);
        }
        catch (OperationCanceledException) { }
        catch (Exception ex)
        {
            if (!ct.IsCancellationRequested)
                ErrorReceived?.Invoke("groq_error", ex.Message, false);
        }
    }

    private static byte[] WrapPcm16kAsWav(byte[] pcm)
    {
        using var ms = new MemoryStream(44 + pcm.Length);
        using var bw = new BinaryWriter(ms, Encoding.ASCII, leaveOpen: true);
        bw.Write(Encoding.ASCII.GetBytes("RIFF"));
        bw.Write(36 + pcm.Length);
        bw.Write(Encoding.ASCII.GetBytes("WAVE"));
        bw.Write(Encoding.ASCII.GetBytes("fmt "));
        bw.Write(16);
        bw.Write((short)1);     // PCM
        bw.Write((short)1);     // Mono
        bw.Write(16000);        // 16kHz
        bw.Write(32000);        // Byte rate
        bw.Write((short)2);     // Block align
        bw.Write((short)16);    // 16-bit
        bw.Write(Encoding.ASCII.GetBytes("data"));
        bw.Write(pcm.Length);
        bw.Write(pcm);
        bw.Flush();
        return ms.ToArray();
    }
}
