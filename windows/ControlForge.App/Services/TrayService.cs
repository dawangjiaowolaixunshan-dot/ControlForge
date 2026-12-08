using System.Runtime.InteropServices;
using System.Windows.Interop;
using ControlForge.App.Bridge;

namespace ControlForge.App.Services;

/// <summary>
/// 纯 Win32 Shell_NotifyIconW 托盘常驻服务，通过内存 ARGB 位图动态生成 HICON（零外部 .ico 依赖）。
/// </summary>
public sealed class TrayService : IDisposable
{
    private const uint TrayIconId = 1;
    private const uint WmTrayCallback = Win32Interop.WM_USER + 100;

    private const uint MenuIdOpenPanel = 1001;
    private const uint MenuIdScreenshotRegion = 1002;
    private const uint MenuIdRecordFullscreen = 1003;
    private const uint MenuIdRecordRegion = 1004;
    private const uint MenuIdEmergencyReset = 1005;
    private const uint MenuIdBatchOrganizer = 1006;
    private const uint MenuIdExit = 1099;

    private readonly HwndSource _messageWindow;
    private readonly IntPtr _idleIcon;
    private readonly IntPtr _recordingIcon;
    private bool _added;
    private bool _isRecording;
    private bool _disposed;

    public TrayService()
    {
        var parameters = new HwndSourceParameters("ControlForgeTrayMessageWindow")
        {
            Width = 0,
            Height = 0,
            PositionX = 0,
            PositionY = 0,
            WindowStyle = 0
        };

        _messageWindow = new HwndSource(parameters);
        _messageWindow.AddHook(WndProc);

        _idleIcon = BuildIdleTrayIcon();
        _recordingIcon = BuildRecordingTrayIcon();

        AddTrayIcon("控台（ControlForge）· 点击打开面板");
    }

    public event Action? TogglePanelRequested;
    public event Action? OpenPanelRequested;
    public event Action? ScreenshotRegionRequested;
    public event Action? RecordFullscreenRequested;
    public event Action? RecordRegionRequested;
    public event Action? EmergencyResetRequested;
    public event Action? BatchOrganizerRequested;
    public event Action? ExitRequested;

    public void SetRecordingState(bool isRecording, ulong elapsedSecs = 0)
    {
        if (_disposed || !_added)
        {
            return;
        }

        _isRecording = isRecording;
        string tip = isRecording
            ? $"控台（ControlForge）· 正在录屏 {elapsedSecs} 秒"
            : "控台（ControlForge）· 点击打开面板";

        var data = CreateBaseNotifyData(tip);
        data.uFlags = Win32Interop.NIF_ICON | Win32Interop.NIF_TIP;
        data.hIcon = isRecording ? _recordingIcon : _idleIcon;
        Win32Interop.Shell_NotifyIconW(Win32Interop.NIM_MODIFY, ref data);
    }

