using System.IO;
using System.Runtime.InteropServices;
using ControlForge.App.Bridge;

namespace ControlForge.App.Services;

/// <summary>
/// 物理像素坐标矩形（支持负坐标多屏布局，如左侧副屏 Left &lt; 0）。
/// </summary>
public readonly record struct PixelRect(int Left, int Top, int Width, int Height)
{
    public static PixelRect Empty => default;

    public int Right => Left + Math.Max(0, Width);

    public int Bottom => Top + Math.Max(0, Height);

    public bool IsEmpty => Width <= 0 || Height <= 0;

    public long Area => IsEmpty ? 0L : (long)Width * Height;

    public static PixelRect FromEdges(int left, int top, int right, int bottom)
    {
        return new PixelRect(left, top, Math.Max(0, right - left), Math.Max(0, bottom - top));
    }

    public bool Contains(int x, int y)
    {
        return !IsEmpty && x >= Left && x < Right && y >= Top && y < Bottom;
    }

    public PixelRect Intersect(PixelRect other)
    {
        if (IsEmpty || other.IsEmpty)
        {
            return Empty;
        }

        int l = Math.Max(Left, other.Left);
        int t = Math.Max(Top, other.Top);
        int r = Math.Min(Right, other.Right);
        int b = Math.Min(Bottom, other.Bottom);
        return r > l && b > t
            ? new PixelRect(l, t, r - l, b - t)
            : Empty;
    }

    public long IntersectionArea(PixelRect other)
    {
        return Intersect(other).Area;
    }

    public PixelRect ClampTo(PixelRect bounds)
    {
        return Intersect(bounds);
    }
}

/// <summary>
/// Win32 顶层可见窗口元数据（含去阴影后的真实外框与 Z-order 顺序）。
/// </summary>
public sealed record WindowInfo(
    IntPtr Hwnd,
    string ProcessName,
    string WindowTitle,
    PixelRect Bounds,
    int ZOrder);

