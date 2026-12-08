using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.WindowsRuntime;
using System.Threading;
using System.Threading.Channels;
using System.Threading.Tasks;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using Windows.Globalization;
using Windows.Graphics.Imaging;
using Windows.Media.Ocr;
using Windows.Storage.Streams;
using ControlForge.App.Bridge;
using ControlForge.App.State;
using WpfBitmapDecoder = System.Windows.Media.Imaging.BitmapDecoder;

namespace ControlForge.App.Services;

/// <summary>
/// 归一化 OCR 文本框（左下角原点，范围 0.0..=1.0）。
/// </summary>
public readonly record struct NormalizedOcrBox(double X, double Y, double W, double H);

/// <summary>
/// 纯函数 OCR 几何坐标变换工具（与 Rust src/analyzer.rs 左下角坐标系 100% 对齐）。
/// </summary>
public static class OcrGeometryHelper
{
    /// <summary>
    /// 将 Windows.Media.Ocr 输出的左上角原点像素矩形转换为 Rust 约定的左下角原点 [0, 1] 归一化坐标。
    /// </summary>
    public static NormalizedOcrBox NormalizeTopLeftToBottomLeft(
        double left,
        double top,
        double width,
        double height,
        int imageWidth,
        int imageHeight)
    {
        if (imageWidth <= 0
            || imageHeight <= 0
            || width <= 0
            || height <= 0
            || double.IsNaN(left)
            || double.IsNaN(top)
            || double.IsNaN(width)
            || double.IsNaN(height)
            || double.IsInfinity(left)
            || double.IsInfinity(top)
            || double.IsInfinity(width)
            || double.IsInfinity(height))
        {
            return new NormalizedOcrBox(0.0, 0.0, 0.0, 0.0);
        }

        double x0 = Math.Clamp(left, 0.0, imageWidth);
        double x1 = Math.Clamp(left + width, x0, imageWidth);
        double y0 = Math.Clamp(top, 0.0, imageHeight);
        double y1 = Math.Clamp(top + height, y0, imageHeight);

        double normW = (x1 - x0) / imageWidth;
        double normH = (y1 - y0) / imageHeight;
        if (normW <= 0.0 || normH <= 0.0)
        {
            return new NormalizedOcrBox(0.0, 0.0, 0.0, 0.0);
        }

        double normX = x0 / imageWidth;
        double normYBottom = Math.Clamp(1.0 - (y1 / imageHeight), 0.0, 1.0);
        return new NormalizedOcrBox(normX, normYBottom, normW, normH);
    }
}

/// <summary>
/// 纯函数帧指纹与视频抽帧比例工具（与 macOS CaptureAnalyzer.swift 算法对齐）。
/// </summary>
public static class FrameFingerprintHelper
{
    public const double BlankFrameStdDevThreshold = 5.5;
    public const double DuplicateFrameMadThreshold = 4.0;

    private static readonly double[] RatiosUnder1Sec = [0.50];
    private static readonly double[] Ratios1To10Secs = [0.15, 0.50, 0.85];
    private static readonly double[] Ratios10To120Secs = [0.10, 0.30, 0.50, 0.70, 0.90];
    private static readonly double[] RatiosOver120Secs = [0.08, 0.22, 0.36, 0.50, 0.64, 0.78, 0.92];

    /// <summary>
    /// 从 32 位 BGRA 像素缓冲区域采样生成 64 字节（8×8）灰度缩略图。
    /// </summary>
    public static byte[] ComputeGray8x8(byte[] bgraPixels, int width, int height, int stride)
    {
        var gray = new byte[64];
        if (bgraPixels is null || width <= 0 || height <= 0 || stride < width * 4)
        {
            return gray;
        }

        long requiredBytes = (long)(height - 1) * stride + (long)width * 4;
        if (bgraPixels.Length < requiredBytes)
        {
            return gray;
        }

        for (int gy = 0; gy < 8; gy++)
        {
            int yStart = Math.Clamp((int)Math.Floor(gy * height / 8.0), 0, height - 1);
            int yEnd = Math.Clamp((int)Math.Floor((gy + 1) * height / 8.0), yStart + 1, height);

            for (int gx = 0; gx < 8; gx++)
            {
                int xStart = Math.Clamp((int)Math.Floor(gx * width / 8.0), 0, width - 1);
                int xEnd = Math.Clamp((int)Math.Floor((gx + 1) * width / 8.0), xStart + 1, width);

                long sum = 0;
                int count = 0;
                for (int y = yStart; y < yEnd; y++)
                {
                    int rowBase = y * stride;
                    for (int x = xStart; x < xEnd; x++)
                    {
                        int offset = rowBase + x * 4;
                        byte b = bgraPixels[offset];
                        byte g = bgraPixels[offset + 1];
                        byte r = bgraPixels[offset + 2];
                        int luma = (77 * r + 150 * g + 29 * b) >> 8;
                        sum += luma;
                        count++;
                    }
                }

                int avg = count > 0 ? (int)(sum / count) : 0;
                gray[gy * 8 + gx] = (byte)Math.Clamp(avg, 0, 255);
            }
        }

        return gray;
    }

