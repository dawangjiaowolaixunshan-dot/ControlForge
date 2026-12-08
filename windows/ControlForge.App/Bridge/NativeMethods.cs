using System.Runtime.InteropServices;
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

    public static string CallJsonEndpoint(object payload, Func<string, IntPtr> fn)
    {
        string json = JsonSerializer.Serialize(payload, JsonOptions);
        return NativeMethods.CallRustJson(() => fn(json));
    }

    private static T CallJson<T>(object payload, Func<string, IntPtr> fn, Func<string, T> fallback)
        => Deserialize(CallJsonEndpoint(payload, fn), fallback);

    private static T Call<T>(Func<IntPtr> fn, Func<string, T> fallback)
        => Deserialize(NativeMethods.CallRustJson(fn), fallback);

    private static T Deserialize<T>(string raw, Func<string, T> fallback)
    {
        try { return JsonSerializer.Deserialize<T>(raw, JsonOptions) ?? fallback("核心返回的 JSON 为空对象"); }
        catch (Exception ex) { return fallback($"解析核心返回 JSON 失败: {ex.Message}"); }
    }
}
