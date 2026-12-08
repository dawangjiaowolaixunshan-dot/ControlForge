using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Windows;
using System.Windows.Media.Imaging;
using ControlForge.App.Bridge;
using ControlForge.App.Services;

namespace ControlForge.App.State;

public sealed class ControlCenterStore(RustCoreBridge bridge) : INotifyPropertyChanged
{
    private readonly RustCoreBridge _bridge = bridge;
    private readonly object _cacheLock = new();
    private readonly Dictionary<string, IReadOnlyList<SensitiveBox>> _sensitiveBoxCache = new(StringComparer.OrdinalIgnoreCase);

    private AppConfig _config = new();
    private RecorderStateSnapshot _recorder = new();
    private RecordingPhase _recordingPhase = RecordingPhase.Idle;
    private string _recordingMode = string.Empty;
    private ulong _recordingElapsedSecs;
    private string _statusMessage = "已就绪 · 空闲常驻";
    private bool _isBusy;
    private bool _isChineseOcrSupported = true;
    private string _historyFilter = string.Empty;
    private string _selectedCategoryFilter = "全部";
    private bool _basketSafeRedact = true;
    private List<CaptureRecord> _allHistory = [];
    private int _totalIndexedCount;
    private int _matchedHistoryCount;
    private int _invoiceCount;
    private long _totalAmountCents;
    private int _duplicateInvoiceCount;
    private long _searchGeneration;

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

    public string HistoryFilter
    {
        get => _historyFilter;
        set
        {
            if (Set(ref _historyFilter, value ?? string.Empty))
                ApplyHistoryFilter();
        }
    }

    public string SelectedCategoryFilter
    {
        get => _selectedCategoryFilter;
        set
        {
            string next = string.IsNullOrWhiteSpace(value) ? "全部" : value.Trim();
            if (Set(ref _selectedCategoryFilter, next))
            {
                OnPropertyChanged(nameof(IsFinanceCategorySelected));
                OnPropertyChanged(nameof(IsFinanceBannerVisible));
                ApplyHistoryFilter();
            }
        }
    }

    public bool BasketSafeRedact
    {
        get => _basketSafeRedact;
        set => Set(ref _basketSafeRedact, value);
    }

    public int TotalIndexedCount { get => _totalIndexedCount; private set => Set(ref _totalIndexedCount, value); }
    public int MatchedHistoryCount { get => _matchedHistoryCount; private set => Set(ref _matchedHistoryCount, value); }
    public int InvoiceCount { get => _invoiceCount; private set => Set(ref _invoiceCount, value); }
    public long TotalAmountCents { get => _totalAmountCents; private set => Set(ref _totalAmountCents, value); }
    public int DuplicateInvoiceCount { get => _duplicateInvoiceCount; private set => Set(ref _duplicateInvoiceCount, value); }

    public bool IsFinanceCategorySelected => SelectedCategoryFilter is "发票" or "付款" or "账单" or "订单";
    public bool IsFinanceBannerVisible => IsFinanceCategorySelected && History.Count > 0;

    public string FinanceSummaryText
    {
        get
        {
            int count = InvoiceCount > 0 ? InvoiceCount : History.Count;
            string amount = $"¥{TotalAmountCents / 100.0:F2}";
            string dup = DuplicateInvoiceCount > 0 ? $" · 疑似重复 {DuplicateInvoiceCount} 张" : string.Empty;
            return $"财务汇总：{count} 笔 · 去重合计 {amount}{dup}";
        }
    }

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

    public string HistoryCountText
    {
        get
        {
            if (History.Count == 0)
                return string.IsNullOrWhiteSpace(_historyFilter) && SelectedCategoryFilter == "全部" ? "暂无捕获记录" : "无匹配记录";
            if (TotalIndexedCount > History.Count)
                return $"命中 {MatchedHistoryCount} / 库内 {TotalIndexedCount} 条";
            return $"共 {History.Count} 条记录";
        }
    }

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

