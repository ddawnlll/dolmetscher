using System;
using System.Runtime.InteropServices;
using System.Windows.Interop;
using Dolmetscher.Services;

namespace Dolmetscher.UI;

public sealed class TrayController : IDisposable
{
    private const int HotkeyToggleVisibility = 1001;
    private const int HotkeyToggleUnlock = 1002;
    private const int HotkeyToggleStartPause = 1003;

    private const uint CmdStart = 1;
    private const uint CmdPause = 2;
    private const uint CmdStop = 3;
    private const uint CmdToggleVisibility = 4;
    private const uint CmdToggleUnlock = 5;
    private const uint CmdSettings = 6;
    private const uint CmdExit = 7;

    private readonly HwndSource _hwndSource;
    private IntPtr _currentIcon;
    private bool _iconAdded;
    private bool _disposed;

    private PipelineState _state = PipelineState.Idle;
    private bool _overlayVisible = true;
    private bool _overlayUnlocked;

    public event Action? StartRequested;
    public event Action? PauseRequested;
    public event Action? StopRequested;
    public event Action? ToggleVisibilityRequested;
    public event Action? ToggleUnlockRequested;
    public event Action? ToggleStartPauseRequested;
    public event Action? SettingsRequested;
    public event Action? ExitRequested;

    public bool AltTHotkeyRegistered { get; private set; }

    public TrayController()
    {
        var p = new HwndSourceParameters("DolmetscherTrayHost")
        {
            Width = 0,
            Height = 0,
            WindowStyle = 0
        };
        _hwndSource = new HwndSource(p);
        _hwndSource.AddHook(WndProc);

        AltTHotkeyRegistered = NativeMethods.RegisterHotKey(
            _hwndSource.Handle,
            HotkeyToggleVisibility,
            NativeMethods.MOD_ALT | NativeMethods.MOD_NOREPEAT,
            NativeMethods.VK_T);

        NativeMethods.RegisterHotKey(
            _hwndSource.Handle,
            HotkeyToggleUnlock,
            NativeMethods.MOD_ALT | NativeMethods.MOD_SHIFT | NativeMethods.MOD_NOREPEAT,
            NativeMethods.VK_T);

        NativeMethods.RegisterHotKey(
            _hwndSource.Handle,
            HotkeyToggleStartPause,
            NativeMethods.MOD_ALT | NativeMethods.MOD_NOREPEAT,
            NativeMethods.VK_S);

        UpdateTrayIcon(PipelineState.Idle, "Dolmetscher — Idle");
    }

    public void UpdateMenuState(PipelineState state, bool overlayVisible, bool overlayUnlocked, string tooltip)
    {
        _state = state;
        _overlayVisible = overlayVisible;
        _overlayUnlocked = overlayUnlocked;
        UpdateTrayIcon(state, tooltip);
    }

