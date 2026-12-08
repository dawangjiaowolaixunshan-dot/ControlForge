using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using ControlForge.App.Bridge;
using ControlForge.App.Services;

namespace ControlForge.App.Views;

/// <summary>悬浮停录红胶囊窗与选区鼠标穿透红框窗（均启用 WDA_EXCLUDEFROMCAPTURE 防入镜）。</summary>
public partial class RecordingHudWindow : Window
{
    private RecordingRegionBorderWindow? _regionBorderWindow;
    private bool _isClosing;

    public RecordingHudWindow() => InitializeComponent();

    public event Action? StopRequested;
    public event Action? EmergencyResetRequested;

    public void ShowHud(bool isRegionMode, PixelRect? regionBoundsPhys, string stopShortcutText)
    {
        if (_isClosing) return;
        ModeLabel.Text = isRegionMode ? "选区录屏" : "全屏录屏";
        ElapsedTimerText.Text = "00:00";
        StopShortcutText.Text = string.IsNullOrWhiteSpace(stopShortcutText) ? (isRegionMode ? "Alt + Shift + 6" : "Alt + Shift + 5") : stopShortcutText;
        StopButton.Content = "停止"; StopButton.IsEnabled = true;
        if (!IsVisible) Show();
        UpdateLayout();
        PositionCapsule(isRegionMode, regionBoundsPhys);
        RecordingPulseDot.BeginAnimation(OpacityProperty, new DoubleAnimation(1.0, 0.25, TimeSpan.FromMilliseconds(550)) { AutoReverse = true, RepeatBehavior = RepeatBehavior.Forever });
        CloseRegionBorder();
        if (isRegionMode && regionBoundsPhys is PixelRect region && !region.IsEmpty) { _regionBorderWindow = new RecordingRegionBorderWindow(region); _regionBorderWindow.Show(); }
    }

    public void UpdateElapsed(ulong elapsedSecs, bool isStopping)
    {
        ElapsedTimerText.Text = RecordingHudLayout.FormatElapsedTime(elapsedSecs);
        StopButton.Content = isStopping ? "收尾中" : "停止";
        StopButton.IsEnabled = !isStopping;
    }

    public void HideHud()
    {
        StopPulseAnimation(); CloseRegionBorder();
        if (IsVisible) Hide();
    }

    private void OnWindowSourceInitialized(object? sender, EventArgs e)
    {
        IntPtr hwnd = new WindowInteropHelper(this).Handle;
        if (hwnd == IntPtr.Zero) return;
        _ = Win32Interop.SetWindowDisplayAffinity(hwnd, Win32Interop.WDA_EXCLUDEFROMCAPTURE);
        _ = Win32Interop.SetWindowExStyle(hwnd, Win32Interop.GetWindowExStyle(hwnd) | Win32Interop.WS_EX_TOOLWINDOW | Win32Interop.WS_EX_NOACTIVATE);
    }

    private void OnWindowClosed(object? sender, EventArgs e) { _isClosing = true; StopPulseAnimation(); CloseRegionBorder(); }
    private void OnStopButtonClick(object sender, RoutedEventArgs e) => StopRequested?.Invoke();
    private void OnEmergencyButtonClick(object sender, RoutedEventArgs e) => EmergencyResetRequested?.Invoke();

    private void PositionCapsule(bool isRegionMode, PixelRect? regionBoundsPhys)
    {
        IntPtr hwnd = new WindowInteropHelper(this).Handle;
        DpiScale dpi = VisualTreeHelper.GetDpi(this);
        double sx = dpi.DpiScaleX > 0 ? dpi.DpiScaleX : 1.0, sy = dpi.DpiScaleY > 0 ? dpi.DpiScaleY : 1.0;
        int w = Math.Max(120, (int)Math.Ceiling((ActualWidth > 0 ? ActualWidth : 340) * sx));
        int h = Math.Max(32, (int)Math.Ceiling((ActualHeight > 0 ? ActualHeight : 44) * sy));
        PixelRect pos = RecordingHudLayout.ComputeCapsulePosition(isRegionMode, regionBoundsPhys, GetTargetMonitorWorkArea(isRegionMode, regionBoundsPhys), w, h);
        if (hwnd != IntPtr.Zero) _ = Win32Interop.SetWindowPos(hwnd, Win32Interop.HWND_TOPMOST, pos.Left, pos.Top, 0, 0, Win32Interop.SWP_NOSIZE | Win32Interop.SWP_NOACTIVATE | Win32Interop.SWP_SHOWWINDOW);
        else { Left = pos.Left / sx; Top = pos.Top / sy; }
    }

