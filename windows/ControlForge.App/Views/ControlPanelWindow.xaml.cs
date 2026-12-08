using System.Diagnostics;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using ControlForge.App.Bridge;
using ControlForge.App.Services;
using ControlForge.App.State;

namespace ControlForge.App.Views;

/// <summary>
/// 右下角毛玻璃主控台与设置窗口：支持 Win11 亚克力 / Win10 降级、图钉固定、失焦收起与 8 组热键改键。
/// </summary>
public partial class ControlPanelWindow : Window
{
    private readonly ControlCenterStore _store;
    private readonly HotKeyService _hotKeyService;
    private readonly FeedbackHudWindow _feedbackHud;

    private bool _isPinned;
    private bool _showingSettings;
    private bool _isSyncingConfigUi;
    private HotKeyAction? _capturingAction;

    public ControlPanelWindow(
        ControlCenterStore store,
        HotKeyService hotKeyService,
        FeedbackHudWindow feedbackHud)
    {
        _store = store;
        _hotKeyService = hotKeyService;
        _feedbackHud = feedbackHud;

        InitializeComponent();
        DataContext = _store;

        SyncConfigToInputs();
        RefreshHotKeyList();
    }

    public event Action<HotKeyAction>? ActionTriggered;
    public event Action? WindowScreenshotRequested;
    public event Action? BatchOrganizerRequested;
    public event Action<CaptureRecord>? ReanalyzeRecordRequested;

    public void ShowAtBottomRight()
    {
        _store.RefreshLight();
        SyncConfigToInputs();
        RefreshHotKeyList();

        Rect workArea = SystemParameters.WorkArea;
        MaxHeight = Math.Max(360, workArea.Height - 24);
        double scrollBudget = Math.Max(240, workArea.Height - 130);
        MainViewScroll.MaxHeight = scrollBudget;
        SettingsViewScroll.MaxHeight = scrollBudget;

        if (!IsVisible)
        {
            Show();
        }

        UpdateLayout();
        PositionAtBottomRight();
        Activate();
    }

    public void ToggleVisibility()
    {
        if (IsVisible)
        {
            HidePanel();
        }
        else
        {
            ShowAtBottomRight();
        }
    }

    public void HidePanel()
    {
        CancelHotKeyCapture();
        if (IsVisible)
        {
            Hide();
        }
    }

    private void PositionAtBottomRight()
    {
        Rect workArea = SystemParameters.WorkArea;
        double width = ActualWidth > 0 ? ActualWidth : Width;
        double height = ActualHeight > 0 ? ActualHeight : 460;
        Left = workArea.Right - width - 12;
        Top = workArea.Bottom - height - 12;
    }

    private void OnWindowSourceInitialized(object? sender, EventArgs e)
    {
        IntPtr hwnd = new WindowInteropHelper(this).Handle;
        bool hasGlass = Win32Interop.TryApplyGlassBackdrop(hwnd);
        RootCard.Background = new SolidColorBrush(
            hasGlass
                ? Color.FromArgb(0xBA, 0x16, 0x1B, 0x26)
                : Color.FromArgb(0xEC, 0x18, 0x1E, 0x29));
    }

    private void OnWindowDeactivated(object? sender, EventArgs e)
    {
        if (!_isPinned && _capturingAction is null && IsVisible)
        {
            HidePanel();
        }
    }

    private void OnWindowSizeChanged(object sender, SizeChangedEventArgs e)
    {
        if (IsVisible)
        {
            PositionAtBottomRight();
        }
    }

    private void OnWindowPreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (_capturingAction is HotKeyAction targetAction)
        {
            e.Handled = true;
            if (e.Key == Key.Escape)
            {
                CancelHotKeyCapture();
                _store.SetStatus("已取消快捷键修改");
                return;
            }

            if (!HotKeyBindings.TryConvertWpfKeyEvent(
                e.Key,
                e.SystemKey,
                Keyboard.Modifiers,
                out uint mods,
                out uint vk))
            {
                return;
            }

            bool ok = _hotKeyService.TryRebind(targetAction, mods, vk, out string msg);
            _capturingAction = null;
            HotKeyCaptureBanner.Visibility = Visibility.Collapsed;
            _ = _hotKeyService.ResumeAll();
            RefreshHotKeyList();

            _store.SetStatus(msg);
            _feedbackHud.ShowMessage(ok ? "快捷键已更新" : "快捷键设置失败", msg, !ok);
            return;
        }

