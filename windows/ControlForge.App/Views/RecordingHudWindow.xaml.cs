using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using ControlForge.App.Bridge;
using ControlForge.App.Services;

namespace ControlForge.App.Views;

/// <summary>
/// 悬浮停录红胶囊窗（支持选区下方/上方/工作区右上角自动停靠、闪烁红点、秒表、停录快捷键徽章与急救复位）
/// 及选区鼠标穿透红框窗；两窗口均在 SourceInitialized 阶段启用 WDA_EXCLUDEFROMCAPTURE 防入镜。
/// </summary>
public partial class RecordingHudWindow : Window
{
    private RecordingRegionBorderWindow? _regionBorderWindow;
    private bool _isClosing;

    public RecordingHudWindow()
    {
        InitializeComponent();
    }

    public event Action? StopRequested;
    public event Action? EmergencyResetRequested;

    public void ShowHud(bool isRegionMode, PixelRect? regionBoundsPhys, string stopShortcutText)
    {
        if (_isClosing)
        {
            return;
        }

        ModeLabel.Text = isRegionMode ? "选区录屏" : "全屏录屏";
        ElapsedTimerText.Text = "00:00";
        StopShortcutText.Text = string.IsNullOrWhiteSpace(stopShortcutText)
            ? (isRegionMode ? "Alt + Shift + 6" : "Alt + Shift + 5")
            : stopShortcutText;
        StopButton.Content = "停止";
        StopButton.IsEnabled = true;

        if (!IsVisible)
        {
            Show();
        }

        UpdateLayout();
        PositionCapsule(isRegionMode, regionBoundsPhys);
        StartPulseAnimation();

        if (isRegionMode && regionBoundsPhys is PixelRect region && !region.IsEmpty)
        {
            ShowOrUpdateRegionBorder(region);
        }
        else
        {
            CloseRegionBorder();
        }
    }

    public void UpdateElapsed(ulong elapsedSecs, bool isStopping)
    {
        ElapsedTimerText.Text = RecordingHudLayout.FormatElapsedTime(elapsedSecs);
        if (isStopping)
        {
            StopButton.Content = "收尾中";
            StopButton.IsEnabled = false;
        }
        else
        {
            StopButton.Content = "停止";
            StopButton.IsEnabled = true;
        }
    }

    public void HideHud()
    {
        StopPulseAnimation();
        CloseRegionBorder();
        if (IsVisible)
        {
            Hide();
        }
    }

    private void OnWindowSourceInitialized(object? sender, EventArgs e)
    {
        IntPtr hwnd = new WindowInteropHelper(this).Handle;
        if (hwnd == IntPtr.Zero)
        {
            return;
        }

        _ = Win32Interop.SetWindowDisplayAffinity(hwnd, Win32Interop.WDA_EXCLUDEFROMCAPTURE);
        long exStyle = Win32Interop.GetWindowExStyle(hwnd);
        _ = Win32Interop.SetWindowExStyle(
            hwnd,
            exStyle | Win32Interop.WS_EX_TOOLWINDOW | Win32Interop.WS_EX_NOACTIVATE);
    }

    private void OnWindowClosed(object? sender, EventArgs e)
    {
        _isClosing = true;
        StopPulseAnimation();
        CloseRegionBorder();
    }

    private void OnStopButtonClick(object sender, RoutedEventArgs e)
    {
        StopRequested?.Invoke();
    }

    private void OnEmergencyButtonClick(object sender, RoutedEventArgs e)
    {
        EmergencyResetRequested?.Invoke();
    }

