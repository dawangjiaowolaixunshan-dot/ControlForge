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

public sealed class ControlCenterStore(RustCoreBridge bridge) : INotifyPropertyChanged
{
    private readonly RustCoreBridge _bridge = bridge;
    private AppConfig _config = new();
    private RecorderStateSnapshot _recorder = new();
    private RecordingPhase _recordingPhase = RecordingPhase.Idle;
    private string _recordingMode = string.Empty;
    private ulong _recordingElapsedSecs;
    private string _statusMessage = "已就绪 · 空闲常驻";
    private bool _isBusy;
    private bool _isChineseOcrSupported = true;
    private string _historyFilter = string.Empty;
    private List<CaptureRecord> _allHistory = [];

    public ControlCenterStore() : this(new RustCoreBridge()) { }
    public event PropertyChangedEventHandler? PropertyChanged;

    public ObservableCollection<CaptureRecord> History { get; } = [];
    public ObservableCollection<VideoBasketItem> VideoBasket { get; } = [];
    public RustCoreBridge Bridge => _bridge;

    public AppConfig Config { get => _config; private set { if (Set(ref _config, value)) OnPropertyChanged(nameof(NamingStyle)); } }
    public RecorderStateSnapshot Recorder { get => _recorder; private set { if (Set(ref _recorder, value)) RaiseRecChanged(); } }
    public string StatusMessage { get => _statusMessage; private set => Set(ref _statusMessage, value); }
    public bool IsBusy { get => _isBusy; private set => Set(ref _isBusy, value); }
    public bool IsChineseOcrSupported { get => _isChineseOcrSupported; private set { if (Set(ref _isChineseOcrSupported, value)) OnPropertyChanged(nameof(IsChineseOcrMissing)); } }
    public bool IsChineseOcrMissing => !_isChineseOcrSupported;
    public string NamingStyle => Config.NamingStyle;
    public string HistoryFilter { get => _historyFilter; set { if (Set(ref _historyFilter, value ?? string.Empty)) ApplyHistoryFilter(); } }

    public RecordingPhase RecordingPhase => _recordingPhase;
    public bool IsRecording => _recordingPhase == RecordingPhase.Recording || string.Equals(Recorder.Phase, "recording", StringComparison.OrdinalIgnoreCase);
    public bool IsStoppingRecording => _recordingPhase == RecordingPhase.Stopping;
    public string RecordingMode => _recordingMode;
    public ulong RecordingElapsedSecs => _recordingElapsedSecs;
    public string RecordingElapsedText => RecordingHudLayout.FormatElapsedTime(_recordingElapsedSecs);
    public string RecordingModeLabel => _recordingMode switch { "region" => "选区录屏", "fullscreen" => "全屏录屏", _ => "空闲" };
    public bool IsFullscreenRecording => IsRecording && string.Equals(_recordingMode, "fullscreen", StringComparison.OrdinalIgnoreCase);
    public bool IsRegionRecording => IsRecording && string.Equals(_recordingMode, "region", StringComparison.OrdinalIgnoreCase);
    public string FullscreenRecordButtonTitle => IsFullscreenRecording ? $"停止全屏 {RecordingElapsedText}" : (IsStoppingRecording && string.Equals(_recordingMode, "fullscreen", StringComparison.OrdinalIgnoreCase) ? "正在停录..." : "全屏录屏");
    public string RegionRecordButtonTitle => IsRegionRecording ? $"停止选区 {RecordingElapsedText}" : (IsStoppingRecording && string.Equals(_recordingMode, "region", StringComparison.OrdinalIgnoreCase) ? "正在停录..." : "选区录屏");
    public bool IsHistoryEmpty => History.Count == 0;
    public string HistoryCountText => History.Count == 0 ? (string.IsNullOrWhiteSpace(_historyFilter) ? "暂无最近捕获记录" : "无匹配记录") : $"最近 {History.Count} 条记录";
    public bool IsBasketEmpty => VideoBasket.Count == 0;
    public int BasketCount => VideoBasket.Count;
    public string BasketCountText => VideoBasket.Count == 0 ? "AI Agent 素材篮（空）" : $"AI Agent 素材篮（{VideoBasket.Count} 项）";
    public string RecorderSummaryText => IsStoppingRecording ? "正在收尾保存 MP4..."
        : IsRecording ? $"{(string.IsNullOrWhiteSpace(_recordingMode) ? "正在录屏" : RecordingModeLabel)} · {RecordingHudLayout.FormatElapsedTime(_recordingPhase == RecordingPhase.Recording ? _recordingElapsedSecs : Recorder.ElapsedSecs)}"
        : "空闲就绪 · 零后台轮询";

