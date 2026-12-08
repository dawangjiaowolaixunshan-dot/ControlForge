using System.Collections.ObjectModel;
using System.ComponentModel;
using System.IO;
using System.Windows;
using System.Windows.Controls;
using ControlForge.App.Bridge;
using ControlForge.App.Services;
using ControlForge.App.State;
using Microsoft.Win32;

namespace ControlForge.App.Views;

/// <summary>旧文件离线分析与批量整理预览窗口：原生选目录、流式进度、命名风格实时重算、防重名改名与一键逆序撤销。</summary>
public partial class BatchOrganizerWindow : Window
{
    private readonly ControlCenterStore _store;
    private readonly BatchOrganizerService _service;
    private readonly ObservableCollection<BatchOrganizerItem> _items = [];
    private CancellationTokenSource? _scanCts;
    private string _currentFolderPath = string.Empty, _currentNamingStyle = "date_first";
    private bool _isScanning, _suppressStyleEvent;
    private List<BatchRenamePair> _lastRenamePairs = [];
    private Dictionary<string, CaptureAnalysisResponse> _lastMetadataMap = new(StringComparer.OrdinalIgnoreCase);

    public BatchOrganizerWindow(ControlCenterStore store, OcrAnalysisService ocrService)
    {
        _store = store ?? throw new ArgumentNullException(nameof(store));
        _service = new BatchOrganizerService(store, ocrService);
        InitializeComponent();
        PreviewListBox.ItemsSource = _items;
        InitializeInitialState();
    }

    private void InitializeInitialState()
    {
        _currentNamingStyle = string.IsNullOrWhiteSpace(_store.Config.NamingStyle) ? "date_first" : _store.Config.NamingStyle;
        _suppressStyleEvent = true;
        try
        {
            for (int i = 0; i < NamingStyleCombo.Items.Count; i++)
                if (NamingStyleCombo.Items[i] is ComboBoxItem cbi && string.Equals(cbi.Tag as string, _currentNamingStyle, StringComparison.Ordinal)) { NamingStyleCombo.SelectedIndex = i; break; }
            if (NamingStyleCombo.SelectedIndex < 0) NamingStyleCombo.SelectedIndex = 0;
        }
        finally { _suppressStyleEvent = false; }

        string? initDir = !string.IsNullOrWhiteSpace(_store.Config.ScreenshotDir) ? _store.Config.ScreenshotDir : Environment.GetFolderPath(Environment.SpecialFolder.MyPictures);
        if (!string.IsNullOrWhiteSpace(initDir))
        {
            string expanded = Environment.ExpandEnvironmentVariables(initDir.Trim());
            if (Directory.Exists(expanded)) { _currentFolderPath = expanded; FolderPathText.Text = expanded; RescanButton.Visibility = Visibility.Visible; }
        }
    }

    private void OnChooseFolderClick(object sender, RoutedEventArgs e)
    {
        var dialog = new OpenFolderDialog { Title = "选择需要离线分析并批量整理的文件夹（仅扫描当前层）", Multiselect = false };
        if (!string.IsNullOrWhiteSpace(_currentFolderPath) && Directory.Exists(_currentFolderPath)) dialog.InitialDirectory = _currentFolderPath;
        if (dialog.ShowDialog(this) == true && !string.IsNullOrWhiteSpace(dialog.FolderName)) _ = StartScanAsync(dialog.FolderName);
    }

    private void OnRescanClick(object sender, RoutedEventArgs e) { if (!string.IsNullOrWhiteSpace(_currentFolderPath) && Directory.Exists(_currentFolderPath)) _ = StartScanAsync(_currentFolderPath); }

