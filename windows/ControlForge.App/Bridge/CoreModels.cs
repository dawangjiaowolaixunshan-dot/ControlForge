using System.IO;
using System.Text.Json.Serialization;

namespace ControlForge.App.Bridge;

public sealed record AppConfig
{
    [JsonPropertyName("screenshot_dir")] public string ScreenshotDir { get; init; } = string.Empty;
    [JsonPropertyName("recording_dir")] public string RecordingDir { get; init; } = string.Empty;
    [JsonPropertyName("auto_copy_screenshot")] public bool AutoCopyScreenshot { get; init; } = true;
    [JsonPropertyName("record_microphone")] public bool RecordMicrophone { get; init; }
    [JsonPropertyName("record_system_audio")] public bool RecordSystemAudio { get; init; }
    [JsonPropertyName("show_clicks_in_recording")] public bool ShowClicksInRecording { get; init; }
    [JsonPropertyName("auto_analyze_capture")] public bool AutoAnalyzeCapture { get; init; } = true;
    [JsonPropertyName("rename_analyzed_files")] public bool RenameAnalyzedFiles { get; init; } = true;
    [JsonPropertyName("naming_style")] public string NamingStyle { get; init; } = "date_first";
    [JsonPropertyName("recording_preset")] public string RecordingPreset { get; init; } = "balanced";
}

public sealed record AppConfigPatch
{
    [JsonPropertyName("screenshot_dir")] public string? ScreenshotDir { get; init; }
    [JsonPropertyName("recording_dir")] public string? RecordingDir { get; init; }
    [JsonPropertyName("auto_copy_screenshot")] public bool? AutoCopyScreenshot { get; init; }
    [JsonPropertyName("record_microphone")] public bool? RecordMicrophone { get; init; }
    [JsonPropertyName("record_system_audio")] public bool? RecordSystemAudio { get; init; }
    [JsonPropertyName("show_clicks_in_recording")] public bool? ShowClicksInRecording { get; init; }
    [JsonPropertyName("auto_analyze_capture")] public bool? AutoAnalyzeCapture { get; init; }
    [JsonPropertyName("rename_analyzed_files")] public bool? RenameAnalyzedFiles { get; init; }
    [JsonPropertyName("naming_style")] public string? NamingStyle { get; init; }
    [JsonPropertyName("recording_preset")] public string? RecordingPreset { get; init; }
}

public sealed record CaptureRecord
{
    [JsonPropertyName("id")] public string Id { get; init; } = string.Empty;
    [JsonPropertyName("kind")] public string Kind { get; init; } = "screenshot";
    [JsonPropertyName("mode")] public string Mode { get; init; } = "region";
    [JsonPropertyName("path")] public string Path { get; init; } = string.Empty;
    [JsonPropertyName("created_at_epoch")] public ulong CreatedAtEpoch { get; init; }
    [JsonPropertyName("size_bytes")] public ulong SizeBytes { get; init; }
    [JsonPropertyName("duration_secs")] public ulong? DurationSecs { get; init; }
    [JsonPropertyName("display_title")] public string? DisplayTitle { get; init; }
    [JsonPropertyName("content_date")] public string? ContentDate { get; init; }
    [JsonPropertyName("category")] public string? Category { get; init; }
    [JsonPropertyName("app_name")] public string? AppName { get; init; }
    [JsonPropertyName("summary")] public string? Summary { get; init; }
    [JsonPropertyName("ocr_text")] public string? OcrText { get; init; }
    [JsonPropertyName("amount_cents")] public long? AmountCents { get; init; }
    [JsonPropertyName("invoice_no")] public string? InvoiceNo { get; init; }
    [JsonPropertyName("sensitive_count")] public uint? SensitiveCount { get; init; }
    [JsonPropertyName("storyboard_path")] public string? StoryboardPath { get; init; }
    [JsonPropertyName("keyframe_timeline")] public string? KeyframeTimeline { get; init; }

    [JsonIgnore] public string FileName => string.IsNullOrWhiteSpace(Path) ? "未命名文件" : System.IO.Path.GetFileName(Path);
    [JsonIgnore] public string TitleOrFileName => !string.IsNullOrWhiteSpace(DisplayTitle) ? DisplayTitle! : FileName;
    [JsonIgnore] public string CategoryDisplay => string.IsNullOrWhiteSpace(Category) ? (Kind == "recording" ? "录屏" : "截屏") : Category!;
    [JsonIgnore] public string KindBadge => Kind == "recording" ? "录屏" : "截屏";
    [JsonIgnore] public bool HasContentDate => !string.IsNullOrWhiteSpace(ContentDate);
    [JsonIgnore] public bool IsInBasket { get; init; }
    [JsonIgnore] public string BasketActionLabel => IsInBasket ? "移出篮" : "+素材篮";
    [JsonIgnore] public string SearchableText => $"{FileName} {DisplayTitle} {Category} {AppName} {ContentDate} {Summary} {OcrText} {InvoiceNo}".ToLowerInvariant();

