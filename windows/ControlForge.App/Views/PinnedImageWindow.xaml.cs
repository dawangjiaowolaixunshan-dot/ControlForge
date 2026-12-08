using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using ControlForge.App.Services;
using ControlForge.App.State;

namespace ControlForge.App.Views;

/// <summary>置顶悬浮贴图窗（Pin）：左键拖拽、滚轮丝滑缩放（35%~300%）、透明度对照、双击关闭与右键快捷菜单。</summary>
public partial class PinnedImageWindow : Window
{
    private const double MinScale = 0.35;
    private const double MaxScale = 3.00;
    private const double FramePadding = 19.0; // OuterFrame Margin(8)*2 + BorderThickness(1.5)*2

    private static readonly List<PinnedImageWindow> OpenWindows = [];

    private readonly ControlCenterStore _store;
    private readonly OcrAnalysisService? _ocrService;
    private readonly FeedbackHudWindow? _feedbackHud;
    private readonly string? _sourcePath;
    private readonly BitmapSource _bitmap;
    private readonly double _baseWidth;
    private readonly double _baseHeight;
    private readonly DispatcherTimer _zoomBadgeTimer = new() { Interval = TimeSpan.FromMilliseconds(900) };
    private double _scale = 1.0;

    public PinnedImageWindow(
        ControlCenterStore store,
        OcrAnalysisService? ocrService,
        FeedbackHudWindow? feedbackHud,
        string? sourcePath,
        BitmapSource? initialBitmap = null)
    {
        _store = store ?? throw new ArgumentNullException(nameof(store));
        _ocrService = ocrService;
        _feedbackHud = feedbackHud;
        _sourcePath = sourcePath;

        BitmapSource? loaded = initialBitmap ?? (!string.IsNullOrWhiteSpace(sourcePath) ? ImageRedactionService.LoadBitmapFromFile(sourcePath) : null);
        if (loaded is null || loaded.PixelWidth <= 0 || loaded.PixelHeight <= 0)
            throw new InvalidOperationException("无法加载用于钉屏的图片");

        if (loaded.CanFreeze && !loaded.IsFrozen) loaded.Freeze();
        _bitmap = loaded;
        _baseWidth = _bitmap.Width > 0 ? _bitmap.Width : _bitmap.PixelWidth;
        _baseHeight = _bitmap.Height > 0 ? _bitmap.Height : _bitmap.PixelHeight;

        InitializeComponent();
        PinnedImage.Source = _bitmap;
        LocateMenuItem.IsEnabled = !string.IsNullOrWhiteSpace(_sourcePath) && File.Exists(_sourcePath);

        _zoomBadgeTimer.Tick += (_, _) =>
        {
            _zoomBadgeTimer.Stop();
            ZoomBadge.Visibility = Visibility.Collapsed;
        };

        Rect work = SystemParameters.WorkArea;
        double maxInitW = Math.Max(200, work.Width * 0.65);
        double maxInitH = Math.Max(160, work.Height * 0.65);
        double fit = Math.Min(maxInitW / _baseWidth, maxInitH / _baseHeight);
        _scale = fit < 1.0 ? Math.Max(MinScale, fit) : 1.0;

        ApplyScale(_scale, keepCenter: false);
        int stagger = (OpenWindows.Count % 6) * 24;
        Left = Math.Max(work.Left + 16, work.Left + (work.Width - Width) / 2.0 + stagger);
        Top = Math.Max(work.Top + 16, work.Top + (work.Height - Height) / 2.0 + stagger);

        OpenWindows.Add(this);
        Closed += (_, _) =>
        {
            _zoomBadgeTimer.Stop();
            OpenWindows.Remove(this);
        };
    }

    public static void CloseAll()
    {
        foreach (PinnedImageWindow win in OpenWindows.ToList())
        {
            try { win.Close(); } catch { }
        }
        OpenWindows.Clear();
    }

