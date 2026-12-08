using System.ComponentModel;
using System.IO;
using System.Runtime.CompilerServices;
using ControlForge.App.Bridge;
using ControlForge.App.State;

namespace ControlForge.App.Services;

public sealed record BatchRenamePair(string OldPath, string NewPath);

public sealed record BatchUndoOutcome(
    int RestoredCount,
    int SkippedCount,
    IReadOnlyList<BatchRenamePair> RestoredPairs);

/// <summary>
/// 批量整理预览列表条目（支持流式追加、实时切换命名风格与复选框绑定）。
/// </summary>
public sealed class BatchOrganizerItem : INotifyPropertyChanged
{
    private string _originalPath;
    private string _suggestedFileName;
    private bool _isSelected;
    private string? _skipReason;

    public BatchOrganizerItem(
        string originalPath,
        string sourceKind,
        CaptureAnalysisResponse analysis,
        ulong capturedEpoch,
        int tzOffsetSecs,
        string suggestedFileName,
        bool isSelected,
        string? skipReason)
    {
        _originalPath = originalPath;
        SourceKind = sourceKind;
        Analysis = analysis;
        CapturedEpoch = capturedEpoch;
        TzOffsetSecs = tzOffsetSecs;
        _suggestedFileName = suggestedFileName;
        _isSelected = isSelected;
        _skipReason = skipReason;
    }

    public event PropertyChangedEventHandler? PropertyChanged;

    public string Id { get; } = Guid.NewGuid().ToString();

    public string OriginalPath
    {
        get => _originalPath;
        set
        {
            if (!string.Equals(_originalPath, value, StringComparison.Ordinal))
            {
                _originalPath = value;
                OnPropertyChanged();
                OnPropertyChanged(nameof(OriginalFileName));
                OnPropertyChanged(nameof(HasNameChange));
                OnPropertyChanged(nameof(CanSelect));
                OnPropertyChanged(nameof(TooltipText));
            }
        }
    }

    public string OriginalFileName => Path.GetFileName(_originalPath);

    public string SourceKind { get; }

    public CaptureAnalysisResponse Analysis { get; }

    public ulong CapturedEpoch { get; }

    public int TzOffsetSecs { get; }

    public string SuggestedFileName
    {
        get => _suggestedFileName;
        set
        {
            if (!string.Equals(_suggestedFileName, value, StringComparison.Ordinal))
            {
                _suggestedFileName = value;
                OnPropertyChanged();
                OnPropertyChanged(nameof(HasNameChange));
                OnPropertyChanged(nameof(CanSelect));
            }
        }
    }

    public bool IsSelected
    {
        get => _isSelected;
        set
        {
            bool effective = value && CanSelect;
            if (_isSelected != effective)
            {
                _isSelected = effective;
                OnPropertyChanged();
            }
        }
    }

    public string? SkipReason
    {
        get => _skipReason;
        set
        {
            if (!string.Equals(_skipReason, value, StringComparison.Ordinal))
            {
                _skipReason = value;
                OnPropertyChanged();
                OnPropertyChanged(nameof(StatusDisplay));
                OnPropertyChanged(nameof(IsSuccessStatus));
                OnPropertyChanged(nameof(IsWarningStatus));
            }
        }
    }

    public bool HasNameChange =>
        !string.Equals(OriginalFileName, SuggestedFileName, StringComparison.Ordinal);

    public bool CanSelect => Analysis.ShouldRename && HasNameChange;

    public string CategoryDisplay => !string.IsNullOrWhiteSpace(Analysis.Category)
        ? Analysis.Category!
        : (SourceKind.Contains("recording", StringComparison.OrdinalIgnoreCase) ? "录屏" : "截屏");

    public string CapturedTimeDisplay
    {
        get
        {
            if (CapturedEpoch == 0)
            {
                return "拍摄 --";
            }

            DateTimeOffset local = DateTimeOffset.FromUnixTimeSeconds((long)CapturedEpoch).ToLocalTime();
            return $"拍摄 {local:yyyy-MM-dd HH:mm}";
        }
    }

    public bool HasContentDate => !string.IsNullOrWhiteSpace(Analysis.ContentDate);

    public string ContentDateDisplay => HasContentDate ? $"内容 {Analysis.ContentDate}" : string.Empty;

