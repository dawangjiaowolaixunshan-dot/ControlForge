using System.IO;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using ControlForge.App.Bridge;

namespace ControlForge.App.Services;

public enum WindowsRedactionStyle
{
    Mosaic,
    Blackout
}

/// <summary>纯 WPF 坐标级像素脱敏引擎（零第三方依赖，精准对齐 Rust 左下角归一化坐标）。</summary>
public static class ImageRedactionService
{
    private const byte BlackoutB = 0x20;
    private const byte BlackoutG = 0x18;
    private const byte BlackoutR = 0x14;
    private const byte BlackoutA = 0xFF;

    /// <summary>
    /// 将 Rust 返回的左下角归一化敏感框转换为顶原点像素矩形（用于 BGRA32 缓冲与 WPF Canvas 对齐）。
    /// </summary>
    public static (int X, int Y, int Width, int Height) ToTopLeftPixelRect(SensitiveBox box, int imageWidth, int imageHeight)
    {
        if (box is null || imageWidth <= 0 || imageHeight <= 0)
            return (0, 0, 0, 0);
        if (!double.IsFinite(box.X) || !double.IsFinite(box.Y) || !double.IsFinite(box.W) || !double.IsFinite(box.H))
            return (0, 0, 0, 0);
        if (box.W <= 0.0 || box.H <= 0.0)
            return (0, 0, 0, 0);

        // Rust 端敏感框以左下角为原点 (y=0 在底边, y+h 在顶边)，需镜像翻转到顶原点像素坐标
        double leftNorm = box.X;
        double rightNorm = box.X + box.W;
        double topNorm = 1.0 - (box.Y + box.H);
        double bottomNorm = 1.0 - box.Y;

        int x0 = Math.Clamp((int)Math.Floor(leftNorm * imageWidth + 1e-9), 0, imageWidth);
        int x1 = Math.Clamp((int)Math.Ceiling(rightNorm * imageWidth - 1e-9), 0, imageWidth);
        int y0 = Math.Clamp((int)Math.Floor(topNorm * imageHeight + 1e-9), 0, imageHeight);
        int y1 = Math.Clamp((int)Math.Ceiling(bottomNorm * imageHeight - 1e-9), 0, imageHeight);

        if (x1 <= x0 || y1 <= y0)
            return (0, 0, 0, 0);

        return (x0, y0, x1 - x0, y1 - y0);
    }

    /// <summary>
    /// 对 BGRA32 顶原点像素缓冲区执行就地脱敏；框外像素 100% 原样保留。
    /// </summary>
    public static void ApplyRedactionToBgra32(
        byte[] pixels,
        int width,
        int height,
        int stride,
        IReadOnlyList<SensitiveBox> boxes,
        WindowsRedactionStyle style,
        int blockSize = 14)
    {
        if (pixels is null || boxes is null || boxes.Count == 0) return;
        if (width <= 0 || height <= 0 || stride < width * 4) return;
        long requiredBytes = (long)(height - 1) * stride + (long)width * 4;
        if (pixels.Length < requiredBytes) return;

        int effBlock = Math.Max(2, blockSize);

        foreach (SensitiveBox box in boxes)
        {
            (int rx, int ry, int rw, int rh) = ToTopLeftPixelRect(box, width, height);
            if (rw <= 0 || rh <= 0) continue;

            int xEnd = rx + rw;
            int yEnd = ry + rh;

            if (style == WindowsRedactionStyle.Blackout)
            {
                for (int y = ry; y < yEnd; y++)
                {
                    int rowOffset = y * stride;
                    for (int x = rx; x < xEnd; x++)
                    {
                        int idx = rowOffset + x * 4;
                        pixels[idx] = BlackoutB;
                        pixels[idx + 1] = BlackoutG;
                        pixels[idx + 2] = BlackoutR;
                        pixels[idx + 3] = BlackoutA;
                    }
                }
                continue;
            }

            // 确定性 blockSize × blockSize 均值块马赛克填充
            for (int by = ry; by < yEnd; by += effBlock)
            {
                int cellYEnd = Math.Min(by + effBlock, yEnd);
                for (int bx = rx; bx < xEnd; bx += effBlock)
                {
                    int cellXEnd = Math.Min(bx + effBlock, xEnd);
                    long sumB = 0, sumG = 0, sumR = 0, sumA = 0;
                    int count = 0;

                    for (int y = by; y < cellYEnd; y++)
                    {
                        int rowOffset = y * stride;
                        for (int x = bx; x < cellXEnd; x++)
                        {
                            int idx = rowOffset + x * 4;
                            sumB += pixels[idx];
                            sumG += pixels[idx + 1];
                            sumR += pixels[idx + 2];
                            sumA += pixels[idx + 3];
                            count++;
                        }
                    }

                    if (count <= 0) continue;

                    byte avgB = (byte)(sumB / count);
                    byte avgG = (byte)(sumG / count);
                    byte avgR = (byte)(sumR / count);
                    byte avgA = (byte)(sumA / count);

                    for (int y = by; y < cellYEnd; y++)
                    {
                        int rowOffset = y * stride;
                        for (int x = bx; x < cellXEnd; x++)
                        {
                            int idx = rowOffset + x * 4;
                            pixels[idx] = avgB;
                            pixels[idx + 1] = avgG;
                            pixels[idx + 2] = avgR;
                            pixels[idx + 3] = avgA;
                        }
                    }
                }
            }
        }
    }