    private void PositionCapsule(bool isRegionMode, PixelRect? regionBoundsPhys)
    {
        IntPtr hwnd = new WindowInteropHelper(this).Handle;
        DpiScale dpi = VisualTreeHelper.GetDpi(this);
        double scaleX = dpi.DpiScaleX > 0 ? dpi.DpiScaleX : 1.0;
        double scaleY = dpi.DpiScaleY > 0 ? dpi.DpiScaleY : 1.0;

        double wpfW = ActualWidth > 0 ? ActualWidth : 340;
        double wpfH = ActualHeight > 0 ? ActualHeight : 44;
        int capPhysW = Math.Max(120, (int)Math.Ceiling(wpfW * scaleX));
        int capPhysH = Math.Max(32, (int)Math.Ceiling(wpfH * scaleY));

        PixelRect workAreaPhys = GetTargetMonitorWorkArea(isRegionMode, regionBoundsPhys);
        PixelRect targetPos = RecordingHudLayout.ComputeCapsulePosition(
            isRegionMode,
            regionBoundsPhys,
            workAreaPhys,
            capPhysW,
            capPhysH);

        if (hwnd != IntPtr.Zero)
        {
            _ = Win32Interop.SetWindowPos(
                hwnd,
                Win32Interop.HWND_TOPMOST,
                targetPos.Left,
                targetPos.Top,
                0,
                0,
                Win32Interop.SWP_NOSIZE | Win32Interop.SWP_NOACTIVATE | Win32Interop.SWP_SHOWWINDOW);
        }
        else
        {
            Left = targetPos.Left / scaleX;
            Top = targetPos.Top / scaleY;
        }
    }

    private static PixelRect GetTargetMonitorWorkArea(bool isRegionMode, PixelRect? regionBoundsPhys)
    {
        IntPtr hMonitor = IntPtr.Zero;

        if (isRegionMode && regionBoundsPhys is PixelRect r && !r.IsEmpty)
        {
            var winRect = new Win32Interop.RECT
            {
                Left = r.Left,
                Top = r.Top,
                Right = r.Right,
                Bottom = r.Bottom
            };
            hMonitor = Win32Interop.MonitorFromRect(ref winRect, Win32Interop.MONITOR_DEFAULTTONEAREST);
        }
        else if (Win32Interop.GetCursorPos(out Win32Interop.POINT pt))
        {
            hMonitor = Win32Interop.MonitorFromPoint(pt, Win32Interop.MONITOR_DEFAULTTONEAREST);
        }

        if (hMonitor == IntPtr.Zero)
        {
            var origin = new Win32Interop.POINT { X = 0, Y = 0 };
            hMonitor = Win32Interop.MonitorFromPoint(origin, Win32Interop.MONITOR_DEFAULTTOPRIMARY);
        }

        if (hMonitor != IntPtr.Zero)
        {
            var info = new Win32Interop.MONITORINFO
            {
                cbSize = (uint)Marshal.SizeOf<Win32Interop.MONITORINFO>()
            };
            if (Win32Interop.GetMonitorInfoW(hMonitor, ref info))
            {
                PixelRect work = PixelRect.FromEdges(
                    info.rcWork.Left,
                    info.rcWork.Top,
                    info.rcWork.Right,
                    info.rcWork.Bottom);
                if (!work.IsEmpty)
                {
                    return work;
                }
            }
        }

        Rect wpfWork = SystemParameters.WorkArea;
        return new PixelRect(
            (int)Math.Round(wpfWork.Left),
            (int)Math.Round(wpfWork.Top),
            Math.Max(1, (int)Math.Round(wpfWork.Width)),
            Math.Max(1, (int)Math.Round(wpfWork.Height)));
    }

    private void StartPulseAnimation()
    {
        var pulse = new DoubleAnimation(1.0, 0.25, TimeSpan.FromMilliseconds(550))
        {
            AutoReverse = true,
            RepeatBehavior = RepeatBehavior.Forever
        };
        RecordingPulseDot.BeginAnimation(OpacityProperty, pulse);
    }

    private void StopPulseAnimation()
    {
        RecordingPulseDot.BeginAnimation(OpacityProperty, null);
        RecordingPulseDot.Opacity = 1.0;
    }

    private void ShowOrUpdateRegionBorder(PixelRect regionPhys)
    {
        CloseRegionBorder();
        _regionBorderWindow = new RecordingRegionBorderWindow(regionPhys);
        _regionBorderWindow.Show();
    }

