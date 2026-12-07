using System.IO;
using System.Windows;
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
    private FeedbackHudWindow? _feedbackHud;
    private ControlPanelWindow? _controlPanel;
    private bool _isCapturingScreenshot;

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
            _hotKeyService = new HotKeyService();
            _screenshotService = new ScreenshotService(_store);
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
                ShowStageHint("全屏录屏", "将在 M4 阶段接入 WGC + Media Foundation 录屏与系统内录");
                break;

            case HotKeyAction.ToggleRecordRegion:
                ShowStageHint("选区录屏", "将在 M4 阶段接入选区红框录屏与悬浮停录胶囊");
                break;

            case HotKeyAction.EmergencyReset:
                _trayService?.SetRecordingState(false);
                _store?.RefreshLight();
                _store?.SetStatus("急救复位完成：当前无活跃录屏，状态已确认空闲");
                _feedbackHud?.ShowMessage("急救复位完成", "当前无阻塞录屏会话，状态已确认处于空闲");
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
