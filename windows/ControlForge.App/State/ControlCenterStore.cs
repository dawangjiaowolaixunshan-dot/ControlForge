using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.CompilerServices;
using System.Windows;
using System.Windows.Media.Imaging;
using ControlForge.App.Bridge;
using ControlForge.App.Services;

namespace ControlForge.App.State;

/// <summary>
/// 全局桌面状态仓储：承载配置、最近 20 条记录与当前录屏状态，空闲 CPU 占用为 0%（绝不后台轮询外部进程）。
/// </summary>
public sealed class ControlCenterStore : INotifyPropertyChanged
{
    private readonly RustCoreBridge _bridge;
    private AppConfig _config = new();
    private RecorderStateSnapshot _recorder = new();
    private RecordingPhase _recordingPhase = RecordingPhase.Idle;
    private string _recordingMode = string.Empty;
    private ulong _recordingElapsedSecs;
    private string _statusMessage = "已就绪 · 空闲常驻";
    private bool _isBusy;
    private bool _isChineseOcrSupported = true;

    public ControlCenterStore()
        : this(new RustCoreBridge())
    {
    }

    public ControlCenterStore(RustCoreBridge bridge)
    {
        _bridge = bridge;
    }

    public event PropertyChangedEventHandler? PropertyChanged;

    public ObservableCollection<CaptureRecord> History { get; } = [];

    public ObservableCollection<VideoBasketItem> VideoBasket { get; } = [];

    public RustCoreBridge Bridge => _bridge;

    public AppConfig Config
    {
        get => _config;
        private set
        {
            if (_config != value)
            {
                _config = value;
                OnPropertyChanged();
                OnPropertyChanged(nameof(NamingStyle));
            }
        }
    }

    public RecorderStateSnapshot Recorder
    {
        get => _recorder;
        private set
        {
            if (_recorder != value)
            {
                _recorder = value;
                OnPropertyChanged();
                RaiseRecordingStatePropertiesChanged();
            }
        }
    }

    public string StatusMessage
    {
        get => _statusMessage;
        private set
        {
            if (_statusMessage != value)
            {
                _statusMessage = value;
                OnPropertyChanged();
            }
        }
    }

    public bool IsBusy
    {
        get => _isBusy;
        private set
        {
            if (_isBusy != value)
            {
                _isBusy = value;
                OnPropertyChanged();
            }
        }
    }

    public RecordingPhase RecordingPhase => _recordingPhase;

    public bool IsRecording =>
        _recordingPhase == RecordingPhase.Recording
        || string.Equals(Recorder.Phase, "recording", StringComparison.OrdinalIgnoreCase);

    public bool IsStoppingRecording => _recordingPhase == RecordingPhase.Stopping;

    public string RecordingMode => _recordingMode;

    public ulong RecordingElapsedSecs => _recordingElapsedSecs;

    public string RecordingElapsedText => RecordingHudLayout.FormatElapsedTime(_recordingElapsedSecs);

    public string RecordingModeLabel => _recordingMode switch
    {
        "region" => "选区录屏",
        "fullscreen" => "全屏录屏",
        _ => "空闲"
    };

    public bool IsFullscreenRecording =>
        IsRecording && string.Equals(_recordingMode, "fullscreen", StringComparison.OrdinalIgnoreCase);

    public bool IsRegionRecording =>
        IsRecording && string.Equals(_recordingMode, "region", StringComparison.OrdinalIgnoreCase);

    public string FullscreenRecordButtonTitle =>
        IsFullscreenRecording
            ? $"停止全屏 {RecordingElapsedText}"
            : (IsStoppingRecording && string.Equals(_recordingMode, "fullscreen", StringComparison.OrdinalIgnoreCase)
                ? "正在停录..."
                : "全屏录屏");

    public string RegionRecordButtonTitle =>
        IsRegionRecording
            ? $"停止选区 {RecordingElapsedText}"
            : (IsStoppingRecording && string.Equals(_recordingMode, "region", StringComparison.OrdinalIgnoreCase)
                ? "正在停录..."
                : "选区录屏");