    public void UpdateRecordingLiveState(RecordingPhase phase, string mode, ulong elapsedSecs)
    {
        if (_recordingPhase == phase && string.Equals(_recordingMode, mode, StringComparison.Ordinal) && _recordingElapsedSecs == elapsedSecs) return;
        _recordingPhase = phase; _recordingMode = mode ?? string.Empty; _recordingElapsedSecs = elapsedSecs;
        RaiseRecChanged();
    }

    public void Initialize() { _bridge.Initialize(); RefreshLight(); }
    public void Shutdown() => _bridge.Shutdown();

    public bool RefreshLight() => WithBusy(() =>
    {
        var snap = _bridge.GetLightSnapshot();
        if (!snap.Ok) { StatusMessage = snap.Message ?? "读取状态快照失败"; return false; }
        if (snap.Config is not null) Config = snap.Config;
        if (snap.Recorder is not null) Recorder = snap.Recorder;
        _allHistory = snap.History ?? [];
        ApplyHistoryFilter();
        return true;
    });

    public bool UpdateConfig(AppConfigPatch patch, string? customSuccessMessage = null) => WithBusy(() =>
    {
        var resp = _bridge.UpdateConfig(patch);
        if (!resp.Ok) { StatusMessage = resp.Message ?? "保存设置失败"; return false; }
        if (resp.Config is not null) Config = resp.Config;
        StatusMessage = customSuccessMessage ?? resp.Message ?? "设置已保存";
        return true;
    });

    public bool ClearHistory() => WithBusy(() =>
    {
        var resp = _bridge.ClearHistory();
        if (!resp.Ok) { StatusMessage = resp.Message ?? "清空最近记录失败"; return false; }
        _allHistory = []; History.Clear(); RaiseHistoryChanged();
        StatusMessage = resp.Message ?? "最近记录已清空";
        return true;
    });

    public bool RegisterCaptureRecord(string kind, string mode, string path, long? durationSecs = null) => WithBusy(() =>
    {
        var resp = _bridge.RegisterCaptureRecord(kind, mode, path, durationSecs);
        if (!resp.Ok) { StatusMessage = resp.Message ?? "登记捕获记录失败"; return false; }
        RefreshLight();
        StatusMessage = resp.Message ?? "已记录最近文件";
        return true;
    });

    public void SetStatus(string message) => RunOnUiThread(() => StatusMessage = message);
    public void RefreshOcrLanguageSupport(bool supported) => RunOnUiThread(() => IsChineseOcrSupported = supported);
    public CaptureAnalysisResponse AnalyzeTextLayout(TextLayoutAnalysisRequest req) => _bridge.AnalyzeTextLayout(req);
    public CaptureAnalysisResponse AnalyzeVideoFrames(VideoFramesAnalysisRequest req) => _bridge.AnalyzeVideoFrames(req);
    public FormatFilenameResponse FormatCaptureFilename(FormatFilenameRequest req) => _bridge.FormatCaptureFilename(req);

    public bool UpdateRecordingPreset(string preset)
    {
        string normalized = string.IsNullOrWhiteSpace(preset) ? "balanced" : preset.Trim();
        return UpdateConfig(new AppConfigPatch { RecordingPreset = normalized }, $"录屏画质预设已切换为 {normalized}");
    }

    public Task<HistorySearchResponse> SearchHistoryAsync(string? query = null, string? category = null, string? kind = null, string? dateFrom = null, string? dateTo = null, int? limit = null)
        => SearchHistoryAsync(new HistorySearchRequest
        {
            Query = NullIfEmpty(query),
            Category = NullIfEmpty(category),
            Kind = NullIfEmpty(kind),
            DateFrom = NullIfEmpty(dateFrom),
            DateTo = NullIfEmpty(dateTo),
            Limit = limit
        });

    public async Task<HistorySearchResponse> SearchHistoryAsync(HistorySearchRequest request)
    {
        ArgumentNullException.ThrowIfNull(request);
        HistorySearchResponse resp = await Task.Run(() => _bridge.SearchHistory(request)).ConfigureAwait(false);
        if (!resp.Ok && !string.IsNullOrWhiteSpace(resp.Message)) SetStatus(resp.Message!);
        return resp;
    }