    private async Task StartScanAsync(string folderPath)
    {
        _scanCts?.Cancel(); _scanCts?.Dispose();
        var cts = new CancellationTokenSource(); _scanCts = cts;
        CancellationToken token = cts.Token;

        _currentFolderPath = folderPath; FolderPathText.Text = folderPath; RescanButton.Visibility = Visibility.Visible;
        ClearItems(); _lastRenamePairs = []; _lastMetadataMap.Clear();
        _isScanning = true; UpdateUiForScanState(0, 0);
        StatusText.Text = "正在单层扫描文件夹…"; EmptyTitleText.Text = "正在离线分析图片与视频内容…";

        try
        {
            await _service.ScanAndAnalyzeStreamAsync(folderPath, _currentNamingStyle,
                total => Dispatcher.BeginInvoke(() =>
                {
                    if (token.IsCancellationRequested) return;
                    if (total == 0)
                    {
                        StatusText.Text = "当前文件夹内没有可处理的非空图片或视频文件";
                        EmptyTitleText.Text = "未发现支持的媒体文件（png/jpg/webp/bmp/tiff/gif/mp4/mov/m4v）";
                        ScanProgressBar.Visibility = Visibility.Collapsed;
                    }
                    else { ScanProgressBar.Maximum = total; ScanProgressBar.Value = 0; ScanProgressBar.Visibility = Visibility.Visible; StatusText.Text = $"正在离线分析 0 / {total}…"; }
                }),
                (item, processed, total) => Dispatcher.BeginInvoke(() =>
                {
                    if (token.IsCancellationRequested) return;
                    item.PropertyChanged += OnItemPropertyChanged;
                    _items.Add(item);
                    EmptyStatePanel.Visibility = Visibility.Collapsed; PreviewListBox.Visibility = Visibility.Visible;
                    ScanProgressBar.Value = processed;
                    StatusText.Text = processed < total ? $"正在离线分析 {processed} / {total}…" : $"分析完成：共 {total} 个文件，{_items.Count(x => x.CanSelect)} 项可智能重命名";
                    UpdateActionButtons();
                }), token);

            if (!token.IsCancellationRequested)
            {
                _isScanning = false; UpdateUiForScanState(_items.Count, _items.Count);
                if (_items.Count > 0) StatusText.Text = $"分析完成：共 {_items.Count} 个文件，{_items.Count(x => x.CanSelect)} 项可智能重命名";
            }
        }
        catch (OperationCanceledException) { }
        catch (Exception ex) { if (!token.IsCancellationRequested) { _isScanning = false; UpdateUiForScanState(0, 0); StatusText.Text = $"扫描分析异常：{ex.Message}"; } }
    }

