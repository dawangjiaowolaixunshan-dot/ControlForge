using System.IO;
using System.Windows;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using ControlForge.App.Services;
using ControlForge.App.State;
using ControlForge.App.Views;

namespace ControlForge.App;

/// <summary>
/// 控台 Windows 原生应用入口：单实例互斥、异常兜底、Rust 核心生命周期与托盘/热键调度。
/// </summary>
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
    private RecordingHudWindow? _recordingHud;
    private FeedbackHudWindow? _feedbackHud;
    private ControlPanelWindow? _controlPanel;
    private bool _isCapturingScreenshot;
    private bool _isTogglingRecording;

    protected override void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);
        RegisterGlobalExceptionHandlers();

        _singleInstanceMutex = new Mutex(true, SingleInstanceMutexName, out bool createdNew);
        _ownsMutex = createdNew;
        if (!createdNew)
        {
            MessageBox.Show(
                "控台（ControlForge）已在后台托盘运行。\n请左键点击系统托盘图标或按 Alt + Shift + C 呼出面板。",
                "控台已在运行",
                MessageBoxButton.OK,
                MessageBoxImage.Information);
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
            _controlPanel = new ControlPanelWindow(_store, _hotKeyService, _feedbackHud);
            _trayService = new TrayService();

            WireEvents();

            IReadOnlyList<string> hotKeyWarnings = _hotKeyService.RegisterAll();
            if (hotKeyWarnings.Count > 0)
            {
                _store.SetStatus(hotKeyWarnings[0]);
                _feedbackHud.ShowMessage("部分快捷键被占用", hotKeyWarnings[0], isError: true, durationMs: 3600);
            }
            else
            {
                _feedbackHud.ShowMessage("控台已就绪", "左键托盘图标或按 Alt+Shift+C 呼出控制面板");
            }
        }
        catch (Exception ex)
        {
            WriteCrashLog("Startup", ex);
            MessageBox.Show(
                $"控台启动失败：{ex.Message}\n请确认 controlforge_core.dll 位于程序同级目录。",
                "控台启动异常",
                MessageBoxButton.OK,
                MessageBoxImage.Error);
            CleanupResources();
            Shutdown(1);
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
            _trayService.ExitRequested += ExitApplication;
        }

        if (_hotKeyService is not null)
        {
            _hotKeyService.HotKeyPressed += HandleAction;
        }

        if (_controlPanel is not null)
        {
            _controlPanel.ActionTriggered += HandleAction;
            _controlPanel.WindowScreenshotRequested += () => _ = ExecuteScreenshotAsync("window");
        }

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
            case HotKeyAction.TogglePanel:
                _controlPanel?.ToggleVisibility();
                break;

            case HotKeyAction.ScreenshotRegion:
                _ = ExecuteScreenshotAsync("region");
                break;

            case HotKeyAction.ScreenshotFullscreen:
                _ = ExecuteScreenshotAsync("fullscreen");
                break;

            case HotKeyAction.ToggleRecordFullscreen:
                _ = ToggleRecordingAsync("fullscreen");
                break;

            case HotKeyAction.ToggleRecordRegion:
                _ = ToggleRecordingAsync("region");
                break;

            case HotKeyAction.EmergencyReset:
                ExecuteEmergencyReset();
                break;

            case HotKeyAction.OcrRegion:
                ShowStageHint("框选秒识字（OCR）", "将在 M5 阶段接入 Windows.Media.Ocr 离线识字");
                break;

            case HotKeyAction.VoiceAnnotateRegion:
                ShowStageHint("口播批注截屏（预留）", "口播批注功能将在第二期版本提供");
                break;
        }
    }

    private async Task ExecuteScreenshotAsync(string mode)
    {
        if (_isCapturingScreenshot || _screenshotService is null || _store is null)
        {
            return;
        }

        _isCapturingScreenshot = true;
        try
        {
            if (_controlPanel?.IsVisible == true)
            {
                _controlPanel.HidePanel();
                await Task.Delay(80);
            }

            ScreenshotCaptureResult result = mode switch
            {
                "fullscreen" => await _screenshotService.CaptureFullscreenAsync(),
                "window" => await _screenshotService.CaptureWindowAsync(),
                _ => await _screenshotService.CaptureRegionAsync()
            };

            if (result.Cancelled)
            {
                _store.SetStatus(result.Message);
                return;
            }

            if (!result.Ok || string.IsNullOrWhiteSpace(result.FilePath))
            {
                _store.SetStatus(result.Message);
                _feedbackHud?.ShowMessage("截屏失败", result.Message, isError: true);
                return;
            }

            _ = _store.RegisterCaptureRecord("screenshot", mode, result.FilePath);

            string clipText = result.CopiedToClipboard ? "，已复制剪贴板" : string.Empty;
            string hudTitle = $"截屏已保存（{result.Width}×{result.Height}{clipText}）";
            string fileName = Path.GetFileName(result.FilePath);
            _store.SetStatus($"{hudTitle} · {fileName}");
            _feedbackHud?.ShowMessage(hudTitle, fileName);
        }
        catch (Exception ex)
        {
            _store.SetStatus($"截屏出错：{ex.Message}");
            _feedbackHud?.ShowMessage("截屏异常", ex.Message, isError: true);
        }
        finally
        {
            _isCapturingScreenshot = false;
        }
    }

    private async Task ToggleRecordingAsync(string requestedMode)
    {
        if (_isTogglingRecording || _isCapturingScreenshot || _recordingService is null || _store is null)
        {
            return;
        }

        RecordingPhase currentPhase = _recordingService.Phase;
        if (currentPhase == RecordingPhase.Recording)
        {
            await StopRecordingAsync();
            return;
        }

        if (currentPhase == RecordingPhase.Stopping)
        {
            _store.SetStatus("正在停录收尾，请稍候；如卡住可按 Alt+Shift+X 急救复位");
            return;
        }

        _isTogglingRecording = true;
        try
        {
            if (_controlPanel?.IsVisible == true)
            {
                _controlPanel.HidePanel();
                await Task.Delay(80);
            }

            var snapshotProvider = new GdiScreenSnapshotProvider();
            PixelRect targetRegion;
            PixelRect screenBounds;

            if (string.Equals(requestedMode, "region", StringComparison.OrdinalIgnoreCase))
            {
                PixelRect virtualBounds = snapshotProvider.GetVirtualScreenBounds();
                BitmapSource fullSnapshot = snapshotProvider.CaptureBounds(virtualBounds);

                var overlay = new RegionOverlayWindow(
                    OverlayCaptureMode.Region,
                    fullSnapshot,
                    virtualBounds,
                    windows: null,
                    regionIdlePrompt: "拖拽框选录屏区域 · Esc 或右键取消");
                bool? confirmed = overlay.ShowDialog();
                OverlaySelectionResult? selection = confirmed == true ? overlay.Result : null;
                if (selection is null)
                {
                    _store.SetStatus("已取消选区录屏");
                    return;
                }

                PixelRect aligned = RecordingGeometry.AlignEvenSize(selection.GlobalPhysicalBounds, virtualBounds);
                if (aligned.IsEmpty)
                {
                    _store.SetStatus("录屏选区过小（宽高均须至少 16 像素）");
                    _feedbackHud?.ShowMessage("选区过小", "录屏区域宽高均须至少 16 像素", isError: true);
                    return;
                }

                targetRegion = aligned;
                screenBounds = virtualBounds;
            }
            else
            {
                PixelRect monitorBounds = snapshotProvider.GetActiveMonitorBounds();
                PixelRect aligned = RecordingGeometry.AlignEvenSize(monitorBounds, monitorBounds);
                if (aligned.IsEmpty)
                {
                    _store.SetStatus("无法获取有效全屏录屏范围");
                    _feedbackHud?.ShowMessage("全屏录屏失败", "无法获取有效显示器尺寸", isError: true);
                    return;
                }

                targetRegion = aligned;
                screenBounds = monitorBounds;
            }

            RecordingSessionResult startResult = _recordingService.StartRecording(
                requestedMode,
                targetRegion,
                screenBounds);

            if (!startResult.Ok)
            {
                _trayService?.SetRecordingState(false);
                _store.SetStatus(startResult.Message);
                _feedbackHud?.ShowMessage("启动录屏失败", startResult.Message, isError: true);
                return;
            }

            bool isRegion = string.Equals(requestedMode, "region", StringComparison.OrdinalIgnoreCase);
            HotKeyAction stopAction = isRegion
                ? HotKeyAction.ToggleRecordRegion
                : HotKeyAction.ToggleRecordFullscreen;
            string stopShortcut = _hotKeyService?.Bindings.GetBinding(stopAction).ShortcutText
                ?? (isRegion ? "Alt + Shift + 6" : "Alt + Shift + 5");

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
        finally
        {
            _isTogglingRecording = false;
        }
    }

    private async Task StopRecordingAsync()
    {
        if (_isTogglingRecording || _recordingService is null || _store is null)
        {
            return;
        }

        _isTogglingRecording = true;
        try
        {
            _recordingHud?.UpdateElapsed(_recordingService.ElapsedSecs, isStopping: true);
            RecordingSessionResult result = await _recordingService.StopAsync();

            _recordingHud?.HideHud();
            _trayService?.SetRecordingState(false);
            _store.UpdateRecordingLiveState(RecordingPhase.Idle, string.Empty, 0);

            if (result.Cancelled)
            {
                _store.SetStatus(result.Message);
                return;
            }

            if (result.Ok && !string.IsNullOrWhiteSpace(result.FilePath))
            {
                _ = _store.RegisterCaptureRecord(
                    "recording",
                    result.Mode,
                    result.FilePath,
                    (long)result.DurationSecs);

                string fileName = Path.GetFileName(result.FilePath);
                string durText = RecordingHudLayout.FormatElapsedTime(result.DurationSecs);
                string title = $"录屏已保存（{durText}）";
                _store.SetStatus($"{title} · {fileName}");
                _feedbackHud?.ShowMessage(title, fileName);
            }
            else
            {
                _store.SetStatus(result.Message);
                _feedbackHud?.ShowMessage(
                    result.ForcedReset ? "停录超时已强制复位" : "录屏保存失败",
                    result.Message,
                    isError: true);
            }
        }
        catch (Exception ex)
        {
            _recordingHud?.HideHud();
            _trayService?.SetRecordingState(false);
            _store.SetStatus($"停止录屏异常：{ex.Message}");
            _feedbackHud?.ShowMessage("停录异常", ex.Message, isError: true);
        }
        finally
        {
            _isTogglingRecording = false;
        }
    }

    private void ExecuteEmergencyReset()
    {
        RecordingSessionResult resetResult = _recordingService?.EmergencyReset()
            ?? new RecordingSessionResult(true, false, "当前无活跃录屏，状态已确认空闲", null, string.Empty, 0, false, null);

        _recordingHud?.HideHud();
        _trayService?.SetRecordingState(false);
        _store?.UpdateRecordingLiveState(RecordingPhase.Idle, string.Empty, 0);
        _store?.RefreshLight();
        _store?.SetStatus(resetResult.Message);
        _feedbackHud?.ShowMessage("急救复位完成", resetResult.Message);
    }

    private void OnRecordingStateChanged(RecordingStatusSnapshot snapshot)
    {
        if (Dispatcher.HasShutdownStarted)
        {
            return;
        }

        void Apply()
        {
            _store?.UpdateRecordingLiveState(snapshot.Phase, snapshot.Mode, snapshot.ElapsedSecs);
            if (snapshot.Phase == RecordingPhase.Recording)
            {
                _trayService?.SetRecordingState(true, snapshot.ElapsedSecs);
                _recordingHud?.UpdateElapsed(snapshot.ElapsedSecs, isStopping: false);
            }
            else if (snapshot.Phase == RecordingPhase.Stopping)
            {
                _recordingHud?.UpdateElapsed(snapshot.ElapsedSecs, isStopping: true);
            }
            else
            {
                _trayService?.SetRecordingState(false);
            }
        }

        if (Dispatcher.CheckAccess())
        {
            Apply();
        }
        else
        {
            _ = Dispatcher.BeginInvoke((Action)Apply);
        }
    }

    private void OnRecordingUnexpectedStop(RecordingSessionResult result)
    {
        if (Dispatcher.HasShutdownStarted)
        {
            return;
        }

        void Apply()
        {
            _recordingHud?.HideHud();
            _trayService?.SetRecordingState(false);
            _store?.UpdateRecordingLiveState(RecordingPhase.Idle, string.Empty, 0);
            _store?.SetStatus(result.Message);
            _feedbackHud?.ShowMessage("录屏异常已自动复位", result.Message, isError: true);
        }

        if (Dispatcher.CheckAccess())
        {
            Apply();
        }
        else
        {
            _ = Dispatcher.BeginInvoke((Action)Apply);
        }
    }

    private void ShowStageHint(string title, string detail)
    {
        _store?.SetStatus($"{title}：{detail}");
        _feedbackHud?.ShowMessage(title, detail);
    }

    private void ExitApplication()
    {
        CleanupResources();
        Shutdown(0);
    }

    private void CleanupResources()
    {
        if (_recordingService is not null)
        {
            _recordingService.StateChanged -= OnRecordingStateChanged;
            _recordingService.UnexpectedStop -= OnRecordingUnexpectedStop;
            _recordingService.Dispose();
            _recordingService = null;
        }

        if (_recordingHud is not null)
        {
            _recordingHud.Close();
            _recordingHud = null;
        }

        _hotKeyService?.Dispose();
        _hotKeyService = null;

        _trayService?.Dispose();
        _trayService = null;

        if (_controlPanel is not null)
        {
            _controlPanel.Close();
            _controlPanel = null;
        }

        if (_feedbackHud is not null)
        {
            _feedbackHud.Close();
            _feedbackHud = null;
        }

        _store?.Shutdown();
        _store = null;

        if (_ownsMutex && _singleInstanceMutex is not null)
        {
            try
            {
                _singleInstanceMutex.ReleaseMutex();
            }
            catch
            {
                // 忽略重复释放
            }
            _ownsMutex = false;
        }

        _singleInstanceMutex?.Dispose();
        _singleInstanceMutex = null;
    }

    private void RegisterGlobalExceptionHandlers()
    {
        DispatcherUnhandledException += OnDispatcherUnhandledException;
        AppDomain.CurrentDomain.UnhandledException += OnCurrentDomainUnhandledException;
        TaskScheduler.UnobservedTaskException += OnUnobservedTaskException;
    }

    private void OnDispatcherUnhandledException(object sender, DispatcherUnhandledExceptionEventArgs e)
    {
        WriteCrashLog("Dispatcher", e.Exception);
        e.Handled = true;
        _store?.SetStatus($"界面异常已拦截：{e.Exception.Message}");
        _feedbackHud?.ShowMessage("操作遇到异常", e.Exception.Message, isError: true);
    }

    private static void OnCurrentDomainUnhandledException(object sender, UnhandledExceptionEventArgs e)
    {
        if (e.ExceptionObject is Exception ex)
        {
            WriteCrashLog("AppDomain", ex);
        }
    }

    private static void OnUnobservedTaskException(object? sender, UnobservedTaskExceptionEventArgs e)
    {
        WriteCrashLog("UnobservedTask", e.Exception);
        e.SetObserved();
    }

    private static void WriteCrashLog(string source, Exception ex)
    {
        try
        {
            string localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            if (string.IsNullOrWhiteSpace(localAppData))
            {
                return;
            }

            string dir = Path.Combine(localAppData, "ControlForge");
            Directory.CreateDirectory(dir);
            string logPath = Path.Combine(dir, "crash.log");
            string entry = $"[{DateTimeOffset.Now:yyyy-MM-dd HH:mm:ss zzz}] [{source}] {ex}\n\n";
            File.AppendAllText(logPath, entry);
        }
        catch
        {
            // 日志写入失败不应引发二次异常
        }
    }
}
