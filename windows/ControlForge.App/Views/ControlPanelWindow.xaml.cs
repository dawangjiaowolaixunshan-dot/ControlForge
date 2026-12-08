using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Data;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using ControlForge.App.Bridge;
using ControlForge.App.Services;
using ControlForge.App.State;

namespace ControlForge.App.Views;

/// <summary>正数转可见性转换器，用于控制敏感信息徽标显示。</summary>
public sealed class PositiveCountToVisibilityConverter : IValueConverter
{
    public object Convert(object? value, Type targetType, object? parameter, CultureInfo culture) => value switch
    {
        uint u when u > 0 => Visibility.Visible,
        int i when i > 0 => Visibility.Visible,
        long l when l > 0 => Visibility.Visible,
        _ => Visibility.Collapsed
    };

    public object ConvertBack(object? value, Type targetType, object? parameter, CultureInfo culture)
        => throw new NotSupportedException();
}

/// <summary>右下角毛玻璃主控台与设置窗口：5000 条记忆库分类检索、财务报销汇总、素材篮 Bug 单与 MCP 配置桥。</summary>
public partial class ControlPanelWindow : Window
{
    private readonly ControlCenterStore _store;
    private readonly HotKeyService _hotKeyService;
    private readonly FeedbackHudWindow _feedbackHud;
    private bool _isPinned, _showingSettings, _isSyncingConfigUi;
    private HotKeyAction? _capturingAction;
    private Point? _dragStartPoint;

    public ControlPanelWindow(ControlCenterStore store, HotKeyService hotKeyService, FeedbackHudWindow feedbackHud)
    {
        _store = store; _hotKeyService = hotKeyService; _feedbackHud = feedbackHud;
        InitializeComponent();
        DataContext = _store;
        SyncConfigToInputs();
        RefreshHotKeyList();
        McpConfigPreviewBox.Text = ControlCenterStore.BuildMcpConfigSnippet();
    }

    public event Action<HotKeyAction>? ActionTriggered;
    public event Action? WindowScreenshotRequested;
    public event Action? BatchOrganizerRequested;
    public event Action<CaptureRecord>? ReanalyzeRecordRequested;
    public event Action<CaptureRecord>? AnnotateRecordRequested;
    public event Action<CaptureRecord>? PinRecordRequested;
    public event Action<CaptureRecord>? RedactRecordRequested;

    public void ShowAtBottomRight()
    {
        _store.RefreshLight();
        if (_store.SelectedCategoryFilter != "全部" || !string.IsNullOrWhiteSpace(_store.HistoryFilter))
            _ = _store.QueryMemoryBankAsync();
        SyncConfigToInputs();
        RefreshHotKeyList();
        Rect work = SystemParameters.WorkArea;
        MaxHeight = Math.Max(360, work.Height - 24);
        double budget = Math.Max(240, work.Height - 130);
        MainViewScroll.MaxHeight = budget;
        SettingsViewScroll.MaxHeight = budget;
        if (!IsVisible) Show();
        UpdateLayout();
        PositionAtBottomRight();
        Activate();
    }

    public void ToggleVisibility() { if (IsVisible) HidePanel(); else ShowAtBottomRight(); }
    public void HidePanel() { CancelHotKeyCapture(); if (IsVisible) Hide(); }

    private void PositionAtBottomRight()
    {
        Rect work = SystemParameters.WorkArea;
        Left = work.Right - (ActualWidth > 0 ? ActualWidth : Width) - 12;
        Top = work.Bottom - (ActualHeight > 0 ? ActualHeight : 460) - 12;
    }

    private void OnWindowSourceInitialized(object? sender, EventArgs e)
    {
        bool glass = Win32Interop.TryApplyGlassBackdrop(new WindowInteropHelper(this).Handle);
        RootCard.Background = new SolidColorBrush(glass ? Color.FromArgb(0xBA, 0x16, 0x1B, 0x26) : Color.FromArgb(0xEC, 0x18, 0x1E, 0x29));
    }