    /// <summary>
    /// 计算 64 字节 8×8 灰度图标准差；&lt; 5.5 视为纯色/空白低信息图。
    /// </summary>
    public static double ComputeStdDev(byte[] gray64)
    {
        if (gray64 is null || gray64.Length == 0)
        {
            return 0.0;
        }

        double sum = 0.0;
        for (int i = 0; i < gray64.Length; i++)
        {
            sum += gray64[i];
        }

        double mean = sum / gray64.Length;
        double varianceSum = 0.0;
        for (int i = 0; i < gray64.Length; i++)
        {
            double diff = gray64[i] - mean;
            varianceSum += diff * diff;
        }

        return Math.Sqrt(varianceSum / gray64.Length);
    }

    /// <summary>
    /// 计算两帧 8×8 灰度图的平均绝对差（MAD）；&lt; 4.0 视为静止帧。
    /// </summary>
    public static double ComputeMad(byte[] prevGray64, byte[] currGray64)
    {
        if (prevGray64 is null || currGray64 is null)
        {
            return 255.0;
        }

        int count = Math.Min(prevGray64.Length, currGray64.Length);
        if (count <= 0)
        {
            return 255.0;
        }

        long diffSum = 0;
        for (int i = 0; i < count; i++)
        {
            diffSum += Math.Abs(prevGray64[i] - currGray64[i]);
        }

        return (double)diffSum / count;
    }

    /// <summary>
    /// 按视频总时长返回自适应抽帧比例表。
    /// </summary>
    public static double[] GetSampleRatios(double durationSecs)
    {
        if (double.IsNaN(durationSecs) || double.IsInfinity(durationSecs) || durationSecs <= 0.0)
        {
            return [];
        }

        if (durationSecs < 1.0)
        {
            return (double[])RatiosUnder1Sec.Clone();
        }

        if (durationSecs <= 10.0)
        {
            return (double[])Ratios1To10Secs.Clone();
        }

        if (durationSecs <= 120.0)
        {
            return (double[])Ratios10To120Secs.Clone();
        }

        return (double[])RatiosOver120Secs.Clone();
    }
}

public sealed record OcrRecognitionOutput(
    List<OcrBlockInput> Blocks,
    string FullText,
    bool ChineseLanguageSupported,
    bool UsedFallbackEngine,
    ImageStatsInput? ImageStats);

public sealed record CaptureAnalysisOutcome(
    string OriginalPath,
    string FinalPath,
    bool Renamed,
    CaptureAnalysisResponse Response,
    bool ChineseLanguageSupported);

/// <summary>
/// 离线 OCR（Windows.Media.Ocr）、Media Foundation 视频抽帧去重与串行后台异步分析改名引擎。
/// </summary>
public sealed class OcrAnalysisService : IDisposable
{
    private const int MaxVideoDecodeWidth = 1280;
    private const int MaxVideoDecodeHeight = 720;
    private const int MaxSeekReadAttempts = 20;

    private readonly ControlCenterStore _store;
    private readonly Channel<PendingAnalysisJob> _queue;
    private readonly CancellationTokenSource _disposeCts = new();
    private readonly object _inFlightLock = new();
    private readonly HashSet<string> _inFlightPaths = new(StringComparer.OrdinalIgnoreCase);
    private readonly Task _workerTask;
    private bool _disposed;

    private sealed record PendingAnalysisJob(
        string FilePath,
        string Kind,
        string Mode,
        CaptureContextInput? Context,
        string? SpokenNote,
        ulong? CapturedEpoch,
        bool NotifyOnComplete);

    public OcrAnalysisService(ControlCenterStore store)
    {
        _store = store ?? throw new ArgumentNullException(nameof(store));
        _queue = Channel.CreateUnbounded<PendingAnalysisJob>(new UnboundedChannelOptions
        {
            SingleReader = true,
            SingleWriter = false
        });
        _workerTask = Task.Run(ProcessQueueLoopAsync);
    }

    public event Action<CaptureAnalysisOutcome>? AnalysisCompleted;

    /// <summary>
    /// 检测本机是否安装 Windows 简体中文离线 OCR 语言包（zh-Hans-CN）。
    /// </summary>
    public static bool IsSimplifiedChineseOcrSupported()
    {
        try
        {
            return OcrEngine.IsLanguageSupported(new Language("zh-Hans-CN"));
        }
        catch
        {
            return false;
        }
    }

    /// <summary>
    /// 将截屏或录屏任务放入单线程串行低优先级分析队列，绝不阻塞主线程或产生空闲 CPU 轮询。
    /// </summary>
    public void EnqueuePostCaptureAnalysis(
        string filePath,
        string kind,
        string mode,
        CaptureContextInput? context,
        string? spokenNote = null,
        ulong? capturedEpoch = null,
        bool notifyOnComplete = false)
    {
        if (_disposed || string.IsNullOrWhiteSpace(filePath))
        {
            return;
        }

        lock (_inFlightLock)
        {
            if (!_inFlightPaths.Add(filePath))
            {
                return;
            }
        }

        var job = new PendingAnalysisJob(
            FilePath: filePath,
            Kind: kind,
            Mode: mode,
            Context: context,
            SpokenNote: spokenNote,
            CapturedEpoch: capturedEpoch,
            NotifyOnComplete: notifyOnComplete);

        if (!_queue.Writer.TryWrite(job))
        {
            lock (_inFlightLock)
            {
                _inFlightPaths.Remove(filePath);
            }
        }
    }

