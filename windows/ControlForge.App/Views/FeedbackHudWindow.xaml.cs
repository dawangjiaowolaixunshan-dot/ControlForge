using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Threading;

namespace ControlForge.App.Views;

/// <summary>
/// 轻量无焦点状态提示浮窗（自动淡出隐藏，绝不抢占当前前台窗口焦点）。
/// </summary>
public partial class FeedbackHudWindow : Window
{
    private readonly DispatcherTimer _hideTimer;

    public FeedbackHudWindow()
    {
        InitializeComponent();
        _hideTimer = new DispatcherTimer
        {
            Interval = TimeSpan.FromMilliseconds(2400)
        };
        _hideTimer.Tick += OnHideTimerTick;
    }

    public void ShowMessage(string title, string? detail = null, bool isError = false, int durationMs = 2400)
    {
        _hideTimer.Stop();

        TitleText.Text = title;
        if (string.IsNullOrWhiteSpace(detail))
        {
            DetailText.Text = string.Empty;
            DetailText.Visibility = Visibility.Collapsed;
        }
        else
        {
            DetailText.Text = detail;
            DetailText.Visibility = Visibility.Visible;
        }

        IndicatorDot.Fill = new SolidColorBrush(
            isError ? Color.FromRgb(0xF8, 0x71, 0x71) : Color.FromRgb(0x38, 0xBD, 0xF8));

        BeginAnimation(OpacityProperty, null);
        Opacity = 1.0;

        PositionAtTopRight();
        if (!IsVisible)
        {
            Show();
        }

        _hideTimer.Interval = TimeSpan.FromMilliseconds(Math.Max(1000, durationMs));
        _hideTimer.Start();
    }

    private void PositionAtTopRight()
    {
        Rect workArea = SystemParameters.WorkArea;
        Left = workArea.Right - Width - 14;
        Top = workArea.Top + 14;
    }

    private void OnHideTimerTick(object? sender, EventArgs e)
    {
        _hideTimer.Stop();

        var fadeOut = new DoubleAnimation(Opacity, 0.0, TimeSpan.FromMilliseconds(220))
        {
            FillBehavior = FillBehavior.Stop
        };
        fadeOut.Completed += (_, _) =>
        {
            Opacity = 0.0;
            Hide();
        };
        BeginAnimation(OpacityProperty, fadeOut);
    }
}