    public bool LoadPersistedBasket() => WithBusy(() =>
    {
        BasketStateResponse resp = _bridge.LoadPersistedBasket();
        if (!resp.Ok)
        {
            StatusMessage = resp.Message ?? "读取持久化素材篮失败";
            return false;
        }

        List<BasketPersistItem> persisted = resp.Items ?? [];
        RunOnUiThread(() =>
        {
            VideoBasket.Clear();
            foreach (BasketPersistItem it in persisted)
            {
                if (string.IsNullOrWhiteSpace(it.SourcePath)) continue;
                VideoBasket.Add(new VideoBasketItem
                {
                    Id = string.IsNullOrWhiteSpace(it.Id) ? Guid.NewGuid().ToString() : it.Id,
                    SourcePath = it.SourcePath,
                    Kind = string.IsNullOrWhiteSpace(it.Kind) ? "screenshot" : it.Kind,
                    Note = it.Note ?? string.Empty,
                    DurationSecs = it.DurationSecs,
                    DisplayTitle = NullIfEmpty(it.DisplayTitle),
                    Category = NullIfEmpty(it.Category),
                    ContentDate = NullIfEmpty(it.ContentDate),
                    CapturedAt = NullIfEmpty(it.CapturedAt),
                    AppName = NullIfEmpty(it.AppName),
                    Summary = NullIfEmpty(it.Summary)
                });
            }
            RaiseBasketChanged();
            SyncHistoryBasketFlags();
        });
        StatusMessage = persisted.Count == 0 ? "素材篮为空" : $"已恢复 {VideoBasket.Count} 项素材篮记录";
        return true;
    });

    public bool SavePersistedBasket() => WithBusy(() =>
    {
        List<BasketPersistItem> items = VideoBasket.Select(it => new BasketPersistItem
        {
            Id = it.Id,
            SourcePath = it.SourcePath,
            Kind = it.Kind,
            Note = it.Note,
            DurationSecs = it.DurationSecs,
            DisplayTitle = NullIfEmpty(it.DisplayTitle),
            Category = NullIfEmpty(it.Category),
            ContentDate = NullIfEmpty(it.ContentDate),
            CapturedAt = NullIfEmpty(it.CapturedAt),
            AppName = NullIfEmpty(it.AppName),
            Summary = NullIfEmpty(it.Summary)
        }).ToList();

        BasicOperationResponse resp = _bridge.SavePersistedBasket(items);
        StatusMessage = resp.Ok ? (resp.Message ?? $"已保存 {items.Count} 项素材篮") : (resp.Message ?? "保存素材篮失败");
        return resp.Ok;
    });

    public ReimbursementExportResponse ExportReimbursementPack(string? outputDir = null, IReadOnlyList<string>? paths = null)
    {
        IsBusy = true;
        try
        {
            string baseDir = string.IsNullOrWhiteSpace(outputDir)
                ? RecordingService.ResolveRecordingDirectory(Config.RecordingDir)
                : outputDir.Trim();
            Directory.CreateDirectory(baseDir);

            List<string> targetPaths = paths is not null
                ? paths.Where(p => !string.IsNullOrWhiteSpace(p)).ToList()
                : VideoBasket.Select(x => x.SourcePath).Where(p => !string.IsNullOrWhiteSpace(p)).ToList();

            var resp = _bridge.ExportReimbursementPack(new { base_dir = baseDir, paths = targetPaths });
            StatusMessage = resp.Ok
                ? (resp.Message ?? $"已导出报销清单（{resp.InvoiceCount} 张发票）")
                : (resp.Message ?? "导出报销清单失败");
            return resp;
        }
        catch (Exception ex)
        {
            string msg = $"导出报销清单异常：{ex.Message}";
            StatusMessage = msg;
            return new ReimbursementExportResponse { Ok = false, Message = msg };
        }
        finally
        {
            IsBusy = false;
        }
    }

