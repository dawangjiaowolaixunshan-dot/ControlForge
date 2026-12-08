using System.ComponentModel;
using System.IO;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Windows;

namespace ControlForge.App.Services;

/// <summary>
/// AI Agent 素材篮条目（与 macOS app/VideoBasket.swift::VideoBasketItem 100% 字段同构）。
/// </summary>
public sealed class VideoBasketItem : INotifyPropertyChanged
{
    private string _sourcePath = string.Empty;
    private string _note = string.Empty;
    private string? _displayTitle;
    private string? _category;
    private string? _contentDate;
    private string? _capturedAt;
    private string? _appName;
    private string? _summary;

    public event PropertyChangedEventHandler? PropertyChanged;

    public string Id { get; init; } = Guid.NewGuid().ToString();

    public string SourcePath
    {
        get => _sourcePath;
        set
        {
            if (!string.Equals(_sourcePath, value, StringComparison.Ordinal))
            {
                _sourcePath = value ?? string.Empty;
                OnPropertyChanged();
                OnPropertyChanged(nameof(FileName));
            }
        }
    }

    /// <summary>
    /// 素材类型："screenshot" | "annotated" | "recording"
    /// </summary>
    public string Kind { get; init; } = "screenshot";

    public string Note
    {
        get => _note;
        set
        {
            string normalized = value ?? string.Empty;
            if (!string.Equals(_note, normalized, StringComparison.Ordinal))
            {
                _note = normalized;
                OnPropertyChanged();
            }
        }
    }

    public ulong? DurationSecs { get; init; }

    public string? DisplayTitle
    {
        get => _displayTitle;
        set
        {
            if (!string.Equals(_displayTitle, value, StringComparison.Ordinal))
            {
                _displayTitle = value;
                OnPropertyChanged();
                OnPropertyChanged(nameof(DisplayLabel));
            }
        }
    }

    public string? Category
    {
        get => _category;
        set
        {
            if (!string.Equals(_category, value, StringComparison.Ordinal))
            {
                _category = value;
                OnPropertyChanged();
            }
        }
    }

    public string? ContentDate
    {
        get => _contentDate;
        set
        {
            if (!string.Equals(_contentDate, value, StringComparison.Ordinal))
            {
                _contentDate = value;
                OnPropertyChanged();
            }
        }
    }

    public string? CapturedAt
    {
        get => _capturedAt;
        set
        {
            if (!string.Equals(_capturedAt, value, StringComparison.Ordinal))
            {
                _capturedAt = value;
                OnPropertyChanged();
            }
        }
    }

    public string? AppName
    {
        get => _appName;
        set
        {
            if (!string.Equals(_appName, value, StringComparison.Ordinal))
            {
                _appName = value;
                OnPropertyChanged();
            }
        }
    }

    public string? Summary
    {
        get => _summary;
        set
        {
            if (!string.Equals(_summary, value, StringComparison.Ordinal))
            {
                _summary = value;
                OnPropertyChanged();
            }
        }
    }

    [JsonIgnore]
    public string FileName => string.IsNullOrWhiteSpace(SourcePath)
        ? "未命名文件"
        : Path.GetFileName(SourcePath);

    [JsonIgnore]
    public string KindLabel => Kind switch
    {
        "recording" => "录屏",
        "annotated" => "口播批注",
        _ => "截屏"
    };

    [JsonIgnore]
    public string DisplayLabel => !string.IsNullOrWhiteSpace(DisplayTitle) ? DisplayTitle! : FileName;

    private void OnPropertyChanged([CallerMemberName] string? propertyName = null)
    {
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(propertyName));
    }
}

/// <summary>
/// AI Agent 素材包导出结果（与 macOS app/VideoBasket.swift::ExportedAIBundle 同构）。
/// </summary>
public sealed record ExportedAIBundle(
    string BundleDir,
    string ManifestPath,
    string MarkdownPath,
    string PromptText,
    int ItemCount);

/// <summary>
/// 轻量 AI Agent 素材篮导出器：
/// 将截屏/录屏按序打包为标准素材包（Agent素材包_yyyyMMdd_HHmmss），生成 UTF-8 manifest.json 与 素材清单.md，
/// 并复制通用 AI Agent 上下文提示词到剪贴板。
/// </summary>
public static class VideoBasketExporter
{
    private static readonly Encoding Utf8NoBom = new UTF8Encoding(encoderShouldEmitUTF8Identifier: false);

    private static readonly JsonSerializerOptions ManifestJsonOptions = new()
    {
        WriteIndented = true,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping
    };

