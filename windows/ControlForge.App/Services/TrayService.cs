using System.Runtime.InteropServices;
using System.Windows.Interop;
using ControlForge.App.Bridge;

namespace ControlForge.App.Services;

public sealed class TrayService : IDisposable
{
    private const uint TrayIconId = 1, WmTrayCallback = Win32Interop.WM_USER + 100;
    private readonly HwndSource _msgWin;
    private readonly IntPtr _idleIcon, _recIcon;
    private bool _added, _isRec, _disposed;

    public TrayService()
    {
        _msgWin = new HwndSource(new HwndSourceParameters("ControlForgeTrayMessageWindow") { Width = 0, Height = 0, WindowStyle = 0 });
        _msgWin.AddHook(WndProc);
        _idleIcon = BuildIcon(recording: false);
        _recIcon = BuildIcon(recording: true);
        var data = BaseData("控台（ControlForge）· 点击打开面板");
        data.uFlags = Win32Interop.NIF_MESSAGE | Win32Interop.NIF_ICON | Win32Interop.NIF_TIP;
        _added = Win32Interop.Shell_NotifyIconW(Win32Interop.NIM_ADD, ref data);
    }

    public event Action? TogglePanelRequested, OpenPanelRequested, ScreenshotRegionRequested, RecordFullscreenRequested, RecordRegionRequested, EmergencyResetRequested, BatchOrganizerRequested, ExitRequested;

    public void SetRecordingState(bool isRecording, ulong elapsedSecs = 0)
    {
        if (_disposed || !_added) return;
        _isRec = isRecording;
        var d = BaseData(isRecording ? $"控台（ControlForge）· 正在录屏 {elapsedSecs} 秒" : "控台（ControlForge）· 点击打开面板");
        d.uFlags = Win32Interop.NIF_ICON | Win32Interop.NIF_TIP;
        Win32Interop.Shell_NotifyIconW(Win32Interop.NIM_MODIFY, ref d);
    }

    public void ShowBalloonTip(string title, string message)
    {
        if (_disposed || !_added) return;
        var d = BaseData("控台（ControlForge）");
        d.uFlags = Win32Interop.NIF_INFO; d.szInfoTitle = Trunc(title, 63); d.szInfo = Trunc(message, 255); d.dwInfoFlags = Win32Interop.NIIF_INFO;
        Win32Interop.Shell_NotifyIconW(Win32Interop.NIM_MODIFY, ref d);
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        if (_added) { var d = BaseData(string.Empty); Win32Interop.Shell_NotifyIconW(Win32Interop.NIM_DELETE, ref d); _added = false; }
        if (_idleIcon != IntPtr.Zero) Win32Interop.DestroyIcon(_idleIcon);
        if (_recIcon != IntPtr.Zero) Win32Interop.DestroyIcon(_recIcon);
        _msgWin.RemoveHook(WndProc); _msgWin.Dispose();
    }