    public void ShowBalloonTip(string title, string message)
    {
        if (_disposed || !_added)
        {
            return;
        }

        var data = CreateBaseNotifyData("控台（ControlForge）");
        data.uFlags = Win32Interop.NIF_INFO;
        data.szInfoTitle = Truncate(title, 63);
        data.szInfo = Truncate(message, 255);
        data.dwInfoFlags = Win32Interop.NIIF_INFO;
        Win32Interop.Shell_NotifyIconW(Win32Interop.NIM_MODIFY, ref data);
    }

    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }

        _disposed = true;
        if (_added)
        {
            var data = CreateBaseNotifyData(string.Empty);
            Win32Interop.Shell_NotifyIconW(Win32Interop.NIM_DELETE, ref data);
            _added = false;
        }

        if (_idleIcon != IntPtr.Zero)
        {
            Win32Interop.DestroyIcon(_idleIcon);
        }

        if (_recordingIcon != IntPtr.Zero)
        {
            Win32Interop.DestroyIcon(_recordingIcon);
        }

        _messageWindow.RemoveHook(WndProc);
        _messageWindow.Dispose();
    }

    private void AddTrayIcon(string tip)
    {
        var data = CreateBaseNotifyData(tip);
        data.uFlags = Win32Interop.NIF_MESSAGE | Win32Interop.NIF_ICON | Win32Interop.NIF_TIP;
        data.uCallbackMessage = WmTrayCallback;
        data.hIcon = _idleIcon;
        _added = Win32Interop.Shell_NotifyIconW(Win32Interop.NIM_ADD, ref data);
    }

    private Win32Interop.NOTIFYICONDATAW CreateBaseNotifyData(string tip)
    {
        return new Win32Interop.NOTIFYICONDATAW
        {
            cbSize = (uint)Marshal.SizeOf<Win32Interop.NOTIFYICONDATAW>(),
            hWnd = _messageWindow.Handle,
            uID = TrayIconId,
            uCallbackMessage = WmTrayCallback,
            hIcon = _isRecording ? _recordingIcon : _idleIcon,
            szTip = Truncate(tip, 127),
            szInfo = string.Empty,
            szInfoTitle = string.Empty
        };
    }

    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (msg == WmTrayCallback)
        {
            uint mouseMsg = unchecked((uint)(lParam.ToInt64() & 0xFFFF));
            switch (mouseMsg)
            {
                case Win32Interop.WM_LBUTTONUP:
                case Win32Interop.WM_LBUTTONDBLCLK:
                case Win32Interop.NIN_SELECT:
                case Win32Interop.NIN_KEYSELECT:
                    handled = true;
                    TogglePanelRequested?.Invoke();
                    break;

                case Win32Interop.WM_RBUTTONUP:
                case Win32Interop.WM_CONTEXTMENU:
                    handled = true;
                    ShowContextMenu();
                    break;
            }
        }

        return IntPtr.Zero;
    }

    private void ShowContextMenu()
    {
        IntPtr hMenu = Win32Interop.CreatePopupMenu();
        if (hMenu == IntPtr.Zero)
        {
            return;
        }

        try
        {
            Win32Interop.AppendMenuW(hMenu, Win32Interop.MF_STRING, new UIntPtr(MenuIdOpenPanel), "打开控台面板");
            Win32Interop.AppendMenuW(hMenu, Win32Interop.MF_SEPARATOR, UIntPtr.Zero, null);
            Win32Interop.AppendMenuW(hMenu, Win32Interop.MF_STRING, new UIntPtr(MenuIdScreenshotRegion), "选区截屏 (Alt+Shift+4)");
            Win32Interop.AppendMenuW(hMenu, Win32Interop.MF_STRING, new UIntPtr(MenuIdRecordFullscreen), "全屏录屏 (Alt+Shift+5)");
            Win32Interop.AppendMenuW(hMenu, Win32Interop.MF_STRING, new UIntPtr(MenuIdRecordRegion), "选区录屏 (Alt+Shift+6)");
            Win32Interop.AppendMenuW(hMenu, Win32Interop.MF_STRING, new UIntPtr(MenuIdEmergencyReset), "急救复位 (Alt+Shift+X)");
            Win32Interop.AppendMenuW(hMenu, Win32Interop.MF_SEPARATOR, UIntPtr.Zero, null);
            Win32Interop.AppendMenuW(hMenu, Win32Interop.MF_STRING, new UIntPtr(MenuIdBatchOrganizer), "批量整理旧文件...");
            Win32Interop.AppendMenuW(hMenu, Win32Interop.MF_SEPARATOR, UIntPtr.Zero, null);
            Win32Interop.AppendMenuW(hMenu, Win32Interop.MF_STRING, new UIntPtr(MenuIdExit), "退出控台");

            Win32Interop.GetCursorPos(out Win32Interop.POINT pt);
            Win32Interop.SetForegroundWindow(_messageWindow.Handle);

            uint cmd = Win32Interop.TrackPopupMenuEx(
                hMenu,
                Win32Interop.TPM_RETURNCMD | Win32Interop.TPM_RIGHTBUTTON | Win32Interop.TPM_NONOTIFY,
                pt.X,
                pt.Y,
                _messageWindow.Handle,
                IntPtr.Zero);

            Win32Interop.PostMessageW(_messageWindow.Handle, Win32Interop.WM_NULL, IntPtr.Zero, IntPtr.Zero);

            switch (cmd)
            {
                case MenuIdOpenPanel:
                    OpenPanelRequested?.Invoke();
                    break;
                case MenuIdScreenshotRegion:
                    ScreenshotRegionRequested?.Invoke();
                    break;
                case MenuIdRecordFullscreen:
                    RecordFullscreenRequested?.Invoke();
                    break;
                case MenuIdRecordRegion:
                    RecordRegionRequested?.Invoke();
                    break;
                case MenuIdEmergencyReset:
                    EmergencyResetRequested?.Invoke();
                    break;
                case MenuIdBatchOrganizer:
                    BatchOrganizerRequested?.Invoke();
                    break;
                case MenuIdExit:
                    ExitRequested?.Invoke();
                    break;
            }
        }
        finally
        {
            Win32Interop.DestroyMenu(hMenu);
        }
    }

    private static string Truncate(string text, int maxLen)
    {
        if (string.IsNullOrEmpty(text))
        {
            return string.Empty;
        }
        return text.Length <= maxLen ? text : text[..maxLen];
    }

    private static IntPtr BuildIdleTrayIcon()
    {
        const int size = 32;
        var pixels = new int[size * size];

        // 绘制圆角深蓝灰底座 + 白色矩形取景框与青蓝核心点（32 位 BGRA）
        for (int y = 0; y < size; y++)
        {
            for (int x = 0; x < size; x++)
            {
                bool insideCard = IsInsideRoundedRect(x, y, 2, 2, 29, 29, 6.0);
                if (!insideCard)
                {
                    pixels[y * size + x] = 0x00000000;
                    continue;
                }

                // 边框高光
                bool isBorder = !IsInsideRoundedRect(x, y, 3, 3, 28, 28, 5.0);
                if (isBorder)
                {
                    pixels[y * size + x] = unchecked((int)0xFF4A6FA5);
                    continue;
                }

                // 白色取景框轮廓 (7..24)
                bool inOuterFrame = x >= 7 && x <= 24 && y >= 8 && y <= 23;
                bool inInnerHole = x >= 10 && x <= 21 && y >= 11 && y <= 20;
                bool isCornerGap = (x >= 13 && x <= 18 && (y <= 9 || y >= 22)) ||
                                   (y >= 13 && y <= 18 && (x <= 8 || x >= 23));

                if (inOuterFrame && !inInnerHole && !isCornerGap)
                {
                    pixels[y * size + x] = unchecked((int)0xFFF8FAFC);
                }
                else if (IsInsideCircle(x + 0.5, y + 0.5, 16.0, 16.0, 3.2))
                {
                    pixels[y * size + x] = unchecked((int)0xFF38BDF8);
                }
                else
                {
                    pixels[y * size + x] = unchecked((int)0xFF1A2234);
                }
            }
        }

        return Win32Interop.CreateIconFromBgraPixels(size, size, pixels);
    }

    private static IntPtr BuildRecordingTrayIcon()
    {
        const int size = 32;
        var pixels = new int[size * size];

        for (int y = 0; y < size; y++)
        {
            for (int x = 0; x < size; x++)
            {
                bool insideCard = IsInsideRoundedRect(x, y, 2, 2, 29, 29, 6.0);
                if (!insideCard)
                {
                    pixels[y * size + x] = 0x00000000;
                    continue;
                }

                double cx = x + 0.5;
                double cy = y + 0.5;
                if (IsInsideCircle(cx, cy, 16.0, 16.0, 6.2))
                {
                    pixels[y * size + x] = unchecked((int)0xFFEF4444);
                }
                else if (IsInsideCircle(cx, cy, 16.0, 16.0, 9.5) && !IsInsideCircle(cx, cy, 16.0, 16.0, 8.0))
                {
                    pixels[y * size + x] = unchecked((int)0xFFFCA5A5);
                }
                else
                {
                    pixels[y * size + x] = unchecked((int)0xFF23161B);
                }
            }
        }

        return Win32Interop.CreateIconFromBgraPixels(size, size, pixels);
    }

    private static bool IsInsideCircle(double x, double y, double cx, double cy, double r)
    {
        double dx = x - cx;
        double dy = y - cy;
        return dx * dx + dy * dy <= r * r;
    }

    private static bool IsInsideRoundedRect(int x, int y, int left, int top, int right, int bottom, double radius)
    {
        if (x < left || x > right || y < top || y > bottom)
        {
            return false;
        }

        double cx = x < left + radius ? left + radius : (x > right - radius ? right - radius : x);
        double cy = y < top + radius ? top + radius : (y > bottom - radius ? bottom - radius : y);
        double dx = x - cx;
        double dy = y - cy;
        return dx * dx + dy * dy <= radius * radius;
    }
}
