using System.IO;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using ControlForge.App.Bridge;
using ControlForge.App.State;
using ControlForge.App.Views;

namespace ControlForge.App.Services;

public interface IScreenSnapshotProvider
{
    PixelRect GetVirtualScreenBounds();
    PixelRect GetActiveMonitorBounds();
    BitmapSource CaptureBounds(PixelRect bounds);
}

public sealed class GdiScreenSnapshotProvider : IScreenSnapshotProvider
{
    public PixelRect GetVirtualScreenBounds()
    {
        int l = Win32Interop.GetSystemMetrics(Win32Interop.SM_XVIRTUALSCREEN), t = Win32Interop.GetSystemMetrics(Win32Interop.SM_YVIRTUALSCREEN);
        int w = Win32Interop.GetSystemMetrics(Win32Interop.SM_CXVIRTUALSCREEN), h = Win32Interop.GetSystemMetrics(Win32Interop.SM_CYVIRTUALSCREEN);
        if (w <= 0 || h <= 0) { l = 0; t = 0; w = Win32Interop.GetSystemMetrics(Win32Interop.SM_CXSCREEN); h = Win32Interop.GetSystemMetrics(Win32Interop.SM_CYSCREEN); }
        return w > 0 && h > 0 ? new(l, t, w, h) : throw new InvalidOperationException("无法获取有效虚拟桌面尺寸");
    }

    public PixelRect GetActiveMonitorBounds()
    {
        IntPtr hm = Win32Interop.GetCursorPos(out var pt) ? Win32Interop.MonitorFromPoint(pt, Win32Interop.MONITOR_DEFAULTTONEAREST) : IntPtr.Zero;
        if (hm == IntPtr.Zero) hm = Win32Interop.MonitorFromPoint(new Win32Interop.POINT(), Win32Interop.MONITOR_DEFAULTTOPRIMARY);
        if (hm != IntPtr.Zero)
        {
            var info = new Win32Interop.MONITORINFO { cbSize = (uint)Marshal.SizeOf<Win32Interop.MONITORINFO>() };
            if (Win32Interop.GetMonitorInfoW(hm, ref info))
            {
                var r = PixelRect.FromEdges(info.rcMonitor.Left, info.rcMonitor.Top, info.rcMonitor.Right, info.rcMonitor.Bottom);
                if (!r.IsEmpty) return r;
            }
        }
        int pw = Win32Interop.GetSystemMetrics(Win32Interop.SM_CXSCREEN), ph = Win32Interop.GetSystemMetrics(Win32Interop.SM_CYSCREEN);
        return pw > 0 && ph > 0 ? new(0, 0, pw, ph) : GetVirtualScreenBounds();
    }

    public BitmapSource CaptureBounds(PixelRect bounds)
    {
        if (bounds.IsEmpty) throw new ArgumentException("截屏区域宽高必须大于 0", nameof(bounds));
        IntPtr screenDc = IntPtr.Zero, memDc = IntPtr.Zero, hBmp = IntPtr.Zero, oldBmp = IntPtr.Zero;
        try
        {
            screenDc = Win32Interop.GetDC(IntPtr.Zero); if (screenDc == IntPtr.Zero) throw new InvalidOperationException("获取屏幕设备上下文失败");
            memDc = Win32Interop.CreateCompatibleDC(screenDc); if (memDc == IntPtr.Zero) throw new InvalidOperationException("创建内存兼容设备上下文失败");
            hBmp = Win32Interop.CreateCompatibleBitmap(screenDc, bounds.Width, bounds.Height); if (hBmp == IntPtr.Zero) throw new InvalidOperationException("创建兼容位图失败");
            oldBmp = Win32Interop.SelectObject(memDc, hBmp); if (oldBmp == IntPtr.Zero) throw new InvalidOperationException("绑定兼容位图到设备上下文失败");
            if (!Win32Interop.BitBlt(memDc, 0, 0, bounds.Width, bounds.Height, screenDc, bounds.Left, bounds.Top, Win32Interop.SRCCOPY | Win32Interop.CAPTUREBLT))
                throw new InvalidOperationException("屏幕像素块复制失败");
            _ = Win32Interop.SelectObject(memDc, oldBmp); oldBmp = IntPtr.Zero;
            int stride = checked(bounds.Width * 4), total = checked(stride * bounds.Height);
            var pixels = new byte[total];
            var bmi = new Win32Interop.BITMAPINFO { bmiHeader = new Win32Interop.BITMAPINFOHEADER { biSize = (uint)Marshal.SizeOf<Win32Interop.BITMAPINFOHEADER>(), biWidth = bounds.Width, biHeight = -bounds.Height, biPlanes = 1, biBitCount = 32, biCompression = Win32Interop.BI_RGB, biSizeImage = (uint)total } };
            if (Win32Interop.GetDIBits(memDc, hBmp, 0, (uint)bounds.Height, pixels, ref bmi, Win32Interop.DIB_RGB_COLORS) <= 0) throw new InvalidOperationException("读取 32 位 BGRA 像素数据失败");
            var bmp = BitmapSource.Create(bounds.Width, bounds.Height, 96.0, 96.0, PixelFormats.Bgr32, null, pixels, stride);
            bmp.Freeze(); return bmp;
        }
        finally
        {
            if (memDc != IntPtr.Zero && oldBmp != IntPtr.Zero) _ = Win32Interop.SelectObject(memDc, oldBmp);
            if (hBmp != IntPtr.Zero) _ = Win32Interop.DeleteObject(hBmp);
            if (memDc != IntPtr.Zero) _ = Win32Interop.DeleteDC(memDc);
            if (screenDc != IntPtr.Zero) _ = Win32Interop.ReleaseDC(IntPtr.Zero, screenDc);
        }
    }
}

