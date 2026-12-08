using System.IO;
using System.Windows;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using ControlForge.App.Bridge;
using ControlForge.App.Services;
using ControlForge.App.State;

namespace ControlForge.App.Views;

/// <summary>3 秒快捷轻浮条：支持左图直接拖出文件、一键脱敏高亮、涂鸦批注、钉屏、离线识字、入素材篮、定位与删除。</summary>
public partial class QuickCaptureBarWindow : Window
{
    private readonly ControlCenterStore _store;
    private readonly OcrAnalysisService? _ocrService;
    private readonly FeedbackHudWindow? _feedbackHud;
    private readonly DispatcherTimer _dismissTimer = new();
    private string _originalPath = string.Empty;
    private string _currentPath = string.Empty;
    private List<SensitiveBox> _sensitiveBoxes = [];
    private Point? _dragStartPoint;
    private bool _isDragging;

    public QuickCaptureBarWindow(ControlCenterStore store, OcrAnalysisService? ocrService, FeedbackHudWindow? feedbackHud)
    {
        _store = store ?? throw new ArgumentNullException(nameof(store));
        _ocrService = ocrService;
        _feedbackHud = feedbackHud;
        InitializeComponent();

        _dismissTimer.Interval = TimeSpan.FromMilliseconds(3000);
        _dismissTimer.Tick += (_, _) =>
        {
            _dismissTimer.Stop();
            if (!_isDragging && !IsMouseOver) HideBar();
        };
    }

    public event Action<string, IReadOnlyList<SensitiveBox>>? AnnotateRequested;
    public event Action<string>? PinRequested;

    public void ShowForCapture(string imagePath, int width, int height, bool copiedToClipboard)
    {
        if (string.IsNullOrWhiteSpace(imagePath) || !File.Exists(imagePath)) return;

        _dismissTimer.Stop();
        _originalPath = imagePath;
        _currentPath = imagePath;
        _sensitiveBoxes = _store.GetCachedSensitiveBoxes(imagePath).ToList();

        ThumbImage.Source = ImageRedactionService.LoadBitmapFromFile(imagePath);
        string clipHint = copiedToClipboard ? " · 已复制剪贴板" : string.Empty;
        SummaryText.Text = $"{Path.GetFileName(imagePath)}{clipHint}";
        SizeHintText.Text = width > 0 && height > 0 ? $"{width}×{height}" : string.Empty;

        RefreshSensitiveButton();
        RefreshBasketButton();

        if (!IsVisible) Show();
        UpdateLayout();
        PositionAtBottomRight();

        _dismissTimer.Interval = TimeSpan.FromMilliseconds(3000);
        if (!IsMouseOver) _dismissTimer.Start();
    }

    public void HandleRenamedPath(string originalPath, string finalPath)
    {
        if (string.IsNullOrWhiteSpace(finalPath)) return;
        if (string.Equals(_originalPath, originalPath, StringComparison.OrdinalIgnoreCase)
            || string.Equals(_currentPath, originalPath, StringComparison.OrdinalIgnoreCase))
        {
            _currentPath = finalPath;
            SummaryText.Text = Path.GetFileName(finalPath);
            RefreshBasketButton();
        }
    }

    public void UpdateSensitiveBoxes(string imagePath, IReadOnlyList<SensitiveBox> boxes)
    {
        if (string.IsNullOrWhiteSpace(imagePath)) return;
        if (!string.Equals(_currentPath, imagePath, StringComparison.OrdinalIgnoreCase)
            && !string.Equals(_originalPath, imagePath, StringComparison.OrdinalIgnoreCase))
            return;

        _sensitiveBoxes = boxes is { Count: > 0 } ? boxes.ToList() : [];
        RefreshSensitiveButton();
        if (IsVisible)
        {
            UpdateLayout();
            PositionAtBottomRight();
        }
    }

    public void HideBar()
    {
        _dismissTimer.Stop();
        if (IsVisible) Hide();
    }

    private void RefreshSensitiveButton()
    {
        if (_sensitiveBoxes.Count > 0)
        {
            RedactButton.Content = $"脱敏({_sensitiveBoxes.Count})";
            RedactButton.Visibility = Visibility.Visible;
        }
        else
        {
            RedactButton.Visibility = Visibility.Collapsed;
        }
    }

    private void RefreshBasketButton()
    {
        bool inBasket = _store.IsInBasket(_currentPath);
        BasketButton.Content = inBasket ? "已在篮" : "入素材篮";
    }

    private void PositionAtBottomRight()
    {
        Rect work = SystemParameters.WorkArea;
        double w = ActualWidth > 0 ? ActualWidth : 640;
        double h = ActualHeight > 0 ? ActualHeight : 76;
        Left = Math.Max(work.Left + 8, work.Right - w - 14);
        Top = Math.Max(work.Top + 8, work.Bottom - h - 14);
    }

    private void OnWindowSourceInitialized(object? sender, EventArgs e)
    {
        bool glass = Win32Interop.TryApplyGlassBackdrop(new WindowInteropHelper(this).Handle);
        RootCard.Background = new SolidColorBrush(glass ? Color.FromArgb(0xCC, 0x16, 0x1B, 0x26) : Color.FromArgb(0xF0, 0x16, 0x1B, 0x26));
    }

    private void OnWindowSizeChanged(object sender, SizeChangedEventArgs e)
    {
        if (IsVisible) PositionAtBottomRight();
    }

