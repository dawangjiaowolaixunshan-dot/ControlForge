using System.IO;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using ControlForge.App.Bridge;
using ControlForge.App.Services;
using Xunit;

namespace ControlForge.Core.Tests;

public sealed class ScreenshotAndContextTests
{
    [Fact]
    public void PixelRect_HandlesNegativeSecondaryDisplayIntersectionAndClamping()
    {
        var leftMonitor = new PixelRect(-1920, 0, 1920, 1080);
        var virtualScreen = new PixelRect(-1920, 0, 4480, 1440);

        Assert.Equal(0, leftMonitor.Right);
        Assert.Equal(1080, leftMonitor.Bottom);
        Assert.False(leftMonitor.IsEmpty);

        Assert.True(leftMonitor.Contains(-1920, 0));
        Assert.True(leftMonitor.Contains(-1, 1079));
        Assert.False(leftMonitor.Contains(0, 500));
        Assert.False(leftMonitor.Contains(-1920, 1080));

        // 跨越副屏与超出左/上边界的矩形
        var overflowRegion = new PixelRect(-2100, -100, 500, 400);
        PixelRect clamped = overflowRegion.ClampTo(virtualScreen);
        Assert.Equal(new PixelRect(-1920, 0, 320, 300), clamped);
        Assert.Equal(320L * 300L, overflowRegion.IntersectionArea(leftMonitor));

        // 无交集矩形
        var disjoint = new PixelRect(100, 100, 200, 200);
        Assert.True(leftMonitor.Intersect(disjoint).IsEmpty);
        Assert.Equal(0L, leftMonitor.IntersectionArea(disjoint));
    }

    [Fact]
    public void MatchBestWindowForRegion_And_HitTestWindowAtPoint_RespectOverlapAreaAndZOrder()
    {
        var windows = new List<WindowInfo>
        {
            new(new IntPtr(101), "Code.exe", "ControlForge - VS Code", new PixelRect(-1600, 100, 1000, 700), ZOrder: 0),
            new(new IntPtr(102), "chrome.exe", "设计方案文档 - Chrome", new PixelRect(-1500, 150, 1200, 800), ZOrder: 1),
            new(new IntPtr(103), "WeChat.exe", "微信", new PixelRect(100, 100, 600, 500), ZOrder: 2)
        };

        // 区域主要落在 chrome 独占右侧区域，重叠面积 chrome 更大
        var regionPreferChrome = new PixelRect(-900, 200, 600, 600);
        WindowInfo? bestChrome = WindowContextService.MatchBestWindowForRegion(regionPreferChrome, windows);
        Assert.NotNull(bestChrome);
        Assert.Equal("chrome.exe", bestChrome!.ProcessName);

        // 平手场景：两个窗口与选区重叠面积完全相同，应取 ZOrder 靠前（较小）的窗口
        var tiedWindows = new List<WindowInfo>
        {
            new(new IntPtr(201), "rear.exe", "后层窗口", new PixelRect(0, 0, 500, 500), ZOrder: 5),
            new(new IntPtr(202), "front.exe", "前层窗口", new PixelRect(0, 0, 500, 500), ZOrder: 1)
        };
        WindowInfo? tiedBest = WindowContextService.MatchBestWindowForRegion(new PixelRect(100, 100, 200, 200), tiedWindows);
        Assert.NotNull(tiedBest);
        Assert.Equal("front.exe", tiedBest!.ProcessName);

        // HitTest 在重叠点 (-1400, 200) 应返回 ZOrder 靠前的 Code.exe
        WindowInfo? hitOverlap = WindowContextService.HitTestWindowAtPoint(-1400, 200, windows);
        Assert.NotNull(hitOverlap);
        Assert.Equal("Code.exe", hitOverlap!.ProcessName);

        // HitTest 在仅 chrome 覆盖的点 (-400, 400) 应返回 chrome.exe
        WindowInfo? hitChromeOnly = WindowContextService.HitTestWindowAtPoint(-400, 400, windows);
        Assert.NotNull(hitChromeOnly);
        Assert.Equal("chrome.exe", hitChromeOnly!.ProcessName);

        // 未命中任何窗口
        Assert.Null(WindowContextService.HitTestWindowAtPoint(2000, 2000, windows));
    }

    [Fact]
    public void RecordingContextSampler_VotesDominantAppAndWindowTitle()
    {
        var sampler = new RecordingContextSampler();
        Assert.Null(sampler.ResolveDominantContext());

        sampler.RecordSample(null);
        sampler.RecordSample(new CaptureContextInput { AppName = "chrome.exe", WindowTitle = "文档 A" });
        sampler.RecordSample(new CaptureContextInput { AppName = "Code.exe", WindowTitle = "ScreenshotService.cs" });
        sampler.RecordSample(new CaptureContextInput { AppName = "Code.exe", WindowTitle = "WindowContextService.cs" });
        sampler.RecordSample(new CaptureContextInput { AppName = "Code.exe", WindowTitle = "ScreenshotService.cs" });
        sampler.RecordSample(new CaptureContextInput { AppName = "chrome.exe", WindowTitle = "文档 A" });

        CaptureContextInput? dominant = sampler.ResolveDominantContext();
        Assert.NotNull(dominant);
        Assert.Equal("Code.exe", dominant!.AppName);
        Assert.Equal("ScreenshotService.cs", dominant.WindowTitle);

        sampler.Reset();
        Assert.Null(sampler.ResolveDominantContext());
    }

