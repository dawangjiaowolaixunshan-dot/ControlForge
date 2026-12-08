using System.ComponentModel;
using System.IO;
using System.Runtime.CompilerServices;
using System.Text.Json;
using ControlForge.App.Bridge;
using ControlForge.App.State;

namespace ControlForge.App.Services;

public sealed record BatchRenamePair(string OldPath, string NewPath);
public sealed record BatchUndoOutcome(int RestoredCount, int SkippedCount, IReadOnlyList<BatchRenamePair> RestoredPairs);

public sealed class BatchOrganizerItem(
    string originalPath, string sourceKind, CaptureAnalysisResponse analysis, ulong capturedEpoch,
    int tzOffsetSecs, string suggestedFileName, bool isSelected, string? skipReason) : INotifyPropertyChanged
{
    private string _originalPath = originalPath, _suggestedFileName = suggestedFileName;
    private bool _isSelected = isSelected;
    private string? _skipReason = skipReason;

    public event PropertyChangedEventHandler? PropertyChanged;
    public string Id { get; } = Guid.NewGuid().ToString();
    public string SourceKind { get; } = sourceKind;
    public CaptureAnalysisResponse Analysis { get; } = analysis;
    public ulong CapturedEpoch { get; } = capturedEpoch;
    public int TzOffsetSecs { get; } = tzOffsetSecs;

    public string OriginalPath
    {
        get => _originalPath;
        set
        {
            if (string.Equals(_originalPath, value, StringComparison.Ordinal)) return;
            _originalPath = value;
            foreach (var p in new[] { nameof(OriginalPath), nameof(OriginalFileName), nameof(HasNameChange), nameof(CanSelect), nameof(TooltipText) }) OnPropertyChanged(p);
        }
    }

    public string SuggestedFileName
    {
        get => _suggestedFileName;
        set
        {
            if (string.Equals(_suggestedFileName, value, StringComparison.Ordinal)) return;
            _suggestedFileName = value;
            foreach (var p in new[] { nameof(SuggestedFileName), nameof(HasNameChange), nameof(CanSelect) }) OnPropertyChanged(p);
        }
    }

    public bool IsSelected { get => _isSelected; set { bool eff = value && CanSelect; if (_isSelected != eff) { _isSelected = eff; OnPropertyChanged(); } } }

    public string? SkipReason
    {
        get => _skipReason;
        set
        {
            if (string.Equals(_skipReason, value, StringComparison.Ordinal)) return;
            _skipReason = value;
            foreach (var p in new[] { nameof(SkipReason), nameof(StatusDisplay), nameof(IsSuccessStatus), nameof(IsWarningStatus) }) OnPropertyChanged(p);
        }
    }

    public string OriginalFileName => Path.GetFileName(_originalPath);
    public bool HasNameChange => !string.Equals(OriginalFileName, SuggestedFileName, StringComparison.Ordinal);
    public bool CanSelect => Analysis.ShouldRename && HasNameChange;
    public string CategoryDisplay => !string.IsNullOrWhiteSpace(Analysis.Category) ? Analysis.Category! : (SourceKind.Contains("recording", StringComparison.OrdinalIgnoreCase) ? "录屏" : "截屏");
    public string CapturedTimeDisplay => CapturedEpoch == 0 ? "拍摄 --" : $"拍摄 {DateTimeOffset.FromUnixTimeSeconds((long)CapturedEpoch).ToLocalTime():yyyy-MM-dd HH:mm}";
    public bool HasContentDate => !string.IsNullOrWhiteSpace(Analysis.ContentDate);
    public string ContentDateDisplay => HasContentDate ? $"内容 {Analysis.ContentDate}" : string.Empty;
    public string StatusDisplay => !string.IsNullOrWhiteSpace(SkipReason) ? SkipReason! : $"置信 {(int)Math.Round(Analysis.Confidence * 100)}%";
    public bool IsSuccessStatus => SkipReason?.Contains('✓') == true;
    public bool IsWarningStatus => !IsSuccessStatus && !string.IsNullOrWhiteSpace(SkipReason);
    public string TooltipText => string.IsNullOrWhiteSpace(Analysis.Summary) ? OriginalFileName : $"{OriginalFileName}\n摘要：{Analysis.Summary}";
    private void OnPropertyChanged([CallerMemberName] string? p = null) => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(p));
}