/// <summary>
/// Win32 窗口上下文采集服务：枚举去阴影顶层窗口、采集前台上下文与纯函数命中匹配。
/// </summary>
public sealed class WindowContextService
{
    /// <summary>
    /// 按 Z-order 从顶层向下枚举可见顶层窗口，自动过滤自身进程、最小化、虚拟桌面挂起、工具窗及桌面壳。
    /// </summary>
    public IReadOnlyList<WindowInfo> EnumerateVisibleWindows(uint? excludeProcessId = null)
    {
        uint effectiveExcludePid = excludeProcessId ?? Win32Interop.GetCurrentProcessId();
        var results = new List<WindowInfo>();
        int zOrder = 0;

        Win32Interop.EnumWindows((hwnd, lParam) =>
        {
            if (hwnd == IntPtr.Zero || !Win32Interop.IsWindowVisible(hwnd) || Win32Interop.IsIconic(hwnd))
            {
                return true;
            }

            Win32Interop.GetWindowThreadProcessId(hwnd, out uint pid);
            if (effectiveExcludePid != 0 && pid == effectiveExcludePid)
            {
                return true;
            }

            if (IsWindowCloaked(hwnd))
            {
                return true;
            }

            long exStyle = Win32Interop.GetWindowExStyle(hwnd);
            if ((exStyle & Win32Interop.WS_EX_TOOLWINDOW) != 0)
            {
                return true;
            }

            string className = GetWindowClassName(hwnd);
            if (string.Equals(className, "Progman", StringComparison.OrdinalIgnoreCase)
                || string.Equals(className, "WorkerW", StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }

            PixelRect bounds = GetActualWindowBounds(hwnd);
            if (bounds.IsEmpty)
            {
                return true;
            }

            string title = GetWindowTitle(hwnd);
            string processName = ResolveProcessName(pid);
            if (string.IsNullOrWhiteSpace(processName) && string.IsNullOrWhiteSpace(title))
            {
                return true;
            }

            results.Add(new WindowInfo(hwnd, processName, title, bounds, zOrder++));
            return true;
        }, IntPtr.Zero);

        return results;
    }

    /// <summary>
    /// 提取当前前台窗口上下文（进程短名 + 窗口标题）；若前台为空或仍为自身进程，回退至首个非自身可见窗口。
    /// </summary>
    public CaptureContextInput? CaptureForegroundContext()
    {
        uint selfPid = Win32Interop.GetCurrentProcessId();
        IntPtr fgHwnd = Win32Interop.GetForegroundWindow();

        if (fgHwnd != IntPtr.Zero)
        {
            _ = Win32Interop.GetWindowThreadProcessId(fgHwnd, out uint fgPid);
            if (fgPid != 0 && fgPid != selfPid)
            {
                string className = GetWindowClassName(fgHwnd);
                if (!string.Equals(className, "Progman", StringComparison.OrdinalIgnoreCase)
                    && !string.Equals(className, "WorkerW", StringComparison.OrdinalIgnoreCase))
                {
                    string procName = ResolveProcessName(fgPid);
                    string title = GetWindowTitle(fgHwnd);
                    if (!string.IsNullOrWhiteSpace(procName) || !string.IsNullOrWhiteSpace(title))
                    {
                        return new CaptureContextInput
                        {
                            AppName = string.IsNullOrWhiteSpace(procName) ? null : procName,
                            WindowTitle = string.IsNullOrWhiteSpace(title) ? null : title
                        };
                    }
                }
            }
        }

        IReadOnlyList<WindowInfo> visible = EnumerateVisibleWindows(selfPid);
        return visible.Count > 0 ? ToCaptureContext(visible[0]) : null;
    }

    /// <summary>
    /// 纯函数：按与选区重叠面积最大者匹配窗口（面积平手时取 Z-order 靠前者）。
    /// </summary>
    public static WindowInfo? MatchBestWindowForRegion(PixelRect region, IReadOnlyList<WindowInfo> windows)
    {
        if (region.IsEmpty || windows.Count == 0)
        {
            return null;
        }

        WindowInfo? best = null;
        long bestOverlap = 0;

        foreach (WindowInfo window in windows)
        {
            long overlap = region.IntersectionArea(window.Bounds);
            if (overlap <= 0)
            {
                continue;
            }

            if (best is null
                || overlap > bestOverlap
                || (overlap == bestOverlap && window.ZOrder < best.ZOrder))
            {
                best = window;
                bestOverlap = overlap;
            }
        }

        return best;
    }

    /// <summary>
    /// 纯函数：按 Z-order 返回首个包含物理坐标点 (x, y) 的窗口。
    /// </summary>
    public static WindowInfo? HitTestWindowAtPoint(int x, int y, IReadOnlyList<WindowInfo> windows)
    {
        if (windows.Count == 0)
        {
            return null;
        }

        WindowInfo? hit = null;
        foreach (WindowInfo window in windows)
        {
            if (!window.Bounds.Contains(x, y))
            {
                continue;
            }

            if (hit is null || window.ZOrder < hit.ZOrder)
            {
                hit = window;
            }
        }

        return hit;
    }

    /// <summary>
    /// 将 WindowInfo 转换为供 Rust 分析引擎使用的 CaptureContextInput。
    /// </summary>
    public static CaptureContextInput? ToCaptureContext(WindowInfo? window)
    {
        if (window is null)
        {
            return null;
        }

        string? app = string.IsNullOrWhiteSpace(window.ProcessName) ? null : window.ProcessName.Trim();
        string? title = string.IsNullOrWhiteSpace(window.WindowTitle) ? null : window.WindowTitle.Trim();
        if (app is null && title is null)
        {
            return null;
        }

        return new CaptureContextInput
        {
            AppName = app,
            WindowTitle = title
        };
    }

    private static bool IsWindowCloaked(IntPtr hwnd)
    {
        int hr = Win32Interop.DwmGetWindowAttribute(
            hwnd,
            Win32Interop.DWMWA_CLOAKED,
            out int cloaked,
            sizeof(int));
        return hr == 0 && cloaked != 0;
    }

    private static PixelRect GetActualWindowBounds(IntPtr hwnd)
    {
        int hr = Win32Interop.DwmGetWindowAttribute(
            hwnd,
            Win32Interop.DWMWA_EXTENDED_FRAME_BOUNDS,
            out Win32Interop.RECT rect,
            Marshal.SizeOf<Win32Interop.RECT>());

        if (hr != 0)
        {
            if (!Win32Interop.GetWindowRect(hwnd, out rect))
            {
                return PixelRect.Empty;
            }
        }

        return PixelRect.FromEdges(rect.Left, rect.Top, rect.Right, rect.Bottom);
    }

    private static string GetWindowTitle(IntPtr hwnd)
    {
        int len = Win32Interop.GetWindowTextLengthW(hwnd);
        if (len <= 0)
        {
            return string.Empty;
        }

        var buffer = new char[len + 1];
        int copied = Win32Interop.GetWindowTextW(hwnd, buffer, buffer.Length);
        return copied > 0 ? new string(buffer, 0, copied).Trim() : string.Empty;
    }

    private static string GetWindowClassName(IntPtr hwnd)
    {
        var buffer = new char[256];
        int copied = Win32Interop.GetClassNameW(hwnd, buffer, buffer.Length);
        return copied > 0 ? new string(buffer, 0, copied) : string.Empty;
    }

    private static string ResolveProcessName(uint processId)
    {
        if (processId == 0)
        {
            return string.Empty;
        }

        IntPtr hProcess = Win32Interop.OpenProcess(
            Win32Interop.PROCESS_QUERY_LIMITED_INFORMATION,
            false,
            processId);
        if (hProcess == IntPtr.Zero)
        {
            return string.Empty;
        }

        try
        {
            var buffer = new char[1024];
            int size = buffer.Length;
            if (!Win32Interop.QueryFullProcessImageNameW(hProcess, 0, buffer, ref size) || size <= 0)
            {
                return string.Empty;
            }

            string fullPath = new(buffer, 0, size);
            return Path.GetFileName(fullPath);
        }
        finally
        {
            Win32Interop.CloseHandle(hProcess);
        }
    }
}

/// <summary>
/// 录屏 2.5s 纯内存窗口上下文采样器（空闲零线程），停录时按频次投票选出主应用与主窗口标题。
/// </summary>
public sealed class RecordingContextSampler
{
    private readonly object _sync = new();
    private readonly List<SampleEntry> _samples = [];