    public bool IsHistoryEmpty => History.Count == 0;

    public string HistoryCountText => History.Count == 0
        ? "暂无最近捕获记录"
        : $"最近 {History.Count} 条记录";

    public bool IsBasketEmpty => VideoBasket.Count == 0;

    public int BasketCount => VideoBasket.Count;

    public string BasketCountText => VideoBasket.Count == 0
        ? "AI Agent 素材篮（空）"
        : $"AI Agent 素材篮（{VideoBasket.Count} 项）";

    public bool IsChineseOcrSupported
    {
        get => _isChineseOcrSupported;
        private set
        {
            if (_isChineseOcrSupported != value)
            {
                _isChineseOcrSupported = value;
                OnPropertyChanged();
                OnPropertyChanged(nameof(IsChineseOcrMissing));
            }
        }
    }

    public bool IsChineseOcrMissing => !_isChineseOcrSupported;

    public string NamingStyle => Config.NamingStyle;

    public string RecorderSummaryText
    {
        get
        {
            if (IsStoppingRecording)
            {
                return "正在收尾保存 MP4...";
            }

            if (IsRecording)
            {
                ulong secs = _recordingPhase == RecordingPhase.Recording
                    ? _recordingElapsedSecs
                    : Recorder.ElapsedSecs;
                string label = string.IsNullOrWhiteSpace(_recordingMode) ? "正在录屏" : RecordingModeLabel;
                return $"{label} · {RecordingHudLayout.FormatElapsedTime(secs)}";
            }

            return "空闲就绪 · 零后台轮询";
        }
    }

    public void UpdateRecordingLiveState(RecordingPhase phase, string mode, ulong elapsedSecs)
    {
        bool changed = _recordingPhase != phase
            || !string.Equals(_recordingMode, mode, StringComparison.Ordinal)
            || _recordingElapsedSecs != elapsedSecs;
        if (!changed)
        {
            return;
        }

        _recordingPhase = phase;
        _recordingMode = mode ?? string.Empty;
        _recordingElapsedSecs = elapsedSecs;
        RaiseRecordingStatePropertiesChanged();
    }

    public void Initialize()
    {
        _bridge.Initialize();
        RefreshLight();
    }

    public void Shutdown()
    {
        _bridge.Shutdown();
    }

    public bool RefreshLight()
    {
        IsBusy = true;
        try
        {
            LightSnapshotResponse snap = _bridge.GetLightSnapshot();
            if (!snap.Ok)
            {
                StatusMessage = snap.Message ?? "读取状态快照失败";
                return false;
            }

            if (snap.Config is not null)
            {
                Config = snap.Config;
            }

            if (snap.Recorder is not null)
            {
                Recorder = snap.Recorder;
            }

            SyncHistory(snap.History);
            return true;
        }
        finally
        {
            IsBusy = false;
        }
    }

    public bool UpdateConfig(AppConfigPatch patch, string? customSuccessMessage = null)
    {
        IsBusy = true;
        try
        {
            ConfigUpdateResponse resp = _bridge.UpdateConfig(patch);
            if (!resp.Ok)
            {
                StatusMessage = resp.Message ?? "保存设置失败";
                return false;
            }

            if (resp.Config is not null)
            {
                Config = resp.Config;
            }

            StatusMessage = customSuccessMessage ?? resp.Message ?? "设置已保存";
            return true;
        }
        finally
        {
            IsBusy = false;
        }
    }

    public bool ClearHistory()
    {
        IsBusy = true;
        try
        {
            BasicOperationResponse resp = _bridge.ClearHistory();
            if (!resp.Ok)
            {
                StatusMessage = resp.Message ?? "清空最近记录失败";
                return false;
            }

            History.Clear();
            OnPropertyChanged(nameof(IsHistoryEmpty));
            OnPropertyChanged(nameof(HistoryCountText));
            StatusMessage = resp.Message ?? "最近记录已清空";
            return true;
        }
        finally
        {
            IsBusy = false;
        }
    }

