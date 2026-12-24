using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using Dolmetscher.Models;

namespace Dolmetscher.Services;

public interface ITranslationProvider
{
    string DisplayName { get; }
    Task<string> TranslateAsync(string text, string sourceLang, string targetLang, CancellationToken ct);
    Task<string> TranslateGermanToTurkishAsync(string germanText, CancellationToken ct) => TranslateAsync(germanText, "de", "tr", ct);
}

public static class TranslationProviderFactory
{
    private static readonly ConcurrentDictionary<string, string> SessionCache = new(StringComparer.OrdinalIgnoreCase);

    private static readonly HttpClient SharedHttp = new(new SocketsHttpHandler
    {
        PooledConnectionLifetime = TimeSpan.FromMinutes(5),
        PooledConnectionIdleTimeout = TimeSpan.FromMinutes(2),
        AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate,
        ConnectCallback = async (ctx, ct) =>
        {
            // Prefer IPv4 with TCP_NODELAY to avoid ~1s IPv6 fallback stalls on local ISPs
            var ips = await Dns.GetHostAddressesAsync(ctx.DnsEndPoint.Host, AddressFamily.InterNetwork, ct).ConfigureAwait(false);
            var sock = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp) { NoDelay = true };
            try
            {
                await sock.ConnectAsync(ips[0], ctx.DnsEndPoint.Port, ct).ConfigureAwait(false);
                return new NetworkStream(sock, ownsSocket: true);
            }
            catch
            {
                sock.Dispose();
                throw;
            }
        }
    })
    {
        Timeout = TimeSpan.FromSeconds(6),
        DefaultRequestVersion = HttpVersion.Version20,
        DefaultVersionPolicy = HttpVersionPolicy.RequestVersionOrLower
    };

    static TranslationProviderFactory()
    {
        SharedHttp.DefaultRequestHeaders.UserAgent.ParseAdd("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36");
    }

    public static void ClearSessionCache() => SessionCache.Clear();

    public static bool TryGetCached(TranslationProviderKind kind, string sourceLang, string targetLang, string text, out string translated)
    {
        return SessionCache.TryGetValue($"{(int)kind}:{sourceLang}:{targetLang}:{text.Trim()}", out translated!);
    }

    public static void PutCached(TranslationProviderKind kind, string sourceLang, string targetLang, string text, string translated)
    {
        if (SessionCache.Count > 160) SessionCache.Clear();
        SessionCache[$"{(int)kind}:{sourceLang}:{targetLang}:{text.Trim()}"] = translated;
    }

    public static ITranslationProvider Create(AppSettings settings)
    {
        return settings.TranslationProvider switch
        {
            TranslationProviderKind.GoogleFast => new GoogleFastTranslationProvider(SharedHttp, new MyMemoryTranslationProvider(SharedHttp, settings.MyMemoryEmail)),
            TranslationProviderKind.GoogleCloud => new GoogleCloudTranslationProvider(SharedHttp),
            TranslationProviderKind.DeepL => new DeepLTranslationProvider(SharedHttp),
            TranslationProviderKind.OpenAI => new OpenAiTranslationProvider(SharedHttp, settings.OpenAiModel),
            _ => new MyMemoryTranslationProvider(SharedHttp, settings.MyMemoryEmail)
        };
    }

    public static async Task WarmUpAsync(TranslationProviderKind kind, CancellationToken ct)
    {
        string host = kind switch
        {
            TranslationProviderKind.GoogleFast => "https://translate.googleapis.com/",
            TranslationProviderKind.GoogleCloud => "https://translation.googleapis.com/",
            TranslationProviderKind.DeepL => "https://api-free.deepl.com/",
            TranslationProviderKind.OpenAI => "https://api.openai.com/",
            _ => "https://api.mymemory.translated.net/"
        };
        try
        {
            using var req = new HttpRequestMessage(HttpMethod.Head, host);
            using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            cts.CancelAfter(TimeSpan.FromSeconds(3));
            using var _ = await SharedHttp.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, cts.Token).ConfigureAwait(false);
        }
        catch
        {
            // Best-effort TCP/TLS warmup only
        }
    }
}

public sealed class GoogleFastTranslationProvider : ITranslationProvider
{
    private readonly HttpClient _http;
    private readonly MyMemoryTranslationProvider _fallback;
    private static long _cooldownUntilMs;

    public string DisplayName => "Google Fast";

