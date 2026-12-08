using System.IO;
using System.Text.Json;
using System.Windows;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using ControlForge.App.Bridge;
using ControlForge.App.Services;
using ControlForge.App.State;
using ControlForge.App.Views;

namespace ControlForge.App;

/// <summary>控台 Windows 原生应用入口：单实例互斥、异常兜底、Rust 核心与托盘/热键调度。</summary>
public partial class App : Application
{
    private const string SingleInstanceMutexName = @"Local\ControlForge.Windows.SingleInstance";

    private Mutex? _singleInstanceMutex;
    private bool _ownsMutex;
    private ControlCenterStore? _store;
    private TrayService? _trayService;
    private HotKeyService? _hotKeyService;
    private ScreenshotService? _screenshotService;
    private RecordingService? _recordingService;
    private OcrAnalysisService? _ocrAnalysisService;
    private BatchOrganizerWindow? _batchOrganizerWindow;
    private QuickCaptureBarWindow? _quickCaptureBar;
    private RecordingHudWindow? _recordingHud;
    private FeedbackHudWindow? _feedbackHud;
    private ControlPanelWindow? _controlPanel;
    private bool _isCapturingScreenshot;
    private bool _isTogglingRecording;
    private bool _isRecognizingOcr;

    protected override void OnStartup(StartupEventArgs e)
    {
        if (TryRunHeadlessEntry(e.Args, out int headlessExitCode))
        {
            Environment.Exit(headlessExitCode);
            return;
        }

        base.OnStartup(e);
        DispatcherUnhandledException += OnDispatcherUnhandledException;
        AppDomain.CurrentDomain.UnhandledException += (_, args) => { if (args.ExceptionObject is Exception ex) WriteCrashLog("AppDomain", ex); };
        TaskScheduler.UnobservedTaskException += (_, args) => { WriteCrashLog("UnobservedTask", args.Exception); args.SetObserved(); };

        _singleInstanceMutex = new Mutex(true, SingleInstanceMutexName, out bool createdNew);
        _ownsMutex = createdNew;
        if (!createdNew)
        {
            MessageBox.Show("控台（ControlForge）已在后台托盘运行。\n请左键点击系统托盘图标或按 Alt + Shift + C 呼出面板。", "控台已在运行", MessageBoxButton.OK, MessageBoxImage.Information);
            Shutdown(0);
            return;
        }

        try
        {
            _store = new ControlCenterStore();
            _store.Initialize();
            _feedbackHud = new FeedbackHudWindow();
            _recordingHud = new RecordingHudWindow();
            _hotKeyService = new HotKeyService();
            _screenshotService = new ScreenshotService(_store);
            _recordingService = new RecordingService(_store);
            _ocrAnalysisService = new OcrAnalysisService(_store);
            _quickCaptureBar = new QuickCaptureBarWindow(_store, _ocrAnalysisService, _feedbackHud);
            _controlPanel = new ControlPanelWindow(_store, _hotKeyService, _feedbackHud);
            _trayService = new TrayService();

            bool zhOcrSupported = OcrAnalysisService.IsSimplifiedChineseOcrSupported();
            _store.RefreshOcrLanguageSupport(zhOcrSupported);
            WireEvents();

            IReadOnlyList<string> warnings = _hotKeyService.RegisterAll();
            if (warnings.Count > 0)
            {
                _store.SetStatus(warnings[0]);
                _feedbackHud.ShowMessage("部分快捷键被占用", warnings[0], isError: true, durationMs: 3600);
            }
            else if (!zhOcrSupported)
            {
                _store.SetStatus("缺少简体中文离线 OCR 语言包，请在控台面板点击「一键安装」");
                _feedbackHud.ShowMessage("缺少简体中文 OCR 语言包", "已在控台面板提供一键安装入口，暂回退英文识字", durationMs: 3600);
            }
            else
            {
                _feedbackHud.ShowMessage("控台已就绪", "左键托盘图标或按 Alt+Shift+C 呼出控制面板");
            }
        }
        catch (Exception ex)
        {
            WriteCrashLog("Startup", ex);
            MessageBox.Show($"控台启动失败：{ex.Message}\n请确认 controlforge_core.dll 位于程序同级目录。", "控台启动异常", MessageBoxButton.OK, MessageBoxImage.Error);
            CleanupResources();
            Shutdown(1);
        }
    }

