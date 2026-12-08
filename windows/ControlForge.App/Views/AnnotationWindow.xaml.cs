using System.Globalization;
using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Shapes;
using ControlForge.App.Bridge;
using ControlForge.App.Services;
using ControlForge.App.State;
using Path = System.IO.Path;

namespace ControlForge.App.Views;

/// <summary>原生 WPF 涂鸦与马赛克批注编辑器：红框、箭头、自动序号、荧光笔、像素马赛克、黑条、一键智能脱敏与高清导出。</summary>
public partial class AnnotationWindow : Window
{
    private enum AnnotationTool
    {
        Rect,
        Arrow,
        StepBadge,
        Highlighter,
        Mosaic,
        Blackout
    }

    private sealed record UndoEntry(List<UIElement> Elements, int StepDelta);

    private readonly ControlCenterStore _store;
    private readonly OcrAnalysisService? _ocrService;
    private readonly FeedbackHudWindow? _feedbackHud;
    private readonly string _sourcePath;
    private readonly BitmapSource _sourceBitmap;
    private readonly byte[] _sourceBgraPixels;
    private readonly int _imgWidth;
    private readonly int _imgHeight;
    private readonly int _imgStride;
    private readonly List<SensitiveBox> _sensitiveBoxes;
    private readonly Stack<UndoEntry> _undoStack = new();

    private AnnotationTool _activeTool = AnnotationTool.Rect;
    private int _nextStepNumber = 1;
    private double _zoom = 1.0;
    private bool _isDrawing;
    private Point _dragStart;
    private UIElement? _previewElement;
    private Polyline? _activePolyline;

    public AnnotationWindow(
        ControlCenterStore store,
        OcrAnalysisService? ocrService,
        FeedbackHudWindow? feedbackHud,
        string sourcePath,
        IReadOnlyList<SensitiveBox>? sensitiveBoxes = null)
    {
        _store = store ?? throw new ArgumentNullException(nameof(store));
        _ocrService = ocrService;
        _feedbackHud = feedbackHud;
        _sourcePath = sourcePath ?? throw new ArgumentNullException(nameof(sourcePath));

        BitmapSource? loaded = ImageRedactionService.LoadBitmapFromFile(sourcePath);
        if (loaded is null || loaded.PixelWidth <= 0 || loaded.PixelHeight <= 0)
            throw new InvalidOperationException("无法打开待批注图片文件");

        BitmapSource bgra = loaded.Format == PixelFormats.Bgra32
            ? loaded
            : new FormatConvertedBitmap(loaded, PixelFormats.Bgra32, null, 0);
        if (bgra.CanFreeze && !bgra.IsFrozen) bgra.Freeze();

        _sourceBitmap = bgra;
        _imgWidth = bgra.PixelWidth;
        _imgHeight = bgra.PixelHeight;
        _imgStride = checked(_imgWidth * 4);
        _sourceBgraPixels = new byte[checked(_imgStride * _imgHeight)];
        _sourceBitmap.CopyPixels(_sourceBgraPixels, _imgStride, 0);

        IReadOnlyList<SensitiveBox> initialBoxes = sensitiveBoxes is { Count: > 0 }
            ? sensitiveBoxes
            : _store.GetCachedSensitiveBoxes(sourcePath);
        _sensitiveBoxes = initialBoxes.ToList();

        InitializeComponent();

        BaseImage.Source = _sourceBitmap;
        CompositeGrid.Width = _imgWidth;
        CompositeGrid.Height = _imgHeight;
        AnnotationCanvas.Width = _imgWidth;
        AnnotationCanvas.Height = _imgHeight;

        UpdateSmartRedactButtonText();
        Loaded += (_, _) => FitToWindow();
    }

    private void UpdateSmartRedactButtonText()
    {
        SmartRedactButton.Content = _sensitiveBoxes.Count > 0
            ? $"一键智能脱敏 ({_sensitiveBoxes.Count})"
            : "一键智能脱敏";
    }

    private void FitToWindow()
    {
        double availW = Math.Max(300, CanvasScrollViewer.ActualWidth - 64);
        double availH = Math.Max(220, CanvasScrollViewer.ActualHeight - 64);
        double fit = Math.Min(availW / _imgWidth, availH / _imgHeight);
        SetZoom(fit < 1.0 ? Math.Max(0.2, fit) : 1.0);
    }

