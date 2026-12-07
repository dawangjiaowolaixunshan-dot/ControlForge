using System.IO;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using ControlForge.App.Bridge;
using ControlForge.App.State;
using ControlForge.App.Views;

namespace ControlForge.App.Services;

/// <summary>
/// 屏幕像素快照提供者抽象，便于后续扩展 DXGI/WGC 与单元测试注入。
/// </summary>
public interface IScreenSnapshotProvider
{
    PixelRect GetVirtualScreenBounds();
    PixelRect GetActiveMonitorBounds();
    BitmapSource CaptureBounds(PixelRect bounds);
}

/// <summary>
/// 基于 Win32 GDI BitBlt (SRCCOPY | CAPTUREBLT) + GetDIBits 的全托管零 unsafe 屏幕抓图实现。
/// </summary>
public sealed class GdiScreenSnapshotProvider : IScreenSnapshotProvider
{
    public PixelRect GetVirtualScreenBounds()
    {
        int left = Win32Interop.GetSystemMetrics(Win32Interop.SM_XVIRTUALSCREEN);
        int top = Win32Interop.GetSystemMetrics(Win32Interop.SM_YVIRTUALSCREEN);
        int width = Win32Interop.GetSystemMetrics(Win32Interop.SM_CXVIRTUALSCREEN);
        int height = Win32Interop.GetSystemMetrics(Win32Interop.SM_CYVIRTUALSCREEN);

        if (width <= 0 || height <= 0)
        {
            width = Win32Interop.GetSystemMetrics(Win32Interop.SM_CXSCREEN);
            height = Win32Interop.GetSystemMetrics(Win32Interop.SM_CYSCREEN);
            left = 0;
            top = 0;
        }

        if (width <= 0 || height <= 0)
        {
            throw new InvalidOperationException("无法获取有效虚拟桌面尺寸");
        }

        return new PixelRect(left, top, width, height);
    }

    public PixelRect GetActiveMonitorBounds()
    {
        IntPtr hMonitor = IntPtr.Zero;
        if (Win32Interop.GetCursorPos(out Win32Interop.POINT cursorPt))
        {
            hMonitor = Win32Interop.MonitorFromPoint(cursorPt, Win32Interop.MONITOR_DEFAULTTONEAREST);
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
                PixelRect rect = PixelRect.FromEdges(
                    info.rcMonitor.Left,
                    info.rcMonitor.Top,
                    info.rcMonitor.Right,
                    info.rcMonitor.Bottom);
                if (!rect.IsEmpty)
                {
                    return rect;
                }
            }
        }

        int primaryWidth = Win32Interop.GetSystemMetrics(Win32Interop.SM_CXSCREEN);
        int primaryHeight = Win32Interop.GetSystemMetrics(Win32Interop.SM_CYSCREEN);
        if (primaryWidth <= 0 || primaryHeight <= 0)
        {
            return GetVirtualScreenBounds();
        }