    private static bool TryRunHeadlessEntry(string[] args, out int exitCode)
    {
        exitCode = 0;
        if (args is null || args.Length == 0) return false;

        if (Array.Exists(args, static a => string.Equals(a, "--mcp", StringComparison.OrdinalIgnoreCase)))
        {
            try
            {
                exitCode = NativeMethods.cf_run_mcp_stdio();
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine($"ControlForge MCP 启动失败：{ex.Message}");
                exitCode = 1;
            }
            return true;
        }

        int cliIdx = Array.FindIndex(args, static a => string.Equals(a, "--cli", StringComparison.OrdinalIgnoreCase));
        if (cliIdx >= 0)
        {
            AttachParentConsoleIfInteractive();
            try
            {
                string[] cliArgs = cliIdx + 1 < args.Length ? args[(cliIdx + 1)..] : [];
                string argsJson = JsonSerializer.Serialize(cliArgs, RustCoreBridge.JsonOptions);
                string outputJson = NativeMethods.CallRustJson(() => NativeMethods.cf_run_cli_json(NativeMethods.ToUtf8NullTerminated(argsJson)));
                Console.WriteLine(outputJson);
                Console.Out.Flush();

                try
                {
                    using var doc = JsonDocument.Parse(outputJson);
                    exitCode = doc.RootElement.TryGetProperty("ok", out var okEl) && okEl.ValueKind == JsonValueKind.True ? 0 : 1;
                }
                catch
                {
                    exitCode = 1;
                }
            }
            catch (Exception ex)
            {
                Console.WriteLine(JsonSerializer.Serialize(new { ok = false, message = $"CLI 执行异常：{ex.Message}" }, RustCoreBridge.JsonOptions));
                Console.Out.Flush();
                exitCode = 1;
            }
            return true;
        }

        return false;
    }

    private static void AttachParentConsoleIfInteractive()
    {
        if (Console.IsOutputRedirected) return;
        if (!Win32Interop.AttachConsole(Win32Interop.ATTACH_PARENT_PROCESS)) return;
        try { Console.OutputEncoding = new System.Text.UTF8Encoding(encoderShouldEmitUTF8Identifier: false); } catch { }
        try
        {
            Console.SetOut(new StreamWriter(Console.OpenStandardOutput(), Console.OutputEncoding) { AutoFlush = true });
        }
        catch { }
        if (!Console.IsErrorRedirected)
        {
            try
            {
                Console.SetError(new StreamWriter(Console.OpenStandardError(), Console.OutputEncoding) { AutoFlush = true });
            }
            catch { }
        }
    }

    protected override void OnExit(ExitEventArgs e)
    {
        CleanupResources();
        base.OnExit(e);
    }

