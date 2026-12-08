using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Threading;

namespace ControlForge.App.Views;

/// <summary>轻量无焦点状态提示浮窗（自动淡出隐藏，绝不抢占前台焦点）。</summary>
public partial class FeedbackHudWindow : Window
{
    private readonly DispatcherTimer _hideTimer = new() { Interval = TimeSpan.FromMilliseconds(2400) };

    public FeedbackHudWindow()
    {
        InitializeComponent();
        _hideTimer.Tick += (_, _) =>
        {
            _hideTimer.Stop();
            var fade = new DoubleAnimation(Opacity, 0.0, TimeSpan.FromMilliseconds(220)) { FillBehavior = FillBehavior.Stop };
            fade.Completed += (_, _) => { Opacity = 0.0; Hide(); };
            BeginAnimation(OpacityProperty, fade);
        };
    }

    public void ShowMessage(string title, string? detail = null, bool isError = false, int durationMs = 2400)
    {
        _hideTimer.Stop();
        TitleText.Text = title;
        DetailText.Text = string.IsNullOrWhiteSpace(detail) ? string.Empty : detail;
        DetailText.Visibility = string.IsNullOrWhiteSpace(detail) ? Visibility.Collapsed : Visibility.Visible;
        IndicatorDot.Fill = new SolidColorBrush(isError ? Color.FromRgb(0xF8, 0x71, 0x71) : Color.FromRgb(0x38, 0xBD, 0xF8));
        BeginAnimation(OpacityProperty, null); Opacity = 1.0;
        Rect work = SystemParameters.WorkArea; Left = work.Right - Width - 14; Top = work.Top + 14;
        if (!IsVisible) Show();
        _hideTimer.Interval = TimeSpan.FromMilliseconds(Math.Max(1000, durationMs));
        _hideTimer.Start();
    }
}
