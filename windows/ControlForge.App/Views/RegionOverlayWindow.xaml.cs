using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using ControlForge.App.Bridge;
using ControlForge.App.Services;

namespace ControlForge.App.Views;

public enum OverlayCaptureMode { Region = 0, Window = 1 }
public sealed record OverlaySelectionResult(PixelRect GlobalPhysicalBounds, WindowInfo? SelectedWindow);

/// <summary>多屏异 DPI 透明框选与窗口高亮蒙版窗口。</summary>
public partial class RegionOverlayWindow : Window
{
    private const int MinSelectionPixels = 8;
    private readonly OverlayCaptureMode _mode;
    private readonly PixelRect _virtualBounds;
    private readonly IReadOnlyList<WindowInfo> _windows;
    private readonly string _regionIdlePrompt;
    private HwndSource? _hwndSource;
    private bool _isDragging, _isClosing;
    private int _dragStartX, _dragStartY;
    private WindowInfo? _hoveredWindow;

    public RegionOverlayWindow(OverlayCaptureMode mode, BitmapSource fullSnapshot, PixelRect virtualBounds, IReadOnlyList<WindowInfo>? windows = null, string? regionIdlePrompt = null)
    {
        ArgumentNullException.ThrowIfNull(fullSnapshot);
        _mode = mode; _virtualBounds = virtualBounds; _windows = windows ?? [];
        _regionIdlePrompt = string.IsNullOrWhiteSpace(regionIdlePrompt) ? "拖拽框选截图区域 · Esc 或右键取消" : regionIdlePrompt;
        InitializeComponent();
        SnapshotImage.Source = fullSnapshot;
        Cursor = _mode == OverlayCaptureMode.Window ? Cursors.Hand : Cursors.Cross;
    }

    public OverlaySelectionResult? Result { get; private set; }

    private void OnWindowSourceInitialized(object? sender, EventArgs e)
    {
        IntPtr hwnd = new WindowInteropHelper(this).Handle;
        if (hwnd == IntPtr.Zero) return;
        _hwndSource = HwndSource.FromHwnd(hwnd);
        _hwndSource?.AddHook(WndProc);
        ApplyVirtualDesktopBounds(hwnd);
    }

    private void OnWindowLoaded(object sender, RoutedEventArgs e)
    {
        IntPtr hwnd = new WindowInteropHelper(this).Handle;
        if (hwnd != IntPtr.Zero) ApplyVirtualDesktopBounds(hwnd);
        Activate(); Focus();
        UpdateFullDimMask(null);
        if (Win32Interop.GetCursorPos(out var pt))
        {
            (int px, int py) = ClampPhysical(pt.X, pt.Y);
            if (_mode == OverlayCaptureMode.Window) UpdateHoveredWindow(px, py); else UpdateRegionIdleVisual(px, py);
        }
    }