public sealed class BatchOrganizerService(ControlCenterStore store, OcrAnalysisService ocrService)
{
    private static readonly HashSet<string> ImgExts = new(StringComparer.OrdinalIgnoreCase) { "png", "jpg", "jpeg", "webp", "bmp", "tiff", "tif", "gif" };
    private static readonly HashSet<string> VidExts = new(StringComparer.OrdinalIgnoreCase) { "mp4", "mov", "m4v" };
    private readonly ControlCenterStore _store = store ?? throw new ArgumentNullException(nameof(store));
    private readonly OcrAnalysisService _ocrService = ocrService ?? throw new ArgumentNullException(nameof(ocrService));

    public static bool IsSupportedImageExtension(string? ext) => !string.IsNullOrWhiteSpace(ext) && ImgExts.Contains(ext.Trim().TrimStart('.'));
    public static bool IsSupportedVideoExtension(string? ext) => !string.IsNullOrWhiteSpace(ext) && VidExts.Contains(ext.Trim().TrimStart('.'));
    public static bool IsSupportedMediaExtension(string? ext) => IsSupportedImageExtension(ext) || IsSupportedVideoExtension(ext);

    public static string InferSourceKind(string filePath)
    {
        string name = Path.GetFileName(filePath);
        if (IsSupportedVideoExtension(Path.GetExtension(filePath))) return name.StartsWith("内录", StringComparison.Ordinal) ? "sysaudio_recording" : "recording";
        return name.StartsWith("口播", StringComparison.Ordinal) ? "voice_annotated" : "screenshot";
    }

    public static IReadOnlyList<string> ScanFolder(string folderPath)
    {
        if (string.IsNullOrWhiteSpace(folderPath) || !Directory.Exists(folderPath)) return [];
        try
        {
            const FileAttributes skip = FileAttributes.Hidden | FileAttributes.System | FileAttributes.ReparsePoint | FileAttributes.Directory;
            var list = new DirectoryInfo(folderPath).EnumerateFiles("*", SearchOption.TopDirectoryOnly)
                .Where(f => !f.Name.StartsWith('.') && (f.Attributes & skip) == 0 && f.Length > 0 && IsSupportedMediaExtension(f.Extension))
                .Select(f => f.FullName).ToList();
            list.Sort(StringComparer.OrdinalIgnoreCase);
            return list;
        }
        catch { return []; }
    }

    public async Task<IReadOnlyList<BatchOrganizerItem>> ScanAndAnalyzeStreamAsync(
        string folderPath, string namingStyle, Action<int>? onTotalKnown, Action<BatchOrganizerItem, int, int>? onItemEvaluated, CancellationToken ct)
    {
        var files = await Task.Run(() => ScanFolder(folderPath), ct).ConfigureAwait(false);
        ct.ThrowIfCancellationRequested();
        onTotalKnown?.Invoke(files.Count);
        var res = new List<BatchOrganizerItem>(files.Count);
        for (int i = 0; i < files.Count; i++)
        {
            ct.ThrowIfCancellationRequested();
            var item = await EvaluateFileAsync(files[i], namingStyle, ct).ConfigureAwait(false);
            res.Add(item); onItemEvaluated?.Invoke(item, i + 1, files.Count);
        }
        return res;
    }

    public async Task<BatchOrganizerItem> EvaluateFileAsync(string filePath, string namingStyle, CancellationToken ct)
    {
        string kind = InferSourceKind(filePath);
        ulong epoch = ResolveFileTimestampEpoch(filePath);
        int tz = (int)TimeZoneInfo.Local.GetUtcOffset(DateTimeOffset.Now).TotalSeconds;
        CaptureAnalysisResponse analysis;
        try { analysis = await _ocrService.AnalyzeMediaFileAsync(filePath, kind, null, namingStyle, null, null, epoch, ct).ConfigureAwait(false); }
        catch (OperationCanceledException) { throw; }
        catch (Exception ex) { analysis = new CaptureAnalysisResponse { Ok = false, Message = ex.Message, ShouldRename = false, SuggestedFilename = Path.GetFileName(filePath) }; }

        string orig = Path.GetFileName(filePath);
        string sug = analysis.Ok && !string.IsNullOrWhiteSpace(analysis.SuggestedFilename) ? analysis.SuggestedFilename! : orig;
        bool changed = !string.Equals(orig, sug, StringComparison.Ordinal);
        string? skip = !analysis.Ok ? "解码/分析跳过" : !analysis.ShouldRename ? "低置信度，保留原名" : !changed ? "名称已规范" : null;
        return new BatchOrganizerItem(filePath, kind, analysis, epoch, tz, sug, analysis.Ok && analysis.ShouldRename && changed, skip);
    }

