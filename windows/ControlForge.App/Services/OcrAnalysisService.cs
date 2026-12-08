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
using ControlForge.App.Bridge;
using ControlForge.App.State;
using WpfBitmapDecoder = System.Windows.Media.Imaging.BitmapDecoder;

namespace ControlForge.App.Services;

public readonly record struct NormalizedOcrBox(double X, double Y, double W, double H);

/// <summary>纯函数 OCR 几何坐标变换工具（与 Rust 左下角坐标系 100% 对齐）。</summary>
public static class OcrGeometryHelper
{
    public static NormalizedOcrBox NormalizeTopLeftToBottomLeft(double left, double top, double width, double height, int imageWidth, int imageHeight)
    {
        if (imageWidth <= 0 || imageHeight <= 0 || width <= 0 || height <= 0
            || !double.IsFinite(left) || !double.IsFinite(top) || !double.IsFinite(width) || !double.IsFinite(height))
            return new(0.0, 0.0, 0.0, 0.0);

        double x0 = Math.Clamp(left, 0.0, imageWidth), x1 = Math.Clamp(left + width, x0, imageWidth);
        double y0 = Math.Clamp(top, 0.0, imageHeight), y1 = Math.Clamp(top + height, y0, imageHeight);
        double nw = (x1 - x0) / imageWidth, nh = (y1 - y0) / imageHeight;
        return nw <= 0.0 || nh <= 0.0 ? new(0.0, 0.0, 0.0, 0.0) : new(x0 / imageWidth, Math.Clamp(1.0 - y1 / imageHeight, 0.0, 1.0), nw, nh);
    }
}

/// <summary>纯函数帧指纹与视频抽帧比例工具。</summary>
public static class FrameFingerprintHelper
{
    public const double BlankFrameStdDevThreshold = 5.5;
    public const double DuplicateFrameMadThreshold = 4.0;
    private static readonly double[] RatiosUnder1 = [0.50];
    private static readonly double[] Ratios1To10 = [0.15, 0.50, 0.85];
    private static readonly double[] Ratios10To120 = [0.10, 0.30, 0.50, 0.70, 0.90];
    private static readonly double[] RatiosOver120 = [0.08, 0.22, 0.36, 0.50, 0.64, 0.78, 0.92];

    public static byte[] ComputeGray8x8(byte[] bgraPixels, int width, int height, int stride)
    {
        var gray = new byte[64];
        if (bgraPixels is null || width <= 0 || height <= 0 || stride < width * 4
            || bgraPixels.Length < (long)(height - 1) * stride + (long)width * 4) return gray;
        for (int gy = 0; gy < 8; gy++)
        {
            int y0 = Math.Clamp((int)Math.Floor(gy * height / 8.0), 0, height - 1);
            int y1 = Math.Clamp((int)Math.Floor((gy + 1) * height / 8.0), y0 + 1, height);
            for (int gx = 0; gx < 8; gx++)
            {
                int x0 = Math.Clamp((int)Math.Floor(gx * width / 8.0), 0, width - 1);
                int x1 = Math.Clamp((int)Math.Floor((gx + 1) * width / 8.0), x0 + 1, width);
                long sum = 0; int cnt = 0;
                for (int y = y0; y < y1; y++)
                    for (int x = x0, row = y * stride; x < x1; x++)
                    {
                        int o = row + x * 4;
                        sum += (77 * bgraPixels[o + 2] + 150 * bgraPixels[o + 1] + 29 * bgraPixels[o]) >> 8;
                        cnt++;
                    }
                gray[gy * 8 + gx] = (byte)Math.Clamp(cnt > 0 ? (int)(sum / cnt) : 0, 0, 255);
            }
        }
        return gray;
    }

    public static double ComputeStdDev(byte[] gray64)
    {
        if (gray64 is null || gray64.Length == 0) return 0.0;
        double sum = 0; for (int i = 0; i < gray64.Length; i++) sum += gray64[i];
        double mean = sum / gray64.Length, varSum = 0;
        for (int i = 0; i < gray64.Length; i++) { double d = gray64[i] - mean; varSum += d * d; }
        return Math.Sqrt(varSum / gray64.Length);
    }

    public static double ComputeMad(byte[] prevGray64, byte[] currGray64)
    {
        if (prevGray64 is null || currGray64 is null) return 255.0;
        int n = Math.Min(prevGray64.Length, currGray64.Length);
        if (n <= 0) return 255.0;
        long diff = 0; for (int i = 0; i < n; i++) diff += Math.Abs(prevGray64[i] - currGray64[i]);
        return (double)diff / n;
    }