    private void OnWindowMouseEnter(object sender, MouseEventArgs e) => _dismissTimer.Stop();

    private void OnWindowMouseLeave(object sender, MouseEventArgs e)
    {
        if (_isDragging || !IsVisible) return;
        _dismissTimer.Interval = TimeSpan.FromMilliseconds(2200);
        _dismissTimer.Start();
    }

    private void OnThumbnailMouseDown(object sender, MouseButtonEventArgs e)
    {
        _dismissTimer.Stop();
        _dragStartPoint = e.GetPosition(this);
    }

    private void OnThumbnailMouseMove(object sender, MouseEventArgs e)
    {
        if (e.LeftButton != MouseButtonState.Pressed || _dragStartPoint is null) return;
        Point cur = e.GetPosition(this);
        if (Math.Abs(cur.X - _dragStartPoint.Value.X) < SystemParameters.MinimumHorizontalDragDistance
            && Math.Abs(cur.Y - _dragStartPoint.Value.Y) < SystemParameters.MinimumVerticalDragDistance)
            return;

        _dragStartPoint = null;
        if (string.IsNullOrWhiteSpace(_currentPath) || !File.Exists(_currentPath)) return;

        _isDragging = true;
        _dismissTimer.Stop();
        try
        {
            DragDrop.DoDragDrop((DependencyObject)sender, new DataObject(DataFormats.FileDrop, new[] { _currentPath }), DragDropEffects.Copy);
        }
        finally
        {
            _isDragging = false;
            if (IsVisible && !IsMouseOver)
            {
                _dismissTimer.Interval = TimeSpan.FromMilliseconds(2200);
                _dismissTimer.Start();
            }
        }
    }

    private void OnAnnotateClick(object sender, RoutedEventArgs e)
    {
        string path = _currentPath;
        var boxes = _sensitiveBoxes.ToList();
        HideBar();
        AnnotateRequested?.Invoke(path, boxes);
    }

    private void OnPinClick(object sender, RoutedEventArgs e)
    {
        string path = _currentPath;
        HideBar();
        PinRequested?.Invoke(path);
    }

    private async void OnOcrClick(object sender, RoutedEventArgs e)
    {
        if (_ocrService is null || string.IsNullOrWhiteSpace(_currentPath) || !File.Exists(_currentPath))
        {
            _feedbackHud?.ShowMessage("离线识字不可用", "图片文件不存在或 OCR 服务未就绪", isError: true);
            return;
        }

        _dismissTimer.Stop();
        try
        {
            OcrRecognitionOutput ocr = await _ocrService.RecognizeImageFileAsync(_currentPath);
            _store.RefreshOcrLanguageSupport(ocr.ChineseLanguageSupported);
            if (string.IsNullOrWhiteSpace(ocr.FullText))
            {
                _store.SetStatus("截图中未识别到有效文字");
                _feedbackHud?.ShowMessage("未识别到文字", "图片内未检测到可读文本");
                return;
            }

            bool copied = VideoBasketExporter.TryCopyTextToClipboard(ocr.FullText);
            string oneLine = ocr.FullText.Replace("\r\n", " ", StringComparison.Ordinal).Replace('\n', ' ').Trim();
            string preview = oneLine.Length <= 42 ? oneLine : $"{oneLine[..42]}…";
            _store.SetStatus(copied ? $"已离线识字并复制：{preview}" : "识字完成但写入剪贴板失败");
            _feedbackHud?.ShowMessage(copied ? $"已复制 {ocr.FullText.Length} 字" : "写入剪贴板失败", preview, isError: !copied);
        }
        catch (Exception ex)
        {
            _store.SetStatus($"离线识字异常：{ex.Message}");
            _feedbackHud?.ShowMessage("离线识字异常", ex.Message, isError: true);
        }
    }

    private void OnRedactClick(object sender, RoutedEventArgs e)
    {
        (bool ok, string msg, _) = _store.RedactAndCopyImage(_currentPath, _sensitiveBoxes);
        _feedbackHud?.ShowMessage(ok ? "已一键脱敏并复制" : "脱敏失败", msg, isError: !ok);
        if (ok) HideBar();
    }

    private void OnBasketClick(object sender, RoutedEventArgs e)
    {
        bool ok = _store.AddPathToBasket(_currentPath, kind: "screenshot");
        RefreshBasketButton();
        _feedbackHud?.ShowMessage(ok ? "已加入 AI Agent 素材篮" : "加入素材篮失败", _store.StatusMessage, isError: !ok);
    }

    private void OnLocateClick(object sender, RoutedEventArgs e)
    {
        if (!_store.OpenInExplorer(_currentPath))
            _feedbackHud?.ShowMessage("定位失败", _store.StatusMessage, isError: true);
    }

    private void OnDeleteClick(object sender, RoutedEventArgs e)
    {
        if (string.IsNullOrWhiteSpace(_currentPath)) return;
        BasicOperationResponse resp = _store.Bridge.RemoveHistoryItem(_currentPath, deleteFile: true);
        _ = _store.RefreshLight();
        HideBar();
        _store.SetStatus(resp.Ok ? $"已删除截屏 · {Path.GetFileName(_currentPath)}" : (resp.Message ?? "删除截屏失败"));
        _feedbackHud?.ShowMessage(resp.Ok ? "已删除截屏" : "删除失败", Path.GetFileName(_currentPath), isError: !resp.Ok);
    }

    private void OnCloseClick(object sender, RoutedEventArgs e) => HideBar();
}