    private void SetZoom(double newZoom)
    {
        _zoom = Math.Clamp(newZoom, 0.2, 3.0);
        CanvasScaleTransform.ScaleX = _zoom;
        CanvasScaleTransform.ScaleY = _zoom;
        ZoomLabel.Text = $"{Math.Round(_zoom * 100)}%";
    }

    private void OnZoomOutClick(object sender, RoutedEventArgs e) => SetZoom(_zoom / 1.15);
    private void OnZoomInClick(object sender, RoutedEventArgs e) => SetZoom(_zoom * 1.15);
    private void OnZoomFitClick(object sender, RoutedEventArgs e) => FitToWindow();

    private void OnCanvasPreviewMouseWheel(object sender, MouseWheelEventArgs e)
    {
        if (Keyboard.Modifiers.HasFlag(ModifierKeys.Control))
        {
            SetZoom(e.Delta > 0 ? _zoom * 1.12 : _zoom / 1.12);
            e.Handled = true;
        }
    }

    private void OnWindowPreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Z && Keyboard.Modifiers.HasFlag(ModifierKeys.Control))
        {
            e.Handled = true;
            UndoLast();
        }
        else if (e.Key == Key.Escape && !_isDrawing)
        {
            e.Handled = true;
            Close();
        }
    }

    private void OnToolSelected(object sender, RoutedEventArgs e)
    {
        if (sender is RadioButton { Tag: string tag } && Enum.TryParse<AnnotationTool>(tag, out var tool))
        {
            _activeTool = tool;
            if (EditorStatusText is not null)
                EditorStatusText.Text = tool == AnnotationTool.StepBadge
                    ? $"当前工具：序号徽章（下一序号：{FormatStepNumber(_nextStepNumber)}），点击图片放置"
                    : $"当前工具：{GetToolDisplayName(tool)}，在图片上按住左键拖拽绘制";
        }
    }

    private void OnCanvasMouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        Point pos = ClampPoint(e.GetPosition(AnnotationCanvas));

        if (_activeTool == AnnotationTool.StepBadge)
        {
            UIElement badge = CreateStepBadgeElement(pos, _nextStepNumber);
            AnnotationCanvas.Children.Add(badge);
            _undoStack.Push(new UndoEntry([badge], 1));
            _nextStepNumber++;
            EditorStatusText.Text = $"已放置步骤序号（下一序号：{FormatStepNumber(_nextStepNumber)}）";
            e.Handled = true;
            return;
        }

        _isDrawing = true;
        _dragStart = pos;
        AnnotationCanvas.CaptureMouse();

        if (_activeTool == AnnotationTool.Highlighter)
        {
            double strokeW = Math.Clamp(Math.Min(_imgWidth, _imgHeight) * 0.022, 12.0, 28.0);
            _activePolyline = new Polyline
            {
                Stroke = new SolidColorBrush(Color.FromArgb(0x68, 0xFA, 0xCC, 0x15)),
                StrokeThickness = strokeW,
                StrokeStartLineCap = PenLineCap.Round,
                StrokeEndLineCap = PenLineCap.Round,
                StrokeLineJoin = PenLineJoin.Round,
                IsHitTestVisible = false
            };
            _activePolyline.Points.Add(pos);
            AnnotationCanvas.Children.Add(_activePolyline);
            _previewElement = _activePolyline;
        }
        else
        {
            _previewElement = CreateShapePreview(_activeTool, pos, pos);
            if (_previewElement is not null)
                AnnotationCanvas.Children.Add(_previewElement);
        }

        e.Handled = true;
    }

    private void OnCanvasMouseMove(object sender, MouseEventArgs e)
    {
        if (!_isDrawing) return;
        Point cur = ClampPoint(e.GetPosition(AnnotationCanvas));

        if (_activeTool == AnnotationTool.Highlighter && _activePolyline is not null)
        {
            if ((cur - _activePolyline.Points[^1]).Length >= 2.5)
                _activePolyline.Points.Add(cur);
            return;
        }

        if (_previewElement is not null)
            AnnotationCanvas.Children.Remove(_previewElement);

        _previewElement = CreateShapePreview(_activeTool, _dragStart, cur);
        if (_previewElement is not null)
            AnnotationCanvas.Children.Add(_previewElement);
    }

    private void OnCanvasMouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (!_isDrawing) return;
        _isDrawing = false;
        AnnotationCanvas.ReleaseMouseCapture();

        Point end = ClampPoint(e.GetPosition(AnnotationCanvas));

        if (_activeTool == AnnotationTool.Highlighter)
        {
            if (_activePolyline is not null)
            {
                if (_activePolyline.Points.Count < 2)
                    _activePolyline.Points.Add(new Point(end.X + 0.5, end.Y + 0.5));
                _undoStack.Push(new UndoEntry([_activePolyline], 0));
            }
            _activePolyline = null;
            _previewElement = null;
            return;
        }

        if (_previewElement is not null)
        {
            AnnotationCanvas.Children.Remove(_previewElement);
            _previewElement = null;
        }

        double dx = Math.Abs(end.X - _dragStart.X);
        double dy = Math.Abs(end.Y - _dragStart.Y);
        if (dx < 4 && dy < 4) return;

        UIElement? committed = _activeTool == AnnotationTool.Mosaic
            ? CreateMosaicPatchElement(_dragStart, end)
            : CreateShapePreview(_activeTool, _dragStart, end);

        if (committed is not null)
        {
            AnnotationCanvas.Children.Add(committed);
            _undoStack.Push(new UndoEntry([committed], 0));
        }
    }

    private UIElement? CreateShapePreview(AnnotationTool tool, Point start, Point end)
    {
        double stroke = Math.Clamp(Math.Min(_imgWidth, _imgHeight) * 0.004, 2.5, 6.0);
        double left = Math.Min(start.X, end.X);
        double top = Math.Min(start.Y, end.Y);
        double w = Math.Max(1.0, Math.Abs(end.X - start.X));
        double h = Math.Max(1.0, Math.Abs(end.Y - start.Y));

        switch (tool)
        {
            case AnnotationTool.Rect:
            {
                var rect = new Rectangle
                {
                    Width = w,
                    Height = h,
                    Stroke = new SolidColorBrush(Color.FromRgb(0xEF, 0x44, 0x44)),
                    StrokeThickness = stroke,
                    RadiusX = 4,
                    RadiusY = 4,
                    IsHitTestVisible = false
                };
                Canvas.SetLeft(rect, left);
                Canvas.SetTop(rect, top);
                return rect;
            }
            case AnnotationTool.Arrow:
                return CreateArrowElement(start, end, stroke);
            case AnnotationTool.Mosaic:
            {
                var preview = new Rectangle
                {
                    Width = w,
                    Height = h,
                    Stroke = new SolidColorBrush(Color.FromRgb(0xF5, 0x9E, 0x0B)),
                    StrokeThickness = 2,
                    StrokeDashArray = [4, 3],
                    Fill = new SolidColorBrush(Color.FromArgb(0x38, 0xF5, 0x9E, 0x0B)),
                    IsHitTestVisible = false
                };
                Canvas.SetLeft(preview, left);
                Canvas.SetTop(preview, top);
                return preview;
            }
            case AnnotationTool.Blackout:
            {
                var box = new Rectangle
                {
                    Width = w,
                    Height = h,
                    Fill = new SolidColorBrush(Color.FromArgb(0xFF, 0x14, 0x18, 0x20)),
                    RadiusX = 4,
                    RadiusY = 4,
                    IsHitTestVisible = false
                };
                Canvas.SetLeft(box, left);
                Canvas.SetTop(box, top);
                return box;
            }
            default:
                return null;
        }
    }

    private static UIElement CreateArrowElement(Point start, Point end, double stroke)
    {
        double headLen = Math.Max(14.0, stroke * 4.5);
        double headHalfWidth = headLen * 0.45;
        Vector dir = end - start;
        double len = dir.Length;

        var group = new Canvas { IsHitTestVisible = false };
        var brush = new SolidColorBrush(Color.FromRgb(0xEF, 0x44, 0x44));

        if (len < 1.0) return group;
        dir.Normalize();
        Vector perp = new(-dir.Y, dir.X);

        double actualHead = Math.Min(headLen, len * 0.65);
        Point basePt = end - dir * actualHead;
        Point leftWing = basePt + perp * headHalfWidth;
        Point rightWing = basePt - perp * headHalfWidth;

        var shaft = new Line
        {
            X1 = start.X,
            Y1 = start.Y,
            X2 = basePt.X,
            Y2 = basePt.Y,
            Stroke = brush,
            StrokeThickness = stroke,
            StrokeStartLineCap = PenLineCap.Round
        };

        var head = new Polygon
        {
            Fill = brush,
            Points = [end, leftWing, rightWing]
        };

        group.Children.Add(shaft);
        group.Children.Add(head);
        return group;
    }

    private UIElement CreateStepBadgeElement(Point center, int number)
    {
        double diameter = Math.Clamp(Math.Min(_imgWidth, _imgHeight) * 0.036, 26.0, 44.0);
        var container = new Grid
        {
            Width = diameter,
            Height = diameter,
            IsHitTestVisible = false
        };

        container.Children.Add(new Ellipse
        {
            Fill = new SolidColorBrush(Color.FromRgb(0xEF, 0x44, 0x44)),
            Stroke = Brushes.White,
            StrokeThickness = Math.Max(1.8, diameter * 0.08)
        });

        container.Children.Add(new TextBlock
        {
            Text = number.ToString(CultureInfo.InvariantCulture),
            Foreground = Brushes.White,
            FontWeight = FontWeights.Bold,
            FontSize = diameter * 0.52,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center
        });

        double left = Math.Clamp(center.X - diameter / 2.0, 0, Math.Max(0, _imgWidth - diameter));
        double top = Math.Clamp(center.Y - diameter / 2.0, 0, Math.Max(0, _imgHeight - diameter));
        Canvas.SetLeft(container, left);
        Canvas.SetTop(container, top);
        return container;
    }

    private UIElement? CreateMosaicPatchElement(Point p1, Point p2)
    {
        int x0 = Math.Clamp((int)Math.Floor(Math.Min(p1.X, p2.X)), 0, _imgWidth);
        int y0 = Math.Clamp((int)Math.Floor(Math.Min(p1.Y, p2.Y)), 0, _imgHeight);
        int x1 = Math.Clamp((int)Math.Ceiling(Math.Max(p1.X, p2.X)), 0, _imgWidth);
        int y1 = Math.Clamp((int)Math.Ceiling(Math.Max(p1.Y, p2.Y)), 0, _imgHeight);
        return CreateMosaicPatchFromPixelRect(x0, y0, x1 - x0, y1 - y0);
    }

    private UIElement? CreateMosaicPatchFromPixelRect(int rx, int ry, int rw, int rh)
    {
        if (rw <= 0 || rh <= 0) return null;
        int subStride = checked(rw * 4);
        var subPixels = new byte[checked(subStride * rh)];
        for (int y = 0; y < rh; y++)
        {
            int srcOffset = (ry + y) * _imgStride + rx * 4;
            Buffer.BlockCopy(_sourceBgraPixels, srcOffset, subPixels, y * subStride, subStride);
        }

        int blockSize = Math.Clamp(Math.Min(_imgWidth, _imgHeight) / 72, 10, 20);
        ImageRedactionService.ApplyRedactionToBgra32(
            subPixels,
            rw,
            rh,
            subStride,
            [new SensitiveBox { X = 0.0, Y = 0.0, W = 1.0, H = 1.0 }],
            WindowsRedactionStyle.Mosaic,
            blockSize);

        BitmapSource patch = BitmapSource.Create(rw, rh, 96.0, 96.0, PixelFormats.Bgra32, null, subPixels, subStride);
        patch.Freeze();

        var img = new Image
        {
            Source = patch,
            Width = rw,
            Height = rh,
            Stretch = Stretch.Fill,
            IsHitTestVisible = false
        };
        Canvas.SetLeft(img, rx);
        Canvas.SetTop(img, ry);
        return img;
    }

    private async void OnSmartRedactClick(object sender, RoutedEventArgs e)
    {
        if (_sensitiveBoxes.Count == 0 && _ocrService is not null)
        {
            SmartRedactButton.IsEnabled = false;
            EditorStatusText.Text = "正在离线扫描敏感信息（手机号 / 身份证 / 银行卡 / 密钥）…";
            try
            {
                CaptureAnalysisResponse resp = await _ocrService.AnalyzeMediaFileAsync(
                    _sourcePath, "screenshot", "annotate", _store.Config.NamingStyle, null, null, null);
                if (resp.SensitiveBoxes is { Count: > 0 })
                {
                    _sensitiveBoxes.Clear();
                    _sensitiveBoxes.AddRange(resp.SensitiveBoxes);
                    _store.CacheSensitiveBoxes(_sourcePath, _sensitiveBoxes);
                    UpdateSmartRedactButtonText();
                }
            }
            catch (Exception ex)
            {
                EditorStatusText.Text = $"离线检测敏感信息异常：{ex.Message}";
            }
            finally
            {
                SmartRedactButton.IsEnabled = true;
            }
        }

        if (_sensitiveBoxes.Count == 0)
        {
            EditorStatusText.Text = "未检测到手机号、身份证、银行卡、密钥等敏感区域；可使用「像素马赛克」手动涂抹";
            _feedbackHud?.ShowMessage("未检测到敏感区域", "可使用「像素马赛克」或「密文黑条」手动涂抹");
            return;
        }

        var added = new List<UIElement>(_sensitiveBoxes.Count);
        foreach (SensitiveBox box in _sensitiveBoxes)
        {
            (int rx, int ry, int rw, int rh) = ImageRedactionService.ToTopLeftPixelRect(box, _imgWidth, _imgHeight);
            UIElement? patch = CreateMosaicPatchFromPixelRect(rx, ry, rw, rh);
            if (patch is not null)
            {
                AnnotationCanvas.Children.Add(patch);
                added.Add(patch);
            }
        }

        if (added.Count > 0)
        {
            _undoStack.Push(new UndoEntry(added, 0));
            EditorStatusText.Text = $"已一键生成 {added.Count} 处敏感信息马赛克遮罩（支持 Ctrl+Z 撤销）";
        }
    }

    private void OnUndoClick(object sender, RoutedEventArgs e) => UndoLast();

    private void UndoLast()
    {
        if (_undoStack.Count == 0)
        {
            EditorStatusText.Text = "没有可撤销的批注步骤";
            return;
        }

        UndoEntry entry = _undoStack.Pop();
        foreach (UIElement el in entry.Elements)
            AnnotationCanvas.Children.Remove(el);

        if (entry.StepDelta > 0)
            _nextStepNumber = Math.Max(1, _nextStepNumber - entry.StepDelta);

        EditorStatusText.Text = "已撤销上一步批注";
    }

    private void OnClearClick(object sender, RoutedEventArgs e)
    {
        if (AnnotationCanvas.Children.Count == 0) return;
        AnnotationCanvas.Children.Clear();
        _undoStack.Clear();
        _nextStepNumber = 1;
        EditorStatusText.Text = "已清空全部批注图层";
    }

    private void OnSaveAndCopyClick(object sender, RoutedEventArgs e)
    {
        if (SaveAnnotatedPng(out string? savedPath, out BitmapSource? rendered) && savedPath is not null && rendered is not null)
        {
            byte[] png = ScreenshotService.EncodePngBytes(rendered);
            bool copied = ScreenshotService.CopyImageToClipboard(rendered, png);
            string msg = copied
                ? $"批注已保存并复制剪贴板 · {Path.GetFileName(savedPath)}"
                : $"批注已保存（剪贴板写入失败）· {Path.GetFileName(savedPath)}";
            _store.SetStatus(msg);
            _feedbackHud?.ShowMessage(copied ? "批注已保存并复制" : "批注已保存", Path.GetFileName(savedPath), !copied);
            Close();
        }
    }

    private void OnSaveAndPinClick(object sender, RoutedEventArgs e)
    {
        if (SaveAnnotatedPng(out string? savedPath, out BitmapSource? rendered) && savedPath is not null && rendered is not null)
        {
            _store.SetStatus($"批注已保存并钉屏 · {Path.GetFileName(savedPath)}");
            var pin = new PinnedImageWindow(_store, _ocrService, _feedbackHud, savedPath, rendered);
            pin.Show();
            Close();
        }
    }

    private void OnSaveAndBasketClick(object sender, RoutedEventArgs e)
    {
        if (SaveAnnotatedPng(out string? savedPath, out _) && savedPath is not null)
        {
            string note = CaptionTextBox.Text.Trim();
            _ = _store.AddPathToBasket(savedPath, kind: "annotated", note: note);
            _feedbackHud?.ShowMessage("批注已入素材篮", Path.GetFileName(savedPath));
            Close();
        }
    }

    private bool SaveAnnotatedPng(out string? savedPath, out BitmapSource? renderedBitmap)
    {
        savedPath = null;
        renderedBitmap = null;
        try
        {
            string caption = CaptionTextBox.Text.Trim();
            renderedBitmap = RenderCompositeBitmap(caption);

            string dir = Path.GetDirectoryName(_sourcePath) ?? string.Empty;
            if (string.IsNullOrWhiteSpace(dir) || !Directory.Exists(dir))
            {
                dir = !string.IsNullOrWhiteSpace(_store.Config.ScreenshotDir)
                    ? Environment.ExpandEnvironmentVariables(_store.Config.ScreenshotDir.Trim())
                    : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyPictures), "ControlForge");
            }
            Directory.CreateDirectory(dir);

            string stem = Path.GetFileNameWithoutExtension(_sourcePath);
            if (string.IsNullOrWhiteSpace(stem)) stem = $"批注_{DateTime.Now:yyyyMMdd_HHmmss}";
            savedPath = ScreenshotService.GenerateUniqueFilePath(dir, $"{stem}_批注.png");

            byte[] png = ScreenshotService.EncodePngBytes(renderedBitmap);
            File.WriteAllBytes(savedPath, png);

            _ = _store.RegisterCaptureRecord("screenshot", "annotated", savedPath);
            return true;
        }
        catch (Exception ex)
        {
            EditorStatusText.Text = $"导出批注 PNG 失败：{ex.Message}";
            _feedbackHud?.ShowMessage("导出批注失败", ex.Message, isError: true);
            return false;
        }
    }

    private BitmapSource RenderCompositeBitmap(string caption)
    {
        int captionHeight = 0;
        FormattedText? formattedCaption = null;
        if (!string.IsNullOrWhiteSpace(caption))
        {
            double fontSize = Math.Clamp(Math.Min(_imgWidth, _imgHeight) * 0.024, 15.0, 26.0);
            formattedCaption = new FormattedText(
                caption,
                CultureInfo.CurrentUICulture,
                FlowDirection.LeftToRight,
                new Typeface(new FontFamily("Microsoft YaHei UI"), FontStyles.Normal, FontWeights.Medium, FontStretches.Normal),
                fontSize,
                Brushes.White,
                1.0)
            {
                MaxTextWidth = Math.Max(100, _imgWidth - 36),
                Trimming = TextTrimming.CharacterEllipsis
            };
            captionHeight = Math.Max(48, (int)Math.Ceiling(formattedCaption.Height + 22));
        }

        int totalH = checked(_imgHeight + captionHeight);
        var visual = new DrawingVisual();
        using (DrawingContext dc = visual.RenderOpen())
        {
            dc.DrawImage(_sourceBitmap, new Rect(0, 0, _imgWidth, _imgHeight));
            var canvasBrush = new VisualBrush(AnnotationCanvas)
            {
                Stretch = Stretch.None,
                AlignmentX = AlignmentX.Left,
                AlignmentY = AlignmentY.Top
            };
            dc.DrawRectangle(canvasBrush, null, new Rect(0, 0, _imgWidth, _imgHeight));

            if (captionHeight > 0 && formattedCaption is not null)
            {
                dc.DrawRectangle(new SolidColorBrush(Color.FromRgb(0x11, 0x18, 0x27)), null, new Rect(0, _imgHeight, _imgWidth, captionHeight));
                double textY = _imgHeight + Math.Max(8, (captionHeight - formattedCaption.Height) / 2.0);
                dc.DrawText(formattedCaption, new Point(18, textY));
            }
        }

        var rtb = new RenderTargetBitmap(_imgWidth, totalH, 96.0, 96.0, PixelFormats.Pbgra32);
        rtb.Render(visual);
        rtb.Freeze();
        return rtb;
    }

    private Point ClampPoint(Point p) => new(Math.Clamp(p.X, 0, _imgWidth), Math.Clamp(p.Y, 0, _imgHeight));

    private static string FormatStepNumber(int n) => n switch
    {
        1 => "①",
        2 => "②",
        3 => "③",
        4 => "④",
        5 => "⑤",
        6 => "⑥",
        7 => "⑦",
        8 => "⑧",
        9 => "⑨",
        _ => n.ToString(CultureInfo.InvariantCulture)
    };

    private static string GetToolDisplayName(AnnotationTool tool) => tool switch
    {
        AnnotationTool.Rect => "红框",
        AnnotationTool.Arrow => "箭头",
        AnnotationTool.StepBadge => "序号徽章",
        AnnotationTool.Highlighter => "荧光笔",
        AnnotationTool.Mosaic => "像素马赛克",
        AnnotationTool.Blackout => "密文黑条",
        _ => "标注"
    };
}
