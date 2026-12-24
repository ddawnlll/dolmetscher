using System;
using System.Windows;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Threading;
using Dolmetscher.Models;
using Dolmetscher.Services;

namespace Dolmetscher.UI;

public partial class OverlayWindow : Window
{
    private const int ResizeBorderPx = 10;

    private readonly AppSettings _settings;
    private HwndSource? _hwndSource;
    private readonly DispatcherTimer _altPollTimer;
    private bool _isUnlocked;
    private bool _altHeld;
    private bool _isInteractive;

    public bool IsUnlocked => _isUnlocked;
    public event Action? BoundsChanged;

    public OverlayWindow(AppSettings settings)
    {
        _settings = settings;
        InitializeComponent();

        ApplySettings(settings);
        RestorePosition(settings);

        SourceInitialized += OnSourceInitialized;
        _altPollTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(60) };
        _altPollTimer.Tick += OnAltPollTick;
        _altPollTimer.Start();
        Closed += (_, _) => _altPollTimer.Stop();
    }

    private void RestorePosition(AppSettings s)
    {
        Width = s.WindowWidth;
        Height = s.WindowHeight;

        var workArea = SystemParameters.WorkArea;
        if (!double.IsNaN(s.WindowLeft) && !double.IsNaN(s.WindowTop))
        {
            Left = Math.Clamp(s.WindowLeft, workArea.Left, Math.Max(workArea.Left, workArea.Right - 120));
            Top = Math.Clamp(s.WindowTop, workArea.Top, Math.Max(workArea.Top, workArea.Bottom - 60));
        }
        else
        {
            Left = workArea.Left + (workArea.Width - Width) / 2.0;
            Top = workArea.Bottom - Height - 36.0;
        }
    }

    public void ApplySettings(AppSettings s)
    {
        GermanText.FontSize = Math.Max(11.0, s.FontSize - 2.0);
        TurkishText.FontSize = s.FontSize;
        RootCard.Opacity = s.OverlayOpacity;
        SpendText.Text = $"$0.00 / ${s.SessionSpendLimitUsd:0.00}";
    }

    private void OnSourceInitialized(object? sender, EventArgs e)
    {
        var hwnd = new WindowInteropHelper(this).Handle;
        _hwndSource = HwndSource.FromHwnd(hwnd);
        _hwndSource?.AddHook(WndProc);
        RefreshInteractiveState(force: true);
    }

    public void SetUnlocked(bool unlocked)
    {
        _isUnlocked = unlocked;
        RefreshInteractiveState(force: true);
    }

    private void OnAltPollTick(object? sender, EventArgs e)
    {
        if (!IsVisible) return;
        bool altNow = (NativeMethods.GetAsyncKeyState(NativeMethods.VK_MENU) & 0x8000) != 0;
        if (altNow != _altHeld)
        {
            _altHeld = altNow;
            RefreshInteractiveState(force: false);
        }
    }

    private void RefreshInteractiveState(bool force)
    {
        bool interactive = _isUnlocked || _altHeld;
        if (!force && interactive == _isInteractive) return;
        _isInteractive = interactive;

        var hwnd = new WindowInteropHelper(this).Handle;
        if (hwnd != IntPtr.Zero)
        {
            long style = NativeMethods.GetWindowLongPtr(hwnd, NativeMethods.GWL_EXSTYLE);
            style |= NativeMethods.WS_EX_TOOLWINDOW | NativeMethods.WS_EX_NOACTIVATE;
            if (interactive)
                style &= ~NativeMethods.WS_EX_TRANSPARENT;
            else
                style |= NativeMethods.WS_EX_TRANSPARENT;

            NativeMethods.SetWindowLongPtr(hwnd, NativeMethods.GWL_EXSTYLE, style);
        }

        UnlockHint.Visibility = interactive ? Visibility.Visible : Visibility.Collapsed;
        UnlockHint.Text = _isUnlocked
            ? "UNLOCKED · Drag to move/resize · Alt+Shift+T to lock"
            : "ALT HELD · Drag to move · Edges to resize";
        RootCard.BorderBrush = interactive
            ? new SolidColorBrush(Color.FromArgb(210, 96, 165, 250))
            : new SolidColorBrush(Color.FromArgb(38, 255, 255, 255));
        RootCard.BorderThickness = interactive ? new Thickness(1.5) : new Thickness(1);
    }

    private void PersistBounds()
    {
        if (!IsLoaded) return;
        _settings.WindowLeft = Left;
        _settings.WindowTop = Top;
        _settings.WindowWidth = Width;
        _settings.WindowHeight = Height;
        BoundsChanged?.Invoke();
    }

    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (msg == NativeMethods.WM_MOUSEACTIVATE)
        {
            handled = true;
            return new IntPtr(NativeMethods.MA_NOACTIVATE);
        }

        if (msg == NativeMethods.WM_EXITSIZEMOVE)
        {
            PersistBounds();
            return IntPtr.Zero;
        }

        if (msg == NativeMethods.WM_NCHITTEST && _isInteractive)
        {
            int screenX = unchecked((short)(lParam.ToInt64() & 0xFFFF));
            int screenY = unchecked((short)((lParam.ToInt64() >> 16) & 0xFFFF));
            var pt = PointFromScreen(new Point(screenX, screenY));

            bool left = pt.X <= ResizeBorderPx;
            bool right = pt.X >= ActualWidth - ResizeBorderPx;
            bool top = pt.Y <= ResizeBorderPx;
            bool bottom = pt.Y >= ActualHeight - ResizeBorderPx;

            int hit = NativeMethods.HTCAPTION;
            if (top && left) hit = NativeMethods.HTTOPLEFT;
            else if (top && right) hit = NativeMethods.HTTOPRIGHT;
            else if (bottom && left) hit = NativeMethods.HTBOTTOMLEFT;
            else if (bottom && right) hit = NativeMethods.HTBOTTOMRIGHT;
            else if (left) hit = NativeMethods.HTLEFT;
            else if (right) hit = NativeMethods.HTRIGHT;
            else if (top) hit = NativeMethods.HTTOP;
            else if (bottom) hit = NativeMethods.HTBOTTOM;

            handled = true;
            return new IntPtr(hit);
        }

        return IntPtr.Zero;
    }

    public void UpdatePipelineState(PipelineState state, string detail, double spendUsd, double limitUsd)
    {
        SpendText.Text = $"${spendUsd:0.00} / ${limitUsd:0.00}";

        var (color, badge, showMeter) = state switch
        {
            PipelineState.Transmitting => (Color.FromRgb(34, 197, 94), detail.ToUpperInvariant(), true),
            PipelineState.MonitoringDiscord => (Color.FromRgb(56, 189, 248), detail.ToUpperInvariant(), true),
            PipelineState.Connecting => (Color.FromRgb(245, 158, 11), detail.ToUpperInvariant(), false),
            PipelineState.Reconnecting => (Color.FromRgb(245, 158, 11), detail.ToUpperInvariant(), false),
            PipelineState.WaitingForDiscord => (Color.FromRgb(245, 158, 11), detail.ToUpperInvariant(), false),
            PipelineState.Paused => (Color.FromRgb(96, 165, 250), "PAUSED · NO AUDIO TRANSMITTED", false),
            PipelineState.LimitReached => (Color.FromRgb(239, 68, 68), detail.ToUpperInvariant(), false),
            PipelineState.Error => (Color.FromRgb(239, 68, 68), detail.ToUpperInvariant(), false),
            _ => (Color.FromRgb(148, 163, 184), "IDLE · NO AUDIO TRANSMITTED", false),
        };

        StatusDot.Fill = new SolidColorBrush(color);
        StatusText.Text = badge;
        LevelTrack.Visibility = showMeter ? Visibility.Visible : Visibility.Collapsed;
    }

    public void UpdateAudioLevel(double rms)
    {
        // Scale RMS visually into 0..46 px bar
        double scaled = Math.Clamp(rms * 14.0, 0.0, 1.0);
        LevelFill.Width = Math.Round(scaled * 46.0, 1);
    }

    public void UpdateSubtitle(SubtitleUpdate update)
    {
        if (string.IsNullOrEmpty(update.GermanText) && string.IsNullOrEmpty(update.TurkishText))
        {
            GermanText.Text = "Listening to Discord... · Hold Alt to move/resize · Alt+T hide · Alt+S pause";
            GermanText.Foreground = new SolidColorBrush(Color.FromRgb(148, 163, 184));
            TurkishText.Text = string.Empty;
            return;
        }

        GermanText.Text = update.GermanText;
        GermanText.Foreground = update.IsPartial
            ? new SolidColorBrush(Color.FromRgb(203, 213, 225))
            : new SolidColorBrush(Color.FromRgb(248, 250, 252));
        TurkishText.Text = update.TurkishText;
    }
}