    public static BitmapSource? LoadBitmapFromFile(string sourcePath)
    {
        if (string.IsNullOrWhiteSpace(sourcePath) || !File.Exists(sourcePath))
            return null;

        try
        {
            byte[] raw = File.ReadAllBytes(sourcePath);
            using var ms = new MemoryStream(raw, writable: false);
            var img = new BitmapImage();
            img.BeginInit();
            img.CacheOption = BitmapCacheOption.OnLoad;
            img.CreateOptions = BitmapCreateOptions.PreservePixelFormat;
            img.StreamSource = ms;
            img.EndInit();
            if (img.CanFreeze && !img.IsFrozen) img.Freeze();
            return img;
        }
        catch
        {
            return null;
        }
    }

    public static BitmapSource? RenderRedactedBitmap(
        BitmapSource source,
        IReadOnlyList<SensitiveBox> boxes,
        WindowsRedactionStyle style = WindowsRedactionStyle.Mosaic,
        int blockSize = 14)
    {
        if (source is null || source.PixelWidth <= 0 || source.PixelHeight <= 0)
            return null;

        BitmapSource bgraSource = source.Format == PixelFormats.Bgra32
            ? source
            : new FormatConvertedBitmap(source, PixelFormats.Bgra32, null, 0);
        if (bgraSource != source && bgraSource.CanFreeze && !bgraSource.IsFrozen)
            bgraSource.Freeze();

        int width = bgraSource.PixelWidth;
        int height = bgraSource.PixelHeight;
        int stride = checked(width * 4);
        var pixels = new byte[checked(stride * height)];
        bgraSource.CopyPixels(pixels, stride, 0);

        if (boxes is { Count: > 0 })
            ApplyRedactionToBgra32(pixels, width, height, stride, boxes, style, blockSize);

        double dpiX = bgraSource.DpiX > 0 ? bgraSource.DpiX : 96.0;
        double dpiY = bgraSource.DpiY > 0 ? bgraSource.DpiY : 96.0;
        var wb = new WriteableBitmap(width, height, dpiX, dpiY, PixelFormats.Bgra32, null);
        wb.WritePixels(new Int32Rect(0, 0, width, height), pixels, stride, 0);
        if (wb.CanFreeze && !wb.IsFrozen) wb.Freeze();
        return wb;
    }

    public static string? RenderRedactedCopy(
        string sourcePath,
        IReadOnlyList<SensitiveBox> boxes,
        WindowsRedactionStyle style = WindowsRedactionStyle.Mosaic,
        string? outputPath = null)
    {
        if (string.IsNullOrWhiteSpace(sourcePath) || !File.Exists(sourcePath))
            return null;
        if (boxes is null || boxes.Count == 0)
            return null;

        BitmapSource? src = LoadBitmapFromFile(sourcePath);
        if (src is null) return null;

        BitmapSource? redacted = RenderRedactedBitmap(src, boxes, style);
        if (redacted is null) return null;

        string targetPath;
        if (!string.IsNullOrWhiteSpace(outputPath))
        {
            targetPath = outputPath.Trim();
            string? parent = Path.GetDirectoryName(targetPath);
            if (!string.IsNullOrWhiteSpace(parent)) Directory.CreateDirectory(parent);
        }
        else
        {
            string dir = Path.GetDirectoryName(sourcePath) ?? Environment.GetFolderPath(Environment.SpecialFolder.MyPictures);
            Directory.CreateDirectory(dir);
            string stem = Path.GetFileNameWithoutExtension(sourcePath);
            targetPath = ScreenshotService.GenerateUniqueFilePath(dir, $"{stem}_已脱敏.png");
        }

        var encoder = new PngBitmapEncoder();
        encoder.Frames.Add(BitmapFrame.Create(redacted));
        using var ms = new MemoryStream();
        encoder.Save(ms);
        File.WriteAllBytes(targetPath, ms.ToArray());
        return targetPath;
    }
}