    private Win32Interop.NOTIFYICONDATAW BaseData(string tip) => new()
    {
        cbSize = (uint)Marshal.SizeOf<Win32Interop.NOTIFYICONDATAW>(), hWnd = _msgWin.Handle, uID = TrayIconId,
        uCallbackMessage = WmTrayCallback, hIcon = _isRec ? _recIcon : _idleIcon,
        szTip = Trunc(tip, 127), szInfo = string.Empty, szInfoTitle = string.Empty
    };

    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (msg != WmTrayCallback) return IntPtr.Zero;
        uint m = unchecked((uint)(lParam.ToInt64() & 0xFFFF));
        if (m is Win32Interop.WM_LBUTTONUP or Win32Interop.WM_LBUTTONDBLCLK or Win32Interop.NIN_SELECT or Win32Interop.NIN_KEYSELECT) { handled = true; TogglePanelRequested?.Invoke(); }
        else if (m is Win32Interop.WM_RBUTTONUP or Win32Interop.WM_CONTEXTMENU) { handled = true; ShowMenu(); }
        return IntPtr.Zero;
    }

    private void ShowMenu()
    {
        IntPtr h = Win32Interop.CreatePopupMenu();
        if (h == IntPtr.Zero) return;
        try
        {
            (uint id, string? txt, Action? act)[] items =
            [
                (1001, "打开控台面板", OpenPanelRequested), (0, null, null),
                (1002, "选区截屏 (Alt+Shift+4)", ScreenshotRegionRequested),
                (1003, "全屏录屏 (Alt+Shift+5)", RecordFullscreenRequested),
                (1004, "选区录屏 (Alt+Shift+6)", RecordRegionRequested),
                (1005, "急救复位 (Alt+Shift+X)", EmergencyResetRequested), (0, null, null),
                (1006, "批量整理旧文件...", BatchOrganizerRequested), (0, null, null),
                (1099, "退出控台", ExitRequested),
            ];
            foreach (var (id, txt, _) in items)
                Win32Interop.AppendMenuW(h, txt is null ? Win32Interop.MF_SEPARATOR : Win32Interop.MF_STRING, new UIntPtr(id), txt);
            Win32Interop.GetCursorPos(out var pt); Win32Interop.SetForegroundWindow(_msgWin.Handle);
            uint cmd = Win32Interop.TrackPopupMenuEx(h, Win32Interop.TPM_RETURNCMD | Win32Interop.TPM_RIGHTBUTTON | Win32Interop.TPM_NONOTIFY, pt.X, pt.Y, _msgWin.Handle, IntPtr.Zero);
            Win32Interop.PostMessageW(_msgWin.Handle, Win32Interop.WM_NULL, IntPtr.Zero, IntPtr.Zero);
            items.FirstOrDefault(x => x.id == cmd).act?.Invoke();
        }
        finally { Win32Interop.DestroyMenu(h); }
    }

    private static string Trunc(string s, int n) => string.IsNullOrEmpty(s) ? string.Empty : (s.Length <= n ? s : s[..n]);

    private static IntPtr BuildIcon(bool recording)
    {
        const int sz = 32;
        var px = new int[sz * sz];
        static bool Circle(double x, double y, double r) => (x - 16) * (x - 16) + (y - 16) * (y - 16) <= r * r;
        static bool RRect(int x, int y, int l, int t, int r, int b, double rad)
        {
            if (x < l || x > r || y < t || y > b) return false;
            double cx = x < l + rad ? l + rad : (x > r - rad ? r - rad : x), cy = y < t + rad ? t + rad : (y > b - rad ? b - rad : y);
            return (x - cx) * (x - cx) + (y - cy) * (y - cy) <= rad * rad;
        }
        for (int y = 0; y < sz; y++)
            for (int x = 0; x < sz; x++)
            {
                if (!RRect(x, y, 2, 2, 29, 29, 6)) continue;
                if (recording)
                    px[y * sz + x] = unchecked((int)(Circle(x + 0.5, y + 0.5, 6.2) ? 0xFFEF4444 : (Circle(x + 0.5, y + 0.5, 9.5) && !Circle(x + 0.5, y + 0.5, 8.0) ? 0xFFFCA5A5 : 0xFF23161B)));
                else if (!RRect(x, y, 3, 3, 28, 28, 5)) px[y * sz + x] = unchecked((int)0xFF4A6FA5);
                else
                {
                    bool frame = x is >= 7 and <= 24 && y is >= 8 and <= 23 && !(x is >= 10 and <= 21 && y is >= 11 and <= 20)
                        && !((x is >= 13 and <= 18 && (y <= 9 || y >= 22)) || (y is >= 13 and <= 18 && (x <= 8 || x >= 23)));
                    px[y * sz + x] = unchecked((int)(frame ? 0xFFF8FAFC : Circle(x + 0.5, y + 0.5, 3.2) ? 0xFF38BDF8 : 0xFF1A2234));
                }
            }
        return Win32Interop.CreateIconFromBgraPixels(sz, sz, px);
    }
}
