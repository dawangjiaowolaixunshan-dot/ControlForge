using System.IO;
using System.Runtime.InteropServices;
using ControlForge.App.Bridge;

namespace ControlForge.App.Services;

public readonly record struct PixelRect(int Left, int Top, int Width, int Height)
{
    public static PixelRect Empty => default;
    public int Right => Left + Math.Max(0, Width);
    public int Bottom => Top + Math.Max(0, Height);
    public bool IsEmpty => Width <= 0 || Height <= 0;
    public long Area => IsEmpty ? 0L : (long)Width * Height;
    public static PixelRect FromEdges(int l, int t, int r, int b) => new(l, t, Math.Max(0, r - l), Math.Max(0, b - t));
    public bool Contains(int x, int y) => !IsEmpty && x >= Left && x < Right && y >= Top && y < Bottom;
    public PixelRect Intersect(PixelRect o)
    {
        if (IsEmpty || o.IsEmpty) return Empty;
        int l = Math.Max(Left, o.Left), t = Math.Max(Top, o.Top), r = Math.Min(Right, o.Right), b = Math.Min(Bottom, o.Bottom);
        return r > l && b > t ? new(l, t, r - l, b - t) : Empty;
    }
    public long IntersectionArea(PixelRect o) => Intersect(o).Area;
    public PixelRect ClampTo(PixelRect bounds) => Intersect(bounds);
}

public sealed record WindowInfo(IntPtr Hwnd, string ProcessName, string WindowTitle, PixelRect Bounds, int ZOrder);

public sealed class WindowContextService
{
    public IReadOnlyList<WindowInfo> EnumerateVisibleWindows(uint? excludeProcessId = null)
    {
        uint exPid = excludeProcessId ?? Win32Interop.GetCurrentProcessId();
        var results = new List<WindowInfo>();
        int z = 0;
        Win32Interop.EnumWindows((hwnd, _) =>
        {
            if (hwnd == IntPtr.Zero || !Win32Interop.IsWindowVisible(hwnd) || Win32Interop.IsIconic(hwnd)) return true;
            Win32Interop.GetWindowThreadProcessId(hwnd, out uint pid);
            if ((exPid != 0 && pid == exPid) || IsCloaked(hwnd) || (Win32Interop.GetWindowExStyle(hwnd) & Win32Interop.WS_EX_TOOLWINDOW) != 0) return true;
            string cls = ClassName(hwnd);
            if (cls.Equals("Progman", StringComparison.OrdinalIgnoreCase) || cls.Equals("WorkerW", StringComparison.OrdinalIgnoreCase)) return true;
            var bounds = ActualBounds(hwnd);
            if (bounds.IsEmpty) return true;
            string title = Title(hwnd), proc = ProcessName(pid);
            if (!string.IsNullOrWhiteSpace(proc) || !string.IsNullOrWhiteSpace(title)) results.Add(new(hwnd, proc, title, bounds, z++));
            return true;
        }, IntPtr.Zero);
        return results;
    }

    public CaptureContextInput? CaptureForegroundContext()
    {
        uint selfPid = Win32Interop.GetCurrentProcessId();
        IntPtr fg = Win32Interop.GetForegroundWindow();
        if (fg != IntPtr.Zero)
        {
            _ = Win32Interop.GetWindowThreadProcessId(fg, out uint pid);
            string cls = ClassName(fg);
            if (pid != 0 && pid != selfPid && !cls.Equals("Progman", StringComparison.OrdinalIgnoreCase) && !cls.Equals("WorkerW", StringComparison.OrdinalIgnoreCase))
            {
                string proc = ProcessName(pid), title = Title(fg);
                if (!string.IsNullOrWhiteSpace(proc) || !string.IsNullOrWhiteSpace(title))
                    return new CaptureContextInput { AppName = string.IsNullOrWhiteSpace(proc) ? null : proc, WindowTitle = string.IsNullOrWhiteSpace(title) ? null : title };
            }
        }
        var visible = EnumerateVisibleWindows(selfPid);
        return visible.Count > 0 ? ToCaptureContext(visible[0]) : null;
    }

    public static WindowInfo? MatchBestWindowForRegion(PixelRect region, IReadOnlyList<WindowInfo> windows)
    {
        if (region.IsEmpty || windows.Count == 0) return null;
        WindowInfo? best = null; long bestArea = 0;
        foreach (var w in windows)
        {
            long area = region.IntersectionArea(w.Bounds);
            if (area > 0 && (best is null || area > bestArea || (area == bestArea && w.ZOrder < best.ZOrder))) { best = w; bestArea = area; }
        }
        return best;
    }