    public BugReportExportResponse ExportBugReport(string? title = null, string? description = null, string? outputDir = null, IReadOnlyList<string>? paths = null)
    {
        IsBusy = true;
        try
        {
            string baseDir = string.IsNullOrWhiteSpace(outputDir)
                ? RecordingService.ResolveRecordingDirectory(Config.RecordingDir)
                : outputDir.Trim();
            Directory.CreateDirectory(baseDir);

            object payload = paths is not null
                ? new
                {
                    base_dir = baseDir,
                    title = NullIfEmpty(title),
                    description = NullIfEmpty(description),
                    paths = paths.Where(p => !string.IsNullOrWhiteSpace(p)).ToList()
                }
                : new
                {
                    base_dir = baseDir,
                    title = NullIfEmpty(title),
                    description = NullIfEmpty(description),
                    items = VideoBasket.Select(it => new
                    {
                        source_path = it.SourcePath,
                        kind = it.Kind,
                        note = it.Note,
                        duration_secs = it.DurationSecs,
                        display_title = it.DisplayTitle,
                        category = it.Category,
                        content_date = it.ContentDate,
                        captured_at = it.CapturedAt,
                        app_name = it.AppName,
                        summary = it.Summary
                    }).ToList()
                };

            var resp = _bridge.ExportBugReport(payload);
            StatusMessage = resp.Ok
                ? (resp.Message ?? $"已导出故障复现包（{resp.ItemCount} 项素材）")
                : (resp.Message ?? "导出故障复现包失败");
            return resp;
        }
        catch (Exception ex)
        {
            string msg = $"导出故障复现包异常：{ex.Message}";
            StatusMessage = msg;
            return new BugReportExportResponse { Ok = false, Message = msg };
        }
        finally
        {
            IsBusy = false;
        }
    }

    public void ApplyCaptureAnalysisResult(string oldPath, string? newPath, CaptureAnalysisResponse result, ulong capturedEpoch = 0)
    {
        if (string.IsNullOrWhiteSpace(oldPath)) return;
        string eff = !string.IsNullOrWhiteSpace(newPath) && !string.Equals(newPath, oldPath, StringComparison.Ordinal) ? newPath! : oldPath;
        _ = _bridge.UpdateCaptureMetadata(oldPath, string.Equals(eff, oldPath, StringComparison.Ordinal) ? null : eff,
            NullIfEmpty(result.DisplayTitle), NullIfEmpty(result.ContentDate), NullIfEmpty(result.Category), NullIfEmpty(result.AppName), NullIfEmpty(result.Summary));
        RunOnUiThread(() =>
        {
            var b = VideoBasket.FirstOrDefault(x => string.Equals(x.SourcePath, oldPath, StringComparison.OrdinalIgnoreCase));
            if (b is not null) { b.SourcePath = eff; ApplyMeta(b, result, capturedEpoch); }
            _ = RefreshLight();
        });
    }

    public void SyncBatchRenameResults(IReadOnlyList<BatchRenamePair> pairs, IReadOnlyDictionary<string, CaptureAnalysisResponse>? metaByOld, bool isUndo)
    {
        if (pairs.Count == 0) return;
        foreach (var p in pairs)
        {
            CaptureAnalysisResponse? a = null; metaByOld?.TryGetValue(p.OldPath, out a);
            _ = _bridge.UpdateCaptureMetadata(isUndo ? p.NewPath : p.OldPath, isUndo ? p.OldPath : p.NewPath,
                NullIfEmpty(a?.DisplayTitle), NullIfEmpty(a?.ContentDate), NullIfEmpty(a?.Category), NullIfEmpty(a?.AppName), NullIfEmpty(a?.Summary));
        }
        RunOnUiThread(() =>
        {
            foreach (var p in pairs)
            {
                string from = isUndo ? p.NewPath : p.OldPath, to = isUndo ? p.OldPath : p.NewPath;
                var b = VideoBasket.FirstOrDefault(x => string.Equals(x.SourcePath, from, StringComparison.OrdinalIgnoreCase));
                if (b is not null)
                {
                    b.SourcePath = to;
                    if (metaByOld?.TryGetValue(p.OldPath, out var a) == true) ApplyMeta(b, a, 0);
                }
            }
            _ = RefreshLight();
        });
    }

    public bool IsInBasket(string? path) => !string.IsNullOrWhiteSpace(path) && VideoBasket.Any(x => string.Equals(x.SourcePath, path, StringComparison.OrdinalIgnoreCase));