    public static ExportedAIBundle ExportBundle(
        IReadOnlyList<VideoBasketItem> items,
        string baseDir,
        bool copyPromptToClipboard = true)
    {
        ArgumentNullException.ThrowIfNull(items);
        if (string.IsNullOrWhiteSpace(baseDir))
        {
            throw new ArgumentException("导出根目录不能为空", nameof(baseDir));
        }

        List<VideoBasketItem> validItems = items
            .Where(item => !string.IsNullOrWhiteSpace(item.SourcePath) && File.Exists(item.SourcePath))
            .ToList();

        if (validItems.Count == 0)
        {
            throw new InvalidOperationException("素材篮中的原始文件已不存在，请重新加入有效截图或录屏");
        }

        string folderName = $"Agent素材包_{DateTime.Now:yyyyMMdd_HHmmss}";
        string bundleDir = GenerateUniqueDirectoryPath(baseDir, folderName);
        Directory.CreateDirectory(bundleDir);

        string manifestPath = Path.Combine(bundleDir, "manifest.json");
        string markdownPath = Path.Combine(bundleDir, "素材清单.md");

        var manifestEntries = new List<ManifestItemEntry>(validItems.Count);
        var mdLines = new List<string>
        {
            "# 控台 AI Agent 素材清单",
            string.Empty,
            $"- 素材包目录：`{bundleDir}`",
            $"- 共包含素材：`{validItems.Count}` 项",
            string.Empty,
            "## 按序素材清单",
            string.Empty
        };

        var promptLines = new List<string>
        {
            "以下是由「控台（ControlForge）」采集并按顺序整理的真实屏幕素材（含截图、口播批注与录屏），请结合下列文件路径与说明协助处理我的任务（例如剪辑演示短视频、撰写图文教程、整理需求文档或排查问题）：",
            string.Empty,
            $"素材包目录：{bundleDir}",
            $"结构化清单：{manifestPath}",
            string.Empty
        };

        for (int index = 0; index < validItems.Count; index++)
        {
            VideoBasketItem item = validItems[index];
            string orderText = (index + 1).ToString("D2");
            string srcPath = item.SourcePath;
            string rawExt = Path.GetExtension(srcPath).TrimStart('.');
            string ext = string.IsNullOrEmpty(rawExt)
                ? (string.Equals(item.Kind, "recording", StringComparison.OrdinalIgnoreCase) ? "mp4" : "png")
                : rawExt;

            string tag = item.Kind switch
            {
                "recording" => "录屏",
                "annotated" => "口播批注",
                _ => "截屏"
            };

            string stem = Path.GetFileNameWithoutExtension(srcPath);
            string destName = $"{orderText}_{tag}_{stem}.{ext}";
            string destPath = Path.Combine(bundleDir, destName);
            File.Copy(srcPath, destPath, overwrite: true);

            string durationText = item.DurationSecs is ulong secs
                ? $"（时长 {RecordingHudLayout.FormatElapsedTime(secs)}）"
                : string.Empty;
            string noteText = (item.Note ?? string.Empty).Trim();
            string noteSuffix = string.IsNullOrEmpty(noteText) ? string.Empty : $" ｜ 说明：{noteText}";

            var metaDetails = new List<string>();
            if (!string.IsNullOrWhiteSpace(item.Category))
            {
                metaDetails.Add($"分类：{item.Category}");
            }
            if (!string.IsNullOrWhiteSpace(item.DisplayTitle))
            {
                metaDetails.Add($"主题：{item.DisplayTitle}");
            }
            if (!string.IsNullOrWhiteSpace(item.ContentDate))
            {
                metaDetails.Add($"内容日期：{item.ContentDate}");
            }
            if (!string.IsNullOrWhiteSpace(item.CapturedAt))
            {
                metaDetails.Add($"拍摄时间：{item.CapturedAt}");
            }
            if (!string.IsNullOrWhiteSpace(item.AppName))
            {
                metaDetails.Add($"来源应用：{item.AppName}");
            }
            if (!string.IsNullOrWhiteSpace(item.Summary))
            {
                metaDetails.Add($"摘要：{item.Summary}");
            }

            mdLines.Add($"{index + 1}. **[{tag}]** `{destName}`{durationText}{noteSuffix}");
            mdLines.Add($"   - 路径：`{destPath}`");
            if (metaDetails.Count > 0)
            {
                mdLines.Add($"   - 离线分析：{string.Join(" ｜ ", metaDetails)}");
            }

            promptLines.Add($"{index + 1}. [{tag}] {destPath}{durationText}{noteSuffix}");

            manifestEntries.Add(new ManifestItemEntry
            {
                Order = index + 1,
                Kind = item.Kind,
                Label = tag,
                FileName = destName,
                Path = destPath,
                Note = noteText,
                DurationSecs = item.DurationSecs,
                DisplayTitle = NullIfWhiteSpace(item.DisplayTitle),
                Category = NullIfWhiteSpace(item.Category),
                ContentDate = NullIfWhiteSpace(item.ContentDate),
                CapturedAt = NullIfWhiteSpace(item.CapturedAt),
                AppName = NullIfWhiteSpace(item.AppName),
                Summary = NullIfWhiteSpace(item.Summary)
            });
        }

        var manifestRoot = new ManifestRootDocument
        {
            Generator = "ControlForge",
            Version = "0.4.0",
            CreatedAt = DateTimeOffset.UtcNow.ToString("O"),
            BundleDir = bundleDir,
            Items = manifestEntries
        };

        string manifestJson = JsonSerializer.Serialize(manifestRoot, ManifestJsonOptions);
        WriteUtf8Atomic(manifestPath, manifestJson);

        string markdownContent = string.Join("\n", mdLines);
        WriteUtf8Atomic(markdownPath, markdownContent);

        string promptText = string.Join("\n", promptLines);
        if (copyPromptToClipboard)
        {
            _ = TryCopyTextToClipboard(promptText);
        }

        return new ExportedAIBundle(
            BundleDir: bundleDir,
            ManifestPath: manifestPath,
            MarkdownPath: markdownPath,
            PromptText: promptText,
            ItemCount: validItems.Count);
    }

