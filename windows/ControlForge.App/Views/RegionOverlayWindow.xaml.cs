using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using ControlForge.App.Bridge;
using ControlForge.App.Services;

namespace ControlForge.App.Views;

/// <summary>
/// 蒙版交互模式：自由框选或悬停窗口截取。
/// </summary>
public enum OverlayCaptureMode
{
    Region = 0,
    Window = 1
}

/// <summary>
/// 蒙版交互结果（物理像素坐标与可选命中窗口）。
/// </summary>
public sealed record OverlaySelectionResult(
    PixelRect GlobalPhysicalBounds,
    WindowInfo? SelectedWindow);

/// <summary>
/// 多屏异 DPI 透明框选与窗口高亮蒙版窗口：
/// 在 SourceInitialized 阶段通过 SetWindowPos 按物理像素铺满全虚拟桌面，
/// 并以 PointToScreen / PointFromScreen 实现跨 100%+150% 异 DPI 无偏对齐。
/// </summary>
public partial class RegionOverlayWindow : Window
{
    private const int MinSelectionPixels = 8;

    private readonly OverlayCaptureMode _mode;
    private readonly BitmapSource _fullSnapshot;
    private readonly PixelRect _virtualBounds;
    private readonly IReadOnlyList<WindowInfo> _windows;
    private readonly string _regionIdlePrompt;

    private HwndSource? _hwndSource;
    private bool _isDragging;
    private bool _isClosing;
    private int _dragStartPhysX;
    private int _dragStartPhysY;
    private PixelRect _currentRegionPhys;
    private WindowInfo? _hoveredWindow;

    public RegionOverlayWindow(
        OverlayCaptureMode mode,
        BitmapSource fullSnapshot,
        PixelRect virtualBounds,
        IReadOnlyList<WindowInfo>? windows = null,
        string? regionIdlePrompt = null)
    {
        _mode = mode;
        _fullSnapshot = fullSnapshot ?? throw new ArgumentNullException(nameof(fullSnapshot));
        _virtualBounds = virtualBounds;
        _windows = windows ?? [];
        _regionIdlePrompt = string.IsNullOrWhiteSpace(regionIdlePrompt)
            ? "拖拽框选截图区域 · Esc 或右键取消"
            : regionIdlePrompt;

        InitializeComponent();

        SnapshotImage.Source = _fullSnapshot;
        Cursor = _mode == OverlayCaptureMode.Window ? Cursors.Hand : Cursors.Cross;
    }

    public OverlaySelectionResult? Result { get; private set; }

    private void OnWindowSourceInitialized(object? sender, EventArgs e)
    {
        IntPtr hwnd = new WindowInteropHelper(this).Handle;
        if (hwnd != IntPtr.Zero)
        {
            _hwndSource = HwndSource.FromHwnd(hwnd);
            _hwndSource?.AddHook(WndProc);
            ApplyVirtualDesktopWindowBounds(hwnd);
        }
    }

    private void OnWindowLoaded(object sender, RoutedEventArgs e)
    {
        IntPtr hwnd = new WindowInteropHelper(this).Handle;
        if (hwnd != IntPtr.Zero)
        {
            ApplyVirtualDesktopWindowBounds(hwnd);
        }

        Activate();
        Focus();

        UpdateFullDimMask(null);

        if (Win32Interop.GetCursorPos(out Win32Interop.POINT pt))
        {
            (int physX, int physY) = ClampPhysicalPoint(pt.X, pt.Y);
            if (_mode == OverlayCaptureMode.Window)
            {
                UpdateHoveredWindowAtPhysicalPoint(physX, physY);
            }
            else
            {
                UpdateRegionIdleVisual(physX, physY);
            }
        }
    }

    private void OnWindowClosed(object? sender, EventArgs e)
    {
        _isClosing = true;
        if (_hwndSource is not null)
        {
            _hwndSource.RemoveHook(WndProc);
            _hwndSource = null;
        }
    }

    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        // 阻止 WPF 在跨异 DPI 显示器时按单屏 DPI 缩放重写已铺满全虚拟屏的物理窗口矩形
        if (msg == Win32Interop.WM_DPICHANGED)
        {
            handled = true;
            return IntPtr.Zero;
        }