    private static PixelRect GetTargetMonitorWorkArea(bool isRegionMode, PixelRect? regionBoundsPhys)
    {
        IntPtr hMon = IntPtr.Zero;
        if (isRegionMode && regionBoundsPhys is PixelRect r && !r.IsEmpty)
        {
            var wr = new Win32Interop.RECT { Left = r.Left, Top = r.Top, Right = r.Right, Bottom = r.Bottom };
            hMon = Win32Interop.MonitorFromRect(ref wr, Win32Interop.MONITOR_DEFAULTTONEAREST);
        }
        else if (Win32Interop.GetCursorPos(out var pt)) hMon = Win32Interop.MonitorFromPoint(pt, Win32Interop.MONITOR_DEFAULTTONEAREST);
        if (hMon == IntPtr.Zero) hMon = Win32Interop.MonitorFromPoint(default, Win32Interop.MONITOR_DEFAULTTOPRIMARY);
        if (hMon != IntPtr.Zero)
        {
            var info = new Win32Interop.MONITORINFO { cbSize = (uint)Marshal.SizeOf<Win32Interop.MONITORINFO>() };
            if (Win32Interop.GetMonitorInfoW(hMon, ref info))
            {
                PixelRect work = PixelRect.FromEdges(info.rcWork.Left, info.rcWork.Top, info.rcWork.Right, info.rcWork.Bottom);
                if (!work.IsEmpty) return work;
            }
        }
        Rect wpf = SystemParameters.WorkArea;
        return new((int)Math.Round(wpf.Left), (int)Math.Round(wpf.Top), Math.Max(1, (int)Math.Round(wpf.Width)), Math.Max(1, (int)Math.Round(wpf.Height)));
    }

    private void StopPulseAnimation() { RecordingPulseDot.BeginAnimation(OpacityProperty, null); RecordingPulseDot.Opacity = 1.0; }
    private void CloseRegionBorder() { _regionBorderWindow?.Close(); _regionBorderWindow = null; }

    private sealed class RecordingRegionBorderWindow : Window
    {
        private readonly PixelRect _regionPhys;
        private HwndSource? _hwndSource;

        public RecordingRegionBorderWindow(PixelRect regionPhys)
        {
            _regionPhys = regionPhys;
            Title = "录屏选区边界"; WindowStyle = WindowStyle.None; AllowsTransparency = true; Background = Brushes.Transparent;
            ResizeMode = ResizeMode.NoResize; ShowInTaskbar = false; ShowActivated = false; Topmost = true;
            WindowStartupLocation = WindowStartupLocation.Manual; IsHitTestVisible = false;
            Content = new Border { BorderBrush = new SolidColorBrush(Color.FromRgb(0xEF, 0x44, 0x44)), BorderThickness = new Thickness(3), Background = Brushes.Transparent, SnapsToDevicePixels = true, IsHitTestVisible = false };
            SourceInitialized += (_, _) =>
            {
                IntPtr hwnd = new WindowInteropHelper(this).Handle;
                if (hwnd == IntPtr.Zero) return;
                _hwndSource = HwndSource.FromHwnd(hwnd); _hwndSource?.AddHook(WndProc);
                _ = Win32Interop.SetWindowDisplayAffinity(hwnd, Win32Interop.WDA_EXCLUDEFROMCAPTURE);
                _ = Win32Interop.SetWindowExStyle(hwnd, Win32Interop.GetWindowExStyle(hwnd) | Win32Interop.WS_EX_TRANSPARENT | Win32Interop.WS_EX_TOOLWINDOW | Win32Interop.WS_EX_NOACTIVATE);
                ApplyBounds(hwnd);
            };
            Loaded += (_, _) => { IntPtr hwnd = new WindowInteropHelper(this).Handle; if (hwnd != IntPtr.Zero) ApplyBounds(hwnd); };
            Closed += (_, _) => { _hwndSource?.RemoveHook(WndProc); _hwndSource = null; };
        }

        private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
        {
            if (msg == Win32Interop.WM_DPICHANGED) { handled = true; return IntPtr.Zero; }
            return IntPtr.Zero;
        }

        private void ApplyBounds(IntPtr hwnd)
        {
            double s = VisualTreeHelper.GetDpi(this).DpiScaleX;
            PixelRect o = RecordingHudLayout.ComputeRegionBorderBounds(_regionPhys, Math.Max(3, (int)Math.Ceiling(3.0 * (s > 0 ? s : 1.0))));
            _ = Win32Interop.SetWindowPos(hwnd, Win32Interop.HWND_TOPMOST, o.Left, o.Top, o.Width, o.Height, Win32Interop.SWP_NOACTIVATE | Win32Interop.SWP_SHOWWINDOW);
        }
    }
}