    [JsonIgnore]
    public bool IsImageRecord => string.Equals(Kind, "screenshot", StringComparison.OrdinalIgnoreCase)
        || (!string.IsNullOrWhiteSpace(Path) && System.IO.Path.GetExtension(Path).ToLowerInvariant() is ".png" or ".jpg" or ".jpeg" or ".bmp" or ".webp");

    [JsonIgnore]
    public string FormattedTime => CreatedAtEpoch == 0 ? "--:--" : DateTimeOffset.FromUnixTimeSeconds((long)CreatedAtEpoch).ToLocalTime().ToString("MM-dd HH:mm");

    [JsonIgnore]
    public string FormattedDetail
    {
        get
        {
            string size = SizeBytes >= 1024 * 1024 ? $"{SizeBytes / (1024.0 * 1024.0):F1} MB" : SizeBytes >= 1024 ? $"{SizeBytes / 1024.0:F0} KB" : $"{SizeBytes} B";
            if (DurationSecs is ulong secs && Kind == "recording")
            {
                var sp = TimeSpan.FromSeconds(secs);
                string dur = sp.TotalHours >= 1 ? $"{(int)sp.TotalHours:D2}:{sp.Minutes:D2}:{sp.Seconds:D2}" : $"{sp.Minutes:D2}:{sp.Seconds:D2}";
                return $"{FormattedTime} · {dur} · {size}";
            }
            return $"{FormattedTime} · {size}";
        }
    }
}

public sealed record CaptureRect
{
    [JsonPropertyName("x")] public int X { get; init; }
    [JsonPropertyName("y")] public int Y { get; init; }
    [JsonPropertyName("width")] public int Width { get; init; }
    [JsonPropertyName("height")] public int Height { get; init; }
}

public sealed record RecorderStateSnapshot
{
    [JsonPropertyName("phase")] public string Phase { get; init; } = "idle";
    [JsonPropertyName("mode")] public string Mode { get; init; } = string.Empty;
    [JsonPropertyName("output_path")] public string? OutputPath { get; init; }
    [JsonPropertyName("pid")] public uint? Pid { get; init; }
    [JsonPropertyName("elapsed_secs")] public ulong ElapsedSecs { get; init; }
    [JsonPropertyName("started_epoch")] public ulong? StartedEpoch { get; init; }
    [JsonPropertyName("with_mic")] public bool WithMic { get; init; }
    [JsonPropertyName("show_clicks")] public bool ShowClicks { get; init; }
    [JsonPropertyName("region")] public CaptureRect? Region { get; init; }
    [JsonPropertyName("last_error")] public string? LastError { get; init; }
    [JsonPropertyName("last_finished_path")] public string? LastFinishedPath { get; init; }
    [JsonPropertyName("external_capture_count")] public int ExternalCaptureCount { get; init; }
}

public sealed record WifiStatus
{
    [JsonPropertyName("available")] public bool Available { get; init; }
    [JsonPropertyName("device")] public string? Device { get; init; }
    [JsonPropertyName("powered_on")] public bool PoweredOn { get; init; }
    [JsonPropertyName("network_name")] public string? NetworkName { get; init; }
}

public sealed record BasicOperationResponse { [JsonPropertyName("ok")] public bool Ok { get; init; } [JsonPropertyName("message")] public string? Message { get; init; } }

public sealed record LightSnapshotResponse
{
    [JsonPropertyName("ok")] public bool Ok { get; init; }
    [JsonPropertyName("message")] public string? Message { get; init; }
    [JsonPropertyName("recorder")] public RecorderStateSnapshot? Recorder { get; init; }
    [JsonPropertyName("keep_awake")] public bool KeepAwake { get; init; }
    [JsonPropertyName("config")] public AppConfig? Config { get; init; }
    [JsonPropertyName("history")] public List<CaptureRecord>? History { get; init; }
}