    private void WireEvents()
    {
        if (_trayService is not null)
        {
            _trayService.TogglePanelRequested += () => _controlPanel?.ToggleVisibility();
            _trayService.OpenPanelRequested += () => _controlPanel?.ShowAtBottomRight();
            _trayService.ScreenshotRegionRequested += () => HandleAction(HotKeyAction.ScreenshotRegion);
            _trayService.RecordFullscreenRequested += () => HandleAction(HotKeyAction.ToggleRecordFullscreen);
            _trayService.RecordRegionRequested += () => HandleAction(HotKeyAction.ToggleRecordRegion);
            _trayService.EmergencyResetRequested += () => HandleAction(HotKeyAction.EmergencyReset);
            _trayService.BatchOrganizerRequested += OpenBatchOrganizerWindow;
            _trayService.ExitRequested += () => { CleanupResources(); Shutdown(0); };
        }
        if (_hotKeyService is not null) _hotKeyService.HotKeyPressed += HandleAction;
        if (_controlPanel is not null)
        {
            _controlPanel.ActionTriggered += HandleAction;
            _controlPanel.WindowScreenshotRequested += () => _ = ExecuteScreenshotAsync("window");
            _controlPanel.BatchOrganizerRequested += OpenBatchOrganizerWindow;
            _controlPanel.ReanalyzeRecordRequested += record => _ocrAnalysisService?.EnqueueReanalysis(record);
            _controlPanel.AnnotateRecordRequested += record => OpenAnnotationWindow(record.Path, _store?.GetCachedSensitiveBoxes(record.Path));
            _controlPanel.PinRecordRequested += record => OpenPinnedImageWindow(record.Path);
            _controlPanel.RedactRecordRequested += record => _ = ExecuteRedactRecordAsync(record);
        }
        if (_quickCaptureBar is not null)
        {
            _quickCaptureBar.AnnotateRequested += (path, boxes) => OpenAnnotationWindow(path, boxes);
            _quickCaptureBar.PinRequested += OpenPinnedImageWindow;
        }
        if (_ocrAnalysisService is not null) _ocrAnalysisService.AnalysisCompleted += OnOcrAnalysisCompleted;
        if (_recordingService is not null)
        {
            _recordingService.StateChanged += OnRecordingStateChanged;
            _recordingService.UnexpectedStop += OnRecordingUnexpectedStop;
        }
        if (_recordingHud is not null)
        {
            _recordingHud.StopRequested += () => _ = StopRecordingAsync();
            _recordingHud.EmergencyResetRequested += () => HandleAction(HotKeyAction.EmergencyReset);
        }
    }

    private void HandleAction(HotKeyAction action)
    {
        switch (action)
        {
            case HotKeyAction.TogglePanel: _controlPanel?.ToggleVisibility(); break;
            case HotKeyAction.ScreenshotRegion: _ = ExecuteScreenshotAsync("region"); break;
            case HotKeyAction.ScreenshotFullscreen: _ = ExecuteScreenshotAsync("fullscreen"); break;
            case HotKeyAction.ToggleRecordFullscreen: _ = ToggleRecordingAsync("fullscreen"); break;
            case HotKeyAction.ToggleRecordRegion: _ = ToggleRecordingAsync("region"); break;
            case HotKeyAction.EmergencyReset: ExecuteEmergencyReset(); break;
            case HotKeyAction.OcrRegion: _ = ExecuteRegionOcrAsync(); break;
            case HotKeyAction.VoiceAnnotateRegion: _ = ExecuteRegionAnnotateAsync(); break;
        }
    }

    private async Task HidePanelBriefAsync()
    {
        if (_controlPanel?.IsVisible == true) { _controlPanel.HidePanel(); await Task.Delay(80); }
    }

    private async Task ExecuteScreenshotAsync(string mode)
    {
        if (_isCapturingScreenshot || _screenshotService is null || _store is null) return;
        _isCapturingScreenshot = true;
        try
        {
            await HidePanelBriefAsync();
            ScreenshotCaptureResult result = mode switch
            {
                "fullscreen" => await _screenshotService.CaptureFullscreenAsync(),
                "window" => await _screenshotService.CaptureWindowAsync(),
                _ => await _screenshotService.CaptureRegionAsync()
            };
            if (result.Cancelled) { _store.SetStatus(result.Message); return; }
            if (!result.Ok || string.IsNullOrWhiteSpace(result.FilePath))
            {
                _store.SetStatus(result.Message);
                _feedbackHud?.ShowMessage("截屏失败", result.Message, isError: true);
                return;
            }
            _ = _store.RegisterCaptureRecord("screenshot", mode, result.FilePath);
            _ocrAnalysisService?.EnqueuePostCaptureAnalysis(result.FilePath, "screenshot", mode, result.Context);
            string clipText = result.CopiedToClipboard ? "，已复制剪贴板" : string.Empty;
            string hudTitle = $"截屏已保存（{result.Width}×{result.Height}{clipText}）";
            string fileName = Path.GetFileName(result.FilePath);
            _store.SetStatus($"{hudTitle} · {fileName}");
            _quickCaptureBar?.ShowForCapture(result.FilePath, result.Width, result.Height, result.CopiedToClipboard);
        }
        catch (Exception ex) { _store.SetStatus($"截屏出错：{ex.Message}"); _feedbackHud?.ShowMessage("截屏异常", ex.Message, isError: true); }
        finally { _isCapturingScreenshot = false; }
    }