        return new PixelRect(0, 0, primaryWidth, primaryHeight);
    }

    public BitmapSource CaptureBounds(PixelRect bounds)
    {
        if (bounds.IsEmpty)
        {
            throw new ArgumentException("截屏区域宽高必须大于 0", nameof(bounds));
        }

        IntPtr screenDc = IntPtr.Zero;
        IntPtr memDc = IntPtr.Zero;
        IntPtr hBitmap = IntPtr.Zero;
        IntPtr oldBitmap = IntPtr.Zero;

        try
        {
            screenDc = Win32Interop.GetDC(IntPtr.Zero);
            if (screenDc == IntPtr.Zero)
            {
                throw new InvalidOperationException("获取屏幕设备上下文失败");
            }

            memDc = Win32Interop.CreateCompatibleDC(screenDc);
            if (memDc == IntPtr.Zero)
            {
                throw new InvalidOperationException("创建内存兼容设备上下文失败");
            }

            hBitmap = Win32Interop.CreateCompatibleBitmap(screenDc, bounds.Width, bounds.Height);
            if (hBitmap == IntPtr.Zero)
            {
                throw new InvalidOperationException("创建兼容位图失败");
            }

            oldBitmap = Win32Interop.SelectObject(memDc, hBitmap);
            if (oldBitmap == IntPtr.Zero)
            {
                throw new InvalidOperationException("绑定兼容位图到设备上下文失败");
            }

            bool bltOk = Win32Interop.BitBlt(
                memDc,
                0,
                0,
                bounds.Width,
                bounds.Height,
                screenDc,
                bounds.Left,
                bounds.Top,
                Win32Interop.SRCCOPY | Win32Interop.CAPTUREBLT);
            if (!bltOk)
            {
                throw new InvalidOperationException("屏幕像素块复制失败");
            }

            // GetDIBits 前先还原选区，确保位图不处于被选入 DC 状态
            _ = Win32Interop.SelectObject(memDc, oldBitmap);
            oldBitmap = IntPtr.Zero;

            int stride = checked(bounds.Width * 4);
            int byteCount = checked(stride * bounds.Height);
            var pixels = new byte[byteCount];

            var bmi = new Win32Interop.BITMAPINFO
            {
                bmiHeader = new Win32Interop.BITMAPINFOHEADER
                {
                    biSize = (uint)Marshal.SizeOf<Win32Interop.BITMAPINFOHEADER>(),
                    biWidth = bounds.Width,
                    biHeight = -bounds.Height, // Top-down DIB
                    biPlanes = 1,
                    biBitCount = 32,
                    biCompression = Win32Interop.BI_RGB,
                    biSizeImage = (uint)byteCount
                }
            };

            int scanLines = Win32Interop.GetDIBits(
                memDc,
                hBitmap,
                0,
                (uint)bounds.Height,
                pixels,
                ref bmi,
                Win32Interop.DIB_RGB_COLORS);
            if (scanLines <= 0)
            {
                throw new InvalidOperationException("读取 32 位 BGRA 像素数据失败");
            }

            BitmapSource bitmap = BitmapSource.Create(
                bounds.Width,
                bounds.Height,
                96.0,
                96.0,
                PixelFormats.Bgr32,
                null,
                pixels,
                stride);
            bitmap.Freeze();
            return bitmap;
        }
        finally
        {
            if (memDc != IntPtr.Zero && oldBitmap != IntPtr.Zero)
            {
                _ = Win32Interop.SelectObject(memDc, oldBitmap);
            }

            if (hBitmap != IntPtr.Zero)
            {
                _ = Win32Interop.DeleteObject(hBitmap);
            }

            if (memDc != IntPtr.Zero)
            {
                _ = Win32Interop.DeleteDC(memDc);
            }

            if (screenDc != IntPtr.Zero)
            {
                _ = Win32Interop.ReleaseDC(IntPtr.Zero, screenDc);
            }
        }
    }
}

/// <summary>
/// 单次截屏操作返回结果。
/// </summary>
public sealed record ScreenshotCaptureResult(
    bool Cancelled,
    bool Ok,
    string Message,
    string? FilePath,
    int Width,
    int Height,
    bool CopiedToClipboard,
    CaptureContextInput? Context);

/// <summary>
/// 极速无动画截屏服务：支持当前显示器全屏、跨多屏异 DPI 框选与窗口外框剔除截取。
/// </summary>
public sealed class ScreenshotService
{
    private readonly ControlCenterStore _store;
    private readonly IScreenSnapshotProvider _snapshotProvider;
    private readonly WindowContextService _windowContextService;

    public ScreenshotService(
        ControlCenterStore store,
        IScreenSnapshotProvider? snapshotProvider = null,
        WindowContextService? windowContextService = null)
    {
        _store = store ?? throw new ArgumentNullException(nameof(store));
        _snapshotProvider = snapshotProvider ?? new GdiScreenSnapshotProvider();
        _windowContextService = windowContextService ?? new WindowContextService();
    }

    public async Task<ScreenshotCaptureResult> CaptureFullscreenAsync()
    {
        try
        {
            PixelRect monitorBounds = _snapshotProvider.GetActiveMonitorBounds();
            CaptureContextInput? context = _windowContextService.CaptureForegroundContext();
            BitmapSource bitmap = _snapshotProvider.CaptureBounds(monitorBounds);
            return await SaveAndCopyAsync(bitmap, context);
        }
        catch (Exception ex)
        {
            return new ScreenshotCaptureResult(
                Cancelled: false,
                Ok: false,
                Message: $"全屏截屏失败：{ex.Message}",
                FilePath: null,
                Width: 0,
                Height: 0,
                CopiedToClipboard: false,
                Context: null);
        }
    }

    public async Task<ScreenshotCaptureResult> CaptureRegionAsync()
    {
        try
        {
            IReadOnlyList<WindowInfo> visibleWindows = _windowContextService.EnumerateVisibleWindows();
            PixelRect virtualBounds = _snapshotProvider.GetVirtualScreenBounds();
            BitmapSource fullSnapshot = _snapshotProvider.CaptureBounds(virtualBounds);

            OverlaySelectionResult? selection = ShowOverlayDialog(
                OverlayCaptureMode.Region,
                fullSnapshot,
                virtualBounds,
                windows: []);
            if (selection is null)
            {
                return new ScreenshotCaptureResult(
                    Cancelled: true,
                    Ok: false,
                    Message: "已取消选区截屏",
                    FilePath: null,
                    Width: 0,
                    Height: 0,
                    CopiedToClipboard: false,
                    Context: null);
            }

            BitmapSource cropped = CropBitmap(fullSnapshot, virtualBounds, selection.GlobalPhysicalBounds);
            WindowInfo? matchedWindow = WindowContextService.MatchBestWindowForRegion(
                selection.GlobalPhysicalBounds,
                visibleWindows);
            CaptureContextInput? context = WindowContextService.ToCaptureContext(matchedWindow);
            return await SaveAndCopyAsync(cropped, context);
        }
        catch (Exception ex)
        {
            return new ScreenshotCaptureResult(
                Cancelled: false,
                Ok: false,
                Message: $"选区截屏失败：{ex.Message}",
                FilePath: null,
                Width: 0,
                Height: 0,
                CopiedToClipboard: false,
                Context: null);
        }
    }