    /// <summary>
    /// 对历史记录发起重新离线分析与命名（始终执行，不受自动分析开关限制）。
    /// </summary>
    public void EnqueueReanalysis(CaptureRecord record)
    {
        if (record is null || string.IsNullOrWhiteSpace(record.Path))
        {
            return;
        }

        CaptureContextInput? existingCtx = !string.IsNullOrWhiteSpace(record.AppName)
            ? new CaptureContextInput { AppName = record.AppName }
            : null;

        EnqueuePostCaptureAnalysis(
            filePath: record.Path,
            kind: record.Kind,
            mode: record.Mode,
            context: existingCtx,
            spokenNote: null,
            capturedEpoch: record.CreatedAtEpoch > 0 ? record.CreatedAtEpoch : null,
            notifyOnComplete: true);
    }

    /// <summary>
    /// 对内存中的 WPF BitmapSource 执行离线 OCR（用于 Alt+Shift+O 框选秒识字，零磁盘污染）。
    /// </summary>
    public async Task<OcrRecognitionOutput> RecognizeBitmapSourceAsync(
        BitmapSource bitmap,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(bitmap);
        (byte[] pixels, int width, int height, int stride) = ExtractBgraPixels(bitmap);
        return await RecognizeBgraPixelsAsync(pixels, width, height, stride, cancellationToken).ConfigureAwait(false);
    }

    /// <summary>
    /// 对图片文件执行离线 OCR（通过读取字节流后解码并立即释放文件句柄，防止后续改名被占用锁定）。
    /// </summary>
    public async Task<OcrRecognitionOutput> RecognizeImageFileAsync(
        string imagePath,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(imagePath) || !File.Exists(imagePath))
        {
            return new OcrRecognitionOutput([], string.Empty, IsSimplifiedChineseOcrSupported(), false, null);
        }

        byte[] fileBytes = await File.ReadAllBytesAsync(imagePath, cancellationToken).ConfigureAwait(false);
        using var stream = new MemoryStream(fileBytes, writable: false);
        WpfBitmapDecoder decoder = WpfBitmapDecoder.Create(
            stream,
            BitmapCreateOptions.PreservePixelFormat,
            BitmapCacheOption.OnLoad);

        if (decoder.Frames.Count == 0)
        {
            return new OcrRecognitionOutput([], string.Empty, IsSimplifiedChineseOcrSupported(), false, null);
        }

        BitmapSource frame = decoder.Frames[0];
        if (frame.CanFreeze && !frame.IsFrozen)
        {
            frame.Freeze();
        }