    public bool ToggleBasketItem(CaptureRecord record)
    {
        if (record is null || string.IsNullOrWhiteSpace(record.Path)) return false;
        int idx = VideoBasket.ToList().FindIndex(x => string.Equals(x.SourcePath, record.Path, StringComparison.OrdinalIgnoreCase));
        if (idx >= 0)
        {
            VideoBasket.RemoveAt(idx); RaiseBasketChanged(); SyncHistoryBasketFlags();
            StatusMessage = $"已从 AI Agent 素材篮移除 · {record.FileName}"; return false;
        }
        if (!File.Exists(record.Path)) { StatusMessage = "原文件不存在，无法加入 AI Agent 素材篮"; return false; }
        string kind = string.Equals(record.Kind, "recording", StringComparison.OrdinalIgnoreCase) ? "recording"
            : (string.Equals(record.Mode, "voice_annotated", StringComparison.OrdinalIgnoreCase) ? "annotated" : "screenshot");
        VideoBasket.Add(new VideoBasketItem
        {
            SourcePath = record.Path, Kind = kind, Note = string.Empty, DurationSecs = record.DurationSecs,
            DisplayTitle = NullIfEmpty(record.DisplayTitle), Category = NullIfEmpty(record.Category),
            ContentDate = NullIfEmpty(record.ContentDate),
            CapturedAt = record.CreatedAtEpoch > 0 ? DateTimeOffset.FromUnixTimeSeconds((long)record.CreatedAtEpoch).ToLocalTime().ToString("yyyy-MM-dd HH:mm") : null,
            AppName = NullIfEmpty(record.AppName), Summary = NullIfEmpty(record.Summary)
        });
        RaiseBasketChanged(); SyncHistoryBasketFlags();
        StatusMessage = $"已加入 AI Agent 素材篮（共 {VideoBasket.Count} 项）";
        return true;
    }

    public void RemoveBasketItem(string id)
    {
        for (int i = VideoBasket.Count - 1; i >= 0; i--) if (VideoBasket[i].Id == id) VideoBasket.RemoveAt(i);
        RaiseBasketChanged(); SyncHistoryBasketFlags();
        StatusMessage = VideoBasket.Count == 0 ? "AI Agent 素材篮已清空" : $"已更新素材篮（剩余 {VideoBasket.Count} 项）";
    }

    public void MoveBasketItem(string id, int offset)
    {
        int i = VideoBasket.ToList().FindIndex(x => x.Id == id), t = i + offset;
        if (i >= 0 && t >= 0 && t < VideoBasket.Count) VideoBasket.Move(i, t);
    }

    public void UpdateBasketNote(string id, string note) { if (VideoBasket.FirstOrDefault(x => x.Id == id) is { } it) it.Note = note ?? string.Empty; }

    public void ClearBasket()
    {
        if (VideoBasket.Count == 0) return;
        VideoBasket.Clear(); RaiseBasketChanged(); SyncHistoryBasketFlags();
        StatusMessage = "已清空 AI Agent 素材篮";
    }

    public (bool Ok, string Message, ExportedAIBundle? Bundle) ExportVideoBasket(bool openFolder = false, bool copyPromptToClipboard = true)
    {
        if (VideoBasket.Count == 0)
        {
            const string m = "素材篮还是空的，请先在上方记录中点击「+素材篮」收集截图或录屏";
            StatusMessage = m; return (false, m, null);
        }
        try
        {
            string baseDir = RecordingService.ResolveRecordingDirectory(Config.RecordingDir);
            Directory.CreateDirectory(baseDir);
            var bundle = VideoBasketExporter.ExportBundle(VideoBasket.ToList(), baseDir, copyPromptToClipboard);
            string msg = $"已打包 {bundle.ItemCount} 项素材并复制 AI 指令 · {Path.GetFileName(bundle.BundleDir)}";
            StatusMessage = msg;
            if (openFolder && Directory.Exists(bundle.BundleDir))
                Process.Start(new ProcessStartInfo("explorer.exe", $"\"{bundle.BundleDir}\"") { UseShellExecute = true });
            return (true, msg, bundle);
        }
        catch (Exception ex) { string m = $"导出素材包失败：{ex.Message}"; StatusMessage = m; return (false, m, null); }
    }

    public bool CopyHistoryImageToClipboard(string path)
    {
        if (string.IsNullOrWhiteSpace(path) || !File.Exists(path)) { StatusMessage = "图片文件不存在，无法复制到剪贴板"; return false; }
        try
        {
            byte[] bytes = File.ReadAllBytes(path);
            using var ms = new MemoryStream(bytes, writable: false);
            var dec = BitmapDecoder.Create(ms, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad);
            if (dec.Frames.Count == 0) { StatusMessage = "无法解析图片内容"; return false; }
            BitmapSource frame = dec.Frames[0];
            if (frame.CanFreeze && !frame.IsFrozen) frame.Freeze();
            byte[] png = string.Equals(Path.GetExtension(path), ".png", StringComparison.OrdinalIgnoreCase) ? bytes : ScreenshotService.EncodePngBytes(frame);
            bool ok = ScreenshotService.CopyImageToClipboard(frame, png);
            StatusMessage = ok ? $"已复制图片到剪贴板 · {Path.GetFileName(path)}" : "写入剪贴板失败，请稍后重试";
            return ok;
        }
        catch (Exception ex) { StatusMessage = $"复制图片失败：{ex.Message}"; return false; }
    }