    public GoogleFastTranslationProvider(HttpClient http, MyMemoryTranslationProvider fallback)
    {
        _http = http;
        _fallback = fallback;
    }

    public async Task<string> TranslateAsync(string text, string sourceLang, string targetLang, CancellationToken ct)
    {
        if (Environment.TickCount64 < Interlocked.Read(ref _cooldownUntilMs))
        {
            return await _fallback.TranslateAsync(text, sourceLang, targetLang, ct).ConfigureAwait(false);
        }

        try
        {
            string url = $"https://translate.googleapis.com/translate_a/t?client=dict-chrome-ex&sl={sourceLang}&tl={targetLang}&q={Uri.EscapeDataString(text)}";
            using var fastCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            fastCts.CancelAfter(TimeSpan.FromMilliseconds(1800));

            using var resp = await _http.GetAsync(url, fastCts.Token).ConfigureAwait(false);
            if (resp.StatusCode == HttpStatusCode.TooManyRequests)
            {
                Interlocked.Exchange(ref _cooldownUntilMs, Environment.TickCount64 + 60_000);
                return await _fallback.TranslateAsync(text, sourceLang, targetLang, ct).ConfigureAwait(false);
            }

            resp.EnsureSuccessStatusCode();
            var raw = await resp.Content.ReadAsStringAsync(fastCts.Token).ConfigureAwait(false);
            using var doc = JsonDocument.Parse(raw);
            if (doc.RootElement.ValueKind == JsonValueKind.Array && doc.RootElement.GetArrayLength() > 0)
            {
                var first = doc.RootElement[0];
                if (first.ValueKind == JsonValueKind.String)
                    return WebUtility.HtmlDecode(first.GetString() ?? string.Empty).Trim();
                if (first.ValueKind == JsonValueKind.Array && first.GetArrayLength() > 0)
                    return WebUtility.HtmlDecode(first[0].GetString() ?? string.Empty).Trim();
            }
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            throw;
        }
        catch
        {
            // Fall back smoothly to MyMemory on timeout or transient error
        }

        return await _fallback.TranslateAsync(text, sourceLang, targetLang, ct).ConfigureAwait(false);
    }
}

public sealed class MyMemoryTranslationProvider : ITranslationProvider
{
    private readonly HttpClient _http;
    private readonly string _email;

    public string DisplayName => "MyMemory";

    public MyMemoryTranslationProvider(HttpClient http, string email)
    {
        _http = http;
        _email = email.Trim();
    }

    public async Task<string> TranslateAsync(string text, string sourceLang, string targetLang, CancellationToken ct)
    {
        string url = $"https://api.mymemory.translated.net/get?q={Uri.EscapeDataString(text)}&langpair={sourceLang}|{targetLang}";
        if (!string.IsNullOrEmpty(_email))
            url += $"&de={Uri.EscapeDataString(_email)}";

        using var resp = await _http.GetAsync(url, ct).ConfigureAwait(false);
        resp.EnsureSuccessStatusCode();
        var raw = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
        using var doc = JsonDocument.Parse(raw);
        if (doc.RootElement.TryGetProperty("responseData", out var data)
            && data.TryGetProperty("translatedText", out var tr))
        {
            return WebUtility.HtmlDecode(tr.GetString() ?? string.Empty).Trim();
        }
        throw new InvalidOperationException("Unexpected MyMemory translation response.");
    }
}

public sealed class GoogleCloudTranslationProvider : ITranslationProvider
{
    private readonly HttpClient _http;
    public string DisplayName => "Google Cloud Translation";

    public GoogleCloudTranslationProvider(HttpClient http) => _http = http;

    public async Task<string> TranslateAsync(string text, string sourceLang, string targetLang, CancellationToken ct)
    {
        var key = CredentialStore.Read(CredentialStore.GoogleTranslateTarget);
        if (string.IsNullOrWhiteSpace(key))
            throw new InvalidOperationException("Google Cloud Translation API key is not set in Windows Credential Manager.");

        var url = $"https://translation.googleapis.com/language/translate/v2?key={Uri.EscapeDataString(key)}";
        var payload = JsonSerializer.Serialize(new
        {
            q = text,
            source = sourceLang,
            target = targetLang,
            format = "text"
        });

        using var content = new StringContent(payload, Encoding.UTF8, "application/json");
        using var resp = await _http.PostAsync(url, content, ct).ConfigureAwait(false);
        var raw = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
        if (!resp.IsSuccessStatusCode)
            throw new InvalidOperationException($"Google Cloud Translation HTTP {(int)resp.StatusCode}: {raw}");

        using var doc = JsonDocument.Parse(raw);
        var translated = doc.RootElement
            .GetProperty("data")
            .GetProperty("translations")[0]
            .GetProperty("translatedText")
            .GetString();
        return WebUtility.HtmlDecode(translated ?? string.Empty).Trim();
    }
}