    private void OnWindowClosed(object? sender, EventArgs e) { _isClosing = true; _hwndSource?.RemoveHook(WndProc); _hwndSource = null; }

    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (msg == Win32Interop.WM_DPICHANGED) { handled = true; return IntPtr.Zero; }
        return IntPtr.Zero;
    }

    private void ApplyVirtualDesktopBounds(IntPtr hwnd)
    {
        if (!_virtualBounds.IsEmpty)
            Win32Interop.SetWindowPos(hwnd, Win32Interop.HWND_TOPMOST, _virtualBounds.Left, _virtualBounds.Top, _virtualBounds.Width, _virtualBounds.Height, Win32Interop.SWP_NOACTIVATE | Win32Interop.SWP_SHOWWINDOW);
    }

    private void OnWindowPreviewKeyDown(object sender, KeyEventArgs e) { if (e.Key == Key.Escape) { e.Handled = true; Finish(null); } }

    private void OnOverlayMouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (_isClosing) return;
        (int px, int py) = PointToGlobalPhysical(e.GetPosition(RootGrid));
        if (_mode == OverlayCaptureMode.Window)
        {
            UpdateHoveredWindow(px, py);
            if (_hoveredWindow is null) { Finish(null); return; }
            PixelRect clamped = _hoveredWindow.Bounds.ClampTo(_virtualBounds);
            Finish(clamped.Width >= MinSelectionPixels && clamped.Height >= MinSelectionPixels ? new(clamped, _hoveredWindow) : null);
            return;
        }
        _isDragging = true; _dragStartX = px; _dragStartY = py;
        RootGrid.CaptureMouse();
        UpdateRegionDraggingVisual(new PixelRect(px, py, 0, 0));
    }

    private void OnOverlayMouseMove(object sender, MouseEventArgs e)
    {
        if (_isClosing) return;
        (int px, int py) = PointToGlobalPhysical(e.GetPosition(RootGrid));
        if (_mode == OverlayCaptureMode.Window) { UpdateHoveredWindow(px, py); return; }
        if (_isDragging)
            UpdateRegionDraggingVisual(PixelRect.FromEdges(Math.Min(_dragStartX, px), Math.Min(_dragStartY, py), Math.Max(_dragStartX, px), Math.Max(_dragStartY, py)).ClampTo(_virtualBounds));
        else UpdateRegionIdleVisual(px, py);
    }

    private void OnOverlayMouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (_isClosing || _mode != OverlayCaptureMode.Region || !_isDragging) return;
        _isDragging = false;
        if (RootGrid.IsMouseCaptured) RootGrid.ReleaseMouseCapture();
        (int px, int py) = PointToGlobalPhysical(e.GetPosition(RootGrid));
        PixelRect sel = PixelRect.FromEdges(Math.Min(_dragStartX, px), Math.Min(_dragStartY, py), Math.Max(_dragStartX, px), Math.Max(_dragStartY, py)).ClampTo(_virtualBounds);
        Finish(sel.Width >= MinSelectionPixels && sel.Height >= MinSelectionPixels ? new(sel, null) : null);
    }

    private void OnOverlayMouseRightButtonUp(object sender, MouseButtonEventArgs e) { e.Handled = true; Finish(null); }

    private void UpdateHoveredWindow(int px, int py)
    {
        _hoveredWindow = WindowContextService.HitTestWindowAtPoint(px, py, _windows);
        if (_hoveredWindow is null) { UpdateFullDimMask(null); SelectionBorder.Visibility = Visibility.Collapsed; PlaceBadge(RootGrid.PointFromScreen(new Point(px, py)), "移动鼠标悬停到窗口上单击截屏 · Esc 或右键取消", nearCursor: true); return; }
        PixelRect clamped = _hoveredWindow.Bounds.ClampTo(_virtualBounds);
        if (clamped.IsEmpty) { UpdateFullDimMask(null); SelectionBorder.Visibility = Visibility.Collapsed; return; }
        Rect wpfRect = GlobalPhysicalToLocalWpf(clamped);
        UpdateFullDimMask(wpfRect); PositionSelectionBorder(wpfRect);
        string app = string.IsNullOrWhiteSpace(_hoveredWindow.ProcessName) ? "窗口" : _hoveredWindow.ProcessName;
        string title = string.IsNullOrWhiteSpace(_hoveredWindow.WindowTitle) ? string.Empty : $" · {(_hoveredWindow.WindowTitle.Length <= 28 ? _hoveredWindow.WindowTitle : _hoveredWindow.WindowTitle[..28] + "…")}";
        PlaceBadge(wpfRect.TopLeft, $"{app}{title} ({clamped.Width} × {clamped.Height})", nearCursor: false);
    }

    private void UpdateRegionIdleVisual(int px, int py)
    {
        UpdateFullDimMask(null); SelectionBorder.Visibility = Visibility.Collapsed;
        Point local = RootGrid.PointFromScreen(new Point(px, py));
        double w = RootGrid.ActualWidth, h = RootGrid.ActualHeight;
        if (w > 0 && h > 0)
        {
            CrosshairH.X1 = 0; CrosshairH.X2 = w; CrosshairH.Y1 = CrosshairH.Y2 = local.Y; CrosshairH.Visibility = Visibility.Visible;
            CrosshairV.Y1 = 0; CrosshairV.Y2 = h; CrosshairV.X1 = CrosshairV.X2 = local.X; CrosshairV.Visibility = Visibility.Visible;
        }
        PlaceBadge(local, _regionIdlePrompt, nearCursor: true);
    }

    private void UpdateRegionDraggingVisual(PixelRect physRect)
    {
        CrosshairH.Visibility = CrosshairV.Visibility = Visibility.Collapsed;
        if (physRect.IsEmpty) { UpdateFullDimMask(null); SelectionBorder.Visibility = Visibility.Collapsed; return; }
        Rect wpfRect = GlobalPhysicalToLocalWpf(physRect);
        UpdateFullDimMask(wpfRect); PositionSelectionBorder(wpfRect);
        PlaceBadge(wpfRect.TopLeft, $"{physRect.Width} × {physRect.Height} px", nearCursor: false);
    }

    private void UpdateFullDimMask(Rect? hole)
    {
        double w = RootGrid.ActualWidth, h = RootGrid.ActualHeight;
        if (w <= 0 || h <= 0) return;
        var full = new RectangleGeometry(new Rect(0, 0, w, h));
        DimOverlayPath.Data = hole is Rect r && r.Width > 0 && r.Height > 0 ? new CombinedGeometry(GeometryCombineMode.Exclude, full, new RectangleGeometry(r)) : full;
    }

    private void PositionSelectionBorder(Rect r)
    {
        Canvas.SetLeft(SelectionBorder, r.Left); Canvas.SetTop(SelectionBorder, r.Top);
        SelectionBorder.Width = Math.Max(1, r.Width); SelectionBorder.Height = Math.Max(1, r.Height);
        SelectionBorder.Visibility = Visibility.Visible;
    }

    private void PlaceBadge(Point anchor, string text, bool nearCursor)
    {
        InfoBadgeText.Text = text; InfoBadge.Visibility = Visibility.Visible;
        InfoBadge.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
        double bw = InfoBadge.DesiredSize.Width, bh = InfoBadge.DesiredSize.Height;
        double maxW = Math.Max(8, RootGrid.ActualWidth - bw - 8), maxH = Math.Max(8, RootGrid.ActualHeight - bh - 8);
        double left = Math.Clamp(nearCursor ? anchor.X + 14 : anchor.X, 8, maxW);
        double top = nearCursor ? Math.Clamp(anchor.Y + 14, 8, maxH) : (anchor.Y - bh - 8 >= 8 ? anchor.Y - bh - 8 : Math.Clamp(anchor.Y + 8, 8, maxH));
        Canvas.SetLeft(InfoBadge, left); Canvas.SetTop(InfoBadge, top);
    }

    private (int, int) PointToGlobalPhysical(Point p) { Point s = RootGrid.PointToScreen(p); return ClampPhysical((int)Math.Round(s.X), (int)Math.Round(s.Y)); }
    private (int, int) ClampPhysical(int x, int y) => _virtualBounds.IsEmpty ? (x, y) : (Math.Clamp(x, _virtualBounds.Left, _virtualBounds.Right), Math.Clamp(y, _virtualBounds.Top, _virtualBounds.Bottom));

    private Rect GlobalPhysicalToLocalWpf(PixelRect r)
    {
        Point tl = RootGrid.PointFromScreen(new Point(r.Left, r.Top)), br = RootGrid.PointFromScreen(new Point(r.Right, r.Bottom));
        return new Rect(Math.Min(tl.X, br.X), Math.Min(tl.Y, br.Y), Math.Max(0, Math.Abs(br.X - tl.X)), Math.Max(0, Math.Abs(br.Y - tl.Y)));
    }

    private void Finish(OverlaySelectionResult? result)
    {
        if (_isClosing) return;
        _isClosing = true; _isDragging = false;
        if (RootGrid.IsMouseCaptured) RootGrid.ReleaseMouseCapture();
        Result = result; DialogResult = result is not null; Close();
    }
}