    public async Task<ScreenshotCaptureResult> CaptureWindowAsync()
    {
        try
        {
            IReadOnlyList<WindowInfo> visibleWindows = _windowContextService.EnumerateVisibleWindows();
            PixelRect virtualBounds = _snapshotProvider.GetVirtualScreenBounds();
            BitmapSource fullSnapshot = _snapshotProvider.CaptureBounds(virtualBounds);

            OverlaySelectionResult? selection = ShowOverlayDialog(
                OverlayCaptureMode.Window,
                fullSnapshot,
                virtualBounds,
                visibleWindows);
            if (selection is null)
            {
                return new ScreenshotCaptureResult(
                    Cancelled: true,
                    Ok: false,
                    Message: "已取消窗口截屏",
                    FilePath: null,
                    Width: 0,
                    Height: 0,
                    CopiedToClipboard: false,
                    Context: null);
            }

            BitmapSource cropped = CropBitmap(fullSnapshot, virtualBounds, selection.GlobalPhysicalBounds);
            CaptureContextInput? context = WindowContextService.ToCaptureContext(selection.SelectedWindow);
            return await SaveAndCopyAsync(cropped, context);
        }
        catch (Exception ex)
        {
            return new ScreenshotCaptureResult(
                Cancelled: false,
                Ok: false,
                Message: $"窗口截屏失败：{ex.Message}",
                FilePath: null,
                Width: 0,
                Height: 0,
                CopiedToClipboard: false,
                Context: null);
        }
    }

    /// <summary>
    /// 按全局物理像素坐标从全虚拟屏底图中裁剪子图，完整支持负坐标副屏并自动钳制边界。
    /// </summary>
    public static BitmapSource CropBitmap(
        BitmapSource fullSnapshot,
        PixelRect virtualBounds,
        PixelRect targetPhysicalBounds)
    {
        ArgumentNullException.ThrowIfNull(fullSnapshot);
        if (fullSnapshot.PixelWidth <= 0 || fullSnapshot.PixelHeight <= 0)
        {
            throw new ArgumentException("屏幕底图尺寸无效", nameof(fullSnapshot));
        }

        PixelRect clamped = targetPhysicalBounds.ClampTo(virtualBounds);
        if (clamped.IsEmpty)
        {
            throw new ArgumentException("裁剪区域与虚拟桌面无交集", nameof(targetPhysicalBounds));
        }

        int relX = Math.Clamp(clamped.Left - virtualBounds.Left, 0, fullSnapshot.PixelWidth);
        int relY = Math.Clamp(clamped.Top - virtualBounds.Top, 0, fullSnapshot.PixelHeight);
        int maxRight = Math.Clamp(clamped.Right - virtualBounds.Left, 0, fullSnapshot.PixelWidth);
        int maxBottom = Math.Clamp(clamped.Bottom - virtualBounds.Top, 0, fullSnapshot.PixelHeight);

        int cropWidth = maxRight - relX;
        int cropHeight = maxBottom - relY;
        if (cropWidth <= 0 || cropHeight <= 0)
        {
            throw new ArgumentException("裁剪区域超出位图有效范围", nameof(targetPhysicalBounds));
        }

        var cropped = new CroppedBitmap(fullSnapshot, new Int32Rect(relX, relY, cropWidth, cropHeight));
        cropped.Freeze();
        return cropped;
    }

    /// <summary>
    /// 将位图编码为无损 PNG 字节数组。
    /// </summary>
    public static byte[] EncodePngBytes(BitmapSource bitmap)
    {
        ArgumentNullException.ThrowIfNull(bitmap);
        var encoder = new PngBitmapEncoder();
        encoder.Frames.Add(BitmapFrame.Create(bitmap));
        using var ms = new MemoryStream();
        encoder.Save(ms);
        return ms.ToArray();
    }