    public bool RegisterCaptureRecord(string kind, string mode, string path, long? durationSecs = null)
    {
        IsBusy = true;
        try
        {
            RegisterCaptureResponse resp = _bridge.RegisterCaptureRecord(kind, mode, path, durationSecs);
            if (!resp.Ok)
            {
                StatusMessage = resp.Message ?? "登记捕获记录失败";
                return false;
            }

            RefreshLight();
            StatusMessage = resp.Message ?? "已记录最近文件";
            return true;
        }
        finally
        {
            IsBusy = false;
        }
    }

    public void SetStatus(string message)
    {
        RunOnUiThread(() => StatusMessage = message);
    }

    public void RefreshOcrLanguageSupport(bool supported)
    {
        RunOnUiThread(() => IsChineseOcrSupported = supported);
    }

    public CaptureAnalysisResponse AnalyzeTextLayout(TextLayoutAnalysisRequest request)
    {
        return _bridge.AnalyzeTextLayout(request);
    }

    public CaptureAnalysisResponse AnalyzeVideoFrames(VideoFramesAnalysisRequest request)
    {
        return _bridge.AnalyzeVideoFrames(request);
    }

    public FormatFilenameResponse FormatCaptureFilename(FormatFilenameRequest request)
    {
        return _bridge.FormatCaptureFilename(request);
    }

    public void ApplyCaptureAnalysisResult(
        string oldPath,
        string? newPath,
        CaptureAnalysisResponse result,
        ulong capturedEpoch = 0)
    {
        if (string.IsNullOrWhiteSpace(oldPath))
        {
            return;
        }

        string effectivePath = !string.IsNullOrWhiteSpace(newPath) && !string.Equals(newPath, oldPath, StringComparison.Ordinal)
            ? newPath!
            : oldPath;

        string? title = NullIfWhiteSpace(result.DisplayTitle);
        string? contentDate = NullIfWhiteSpace(result.ContentDate);
        string? category = NullIfWhiteSpace(result.Category);
        string? appName = NullIfWhiteSpace(result.AppName);
        string? summary = NullIfWhiteSpace(result.Summary);

        _ = _bridge.UpdateCaptureMetadata(
            oldPath: oldPath,
            newPath: string.Equals(effectivePath, oldPath, StringComparison.Ordinal) ? null : effectivePath,
            displayTitle: title,
            contentDate: contentDate,
            category: category,
            appName: appName,
            summary: summary);

        RunOnUiThread(() =>
        {
            VideoBasketItem? basketItem = VideoBasket.FirstOrDefault(item =>
                string.Equals(item.SourcePath, oldPath, StringComparison.OrdinalIgnoreCase));
            if (basketItem is not null)
            {
                basketItem.SourcePath = effectivePath;
                ApplyMetadataToBasketItem(basketItem, result, capturedEpoch);
            }

            _ = RefreshLight();
        });
    }

    public void SyncBatchRenameResults(
        IReadOnlyList<BatchRenamePair> pairs,
        IReadOnlyDictionary<string, CaptureAnalysisResponse>? metadataByOldPath,
        bool isUndo)
    {
        if (pairs.Count == 0)
        {
            return;
        }

        foreach (BatchRenamePair pair in pairs)
        {
            string fromPath = isUndo ? pair.NewPath : pair.OldPath;
            string toPath = isUndo ? pair.OldPath : pair.NewPath;

            CaptureAnalysisResponse? analysis = null;
            if (metadataByOldPath is not null)
            {
                _ = metadataByOldPath.TryGetValue(pair.OldPath, out analysis);
            }

            _ = _bridge.UpdateCaptureMetadata(
                oldPath: fromPath,
                newPath: toPath,
                displayTitle: NullIfWhiteSpace(analysis?.DisplayTitle),
                contentDate: NullIfWhiteSpace(analysis?.ContentDate),
                category: NullIfWhiteSpace(analysis?.Category),
                appName: NullIfWhiteSpace(analysis?.AppName),
                summary: NullIfWhiteSpace(analysis?.Summary));
        }

        RunOnUiThread(() =>
        {
            foreach (BatchRenamePair pair in pairs)
            {
                string fromPath = isUndo ? pair.NewPath : pair.OldPath;
                string toPath = isUndo ? pair.OldPath : pair.NewPath;
                VideoBasketItem? basketItem = VideoBasket.FirstOrDefault(item =>
                    string.Equals(item.SourcePath, fromPath, StringComparison.OrdinalIgnoreCase));
                if (basketItem is not null)
                {
                    basketItem.SourcePath = toPath;
                    if (metadataByOldPath is not null && metadataByOldPath.TryGetValue(pair.OldPath, out CaptureAnalysisResponse? analysis))
                    {
                        ApplyMetadataToBasketItem(basketItem, analysis, 0);
                    }
                }
            }

            _ = RefreshLight();
        });
    }