public sealed record FullSnapshotResponse
{
    [JsonPropertyName("ok")] public bool Ok { get; init; }
    [JsonPropertyName("message")] public string? Message { get; init; }
    [JsonPropertyName("recorder")] public RecorderStateSnapshot? Recorder { get; init; }
    [JsonPropertyName("keep_awake")] public bool KeepAwake { get; init; }
    [JsonPropertyName("wifi")] public WifiStatus? Wifi { get; init; }
    [JsonPropertyName("dark_mode")] public bool DarkMode { get; init; }
    [JsonPropertyName("config")] public AppConfig? Config { get; init; }
    [JsonPropertyName("history")] public List<CaptureRecord>? History { get; init; }
}

public sealed record ConfigUpdateResponse { [JsonPropertyName("ok")] public bool Ok { get; init; } [JsonPropertyName("message")] public string? Message { get; init; } [JsonPropertyName("config")] public AppConfig? Config { get; init; } }
public sealed record RegisterCaptureResponse { [JsonPropertyName("ok")] public bool Ok { get; init; } [JsonPropertyName("message")] public string? Message { get; init; } [JsonPropertyName("path")] public string? Path { get; init; } [JsonPropertyName("size_bytes")] public ulong SizeBytes { get; init; } }
public sealed record UpdateMetadataResponse { [JsonPropertyName("ok")] public bool Ok { get; init; } [JsonPropertyName("message")] public string? Message { get; init; } [JsonPropertyName("updated")] public bool Updated { get; init; } [JsonPropertyName("path")] public string? Path { get; init; } }

public sealed record CaptureContextInput { [JsonPropertyName("app_name")] public string? AppName { get; init; } [JsonPropertyName("window_title")] public string? WindowTitle { get; init; } }
public sealed record ImageStatsInput { [JsonPropertyName("width")] public int? Width { get; init; } [JsonPropertyName("height")] public int? Height { get; init; } [JsonPropertyName("grayscale_stddev")] public double? GrayscaleStddev { get; init; } }
public sealed record BarcodeBoxInput { [JsonPropertyName("w")] public double W { get; init; } [JsonPropertyName("h")] public double H { get; init; } [JsonPropertyName("confidence")] public double Confidence { get; init; } = 1.0; }
public sealed record OcrBlockInput { [JsonPropertyName("text")] public string Text { get; init; } = string.Empty; [JsonPropertyName("x")] public double X { get; init; } [JsonPropertyName("y")] public double Y { get; init; } [JsonPropertyName("w")] public double W { get; init; } [JsonPropertyName("h")] public double H { get; init; } [JsonPropertyName("confidence")] public double Confidence { get; init; } = 1.0; }

public sealed record TextLayoutAnalysisRequest
{
    [JsonPropertyName("source_kind")] public string? SourceKind { get; init; }
    [JsonPropertyName("mode_hint")] public string? ModeHint { get; init; }
    [JsonPropertyName("original_filename")] public string OriginalFilename { get; init; } = string.Empty;
    [JsonPropertyName("captured_epoch")] public ulong? CapturedEpoch { get; init; }
    [JsonPropertyName("tz_offset_secs")] public int? TzOffsetSecs { get; init; }
    [JsonPropertyName("naming_style")] public string? NamingStyle { get; init; }
    [JsonPropertyName("context")] public CaptureContextInput? Context { get; init; }
    [JsonPropertyName("spoken_note")] public string? SpokenNote { get; init; }
    [JsonPropertyName("image_stats")] public ImageStatsInput? ImageStats { get; init; }
    [JsonPropertyName("has_qr_code")] public bool? HasQrCode { get; init; }
    [JsonPropertyName("barcodes")] public List<BarcodeBoxInput>? Barcodes { get; init; }
    [JsonPropertyName("blocks")] public List<OcrBlockInput> Blocks { get; init; } = [];
}

public sealed record VideoFrameInput
{
    [JsonPropertyName("weight")] public double Weight { get; init; } = 1.0;
    [JsonPropertyName("blocks")] public List<OcrBlockInput> Blocks { get; init; } = [];
    [JsonPropertyName("barcodes")] public List<BarcodeBoxInput>? Barcodes { get; init; }
    [JsonPropertyName("has_qr_code")] public bool? HasQrCode { get; init; }
    [JsonPropertyName("image_stats")] public ImageStatsInput? ImageStats { get; init; }
}