    public string StatusDisplay => !string.IsNullOrWhiteSpace(SkipReason)
        ? SkipReason!
        : $"置信 {(int)Math.Round(Analysis.Confidence * 100)}%";

    public bool IsSuccessStatus => SkipReason?.Contains('✓') == true;

    public bool IsWarningStatus => !IsSuccessStatus && !string.IsNullOrWhiteSpace(SkipReason);

    public string TooltipText => string.IsNullOrWhiteSpace(Analysis.Summary)
        ? OriginalFileName
        : $"{OriginalFileName}\n摘要：{Analysis.Summary}";

    private void OnPropertyChanged([CallerMemberName] string? propertyName = null)
    {
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(propertyName));
    }
}

/// <summary>
/// 旧文件批量整理引擎：安全单层扫描、流式分析、毫秒级重算命名风格、防重名改名与一键逆序撤销。
/// </summary>
public sealed class BatchOrganizerService
{
    private static readonly HashSet<string> SupportedImageExtensions = new(StringComparer.OrdinalIgnoreCase)
    {
        "png", "jpg", "jpeg", "webp", "bmp", "tiff", "tif", "gif"
    };

    private static readonly HashSet<string> SupportedVideoExtensions = new(StringComparer.OrdinalIgnoreCase)
    {
        "mp4", "mov", "m4v"
    };

    private readonly ControlCenterStore _store;
    private readonly OcrAnalysisService _ocrService;

    public BatchOrganizerService(ControlCenterStore store, OcrAnalysisService ocrService)
    {
        _store = store ?? throw new ArgumentNullException(nameof(store));
        _ocrService = ocrService ?? throw new ArgumentNullException(nameof(ocrService));
    }

    public static bool IsSupportedImageExtension(string? extensionWithoutDot)
    {
        if (string.IsNullOrWhiteSpace(extensionWithoutDot))
        {
            return false;
        }
        return SupportedImageExtensions.Contains(extensionWithoutDot.Trim().TrimStart('.'));
    }

    public static bool IsSupportedVideoExtension(string? extensionWithoutDot)
    {
        if (string.IsNullOrWhiteSpace(extensionWithoutDot))
        {
            return false;
        }
        return SupportedVideoExtensions.Contains(extensionWithoutDot.Trim().TrimStart('.'));
    }

    public static bool IsSupportedMediaExtension(string? extensionWithoutDot)
    {
        return IsSupportedImageExtension(extensionWithoutDot) || IsSupportedVideoExtension(extensionWithoutDot);
    }

    public static string InferSourceKind(string filePath)
    {
        string fileName = Path.GetFileName(filePath);
        string ext = Path.GetExtension(filePath).TrimStart('.');
        if (IsSupportedVideoExtension(ext))
        {
            return fileName.StartsWith("内录", StringComparison.Ordinal)
                ? "sysaudio_recording"
                : "recording";
        }

        if (fileName.StartsWith("口播", StringComparison.Ordinal))
        {
            return "voice_annotated";
        }

        return "screenshot";
    }

    /// <summary>
    /// 安全单层扫描：仅扫描当前目录层，严格排除隐藏文件（含点号前缀）、系统属性、重解析点/符号链接及 0 字节文件。
    /// </summary>
    public static IReadOnlyList<string> ScanFolder(string folderPath)
    {
        if (string.IsNullOrWhiteSpace(folderPath) || !Directory.Exists(folderPath))
        {
            return [];
        }

        try
        {
            var dirInfo = new DirectoryInfo(folderPath);
            var matched = new List<string>();

            foreach (FileInfo file in dirInfo.EnumerateFiles("*", SearchOption.TopDirectoryOnly))
            {
                if (file.Name.StartsWith('.'))
                {
                    continue;
                }

                FileAttributes attrs = file.Attributes;
                if ((attrs & FileAttributes.Hidden) != 0
                    || (attrs & FileAttributes.System) != 0
                    || (attrs & FileAttributes.ReparsePoint) != 0
                    || (attrs & FileAttributes.Directory) != 0)
                {
                    continue;
                }

                if (file.Length <= 0)
                {
                    continue;
                }

                string ext = file.Extension.TrimStart('.');
                if (!IsSupportedMediaExtension(ext))
                {
                    continue;
                }

                matched.Add(file.FullName);
            }

            matched.Sort(StringComparer.OrdinalIgnoreCase);
            return matched;
        }
        catch
        {
            return [];
        }
    }

