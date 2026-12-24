using System;
using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using Dolmetscher.Models;
using Dolmetscher.Services;

namespace Dolmetscher.UI;

public partial class SettingsWindow : Window
{
    private readonly AppSettings _settings;
    private readonly PipelineCoordinator _pipeline;
    private readonly Action<AppSettings> _onSaved;

    public SettingsWindow(AppSettings settings, PipelineCoordinator pipeline, Action<AppSettings> onSaved)
    {
        _settings = settings;
        _pipeline = pipeline;
        _onSaved = onSaved;
        InitializeComponent();

        LoadCurrentValues();
    }

    private void LoadCurrentValues()
    {
        var discord = DiscordProcessFinder.FindDiscordRoot();
        var discordStr = discord.HasValue
            ? $"{discord.Value.ProcessName} (PID {discord.Value.RootPid}, {discord.Value.ChildCount} children)"
            : "Discord not running";
        var snap = _pipeline.Budget.Snapshot();
        RuntimeInfoText.Text = $"STT: {_settings.SttProvider} · {discordStr} · Session: ${snap.SpendUsd:0.000} / ${snap.LimitUsd:0.00}";

        SetBadge(DeepgramBadge, CredentialStore.Has(CredentialStore.DeepgramTarget));
        SetBadge(GroqBadge, CredentialStore.Has(CredentialStore.GroqTarget));
        SetBadge(ElevenLabsBadge, CredentialStore.Has(CredentialStore.ElevenLabsTarget));
        SetBadge(GoogleBadge, CredentialStore.Has(CredentialStore.GoogleTranslateTarget));
        SetBadge(DeepLBadge, CredentialStore.Has(CredentialStore.DeepLTarget));
        SetBadge(OpenAiBadge, CredentialStore.Has(CredentialStore.OpenAiTarget));

        SttProviderCombo.SelectedIndex = _settings.SttProvider switch
        {
            SttProviderKind.GroqCloud => 1,
            SttProviderKind.ElevenLabs => 2,
            _ => 0
        };
        CommitStrategyCombo.SelectedIndex = _settings.CommitStrategy == "vad" ? 1 : 0;
        ProviderCombo.SelectedIndex = _settings.TranslationProvider switch
        {
            TranslationProviderKind.MyMemory => 1,
            TranslationProviderKind.GoogleCloud => 2,
            TranslationProviderKind.DeepL => 3,
            TranslationProviderKind.OpenAI => 4,
            _ => 0
        };

        OpenAiModelBox.Text = _settings.OpenAiModel;
        MyMemoryEmailBox.Text = _settings.MyMemoryEmail;

        FontSizeSlider.Value = _settings.FontSize;
        FontSizeVal.Text = $"{_settings.FontSize:0} pt";
        FontSizeSlider.ValueChanged += (_, e) => FontSizeVal.Text = $"{e.NewValue:0} pt";

        OpacitySlider.Value = _settings.OverlayOpacity;
        OpacityVal.Text = $"{_settings.OverlayOpacity * 100:0}%";
        OpacitySlider.ValueChanged += (_, e) => OpacityVal.Text = $"{e.NewValue * 100:0}%";

        SpendLimitBox.Text = _settings.SessionSpendLimitUsd.ToString("0.00", CultureInfo.InvariantCulture);
        HourlyRateBox.Text = _settings.ElevenLabsHourlyRateUsd.ToString("0.00", CultureInfo.InvariantCulture);
    }

    private static void SetBadge(TextBlock badge, bool stored)
    {
        badge.Text = stored ? "Stored" : "Not set";
        badge.Foreground = stored
            ? new SolidColorBrush(Color.FromRgb(74, 222, 128))
            : new SolidColorBrush(Color.FromRgb(148, 163, 184));
    }

    private void OnResetBudgetClick(object sender, RoutedEventArgs e)
    {
        _pipeline.Budget.Reset();
        LoadCurrentValues();
    }

    private void OnCancelClick(object sender, RoutedEventArgs e) => Close();

    private void OnSaveClick(object sender, RoutedEventArgs e)
    {
        try
        {
            if (!string.IsNullOrWhiteSpace(DeepgramBox.Password))
                CredentialStore.Write(CredentialStore.DeepgramTarget, DeepgramBox.Password);
            if (!string.IsNullOrWhiteSpace(GroqBox.Password))
                CredentialStore.Write(CredentialStore.GroqTarget, GroqBox.Password);
            if (!string.IsNullOrWhiteSpace(ElevenLabsBox.Password))
                CredentialStore.Write(CredentialStore.ElevenLabsTarget, ElevenLabsBox.Password);
            if (!string.IsNullOrWhiteSpace(GoogleBox.Password))
                CredentialStore.Write(CredentialStore.GoogleTranslateTarget, GoogleBox.Password);
            if (!string.IsNullOrWhiteSpace(DeepLBox.Password))
                CredentialStore.Write(CredentialStore.DeepLTarget, DeepLBox.Password);
            if (!string.IsNullOrWhiteSpace(OpenAiBox.Password))
                CredentialStore.Write(CredentialStore.OpenAiTarget, OpenAiBox.Password);

            _settings.SttProvider = SttProviderCombo.SelectedIndex switch
            {
                1 => SttProviderKind.GroqCloud,
                2 => SttProviderKind.ElevenLabs,
                _ => SttProviderKind.Deepgram
            };
            _settings.CommitStrategy = CommitStrategyCombo.SelectedIndex == 1 ? "vad" : "turn_prediction";
            _settings.TranslationProvider = ProviderCombo.SelectedIndex switch
            {
                1 => TranslationProviderKind.MyMemory,
                2 => TranslationProviderKind.GoogleCloud,
                3 => TranslationProviderKind.DeepL,
                4 => TranslationProviderKind.OpenAI,
                _ => TranslationProviderKind.GoogleFast
            };
            _settings.OpenAiModel = OpenAiModelBox.Text.Trim();
            _settings.MyMemoryEmail = MyMemoryEmailBox.Text.Trim();
            _settings.FontSize = FontSizeSlider.Value;
            _settings.OverlayOpacity = OpacitySlider.Value;

            if (double.TryParse(SpendLimitBox.Text.Replace(',', '.'), NumberStyles.Float, CultureInfo.InvariantCulture, out var limit))
                _settings.SessionSpendLimitUsd = limit;
            if (double.TryParse(HourlyRateBox.Text.Replace(',', '.'), NumberStyles.Float, CultureInfo.InvariantCulture, out var rate))
                _settings.ElevenLabsHourlyRateUsd = rate;

            _settings.Save();
            _onSaved(_settings);
            Close();
        }
        catch (Exception ex)
        {
            MessageBox.Show(this, ex.Message, "Dolmetscher Settings", MessageBoxButton.OK, MessageBoxImage.Error);
        }
    }
}