    private void OnNamingStyleSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_suppressStyleEvent || NamingStyleCombo.SelectedItem is not ComboBoxItem sel) return;
        _currentNamingStyle = sel.Tag as string ?? "date_first";
        if (_isScanning || _items.Count == 0) return;
        _service.RecomputeSuggestions(_items, _currentNamingStyle);
        UpdateActionButtons();
        StatusText.Text = $"已切换命名风格并重算建议名，当前 {_items.Count(x => x.CanSelect)} 项可重命名";
    }

    private void OnSelectAllValidClick(object sender, RoutedEventArgs e) { foreach (var i in _items) if (i.CanSelect) i.IsSelected = true; UpdateActionButtons(); }
    private void OnDeselectAllClick(object sender, RoutedEventArgs e) { foreach (var i in _items) i.IsSelected = false; UpdateActionButtons(); }
    private void OnItemCheckClick(object sender, RoutedEventArgs e) => UpdateActionButtons();

    private void OnExecuteRenameClick(object sender, RoutedEventArgs e)
    {
        if (_isScanning) return;
        var metaMap = _items.Where(i => i.IsSelected && i.HasNameChange).ToDictionary(i => i.OriginalPath, i => i.Analysis, StringComparer.OrdinalIgnoreCase);
        if (metaMap.Count == 0) { StatusText.Text = "当前没有勾选任何需要改名的文件"; return; }
        List<BatchRenamePair> pairs = BatchOrganizerService.ExecuteBatchRename(_items);
        if (pairs.Count == 0) { StatusText.Text = "未能完成改名，请检查文件权限或文件是否被其他程序占用"; return; }

        _lastRenamePairs = pairs; _lastMetadataMap = metaMap;
        _store.SyncBatchRenameResults(pairs, metaMap, isUndo: false);
        var map = pairs.ToDictionary(p => p.OldPath, p => p.NewPath, StringComparer.OrdinalIgnoreCase);
        foreach (var item in _items)
            if (map.TryGetValue(item.OriginalPath, out string? np)) { item.OriginalPath = np; item.SuggestedFileName = Path.GetFileName(np); item.IsSelected = false; item.SkipReason = "已改名 ✓"; }
        StatusText.Text = $"已完成批量改名 {pairs.Count} 项，支持点击左下角一键逆序撤销";
        UpdateActionButtons();
    }

    private void OnUndoRenameClick(object sender, RoutedEventArgs e)
    {
        if (_isScanning || _lastRenamePairs.Count == 0) return;
        BatchUndoOutcome outcome = BatchOrganizerService.UndoBatchRename(_lastRenamePairs);
        _lastRenamePairs = [];
        if (outcome.RestoredPairs.Count > 0)
        {
            _store.SyncBatchRenameResults(outcome.RestoredPairs, _lastMetadataMap, isUndo: true);
            var lookup = outcome.RestoredPairs.ToDictionary(p => p.NewPath, p => p.OldPath, StringComparer.OrdinalIgnoreCase);
            var restored = new List<BatchOrganizerItem>();
            foreach (var item in _items) if (lookup.TryGetValue(item.OriginalPath, out string? oldP)) { item.OriginalPath = oldP; restored.Add(item); }
            if (restored.Count > 0) _service.RecomputeSuggestions(restored, _currentNamingStyle);
        }
        StatusText.Text = outcome.SkippedCount > 0
            ? $"已撤销恢复 {outcome.RestoredCount} 项，另有 {outcome.SkippedCount} 项因原路径被占用已安全跳过"
            : $"已逆序撤销并恢复全部 {outcome.RestoredCount} 个原文件名";
        UpdateActionButtons();
    }

    private void OnCloseClick(object sender, RoutedEventArgs e) => Close();
    private void OnWindowClosing(object? sender, CancelEventArgs e) { _scanCts?.Cancel(); _scanCts?.Dispose(); _scanCts = null; ClearItems(); }

    private void ClearItems()
    {
        foreach (var i in _items) i.PropertyChanged -= OnItemPropertyChanged;
        _items.Clear();
        PreviewListBox.Visibility = Visibility.Collapsed; EmptyStatePanel.Visibility = Visibility.Visible;
    }

    private void OnItemPropertyChanged(object? sender, PropertyChangedEventArgs e) { if (e.PropertyName == nameof(BatchOrganizerItem.IsSelected)) UpdateActionButtons(); }

    private void UpdateUiForScanState(int total, int processed)
    {
        ChooseFolderButton.IsEnabled = !_isScanning; RescanButton.IsEnabled = !_isScanning; NamingStyleCombo.IsEnabled = !_isScanning;
        if (!_isScanning) { ScanProgressBar.Visibility = Visibility.Collapsed; SelectionToolbar.Visibility = _items.Count > 0 ? Visibility.Visible : Visibility.Collapsed; }
        else { SelectionToolbar.Visibility = Visibility.Collapsed; if (total > 0) { ScanProgressBar.Maximum = total; ScanProgressBar.Value = processed; ScanProgressBar.Visibility = Visibility.Visible; } }
        UpdateActionButtons();
    }

    private void UpdateActionButtons()
    {
        int selected = _items.Count(i => i.IsSelected && i.HasNameChange);
        ExecuteRenameButton.Content = $"执行批量改名（{selected}）";
        ExecuteRenameButton.IsEnabled = !_isScanning && selected > 0;
        int undoCount = _lastRenamePairs.Count;
        UndoRenameButton.Content = $"撤销本次批量改名（{undoCount}）";
        UndoRenameButton.Visibility = !_isScanning && undoCount > 0 ? Visibility.Visible : Visibility.Collapsed;
    }
}
