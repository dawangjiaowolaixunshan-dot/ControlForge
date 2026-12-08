using System.Runtime.InteropServices;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace ControlForge.App.Bridge;

public static class NativeMethods
{
    private const string CoreDll = "controlforge_core";

    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)] public static extern void cf_init();
    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)] public static extern void cf_shutdown();
    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)] public static extern void cf_string_free(IntPtr ptr);
    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)] public static extern IntPtr cf_get_snapshot();
    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)] public static extern IntPtr cf_get_light_snapshot();
    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)] public static extern IntPtr cf_clear_history();

    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    public static extern IntPtr cf_register_capture_record(
        [MarshalAs(UnmanagedType.LPUTF8Str)] string kind, [MarshalAs(UnmanagedType.LPUTF8Str)] string mode,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string path, long durationSecs);

    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    public static extern IntPtr cf_remove_history_item([MarshalAs(UnmanagedType.LPUTF8Str)] string path, [MarshalAs(UnmanagedType.I1)] bool deleteFile);

    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    public static extern IntPtr cf_update_config([MarshalAs(UnmanagedType.LPUTF8Str)] string configJson);

    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    public static extern IntPtr cf_update_capture_metadata(
        [MarshalAs(UnmanagedType.LPUTF8Str)] string oldPath, [MarshalAs(UnmanagedType.LPUTF8Str)] string? newPath,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string? displayTitle, [MarshalAs(UnmanagedType.LPUTF8Str)] string? contentDate,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string? category, [MarshalAs(UnmanagedType.LPUTF8Str)] string? appName,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string? summary);

    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)] public static extern IntPtr cf_analyze_text_layout_json([MarshalAs(UnmanagedType.LPUTF8Str)] string inputJson);
    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)] public static extern IntPtr cf_analyze_video_frames_json([MarshalAs(UnmanagedType.LPUTF8Str)] string inputJson);
    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)] public static extern IntPtr cf_format_capture_filename_json([MarshalAs(UnmanagedType.LPUTF8Str)] string inputJson);
    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)] public static extern IntPtr cf_export_basket_json([MarshalAs(UnmanagedType.LPUTF8Str)] string inputJson);
    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)] public static extern IntPtr cf_batch_rename_json([MarshalAs(UnmanagedType.LPUTF8Str)] string inputJson);

    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)] public static extern IntPtr cf_search_history_json(byte[] queryJson);
    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)] public static extern IntPtr cf_get_basket_json();
    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)] public static extern IntPtr cf_save_basket_json(byte[] basketJson);
    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)] public static extern IntPtr cf_update_capture_metadata_json(byte[] payloadJson);
    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)] public static extern IntPtr cf_export_reimbursement_json(byte[] inputJson);
    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)] public static extern IntPtr cf_export_bug_report_json(byte[] inputJson);
    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)] public static extern int cf_run_mcp_stdio();
    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)] public static extern IntPtr cf_run_cli_json(byte[] argsJson);

    public static byte[] ToUtf8NullTerminated(string? text)
    {
        if (string.IsNullOrEmpty(text)) return [0];
        int len = Encoding.UTF8.GetByteCount(text);
        var buf = new byte[len + 1];
        _ = Encoding.UTF8.GetBytes(text, 0, text.Length, buf, 0);
        buf[len] = 0;
        return buf;
    }

    public static string CallRustJson(Func<IntPtr> nativeCall)
    {
        IntPtr ptr = IntPtr.Zero;
        try
        {
            ptr = nativeCall();
            return ptr == IntPtr.Zero
                ? "{\"ok\":false,\"message\":\"核心动态库返回空指针\"}"
                : (Marshal.PtrToStringUTF8(ptr) ?? "{\"ok\":false,\"message\":\"核心返回数据包含无效 UTF-8 编码\"}");
        }
        finally { if (ptr != IntPtr.Zero) cf_string_free(ptr); }
    }
}

public sealed class RustCoreBridge
{
    public static readonly JsonSerializerOptions JsonOptions = new()
    {
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping
    };

    public void Initialize() => NativeMethods.cf_init();
    public void Shutdown() => NativeMethods.cf_shutdown();

    public FullSnapshotResponse GetSnapshot() => Call(NativeMethods.cf_get_snapshot, m => new FullSnapshotResponse { Ok = false, Message = m });
    public LightSnapshotResponse GetLightSnapshot() => Call(NativeMethods.cf_get_light_snapshot, m => new LightSnapshotResponse { Ok = false, Message = m });
    public ConfigUpdateResponse UpdateConfig(AppConfig config) => CallJson(config, NativeMethods.cf_update_config, m => new ConfigUpdateResponse { Ok = false, Message = m });
    public ConfigUpdateResponse UpdateConfig(AppConfigPatch patch) => CallJson(patch, NativeMethods.cf_update_config, m => new ConfigUpdateResponse { Ok = false, Message = m });
    public BasicOperationResponse ClearHistory() => Call(NativeMethods.cf_clear_history, m => new BasicOperationResponse { Ok = false, Message = m });