    public bool IsInBasket(string? path)
    {
        if (string.IsNullOrWhiteSpace(path))
        {
            return false;
        }

        return VideoBasket.Any(item => string.Equals(item.SourcePath, path, StringComparison.OrdinalIgnoreCase));
    }

    public bool ToggleBasketItem(CaptureRecord record)
    {
        if (record is null || string.IsNullOrWhiteSpace(record.Path))
        {
            return false;
        }

        int existingIndex = -1;
        for (int i = 0; i < VideoBasket.Count; i++)
        {
            if (string.Equals(VideoBasket[i].SourcePath, record.Path, StringComparison.OrdinalIgnoreCase))
            {
                existingIndex = i;
                break;
            }
        }

        if (existingIndex >= 0)
        {
            VideoBasket.RemoveAt(existingIndex);
            RaiseBasketChanged();
            SyncHistoryBasketFlags();
            StatusMessage = $"已从 AI Agent 素材篮移除 · {record.FileName}";
            return false;
        }

        if (!File.Exists(record.Path))
        {
            StatusMessage = "原文件不存在，无法加入 AI Agent 素材篮";
            return false;
        }

        string normalizedKind = string.Equals(record.Kind, "recording", StringComparison.OrdinalIgnoreCase)
            ? "recording"
            : (string.Equals(record.Mode, "voice_annotated", StringComparison.OrdinalIgnoreCase)
                ? "annotated"
                : "screenshot");

        string? capturedAt = record.CreatedAtEpoch > 0
            ? DateTimeOffset.FromUnixTimeSeconds((long)record.CreatedAtEpoch).ToLocalTime().ToString("yyyy-MM-dd HH:mm")
            : null;

        VideoBasket.Add(new VideoBasketItem
        {
            SourcePath = record.Path,
            Kind = normalizedKind,
            Note = string.Empty,
            DurationSecs = record.DurationSecs,
            DisplayTitle = NullIfWhiteSpace(record.DisplayTitle),
            Category = NullIfWhiteSpace(record.Category),
            ContentDate = NullIfWhiteSpace(record.ContentDate),
            CapturedAt = capturedAt,
            AppName = NullIfWhiteSpace(record.AppName),
            Summary = NullIfWhiteSpace(record.Summary)
        });

        RaiseBasketChanged();
        SyncHistoryBasketFlags();
        StatusMessage = $"已加入 AI Agent 素材篮（共 {VideoBasket.Count} 项）";
        return true;
    }

    public void RemoveBasketItem(string id)
    {
        for (int i = VideoBasket.Count - 1; i >= 0; i--)
        {
            if (string.Equals(VideoBasket[i].Id, id, StringComparison.Ordinal))
            {
                VideoBasket.RemoveAt(i);
            }
        }

        RaiseBasketChanged();
        SyncHistoryBasketFlags();
        StatusMessage = VideoBasket.Count == 0
            ? "AI Agent 素材篮已清空"
            : $"已更新素材篮（剩余 {VideoBasket.Count} 项）";
    }

    public void MoveBasketItem(string id, int offset)
    {
        int idx = -1;
        for (int i = 0; i < VideoBasket.Count; i++)
        {
            if (string.Equals(VideoBasket[i].Id, id, StringComparison.Ordinal))
            {
                idx = i;
                break;
            }
        }

        if (idx < 0)
        {
            return;
        }

        int target = idx + offset;
        if (target < 0 || target >= VideoBasket.Count)
        {
            return;
        }

        VideoBasket.Move(idx, target);
    }