public sealed record VideoFramesAnalysisRequest
{
    [JsonPropertyName("source_kind")] public string? SourceKind { get; init; }
    [JsonPropertyName("mode_hint")] public string? ModeHint { get; init; }
    [JsonPropertyName("original_filename")] public string OriginalFilename { get; init; } = string.Empty;
    [JsonPropertyName("captured_epoch")] public ulong? CapturedEpoch { get; init; }
    [JsonPropertyName("tz_offset_secs")] public int? TzOffsetSecs { get; init; }
    [JsonPropertyName("naming_style")] public string? NamingStyle { get; init; }
    [JsonPropertyName("context")] public CaptureContextInput? Context { get; init; }
    [JsonPropertyName("frames")] public List<VideoFrameInput> Frames { get; init; } = [];
}

public sealed record SensitiveBox
{
    [JsonPropertyName("kind")] public string Kind { get; init; } = string.Empty;
    [JsonPropertyName("label")] public string Label { get; init; } = string.Empty;
    [JsonPropertyName("masked_preview")] public string MaskedPreview { get; init; } = string.Empty;
    [JsonPropertyName("x")] public double X { get; init; }
    [JsonPropertyName("y")] public double Y { get; init; }
    [JsonPropertyName("w")] public double W { get; init; }
    [JsonPropertyName("h")] public double H { get; init; }
    [JsonPropertyName("block_index")] public int? BlockIndex { get; init; }
    [JsonPropertyName("char_start")] public int? CharStart { get; init; }
    [JsonPropertyName("char_end")] public int? CharEnd { get; init; }
}

public sealed record CaptureAnalysisResponse
{
    [JsonPropertyName("ok")] public bool Ok { get; init; }
    [JsonPropertyName("message")] public string? Message { get; init; }
    [JsonPropertyName("category")] public string? Category { get; init; }
    [JsonPropertyName("display_title")] public string? DisplayTitle { get; init; }
    [JsonPropertyName("content_date")] public string? ContentDate { get; init; }
    [JsonPropertyName("app_name")] public string? AppName { get; init; }
    [JsonPropertyName("window_title")] public string? WindowTitle { get; init; }
    [JsonPropertyName("summary")] public string? Summary { get; init; }
    [JsonPropertyName("confidence")] public double Confidence { get; init; }
    [JsonPropertyName("should_rename")] public bool ShouldRename { get; init; }
    [JsonPropertyName("suggested_filename")] public string? SuggestedFilename { get; init; }
    [JsonPropertyName("sensitive_boxes")] public List<SensitiveBox>? SensitiveBoxes { get; init; }
    [JsonPropertyName("ocr_text")] public string? OcrText { get; init; }
    [JsonPropertyName("amount_cents")] public long? AmountCents { get; init; }
    [JsonPropertyName("invoice_no")] public string? InvoiceNo { get; init; }
}

public sealed record FormatAnalysisInput
{
    [JsonPropertyName("display_title")] public string? DisplayTitle { get; init; }
    [JsonPropertyName("category")] public string? Category { get; init; }
    [JsonPropertyName("content_date")] public string? ContentDate { get; init; }
    [JsonPropertyName("confidence")] public double Confidence { get; init; } = 1.0;
    [JsonPropertyName("should_rename")] public bool? ShouldRename { get; init; }
}

public sealed record FormatFilenameRequest
{
    [JsonPropertyName("original_filename")] public string OriginalFilename { get; init; } = string.Empty;
    [JsonPropertyName("naming_style")] public string NamingStyle { get; init; } = "date_first";
    [JsonPropertyName("source_kind")] public string? SourceKind { get; init; }
    [JsonPropertyName("mode_hint")] public string? ModeHint { get; init; }
    [JsonPropertyName("captured_epoch")] public ulong? CapturedEpoch { get; init; }
    [JsonPropertyName("tz_offset_secs")] public int? TzOffsetSecs { get; init; }
    [JsonPropertyName("analysis")] public FormatAnalysisInput Analysis { get; init; } = new();
}

public sealed record FormatFilenameResponse
{
    [JsonPropertyName("ok")] public bool Ok { get; init; }
    [JsonPropertyName("message")] public string? Message { get; init; }
    [JsonPropertyName("should_rename")] public bool ShouldRename { get; init; }
    [JsonPropertyName("suggested_filename")] public string? SuggestedFilename { get; init; }
}