    public RegisterCaptureResponse RegisterCaptureRecord(string kind, string mode, string path, long? durationSecs = null)
        => Call(() => NativeMethods.cf_register_capture_record(kind, mode, path, durationSecs ?? -1), m => new RegisterCaptureResponse { Ok = false, Message = m });

    public BasicOperationResponse RemoveHistoryItem(string path, bool deleteFile)
        => Call(() => NativeMethods.cf_remove_history_item(path, deleteFile), m => new BasicOperationResponse { Ok = false, Message = m });

    public UpdateMetadataResponse UpdateCaptureMetadata(string oldPath, string? newPath, string? displayTitle, string? contentDate, string? category, string? appName, string? summary)
        => Call(() => NativeMethods.cf_update_capture_metadata(oldPath, newPath, displayTitle, contentDate, category, appName, summary), m => new UpdateMetadataResponse { Ok = false, Message = m });

    public CaptureAnalysisResponse AnalyzeTextLayout(TextLayoutAnalysisRequest req) => CallJson(req, NativeMethods.cf_analyze_text_layout_json, m => new CaptureAnalysisResponse { Ok = false, Message = m });
    public CaptureAnalysisResponse AnalyzeVideoFrames(VideoFramesAnalysisRequest req) => CallJson(req, NativeMethods.cf_analyze_video_frames_json, m => new CaptureAnalysisResponse { Ok = false, Message = m });
    public FormatFilenameResponse FormatCaptureFilename(FormatFilenameRequest req) => CallJson(req, NativeMethods.cf_format_capture_filename_json, m => new FormatFilenameResponse { Ok = false, Message = m });
    public HistorySearchResponse SearchHistory(HistorySearchRequest req) => CallJson(req, NativeMethods.cf_search_history_json, m => new HistorySearchResponse { Ok = false, Message = m });
    public UpdateMetadataResponse UpdateCaptureMetadata(UpdateCaptureMetadataRequest req) => CallJson(req, NativeMethods.cf_update_capture_metadata_json, m => new UpdateMetadataResponse { Ok = false, Message = m });
    public BasicOperationResponse SavePersistedBasket(IReadOnlyList<BasketPersistItem> items) => CallJson(new { items }, NativeMethods.cf_save_basket_json, m => new BasicOperationResponse { Ok = false, Message = m });
    public ReimbursementExportResponse ExportReimbursementPack(object payload) => CallJson(payload, NativeMethods.cf_export_reimbursement_json, m => new ReimbursementExportResponse { Ok = false, Message = m });
    public BugReportExportResponse ExportBugReport(object payload) => CallJson(payload, NativeMethods.cf_export_bug_report_json, m => new BugReportExportResponse { Ok = false, Message = m });

    public BasketStateResponse LoadPersistedBasket()
    {
        string raw = NativeMethods.CallRustJson(NativeMethods.cf_get_basket_json);
        try
        {
            using var doc = JsonDocument.Parse(raw);
            if (doc.RootElement.ValueKind == JsonValueKind.Array)
            {
                var items = JsonSerializer.Deserialize<List<BasketPersistItem>>(raw, JsonOptions) ?? [];
                return new BasketStateResponse { Ok = true, Items = items };
            }
            return JsonSerializer.Deserialize<BasketStateResponse>(raw, JsonOptions)
                ?? new BasketStateResponse { Ok = false, Message = "核心返回的素材篮 JSON 为空对象" };
        }
        catch (Exception ex)
        {
            return new BasketStateResponse { Ok = false, Message = $"解析素材篮 JSON 失败: {ex.Message}" };
        }
    }

    public static string CallJsonEndpoint(object payload, Func<string, IntPtr> fn)
    {
        string json = JsonSerializer.Serialize(payload, JsonOptions);
        return NativeMethods.CallRustJson(() => fn(json));
    }

    public static string CallJsonEndpoint(object payload, Func<byte[], IntPtr> fn)
    {
        string json = JsonSerializer.Serialize(payload, JsonOptions);
        byte[] utf8 = NativeMethods.ToUtf8NullTerminated(json);
        return NativeMethods.CallRustJson(() => fn(utf8));
    }

    private static T CallJson<T>(object payload, Func<string, IntPtr> fn, Func<string, T> fallback)
        => Deserialize(CallJsonEndpoint(payload, fn), fallback);

    private static T CallJson<T>(object payload, Func<byte[], IntPtr> fn, Func<string, T> fallback)
        => Deserialize(CallJsonEndpoint(payload, fn), fallback);

    private static T Call<T>(Func<IntPtr> fn, Func<string, T> fallback)
        => Deserialize(NativeMethods.CallRustJson(fn), fallback);

    private static T Deserialize<T>(string raw, Func<string, T> fallback)
    {
        try { return JsonSerializer.Deserialize<T>(raw, JsonOptions) ?? fallback("核心返回的 JSON 为空对象"); }
        catch (Exception ex) { return fallback($"解析核心返回 JSON 失败: {ex.Message}"); }
    }
}