    public static bool TryCopyTextToClipboard(string text)
    {
        if (string.IsNullOrEmpty(text))
        {
            return false;
        }

        bool WriteClipboard()
        {
            for (int attempt = 0; attempt < 3; attempt++)
            {
                try
                {
                    Clipboard.SetText(text);
                    return true;
                }
                catch (COMException) when (attempt < 2)
                {
                    Thread.Sleep(20);
                }
                catch
                {
                    return false;
                }
            }
            return false;
        }

        if (Thread.CurrentThread.GetApartmentState() == ApartmentState.STA)
        {
            return WriteClipboard();
        }

        var dispatcher = Application.Current?.Dispatcher;
        if (dispatcher is null || dispatcher.HasShutdownStarted)
        {
            return false;
        }

        return dispatcher.Invoke(WriteClipboard);
    }

    private static string GenerateUniqueDirectoryPath(string baseDir, string folderName)
    {
        string candidate = Path.Combine(baseDir, folderName);
        if (!Directory.Exists(candidate))
        {
            return candidate;
        }

        int suffix = 1;
        while (true)
        {
            string numbered = Path.Combine(baseDir, $"{folderName}_{suffix}");
            if (!Directory.Exists(numbered))
            {
                return numbered;
            }
            suffix++;
        }
    }

    private static void WriteUtf8Atomic(string targetPath, string content)
    {
        string tempPath = $"{targetPath}.tmp.{Guid.NewGuid():N}";
        File.WriteAllText(tempPath, content, Utf8NoBom);
        File.Move(tempPath, targetPath, overwrite: true);
    }

    private static string? NullIfWhiteSpace(string? value)
    {
        return string.IsNullOrWhiteSpace(value) ? null : value.Trim();
    }

    private sealed class ManifestRootDocument
    {
        [JsonPropertyName("generator")]
        public string Generator { get; init; } = "ControlForge";

        [JsonPropertyName("version")]
        public string Version { get; init; } = "0.4.0";

        [JsonPropertyName("created_at")]
        public string CreatedAt { get; init; } = string.Empty;

        [JsonPropertyName("bundle_dir")]
        public string BundleDir { get; init; } = string.Empty;

        [JsonPropertyName("items")]
        public List<ManifestItemEntry> Items { get; init; } = [];
    }

    private sealed class ManifestItemEntry
    {
        [JsonPropertyName("order")]
        public int Order { get; init; }

        [JsonPropertyName("kind")]
        public string Kind { get; init; } = string.Empty;

        [JsonPropertyName("label")]
        public string Label { get; init; } = string.Empty;

        [JsonPropertyName("file_name")]
        public string FileName { get; init; } = string.Empty;

        [JsonPropertyName("path")]
        public string Path { get; init; } = string.Empty;

        [JsonPropertyName("note")]
        public string Note { get; init; } = string.Empty;

        [JsonPropertyName("duration_secs")]
        public ulong? DurationSecs { get; init; }

        [JsonPropertyName("display_title")]
        public string? DisplayTitle { get; init; }

        [JsonPropertyName("category")]
        public string? Category { get; init; }

        [JsonPropertyName("content_date")]
        public string? ContentDate { get; init; }

        [JsonPropertyName("captured_at")]
        public string? CapturedAt { get; init; }

        [JsonPropertyName("app_name")]
        public string? AppName { get; init; }

        [JsonPropertyName("summary")]
        public string? Summary { get; init; }
    }
}