    [Fact]
    public void GenerateUniqueFilePath_AppendsIncrementingSuffixWhenFileExists()
    {
        string tempDir = Path.Combine(Path.GetTempPath(), $"cf_m3_unique_{Guid.NewGuid():N}");
        Directory.CreateDirectory(tempDir);

        try
        {
            string baseName = "截屏_20261207_150000.png";
            string first = ScreenshotService.GenerateUniqueFilePath(tempDir, baseName);
            Assert.Equal(Path.Combine(tempDir, baseName), first);

            File.WriteAllBytes(first, new byte[] { 1, 2, 3 });
            string second = ScreenshotService.GenerateUniqueFilePath(tempDir, baseName);
            Assert.Equal(Path.Combine(tempDir, "截屏_20261207_150000_1.png"), second);

            File.WriteAllBytes(second, new byte[] { 4, 5, 6 });
            string third = ScreenshotService.GenerateUniqueFilePath(tempDir, baseName);
            Assert.Equal(Path.Combine(tempDir, "截屏_20261207_150000_2.png"), third);
        }
        finally
        {
            if (Directory.Exists(tempDir))
            {
                Directory.Delete(tempDir, recursive: true);
            }
        }
    }

    [Fact]
    public void CropBitmap_And_EncodePngBytes_SupportsNegativeMonitorCoordinatesAndValidPngHeader()
    {
        const int fullWidth = 3840;
        const int fullHeight = 1080;
        const int stride = fullWidth * 4;
        var virtualBounds = new PixelRect(-1920, 0, fullWidth, fullHeight);

        // 左半副屏 (-1920..0) 填充纯蓝 BGRA=(255, 0, 0, 255)，右半主屏 (0..1920) 填充纯绿 BGRA=(0, 255, 0, 255)
        var pixels = new byte[stride * fullHeight];
        for (int y = 0; y < fullHeight; y++)
        {
            int rowOffset = y * stride;
            for (int x = 0; x < fullWidth; x++)
            {
                int idx = rowOffset + x * 4;
                if (x < 1920)
                {
                    pixels[idx] = 0xFF;     // B
                    pixels[idx + 1] = 0x00; // G
                    pixels[idx + 2] = 0x00; // R
                    pixels[idx + 3] = 0xFF;
                }
                else
                {
                    pixels[idx] = 0x00;     // B
                    pixels[idx + 1] = 0xFF; // G
                    pixels[idx + 2] = 0x00; // R
                    pixels[idx + 3] = 0xFF;
                }
            }
        }

        BitmapSource fullBitmap = BitmapSource.Create(
            fullWidth,
            fullHeight,
            96.0,
            96.0,
            PixelFormats.Bgr32,
            null,
            pixels,
            stride);
        fullBitmap.Freeze();

        // 1. 纯负坐标副屏区域裁剪
        var secondaryRegion = new PixelRect(-1800, 120, 640, 480);
        BitmapSource croppedSecondary = ScreenshotService.CropBitmap(fullBitmap, virtualBounds, secondaryRegion);
        Assert.Equal(640, croppedSecondary.PixelWidth);
        Assert.Equal(480, croppedSecondary.PixelHeight);

        var probe = new byte[4];
        croppedSecondary.CopyPixels(new System.Windows.Int32Rect(0, 0, 1, 1), probe, 4, 0);
        Assert.Equal(0xFF, probe[0]); // 蓝色通道 B = 255
        Assert.Equal(0x00, probe[1]); // G = 0

        // 2. 越界负坐标钳制裁剪 (-2000, -50, 300, 200) -> (-1920, 0, 220, 150)
        var overflowRegion = new PixelRect(-2000, -50, 300, 200);
        BitmapSource croppedClamped = ScreenshotService.CropBitmap(fullBitmap, virtualBounds, overflowRegion);
        Assert.Equal(220, croppedClamped.PixelWidth);
        Assert.Equal(150, croppedClamped.PixelHeight);

        // 3. PNG 编码输出校验标准 PNG 魔数 89 50 4E 47 0D 0A 1A 0A
        byte[] pngBytes = ScreenshotService.EncodePngBytes(croppedSecondary);
        Assert.True(pngBytes.Length > 8);
        Assert.Equal(new byte[] { 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A }, pngBytes[..8]);
    }
}