    private async Task ToggleRecordingAsync(string requestedMode)
    {
        if (_isTogglingRecording || _isCapturingScreenshot || _recordingService is null || _store is null) return;
        if (_recordingService.Phase == RecordingPhase.Recording) { await StopRecordingAsync(); return; }
        if (_recordingService.Phase == RecordingPhase.Stopping) { _store.SetStatus("正在停录收尾，请稍候；如卡住可按 Alt+Shift+X 急救复位"); return; }

        _isTogglingRecording = true;
        try
        {
            await HidePanelBriefAsync();
            var snapshotProvider = new GdiScreenSnapshotProvider();
            bool isRegion = string.Equals(requestedMode, "region", StringComparison.OrdinalIgnoreCase);
            PixelRect targetRegion, screenBounds;
            if (isRegion)
            {
                PixelRect virtualBounds = snapshotProvider.GetVirtualScreenBounds();
                BitmapSource fullSnapshot = snapshotProvider.CaptureBounds(virtualBounds);
                var overlay = new RegionOverlayWindow(OverlayCaptureMode.Region, fullSnapshot, virtualBounds, null, "拖拽框选录屏区域 · Esc 或右键取消");
                OverlaySelectionResult? sel = overlay.ShowDialog() == true ? overlay.Result : null;
                if (sel is null) { _store.SetStatus("已取消选区录屏"); return; }
                targetRegion = RecordingGeometry.AlignEvenSize(sel.GlobalPhysicalBounds, virtualBounds);
                if (targetRegion.IsEmpty)
                {
                    _store.SetStatus("录屏选区过小（宽高均须至少 16 像素）");
                    _feedbackHud?.ShowMessage("选区过小", "录屏区域宽高均须至少 16 像素", isError: true);
                    return;
                }
                screenBounds = virtualBounds;
            }
            else
            {
                screenBounds = snapshotProvider.GetActiveMonitorBounds();
                targetRegion = RecordingGeometry.AlignEvenSize(screenBounds, screenBounds);
                if (targetRegion.IsEmpty)
                {
                    _store.SetStatus("无法获取有效全屏录屏范围");
                    _feedbackHud?.ShowMessage("全屏录屏失败", "无法获取有效显示器尺寸", isError: true);
                    return;
                }
            }

            RecordingSessionResult startResult = _recordingService.StartRecording(requestedMode, targetRegion, screenBounds);
            if (!startResult.Ok)
            {
                _trayService?.SetRecordingState(false);
                _store.SetStatus(startResult.Message);
                _feedbackHud?.ShowMessage("启动录屏失败", startResult.Message, isError: true);
                return;
            }

            HotKeyAction stopAction = isRegion ? HotKeyAction.ToggleRecordRegion : HotKeyAction.ToggleRecordFullscreen;
            string stopShortcut = _hotKeyService?.Bindings.GetBinding(stopAction).ShortcutText ?? (isRegion ? "Alt + Shift + 6" : "Alt + Shift + 5");
            _recordingHud?.ShowHud(isRegion, targetRegion, stopShortcut);
            _trayService?.SetRecordingState(true, 0);
            _store.SetStatus(startResult.Message);
        }
        catch (Exception ex)
        {
            _trayService?.SetRecordingState(false);
            _recordingHud?.HideHud();
            _store.SetStatus($"启动录屏出错：{ex.Message}");
            _feedbackHud?.ShowMessage("录屏异常", ex.Message, isError: true);
        }
        finally { _isTogglingRecording = false; }
    }