public sealed class DeepLTranslationProvider : ITranslationProvider
{
    private readonly HttpClient _http;
    public string DisplayName => "DeepL";

    public DeepLTranslationProvider(HttpClient http) => _http = http;

    public async Task<string> TranslateAsync(string text, string sourceLang, string targetLang, CancellationToken ct)
    {
        var key = CredentialStore.Read(CredentialStore.DeepLTarget);
        if (string.IsNullOrWhiteSpace(key))
            throw new InvalidOperationException("DeepL API key is not set in Windows Credential Manager.");

        string endpoint = key.EndsWith(":fx", StringComparison.OrdinalIgnoreCase)
            ? "https://api-free.deepl.com/v2/translate"
            : "https://api.deepl.com/v2/translate";

        var payload = JsonSerializer.Serialize(new
        {
            text = new[] { text },
            source_lang = sourceLang.ToUpperInvariant(),
            target_lang = targetLang.ToUpperInvariant()
        });

        using var req = new HttpRequestMessage(HttpMethod.Post, endpoint);
        req.Headers.Authorization = new AuthenticationHeaderValue("DeepL-Auth-Key", key);
        req.Content = new StringContent(payload, Encoding.UTF8, "application/json");

        using var resp = await _http.SendAsync(req, ct).ConfigureAwait(false);
        var raw = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
        if (!resp.IsSuccessStatusCode)
            throw new InvalidOperationException($"DeepL HTTP {(int)resp.StatusCode}: {raw}");

        using var doc = JsonDocument.Parse(raw);
        return doc.RootElement.GetProperty("translations")[0].GetProperty("text").GetString()?.Trim() ?? string.Empty;
    }
}

public sealed class OpenAiTranslationProvider : ITranslationProvider
{
    private static string BuildSystemPrompt(string sourceLang, string targetLang)
    {
        string src = sourceLang == "tr" ? "Turkish" : "German";
        string dst = targetLang == "de" ? "German" : "Turkish";
        return $"You are a real-time {src}-to-{dst} voice chat interpreter for Discord. " +
               $"Translate the spoken {src} sentence into natural, idiomatic everyday {dst}. " +
               $"Preserve slang, idioms, humor, tone, and conversational meaning instead of literal word-for-word translation. " +
               $"Output ONLY the {dst} translation with no quotes or explanations.";
    }

    private readonly HttpClient _http;
    private readonly string _model;
    public string DisplayName => $"OpenAI ({_model})";

    public OpenAiTranslationProvider(HttpClient http, string model)
    {
        _http = http;
        _model = string.IsNullOrWhiteSpace(model) ? "gpt-4o-mini" : model.Trim();
    }

    public async Task<string> TranslateAsync(string text, string sourceLang, string targetLang, CancellationToken ct)
    {
        var key = CredentialStore.Read(CredentialStore.OpenAiTarget);
        if (string.IsNullOrWhiteSpace(key))
            throw new InvalidOperationException("OpenAI API key is not set in Windows Credential Manager.");

        var payload = JsonSerializer.Serialize(new
        {
            model = _model,
            temperature = 0.2,
            max_tokens = 256,
            messages = new object[]
            {
                new { role = "system", content = BuildSystemPrompt(sourceLang, targetLang) },
                new { role = "user", content = text }
            }
        });

        using var req = new HttpRequestMessage(HttpMethod.Post, "https://api.openai.com/v1/chat/completions");
        req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", key);
        req.Content = new StringContent(payload, Encoding.UTF8, "application/json");

        using var resp = await _http.SendAsync(req, ct).ConfigureAwait(false);
        var raw = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
        if (!resp.IsSuccessStatusCode)
            throw new InvalidOperationException($"OpenAI HTTP {(int)resp.StatusCode}: {raw}");

        using var doc = JsonDocument.Parse(raw);
        return doc.RootElement
            .GetProperty("choices")[0]
            .GetProperty("message")
            .GetProperty("content")
            .GetString()?.Trim() ?? string.Empty;
    }
}