    private void UpdateTrayIcon(PipelineState state, string tooltip)
    {
        if (_disposed) return;

        var (r, g, b) = state switch
        {
            PipelineState.Transmitting => ((byte)34, (byte)197, (byte)94),    // Emerald green (LIVE TX)
            PipelineState.MonitoringDiscord => ((byte)56, (byte)189, (byte)248), // Sky blue (Discord standby, no TX)
            PipelineState.Connecting or PipelineState.Reconnecting or PipelineState.WaitingForDiscord => ((byte)245, (byte)158, (byte)11), // Amber
            PipelineState.Paused => ((byte)96, (byte)165, (byte)250),         // Soft blue
            PipelineState.Error or PipelineState.LimitReached => ((byte)239, (byte)68, (byte)68), // Red
            _ => ((byte)148, (byte)163, (byte)184)                            // Slate gray (Idle)
        };

        IntPtr newIcon = NativeMethods.CreateStatusDotIcon(r, g, b);
        string tip = tooltip.Length > 120 ? tooltip[..120] : tooltip;

        var nid = new NativeMethods.NOTIFYICONDATA
        {
            cbSize = (uint)Marshal.SizeOf<NativeMethods.NOTIFYICONDATA>(),
            hWnd = _hwndSource.Handle,
            uID = 1,
            uFlags = NativeMethods.NIF_MESSAGE | NativeMethods.NIF_ICON | NativeMethods.NIF_TIP,
            uCallbackMessage = NativeMethods.WM_TRAYICON,
            hIcon = newIcon,
            szTip = tip
        };

        NativeMethods.Shell_NotifyIcon(_iconAdded ? NativeMethods.NIM_MODIFY : NativeMethods.NIM_ADD, ref nid);
        _iconAdded = true;

        if (_currentIcon != IntPtr.Zero)
            NativeMethods.DestroyIcon(_currentIcon);
        _currentIcon = newIcon;
    }

    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (msg == NativeMethods.WM_HOTKEY)
        {
            int id = wParam.ToInt32();
            if (id == HotkeyToggleVisibility)
            {
                ToggleVisibilityRequested?.Invoke();
                handled = true;
            }
            else if (id == HotkeyToggleUnlock)
            {
                ToggleUnlockRequested?.Invoke();
                handled = true;
            }
            else if (id == HotkeyToggleStartPause)
            {
                ToggleStartPauseRequested?.Invoke();
                handled = true;
            }
        }
        else if (msg == NativeMethods.WM_TRAYICON)
        {
            int mouseMsg = lParam.ToInt32() & 0xFFFF;
            if (mouseMsg == NativeMethods.WM_RBUTTONUP || mouseMsg == NativeMethods.WM_LBUTTONUP || mouseMsg == NativeMethods.WM_CONTEXTMENU)
            {
                ShowContextMenu();
                handled = true;
            }
        }
        return IntPtr.Zero;
    }

    private void ShowContextMenu()
    {
        IntPtr hMenu = NativeMethods.CreatePopupMenu();
        if (hMenu == IntPtr.Zero) return;

        try
        {
            bool isActive = _state is PipelineState.MonitoringDiscord or PipelineState.Transmitting or PipelineState.Connecting or PipelineState.Reconnecting or PipelineState.WaitingForDiscord;
            bool isPaused = _state == PipelineState.Paused;

            NativeMethods.AppendMenu(hMenu, NativeMethods.MF_STRING | (isActive ? NativeMethods.MF_GRAYED : 0), new UIntPtr(CmdStart), isPaused ? "Resume  (Alt+S)" : "Start  (Alt+S)");
            NativeMethods.AppendMenu(hMenu, NativeMethods.MF_STRING | (!isActive ? NativeMethods.MF_GRAYED : 0), new UIntPtr(CmdPause), "Pause  (Alt+S)");
            NativeMethods.AppendMenu(hMenu, NativeMethods.MF_STRING | (_state == PipelineState.Idle ? NativeMethods.MF_GRAYED : 0), new UIntPtr(CmdStop), "Stop");
            NativeMethods.AppendMenu(hMenu, NativeMethods.MF_SEPARATOR, UIntPtr.Zero, null);
            NativeMethods.AppendMenu(hMenu, NativeMethods.MF_STRING | (_overlayVisible ? NativeMethods.MF_CHECKED : 0), new UIntPtr(CmdToggleVisibility), "Show Overlay  (Alt+T)");
            NativeMethods.AppendMenu(hMenu, NativeMethods.MF_STRING | (_overlayUnlocked ? NativeMethods.MF_CHECKED : 0), new UIntPtr(CmdToggleUnlock), "Unlock Move / Resize  (Alt+Shift+T)");
            NativeMethods.AppendMenu(hMenu, NativeMethods.MF_SEPARATOR, UIntPtr.Zero, null);
            NativeMethods.AppendMenu(hMenu, NativeMethods.MF_STRING, new UIntPtr(CmdSettings), "Settings...");
            NativeMethods.AppendMenu(hMenu, NativeMethods.MF_STRING, new UIntPtr(CmdExit), "Exit");

            NativeMethods.GetCursorPos(out var pt);
            NativeMethods.SetForegroundWindow(_hwndSource.Handle);
            uint cmd = NativeMethods.TrackPopupMenuEx(
                hMenu,
                NativeMethods.TPM_RIGHTBUTTON | NativeMethods.TPM_RETURNCMD | NativeMethods.TPM_NONOTIFY,
                pt.X,
                pt.Y,
                _hwndSource.Handle,
                IntPtr.Zero);
            NativeMethods.PostMessage(_hwndSource.Handle, 0, IntPtr.Zero, IntPtr.Zero);

            switch (cmd)
            {
                case CmdStart: StartRequested?.Invoke(); break;
                case CmdPause: PauseRequested?.Invoke(); break;
                case CmdStop: StopRequested?.Invoke(); break;
                case CmdToggleVisibility: ToggleVisibilityRequested?.Invoke(); break;
                case CmdToggleUnlock: ToggleUnlockRequested?.Invoke(); break;
                case CmdSettings: SettingsRequested?.Invoke(); break;
                case CmdExit: ExitRequested?.Invoke(); break;
            }
        }
        finally
        {
            NativeMethods.DestroyMenu(hMenu);
        }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;

        NativeMethods.UnregisterHotKey(_hwndSource.Handle, HotkeyToggleVisibility);
        NativeMethods.UnregisterHotKey(_hwndSource.Handle, HotkeyToggleUnlock);
        NativeMethods.UnregisterHotKey(_hwndSource.Handle, HotkeyToggleStartPause);

        if (_iconAdded)
        {
            var nid = new NativeMethods.NOTIFYICONDATA
            {
                cbSize = (uint)Marshal.SizeOf<NativeMethods.NOTIFYICONDATA>(),
                hWnd = _hwndSource.Handle,
                uID = 1
            };
            NativeMethods.Shell_NotifyIcon(NativeMethods.NIM_DELETE, ref nid);
        }

        if (_currentIcon != IntPtr.Zero)
        {
            NativeMethods.DestroyIcon(_currentIcon);
            _currentIcon = IntPtr.Zero;
        }

        _hwndSource.RemoveHook(WndProc);
        _hwndSource.Dispose();
    }
}