    private void CloseRegionBorder()
    {
        if (_regionBorderWindow is not null)
        {
            _regionBorderWindow.Close();
            _regionBorderWindow = null;
        }
    }

    /// <summary>
    /// 选区录屏时的独立鼠标穿透红框提示窗：
    /// 设置 WS_EX_TRANSPARENT | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE 与 WDA_EXCLUDEFROMCAPTURE。
    /// </summary>
    private sealed class RecordingRegionBorderWindow : Window
    {
        private readonly PixelRect _regionPhys;
        private HwndSource? _hwndSource;

        public RecordingRegionBorderWindow(PixelRect regionPhys)
        {
            _regionPhys = regionPhys;

            Title = "录屏选区边界";
            WindowStyle = WindowStyle.None;
            AllowsTransparency = true;
            Background = Brushes.Transparent;
            ResizeMode = ResizeMode.NoResize;
            ShowInTaskbar = false;
            ShowActivated = false;
            Topmost = true;
            WindowStartupLocation = WindowStartupLocation.Manual;
            IsHitTestVisible = false;

            Content = new Border
            {
                BorderBrush = new SolidColorBrush(Color.FromRgb(0xEF, 0x44, 0x44)),
                BorderThickness = new Thickness(3),
                Background = Brushes.Transparent,
                SnapsToDevicePixels = true,
                IsHitTestVisible = false
            };

            SourceInitialized += OnBorderSourceInitialized;
            Loaded += OnBorderLoaded;
            Closed += OnBorderClosed;
        }

        private void OnBorderSourceInitialized(object? sender, EventArgs e)
        {
            IntPtr hwnd = new WindowInteropHelper(this).Handle;
            if (hwnd == IntPtr.Zero)
            {
                return;
            }

            _hwndSource = HwndSource.FromHwnd(hwnd);
            _hwndSource?.AddHook(WndProc);

            _ = Win32Interop.SetWindowDisplayAffinity(hwnd, Win32Interop.WDA_EXCLUDEFROMCAPTURE);
            long exStyle = Win32Interop.GetWindowExStyle(hwnd);
            _ = Win32Interop.SetWindowExStyle(
                hwnd,
                exStyle
                | Win32Interop.WS_EX_TRANSPARENT
                | Win32Interop.WS_EX_TOOLWINDOW
                | Win32Interop.WS_EX_NOACTIVATE);

            ApplyPhysicalBorderBounds(hwnd);
        }

        private void OnBorderLoaded(object sender, RoutedEventArgs e)
        {
            IntPtr hwnd = new WindowInteropHelper(this).Handle;
            if (hwnd != IntPtr.Zero)
            {
                ApplyPhysicalBorderBounds(hwnd);
            }
        }

        private void OnBorderClosed(object? sender, EventArgs e)
        {
            if (_hwndSource is not null)
            {
                _hwndSource.RemoveHook(WndProc);
                _hwndSource = null;
            }
        }

        private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
        {
            if (msg == Win32Interop.WM_DPICHANGED)
            {
                handled = true;
                return IntPtr.Zero;
            }

            return IntPtr.Zero;
        }

        private void ApplyPhysicalBorderBounds(IntPtr hwnd)
        {
            DpiScale dpi = VisualTreeHelper.GetDpi(this);
            double scale = dpi.DpiScaleX > 0 ? dpi.DpiScaleX : 1.0;
            int borderPhysPx = Math.Max(3, (int)Math.Ceiling(3.0 * scale));
            PixelRect outer = RecordingHudLayout.ComputeRegionBorderBounds(_regionPhys, borderPhysPx);

            _ = Win32Interop.SetWindowPos(
                hwnd,
                Win32Interop.HWND_TOPMOST,
                outer.Left,
                outer.Top,
                outer.Width,
                outer.Height,
                Win32Interop.SWP_NOACTIVATE | Win32Interop.SWP_SHOWWINDOW);
        }
    }
}
