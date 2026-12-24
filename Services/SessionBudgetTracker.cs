using System;
using Dolmetscher.Models;

namespace Dolmetscher.Services;

public sealed class SessionBudgetTracker
{
    private readonly object _lock = new();
    private double _streamedAudioSeconds;
    private long _translatedChars;
    private double _estimatedSpendUsd;
    private bool _limitReached;

    public double LimitUsd { get; private set; }
    public double HourlySttRateUsd { get; private set; }

    public event Action<double, double>? LimitExceeded;

    public SessionBudgetTracker(AppSettings settings)
    {
        UpdateConfig(settings);
    }

    public void UpdateConfig(AppSettings settings)
    {
        lock (_lock)
        {
            LimitUsd = settings.SessionSpendLimitUsd;
            HourlySttRateUsd = settings.ElevenLabsHourlyRateUsd;
        }
    }

    public void Reset()
    {
        lock (_lock)
        {
            _streamedAudioSeconds = 0;
            _translatedChars = 0;
            _estimatedSpendUsd = 0;
            _limitReached = false;
        }
    }

    public bool RecordAudioSeconds(double seconds)
    {
        bool triggered = false;
        double spend;
        double limit;
        lock (_lock)
        {
            _streamedAudioSeconds += seconds;
            _estimatedSpendUsd += (seconds / 3600.0) * HourlySttRateUsd;
            spend = _estimatedSpendUsd;
            limit = LimitUsd;
            if (!_limitReached && spend >= limit)
            {
                _limitReached = true;
                triggered = true;
            }
        }

        if (triggered)
            LimitExceeded?.Invoke(spend, limit);

        return !triggered && !IsLimitReached;
    }

    public void RecordTranslation(int charCount, TranslationProviderKind provider)
    {
        bool triggered = false;
        double spend;
        double limit;
        lock (_lock)
        {
            _translatedChars += charCount;
            double ratePerChar = provider switch
            {
                TranslationProviderKind.GoogleCloud => 20.0 / 1_000_000.0,
                TranslationProviderKind.DeepL => 25.0 / 1_000_000.0,
                TranslationProviderKind.OpenAI => 2.0 / 1_000_000.0,
                _ => 0.0
            };
            _estimatedSpendUsd += charCount * ratePerChar;
            spend = _estimatedSpendUsd;
            limit = LimitUsd;
            if (!_limitReached && spend >= limit)
            {
                _limitReached = true;
                triggered = true;
            }
        }

        if (triggered)
            LimitExceeded?.Invoke(spend, limit);
    }

    public bool IsLimitReached
    {
        get { lock (_lock) return _limitReached; }
    }

    public (double AudioSeconds, long TranslatedChars, double SpendUsd, double LimitUsd) Snapshot()
    {
        lock (_lock)
            return (_streamedAudioSeconds, _translatedChars, _estimatedSpendUsd, LimitUsd);
    }
}