    /// <summary>
    /// 按指定目录流式扫描并逐条离线分析，支持 CancellationToken 防串台中断。
    /// </summary>
    public async Task<IReadOnlyList<BatchOrganizerItem>> ScanAndAnalyzeStreamAsync(
        string folderPath,
        string namingStyle,
        Action<int>? onTotalKnown,
        Action<BatchOrganizerItem, int, int>? onItemEvaluated,
        CancellationToken cancellationToken)
    {
        IReadOnlyList<string> files = await Task.Run(() => ScanFolder(folderPath), cancellationToken).ConfigureAwait(false);
        cancellationToken.ThrowIfCancellationRequested();

        onTotalKnown?.Invoke(files.Count);
        if (files.Count == 0)
        {
            return [];
        }

        var evaluatedItems = new List<BatchOrganizerItem>(files.Count);
        for (int index = 0; index < files.Count; index++)
        {
            cancellationToken.ThrowIfCancellationRequested();
            BatchOrganizerItem item = await EvaluateFileAsync(files[index], namingStyle, cancellationToken)
                .ConfigureAwait(false);
            evaluatedItems.Add(item);
            onItemEvaluated?.Invoke(item, index + 1, files.Count);
        }

        return evaluatedItems;
    }

    public async Task<BatchOrganizerItem> EvaluateFileAsync(
        string filePath,
        string namingStyle,
        CancellationToken cancellationToken)
    {
        string sourceKind = InferSourceKind(filePath);
        ulong capturedEpoch = ResolveFileTimestampEpoch(filePath);
        int tzOffsetSecs = (int)TimeZoneInfo.Local.GetUtcOffset(DateTimeOffset.Now).TotalSeconds;

        CaptureAnalysisResponse analysis;
        try
        {
            analysis = await _ocrService.AnalyzeMediaFileAsync(
                filePath: filePath,
                sourceKindHint: sourceKind,
                modeHint: null,
                namingStyle: namingStyle,
                context: null,
                spokenNote: null,
                capturedEpoch: capturedEpoch,
                cancellationToken: cancellationToken).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            throw;
        }
        catch (Exception ex)
        {
            analysis = new CaptureAnalysisResponse
            {
                Ok = false,
                Message = ex.Message,
                ShouldRename = false,
                SuggestedFilename = Path.GetFileName(filePath)
            };
        }

        string originalName = Path.GetFileName(filePath);
        string suggested = analysis.Ok && !string.IsNullOrWhiteSpace(analysis.SuggestedFilename)
            ? analysis.SuggestedFilename!
            : originalName;

        bool changed = !string.Equals(originalName, suggested, StringComparison.Ordinal);
        string? skipReason;
        if (!analysis.Ok)
        {
            skipReason = "解码/分析跳过";
        }
        else if (!analysis.ShouldRename)
        {
            skipReason = "低置信度，保留原名";
        }
        else if (!changed)
        {
            skipReason = "名称已规范";
        }
        else
        {
            skipReason = null;
        }

        bool selected = analysis.Ok && analysis.ShouldRename && changed;
        return new BatchOrganizerItem(
            originalPath: filePath,
            sourceKind: sourceKind,
            analysis: analysis,
            capturedEpoch: capturedEpoch,
            tzOffsetSecs: tzOffsetSecs,
            suggestedFileName: suggested,
            isSelected: selected,
            skipReason: skipReason);
    }

    /// <summary>
    /// 切换命名风格时直接调用 Rust cf_format_capture_filename_json 毫秒级重算建议名，绝不重复跑 OCR。
    /// </summary>
    public void RecomputeSuggestions(IList<BatchOrganizerItem> items, string namingStyle)
    {
        RecomputeSuggestions(items, namingStyle, _store.FormatCaptureFilename);
    }

