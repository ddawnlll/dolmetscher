using System;
using System.IO;
using System.Text.Json;

namespace Dolmetscher.Models;

public enum SttProviderKind
{
    ElevenLabs,
    Deepgram,
    GroqCloud
}

public enum TranslationProviderKind
{
    GoogleFast,
    MyMemory,
    GoogleCloud,
    DeepL,
    OpenAI
}

public sealed class AppSettings
{
    public double FontSize { get; set; } = 22.0;
    public double OverlayOpacity { get; set; } = 0.88;
    public double WindowLeft { get; set; } = double.NaN;
    public double WindowTop { get; set; } = double.NaN;
    public double WindowWidth { get; set; } = 820.0;
    public double WindowHeight { get; set; } = 156.0;

    public SttProviderKind SttProvider { get; set; } = SttProviderKind.Deepgram;
    public string DeepgramModel { get; set; } = "nova-3";
    public string CommitStrategy { get; set; } = "turn_prediction";
    public double VadSilenceThresholdSecs { get; set; } = 0.35;
    public bool IncludeMicrophone { get; set; } = true;
    public bool AutoBidirectional { get; set; } = true;
    public string MicrophoneDeviceId { get; set; } = string.Empty;

    public TranslationProviderKind TranslationProvider { get; set; } = TranslationProviderKind.GoogleFast;
    public string OpenAiModel { get; set; } = "gpt-4o-mini";
    public string MyMemoryEmail { get; set; } = string.Empty;

    public double SessionSpendLimitUsd { get; set; } = 1.00;
    public double ElevenLabsHourlyRateUsd { get; set; } = 0.40;

    private static string SettingsPath =>
        Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Dolmetscher",
            "settings.json");

    private static readonly JsonSerializerOptions JsonOpts = new()
    {
        WriteIndented = true
    };

    public static AppSettings Load()
    {
        try
        {
            var path = SettingsPath;
            if (!File.Exists(path))
                return new AppSettings();

            var json = File.ReadAllText(path);
            var loaded = JsonSerializer.Deserialize<AppSettings>(json, JsonOpts) ?? new AppSettings();
            loaded.Clamp();
            return loaded;
        }
        catch
        {
            return new AppSettings();
        }
    }

    public void Save()
    {
        Clamp();
        var path = SettingsPath;
        var dir = Path.GetDirectoryName(path)!;
        Directory.CreateDirectory(dir);
        var json = JsonSerializer.Serialize(this, JsonOpts);
        File.WriteAllText(path, json);
    }

    public void Clamp()
    {
        FontSize = Math.Clamp(FontSize, 12.0, 48.0);
        OverlayOpacity = Math.Clamp(OverlayOpacity, 0.25, 1.0);
        WindowWidth = Math.Clamp(WindowWidth, 340.0, 2400.0);
        WindowHeight = Math.Clamp(WindowHeight, 96.0, 720.0);
        SessionSpendLimitUsd = Math.Clamp(SessionSpendLimitUsd, 0.05, 500.0);
        ElevenLabsHourlyRateUsd = Math.Clamp(ElevenLabsHourlyRateUsd, 0.01, 50.0);
        VadSilenceThresholdSecs = Math.Clamp(VadSilenceThresholdSecs, 0.3, 3.0);
        if (CommitStrategy != "turn_prediction" && CommitStrategy != "vad")
            CommitStrategy = "turn_prediction";
        if (string.IsNullOrWhiteSpace(OpenAiModel))
            OpenAiModel = "gpt-4o-mini";
        if (string.IsNullOrWhiteSpace(DeepgramModel))
            DeepgramModel = "nova-3";
    }
}