        return await RecognizeBitmapSourceAsync(frame, cancellationToken).ConfigureAwait(false);
    }

    /// <summary>
    /// 离线分析单个图片或视频文件并返回 Rust 规则引擎分析结果（供异步队列与批量整理共用）。
    /// </summary>
    public async Task<CaptureAnalysisResponse> AnalyzeMediaFileAsync(
        string filePath,
        string? sourceKindHint,
        string? modeHint,
        string namingStyle,
        CaptureContextInput? context,
        string? spokenNote,
        ulong? capturedEpoch,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(filePath) || !File.Exists(filePath))
        {
            return new CaptureAnalysisResponse
            {
                Ok = false,
                Message = "文件不存在",
                ShouldRename = false,
                SuggestedFilename = Path.GetFileName(filePath)
            };
        }

        string fileName = Path.GetFileName(filePath);
        string ext = Path.GetExtension(filePath).TrimStart('.').ToLowerInvariant();
        ulong effectiveEpoch = ResolveCapturedEpoch(filePath, capturedEpoch);
        int tzOffsetSecs = (int)TimeZoneInfo.Local.GetUtcOffset(DateTimeOffset.Now).TotalSeconds;

        if (BatchOrganizerService.IsSupportedVideoExtension(ext))
        {
            List<VideoFrameInput> frames = await ExtractAndRecognizeVideoFramesAsync(filePath, cancellationToken)
                .ConfigureAwait(false);

            var request = new VideoFramesAnalysisRequest
            {
                SourceKind = string.IsNullOrWhiteSpace(sourceKindHint) ? "recording" : sourceKindHint,
                ModeHint = modeHint,
                OriginalFilename = fileName,
                CapturedEpoch = effectiveEpoch,
                TzOffsetSecs = tzOffsetSecs,
                NamingStyle = namingStyle,
                Context = context,
                Frames = frames
            };

            return _store.AnalyzeVideoFrames(request);
        }

        OcrRecognitionOutput ocr = await RecognizeImageFileAsync(filePath, cancellationToken).ConfigureAwait(false);
        _store.RefreshOcrLanguageSupport(ocr.ChineseLanguageSupported);

        var textRequest = new TextLayoutAnalysisRequest
        {
            SourceKind = string.IsNullOrWhiteSpace(sourceKindHint) ? "screenshot" : sourceKindHint,
            ModeHint = modeHint,
            OriginalFilename = fileName,
            CapturedEpoch = effectiveEpoch,
            TzOffsetSecs = tzOffsetSecs,
            NamingStyle = namingStyle,
            Context = context,
            SpokenNote = spokenNote,
            ImageStats = ocr.ImageStats,
            Blocks = ocr.Blocks
        };

        return _store.AnalyzeTextLayout(textRequest);
    }

    /// <summary>
    /// 防重名安全改名（若目标名已存在则追加 _1, _2...，绝不覆盖已有文件）。
    /// </summary>
    public static string? SafeRenameFile(string sourcePath, string targetFileName)
    {
        if (string.IsNullOrWhiteSpace(sourcePath)
            || string.IsNullOrWhiteSpace(targetFileName)
            || !File.Exists(sourcePath))
        {
            return null;
        }

        string? directory = Path.GetDirectoryName(sourcePath);
        if (string.IsNullOrWhiteSpace(directory))
        {
            return null;
        }

        string currentName = Path.GetFileName(sourcePath);
        if (string.Equals(currentName, targetFileName, StringComparison.Ordinal))
        {
            return sourcePath;
        }

        string directCandidate = Path.Combine(directory, targetFileName);
        if (string.Equals(sourcePath, directCandidate, StringComparison.OrdinalIgnoreCase) && File.Exists(directCandidate))
        {
            // NTFS 仅大小写不同时经临时名中转完成重命名
            string tempPath = Path.Combine(directory, $".cf_rename_{Guid.NewGuid():N}{Path.GetExtension(targetFileName)}");
            File.Move(sourcePath, tempPath);
            File.Move(tempPath, directCandidate);
            return directCandidate;
        }

        string destinationPath = ScreenshotService.GenerateUniqueFilePath(directory, targetFileName);
        for (int attempt = 0; attempt < 3; attempt++)
        {
            try
            {
                File.Move(sourcePath, destinationPath);
                return destinationPath;
            }
            catch (IOException) when (attempt < 2)
            {
                Thread.Sleep(100);
            }
        }

        return null;
    }

    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }

        _disposed = true;
        _queue.Writer.TryComplete();
        _disposeCts.Cancel();
        try
        {
            _workerTask.Wait(TimeSpan.FromMilliseconds(500));
        }
        catch
        {
            // 关闭时容错
        }
        _disposeCts.Dispose();
    }

    private async Task ProcessQueueLoopAsync()
    {
        try
        {
            await foreach (PendingAnalysisJob job in _queue.Reader.ReadAllAsync(_disposeCts.Token).ConfigureAwait(false))
            {
                try
                {
                    await ProcessSingleJobAsync(job, _disposeCts.Token).ConfigureAwait(false);
                }
                catch (OperationCanceledException)
                {
                    break;
                }
                catch
                {
                    // 单条后台分析失败不影响队列后续任务
                }
                finally
                {
                    lock (_inFlightLock)
                    {
                        _inFlightPaths.Remove(job.FilePath);
                    }
                }
            }
        }
        catch (OperationCanceledException)
        {
            // 正常退出后台队列
        }
    }

    private async Task ProcessSingleJobAsync(PendingAnalysisJob job, CancellationToken cancellationToken)
    {
        AppConfig cfg = _store.Config;
        if (!job.NotifyOnComplete && !cfg.AutoAnalyzeCapture)
        {
            return;
        }

        if (!File.Exists(job.FilePath))
        {
            return;
        }

        var fileInfo = new FileInfo(job.FilePath);
        if (fileInfo.Length <= 0)
        {
            return;
        }

        CaptureAnalysisResponse response = await AnalyzeMediaFileAsync(
            filePath: job.FilePath,
            sourceKindHint: job.Kind,
            modeHint: job.Mode,
            namingStyle: cfg.NamingStyle,
            context: job.Context,
            spokenNote: job.SpokenNote,
            capturedEpoch: job.CapturedEpoch,
            cancellationToken: cancellationToken).ConfigureAwait(false);

        if (!response.Ok)
        {
            return;
        }

        string finalPath = job.FilePath;
        bool renamed = false;

        if (cfg.RenameAnalyzedFiles
            && response.ShouldRename
            && !string.IsNullOrWhiteSpace(response.SuggestedFilename)
            && !string.Equals(Path.GetFileName(job.FilePath), response.SuggestedFilename, StringComparison.Ordinal))
        {
            string? movedPath = SafeRenameFile(job.FilePath, response.SuggestedFilename);
            if (!string.IsNullOrWhiteSpace(movedPath)
                && !string.Equals(movedPath, job.FilePath, StringComparison.Ordinal))
            {
                finalPath = movedPath;
                renamed = true;
            }
        }

        ulong effectiveEpoch = ResolveCapturedEpoch(finalPath, job.CapturedEpoch);
        _store.ApplyCaptureAnalysisResult(
            oldPath: job.FilePath,
            newPath: renamed ? finalPath : null,
            result: response,
            capturedEpoch: effectiveEpoch);

        bool zhSupported = IsSimplifiedChineseOcrSupported();
        _store.RefreshOcrLanguageSupport(zhSupported);

        if (job.NotifyOnComplete || renamed || !string.IsNullOrWhiteSpace(response.DisplayTitle))
        {
            AnalysisCompleted?.Invoke(new CaptureAnalysisOutcome(
                OriginalPath: job.FilePath,
                FinalPath: finalPath,
                Renamed: renamed,
                Response: response,
                ChineseLanguageSupported: zhSupported));
        }
    }

    private async Task<OcrRecognitionOutput> RecognizeBgraPixelsAsync(
        byte[] bgraPixels,
        int width,
        int height,
        int stride,
        CancellationToken cancellationToken)
    {
        bool zhSupported = IsSimplifiedChineseOcrSupported();
        if (width <= 0 || height <= 0 || bgraPixels.Length < stride * height)
        {
            return new OcrRecognitionOutput([], string.Empty, zhSupported, false, null);
        }

        byte[] gray64 = FrameFingerprintHelper.ComputeGray8x8(bgraPixels, width, height, stride);
        double stdDev = FrameFingerprintHelper.ComputeStdDev(gray64);
        var stats = new ImageStatsInput
        {
            Width = width,
            Height = height,
            GrayscaleStddev = stdDev
        };

        // 遵循 OcrEngine.MaxImageDimension 限制，超尺寸图像先等比下采样以免识别静默失败
        uint maxDim = OcrEngine.MaxImageDimension > 0 ? OcrEngine.MaxImageDimension : 2600u;
        byte[] ocrPixels = bgraPixels;
        int ocrW = width;
        int ocrH = height;
        int ocrStride = stride;

        if (width > maxDim || height > maxDim)
        {
            (ocrPixels, ocrW, ocrH, ocrStride) = DownscaleBgra32(bgraPixels, width, height, stride, (int)maxDim, (int)maxDim);
        }

        (OcrEngine? engine, bool usedFallback) = CreateBestOcrEngine(zhSupported);
        if (engine is null)
        {
            return new OcrRecognitionOutput([], string.Empty, zhSupported, usedFallback, stats);
        }

        byte[] tightPixels = EnsureTightlyPackedPremultipliedBgra(ocrPixels, ocrW, ocrH, ocrStride);
        using SoftwareBitmap softwareBitmap = SoftwareBitmap.CreateCopyFromBuffer(
            tightPixels.AsBuffer(),
            BitmapPixelFormat.Bgra8,
            ocrW,
            ocrH,
            BitmapAlphaMode.Premultiplied);

        OcrResult result = await engine.RecognizeAsync(softwareBitmap).AsTask(cancellationToken).ConfigureAwait(false);
        var blocks = new List<OcrBlockInput>();
        var textLines = new List<string>();

        if (result?.Lines is not null)
        {
            foreach (OcrLine line in result.Lines)
            {
                string lineText = line.Text?.Trim() ?? string.Empty;
                if (string.IsNullOrEmpty(lineText))
                {
                    continue;
                }

                textLines.Add(lineText);

                if (line.Words is null || line.Words.Count == 0)
                {
                    continue;
                }

                double minX = double.MaxValue;
                double minY = double.MaxValue;
                double maxX = double.MinValue;
                double maxY = double.MinValue;

                foreach (OcrWord word in line.Words)
                {
                    Windows.Foundation.Rect box = word.BoundingRect;
                    if (box.Width <= 0 || box.Height <= 0)
                    {
                        continue;
                    }

                    minX = Math.Min(minX, box.X);
                    minY = Math.Min(minY, box.Y);
                    maxX = Math.Max(maxX, box.X + box.Width);
                    maxY = Math.Max(maxY, box.Y + box.Height);
                }

                if (maxX <= minX || maxY <= minY)
                {
                    continue;
                }

                NormalizedOcrBox norm = OcrGeometryHelper.NormalizeTopLeftToBottomLeft(
                    left: minX,
                    top: minY,
                    width: maxX - minX,
                    height: maxY - minY,
                    imageWidth: ocrW,
                    imageHeight: ocrH);

                if (norm.W > 0 && norm.H > 0)
                {
                    blocks.Add(new OcrBlockInput
                    {
                        Text = lineText,
                        X = norm.X,
                        Y = norm.Y,
                        W = norm.W,
                        H = norm.H,
                        Confidence = 0.92
                    });
                }
            }
        }

        string fullText = string.Join(Environment.NewLine, textLines);
        return new OcrRecognitionOutput(blocks, fullText, zhSupported, usedFallback, stats);
    }

    private async Task<List<VideoFrameInput>> ExtractAndRecognizeVideoFramesAsync(
        string videoPath,
        CancellationToken cancellationToken)
    {
        var extractedRawFrames = await Task.Run(
            () => ExtractDeduplicatedVideoFramesSync(videoPath, cancellationToken),
            cancellationToken).ConfigureAwait(false);

        var frameInputs = new List<VideoFrameInput>(extractedRawFrames.Count);
        foreach (DecodedVideoFrame raw in extractedRawFrames)
        {
            cancellationToken.ThrowIfCancellationRequested();
            OcrRecognitionOutput ocr = await RecognizeBgraPixelsAsync(
                raw.BgraPixels,
                raw.Width,
                raw.Height,
                raw.Width * 4,
                cancellationToken).ConfigureAwait(false);

            frameInputs.Add(new VideoFrameInput
            {
                Weight = raw.Weight,
                Blocks = ocr.Blocks,
                ImageStats = ocr.ImageStats
            });
        }

        return frameInputs;
    }

    private sealed class DecodedVideoFrame
    {
        public required byte[] BgraPixels { get; init; }
        public required int Width { get; init; }
        public required int Height { get; init; }
        public int Weight { get; set; } = 1;
    }

    private static List<DecodedVideoFrame> ExtractDeduplicatedVideoFramesSync(
        string videoPath,
        CancellationToken cancellationToken)
    {
        var result = new List<DecodedVideoFrame>();
        if (!File.Exists(videoPath))
        {
            return result;
        }

        int mfStarted = 0;
        MediaInterop.IMFAttributes? attributes = null;
        MediaInterop.IMFSourceReader? reader = null;
        MediaInterop.IMFMediaType? rgbRequestType = null;
        MediaInterop.IMFMediaType? actualType = null;

        try
        {
            int mfHr = MediaInterop.MFStartup(MediaInterop.MF_VERSION, MediaInterop.MFSTARTUP_NOSOCKET);
            if (mfHr < 0)
            {
                return result;
            }
            mfStarted = 1;

            int attrHr = MediaInterop.MFCreateAttributes(out attributes, 1);
            if (attrHr >= 0 && attributes is not null)
            {
                Guid videoProcKey = MediaInterop.MF_SOURCE_READER_ENABLE_VIDEO_PROCESSING;
                _ = attributes.SetUINT32(ref videoProcKey, 1);
            }

            int readerHr = MediaInterop.MFCreateSourceReaderFromURL(videoPath, attributes, out reader);
            if (readerHr < 0 || reader is null)
            {
                return result;
            }

            _ = reader.SetStreamSelection(MediaInterop.MF_SOURCE_READER_ALL_STREAMS, false);
            int selHr = reader.SetStreamSelection(MediaInterop.MF_SOURCE_READER_FIRST_VIDEO_STREAM, true);
            if (selHr < 0)
            {
                return result;
            }

            if (MediaInterop.MFCreateMediaType(out rgbRequestType) < 0 || rgbRequestType is null)
            {
                return result;
            }

            Guid majorTypeKey = MediaInterop.MF_MT_MAJOR_TYPE;
            Guid majorTypeVal = MediaInterop.MFMediaType_Video;
            Guid subTypeKey = MediaInterop.MF_MT_SUBTYPE;
            Guid subTypeVal = MediaInterop.MFVideoFormat_RGB32;
            _ = rgbRequestType.SetGUID(ref majorTypeKey, ref majorTypeVal);
            _ = rgbRequestType.SetGUID(ref subTypeKey, ref subTypeVal);

            int typeHr = reader.SetCurrentMediaType(
                MediaInterop.MF_SOURCE_READER_FIRST_VIDEO_STREAM,
                IntPtr.Zero,
                rgbRequestType);
            if (typeHr < 0)
            {
                return result;
            }

            if (reader.GetCurrentMediaType(MediaInterop.MF_SOURCE_READER_FIRST_VIDEO_STREAM, out actualType) < 0
                || actualType is null)
            {
                return result;
            }

            if (MediaInterop.MFGetAttributeSize(actualType, MediaInterop.MF_MT_FRAME_SIZE, out uint rawW, out uint rawH) < 0
                || rawW == 0
                || rawH == 0)
            {
                return result;
            }

            int frameWidth = (int)rawW;
            int frameHeight = (int)rawH;
            int rawStride = frameWidth * 4;
            Guid strideKey = MediaInterop.MF_MT_DEFAULT_STRIDE;
            if (actualType.GetUINT32(ref strideKey, out uint strideUint) >= 0)
            {
                int signedStride = unchecked((int)strideUint);
                if (signedStride != 0)
                {
                    rawStride = signedStride;
                }
            }

            long durationHns = ReadDurationHns(reader);
            double durationSecs = durationHns / 10_000_000.0;
            if (durationSecs <= 0.05)
            {
                return result;
            }

            double[] ratios = FrameFingerprintHelper.GetSampleRatios(durationSecs);
            byte[]? prevGray64 = null;

            foreach (double ratio in ratios)
            {
                cancellationToken.ThrowIfCancellationRequested();

                long targetHns = Math.Clamp((long)(durationHns * ratio), 0L, Math.Max(0L, durationHns - 1));
                byte[]? frameBgra = SeekAndReadSingleFrame(reader, targetHns, frameWidth, frameHeight, rawStride);
                if (frameBgra is null)
                {
                    continue;
                }

                int sampleW = frameWidth;
                int sampleH = frameHeight;
                if (sampleW > MaxVideoDecodeWidth || sampleH > MaxVideoDecodeHeight)
                {
                    (frameBgra, sampleW, sampleH, _) = DownscaleBgra32(
                        frameBgra,
                        sampleW,
                        sampleH,
                        sampleW * 4,
                        MaxVideoDecodeWidth,
                        MaxVideoDecodeHeight);
                }

                byte[] gray64 = FrameFingerprintHelper.ComputeGray8x8(frameBgra, sampleW, sampleH, sampleW * 4);
                if (prevGray64 is not null
                    && FrameFingerprintHelper.ComputeMad(prevGray64, gray64) < FrameFingerprintHelper.DuplicateFrameMadThreshold
                    && result.Count > 0)
                {
                    result[^1].Weight += 1;
                    continue;
                }

                prevGray64 = gray64;
                result.Add(new DecodedVideoFrame
                {
                    BgraPixels = frameBgra,
                    Width = sampleW,
                    Height = sampleH,
                    Weight = 1
                });
            }
        }
        catch (OperationCanceledException)
        {
            throw;
        }
        catch
        {
            // 视频抽帧失败时返回已采集到的帧（若为空则由 Rust 分析上下文兜底）
        }
        finally
        {
            MediaInterop.SafeReleaseComObject(ref actualType);
            MediaInterop.SafeReleaseComObject(ref rgbRequestType);
            MediaInterop.SafeReleaseComObject(ref reader);
            MediaInterop.SafeReleaseComObject(ref attributes);
            if (mfStarted != 0)
            {
                _ = MediaInterop.MFShutdown();
            }
        }

        return result;
    }

    private static long ReadDurationHns(MediaInterop.IMFSourceReader reader)
    {
        MediaInterop.PROPVARIANT propDur = default;
        try
        {
            Guid durKey = MediaInterop.MF_PD_DURATION;
            int hr = reader.GetPresentationAttribute(MediaInterop.MF_SOURCE_READER_MEDIASOURCE, ref durKey, out propDur);
            if (hr >= 0 && propDur.TryGetInt64(out long hns))
            {
                return Math.Max(0L, hns);
            }
            return 0L;
        }
        finally
        {
            _ = MediaInterop.PropVariantClear(ref propDur);
        }
    }

    private static byte[]? SeekAndReadSingleFrame(
        MediaInterop.IMFSourceReader reader,
        long targetHns,
        int width,
        int height,
        int rawStride)
    {
        Guid guidNull = Guid.Empty;
        MediaInterop.PROPVARIANT posVar = MediaInterop.PROPVARIANT.FromInt64(targetHns);
        int seekHr = reader.SetCurrentPosition(ref guidNull, ref posVar);
        if (seekHr < 0)
        {
            return null;
        }

        for (int attempt = 0; attempt < MaxSeekReadAttempts; attempt++)
        {
            MediaInterop.IMFSample? sample = null;
            MediaInterop.IMFMediaBuffer? buffer = null;
            try
            {
                int readHr = reader.ReadSample(
                    MediaInterop.MF_SOURCE_READER_FIRST_VIDEO_STREAM,
                    0,
                    out uint actualStream,
                    out uint streamFlags,
                    out long sampleTimestamp,
                    out sample);

                _ = actualStream;
                _ = sampleTimestamp;

                if (readHr < 0 || (streamFlags & MediaInterop.MF_SOURCE_READERF_ERROR) != 0)
                {
                    return null;
                }

                if ((streamFlags & MediaInterop.MF_SOURCE_READERF_ENDOFSTREAM) != 0)
                {
                    return null;
                }

                if (sample is null)
                {
                    continue;
                }

                if (sample.ConvertToContiguousBuffer(out buffer) < 0 || buffer is null)
                {
                    continue;
                }

                if (buffer.Lock(out IntPtr dataPtr, out uint maxLength, out uint currentLength) < 0 || dataPtr == IntPtr.Zero)
                {
                    continue;
                }

                try
                {
                    _ = maxLength;
                    return CopyRgb32BufferToTopDownBgra(dataPtr, currentLength, width, height, rawStride);
                }
                finally
                {
                    _ = buffer.Unlock();
                }
            }
            finally
            {
                MediaInterop.SafeReleaseComObject(ref buffer);
                MediaInterop.SafeReleaseComObject(ref sample);
            }
        }

        return null;
    }

    private static byte[]? CopyRgb32BufferToTopDownBgra(
        IntPtr dataPtr,
        uint bufferLength,
        int width,
        int height,
        int rawStride)
    {
        int absStride = Math.Abs(rawStride);
        int dstStride = width * 4;
        if (absStride < dstStride || bufferLength < (uint)dstStride)
        {
            return null;
        }

        int availableRows = Math.Min(height, (int)(bufferLength / absStride));
        if (availableRows <= 0)
        {
            return null;
        }

        bool bottomUp = rawStride < 0;
        var output = new byte[dstStride * height];
        var rowTemp = new byte[dstStride];

        for (int dstRow = 0; dstRow < availableRows; dstRow++)
        {
            int srcRow = bottomUp ? (availableRows - 1 - dstRow) : dstRow;
            IntPtr srcPtr = IntPtr.Add(dataPtr, srcRow * absStride);
            Marshal.Copy(srcPtr, rowTemp, 0, dstStride);

            int dstBase = dstRow * dstStride;
            System.Buffer.BlockCopy(rowTemp, 0, output, dstBase, dstStride);
            for (int px = 3; px < dstStride; px += 4)
            {
                output[dstBase + px] = 0xFF;
            }
        }

        return output;
    }

    private static (OcrEngine? Engine, bool UsedFallback) CreateBestOcrEngine(bool zhSupported)
    {
        if (zhSupported)
        {
            try
            {
                OcrEngine? zhEngine = OcrEngine.TryCreateFromLanguage(new Language("zh-Hans-CN"));
                if (zhEngine is not null)
                {
                    return (zhEngine, false);
                }
            }
            catch
            {
                // 回退英文/用户语言引擎
            }
        }

        try
        {
            var enUs = new Language("en-US");
            if (OcrEngine.IsLanguageSupported(enUs))
            {
                OcrEngine? enEngine = OcrEngine.TryCreateFromLanguage(enUs);
                if (enEngine is not null)
                {
                    return (enEngine, true);
                }
            }
        }
        catch
        {
            // 继续尝试用户配置语言
        }

        try
        {
            return (OcrEngine.TryCreateFromUserProfileLanguages(), true);
        }
        catch
        {
            return (null, true);
        }
    }

    private static (byte[] Pixels, int Width, int Height, int Stride) ExtractBgraPixels(BitmapSource bitmap)
    {
        BitmapSource source = bitmap;
        if (source.Format != PixelFormats.Pbgra32)
        {
            var converted = new FormatConvertedBitmap(source, PixelFormats.Pbgra32, null, 0);
            converted.Freeze();
            source = converted;
        }

        int width = source.PixelWidth;
        int height = source.PixelHeight;
        int stride = checked(width * 4);
        var pixels = new byte[checked(stride * height)];
        source.CopyPixels(pixels, stride, 0);
        return (pixels, width, height, stride);
    }

    private static byte[] EnsureTightlyPackedPremultipliedBgra(byte[] pixels, int width, int height, int stride)
    {
        int tightStride = width * 4;
        if (stride == tightStride && pixels.Length == tightStride * height)
        {
            return pixels;
        }

        var packed = new byte[tightStride * height];
        for (int y = 0; y < height; y++)
        {
            System.Buffer.BlockCopy(pixels, y * stride, packed, y * tightStride, tightStride);
        }
        return packed;
    }

    private static (byte[] Pixels, int Width, int Height, int Stride) DownscaleBgra32(
        byte[] srcPixels,
        int srcWidth,
        int srcHeight,
        int srcStride,
        int maxWidth,
        int maxHeight)
    {
        double scale = Math.Min((double)maxWidth / srcWidth, (double)maxHeight / srcHeight);
        if (scale >= 1.0)
        {
            return (srcPixels, srcWidth, srcHeight, srcStride);
        }

        int dstWidth = Math.Max(1, (int)Math.Round(srcWidth * scale));
        int dstHeight = Math.Max(1, (int)Math.Round(srcHeight * scale));
        int dstStride = dstWidth * 4;
        var dstPixels = new byte[dstStride * dstHeight];

        double xRatio = (double)srcWidth / dstWidth;
        double yRatio = (double)srcHeight / dstHeight;

        for (int y = 0; y < dstHeight; y++)
        {
            int sy = Math.Clamp((int)(y * yRatio), 0, srcHeight - 1);
            int srcRow = sy * srcStride;
            int dstRow = y * dstStride;

            for (int x = 0; x < dstWidth; x++)
            {
                int sx = Math.Clamp((int)(x * xRatio), 0, srcWidth - 1);
                int srcIdx = srcRow + sx * 4;
                int dstIdx = dstRow + x * 4;

                dstPixels[dstIdx] = srcPixels[srcIdx];
                dstPixels[dstIdx + 1] = srcPixels[srcIdx + 1];
                dstPixels[dstIdx + 2] = srcPixels[srcIdx + 2];
                dstPixels[dstIdx + 3] = srcPixels[srcIdx + 3];
            }
        }

        return (dstPixels, dstWidth, dstHeight, dstStride);
    }

    private static ulong ResolveCapturedEpoch(string filePath, ulong? explicitEpoch)
    {
        if (explicitEpoch is ulong ep && ep > 0)
        {
            return ep;
        }

        try
        {
            DateTime writeUtc = File.GetLastWriteTimeUtc(filePath);
            if (writeUtc.Year >= 2000)
            {
                return (ulong)new DateTimeOffset(writeUtc, TimeSpan.Zero).ToUnixTimeSeconds();
            }
        }
        catch
        {
            // 回退当前时间
        }

        return (ulong)DateTimeOffset.UtcNow.ToUnixTimeSeconds();
    }
}