public sealed record ScreenshotCaptureResult(bool Cancelled, bool Ok, string Message, string? FilePath, int Width, int Height, bool CopiedToClipboard, CaptureContextInput? Context);

public sealed class ScreenshotService(ControlCenterStore store, IScreenSnapshotProvider? snapshotProvider = null, WindowContextService? windowContextService = null)
{
    private readonly ControlCenterStore _store = store ?? throw new ArgumentNullException(nameof(store));
    private readonly IScreenSnapshotProvider _provider = snapshotProvider ?? new GdiScreenSnapshotProvider();
    private readonly WindowContextService _winCtx = windowContextService ?? new WindowContextService();

    private static ScreenshotCaptureResult Fail(string msg, bool cancelled = false) => new(cancelled, false, msg, null, 0, 0, false, null);

    public async Task<ScreenshotCaptureResult> CaptureFullscreenAsync()
    {
        try { return await SaveAndCopyAsync(_provider.CaptureBounds(_provider.GetActiveMonitorBounds()), _winCtx.CaptureForegroundContext()); }
        catch (Exception ex) { return Fail($"全屏截屏失败：{ex.Message}"); }
    }

    public Task<ScreenshotCaptureResult> CaptureRegionAsync() => CaptureInteractiveAsync(OverlayCaptureMode.Region, "选区");
    public Task<ScreenshotCaptureResult> CaptureWindowAsync() => CaptureInteractiveAsync(OverlayCaptureMode.Window, "窗口");

    private async Task<ScreenshotCaptureResult> CaptureInteractiveAsync(OverlayCaptureMode mode, string label)
    {
        try
        {
            var windows = _winCtx.EnumerateVisibleWindows();
            var virt = _provider.GetVirtualScreenBounds();
            var full = _provider.CaptureBounds(virt);
            var sel = ShowOverlay(mode, full, virt, mode == OverlayCaptureMode.Window ? windows : []);
            if (sel is null) return Fail($"已取消{label}截屏", cancelled: true);
            var cropped = CropBitmap(full, virt, sel.GlobalPhysicalBounds);
            var win = mode == OverlayCaptureMode.Window ? sel.SelectedWindow : WindowContextService.MatchBestWindowForRegion(sel.GlobalPhysicalBounds, windows);
            return await SaveAndCopyAsync(cropped, WindowContextService.ToCaptureContext(win));
        }
        catch (Exception ex) { return Fail($"{label}截屏失败：{ex.Message}"); }
    }