    private void OnWindowDeactivated(object? sender, EventArgs e) { if (!_isPinned && _capturingAction is null && IsVisible) HidePanel(); }
    private void OnWindowSizeChanged(object sender, SizeChangedEventArgs e) { if (IsVisible) PositionAtBottomRight(); }

    private void OnWindowPreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (_capturingAction is HotKeyAction target)
        {
            e.Handled = true;
            if (e.Key == Key.Escape) { CancelHotKeyCapture(); _store.SetStatus("已取消快捷键修改"); return; }
            if (!HotKeyBindings.TryConvertWpfKeyEvent(e.Key, e.SystemKey, Keyboard.Modifiers, out uint mods, out uint vk)) return;
            bool ok = _hotKeyService.TryRebind(target, mods, vk, out string msg);
            _capturingAction = null; HotKeyCaptureBanner.Visibility = Visibility.Collapsed;
            _ = _hotKeyService.ResumeAll(); RefreshHotKeyList();
            _store.SetStatus(msg); _feedbackHud.ShowMessage(ok ? "快捷键已更新" : "快捷键设置失败", msg, !ok);
            return;
        }
        if (e.Key == Key.Escape && !_isPinned) { e.Handled = true; HidePanel(); }
    }

    private void OnPinButtonClick(object sender, RoutedEventArgs e)
    {
        _isPinned = !_isPinned;
        PinButton.Content = _isPinned ? "已固定" : "固定";
        PinButton.Background = new SolidColorBrush(_isPinned ? Color.FromArgb(0x55, 0x38, 0xBD, 0xF8) : Color.FromArgb(0x1E, 0xFF, 0xFF, 0xFF));
        _store.SetStatus(_isPinned ? "已固定在右下角（失焦不自动隐藏）" : "已取消固定（失焦自动隐藏）");
    }

    private void OnSettingsToggleClick(object sender, RoutedEventArgs e)
    {
        _showingSettings = !_showingSettings;
        if (_showingSettings)
        {
            SyncConfigToInputs();
            RefreshHotKeyList();
            McpConfigPreviewBox.Text = ControlCenterStore.BuildMcpConfigSnippet();
        }
        else
        {
            CancelHotKeyCapture();
        }
        MainViewScroll.Visibility = _showingSettings ? Visibility.Collapsed : Visibility.Visible;
        SettingsViewScroll.Visibility = _showingSettings ? Visibility.Visible : Visibility.Collapsed;
        SettingsToggleButton.Content = _showingSettings ? "返回" : "设置";
    }

    private void OnHideButtonClick(object sender, RoutedEventArgs e) => HidePanel();
    private void OnScreenshotRegionClick(object sender, RoutedEventArgs e) => ActionTriggered?.Invoke(HotKeyAction.ScreenshotRegion);
    private void OnScreenshotFullscreenClick(object sender, RoutedEventArgs e) => ActionTriggered?.Invoke(HotKeyAction.ScreenshotFullscreen);
    private void OnScreenshotWindowClick(object sender, RoutedEventArgs e) => WindowScreenshotRequested?.Invoke();
    private void OnRecordFullscreenClick(object sender, RoutedEventArgs e) => ActionTriggered?.Invoke(HotKeyAction.ToggleRecordFullscreen);
    private void OnRecordRegionClick(object sender, RoutedEventArgs e) => ActionTriggered?.Invoke(HotKeyAction.ToggleRecordRegion);
    private void OnOcrRegionClick(object sender, RoutedEventArgs e) => ActionTriggered?.Invoke(HotKeyAction.OcrRegion);
    private void OnAnnotateRegionClick(object sender, RoutedEventArgs e) => ActionTriggered?.Invoke(HotKeyAction.VoiceAnnotateRegion);
    private void OnEmergencyResetClick(object sender, RoutedEventArgs e) => ActionTriggered?.Invoke(HotKeyAction.EmergencyReset);
    private void OnOpenBatchOrganizerClick(object sender, RoutedEventArgs e) { if (!_isPinned) HidePanel(); BatchOrganizerRequested?.Invoke(); }

    private void OnCategoryChipClick(object sender, RoutedEventArgs e)
    {
        if (sender is RadioButton { Tag: string cat })
            _store.SelectedCategoryFilter = cat;
    }

    private void OnExportReimbursementClick(object sender, RoutedEventArgs e)
    {
        ReimbursementExportResponse resp = _store.ExportReimbursementForCurrent(openFolder: true);
        _feedbackHud.ShowMessage(
            resp.Ok ? $"已导出报销包（{resp.InvoiceCount} 笔）" : "导出报销包失败",
            resp.Ok ? $"去重合计 ¥{resp.TotalAmountCents / 100.0:F2}" : (resp.Message ?? "无有效报销凭证"),
            isError: !resp.Ok,
            durationMs: resp.Ok ? 3600 : 2800);
    }

    private void OnOpenRegionLanguageSettingsClick(object sender, RoutedEventArgs e)
    {
        try
        {
            Process.Start(new ProcessStartInfo("ms-settings:regionlanguage") { UseShellExecute = true });
            _store.SetStatus("已打开 Windows 语言与区域设置，请添加「中文（简体）」语言功能包中的 OCR 组件");
        }
        catch (Exception ex) { _store.SetStatus($"无法打开系统语言设置：{ex.Message}"); _feedbackHud.ShowMessage("跳转系统设置失败", ex.Message, isError: true); }
    }

    private void OnHistoryRowMouseDown(object sender, MouseButtonEventArgs e) => _dragStartPoint = e.GetPosition(this);

    private void OnHistoryRowMouseMove(object sender, MouseEventArgs e)
    {
        if (e.LeftButton != MouseButtonState.Pressed || _dragStartPoint is null || sender is not FrameworkElement { DataContext: CaptureRecord rec }) return;
        Point cur = e.GetPosition(this);
        if (Math.Abs(cur.X - _dragStartPoint.Value.X) < SystemParameters.MinimumHorizontalDragDistance && Math.Abs(cur.Y - _dragStartPoint.Value.Y) < SystemParameters.MinimumVerticalDragDistance) return;
        _dragStartPoint = null;
        if (!string.IsNullOrWhiteSpace(rec.Path) && File.Exists(rec.Path))
            DragDrop.DoDragDrop((DependencyObject)sender, new DataObject(DataFormats.FileDrop, new[] { rec.Path }), DragDropEffects.Copy);
    }

    private void OnClearHistoryClick(object sender, RoutedEventArgs e) { bool ok = _store.ClearHistory(); _feedbackHud.ShowMessage(ok ? "已清空最近记录" : "清空失败", _store.StatusMessage, !ok); }
    private void OnAnnotateHistoryItemClick(object sender, RoutedEventArgs e) { if (sender is Button { Tag: CaptureRecord r }) { if (!_isPinned) HidePanel(); AnnotateRecordRequested?.Invoke(r); } }
    private void OnPinHistoryItemClick(object sender, RoutedEventArgs e) { if (sender is Button { Tag: CaptureRecord r }) PinRecordRequested?.Invoke(r); }
    private void OnRedactHistoryItemClick(object sender, RoutedEventArgs e) { if (sender is Button { Tag: CaptureRecord r }) RedactRecordRequested?.Invoke(r); }
    private void OnCopyHistoryItemClick(object sender, RoutedEventArgs e) { if (sender is Button { Tag: string p }) { bool ok = _store.CopyHistoryImageToClipboard(p); _feedbackHud.ShowMessage(ok ? "已复制到剪贴板" : "复制失败", _store.StatusMessage, !ok); } }
    private void OnReanalyzeHistoryItemClick(object sender, RoutedEventArgs e) { if (sender is Button { Tag: CaptureRecord r }) { _store.SetStatus($"正在后台重新识别：{r.FileName}"); ReanalyzeRecordRequested?.Invoke(r); } }
    private void OnToggleHistoryBasketClick(object sender, RoutedEventArgs e) { if (sender is Button { Tag: CaptureRecord r }) { bool added = _store.ToggleBasketItem(r); _feedbackHud.ShowMessage(added ? "已加入 AI Agent 素材篮" : "已从素材篮移出", _store.StatusMessage, isError: !added && _store.StatusMessage.Contains("不存在", StringComparison.Ordinal)); } }
    private void OnOpenHistoryItemInExplorerClick(object sender, RoutedEventArgs e) { if (sender is Button { Tag: string p } && !_store.OpenInExplorer(p)) _feedbackHud.ShowMessage("定位文件失败", _store.StatusMessage, isError: true); }
    private void OnClearBasketClick(object sender, RoutedEventArgs e) { _store.ClearBasket(); _feedbackHud.ShowMessage("已清空素材篮", "可随时从上方记录重新收集素材"); }

    private void OnExportBugReportClick(object sender, RoutedEventArgs e)
    {
        BugReportExportResponse resp = _store.ExportBugReportFromBasket(openFolder: true);
        _feedbackHud.ShowMessage(
            resp.Ok ? $"已生成 Bug 复现单（{resp.ItemCount} 项）" : "生成 Bug 单失败",
            resp.Ok ? "已复制 Markdown 到剪贴板并打开输出目录" : (resp.Message ?? "请先收集报错素材"),
            isError: !resp.Ok,
            durationMs: resp.Ok ? 3600 : 2800);
    }

    private void OnExportVideoBasketClick(object sender, RoutedEventArgs e)
    {
        (bool ok, string msg, ExportedAIBundle? bundle) = _store.ExportVideoBasket(openFolder: true);
        _feedbackHud.ShowMessage(ok ? $"已导出 {bundle?.ItemCount ?? 0} 项素材并复制指令" : "导出素材包失败", msg, isError: !ok, durationMs: ok ? 3800 : 2800);
    }

    private void OnMoveBasketItemUpClick(object sender, RoutedEventArgs e) { if (sender is Button { Tag: string id }) _store.MoveBasketItem(id, -1); }
    private void OnMoveBasketItemDownClick(object sender, RoutedEventArgs e) { if (sender is Button { Tag: string id }) _store.MoveBasketItem(id, 1); }
    private void OnRemoveBasketItemClick(object sender, RoutedEventArgs e) { if (sender is Button { Tag: string id }) _store.RemoveBasketItem(id); }
    private void OnBasketNoteLostFocus(object sender, RoutedEventArgs e) => _ = _store.SavePersistedBasket();

    private void OnSaveDirectoriesClick(object sender, RoutedEventArgs e)
    {
        string shotDir = ScreenshotDirBox.Text.Trim(), recDir = RecordingDirBox.Text.Trim();
        if (string.IsNullOrWhiteSpace(shotDir) || string.IsNullOrWhiteSpace(recDir)) { _feedbackHud.ShowMessage("目录不能为空", "请填写有效的截屏与录屏保存目录", isError: true); return; }
        bool ok = _store.UpdateConfig(new AppConfigPatch { ScreenshotDir = shotDir, RecordingDir = recDir }, "保存目录已更新");
        _feedbackHud.ShowMessage(ok ? "目录设置已保存" : "保存失败", _store.StatusMessage, !ok);
    }

    private void OnConfigCheckClick(object sender, RoutedEventArgs e)
    {
        if (_isSyncingConfigUi) return;
        _ = _store.UpdateConfig(new AppConfigPatch
        {
            AutoCopyScreenshot = AutoCopyCheck.IsChecked == true, RecordMicrophone = RecordMicCheck.IsChecked == true,
            RecordSystemAudio = RecordSysAudioCheck.IsChecked == true, ShowClicksInRecording = ShowClicksCheck.IsChecked == true,
            AutoAnalyzeCapture = AutoAnalyzeCheck.IsChecked == true, RenameAnalyzedFiles = RenameFilesCheck.IsChecked == true
        });
    }

    private void OnRecordingPresetClick(object sender, RoutedEventArgs e)
    {
        if (_isSyncingConfigUi) return;
        if (sender is RadioButton { Tag: string preset })
        {
            bool ok = _store.UpdateRecordingPreset(preset);
            _feedbackHud.ShowMessage(ok ? "录屏预设已更新" : "更新预设失败", _store.StatusMessage, !ok);
        }
    }

    private void OnNamingStyleClick(object sender, RoutedEventArgs e)
    {
        if (_isSyncingConfigUi) return;
        string style = StyleKindFirstRadio.IsChecked == true ? "kind_first" : StyleContentDateFirstRadio.IsChecked == true ? "content_date_first" : "date_first";
        _ = _store.UpdateConfig(new AppConfigPatch { NamingStyle = style }, $"命名风格已切换为 {style}");
    }

    private void OnCopyMcpConfigClick(object sender, RoutedEventArgs e)
    {
        (bool ok, string snippet) = _store.CopyMcpConfigSnippet();
        McpConfigPreviewBox.Text = snippet;
        _feedbackHud.ShowMessage(ok ? "已复制 MCP 配置 JSON" : "复制失败", _store.StatusMessage, !ok, durationMs: 3200);
    }

    private void OnRebindHotKeyButtonClick(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: HotKeyAction action }) return;
        _capturingAction = action;
        _hotKeyService.SuspendAll();
        HotKeyCaptureBannerText.Text = $"正在修改「{HotKeyBindings.GetDisplayName(action)}」：请直接按下新组合键（需含 Alt / Ctrl / Win），按 Esc 取消";
        HotKeyCaptureBanner.Visibility = Visibility.Visible;
        Focus();
    }

    private void OnResetHotKeysClick(object sender, RoutedEventArgs e)
    {
        CancelHotKeyCapture();
        bool ok = _hotKeyService.ResetToDefaults(out string msg);
        RefreshHotKeyList(); _store.SetStatus(msg);
        _feedbackHud.ShowMessage(ok ? "已恢复默认快捷键" : "恢复默认存在占用", msg, !ok);
    }

    private void CancelHotKeyCapture()
    {
        if (_capturingAction is null) return;
        _capturingAction = null; HotKeyCaptureBanner.Visibility = Visibility.Collapsed;
        _ = _hotKeyService.ResumeAll();
    }

    private void SyncConfigToInputs()
    {
        _isSyncingConfigUi = true;
        try
        {
            AppConfig c = _store.Config;
            ScreenshotDirBox.Text = c.ScreenshotDir; RecordingDirBox.Text = c.RecordingDir;
            AutoCopyCheck.IsChecked = c.AutoCopyScreenshot; RecordMicCheck.IsChecked = c.RecordMicrophone;
            RecordSysAudioCheck.IsChecked = c.RecordSystemAudio; ShowClicksCheck.IsChecked = c.ShowClicksInRecording;
            AutoAnalyzeCheck.IsChecked = c.AutoAnalyzeCapture; RenameFilesCheck.IsChecked = c.RenameAnalyzedFiles;

            PresetHighRadio.IsChecked = c.RecordingPreset == "high";
            PresetBalancedRadio.IsChecked = c.RecordingPreset == "balanced";
            PresetCompactRadio.IsChecked = c.RecordingPreset == "compact";
            if (PresetHighRadio.IsChecked != true && PresetBalancedRadio.IsChecked != true && PresetCompactRadio.IsChecked != true)
                PresetBalancedRadio.IsChecked = true;

            StyleDateFirstRadio.IsChecked = c.NamingStyle == "date_first";
            StyleKindFirstRadio.IsChecked = c.NamingStyle == "kind_first";
            StyleContentDateFirstRadio.IsChecked = c.NamingStyle == "content_date_first";
            if (StyleDateFirstRadio.IsChecked != true && StyleKindFirstRadio.IsChecked != true && StyleContentDateFirstRadio.IsChecked != true) StyleDateFirstRadio.IsChecked = true;
        }
        finally { _isSyncingConfigUi = false; }
    }

    private void RefreshHotKeyList() => HotKeysItemsControl.ItemsSource = _hotKeyService.Bindings.OrderedBindings;
}