    private void ApplyScale(double newScale, bool keepCenter)
    {
        double clamped = Math.Clamp(newScale, MinScale, MaxScale);
        double oldCenterX = Left + Width / 2.0;
        double oldCenterY = Top + Height / 2.0;

        _scale = clamped;
        Width = Math.Max(90, Math.Round(_baseWidth * _scale + FramePadding));
        Height = Math.Max(70, Math.Round(_baseHeight * _scale + FramePadding));

        if (keepCenter)
        {
            Left = oldCenterX - Width / 2.0;
            Top = oldCenterY - Height / 2.0;
        }
    }

    private void ShowZoomBadge()
    {
        ZoomBadgeText.Text = $"{Math.Round(_scale * 100)}%";
        ZoomBadge.Visibility = Visibility.Visible;
        _zoomBadgeTimer.Stop();
        _zoomBadgeTimer.Start();
    }

    private void OnWindowPreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Escape)
        {
            e.Handled = true;
            Close();
        }
    }

    private void OnWindowMouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (e.ClickCount == 2)
        {
            e.Handled = true;
            Close();
            return;
        }
        if (e.LeftButton == MouseButtonState.Pressed)
        {
            try { DragMove(); } catch { }
        }
    }

    private void OnWindowMouseWheel(object sender, MouseWheelEventArgs e)
    {
        double factor = e.Delta > 0 ? 1.12 : (1.0 / 1.12);
        ApplyScale(_scale * factor, keepCenter: true);
        ShowZoomBadge();
        e.Handled = true;
    }

    private void OnCopyImageClick(object sender, RoutedEventArgs e)
    {
        byte[] png = ScreenshotService.EncodePngBytes(_bitmap);
        bool ok = ScreenshotService.CopyImageToClipboard(_bitmap, png);
        string msg = ok ? "已复制贴图到剪贴板" : "复制贴图到剪贴板失败";
        _store.SetStatus(msg);
        _feedbackHud?.ShowMessage(ok ? "已复制贴图" : "复制失败", msg, isError: !ok);
    }

    private async void OnOcrImageClick(object sender, RoutedEventArgs e)
    {
        if (_ocrService is null)
        {
            _feedbackHud?.ShowMessage("离线识字不可用", "OCR 服务未初始化", isError: true);
            return;
        }

        try
        {
            OcrRecognitionOutput ocr = await _ocrService.RecognizeBitmapSourceAsync(_bitmap);
            _store.RefreshOcrLanguageSupport(ocr.ChineseLanguageSupported);
            if (string.IsNullOrWhiteSpace(ocr.FullText))
            {
                _store.SetStatus("贴图中未识别到有效文字");
                _feedbackHud?.ShowMessage("未识别到文字", "贴图区域内未检测到可读文本");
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
            _store.SetStatus($"贴图离线识字异常：{ex.Message}");
            _feedbackHud?.ShowMessage("离线识字异常", ex.Message, isError: true);
        }
    }

    private void OnLocateImageClick(object sender, RoutedEventArgs e)
    {
        if (string.IsNullOrWhiteSpace(_sourcePath) || !_store.OpenInExplorer(_sourcePath))
            _feedbackHud?.ShowMessage("定位原图失败", _store.StatusMessage, isError: true);
    }

    private void OnResetScaleClick(object sender, RoutedEventArgs e)
    {
        ApplyScale(1.0, keepCenter: true);
        ShowZoomBadge();
    }

    private void OnSetOpacityClick(object sender, RoutedEventArgs e)
    {
        if (sender is MenuItem { Tag: string raw } && double.TryParse(raw, System.Globalization.NumberStyles.Float, System.Globalization.CultureInfo.InvariantCulture, out double op))
        {
            Opacity = Math.Clamp(op, 0.25, 1.0);
        }
    }

    private void OnCloseSingleClick(object sender, RoutedEventArgs e) => Close();
    private void OnCloseAllClick(object sender, RoutedEventArgs e) => CloseAll();
}