    private async Task StopRecordingAsync()
    {
        if (_isTogglingRecording || _recordingService is null || _store is null) return;
        _isTogglingRecording = true;
        try
        {
            _recordingHud?.UpdateElapsed(_recordingService.ElapsedSecs, isStopping: true);
            RecordingSessionResult result = await _recordingService.StopAsync();
            _recordingHud?.HideHud();
            _trayService?.SetRecordingState(false);
            _store.UpdateRecordingLiveState(RecordingPhase.Idle, string.Empty, 0);

            if (result.Cancelled) { _store.SetStatus(result.Message); return; }
            if (result.Ok && !string.IsNullOrWhiteSpace(result.FilePath))
            {
                _ = _store.RegisterCaptureRecord("recording", result.Mode, result.FilePath, (long)result.DurationSecs);
                _ocrAnalysisService?.EnqueuePostCaptureAnalysis(result.FilePath, "recording", result.Mode, result.DominantContext);
                string fileName = Path.GetFileName(result.FilePath);
                string title = $"录屏已保存（{RecordingHudLayout.FormatElapsedTime(result.DurationSecs)}）";
                _store.SetStatus($"{title} · {fileName}");
                _feedbackHud?.ShowMessage(title, fileName);
            }
            else
            {
                _store.SetStatus(result.Message);
                _feedbackHud?.ShowMessage(result.ForcedReset ? "停录超时已强制复位" : "录屏保存失败", result.Message, isError: true);
            }
        }
        catch (Exception ex)
        {
            _recordingHud?.HideHud();
            _trayService?.SetRecordingState(false);
            _store.SetStatus($"停止录屏异常：{ex.Message}");
            _feedbackHud?.ShowMessage("停录异常", ex.Message, isError: true);
        }
        finally { _isTogglingRecording = false; }
    }

    private void ExecuteEmergencyReset()
    {
        RecordingSessionResult res = _recordingService?.EmergencyReset()
            ?? new RecordingSessionResult(true, false, "当前无活跃录屏，状态已确认空闲", null, string.Empty, 0, false, null);
        _recordingHud?.HideHud();
        _trayService?.SetRecordingState(false);
        _store?.UpdateRecordingLiveState(RecordingPhase.Idle, string.Empty, 0);
        _store?.RefreshLight();
        _store?.SetStatus(res.Message);
        _feedbackHud?.ShowMessage("急救复位完成", res.Message);
    }

    private void RunOnUi(Action action)
    {
        if (Dispatcher.HasShutdownStarted) return;
        if (Dispatcher.CheckAccess()) action();
        else _ = Dispatcher.BeginInvoke(action);
    }

    private void OnRecordingStateChanged(RecordingStatusSnapshot s) => RunOnUi(() =>
    {
        _store?.UpdateRecordingLiveState(s.Phase, s.Mode, s.ElapsedSecs);
        if (s.Phase == RecordingPhase.Recording)
        {
            _trayService?.SetRecordingState(true, s.ElapsedSecs);
            _recordingHud?.UpdateElapsed(s.ElapsedSecs, isStopping: false);
        }
        else if (s.Phase == RecordingPhase.Stopping) _recordingHud?.UpdateElapsed(s.ElapsedSecs, isStopping: true);
        else _trayService?.SetRecordingState(false);
    });

    private void OnRecordingUnexpectedStop(RecordingSessionResult r) => RunOnUi(() =>
    {
        _recordingHud?.HideHud();
        _trayService?.SetRecordingState(false);
        _store?.UpdateRecordingLiveState(RecordingPhase.Idle, string.Empty, 0);
        _store?.SetStatus(r.Message);
        _feedbackHud?.ShowMessage("录屏异常已自动复位", r.Message, isError: true);
    });