    public void UpdateBasketNote(string id, string note)
    {
        VideoBasketItem? item = VideoBasket.FirstOrDefault(x => string.Equals(x.Id, id, StringComparison.Ordinal));
        if (item is not null)
        {
            item.Note = note ?? string.Empty;
        }
    }

    public void ClearBasket()
    {
        if (VideoBasket.Count == 0)
        {
            return;
        }

        VideoBasket.Clear();
        RaiseBasketChanged();
        SyncHistoryBasketFlags();
        StatusMessage = "已清空 AI Agent 素材篮";
    }

    public (bool Ok, string Message, ExportedAIBundle? Bundle) ExportVideoBasket(
        bool openFolder = false,
        bool copyPromptToClipboard = true)
    {
        if (VideoBasket.Count == 0)
        {
            string emptyMsg = "素材篮还是空的，请先在上方记录中点击「+素材篮」收集截图或录屏";
            StatusMessage = emptyMsg;
            return (false, emptyMsg, null);
        }

        string baseDir = RecordingService.ResolveRecordingDirectory(Config.RecordingDir);
        try
        {
            Directory.CreateDirectory(baseDir);
            ExportedAIBundle bundle = VideoBasketExporter.ExportBundle(
                VideoBasket.ToList(),
                baseDir,
                copyPromptToClipboard);

            string successMsg = $"已打包 {bundle.ItemCount} 项素材并复制 AI 指令 · {Path.GetFileName(bundle.BundleDir)}";
            StatusMessage = successMsg;

            if (openFolder && Directory.Exists(bundle.BundleDir))
            {
                Process.Start(new ProcessStartInfo("explorer.exe", $"\"{bundle.BundleDir}\"")
                {
                    UseShellExecute = true
                });
            }

            return (true, successMsg, bundle);
        }
        catch (Exception ex)
        {
            string errMsg = $"导出素材包失败：{ex.Message}";
            StatusMessage = errMsg;
            return (false, errMsg, null);
        }
    }

    public bool CopyHistoryImageToClipboard(string path)
    {
        if (string.IsNullOrWhiteSpace(path) || !File.Exists(path))
        {
            StatusMessage = "图片文件不存在，无法复制到剪贴板";
            return false;
        }

        try
        {
            byte[] fileBytes = File.ReadAllBytes(path);
            using var stream = new MemoryStream(fileBytes, writable: false);
            var decoder = BitmapDecoder.Create(
                stream,
                BitmapCreateOptions.PreservePixelFormat,
                BitmapCacheOption.OnLoad);
            if (decoder.Frames.Count == 0)
            {
                StatusMessage = "无法解析图片内容";
                return false;
            }

            BitmapSource frame = decoder.Frames[0];
            if (frame.CanFreeze && !frame.IsFrozen)
            {
                frame.Freeze();
            }

            byte[] pngBytes = string.Equals(Path.GetExtension(path), ".png", StringComparison.OrdinalIgnoreCase)
                ? fileBytes
                : ScreenshotService.EncodePngBytes(frame);

            bool ok = ScreenshotService.CopyImageToClipboard(frame, pngBytes);
            StatusMessage = ok
                ? $"已复制图片到剪贴板 · {Path.GetFileName(path)}"
                : "写入剪贴板失败，请稍后重试";
            return ok;
        }
        catch (Exception ex)
        {
            StatusMessage = $"复制图片失败：{ex.Message}";
            return false;
        }
    }