    public static BitmapSource CropBitmap(BitmapSource full, PixelRect virt, PixelRect target)
    {
        ArgumentNullException.ThrowIfNull(full);
        if (full.PixelWidth <= 0 || full.PixelHeight <= 0) throw new ArgumentException("屏幕底图尺寸无效", nameof(full));
        var clamped = target.ClampTo(virt);
        if (clamped.IsEmpty) throw new ArgumentException("裁剪区域与虚拟桌面无交集", nameof(target));
        int x = Math.Clamp(clamped.Left - virt.Left, 0, full.PixelWidth), y = Math.Clamp(clamped.Top - virt.Top, 0, full.PixelHeight);
        int w = Math.Clamp(clamped.Right - virt.Left, 0, full.PixelWidth) - x, h = Math.Clamp(clamped.Bottom - virt.Top, 0, full.PixelHeight) - y;
        if (w <= 0 || h <= 0) throw new ArgumentException("裁剪区域超出位图有效范围", nameof(target));
        var cropped = new CroppedBitmap(full, new Int32Rect(x, y, w, h)); cropped.Freeze(); return cropped;
    }

    public static byte[] EncodePngBytes(BitmapSource bmp)
    {
        ArgumentNullException.ThrowIfNull(bmp);
        var enc = new PngBitmapEncoder(); enc.Frames.Add(BitmapFrame.Create(bmp));
        using var ms = new MemoryStream(); enc.Save(ms); return ms.ToArray();
    }

    public static string GenerateUniqueFilePath(string dir, string baseName)
    {
        if (string.IsNullOrWhiteSpace(dir)) throw new ArgumentException("保存目录不能为空", nameof(dir));
        if (string.IsNullOrWhiteSpace(baseName)) throw new ArgumentException("文件名不能为空", nameof(baseName));
        string cand = Path.Combine(dir, baseName);
        if (!File.Exists(cand)) return cand;
        string stem = Path.GetFileNameWithoutExtension(baseName), ext = Path.GetExtension(baseName);
        for (int i = 1; ; i++) { string next = Path.Combine(dir, $"{stem}_{i}{ext}"); if (!File.Exists(next)) return next; }
    }

    public static bool CopyImageToClipboard(BitmapSource bmp, byte[] png)
    {
        if (bmp is null || png is null || png.Length == 0) return false;
        bool Write()
        {
            for (int i = 0; i < 3; i++)
            {
                try { using var s = new MemoryStream(png, false); var d = new DataObject(); d.SetData(DataFormats.Bitmap, bmp, true); d.SetData("PNG", s, false); Clipboard.SetDataObject(d, true); return true; }
                catch (COMException) when (i < 2) { Thread.Sleep(20); }
                catch { return false; }
            }
            return false;
        }
        if (Thread.CurrentThread.GetApartmentState() == ApartmentState.STA) return Write();
        var disp = Application.Current?.Dispatcher;
        return disp is not null && !disp.HasShutdownStarted && disp.Invoke(Write);
    }

    private async Task<ScreenshotCaptureResult> SaveAndCopyAsync(BitmapSource bmp, CaptureContextInput? ctx)
    {
        string dir = ResolveDir(_store.Config.ScreenshotDir); Directory.CreateDirectory(dir);
        string path = GenerateUniqueFilePath(dir, $"截屏_{DateTime.Now:yyyyMMdd_HHmmss}.png");
        byte[] png = EncodePngBytes(bmp);
        await File.WriteAllBytesAsync(path, png);
        bool copied = _store.Config.AutoCopyScreenshot && CopyImageToClipboard(bmp, png);
        return new(false, true, copied ? "截屏已保存并复制到剪贴板" : "截屏已保存", path, bmp.PixelWidth, bmp.PixelHeight, copied, ctx);
    }

    private static OverlaySelectionResult? ShowOverlay(OverlayCaptureMode mode, BitmapSource full, PixelRect virt, IReadOnlyList<WindowInfo> wins)
    {
        OverlaySelectionResult? Show() { var ov = new RegionOverlayWindow(mode, full, virt, wins); return ov.ShowDialog() == true ? ov.Result : null; }
        var disp = Application.Current?.Dispatcher;
        return disp is null || disp.CheckAccess() ? Show() : disp.Invoke(Show);
    }

    private static string ResolveDir(string? cfg)
    {
        if (!string.IsNullOrWhiteSpace(cfg))
        {
            string exp = Environment.ExpandEnvironmentVariables(cfg.Trim());
            return exp.StartsWith("~/") || exp.StartsWith("~\\") ? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), exp[2..]) : exp;
        }
        string pic = Environment.GetFolderPath(Environment.SpecialFolder.MyPictures);
        return Path.Combine(string.IsNullOrWhiteSpace(pic) ? Environment.GetFolderPath(Environment.SpecialFolder.UserProfile) : pic, "ControlForge");
    }
}