    private async Task ExecuteRegionOcrAsync()
    {
        if (_isRecognizingOcr || _isCapturingScreenshot || _ocrAnalysisService is null || _store is null) return;
        _isRecognizingOcr = true;
        try
        {
            await HidePanelBriefAsync();
            var snapshotProvider = new GdiScreenSnapshotProvider();
            PixelRect virtualBounds = snapshotProvider.GetVirtualScreenBounds();
            BitmapSource fullSnapshot = snapshotProvider.CaptureBounds(virtualBounds);
            var overlay = new RegionOverlayWindow(OverlayCaptureMode.Region, fullSnapshot, virtualBounds, null, "拖拽框选要离线识别文字的区域 · Esc 或右键取消");
            OverlaySelectionResult? sel = overlay.ShowDialog() == true ? overlay.Result : null;
            if (sel is null) { _store.SetStatus("已取消框选秒识字"); return; }

            BitmapSource cropped = ScreenshotService.CropBitmap(fullSnapshot, virtualBounds, sel.GlobalPhysicalBounds);
            OcrRecognitionOutput ocr = await _ocrAnalysisService.RecognizeBitmapSourceAsync(cropped);
            _store.RefreshOcrLanguageSupport(ocr.ChineseLanguageSupported);
            if (string.IsNullOrWhiteSpace(ocr.FullText))
            {
                if (!ocr.ChineseLanguageSupported)
                {
                    _store.SetStatus("未识别到文字 · 缺少简体中文 OCR 语言包，请在控台面板点击「一键安装」");
                    _feedbackHud?.ShowMessage("未识别到文字（缺少中文 OCR 包）", "请打开控台面板点击「一键安装」添加简体中文离线识字包", isError: true, durationMs: 3600);
                }
                else
                {
                    _store.SetStatus("框选区域内未识别到有效文字");
                    _feedbackHud?.ShowMessage("未识别到文字", "请尝试框选字号更大或对比度更清晰的文本区域");
                }
                return;
            }
            bool copied = VideoBasketExporter.TryCopyTextToClipboard(ocr.FullText);
            string oneLine = ocr.FullText.Replace("\r\n", " ", StringComparison.Ordinal).Replace('\n', ' ').Trim();
            string preview = oneLine.Length <= 48 ? oneLine : $"{oneLine[..48]}…";
            if (!copied)
            {
                _store.SetStatus($"已识别 {ocr.FullText.Length} 字，但写入剪贴板失败");
                _feedbackHud?.ShowMessage("识别完成（剪贴板写入失败）", preview, isError: true);
                return;
            }
            if (!ocr.ChineseLanguageSupported)
            {
                _store.SetStatus($"已复制识字结果（缺少中文 OCR 包，英文回退）：{preview}");
                _feedbackHud?.ShowMessage("已复制识字结果（建议安装中文包）", preview, durationMs: 3400);
            }
            else
            {
                _store.SetStatus($"已离线识别并复制 {ocr.FullText.Length} 字：{preview}");
                _feedbackHud?.ShowMessage($"已复制 {ocr.FullText.Length} 字到剪贴板", preview);
            }
        }
        catch (Exception ex) { _store.SetStatus($"框选识字出错：{ex.Message}"); _feedbackHud?.ShowMessage("离线 OCR 异常", ex.Message, isError: true); }
        finally { _isRecognizingOcr = false; }
    }

    private void OpenAnnotationWindow(string imagePath, IReadOnlyList<SensitiveBox>? sensitiveBoxes = null)
    {
        if (_store is null || string.IsNullOrWhiteSpace(imagePath) || !File.Exists(imagePath))
        {
            _feedbackHud?.ShowMessage("无法打开批注窗", "目标图片文件不存在", isError: true);
            return;
        }
        try
        {
            var win = new AnnotationWindow(_store, _ocrAnalysisService, _feedbackHud, imagePath, sensitiveBoxes);
            win.Show();
            win.Activate();
        }
        catch (Exception ex)
        {
            _store.SetStatus($"打开批注窗口失败：{ex.Message}");
            _feedbackHud?.ShowMessage("打开批注窗口失败", ex.Message, isError: true);
        }
    }