    public bool OpenInExplorer(string path)
    {
        if (string.IsNullOrWhiteSpace(path))
        {
            StatusMessage = "文件路径为空";
            return false;
        }

        try
        {
            if (File.Exists(path))
            {
                Process.Start(new ProcessStartInfo("explorer.exe", $"/select,\"{path}\"")
                {
                    UseShellExecute = true
                });
                StatusMessage = $"已在资源管理器中定位 · {Path.GetFileName(path)}";
                return true;
            }

            string? dir = Path.GetDirectoryName(path);
            if (!string.IsNullOrWhiteSpace(dir) && Directory.Exists(dir))
            {
                Process.Start(new ProcessStartInfo("explorer.exe", $"\"{dir}\"")
                {
                    UseShellExecute = true
                });
                StatusMessage = "原文件已移动或删除，已打开所在目录";
                return true;
            }

            StatusMessage = "目标文件与所在目录均不存在";
            return false;
        }
        catch (Exception ex)
        {
            StatusMessage = $"打开资源管理器失败：{ex.Message}";
            return false;
        }
    }

    private void SyncHistory(List<CaptureRecord>? items)
    {
        History.Clear();
        if (items is not null)
        {
            foreach (CaptureRecord item in items)
            {
                bool inBasket = IsInBasket(item.Path);
                History.Add(inBasket ? item with { IsInBasket = true } : item);
            }
        }

        OnPropertyChanged(nameof(IsHistoryEmpty));
        OnPropertyChanged(nameof(HistoryCountText));
    }

    private void SyncHistoryBasketFlags()
    {
        for (int i = 0; i < History.Count; i++)
        {
            CaptureRecord record = History[i];
            bool inBasket = IsInBasket(record.Path);
            if (record.IsInBasket != inBasket)
            {
                History[i] = record with { IsInBasket = inBasket };
            }
        }
    }

    private void RaiseBasketChanged()
    {
        OnPropertyChanged(nameof(IsBasketEmpty));
        OnPropertyChanged(nameof(BasketCount));
        OnPropertyChanged(nameof(BasketCountText));
    }

    private static void ApplyMetadataToBasketItem(VideoBasketItem item, CaptureAnalysisResponse result, ulong capturedEpoch)
    {
        if (!string.IsNullOrWhiteSpace(result.DisplayTitle))
        {
            item.DisplayTitle = result.DisplayTitle;
        }
        if (!string.IsNullOrWhiteSpace(result.Category))
        {
            item.Category = result.Category;
        }
        if (!string.IsNullOrWhiteSpace(result.ContentDate))
        {
            item.ContentDate = result.ContentDate;
        }
        if (capturedEpoch > 0)
        {
            item.CapturedAt = DateTimeOffset.FromUnixTimeSeconds((long)capturedEpoch)
                .ToLocalTime()
                .ToString("yyyy-MM-dd HH:mm");
        }
        if (!string.IsNullOrWhiteSpace(result.AppName))
        {
            item.AppName = result.AppName;
        }
        if (!string.IsNullOrWhiteSpace(result.Summary))
        {
            item.Summary = result.Summary;
        }
    }

    private static string? NullIfWhiteSpace(string? value)
    {
        return string.IsNullOrWhiteSpace(value) ? null : value.Trim();
    }

    private static void RunOnUiThread(Action action)
    {
        var dispatcher = Application.Current?.Dispatcher;
        if (dispatcher is null || dispatcher.CheckAccess())
        {
            action();
            return;
        }

        if (!dispatcher.HasShutdownStarted)
        {
            dispatcher.Invoke(action);
        }
    }

    private void RaiseRecordingStatePropertiesChanged()
    {
        OnPropertyChanged(nameof(RecordingPhase));
        OnPropertyChanged(nameof(IsRecording));
        OnPropertyChanged(nameof(IsStoppingRecording));
        OnPropertyChanged(nameof(RecordingMode));
        OnPropertyChanged(nameof(RecordingElapsedSecs));
        OnPropertyChanged(nameof(RecordingElapsedText));
        OnPropertyChanged(nameof(RecordingModeLabel));
        OnPropertyChanged(nameof(IsFullscreenRecording));
        OnPropertyChanged(nameof(IsRegionRecording));
        OnPropertyChanged(nameof(FullscreenRecordButtonTitle));
        OnPropertyChanged(nameof(RegionRecordButtonTitle));
        OnPropertyChanged(nameof(RecorderSummaryText));
    }

    private void OnPropertyChanged([CallerMemberName] string? propertyName = null)
    {
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(propertyName));
    }
}