    public static double[] GetSampleRatios(double durationSecs) =>
        !double.IsFinite(durationSecs) || durationSecs <= 0.0 ? [] :
        durationSecs < 1.0 ? (double[])RatiosUnder1.Clone() :
        durationSecs <= 10.0 ? (double[])Ratios1To10.Clone() :
        durationSecs <= 120.0 ? (double[])Ratios10To120.Clone() :
        (double[])RatiosOver120.Clone();
}

public readonly record struct OcrWordSpan(int StartChar, int EndChar, Windows.Foundation.Rect BoundingRect);

public sealed record OcrRecognitionOutput(
    List<OcrBlockInput> Blocks,
    string FullText,
    bool ChineseLanguageSupported,
    bool UsedFallbackEngine,
    ImageStatsInput? ImageStats,
    IReadOnlyList<IReadOnlyList<OcrWordSpan>>? BlockWordSpans = null,
    int OcrWidth = 0,
    int OcrHeight = 0);

public sealed record CaptureAnalysisOutcome(string OriginalPath, string FinalPath, bool Renamed, CaptureAnalysisResponse Response, bool ChineseLanguageSupported);

/// <summary>离线 OCR（Windows.Media.Ocr）、Media Foundation 视频抽帧去重与串行后台异步分析改名引擎。</summary>
public sealed class OcrAnalysisService : IDisposable
{
    private const int MaxVideoDecodeWidth = 1280, MaxVideoDecodeHeight = 720, MaxSeekReadAttempts = 20;
    private readonly ControlCenterStore _store;
    private readonly Channel<PendingJob> _queue;
    private readonly CancellationTokenSource _disposeCts = new();
    private readonly object _inFlightLock = new();
    private readonly HashSet<string> _inFlightPaths = new(StringComparer.OrdinalIgnoreCase);
    private readonly Task _workerTask;
    private bool _disposed;

    private sealed record PendingJob(string FilePath, string Kind, string Mode, CaptureContextInput? Context, string? SpokenNote, ulong? CapturedEpoch, bool NotifyOnComplete);
    private sealed class DecodedVideoFrame { public required byte[] BgraPixels { get; init; } public required int Width { get; init; } public required int Height { get; init; } public int Weight { get; set; } = 1; }

    public OcrAnalysisService(ControlCenterStore store)
    {
        _store = store ?? throw new ArgumentNullException(nameof(store));
        _queue = Channel.CreateUnbounded<PendingJob>(new UnboundedChannelOptions { SingleReader = true, SingleWriter = false });
        _workerTask = Task.Run(ProcessQueueLoopAsync);
    }

    public event Action<CaptureAnalysisOutcome>? AnalysisCompleted;

    public static bool IsSimplifiedChineseOcrSupported()
    {
        try { return OcrEngine.IsLanguageSupported(new Language("zh-Hans-CN")); } catch { return false; }
    }

    public void EnqueuePostCaptureAnalysis(string filePath, string kind, string mode, CaptureContextInput? context, string? spokenNote = null, ulong? capturedEpoch = null, bool notifyOnComplete = false)
    {
        if (_disposed || string.IsNullOrWhiteSpace(filePath)) return;
        lock (_inFlightLock) { if (!_inFlightPaths.Add(filePath)) return; }
        if (!_queue.Writer.TryWrite(new PendingJob(filePath, kind, mode, context, spokenNote, capturedEpoch, notifyOnComplete)))
            lock (_inFlightLock) _inFlightPaths.Remove(filePath);
    }

    public void EnqueueReanalysis(CaptureRecord record)
    {
        if (record is null || string.IsNullOrWhiteSpace(record.Path)) return;
        CaptureContextInput? ctx = !string.IsNullOrWhiteSpace(record.AppName) ? new() { AppName = record.AppName } : null;
        EnqueuePostCaptureAnalysis(record.Path, record.Kind, record.Mode, ctx, null, record.CreatedAtEpoch > 0 ? record.CreatedAtEpoch : null, notifyOnComplete: true);
    }

    public async Task<OcrRecognitionOutput> RecognizeBitmapSourceAsync(BitmapSource bitmap, CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(bitmap);
        (byte[] px, int w, int h, int stride) = ExtractBgraPixels(bitmap);
        return await RecognizeBgraPixelsAsync(px, w, h, stride, ct).ConfigureAwait(false);
    }