        return IntPtr.Zero;
    }

    private void ApplyVirtualDesktopWindowBounds(IntPtr hwnd)
    {
        if (_virtualBounds.IsEmpty)
        {
            return;
        }

        Win32Interop.SetWindowPos(
            hwnd,
            Win32Interop.HWND_TOPMOST,
            _virtualBounds.Left,
            _virtualBounds.Top,
            _virtualBounds.Width,
            _virtualBounds.Height,
            Win32Interop.SWP_NOACTIVATE | Win32Interop.SWP_SHOWWINDOW);
    }

    private void OnWindowPreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Escape)
        {
            e.Handled = true;
            CancelSelection();
        }
    }

    private void OnOverlayMouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (_isClosing)
        {
            return;
        }

        (int physX, int physY) = PointToGlobalPhysical(e.GetPosition(RootGrid));

        if (_mode == OverlayCaptureMode.Window)
        {
            UpdateHoveredWindowAtPhysicalPoint(physX, physY);
            if (_hoveredWindow is null)
            {
                CancelSelection();
                return;
            }

            PixelRect clamped = _hoveredWindow.Bounds.ClampTo(_virtualBounds);
            if (clamped.Width < MinSelectionPixels || clamped.Height < MinSelectionPixels)
            {
                CancelSelection();
                return;
            }

            ConfirmSelection(new OverlaySelectionResult(clamped, _hoveredWindow));
            return;
        }

        _isDragging = true;
        _dragStartPhysX = physX;
        _dragStartPhysY = physY;
        _currentRegionPhys = new PixelRect(physX, physY, 0, 0);
        RootGrid.CaptureMouse();
        UpdateRegionDraggingVisual(_currentRegionPhys);
    }

    private void OnOverlayMouseMove(object sender, MouseEventArgs e)
    {
        if (_isClosing)
        {
            return;
        }

        (int physX, int physY) = PointToGlobalPhysical(e.GetPosition(RootGrid));

        if (_mode == OverlayCaptureMode.Window)
        {
            UpdateHoveredWindowAtPhysicalPoint(physX, physY);
            return;
        }

        if (_isDragging)
        {
            int left = Math.Min(_dragStartPhysX, physX);
            int top = Math.Min(_dragStartPhysY, physY);
            int right = Math.Max(_dragStartPhysX, physX);
            int bottom = Math.Max(_dragStartPhysY, physY);
            _currentRegionPhys = PixelRect.FromEdges(left, top, right, bottom).ClampTo(_virtualBounds);
            UpdateRegionDraggingVisual(_currentRegionPhys);
        }
        else
        {
            UpdateRegionIdleVisual(physX, physY);
        }
    }

    private void OnOverlayMouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (_isClosing || _mode != OverlayCaptureMode.Region || !_isDragging)
        {
            return;
        }

        _isDragging = false;
        if (RootGrid.IsMouseCaptured)
        {
            RootGrid.ReleaseMouseCapture();
        }

        (int physX, int physY) = PointToGlobalPhysical(e.GetPosition(RootGrid));
        int left = Math.Min(_dragStartPhysX, physX);
        int top = Math.Min(_dragStartPhysY, physY);
        int right = Math.Max(_dragStartPhysX, physX);
        int bottom = Math.Max(_dragStartPhysY, physY);
        PixelRect selected = PixelRect.FromEdges(left, top, right, bottom).ClampTo(_virtualBounds);

        if (selected.Width < MinSelectionPixels || selected.Height < MinSelectionPixels)
        {
            CancelSelection();
            return;
        }

        ConfirmSelection(new OverlaySelectionResult(selected, null));
    }

    private void OnOverlayMouseRightButtonUp(object sender, MouseButtonEventArgs e)
    {
        e.Handled = true;
        CancelSelection();
    }

    private void UpdateHoveredWindowAtPhysicalPoint(int physX, int physY)
    {
        _hoveredWindow = WindowContextService.HitTestWindowAtPoint(physX, physY, _windows);
        if (_hoveredWindow is null)
        {
            UpdateFullDimMask(null);
            SelectionBorder.Visibility = Visibility.Collapsed;
            ShowBadgeNearPhysicalPoint(physX, physY, "移动鼠标悬停到窗口上单击截屏 · Esc 或右键取消");
            return;
        }

        PixelRect clamped = _hoveredWindow.Bounds.ClampTo(_virtualBounds);
        if (clamped.IsEmpty)
        {
            UpdateFullDimMask(null);
            SelectionBorder.Visibility = Visibility.Collapsed;
            return;
        }

        Rect wpfRect = GlobalPhysicalRectToLocalWpfRect(clamped);
        UpdateFullDimMask(wpfRect);
        PositionSelectionBorder(wpfRect);

        string app = string.IsNullOrWhiteSpace(_hoveredWindow.ProcessName)
            ? "窗口"
            : _hoveredWindow.ProcessName;
        string title = string.IsNullOrWhiteSpace(_hoveredWindow.WindowTitle)
            ? string.Empty
            : $" · {Truncate(_hoveredWindow.WindowTitle, 28)}";
        string label = $"{app}{title} ({clamped.Width} × {clamped.Height})";
        ShowBadgeForSelectionRect(wpfRect, label);
    }

    private void UpdateRegionIdleVisual(int physX, int physY)
    {
        UpdateFullDimMask(null);
        SelectionBorder.Visibility = Visibility.Collapsed;

        Point localPt = RootGrid.PointFromScreen(new Point(physX, physY));
        double totalW = RootGrid.ActualWidth;
        double totalH = RootGrid.ActualHeight;
        if (totalW > 0 && totalH > 0)
        {
            CrosshairH.X1 = 0;
            CrosshairH.X2 = totalW;
            CrosshairH.Y1 = localPt.Y;
            CrosshairH.Y2 = localPt.Y;
            CrosshairH.Visibility = Visibility.Visible;

            CrosshairV.X1 = localPt.X;
            CrosshairV.X2 = localPt.X;
            CrosshairV.Y1 = 0;
            CrosshairV.Y2 = totalH;
            CrosshairV.Visibility = Visibility.Visible;
        }

        ShowBadgeNearPhysicalPoint(physX, physY, _regionIdlePrompt);
    }

    private void UpdateRegionDraggingVisual(PixelRect physRect)
    {
        CrosshairH.Visibility = Visibility.Collapsed;
        CrosshairV.Visibility = Visibility.Collapsed;

        if (physRect.IsEmpty)
        {
            UpdateFullDimMask(null);
            SelectionBorder.Visibility = Visibility.Collapsed;
            return;
        }

        Rect wpfRect = GlobalPhysicalRectToLocalWpfRect(physRect);
        UpdateFullDimMask(wpfRect);
        PositionSelectionBorder(wpfRect);
        ShowBadgeForSelectionRect(wpfRect, $"{physRect.Width} × {physRect.Height} px");
    }

    private void UpdateFullDimMask(Rect? highlightWpfRect)
    {
        double w = RootGrid.ActualWidth;
        double h = RootGrid.ActualHeight;
        if (w <= 0 || h <= 0)
        {
            return;
        }

        var fullGeom = new RectangleGeometry(new Rect(0, 0, w, h));
        if (highlightWpfRect is Rect hole && hole.Width > 0 && hole.Height > 0)
        {
            var holeGeom = new RectangleGeometry(hole);
            DimOverlayPath.Data = new CombinedGeometry(GeometryCombineMode.Exclude, fullGeom, holeGeom);
        }
        else
        {
            DimOverlayPath.Data = fullGeom;
        }
    }

    private void PositionSelectionBorder(Rect wpfRect)
    {
        Canvas.SetLeft(SelectionBorder, wpfRect.Left);
        Canvas.SetTop(SelectionBorder, wpfRect.Top);
        SelectionBorder.Width = Math.Max(1, wpfRect.Width);
        SelectionBorder.Height = Math.Max(1, wpfRect.Height);
        SelectionBorder.Visibility = Visibility.Visible;
    }

    private void ShowBadgeForSelectionRect(Rect wpfRect, string text)
    {
        InfoBadgeText.Text = text;
        InfoBadge.Visibility = Visibility.Visible;
        InfoBadge.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));

        double badgeW = InfoBadge.DesiredSize.Width;
        double badgeH = InfoBadge.DesiredSize.Height;
        double maxW = Math.Max(8, RootGrid.ActualWidth - badgeW - 8);
        double maxH = Math.Max(8, RootGrid.ActualHeight - badgeH - 8);

        double left = Math.Clamp(wpfRect.Left, 8, maxW);
        double top = wpfRect.Top - badgeH - 8;
        if (top < 8)
        {
            top = Math.Clamp(wpfRect.Top + 8, 8, maxH);
        }

        Canvas.SetLeft(InfoBadge, left);
        Canvas.SetTop(InfoBadge, top);
    }

    private void ShowBadgeNearPhysicalPoint(int physX, int physY, string text)
    {
        InfoBadgeText.Text = text;
        InfoBadge.Visibility = Visibility.Visible;
        InfoBadge.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));

        Point localPt = RootGrid.PointFromScreen(new Point(physX, physY));
        double badgeW = InfoBadge.DesiredSize.Width;
        double badgeH = InfoBadge.DesiredSize.Height;
        double maxW = Math.Max(8, RootGrid.ActualWidth - badgeW - 8);
        double maxH = Math.Max(8, RootGrid.ActualHeight - badgeH - 8);

        double left = Math.Clamp(localPt.X + 14, 8, maxW);
        double top = Math.Clamp(localPt.Y + 14, 8, maxH);

        Canvas.SetLeft(InfoBadge, left);
        Canvas.SetTop(InfoBadge, top);
    }

    private (int PhysX, int PhysY) PointToGlobalPhysical(Point wpfPoint)
    {
        Point screenPt = RootGrid.PointToScreen(wpfPoint);
        return ClampPhysicalPoint((int)Math.Round(screenPt.X), (int)Math.Round(screenPt.Y));
    }

    private (int PhysX, int PhysY) ClampPhysicalPoint(int physX, int physY)
    {
        if (_virtualBounds.IsEmpty)
        {
            return (physX, physY);
        }

        int clampedX = Math.Clamp(physX, _virtualBounds.Left, _virtualBounds.Right);
        int clampedY = Math.Clamp(physY, _virtualBounds.Top, _virtualBounds.Bottom);
        return (clampedX, clampedY);
    }

    private Rect GlobalPhysicalRectToLocalWpfRect(PixelRect physRect)
    {
        Point topLeft = RootGrid.PointFromScreen(new Point(physRect.Left, physRect.Top));
        Point bottomRight = RootGrid.PointFromScreen(new Point(physRect.Right, physRect.Bottom));

        double x = Math.Min(topLeft.X, bottomRight.X);
        double y = Math.Min(topLeft.Y, bottomRight.Y);
        double w = Math.Max(0, Math.Abs(bottomRight.X - topLeft.X));
        double h = Math.Max(0, Math.Abs(bottomRight.Y - topLeft.Y));
        return new Rect(x, y, w, h);
    }

    private void ConfirmSelection(OverlaySelectionResult result)
    {
        if (_isClosing)
        {
            return;
        }

        _isClosing = true;
        _isDragging = false;
        if (RootGrid.IsMouseCaptured)
        {
            RootGrid.ReleaseMouseCapture();
        }

        Result = result;
        DialogResult = true;
        Close();
    }

    private void CancelSelection()
    {
        if (_isClosing)
        {
            return;
        }

        _isClosing = true;
        _isDragging = false;
        if (RootGrid.IsMouseCaptured)
        {
            RootGrid.ReleaseMouseCapture();
        }

        Result = null;
        DialogResult = false;
        Close();
    }

    private static string Truncate(string text, int maxLength)
    {
        return text.Length <= maxLength ? text : text[..maxLength] + "…";
    }
}