    public void RecomputeSuggestions(IList<BatchOrganizerItem> items, string namingStyle) => RecomputeSuggestions(items, namingStyle, _store.FormatCaptureFilename);

    public static void RecomputeSuggestions(IList<BatchOrganizerItem> items, string namingStyle, Func<FormatFilenameRequest, FormatFilenameResponse> formatter)
    {
        ArgumentNullException.ThrowIfNull(items); ArgumentNullException.ThrowIfNull(formatter);
        foreach (var it in items.Where(x => x.Analysis.Ok))
        {
            var resp = formatter(new FormatFilenameRequest
            {
                OriginalFilename = it.OriginalFileName, NamingStyle = namingStyle, SourceKind = it.SourceKind,
                CapturedEpoch = it.CapturedEpoch, TzOffsetSecs = it.TzOffsetSecs,
                Analysis = new FormatAnalysisInput { DisplayTitle = it.Analysis.DisplayTitle, Category = it.Analysis.Category, ContentDate = it.Analysis.ContentDate, Confidence = it.Analysis.Confidence, ShouldRename = it.Analysis.ShouldRename }
            });
            string next = resp.Ok && !string.IsNullOrWhiteSpace(resp.SuggestedFilename) ? resp.SuggestedFilename! : it.OriginalFileName;
            it.SuggestedFileName = next;
            bool changed = !string.Equals(it.OriginalFileName, next, StringComparison.Ordinal);
            if (!it.Analysis.ShouldRename || !resp.ShouldRename) { it.SkipReason = "低置信度，保留原名"; it.IsSelected = false; }
            else if (!changed) { it.SkipReason = "名称已规范"; it.IsSelected = false; }
            else { it.SkipReason = null; it.IsSelected = true; }
        }
    }

    public static List<BatchRenamePair> ExecuteBatchRename(IEnumerable<BatchOrganizerItem> items)
    {
        if (items is null) return [];
        var reqPairs = items.Where(it => it.IsSelected && it.HasNameChange)
            .Select(it => new { from = it.OriginalPath, to = Path.Combine(Path.GetDirectoryName(it.OriginalPath) ?? string.Empty, it.SuggestedFileName) })
            .ToList();
        if (reqPairs.Count == 0) return [];
        string raw = RustCoreBridge.CallJsonEndpoint(new { mode = "rename", pairs = reqPairs }, NativeMethods.cf_batch_rename_json);
        using var doc = JsonDocument.Parse(raw);
        var list = new List<BatchRenamePair>();
        if (doc.RootElement.TryGetProperty("applied", out var arr))
        {
            foreach (var el in arr.EnumerateArray())
            {
                string f = el.GetProperty("from").GetString() ?? string.Empty, t = el.GetProperty("to").GetString() ?? string.Empty;
                if (!string.IsNullOrWhiteSpace(t) && !string.Equals(f, t, StringComparison.Ordinal)) list.Add(new BatchRenamePair(f, t));
            }
        }
        return list;
    }

    public static BatchUndoOutcome UndoBatchRename(IReadOnlyList<BatchRenamePair> pairs)
    {
        if (pairs is null || pairs.Count == 0) return new BatchUndoOutcome(0, 0, []);
        var reqPairs = pairs.Select(p => new { from = p.OldPath, to = p.NewPath }).ToList();
        string raw = RustCoreBridge.CallJsonEndpoint(new { mode = "undo", pairs = reqPairs }, NativeMethods.cf_batch_rename_json);
        using var doc = JsonDocument.Parse(raw);
        var root = doc.RootElement;
        var restored = new List<BatchRenamePair>();
        if (root.TryGetProperty("applied", out var arr))
        {
            foreach (var el in arr.EnumerateArray())
                restored.Add(new BatchRenamePair(el.GetProperty("to").GetString() ?? string.Empty, el.GetProperty("from").GetString() ?? string.Empty));
        }
        int ok = root.TryGetProperty("succeeded", out var s) ? s.GetInt32() : restored.Count;
        int skip = root.TryGetProperty("failed", out var f) ? f.GetInt32() : (pairs.Count - ok);
        return new BatchUndoOutcome(ok, skip, restored);
    }

    public static ulong ResolveFileTimestampEpoch(string filePath)
    {
        try { var utc = File.GetLastWriteTimeUtc(filePath); if (utc.Year >= 2000) return (ulong)new DateTimeOffset(utc, TimeSpan.Zero).ToUnixTimeSeconds(); }
        catch { }
        return (ulong)DateTimeOffset.UtcNow.ToUnixTimeSeconds();
    }
}