    public static void RecomputeSuggestions(
        IList<BatchOrganizerItem> items,
        string namingStyle,
        Func<FormatFilenameRequest, FormatFilenameResponse> formatter)
    {
        ArgumentNullException.ThrowIfNull(items);
        ArgumentNullException.ThrowIfNull(formatter);

        foreach (BatchOrganizerItem item in items)
        {
            if (!item.Analysis.Ok)
            {
                continue;
            }

            var req = new FormatFilenameRequest
            {
                OriginalFilename = item.OriginalFileName,
                NamingStyle = namingStyle,
                SourceKind = item.SourceKind,
                CapturedEpoch = item.CapturedEpoch,
                TzOffsetSecs = item.TzOffsetSecs,
                Analysis = new FormatAnalysisInput
                {
                    DisplayTitle = item.Analysis.DisplayTitle,
                    Category = item.Analysis.Category,
                    ContentDate = item.Analysis.ContentDate,
                    Confidence = item.Analysis.Confidence,
                    ShouldRename = item.Analysis.ShouldRename
                }
            };

            FormatFilenameResponse resp = formatter(req);
            string nextName = resp.Ok && !string.IsNullOrWhiteSpace(resp.SuggestedFilename)
                ? resp.SuggestedFilename!
                : item.OriginalFileName;

            item.SuggestedFileName = nextName;
            bool changed = !string.Equals(item.OriginalFileName, nextName, StringComparison.Ordinal);

            if (!item.Analysis.ShouldRename || !resp.ShouldRename)
            {
                item.SkipReason = "低置信度，保留原名";
                item.IsSelected = false;
            }
            else if (!changed)
            {
                item.SkipReason = "名称已规范";
                item.IsSelected = false;
            }
            else
            {
                item.SkipReason = null;
                item.IsSelected = true;
            }
        }
    }

    /// <summary>
    /// 防重名执行批量改名并记录真实 OldPath -> NewPath 映射，供一键逆序撤销使用。
    /// </summary>
    public static List<BatchRenamePair> ExecuteBatchRename(IEnumerable<BatchOrganizerItem> items)
    {
        var applied = new List<BatchRenamePair>();
        if (items is null)
        {
            return applied;
        }

        foreach (BatchOrganizerItem item in items)
        {
            if (!item.IsSelected || !item.HasNameChange)
            {
                continue;
            }

            string? renamedPath = OcrAnalysisService.SafeRenameFile(item.OriginalPath, item.SuggestedFileName);
            if (!string.IsNullOrWhiteSpace(renamedPath)
                && !string.Equals(renamedPath, item.OriginalPath, StringComparison.Ordinal))
            {
                applied.Add(new BatchRenamePair(item.OriginalPath, renamedPath));
            }
        }

        return applied;
    }

    /// <summary>
    /// 一键逆序撤销本次批量改名：将 NewPath 恢复为 OldPath；若原路径已被其他文件占用则安全跳过并统计。
    /// </summary>
    public static BatchUndoOutcome UndoBatchRename(IReadOnlyList<BatchRenamePair> pairs)
    {
        if (pairs is null || pairs.Count == 0)
        {
            return new BatchUndoOutcome(0, 0, []);
        }

        int restored = 0;
        int skipped = 0;
        var restoredPairs = new List<BatchRenamePair>();

        for (int i = pairs.Count - 1; i >= 0; i--)
        {
            BatchRenamePair pair = pairs[i];
            if (!File.Exists(pair.NewPath))
            {
                skipped++;
                continue;
            }

            // 若原路径已被其他文件占用，严禁覆盖，安全跳过并计数
            if (File.Exists(pair.OldPath)
                && !string.Equals(pair.OldPath, pair.NewPath, StringComparison.OrdinalIgnoreCase))
            {
                skipped++;
                continue;
            }

            try
            {
                if (string.Equals(pair.OldPath, pair.NewPath, StringComparison.OrdinalIgnoreCase))
                {
                    string dir = Path.GetDirectoryName(pair.OldPath) ?? string.Empty;
                    string tempPath = Path.Combine(dir, $".cf_undo_{Guid.NewGuid():N}{Path.GetExtension(pair.OldPath)}");
                    File.Move(pair.NewPath, tempPath);
                    File.Move(tempPath, pair.OldPath);
                }
                else
                {
                    File.Move(pair.NewPath, pair.OldPath);
                }

                restored++;
                restoredPairs.Add(pair);
            }
            catch
            {
                skipped++;
            }
        }

        return new BatchUndoOutcome(restored, skipped, restoredPairs);
    }

    public static ulong ResolveFileTimestampEpoch(string filePath)
    {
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
            // 忽略异常回退当前时间
        }

        return (ulong)DateTimeOffset.UtcNow.ToUnixTimeSeconds();
    }
}