        if (e.Key == Key.Escape && !_isPinned)
        {
            e.Handled = true;
            HidePanel();
        }
    }

    private void OnPinButtonClick(object sender, RoutedEventArgs e)
    {
        _isPinned = !_isPinned;
        PinButton.Content = _isPinned ? "已固定" : "固定";
        PinButton.Background = new SolidColorBrush(
            _isPinned
                ? Color.FromArgb(0x55, 0x38, 0xBD, 0xF8)
                : Color.FromArgb(0x1E, 0xFF, 0xFF, 0xFF));
        _store.SetStatus(_isPinned ? "已固定在右下角（失焦不自动隐藏）" : "已取消固定（失焦自动隐藏）");
    }

    private void OnSettingsToggleClick(object sender, RoutedEventArgs e)
    {
        _showingSettings = !_showingSettings;
        if (_showingSettings)
        {
            SyncConfigToInputs();
            RefreshHotKeyList();
            MainViewScroll.Visibility = Visibility.Collapsed;
            SettingsViewScroll.Visibility = Visibility.Visible;
            SettingsToggleButton.Content = "返回";
        }
        else
        {
            CancelHotKeyCapture();
            SettingsViewScroll.Visibility = Visibility.Collapsed;
            MainViewScroll.Visibility = Visibility.Visible;
            SettingsToggleButton.Content = "设置";
        }
    }

    private void OnHideButtonClick(object sender, RoutedEventArgs e) => HidePanel();

    private void OnScreenshotRegionClick(object sender, RoutedEventArgs e)
        => ActionTriggered?.Invoke(HotKeyAction.ScreenshotRegion);

    private void OnScreenshotFullscreenClick(object sender, RoutedEventArgs e)
        => ActionTriggered?.Invoke(HotKeyAction.ScreenshotFullscreen);

    private void OnScreenshotWindowClick(object sender, RoutedEventArgs e)
        => WindowScreenshotRequested?.Invoke();

    private void OnRecordFullscreenClick(object sender, RoutedEventArgs e)
        => ActionTriggered?.Invoke(HotKeyAction.ToggleRecordFullscreen);

    private void OnRecordRegionClick(object sender, RoutedEventArgs e)
        => ActionTriggered?.Invoke(HotKeyAction.ToggleRecordRegion);

    private void OnOcrRegionClick(object sender, RoutedEventArgs e)
        => ActionTriggered?.Invoke(HotKeyAction.OcrRegion);

    private void OnEmergencyResetClick(object sender, RoutedEventArgs e)
        => ActionTriggered?.Invoke(HotKeyAction.EmergencyReset);

    private void OnOpenBatchOrganizerClick(object sender, RoutedEventArgs e)
    {
        if (!_isPinned)
        {
            HidePanel();
        }
        BatchOrganizerRequested?.Invoke();
    }

    private void OnOpenRegionLanguageSettingsClick(object sender, RoutedEventArgs e)
    {
        try
        {
            Process.Start(new ProcessStartInfo("ms-settings:regionlanguage")
            {
                UseShellExecute = true
            });
            _store.SetStatus("已打开 Windows 语言与区域设置，请添加「中文（简体）」语言功能包中的 OCR 组件");
        }
        catch (Exception ex)
        {
            _store.SetStatus($"无法打开系统语言设置：{ex.Message}");
            _feedbackHud.ShowMessage("跳转系统设置失败", ex.Message, isError: true);
        }
    }

    private void OnClearHistoryClick(object sender, RoutedEventArgs e)
    {
        bool ok = _store.ClearHistory();
        _feedbackHud.ShowMessage(ok ? "已清空最近记录" : "清空失败", _store.StatusMessage, !ok);
    }

    private void OnCopyHistoryItemClick(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: string path })
        {
            return;
        }

        bool ok = _store.CopyHistoryImageToClipboard(path);
        _feedbackHud.ShowMessage(ok ? "已复制到剪贴板" : "复制失败", _store.StatusMessage, !ok);
    }

    private void OnReanalyzeHistoryItemClick(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: CaptureRecord record })
        {
            return;
        }

        _store.SetStatus($"正在后台重新识别：{record.FileName}");
        ReanalyzeRecordRequested?.Invoke(record);
    }

    private void OnToggleHistoryBasketClick(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: CaptureRecord record })
        {
            return;
        }

        bool added = _store.ToggleBasketItem(record);
        _feedbackHud.ShowMessage(
            added ? "已加入 AI Agent 素材篮" : "已从素材篮移出",
            _store.StatusMessage,
            isError: !added && _store.StatusMessage.Contains("不存在", StringComparison.Ordinal));
    }

    private void OnOpenHistoryItemInExplorerClick(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: string path })
        {
            return;
        }

        bool ok = _store.OpenInExplorer(path);
        if (!ok)
        {
            _feedbackHud.ShowMessage("定位文件失败", _store.StatusMessage, isError: true);
        }
    }

    private void OnClearBasketClick(object sender, RoutedEventArgs e)
    {
        _store.ClearBasket();
        _feedbackHud.ShowMessage("已清空素材篮", "可随时从上方记录重新收集素材");
    }

    private void OnExportVideoBasketClick(object sender, RoutedEventArgs e)
    {
        (bool ok, string msg, ExportedAIBundle? bundle) = _store.ExportVideoBasket(openFolder: true);
        _feedbackHud.ShowMessage(
            ok ? $"已导出 {bundle?.ItemCount ?? 0} 项素材并复制指令" : "导出素材包失败",
            msg,
            isError: !ok,
            durationMs: ok ? 3800 : 2800);
    }

    private void OnMoveBasketItemUpClick(object sender, RoutedEventArgs e)
    {
        if (sender is Button { Tag: string id })
        {
            _store.MoveBasketItem(id, -1);
        }
    }

    private void OnMoveBasketItemDownClick(object sender, RoutedEventArgs e)
    {
        if (sender is Button { Tag: string id })
        {
            _store.MoveBasketItem(id, 1);
        }
    }

    private void OnRemoveBasketItemClick(object sender, RoutedEventArgs e)
    {
        if (sender is Button { Tag: string id })
        {
            _store.RemoveBasketItem(id);
        }
    }

    private void OnSaveDirectoriesClick(object sender, RoutedEventArgs e)
    {
        string shotDir = ScreenshotDirBox.Text.Trim();
        string recDir = RecordingDirBox.Text.Trim();
        if (string.IsNullOrWhiteSpace(shotDir) || string.IsNullOrWhiteSpace(recDir))
        {
            _feedbackHud.ShowMessage("目录不能为空", "请填写有效的截屏与录屏保存目录", isError: true);
            return;
        }

        bool ok = _store.UpdateConfig(new AppConfigPatch
        {
            ScreenshotDir = shotDir,
            RecordingDir = recDir
        }, "保存目录已更新");

        _feedbackHud.ShowMessage(ok ? "目录设置已保存" : "保存失败", _store.StatusMessage, !ok);
    }

    private void OnConfigCheckClick(object sender, RoutedEventArgs e)
    {
        if (_isSyncingConfigUi)
        {
            return;
        }

        _ = _store.UpdateConfig(new AppConfigPatch
        {
            AutoCopyScreenshot = AutoCopyCheck.IsChecked == true,
            RecordMicrophone = RecordMicCheck.IsChecked == true,
            RecordSystemAudio = RecordSysAudioCheck.IsChecked == true,
            ShowClicksInRecording = ShowClicksCheck.IsChecked == true,
            AutoAnalyzeCapture = AutoAnalyzeCheck.IsChecked == true,
            RenameAnalyzedFiles = RenameFilesCheck.IsChecked == true
        });
    }

    private void OnNamingStyleClick(object sender, RoutedEventArgs e)
    {
        if (_isSyncingConfigUi)
        {
            return;
        }

        string style = StyleKindFirstRadio.IsChecked == true
            ? "kind_first"
            : StyleContentDateFirstRadio.IsChecked == true
                ? "content_date_first"
                : "date_first";

        _ = _store.UpdateConfig(new AppConfigPatch { NamingStyle = style }, $"命名风格已切换为 {style}");
    }

    private void OnRebindHotKeyButtonClick(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: HotKeyAction action })
        {
            return;
        }

        _capturingAction = action;
        _hotKeyService.SuspendAll();
        HotKeyCaptureBannerText.Text =
            $"正在修改「{HotKeyBindings.GetDisplayName(action)}」：请直接按下新组合键（需含 Alt / Ctrl / Win），按 Esc 取消";
        HotKeyCaptureBanner.Visibility = Visibility.Visible;
        Focus();
    }

    private void OnResetHotKeysClick(object sender, RoutedEventArgs e)
    {
        CancelHotKeyCapture();
        bool ok = _hotKeyService.ResetToDefaults(out string msg);
        RefreshHotKeyList();
        _store.SetStatus(msg);
        _feedbackHud.ShowMessage(ok ? "已恢复默认快捷键" : "恢复默认存在占用", msg, !ok);
    }

    private void CancelHotKeyCapture()
    {
        if (_capturingAction is not null)
        {
            _capturingAction = null;
            HotKeyCaptureBanner.Visibility = Visibility.Collapsed;
            _ = _hotKeyService.ResumeAll();
        }
    }

    private void SyncConfigToInputs()
    {
        _isSyncingConfigUi = true;
        try
        {
            AppConfig cfg = _store.Config;
            ScreenshotDirBox.Text = cfg.ScreenshotDir;
            RecordingDirBox.Text = cfg.RecordingDir;
            AutoCopyCheck.IsChecked = cfg.AutoCopyScreenshot;
            RecordMicCheck.IsChecked = cfg.RecordMicrophone;
            RecordSysAudioCheck.IsChecked = cfg.RecordSystemAudio;
            ShowClicksCheck.IsChecked = cfg.ShowClicksInRecording;
            AutoAnalyzeCheck.IsChecked = cfg.AutoAnalyzeCapture;
            RenameFilesCheck.IsChecked = cfg.RenameAnalyzedFiles;

            StyleDateFirstRadio.IsChecked = cfg.NamingStyle == "date_first";
            StyleKindFirstRadio.IsChecked = cfg.NamingStyle == "kind_first";
            StyleContentDateFirstRadio.IsChecked = cfg.NamingStyle == "content_date_first";
            if (StyleDateFirstRadio.IsChecked != true
                && StyleKindFirstRadio.IsChecked != true
                && StyleContentDateFirstRadio.IsChecked != true)
            {
                StyleDateFirstRadio.IsChecked = true;
            }
        }
        finally
        {
            _isSyncingConfigUi = false;
        }
    }

    private void RefreshHotKeyList()
    {
        HotKeysItemsControl.ItemsSource = _hotKeyService.Bindings.OrderedBindings;
    }
}