    private sealed record SampleEntry(string AppName, string WindowTitle);

    public void Reset()
    {
        lock (_sync)
        {
            _samples.Clear();
        }
    }

    public void RecordSample(CaptureContextInput? context)
    {
        if (context is null)
        {
            return;
        }

        string app = context.AppName?.Trim() ?? string.Empty;
        string title = context.WindowTitle?.Trim() ?? string.Empty;
        if (string.IsNullOrEmpty(app) && string.IsNullOrEmpty(title))
        {
            return;
        }

        lock (_sync)
        {
            _samples.Add(new SampleEntry(app, title));
        }
    }

    public CaptureContextInput? ResolveDominantContext()
    {
        lock (_sync)
        {
            if (_samples.Count == 0)
            {
                return null;
            }

            // 先按非空应用名频次投票选出主应用（同票取首次出现者）
            var appCounts = new Dictionary<string, (int Count, int FirstIndex, string Canonical)>(
                StringComparer.OrdinalIgnoreCase);

            for (int i = 0; i < _samples.Count; i++)
            {
                string app = _samples[i].AppName;
                if (string.IsNullOrEmpty(app))
                {
                    continue;
                }

                if (appCounts.TryGetValue(app, out (int Count, int FirstIndex, string Canonical) existing))
                {
                    appCounts[app] = (existing.Count + 1, existing.FirstIndex, existing.Canonical);
                }
                else
                {
                    appCounts[app] = (1, i, app);
                }
            }

            string? dominantApp = null;
            if (appCounts.Count > 0)
            {
                dominantApp = appCounts.Values
                    .OrderByDescending(v => v.Count)
                    .ThenBy(v => v.FirstIndex)
                    .First()
                    .Canonical;
            }

            // 在主应用范围内按窗口标题频次投票；若无应用名或该应用无标题，则在全体样本标题中投票
            string? dominantTitle = PickTopTitle(_samples
                .Select((s, idx) => (Sample: s, Index: idx))
                .Where(x => dominantApp is null || string.Equals(x.Sample.AppName, dominantApp, StringComparison.OrdinalIgnoreCase)));

            if (dominantTitle is null && dominantApp is not null)
            {
                dominantTitle = PickTopTitle(_samples.Select((s, idx) => (Sample: s, Index: idx)));
            }

            if (dominantApp is null && dominantTitle is null)
            {
                return null;
            }

            return new CaptureContextInput
            {
                AppName = dominantApp,
                WindowTitle = dominantTitle
            };
        }
    }

    private static string? PickTopTitle(IEnumerable<(SampleEntry Sample, int Index)> candidates)
    {
        var titleCounts = new Dictionary<string, (int Count, int FirstIndex)>(StringComparer.Ordinal);
        foreach ((SampleEntry sample, int idx) in candidates)
        {
            if (string.IsNullOrEmpty(sample.WindowTitle))
            {
                continue;
            }

            if (titleCounts.TryGetValue(sample.WindowTitle, out (int Count, int FirstIndex) existing))
            {
                titleCounts[sample.WindowTitle] = (existing.Count + 1, existing.FirstIndex);
            }
            else
            {
                titleCounts[sample.WindowTitle] = (1, idx);
            }
        }

        if (titleCounts.Count == 0)
        {
            return null;
        }

        return titleCounts
            .OrderByDescending(kv => kv.Value.Count)
            .ThenBy(kv => kv.Value.FirstIndex)
            .First()
            .Key;
    }
}