    /// <summary>
    /// 生成目录内防覆盖唯一文件路径（若重名自动依次追加 _1, _2...）。
    /// </summary>
    public static string GenerateUniqueFilePath(string directory, string baseFileName)
    {
        if (string.IsNullOrWhiteSpace(directory))
        {
            throw new ArgumentException("保存目录不能为空", nameof(directory));
        }

        if (string.IsNullOrWhiteSpace(baseFileName))
        {
            throw new ArgumentException("文件名不能为空", nameof(baseFileName));
        }

        string candidate = Path.Combine(directory, baseFileName);
        if (!File.Exists(candidate))
        {
            return candidate;
        }

        string stem = Path.GetFileNameWithoutExtension(baseFileName);
        string ext = Path.GetExtension(baseFileName);
        int index = 1;
        while (true)
        {
            string numbered = Path.Combine(directory, $"{stem}_{index}{ext}");
            if (!File.Exists(numbered))
            {
                return numbered;
            }
            index++;
        }
    }

    /// <summary>
    /// 将位图同时以 BitmapSource 与 PNG 流写入剪贴板（在 STA UI 线程安全执行，失败不阻断落盘）。
    /// </summary>
    public static bool CopyImageToClipboard(BitmapSource bitmap, byte[] pngBytes)
    {
        if (bitmap is null || pngBytes is null || pngBytes.Length == 0)
        {
            return false;
        }

        bool WriteClipboard()
        {
            for (int attempt = 0; attempt < 3; attempt++)
            {
                try
                {
                    using var pngStream = new MemoryStream(pngBytes, writable: false);
                    var dataObject = new DataObject();
                    dataObject.SetData(DataFormats.Bitmap, bitmap, autoConvert: true);
                    dataObject.SetData("PNG", pngStream, autoConvert: false);
                    Clipboard.SetDataObject(dataObject, copy: true);
                    return true;
                }
                catch (COMException) when (attempt < 2)
                {
                    Thread.Sleep(20);
                }
                catch
                {
                    return false;
                }
            }

            return false;
        }

        if (Thread.CurrentThread.GetApartmentState() == ApartmentState.STA)
        {
            return WriteClipboard();
        }

        var dispatcher = Application.Current?.Dispatcher;
        if (dispatcher is null || dispatcher.HasShutdownStarted)
        {
            return false;
        }

        return dispatcher.Invoke(WriteClipboard);
    }

    private async Task<ScreenshotCaptureResult> SaveAndCopyAsync(BitmapSource bitmap, CaptureContextInput? context)
    {
        string targetDir = ResolveScreenshotDirectory(_store.Config.ScreenshotDir);
        Directory.CreateDirectory(targetDir);

        string baseName = $"截屏_{DateTime.Now:yyyyMMdd_HHmmss}.png";
        string outputPath = GenerateUniqueFilePath(targetDir, baseName);
        byte[] pngBytes = EncodePngBytes(bitmap);
        await File.WriteAllBytesAsync(outputPath, pngBytes);

        bool copied = false;
        if (_store.Config.AutoCopyScreenshot)
        {
            copied = CopyImageToClipboard(bitmap, pngBytes);
        }

        return new ScreenshotCaptureResult(
            Cancelled: false,
            Ok: true,
            Message: copied ? "截屏已保存并复制到剪贴板" : "截屏已保存",
            FilePath: outputPath,
            Width: bitmap.PixelWidth,
            Height: bitmap.PixelHeight,
            CopiedToClipboard: copied,
            Context: context);
    }

    private static OverlaySelectionResult? ShowOverlayDialog(
        OverlayCaptureMode mode,
        BitmapSource fullSnapshot,
        PixelRect virtualBounds,
        IReadOnlyList<WindowInfo> windows)
    {
        OverlaySelectionResult? Show()
        {
            var overlay = new RegionOverlayWindow(mode, fullSnapshot, virtualBounds, windows);
            bool? confirmed = overlay.ShowDialog();
            return confirmed == true ? overlay.Result : null;
        }

        var dispatcher = Application.Current?.Dispatcher;
        if (dispatcher is null || dispatcher.CheckAccess())
        {
            return Show();
        }

        return dispatcher.Invoke(Show);
    }

    private static string ResolveScreenshotDirectory(string? configuredDir)
    {
        if (!string.IsNullOrWhiteSpace(configuredDir))
        {
            string expanded = Environment.ExpandEnvironmentVariables(configuredDir.Trim());
            if (expanded.StartsWith("~/", StringComparison.Ordinal) || expanded.StartsWith("~\\", StringComparison.Ordinal))
            {
                string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
                expanded = Path.Combine(home, expanded[2..]);
            }
            return expanded;
        }

        string pictures = Environment.GetFolderPath(Environment.SpecialFolder.MyPictures);
        if (string.IsNullOrWhiteSpace(pictures))
        {
            pictures = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        }
        return Path.Combine(pictures, "ControlForge");
    }
}