    public static WindowInfo? HitTestWindowAtPoint(int x, int y, IReadOnlyList<WindowInfo> windows)
        => windows.Where(w => w.Bounds.Contains(x, y)).OrderBy(w => w.ZOrder).FirstOrDefault();

    public static CaptureContextInput? ToCaptureContext(WindowInfo? w)
    {
        if (w is null) return null;
        string? app = string.IsNullOrWhiteSpace(w.ProcessName) ? null : w.ProcessName.Trim();
        string? title = string.IsNullOrWhiteSpace(w.WindowTitle) ? null : w.WindowTitle.Trim();
        return app is null && title is null ? null : new CaptureContextInput { AppName = app, WindowTitle = title };
    }

    private static bool IsCloaked(IntPtr h) => Win32Interop.DwmGetWindowAttribute(h, Win32Interop.DWMWA_CLOAKED, out int c, sizeof(int)) == 0 && c != 0;
    private static PixelRect ActualBounds(IntPtr h)
    {
        if (Win32Interop.DwmGetWindowAttribute(h, Win32Interop.DWMWA_EXTENDED_FRAME_BOUNDS, out Win32Interop.RECT r, Marshal.SizeOf<Win32Interop.RECT>()) != 0
            && !Win32Interop.GetWindowRect(h, out r)) return PixelRect.Empty;
        return PixelRect.FromEdges(r.Left, r.Top, r.Right, r.Bottom);
    }
    private static string Title(IntPtr h)
    {
        int len = Win32Interop.GetWindowTextLengthW(h);
        if (len <= 0) return string.Empty;
        var buf = new char[len + 1];
        int n = Win32Interop.GetWindowTextW(h, buf, buf.Length);
        return n > 0 ? new string(buf, 0, n).Trim() : string.Empty;
    }
    private static string ClassName(IntPtr h) { var buf = new char[256]; int n = Win32Interop.GetClassNameW(h, buf, buf.Length); return n > 0 ? new string(buf, 0, n) : string.Empty; }
    private static string ProcessName(uint pid)
    {
        if (pid == 0) return string.Empty;
        IntPtr hp = Win32Interop.OpenProcess(Win32Interop.PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
        if (hp == IntPtr.Zero) return string.Empty;
        try { var buf = new char[1024]; int sz = buf.Length; return Win32Interop.QueryFullProcessImageNameW(hp, 0, buf, ref sz) && sz > 0 ? Path.GetFileName(new string(buf, 0, sz)) : string.Empty; }
        finally { Win32Interop.CloseHandle(hp); }
    }
}

public sealed class RecordingContextSampler
{
    private readonly object _sync = new();
    private readonly List<(string App, string Title)> _samples = [];

    public void Reset() { lock (_sync) _samples.Clear(); }
    public void RecordSample(CaptureContextInput? ctx)
    {
        if (ctx is null) return;
        string app = ctx.AppName?.Trim() ?? string.Empty, title = ctx.WindowTitle?.Trim() ?? string.Empty;
        if (app.Length > 0 || title.Length > 0) lock (_sync) _samples.Add((app, title));
    }

    public CaptureContextInput? ResolveDominantContext()
    {
        lock (_sync)
        {
            if (_samples.Count == 0) return null;
            string? app = _samples.Select((s, i) => (s.App, i)).Where(x => x.App.Length > 0)
                .GroupBy(x => x.App, StringComparer.OrdinalIgnoreCase)
                .OrderByDescending(g => g.Count()).ThenBy(g => g.Min(x => x.i)).Select(g => g.First().App).FirstOrDefault();
            static string? PickTitle(IEnumerable<(string Title, int Idx)> src) => src.Where(x => x.Title.Length > 0)
                .GroupBy(x => x.Title, StringComparer.Ordinal)
                .OrderByDescending(g => g.Count()).ThenBy(g => g.Min(x => x.Idx)).Select(g => g.Key).FirstOrDefault();
            string? title = PickTitle(_samples.Select((s, i) => (s.App, s.Title, i)).Where(x => app is null || x.App.Equals(app, StringComparison.OrdinalIgnoreCase)).Select(x => (x.Title, x.i)))
                ?? (app is not null ? PickTitle(_samples.Select((s, i) => (s.Title, i))) : null);
            return app is null && title is null ? null : new CaptureContextInput { AppName = app, WindowTitle = title };
        }
    }
}
