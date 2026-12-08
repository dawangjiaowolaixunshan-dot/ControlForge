using System.ComponentModel;
using System.IO;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Windows;
using ControlForge.App.Bridge;

namespace ControlForge.App.Services;

public sealed class VideoBasketItem : INotifyPropertyChanged
{
    private string _sourcePath = string.Empty, _note = string.Empty;
    private string? _displayTitle, _category, _contentDate, _capturedAt, _appName, _summary;
    public event PropertyChangedEventHandler? PropertyChanged;

    public string Id { get; init; } = Guid.NewGuid().ToString();
    public string Kind { get; init; } = "screenshot";
    public ulong? DurationSecs { get; init; }

    public string SourcePath { get => _sourcePath; set { if (Set(ref _sourcePath, value ?? string.Empty)) OnPropertyChanged(nameof(FileName)); } }
    public string Note { get => _note; set => Set(ref _note, value ?? string.Empty); }
    public string? DisplayTitle { get => _displayTitle; set { if (Set(ref _displayTitle, value)) OnPropertyChanged(nameof(DisplayLabel)); } }
    public string? Category { get => _category; set => Set(ref _category, value); }
    public string? ContentDate { get => _contentDate; set => Set(ref _contentDate, value); }
    public string? CapturedAt { get => _capturedAt; set => Set(ref _capturedAt, value); }
    public string? AppName { get => _appName; set => Set(ref _appName, value); }
    public string? Summary { get => _summary; set => Set(ref _summary, value); }

    [JsonIgnore] public string FileName => string.IsNullOrWhiteSpace(SourcePath) ? "未命名文件" : Path.GetFileName(SourcePath);
    [JsonIgnore] public string KindLabel => Kind switch { "recording" => "录屏", "annotated" => "口播批注", _ => "截屏" };
    [JsonIgnore] public string DisplayLabel => !string.IsNullOrWhiteSpace(DisplayTitle) ? DisplayTitle! : FileName;

    private bool Set<T>(ref T f, T v, [CallerMemberName] string? p = null) { if (EqualityComparer<T>.Default.Equals(f, v)) return false; f = v; OnPropertyChanged(p); return true; }
    private void OnPropertyChanged([CallerMemberName] string? p = null) => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(p));
}

public sealed record ExportedAIBundle(string BundleDir, string ManifestPath, string MarkdownPath, string PromptText, int ItemCount);

/// <summary>
/// AI Agent 素材篮导出器（直接复用 Rust 核心 cf_export_basket_json，双端 100% 同构）。
/// </summary>
public static class VideoBasketExporter
{
    public static ExportedAIBundle ExportBundle(IReadOnlyList<VideoBasketItem> items, string baseDir, bool copyPromptToClipboard = true)
    {
        ArgumentNullException.ThrowIfNull(items);
        if (string.IsNullOrWhiteSpace(baseDir)) throw new ArgumentException("导出根目录不能为空", nameof(baseDir));

        var payload = new
        {
            base_dir = baseDir,
            items = items.Select(it => new
            {
                source_path = it.SourcePath, kind = it.Kind, note = it.Note,
                duration_secs = it.DurationSecs, display_title = it.DisplayTitle, category = it.Category,
                content_date = it.ContentDate, captured_at = it.CapturedAt, app_name = it.AppName, summary = it.Summary
            }).ToList()
        };

        string raw = RustCoreBridge.CallJsonEndpoint(payload, NativeMethods.cf_export_basket_json);
        using var doc = JsonDocument.Parse(raw);
        var root = doc.RootElement;
        if (!root.TryGetProperty("ok", out var okEl) || !okEl.GetBoolean())
        {
            string msg = root.TryGetProperty("message", out var m) ? (m.GetString() ?? "导出素材包失败") : "导出素材包失败";
            throw new InvalidOperationException(msg);
        }

        var bundle = new ExportedAIBundle(
            root.GetProperty("bundle_dir").GetString() ?? string.Empty,
            root.GetProperty("manifest_path").GetString() ?? string.Empty,
            root.GetProperty("markdown_path").GetString() ?? string.Empty,
            root.GetProperty("prompt_text").GetString() ?? string.Empty,
            root.GetProperty("item_count").GetInt32());

        if (copyPromptToClipboard) _ = TryCopyTextToClipboard(bundle.PromptText);
        return bundle;
    }

    public static bool TryCopyTextToClipboard(string text)
    {
        if (string.IsNullOrEmpty(text)) return false;
        bool Write()
        {
            for (int i = 0; i < 3; i++)
            {
                try { Clipboard.SetText(text); return true; }
                catch (COMException) when (i < 2) { Thread.Sleep(20); }
                catch { return false; }
            }
            return false;
        }
        if (Thread.CurrentThread.GetApartmentState() == ApartmentState.STA) return Write();
        var d = Application.Current?.Dispatcher;
        return d is not null && !d.HasShutdownStarted && d.Invoke(Write);
    }
}