    private void OpenPinnedImageWindow(string imagePath)
    {
        if (_store is null || string.IsNullOrWhiteSpace(imagePath) || !File.Exists(imagePath))
        {
            _feedbackHud?.ShowMessage("钉屏失败", "目标图片文件不存在", isError: true);
            return;
        }
        try
        {
            var win = new PinnedImageWindow(_store, _ocrAnalysisService, _feedbackHud, imagePath);
            win.Show();
            win.Activate();
        }
        catch (Exception ex)
        {
            _store.SetStatus($"置顶贴图失败：{ex.Message}");
            _feedbackHud?.ShowMessage("钉屏失败", ex.Message, isError: true);
        }
    }

    private async Task ExecuteRegionAnnotateAsync()
    {
        if (_isCapturingScreenshot || _screenshotService is null || _store is null) return;
        _isCapturingScreenshot = true;
        try
        {
            await HidePanelBriefAsync();
            ScreenshotCaptureResult result = await _screenshotService.CaptureRegionAsync();
            if (result.Cancelled) { _store.SetStatus(result.Message); return; }
            if (!result.Ok || string.IsNullOrWhiteSpace(result.FilePath))
            {
                _store.SetStatus(result.Message);
                _feedbackHud?.ShowMessage("批注截屏失败", result.Message, isError: true);
                return;
            }
            _ = _store.RegisterCaptureRecord("screenshot", "region", result.FilePath);
            _ocrAnalysisService?.EnqueuePostCaptureAnalysis(result.FilePath, "screenshot", "region", result.Context);
            OpenAnnotationWindow(result.FilePath, _store.GetCachedSensitiveBoxes(result.FilePath));
        }
        catch (Exception ex)
        {
            _store.SetStatus($"批注截屏异常：{ex.Message}");
            _feedbackHud?.ShowMessage("批注截屏异常", ex.Message, isError: true);
        }
        finally { _isCapturingScreenshot = false; }
    }

    private async Task ExecuteRedactRecordAsync(CaptureRecord record)
    {
        if (_store is null || string.IsNullOrWhiteSpace(record.Path) || !File.Exists(record.Path))
        {
            _feedbackHud?.ShowMessage("脱敏失败", "原图片文件不存在", isError: true);
            return;
        }

        IReadOnlyList<SensitiveBox> boxes = _store.GetCachedSensitiveBoxes(record.Path);
        if (boxes.Count == 0 && _ocrAnalysisService is not null)
        {
            _store.SetStatus($"正在离线检测敏感信息：{record.FileName}");
            try
            {
                CaptureAnalysisResponse resp = await _ocrAnalysisService.AnalyzeMediaFileAsync(
                    record.Path, record.Kind, record.Mode, _store.Config.NamingStyle, null, null, record.CreatedAtEpoch > 0 ? record.CreatedAtEpoch : null);
                if (resp.SensitiveBoxes is { Count: > 0 })
                {
                    boxes = resp.SensitiveBoxes;
                    _store.CacheSensitiveBoxes(record.Path, boxes);
                }
            }
            catch { }
        }

        if (boxes.Count == 0)
        {
            _store.SetStatus("未检测到自动脱敏敏感信息，已为您打开批注窗口手动涂抹");
            OpenAnnotationWindow(record.Path);
            return;
        }

        (bool ok, string msg, _) = _store.RedactAndCopyImage(record.Path, boxes);
        _feedbackHud?.ShowMessage(ok ? "已一键脱敏并复制" : "脱敏失败", msg, isError: !ok);
    }