    public async Task<OcrRecognitionOutput> RecognizeImageFileAsync(string imagePath, CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(imagePath) || !File.Exists(imagePath))
            return new([], string.Empty, IsSimplifiedChineseOcrSupported(), false, null);
        byte[] bytes = await File.ReadAllBytesAsync(imagePath, ct).ConfigureAwait(false);
        using var stream = new MemoryStream(bytes, writable: false);
        WpfBitmapDecoder dec = WpfBitmapDecoder.Create(stream, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad);
        if (dec.Frames.Count == 0) return new([], string.Empty, IsSimplifiedChineseOcrSupported(), false, null);
        BitmapSource frame = dec.Frames[0];
        if (frame.CanFreeze && !frame.IsFrozen) frame.Freeze();
        return await RecognizeBitmapSourceAsync(frame, ct).ConfigureAwait(false);
    }

    public async Task<CaptureAnalysisResponse> AnalyzeMediaFileAsync(
        string filePath, string? sourceKindHint, string? modeHint, string namingStyle,
        CaptureContextInput? context, string? spokenNote, ulong? capturedEpoch, CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(filePath) || !File.Exists(filePath))
            return new() { Ok = false, Message = "文件不存在", ShouldRename = false, SuggestedFilename = Path.GetFileName(filePath) };

        string fileName = Path.GetFileName(filePath);
        string ext = Path.GetExtension(filePath).TrimStart('.').ToLowerInvariant();
        ulong epoch = ResolveCapturedEpoch(filePath, capturedEpoch);
        int tzOffset = (int)TimeZoneInfo.Local.GetUtcOffset(DateTimeOffset.Now).TotalSeconds;

        if (BatchOrganizerService.IsSupportedVideoExtension(ext))
        {
            List<VideoFrameInput> frames = await ExtractAndRecognizeVideoFramesAsync(filePath, ct).ConfigureAwait(false);
            return _store.AnalyzeVideoFrames(new VideoFramesAnalysisRequest
            {
                SourceKind = string.IsNullOrWhiteSpace(sourceKindHint) ? "recording" : sourceKindHint,
                ModeHint = modeHint, OriginalFilename = fileName, CapturedEpoch = epoch,
                TzOffsetSecs = tzOffset, NamingStyle = namingStyle, Context = context, Frames = frames
            });
        }

        OcrRecognitionOutput ocr = await RecognizeImageFileAsync(filePath, ct).ConfigureAwait(false);
        _store.RefreshOcrLanguageSupport(ocr.ChineseLanguageSupported);
        CaptureAnalysisResponse response = _store.AnalyzeTextLayout(new TextLayoutAnalysisRequest
        {
            SourceKind = string.IsNullOrWhiteSpace(sourceKindHint) ? "screenshot" : sourceKindHint,
            ModeHint = modeHint, OriginalFilename = fileName, CapturedEpoch = epoch,
            TzOffsetSecs = tzOffset, NamingStyle = namingStyle, Context = context,
            SpokenNote = spokenNote, ImageStats = ocr.ImageStats, Blocks = ocr.Blocks
        });
        if (response.Ok && response.SensitiveBoxes is { Count: > 0 } boxes)
            return response with { SensitiveBoxes = RefineSensitiveBoxes(boxes, ocr) };
        return response;
    }

    public static string? SafeRenameFile(string sourcePath, string targetFileName)
    {
        if (string.IsNullOrWhiteSpace(sourcePath) || string.IsNullOrWhiteSpace(targetFileName) || !File.Exists(sourcePath)) return null;
        string? dir = Path.GetDirectoryName(sourcePath);
        if (string.IsNullOrWhiteSpace(dir)) return null;
        if (string.Equals(Path.GetFileName(sourcePath), targetFileName, StringComparison.Ordinal)) return sourcePath;

        string direct = Path.Combine(dir, targetFileName);
        if (string.Equals(sourcePath, direct, StringComparison.OrdinalIgnoreCase) && File.Exists(direct))
        {
            string temp = Path.Combine(dir, $".cf_rename_{Guid.NewGuid():N}{Path.GetExtension(targetFileName)}");
            File.Move(sourcePath, temp); File.Move(temp, direct);
            return direct;
        }
        string dst = ScreenshotService.GenerateUniqueFilePath(dir, targetFileName);
        for (int i = 0; i < 3; i++)
        {
            try { File.Move(sourcePath, dst); return dst; }
            catch (IOException) when (i < 2) { Thread.Sleep(100); }
        }
        return null;
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _queue.Writer.TryComplete();
        _disposeCts.Cancel();
        try { _workerTask.Wait(TimeSpan.FromMilliseconds(500)); } catch { }
        _disposeCts.Dispose();
    }

    private async Task ProcessQueueLoopAsync()
    {
        try
        {
            await foreach (PendingJob job in _queue.Reader.ReadAllAsync(_disposeCts.Token).ConfigureAwait(false))
            {
                try { await ProcessSingleJobAsync(job, _disposeCts.Token).ConfigureAwait(false); }
                catch (OperationCanceledException) { break; }
                catch { }
                finally { lock (_inFlightLock) _inFlightPaths.Remove(job.FilePath); }
            }
        }
        catch (OperationCanceledException) { }
    }

    private async Task ProcessSingleJobAsync(PendingJob job, CancellationToken ct)
    {
        AppConfig cfg = _store.Config;
        if ((!job.NotifyOnComplete && !cfg.AutoAnalyzeCapture) || !File.Exists(job.FilePath) || new FileInfo(job.FilePath).Length <= 0) return;

        CaptureAnalysisResponse resp = await AnalyzeMediaFileAsync(job.FilePath, job.Kind, job.Mode, cfg.NamingStyle, job.Context, job.SpokenNote, job.CapturedEpoch, ct).ConfigureAwait(false);
        if (!resp.Ok) return;

        string finalPath = job.FilePath; bool renamed = false;
        if (cfg.RenameAnalyzedFiles && resp.ShouldRename && !string.IsNullOrWhiteSpace(resp.SuggestedFilename)
            && !string.Equals(Path.GetFileName(job.FilePath), resp.SuggestedFilename, StringComparison.Ordinal))
        {
            string? moved = SafeRenameFile(job.FilePath, resp.SuggestedFilename);
            if (!string.IsNullOrWhiteSpace(moved) && !string.Equals(moved, job.FilePath, StringComparison.Ordinal)) { finalPath = moved; renamed = true; }
        }

        _store.ApplyCaptureAnalysisResult(job.FilePath, renamed ? finalPath : null, resp, ResolveCapturedEpoch(finalPath, job.CapturedEpoch));
        bool zh = IsSimplifiedChineseOcrSupported();
        _store.RefreshOcrLanguageSupport(zh);
        if (job.NotifyOnComplete || renamed || !string.IsNullOrWhiteSpace(resp.DisplayTitle))
            AnalysisCompleted?.Invoke(new CaptureAnalysisOutcome(job.FilePath, finalPath, renamed, resp, zh));
    }

    private async Task<OcrRecognitionOutput> RecognizeBgraPixelsAsync(byte[] bgraPixels, int width, int height, int stride, CancellationToken ct)
    {
        bool zh = IsSimplifiedChineseOcrSupported();
        if (width <= 0 || height <= 0 || bgraPixels.Length < stride * height) return new([], string.Empty, zh, false, null);

        var stats = new ImageStatsInput { Width = width, Height = height, GrayscaleStddev = FrameFingerprintHelper.ComputeStdDev(FrameFingerprintHelper.ComputeGray8x8(bgraPixels, width, height, stride)) };
        uint maxDim = OcrEngine.MaxImageDimension > 0 ? OcrEngine.MaxImageDimension : 2600u;
        (byte[] px, int w, int h, int st) = (width > maxDim || height > maxDim) ? DownscaleBgra32(bgraPixels, width, height, stride, (int)maxDim, (int)maxDim) : (bgraPixels, width, height, stride);

        (OcrEngine? engine, bool fallback) = CreateBestOcrEngine(zh);
        if (engine is null) return new([], string.Empty, zh, fallback, stats);

        byte[] tight = EnsureTightlyPackedBgra(px, w, h, st);
        using SoftwareBitmap sb = SoftwareBitmap.CreateCopyFromBuffer(tight.AsBuffer(), BitmapPixelFormat.Bgra8, w, h, BitmapAlphaMode.Premultiplied);
        OcrResult result = await engine.RecognizeAsync(sb).AsTask(ct).ConfigureAwait(false);
        var blocks = new List<OcrBlockInput>();
        var blockWordSpans = new List<IReadOnlyList<OcrWordSpan>>();
        var lines = new List<string>();
        if (result?.Lines is not null)
        {
            foreach (OcrLine line in result.Lines)
            {
                string text = line.Text?.Trim() ?? string.Empty;
                if (string.IsNullOrEmpty(text)) continue;
                lines.Add(text);
                if (line.Words is null || line.Words.Count == 0) continue;
                double minX = double.MaxValue, minY = double.MaxValue, maxX = double.MinValue, maxY = double.MinValue;
                foreach (OcrWord wd in line.Words)
                {
                    var b = wd.BoundingRect;
                    if (b.Width <= 0 || b.Height <= 0) continue;
                    minX = Math.Min(minX, b.X); minY = Math.Min(minY, b.Y);
                    maxX = Math.Max(maxX, b.X + b.Width); maxY = Math.Max(maxY, b.Y + b.Height);
                }
                if (maxX <= minX || maxY <= minY) continue;
                NormalizedOcrBox n = OcrGeometryHelper.NormalizeTopLeftToBottomLeft(minX, minY, maxX - minX, maxY - minY, w, h);
                if (n.W > 0 && n.H > 0)
                {
                    blocks.Add(new() { Text = text, X = n.X, Y = n.Y, W = n.W, H = n.H, Confidence = 0.92 });
                    blockWordSpans.Add(BuildWordSpans(text, line.Words));
                }
            }
        }
        return new(blocks, string.Join(Environment.NewLine, lines), zh, fallback, stats, blockWordSpans, w, h);
    }

    private static List<OcrWordSpan> BuildWordSpans(string lineText, IReadOnlyList<OcrWord> words)
    {
        var spans = new List<OcrWordSpan>(words.Count);
        int cursorUtf16 = 0;
        int cursorScalar = 0;
        foreach (OcrWord wd in words)
        {
            string wt = wd.Text ?? string.Empty;
            if (string.IsNullOrEmpty(wt)) continue;
            int pos = lineText.IndexOf(wt, cursorUtf16, StringComparison.Ordinal);
            if (pos < 0)
            {
                string trimmed = wt.Trim();
                if (string.IsNullOrEmpty(trimmed)) continue;
                pos = lineText.IndexOf(trimmed, cursorUtf16, StringComparison.Ordinal);
                if (pos < 0) continue;
                wt = trimmed;
            }
            cursorScalar += CountUnicodeScalars(lineText, cursorUtf16, pos - cursorUtf16);
            int wordScalarLen = CountUnicodeScalars(lineText, pos, wt.Length);
            int startScalar = cursorScalar;
            int endScalar = startScalar + wordScalarLen;
            spans.Add(new OcrWordSpan(startScalar, endScalar, wd.BoundingRect));
            cursorUtf16 = pos + wt.Length;
            cursorScalar = endScalar;
        }
        return spans;
    }

    private static int CountUnicodeScalars(string s, int start, int length)
    {
        if (length <= 0 || start >= s.Length) return 0;
        int end = Math.Min(s.Length, start + length);
        int count = 0;
        for (int i = start; i < end; i++)
        {
            if (char.IsHighSurrogate(s[i]) && i + 1 < end && char.IsLowSurrogate(s[i + 1]))
                i++;
            count++;
        }
        return count;
    }

    internal static List<SensitiveBox> RefineSensitiveBoxes(IReadOnlyList<SensitiveBox> boxes, OcrRecognitionOutput ocr)
    {
        var result = new List<SensitiveBox>(boxes.Count);
        IReadOnlyList<IReadOnlyList<OcrWordSpan>>? spansByBlock = ocr.BlockWordSpans;
        if (spansByBlock is null || ocr.OcrWidth <= 0 || ocr.OcrHeight <= 0)
        {
            result.AddRange(boxes);
            return result;
        }

        const double padX = 0.004;
        const double padY = 0.002;
        foreach (SensitiveBox box in boxes)
        {
            if (box.BlockIndex is not int bIdx || box.CharStart is not int cStart || box.CharEnd is not int cEnd
                || bIdx < 0 || bIdx >= spansByBlock.Count || cStart < 0 || cEnd <= cStart)
            {
                result.Add(box);
                continue;
            }

            IReadOnlyList<OcrWordSpan> words = spansByBlock[bIdx];
            double minX = double.MaxValue, minY = double.MaxValue, maxX = double.MinValue, maxY = double.MinValue;
            foreach (OcrWordSpan sp in words)
            {
                var r = sp.BoundingRect;
                if (r.Width <= 0 || r.Height <= 0 || sp.StartChar >= cEnd || sp.EndChar <= cStart) continue;
                minX = Math.Min(minX, r.X);
                minY = Math.Min(minY, r.Y);
                maxX = Math.Max(maxX, r.X + r.Width);
                maxY = Math.Max(maxY, r.Y + r.Height);
            }
            if (maxX <= minX || maxY <= minY)
            {
                result.Add(box);
                continue;
            }

            NormalizedOcrBox norm = OcrGeometryHelper.NormalizeTopLeftToBottomLeft(
                minX, minY, maxX - minX, maxY - minY, ocr.OcrWidth, ocr.OcrHeight);
            if (norm.W <= 0.0 || norm.H <= 0.0)
            {
                result.Add(box);
                continue;
            }

            double x0 = Math.Clamp(norm.X - padX, 0.0, 1.0);
            double y0 = Math.Clamp(norm.Y - padY, 0.0, 1.0);
            double x1 = Math.Clamp(norm.X + norm.W + padX, x0, 1.0);
            double y1 = Math.Clamp(norm.Y + norm.H + padY, y0, 1.0);
            if (x1 <= x0 || y1 <= y0)
            {
                result.Add(box);
                continue;
            }
            result.Add(box with { X = x0, Y = y0, W = x1 - x0, H = y1 - y0 });
        }
        return result;
    }

    private async Task<List<VideoFrameInput>> ExtractAndRecognizeVideoFramesAsync(string videoPath, CancellationToken ct)
    {
        var rawFrames = await Task.Run(() => ExtractDeduplicatedVideoFramesSync(videoPath, ct), ct).ConfigureAwait(false);
        var list = new List<VideoFrameInput>(rawFrames.Count);
        foreach (DecodedVideoFrame raw in rawFrames)
        {
            ct.ThrowIfCancellationRequested();
            OcrRecognitionOutput ocr = await RecognizeBgraPixelsAsync(raw.BgraPixels, raw.Width, raw.Height, raw.Width * 4, ct).ConfigureAwait(false);
            list.Add(new() { Weight = raw.Weight, Blocks = ocr.Blocks, ImageStats = ocr.ImageStats });
        }
        return list;
    }

    private static List<DecodedVideoFrame> ExtractDeduplicatedVideoFramesSync(string videoPath, CancellationToken ct)
    {
        var result = new List<DecodedVideoFrame>();
        if (!File.Exists(videoPath)) return result;
        int mfStarted = 0;
        MediaInterop.IMFAttributes? attrs = null;
        MediaInterop.IMFSourceReader? reader = null;
        MediaInterop.IMFMediaType? reqType = null, actualType = null;
        try
        {
            if (MediaInterop.MFStartup(MediaInterop.MF_VERSION, MediaInterop.MFSTARTUP_NOSOCKET) < 0) return result;
            mfStarted = 1;
            if (MediaInterop.MFCreateAttributes(out attrs, 1) >= 0 && attrs is not null)
            {
                Guid k = MediaInterop.MF_SOURCE_READER_ENABLE_VIDEO_PROCESSING;
                _ = attrs.SetUINT32(ref k, 1);
            }
            if (MediaInterop.MFCreateSourceReaderFromURL(videoPath, attrs, out reader) < 0 || reader is null) return result;
            _ = reader.SetStreamSelection(MediaInterop.MF_SOURCE_READER_ALL_STREAMS, false);
            if (reader.SetStreamSelection(MediaInterop.MF_SOURCE_READER_FIRST_VIDEO_STREAM, true) < 0) return result;
            if (MediaInterop.MFCreateMediaType(out reqType) < 0 || reqType is null) return result;

            Guid mk = MediaInterop.MF_MT_MAJOR_TYPE, mv = MediaInterop.MFMediaType_Video, sk = MediaInterop.MF_MT_SUBTYPE, sv = MediaInterop.MFVideoFormat_RGB32;
            _ = reqType.SetGUID(ref mk, ref mv); _ = reqType.SetGUID(ref sk, ref sv);
            if (reader.SetCurrentMediaType(MediaInterop.MF_SOURCE_READER_FIRST_VIDEO_STREAM, IntPtr.Zero, reqType) < 0) return result;
            if (reader.GetCurrentMediaType(MediaInterop.MF_SOURCE_READER_FIRST_VIDEO_STREAM, out actualType) < 0 || actualType is null) return result;
            if (MediaInterop.MFGetAttributeSize(actualType, MediaInterop.MF_MT_FRAME_SIZE, out uint rw, out uint rh) < 0 || rw == 0 || rh == 0) return result;

            int fw = (int)rw, fh = (int)rh, rawStride = fw * 4;
            Guid strideKey = MediaInterop.MF_MT_DEFAULT_STRIDE;
            if (actualType.GetUINT32(ref strideKey, out uint su) >= 0 && unchecked((int)su) != 0) rawStride = unchecked((int)su);

            long durHns = ReadDurationHns(reader);
            double durSecs = durHns / 10_000_000.0;
            if (durSecs <= 0.05) return result;

            byte[]? prevGray = null;
            foreach (double ratio in FrameFingerprintHelper.GetSampleRatios(durSecs))
            {
                ct.ThrowIfCancellationRequested();
                byte[]? bgra = SeekAndReadSingleFrame(reader, Math.Clamp((long)(durHns * ratio), 0L, Math.Max(0L, durHns - 1)), fw, fh, rawStride);
                if (bgra is null) continue;
                int sw = fw, sh = fh;
                if (sw > MaxVideoDecodeWidth || sh > MaxVideoDecodeHeight)
                    (bgra, sw, sh, _) = DownscaleBgra32(bgra, sw, sh, sw * 4, MaxVideoDecodeWidth, MaxVideoDecodeHeight);
                byte[] gray = FrameFingerprintHelper.ComputeGray8x8(bgra, sw, sh, sw * 4);
                if (prevGray is not null && FrameFingerprintHelper.ComputeMad(prevGray, gray) < FrameFingerprintHelper.DuplicateFrameMadThreshold && result.Count > 0)
                {
                    result[^1].Weight += 1;
                    continue;
                }
                prevGray = gray;
                result.Add(new() { BgraPixels = bgra, Width = sw, Height = sh, Weight = 1 });
            }
        }
        catch (OperationCanceledException) { throw; }
        catch { }
        finally
        {
            MediaInterop.SafeReleaseComObject(ref actualType); MediaInterop.SafeReleaseComObject(ref reqType);
            MediaInterop.SafeReleaseComObject(ref reader); MediaInterop.SafeReleaseComObject(ref attrs);
            if (mfStarted != 0) _ = MediaInterop.MFShutdown();
        }
        return result;
    }

    private static long ReadDurationHns(MediaInterop.IMFSourceReader reader)
    {
        MediaInterop.PROPVARIANT p = default;
        try
        {
            Guid k = MediaInterop.MF_PD_DURATION;
            return reader.GetPresentationAttribute(MediaInterop.MF_SOURCE_READER_MEDIASOURCE, ref k, out p) >= 0 && p.TryGetInt64(out long hns) ? Math.Max(0L, hns) : 0L;
        }
        finally { _ = MediaInterop.PropVariantClear(ref p); }
    }

    private static byte[]? SeekAndReadSingleFrame(MediaInterop.IMFSourceReader reader, long targetHns, int w, int h, int rawStride)
    {
        Guid g = Guid.Empty;
        MediaInterop.PROPVARIANT pos = MediaInterop.PROPVARIANT.FromInt64(targetHns);
        if (reader.SetCurrentPosition(ref g, ref pos) < 0) return null;

        for (int i = 0; i < MaxSeekReadAttempts; i++)
        {
            MediaInterop.IMFSample? sample = null;
            MediaInterop.IMFMediaBuffer? buf = null;
            try
            {
                int hr = reader.ReadSample(MediaInterop.MF_SOURCE_READER_FIRST_VIDEO_STREAM, 0, out _, out uint flags, out _, out sample);
                if (hr < 0 || (flags & (MediaInterop.MF_SOURCE_READERF_ERROR | MediaInterop.MF_SOURCE_READERF_ENDOFSTREAM)) != 0) return null;
                if (sample is null || sample.ConvertToContiguousBuffer(out buf) < 0 || buf is null) continue;
                if (buf.Lock(out IntPtr ptr, out _, out uint curLen) < 0 || ptr == IntPtr.Zero) continue;
                try { return CopyRgb32ToTopDownBgra(ptr, curLen, w, h, rawStride); }
                finally { _ = buf.Unlock(); }
            }
            finally { MediaInterop.SafeReleaseComObject(ref buf); MediaInterop.SafeReleaseComObject(ref sample); }
        }
        return null;
    }

    private static byte[]? CopyRgb32ToTopDownBgra(IntPtr ptr, uint len, int w, int h, int rawStride)
    {
        int absS = Math.Abs(rawStride), dstS = w * 4;
        if (absS < dstS || len < (uint)dstS) return null;
        int rows = Math.Min(h, (int)(len / absS));
        if (rows <= 0) return null;
        bool bottomUp = rawStride < 0;
        var dst = new byte[dstS * h]; var rowBuf = new byte[dstS];
        for (int r = 0; r < rows; r++)
        {
            Marshal.Copy(IntPtr.Add(ptr, (bottomUp ? rows - 1 - r : r) * absS), rowBuf, 0, dstS);
            int dstBase = r * dstS;
            System.Buffer.BlockCopy(rowBuf, 0, dst, dstBase, dstS);
            for (int px = 3; px < dstS; px += 4) dst[dstBase + px] = 0xFF;
        }
        return dst;
    }

    private static (OcrEngine? Engine, bool Fallback) CreateBestOcrEngine(bool zhSupported)
    {
        if (zhSupported) { try { var z = OcrEngine.TryCreateFromLanguage(new Language("zh-Hans-CN")); if (z is not null) return (z, false); } catch { } }
        try { var en = new Language("en-US"); if (OcrEngine.IsLanguageSupported(en)) { var e = OcrEngine.TryCreateFromLanguage(en); if (e is not null) return (e, true); } } catch { }
        try { return (OcrEngine.TryCreateFromUserProfileLanguages(), true); } catch { return (null, true); }
    }

    private static (byte[] Pixels, int Width, int Height, int Stride) ExtractBgraPixels(BitmapSource bmp)
    {
        BitmapSource src = bmp.Format == PixelFormats.Pbgra32 ? bmp : new FormatConvertedBitmap(bmp, PixelFormats.Pbgra32, null, 0);
        if (src != bmp && src.CanFreeze) src.Freeze();
        int w = src.PixelWidth, h = src.PixelHeight, stride = checked(w * 4);
        var px = new byte[checked(stride * h)];
        src.CopyPixels(px, stride, 0);
        return (px, w, h, stride);
    }

    private static byte[] EnsureTightlyPackedBgra(byte[] px, int w, int h, int stride)
    {
        int tight = w * 4;
        if (stride == tight && px.Length == tight * h) return px;
        var dst = new byte[tight * h];
        for (int y = 0; y < h; y++) System.Buffer.BlockCopy(px, y * stride, dst, y * tight, tight);
        return dst;
    }

    private static (byte[] Pixels, int Width, int Height, int Stride) DownscaleBgra32(byte[] src, int sw, int sh, int sStride, int maxW, int maxH)
    {
        double scale = Math.Min((double)maxW / sw, (double)maxH / sh);
        if (scale >= 1.0) return (src, sw, sh, sStride);
        int dw = Math.Max(1, (int)Math.Round(sw * scale)), dh = Math.Max(1, (int)Math.Round(sh * scale)), dStride = dw * 4;
        var dst = new byte[dStride * dh];
        double xr = (double)sw / dw, yr = (double)sh / dh;
        for (int y = 0; y < dh; y++)
        {
            int sr = Math.Clamp((int)(y * yr), 0, sh - 1) * sStride, dr = y * dStride;
            for (int x = 0; x < dw; x++)
            {
                int si = sr + Math.Clamp((int)(x * xr), 0, sw - 1) * 4, di = dr + x * 4;
                dst[di] = src[si]; dst[di + 1] = src[si + 1]; dst[di + 2] = src[si + 2]; dst[di + 3] = src[si + 3];
            }
        }
        return (dst, dw, dh, dStride);
    }

    private static ulong ResolveCapturedEpoch(string filePath, ulong? explicitEpoch)
    {
        if (explicitEpoch is ulong ep && ep > 0) return ep;
        try { DateTime utc = File.GetLastWriteTimeUtc(filePath); if (utc.Year >= 2000) return (ulong)new DateTimeOffset(utc, TimeSpan.Zero).ToUnixTimeSeconds(); } catch { }
        return (ulong)DateTimeOffset.UtcNow.ToUnixTimeSeconds();
    }
}