    public bool OpenInExplorer(string path)
    {
        if (string.IsNullOrWhiteSpace(path)) { StatusMessage = "文件路径为空"; return false; }
        try
        {
            if (File.Exists(path))
            {
                Process.Start(new ProcessStartInfo("explorer.exe", $"/select,\"{path}\"") { UseShellExecute = true });
                StatusMessage = $"已在资源管理器中定位 · {Path.GetFileName(path)}"; return true;
            }
            string? dir = Path.GetDirectoryName(path);
            if (!string.IsNullOrWhiteSpace(dir) && Directory.Exists(dir))
            {
                Process.Start(new ProcessStartInfo("explorer.exe", $"\"{dir}\"") { UseShellExecute = true });
                StatusMessage = "原文件已移动或删除，已打开所在目录"; return true;
            }
            StatusMessage = "目标文件与所在目录均不存在"; return false;
        }
        catch (Exception ex) { StatusMessage = $"打开资源管理器失败：{ex.Message}"; return false; }
    }

    private void ApplyHistoryFilter()
    {
        string q = _historyFilter.Trim().ToLowerInvariant();
        History.Clear();
        foreach (var item in _allHistory)
        {
            if (!string.IsNullOrEmpty(q) && !item.SearchableText.Contains(q, StringComparison.Ordinal)) continue;
            bool inB = IsInBasket(item.Path);
            History.Add(inB ? item with { IsInBasket = true } : item);
        }
        RaiseHistoryChanged();
    }

    private void SyncHistoryBasketFlags()
    {
        for (int i = 0; i < History.Count; i++)
        {
            bool inB = IsInBasket(History[i].Path);
            if (History[i].IsInBasket != inB) History[i] = History[i] with { IsInBasket = inB };
        }
    }

    private void RaiseHistoryChanged() { OnPropertyChanged(nameof(IsHistoryEmpty)); OnPropertyChanged(nameof(HistoryCountText)); }
    private void RaiseBasketChanged() { OnPropertyChanged(nameof(IsBasketEmpty)); OnPropertyChanged(nameof(BasketCount)); OnPropertyChanged(nameof(BasketCountText)); }
    private void RaiseRecChanged()
    {
        foreach (string p in new[] { nameof(RecordingPhase), nameof(IsRecording), nameof(IsStoppingRecording), nameof(RecordingMode), nameof(RecordingElapsedSecs), nameof(RecordingElapsedText), nameof(RecordingModeLabel), nameof(IsFullscreenRecording), nameof(IsRegionRecording), nameof(FullscreenRecordButtonTitle), nameof(RegionRecordButtonTitle), nameof(RecorderSummaryText) })
            OnPropertyChanged(p);
    }

    private static void ApplyMeta(VideoBasketItem b, CaptureAnalysisResponse r, ulong ep)
    {
        if (!string.IsNullOrWhiteSpace(r.DisplayTitle)) b.DisplayTitle = r.DisplayTitle;
        if (!string.IsNullOrWhiteSpace(r.Category)) b.Category = r.Category;
        if (!string.IsNullOrWhiteSpace(r.ContentDate)) b.ContentDate = r.ContentDate;
        if (ep > 0) b.CapturedAt = DateTimeOffset.FromUnixTimeSeconds((long)ep).ToLocalTime().ToString("yyyy-MM-dd HH:mm");
        if (!string.IsNullOrWhiteSpace(r.AppName)) b.AppName = r.AppName;
        if (!string.IsNullOrWhiteSpace(r.Summary)) b.Summary = r.Summary;
    }

    private bool WithBusy(Func<bool> body) { IsBusy = true; try { return body(); } finally { IsBusy = false; } }
    private static string? NullIfEmpty(string? v) => string.IsNullOrWhiteSpace(v) ? null : v.Trim();
    private static void RunOnUiThread(Action a)
    {
        var d = Application.Current?.Dispatcher;
        if (d is null || d.CheckAccess()) { a(); return; }
        if (!d.HasShutdownStarted) d.Invoke(a);
    }
    private bool Set<T>(ref T field, T val, [CallerMemberName] string? p = null)
    {
        if (EqualityComparer<T>.Default.Equals(field, val)) return false;
        field = val; OnPropertyChanged(p); return true;
    }
    private void OnPropertyChanged([CallerMemberName] string? p = null) => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(p));
}