    public void Initialize()
    {
        _bridge.Initialize();
        RefreshLight();
        _ = LoadPersistedBasket();
    }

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
        _allHistory = []; History.Clear();
        TotalIndexedCount = 0; MatchedHistoryCount = 0; InvoiceCount = 0; TotalAmountCents = 0; DuplicateInvoiceCount = 0;
        RaiseHistoryChanged();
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
        string label = normalized switch { "high" => "清晰 60帧", "compact" => "长录省流", _ => "均衡 30帧" };
        return UpdateConfig(new AppConfigPatch { RecordingPreset = normalized }, $"录屏画质预设已切换为「{label}」");
    }

    public void CacheSensitiveBoxes(string? path, IReadOnlyList<SensitiveBox>? boxes)
    {
        if (string.IsNullOrWhiteSpace(path)) return;
        lock (_cacheLock)
        {
            if (boxes is { Count: > 0 })
                _sensitiveBoxCache[path] = boxes.ToList();
            else
                _sensitiveBoxCache.Remove(path);
        }
    }

    public IReadOnlyList<SensitiveBox> GetCachedSensitiveBoxes(string? path)
    {
        if (string.IsNullOrWhiteSpace(path)) return [];
        lock (_cacheLock)
        {
            return _sensitiveBoxCache.TryGetValue(path, out var boxes) ? boxes : [];
        }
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

    /// <summary>直连 Rust 5000 条全量记忆库检索，并同步更新主列表与财务报销统计。</summary>
    public async Task<HistorySearchResponse> QueryMemoryBankAsync(string? queryOverride = null, string? categoryChipOverride = null, int limit = 200)
    {
        string q = queryOverride ?? _historyFilter;
        string chip = categoryChipOverride ?? _selectedCategoryFilter;
        (string? kind, string? category) = MapCategoryChip(chip);

        long gen = Interlocked.Increment(ref _searchGeneration);
        HistorySearchResponse resp = await SearchHistoryAsync(query: q, category: category, kind: kind, limit: limit).ConfigureAwait(false);
        if (gen != Interlocked.Read(ref _searchGeneration)) return resp;
        if (!resp.Ok) return resp;

        List<CaptureRecord> items = resp.Items ?? [];
        RunOnUiThread(() =>
        {
            if (gen != Interlocked.Read(ref _searchGeneration)) return;
            TotalIndexedCount = resp.TotalIndexed;
            MatchedHistoryCount = resp.MatchedCount;
            InvoiceCount = resp.InvoiceCount;
            TotalAmountCents = resp.TotalAmountCents;
            DuplicateInvoiceCount = resp.DuplicateInvoiceCount;

            History.Clear();
            foreach (CaptureRecord item in items)
            {
                bool inB = IsInBasket(item.Path);
                History.Add(inB ? item with { IsInBasket = true } : item);
            }
            RaiseHistoryChanged();
        });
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
        if (persisted.Count > 0) StatusMessage = $"已恢复 {VideoBasket.Count} 项持久化素材篮记录";
        return true;
    });

    public bool SavePersistedBasket() => WithBusy(() =>
    {
        BasicOperationResponse resp = _bridge.SavePersistedBasket(BuildBasketPersistItems());
        StatusMessage = resp.Ok ? (resp.Message ?? $"已保存 {VideoBasket.Count} 项素材篮") : (resp.Message ?? "保存素材篮失败");
        return resp.Ok;
    });

    private void SaveBasketQuietly()
    {
        try
        {
            _ = _bridge.SavePersistedBasket(BuildBasketPersistItems());
        }
        catch { }
    }

    private List<BasketPersistItem> BuildBasketPersistItems() => VideoBasket.Select(it => new BasketPersistItem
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

    public (bool Ok, string Message, string? RedactedPath) RedactAndCopyImage(
        string path,
        IReadOnlyList<SensitiveBox>? boxes = null,
        WindowsRedactionStyle style = WindowsRedactionStyle.Mosaic)
    {
        if (string.IsNullOrWhiteSpace(path) || !File.Exists(path))
        {
            const string missing = "原图片文件不存在，无法执行脱敏";
            StatusMessage = missing;
            return (false, missing, null);
        }

        IReadOnlyList<SensitiveBox> effectiveBoxes = boxes is { Count: > 0 } ? boxes : GetCachedSensitiveBoxes(path);
        if (effectiveBoxes.Count == 0)
        {
            const string noBoxes = "未缓存敏感区域，请先点击「重析」识别或「批注」手动涂抹";
            StatusMessage = noBoxes;
            return (false, noBoxes, null);
        }

        CacheSensitiveBoxes(path, effectiveBoxes);
        string? redactedPath = ImageRedactionService.RenderRedactedCopy(path, effectiveBoxes, style);
        if (string.IsNullOrWhiteSpace(redactedPath) || !File.Exists(redactedPath))
        {
            const string fail = "生成脱敏图片失败";
            StatusMessage = fail;
            return (false, fail, null);
        }

        bool copied = CopyHistoryImageToClipboard(redactedPath);
        string msg = copied
            ? $"已对 {effectiveBoxes.Count} 处敏感信息脱敏并复制剪贴板 · {Path.GetFileName(redactedPath)}"
            : $"已生成脱敏副本（写入剪贴板失败）· {Path.GetFileName(redactedPath)}";
        StatusMessage = msg;
        return (true, msg, redactedPath);
    }

    public static string BuildMcpConfigSnippet()
    {
        string? exePath = Environment.ProcessPath;
        if (string.IsNullOrWhiteSpace(exePath) || exePath.EndsWith("dotnet.exe", StringComparison.OrdinalIgnoreCase))
            exePath = Path.Combine(AppContext.BaseDirectory, "ControlForge.exe");

        var configObj = new
        {
            mcpServers = new Dictionary<string, object>
            {
                ["controlforge"] = new
                {
                    command = exePath,
                    args = new[] { "--mcp" }
                }
            }
        };
        return JsonSerializer.Serialize(configObj, new JsonSerializerOptions { WriteIndented = true });
    }

    public (bool Ok, string Snippet) CopyMcpConfigSnippet()
    {
        string snippet = BuildMcpConfigSnippet();
        bool ok = VideoBasketExporter.TryCopyTextToClipboard(snippet);
        StatusMessage = ok
            ? "已复制 MCP 配置 JSON，可直接粘贴到 Claude Desktop / Cursor / Windsurf"
            : "复制 MCP 配置失败，请稍后重试";
        return (ok, snippet);
    }

    public ReimbursementExportResponse ExportReimbursementForCurrent(bool openFolder = true)
    {
        List<CaptureRecord> candidates = History
            .Where(r => IsFinanceCategorySelected
                || r.Category is "发票" or "付款" or "账单" or "订单"
                || r.AmountCents.HasValue
                || !string.IsNullOrWhiteSpace(r.InvoiceNo))
            .Where(r => !string.IsNullOrWhiteSpace(r.Path) && File.Exists(r.Path))
            .ToList();

        if (candidates.Count == 0)
        {
            const string emptyMsg = "当前列表中没有可导出的有效发票或付款凭证";
            StatusMessage = emptyMsg;
            return new ReimbursementExportResponse { Ok = false, Message = emptyMsg };
        }

        IsBusy = true;
        try
        {
            string baseDir = RecordingService.ResolveRecordingDirectory(Config.RecordingDir);
            Directory.CreateDirectory(baseDir);

            string title = SelectedCategoryFilter is "全部" or "" ? "控台报销凭证" : SelectedCategoryFilter;
            var payload = new
            {
                base_dir = baseDir,
                title,
                items = candidates.Select(r => new
                {
                    source_path = r.Path,
                    content_date = NullIfEmpty(r.ContentDate),
                    captured_at = r.CreatedAtEpoch > 0 ? DateTimeOffset.FromUnixTimeSeconds((long)r.CreatedAtEpoch).ToLocalTime().ToString("yyyy-MM-dd HH:mm") : null,
                    category = NullIfEmpty(r.Category) ?? "发票",
                    display_title = NullIfEmpty(r.DisplayTitle) ?? r.FileName,
                    summary = NullIfEmpty(r.Summary),
                    amount_cents = r.AmountCents,
                    invoice_no = NullIfEmpty(r.InvoiceNo)
                }).ToList()
            };

            ReimbursementExportResponse resp = CallReimbursementEndpoint(payload);
            StatusMessage = resp.Ok
                ? $"已导出报销凭证包（{resp.InvoiceCount} 笔 · 合计 ¥{resp.TotalAmountCents / 100.0:F2}）"
                : (resp.Message ?? "导出报销凭证包失败");

            if (resp.Ok && openFolder && !string.IsNullOrWhiteSpace(resp.OutputDir) && Directory.Exists(resp.OutputDir))
                Process.Start(new ProcessStartInfo("explorer.exe", $"\"{resp.OutputDir}\"") { UseShellExecute = true });

            return resp;
        }
        catch (Exception ex)
        {
            string msg = $"导出报销凭证包异常：{ex.Message}";
            StatusMessage = msg;
            return new ReimbursementExportResponse { Ok = false, Message = msg };
        }
        finally
        {
            IsBusy = false;
        }
    }

    public ReimbursementExportResponse ExportReimbursementPack(string? outputDir = null, IReadOnlyList<string>? paths = null)
    {
        IsBusy = true;
        try
        {
            string baseDir = string.IsNullOrWhiteSpace(outputDir)
                ? RecordingService.ResolveRecordingDirectory(Config.RecordingDir)
                : outputDir.Trim();
            Directory.CreateDirectory(baseDir);

            IEnumerable<string> rawPaths = paths is not null
                ? paths.Where(p => !string.IsNullOrWhiteSpace(p))
                : VideoBasket.Select(x => x.SourcePath).Where(p => !string.IsNullOrWhiteSpace(p));

            var lookup = _allHistory.Concat(History)
                .Where(r => !string.IsNullOrWhiteSpace(r.Path))
                .GroupBy(r => r.Path, StringComparer.OrdinalIgnoreCase)
                .ToDictionary(g => g.Key, g => g.First(), StringComparer.OrdinalIgnoreCase);

            var items = rawPaths.Select(p =>
            {
                lookup.TryGetValue(p, out CaptureRecord? rec);
                return new
                {
                    source_path = p,
                    content_date = NullIfEmpty(rec?.ContentDate),
                    captured_at = rec is { CreatedAtEpoch: > 0 } ? DateTimeOffset.FromUnixTimeSeconds((long)rec.CreatedAtEpoch).ToLocalTime().ToString("yyyy-MM-dd HH:mm") : null,
                    category = NullIfEmpty(rec?.Category) ?? "发票",
                    display_title = NullIfEmpty(rec?.DisplayTitle) ?? Path.GetFileName(p),
                    summary = NullIfEmpty(rec?.Summary),
                    amount_cents = rec?.AmountCents,
                    invoice_no = NullIfEmpty(rec?.InvoiceNo)
                };
            }).ToList();

            var resp = CallReimbursementEndpoint(new { base_dir = baseDir, title = "报销凭证", items });
            StatusMessage = resp.Ok
                ? $"已导出报销清单（{resp.InvoiceCount} 张凭证）"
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

    public BugReportExportResponse ExportBugReportFromBasket(string? title = null, bool? safeRedact = null, bool openFolder = true)
    {
        if (VideoBasket.Count == 0)
        {
            const string emptyMsg = "素材篮为空，请先收集报错截图或录屏后再生成 Bug 复现单";
            StatusMessage = emptyMsg;
            return new BugReportExportResponse { Ok = false, Message = emptyMsg };
        }

        bool useSafeRedact = safeRedact ?? BasketSafeRedact;
        IsBusy = true;
        string? tempRedactDir = null;
        try
        {
            string baseDir = RecordingService.ResolveRecordingDirectory(Config.RecordingDir);
            Directory.CreateDirectory(baseDir);

            var lookup = _allHistory.Concat(History)
                .Where(r => !string.IsNullOrWhiteSpace(r.Path))
                .GroupBy(r => r.Path, StringComparer.OrdinalIgnoreCase)
                .ToDictionary(g => g.Key, g => g.First(), StringComparer.OrdinalIgnoreCase);

            var payloadItems = new List<object>(VideoBasket.Count);
            foreach (VideoBasketItem it in VideoBasket)
            {
                lookup.TryGetValue(it.SourcePath, out CaptureRecord? rec);
                string? redactedPath = null;
                if (useSafeRedact && File.Exists(it.SourcePath))
                {
                    IReadOnlyList<SensitiveBox> boxes = GetCachedSensitiveBoxes(it.SourcePath);
                    if (boxes.Count > 0)
                    {
                        tempRedactDir ??= Path.Combine(Path.GetTempPath(), $"cf_redact_{Guid.NewGuid():N}");
                        Directory.CreateDirectory(tempRedactDir);
                        string candidateOut = Path.Combine(tempRedactDir, $"{Path.GetFileNameWithoutExtension(it.SourcePath)}_已脱敏.png");
                        redactedPath = ImageRedactionService.RenderRedactedCopy(it.SourcePath, boxes, WindowsRedactionStyle.Mosaic, candidateOut);
                    }
                }

                payloadItems.Add(new
                {
                    source_path = it.SourcePath,
                    redacted_path = redactedPath,
                    kind = it.Kind,
                    note = it.Note,
                    duration_secs = it.DurationSecs,
                    display_title = NullIfEmpty(it.DisplayTitle) ?? NullIfEmpty(rec?.DisplayTitle),
                    category = NullIfEmpty(it.Category) ?? NullIfEmpty(rec?.Category),
                    content_date = NullIfEmpty(it.ContentDate) ?? NullIfEmpty(rec?.ContentDate),
                    captured_at = NullIfEmpty(it.CapturedAt),
                    app_name = NullIfEmpty(it.AppName) ?? NullIfEmpty(rec?.AppName),
                    summary = NullIfEmpty(it.Summary) ?? NullIfEmpty(rec?.Summary),
                    ocr_text = NullIfEmpty(rec?.OcrText),
                    storyboard_path = NullIfEmpty(rec?.StoryboardPath),
                    keyframe_timeline = NullIfEmpty(rec?.KeyframeTimeline)
                });
            }

            var payload = new
            {
                base_dir = baseDir,
                title = NullIfEmpty(title) ?? "问题复现单",
                safe_redact = useSafeRedact,
                items = payloadItems
            };

            BugReportExportResponse resp = CallBugReportEndpoint(payload);
            if (resp.Ok)
            {
                if (!string.IsNullOrWhiteSpace(resp.PromptText))
                    _ = VideoBasketExporter.TryCopyTextToClipboard(resp.PromptText);
                StatusMessage = $"已生成 Bug 复现单（{resp.ItemCount} 项证据）并复制 Markdown";
                if (openFolder && !string.IsNullOrWhiteSpace(resp.BundleDir) && Directory.Exists(resp.BundleDir))
                    Process.Start(new ProcessStartInfo("explorer.exe", $"\"{resp.BundleDir}\"") { UseShellExecute = true });
            }
            else
            {
                StatusMessage = resp.Message ?? "生成 Bug 复现单失败";
            }
            return resp;
        }
        catch (Exception ex)
        {
            string msg = $"生成 Bug 复现单异常：{ex.Message}";
            StatusMessage = msg;
            return new BugReportExportResponse { Ok = false, Message = msg };
        }
        finally
        {
            if (!string.IsNullOrWhiteSpace(tempRedactDir) && Directory.Exists(tempRedactDir))
            {
                try { Directory.Delete(tempRedactDir, recursive: true); } catch { }
            }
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
                    title = NullIfEmpty(title) ?? "问题复现单",
                    description = NullIfEmpty(description),
                    safe_redact = BasketSafeRedact,
                    items = paths.Where(p => !string.IsNullOrWhiteSpace(p)).Select(p => new
                    {
                        source_path = p,
                        kind = BatchOrganizerService.IsSupportedVideoExtension(Path.GetExtension(p).TrimStart('.')) ? "recording" : "screenshot"
                    }).ToList()
                }
                : new
                {
                    base_dir = baseDir,
                    title = NullIfEmpty(title) ?? "问题复现单",
                    description = NullIfEmpty(description),
                    safe_redact = BasketSafeRedact,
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

            var resp = CallBugReportEndpoint(payload);
            StatusMessage = resp.Ok
                ? $"已导出故障复现包（{resp.ItemCount} 项素材）"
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

        CacheSensitiveBoxes(oldPath, result.SensitiveBoxes);
        if (!string.Equals(eff, oldPath, StringComparison.OrdinalIgnoreCase))
            CacheSensitiveBoxes(eff, result.SensitiveBoxes);

        _ = _bridge.UpdateCaptureMetadata(new UpdateCaptureMetadataRequest
        {
            OldPath = oldPath,
            NewPath = string.Equals(eff, oldPath, StringComparison.Ordinal) ? null : eff,
            DisplayTitle = NullIfEmpty(result.DisplayTitle),
            ContentDate = NullIfEmpty(result.ContentDate),
            Category = NullIfEmpty(result.Category),
            AppName = NullIfEmpty(result.AppName),
            Summary = NullIfEmpty(result.Summary),
            OcrText = NullIfEmpty(result.OcrText),
            AmountCents = result.AmountCents,
            InvoiceNo = NullIfEmpty(result.InvoiceNo),
            SensitiveCount = result.SensitiveBoxes is { Count: > 0 } ? (uint)result.SensitiveBoxes.Count : null
        });

        RunOnUiThread(() =>
        {
            var b = VideoBasket.FirstOrDefault(x => string.Equals(x.SourcePath, oldPath, StringComparison.OrdinalIgnoreCase));
            if (b is not null)
            {
                b.SourcePath = eff;
                ApplyMeta(b, result, capturedEpoch);
                SaveBasketQuietly();
            }
            _ = RefreshLight();
        });
    }

    public void SyncBatchRenameResults(IReadOnlyList<BatchRenamePair> pairs, IReadOnlyDictionary<string, CaptureAnalysisResponse>? metaByOld, bool isUndo)
    {
        if (pairs.Count == 0) return;
        foreach (var p in pairs)
        {
            CaptureAnalysisResponse? a = null; metaByOld?.TryGetValue(p.OldPath, out a);
            string from = isUndo ? p.NewPath : p.OldPath;
            string to = isUndo ? p.OldPath : p.NewPath;
            if (a?.SensitiveBoxes is { Count: > 0 }) CacheSensitiveBoxes(to, a.SensitiveBoxes);

            _ = _bridge.UpdateCaptureMetadata(new UpdateCaptureMetadataRequest
            {
                OldPath = from,
                NewPath = to,
                DisplayTitle = NullIfEmpty(a?.DisplayTitle),
                ContentDate = NullIfEmpty(a?.ContentDate),
                Category = NullIfEmpty(a?.Category),
                AppName = NullIfEmpty(a?.AppName),
                Summary = NullIfEmpty(a?.Summary),
                OcrText = NullIfEmpty(a?.OcrText),
                AmountCents = a?.AmountCents,
                InvoiceNo = NullIfEmpty(a?.InvoiceNo),
                SensitiveCount = a?.SensitiveBoxes is { Count: > 0 } ? (uint)a.SensitiveBoxes.Count : null
            });
        }
        RunOnUiThread(() =>
        {
            bool basketChanged = false;
            foreach (var p in pairs)
            {
                string from = isUndo ? p.NewPath : p.OldPath, to = isUndo ? p.OldPath : p.NewPath;
                var b = VideoBasket.FirstOrDefault(x => string.Equals(x.SourcePath, from, StringComparison.OrdinalIgnoreCase));
                if (b is not null)
                {
                    b.SourcePath = to;
                    if (metaByOld?.TryGetValue(p.OldPath, out var a) == true) ApplyMeta(b, a, 0);
                    basketChanged = true;
                }
            }
            if (basketChanged) SaveBasketQuietly();
            _ = RefreshLight();
        });
    }

    public bool IsInBasket(string? path) => !string.IsNullOrWhiteSpace(path) && VideoBasket.Any(x => string.Equals(x.SourcePath, path, StringComparison.OrdinalIgnoreCase));

    public bool AddPathToBasket(string path, string kind = "screenshot", string? note = null, CaptureAnalysisResponse? analysis = null)
    {
        if (string.IsNullOrWhiteSpace(path) || !File.Exists(path))
        {
            StatusMessage = "文件不存在，无法加入 AI Agent 素材篮";
            return false;
        }
        if (IsInBasket(path))
        {
            StatusMessage = $"已在 AI Agent 素材篮中 · {Path.GetFileName(path)}";
            return true;
        }

        CaptureRecord? rec = _allHistory.Concat(History).FirstOrDefault(r => string.Equals(r.Path, path, StringComparison.OrdinalIgnoreCase));
        VideoBasket.Add(new VideoBasketItem
        {
            SourcePath = path,
            Kind = kind,
            Note = note ?? string.Empty,
            DurationSecs = rec?.DurationSecs,
            DisplayTitle = NullIfEmpty(analysis?.DisplayTitle) ?? NullIfEmpty(rec?.DisplayTitle),
            Category = NullIfEmpty(analysis?.Category) ?? NullIfEmpty(rec?.Category),
            ContentDate = NullIfEmpty(analysis?.ContentDate) ?? NullIfEmpty(rec?.ContentDate),
            CapturedAt = rec is { CreatedAtEpoch: > 0 }
                ? DateTimeOffset.FromUnixTimeSeconds((long)rec.CreatedAtEpoch).ToLocalTime().ToString("yyyy-MM-dd HH:mm")
                : DateTime.Now.ToString("yyyy-MM-dd HH:mm"),
            AppName = NullIfEmpty(analysis?.AppName) ?? NullIfEmpty(rec?.AppName),
            Summary = NullIfEmpty(analysis?.Summary) ?? NullIfEmpty(rec?.Summary)
        });
        RaiseBasketChanged();
        SyncHistoryBasketFlags();
        SaveBasketQuietly();
        StatusMessage = $"已加入 AI Agent 素材篮（共 {VideoBasket.Count} 项）";
        return true;
    }

    public bool ToggleBasketItem(CaptureRecord record)
    {
        if (record is null || string.IsNullOrWhiteSpace(record.Path)) return false;
        int idx = VideoBasket.ToList().FindIndex(x => string.Equals(x.SourcePath, record.Path, StringComparison.OrdinalIgnoreCase));
        if (idx >= 0)
        {
            VideoBasket.RemoveAt(idx); RaiseBasketChanged(); SyncHistoryBasketFlags(); SaveBasketQuietly();
            StatusMessage = $"已从 AI Agent 素材篮移除 · {record.FileName}"; return false;
        }
        if (!File.Exists(record.Path)) { StatusMessage = "原文件不存在，无法加入 AI Agent 素材篮"; return false; }
        string kind = string.Equals(record.Kind, "recording", StringComparison.OrdinalIgnoreCase) ? "recording"
            : (string.Equals(record.Mode, "voice_annotated", StringComparison.OrdinalIgnoreCase) || string.Equals(record.Mode, "annotated", StringComparison.OrdinalIgnoreCase) ? "annotated" : "screenshot");
        VideoBasket.Add(new VideoBasketItem
        {
            SourcePath = record.Path, Kind = kind, Note = string.Empty, DurationSecs = record.DurationSecs,
            DisplayTitle = NullIfEmpty(record.DisplayTitle), Category = NullIfEmpty(record.Category),
            ContentDate = NullIfEmpty(record.ContentDate),
            CapturedAt = record.CreatedAtEpoch > 0 ? DateTimeOffset.FromUnixTimeSeconds((long)record.CreatedAtEpoch).ToLocalTime().ToString("yyyy-MM-dd HH:mm") : null,
            AppName = NullIfEmpty(record.AppName), Summary = NullIfEmpty(record.Summary)
        });
        RaiseBasketChanged(); SyncHistoryBasketFlags(); SaveBasketQuietly();
        StatusMessage = $"已加入 AI Agent 素材篮（共 {VideoBasket.Count} 项）";
        return true;
    }

    public void RemoveBasketItem(string id)
    {
        for (int i = VideoBasket.Count - 1; i >= 0; i--) if (VideoBasket[i].Id == id) VideoBasket.RemoveAt(i);
        RaiseBasketChanged(); SyncHistoryBasketFlags(); SaveBasketQuietly();
        StatusMessage = VideoBasket.Count == 0 ? "AI Agent 素材篮已清空" : $"已更新素材篮（剩余 {VideoBasket.Count} 项）";
    }

    public void MoveBasketItem(string id, int offset)
    {
        int i = VideoBasket.ToList().FindIndex(x => x.Id == id), t = i + offset;
        if (i >= 0 && t >= 0 && t < VideoBasket.Count)
        {
            VideoBasket.Move(i, t);
            SaveBasketQuietly();
        }
    }

    public void UpdateBasketNote(string id, string note)
    {
        if (VideoBasket.FirstOrDefault(x => x.Id == id) is { } it)
        {
            it.Note = note ?? string.Empty;
            SaveBasketQuietly();
        }
    }

    public void ClearBasket()
    {
        if (VideoBasket.Count == 0) return;
        VideoBasket.Clear(); RaiseBasketChanged(); SyncHistoryBasketFlags(); SaveBasketQuietly();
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
        if (!string.IsNullOrWhiteSpace(_historyFilter) || SelectedCategoryFilter != "全部")
        {
            _ = QueryMemoryBankAsync(_historyFilter, SelectedCategoryFilter);
            return;
        }

        string q = _historyFilter.Trim().ToLowerInvariant();
        History.Clear();
        foreach (var item in _allHistory)
        {
            if (!string.IsNullOrEmpty(q) && !item.SearchableText.Contains(q, StringComparison.Ordinal)) continue;
            bool inB = IsInBasket(item.Path);
            History.Add(inB ? item with { IsInBasket = true } : item);
        }
        TotalIndexedCount = Math.Max(TotalIndexedCount, History.Count);
        MatchedHistoryCount = History.Count;
        RaiseHistoryChanged();
    }

    private static (string? Kind, string? Category) MapCategoryChip(string chip) => chip switch
    {
        "全部" or "" => (null, null),
        "截屏" => ("screenshot", null),
        "录屏" => ("recording", null),
        _ => (null, chip)
    };

    private static ReimbursementExportResponse CallReimbursementEndpoint(object payload)
    {
        string raw = RustCoreBridge.CallJsonEndpoint(payload, NativeMethods.cf_export_reimbursement_json);
        using var doc = JsonDocument.Parse(raw);
        var root = doc.RootElement;
        bool ok = root.TryGetProperty("ok", out var okEl) && okEl.GetBoolean();
        string? message = root.TryGetProperty("message", out var msgEl) ? msgEl.GetString() : null;
        if (!ok) return new ReimbursementExportResponse { Ok = false, Message = message ?? "导出报销凭证包失败" };

        string? bundleDir = root.TryGetProperty("bundle_dir", out var bd) ? bd.GetString() : (root.TryGetProperty("output_dir", out var od) ? od.GetString() : null);
        string? csvPath = root.TryGetProperty("csv_path", out var cp) ? cp.GetString() : null;
        string? mdPath = root.TryGetProperty("summary_path", out var sp) ? sp.GetString() : (root.TryGetProperty("markdown_path", out var mp) ? mp.GetString() : null);
        int count = root.TryGetProperty("item_count", out var ic) ? ic.GetInt32() : (root.TryGetProperty("invoice_count", out var inv) ? inv.GetInt32() : 0);
        int dup = root.TryGetProperty("duplicate_count", out var dc) ? dc.GetInt32() : (root.TryGetProperty("duplicate_invoice_count", out var dic) ? dic.GetInt32() : 0);
        long totalCents = root.TryGetProperty("total_amount_cents", out var tac) ? tac.GetInt64() : 0;

        return new ReimbursementExportResponse
        {
            Ok = true,
            Message = message,
            OutputDir = bundleDir,
            CsvPath = csvPath,
            MarkdownPath = mdPath,
            InvoiceCount = count,
            DuplicateInvoiceCount = dup,
            TotalAmountCents = totalCents
        };
    }

    private static BugReportExportResponse CallBugReportEndpoint(object payload)
    {
        string raw = RustCoreBridge.CallJsonEndpoint(payload, NativeMethods.cf_export_bug_report_json);
        using var doc = JsonDocument.Parse(raw);
        var root = doc.RootElement;
        bool ok = root.TryGetProperty("ok", out var okEl) && okEl.GetBoolean();
        string? message = root.TryGetProperty("message", out var msgEl) ? msgEl.GetString() : null;
        if (!ok) return new BugReportExportResponse { Ok = false, Message = message ?? "导出故障复现包失败" };

        string? bundleDir = root.TryGetProperty("bundle_dir", out var bd) ? bd.GetString() : null;
        string? reportPath = root.TryGetProperty("report_path", out var rp) ? rp.GetString() : (root.TryGetProperty("markdown_path", out var mp) ? mp.GetString() : null);
        string? markdown = root.TryGetProperty("markdown", out var md) ? md.GetString() : (root.TryGetProperty("prompt_text", out var pt) ? pt.GetString() : null);
        int itemCount = root.TryGetProperty("item_count", out var ic) ? ic.GetInt32() : 0;

        return new BugReportExportResponse
        {
            Ok = true,
            Message = message,
            BundleDir = bundleDir,
            MarkdownPath = reportPath,
            PromptText = markdown,
            ItemCount = itemCount
        };
    }

    private void SyncHistoryBasketFlags()
    {
        for (int i = 0; i < History.Count; i++)
        {
            bool inB = IsInBasket(History[i].Path);
            if (History[i].IsInBasket != inB) History[i] = History[i] with { IsInBasket = inB };
        }
    }

    private void RaiseHistoryChanged()
    {
        OnPropertyChanged(nameof(IsHistoryEmpty));
        OnPropertyChanged(nameof(HistoryCountText));
        OnPropertyChanged(nameof(IsFinanceBannerVisible));
        OnPropertyChanged(nameof(FinanceSummaryText));
    }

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