public sealed record UpdateCaptureMetadataRequest
{
    [JsonPropertyName("old_path")] public string OldPath { get; init; } = string.Empty;
    [JsonPropertyName("new_path")] public string? NewPath { get; init; }
    [JsonPropertyName("display_title")] public string? DisplayTitle { get; init; }
    [JsonPropertyName("content_date")] public string? ContentDate { get; init; }
    [JsonPropertyName("category")] public string? Category { get; init; }
    [JsonPropertyName("app_name")] public string? AppName { get; init; }
    [JsonPropertyName("summary")] public string? Summary { get; init; }
    [JsonPropertyName("ocr_text")] public string? OcrText { get; init; }
    [JsonPropertyName("amount_cents")] public long? AmountCents { get; init; }
    [JsonPropertyName("invoice_no")] public string? InvoiceNo { get; init; }
    [JsonPropertyName("sensitive_count")] public uint? SensitiveCount { get; init; }
    [JsonPropertyName("storyboard_path")] public string? StoryboardPath { get; init; }
    [JsonPropertyName("keyframe_timeline")] public string? KeyframeTimeline { get; init; }
}

public sealed record HistorySearchRequest
{
    [JsonPropertyName("query")] public string? Query { get; init; }
    [JsonPropertyName("category")] public string? Category { get; init; }
    [JsonPropertyName("kind")] public string? Kind { get; init; }
    [JsonPropertyName("date_from")] public string? DateFrom { get; init; }
    [JsonPropertyName("date_to")] public string? DateTo { get; init; }
    [JsonPropertyName("limit")] public int? Limit { get; init; }
}

public sealed record HistorySearchResponse
{
    [JsonPropertyName("ok")] public bool Ok { get; init; }
    [JsonPropertyName("message")] public string? Message { get; init; }
    [JsonPropertyName("total_indexed")] public int TotalIndexed { get; init; }
    [JsonPropertyName("matched_count")] public int MatchedCount { get; init; }
    [JsonPropertyName("invoice_count")] public int InvoiceCount { get; init; }
    [JsonPropertyName("total_amount_cents")] public long TotalAmountCents { get; init; }
    [JsonPropertyName("duplicate_invoice_count")] public int DuplicateInvoiceCount { get; init; }
    [JsonPropertyName("items")] public List<CaptureRecord>? Items { get; init; }
}

public sealed record BasketPersistItem
{
    [JsonPropertyName("id")] public string Id { get; init; } = string.Empty;
    [JsonPropertyName("source_path")] public string SourcePath { get; init; } = string.Empty;
    [JsonPropertyName("kind")] public string Kind { get; init; } = "screenshot";
    [JsonPropertyName("note")] public string Note { get; init; } = string.Empty;
    [JsonPropertyName("duration_secs")] public ulong? DurationSecs { get; init; }
    [JsonPropertyName("display_title")] public string? DisplayTitle { get; init; }
    [JsonPropertyName("category")] public string? Category { get; init; }
    [JsonPropertyName("content_date")] public string? ContentDate { get; init; }
    [JsonPropertyName("captured_at")] public string? CapturedAt { get; init; }
    [JsonPropertyName("app_name")] public string? AppName { get; init; }
    [JsonPropertyName("summary")] public string? Summary { get; init; }
}

public sealed record BasketStateResponse
{
    [JsonPropertyName("ok")] public bool Ok { get; init; }
    [JsonPropertyName("message")] public string? Message { get; init; }
    [JsonPropertyName("items")] public List<BasketPersistItem>? Items { get; init; }
}

public sealed record ReimbursementExportResponse
{
    [JsonPropertyName("ok")] public bool Ok { get; init; }
    [JsonPropertyName("message")] public string? Message { get; init; }
    [JsonPropertyName("output_dir")] public string? OutputDir { get; init; }
    [JsonPropertyName("csv_path")] public string? CsvPath { get; init; }
    [JsonPropertyName("markdown_path")] public string? MarkdownPath { get; init; }
    [JsonPropertyName("manifest_path")] public string? ManifestPath { get; init; }
    [JsonPropertyName("invoice_count")] public int InvoiceCount { get; init; }
    [JsonPropertyName("total_amount_cents")] public long TotalAmountCents { get; init; }
    [JsonPropertyName("duplicate_invoice_count")] public int DuplicateInvoiceCount { get; init; }
}

public sealed record BugReportExportResponse
{
    [JsonPropertyName("ok")] public bool Ok { get; init; }
    [JsonPropertyName("message")] public string? Message { get; init; }
    [JsonPropertyName("bundle_dir")] public string? BundleDir { get; init; }
    [JsonPropertyName("markdown_path")] public string? MarkdownPath { get; init; }
    [JsonPropertyName("manifest_path")] public string? ManifestPath { get; init; }
    [JsonPropertyName("prompt_text")] public string? PromptText { get; init; }
    [JsonPropertyName("item_count")] public int ItemCount { get; init; }
}