    private void OpenBatchOrganizerWindow()
    {
        if (_store is null || _ocrAnalysisService is null) return;
        if (_batchOrganizerWindow is not null)
        {
            if (_batchOrganizerWindow.WindowState == WindowState.Minimized) _batchOrganizerWindow.WindowState = WindowState.Normal;
            _batchOrganizerWindow.Activate();
            return;
        }
        var win = new BatchOrganizerWindow(_store, _ocrAnalysisService);
        win.Closed += (_, _) => { if (ReferenceEquals(_batchOrganizerWindow, win)) _batchOrganizerWindow = null; };
        _batchOrganizerWindow = win;
        win.Show();
        win.Activate();
    }

    private void OnOcrAnalysisCompleted(CaptureAnalysisOutcome outcome) => RunOnUi(() =>
    {
        if (outcome.Renamed)
            _quickCaptureBar?.HandleRenamedPath(outcome.OriginalPath, outcome.FinalPath);
        if (outcome.Response.SensitiveBoxes is { Count: > 0 } boxes)
        {
            _store?.CacheSensitiveBoxes(outcome.OriginalPath, boxes);
            _store?.CacheSensitiveBoxes(outcome.FinalPath, boxes);
            _quickCaptureBar?.UpdateSensitiveBoxes(outcome.FinalPath, boxes);
        }
        string category = string.IsNullOrWhiteSpace(outcome.Response.Category) ? "已识别" : outcome.Response.Category!;
        string label = !string.IsNullOrWhiteSpace(outcome.Response.DisplayTitle) ? outcome.Response.DisplayTitle! : Path.GetFileName(outcome.FinalPath);
        _store?.SetStatus(outcome.Renamed ? $"已智能归档「{category}」· {Path.GetFileName(outcome.FinalPath)}" : $"已完成离线分析「{category}」· {label}");
        if (!outcome.ChineseLanguageSupported)
            _feedbackHud?.ShowMessage($"离线识别「{category}」（缺少中文 OCR 包）", $"{label} · 建议点击面板「一键安装」", durationMs: 3200);
    });

    private void CleanupResources()
    {
        if (_ocrAnalysisService is not null) { _ocrAnalysisService.AnalysisCompleted -= OnOcrAnalysisCompleted; _ocrAnalysisService.Dispose(); _ocrAnalysisService = null; }
        _quickCaptureBar?.Close(); _quickCaptureBar = null;
        PinnedImageWindow.CloseAll();
        _batchOrganizerWindow?.Close(); _batchOrganizerWindow = null;
        if (_recordingService is not null) { _recordingService.StateChanged -= OnRecordingStateChanged; _recordingService.UnexpectedStop -= OnRecordingUnexpectedStop; _recordingService.Dispose(); _recordingService = null; }
        _recordingHud?.Close(); _recordingHud = null;
        _hotKeyService?.Dispose(); _hotKeyService = null;
        _trayService?.Dispose(); _trayService = null;
        _controlPanel?.Close(); _controlPanel = null;
        _feedbackHud?.Close(); _feedbackHud = null;
        _store?.Shutdown(); _store = null;
        if (_ownsMutex && _singleInstanceMutex is not null) { try { _singleInstanceMutex.ReleaseMutex(); } catch { } _ownsMutex = false; }
        _singleInstanceMutex?.Dispose(); _singleInstanceMutex = null;
    }

    private void OnDispatcherUnhandledException(object sender, DispatcherUnhandledExceptionEventArgs e)
    {
        WriteCrashLog("Dispatcher", e.Exception);
        e.Handled = true;
        _store?.SetStatus($"界面异常已拦截：{e.Exception.Message}");
        _feedbackHud?.ShowMessage("操作遇到异常", e.Exception.Message, isError: true);
    }

    private static void WriteCrashLog(string source, Exception ex)
    {
        try
        {
            string localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            if (string.IsNullOrWhiteSpace(localAppData)) return;
            string dir = Path.Combine(localAppData, "ControlForge");
            Directory.CreateDirectory(dir);
            File.AppendAllText(Path.Combine(dir, "crash.log"), $"[{DateTime.Now:yyyy-MM-dd HH:mm:ss}] [{source}] {ex}{Environment.NewLine}{Environment.NewLine}");
        }
        catch { }
    }
}
