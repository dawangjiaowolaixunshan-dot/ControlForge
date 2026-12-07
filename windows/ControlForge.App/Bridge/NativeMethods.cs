using System.Runtime.InteropServices;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace ControlForge.App.Bridge;

/// <summary>
/// controlforge_core.dll 的原生 C ABI P/Invoke 声明与 UTF-8 安全封送工具。
/// </summary>
public static class NativeMethods
{
    private const string CoreDll = "controlforge_core";

    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    public static extern void cf_init();

    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    public static extern void cf_shutdown();

    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    public static extern void cf_string_free(IntPtr ptr);

    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    public static extern IntPtr cf_get_snapshot();

    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    public static extern IntPtr cf_get_light_snapshot();

    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    public static extern IntPtr cf_register_capture_record(
        [MarshalAs(UnmanagedType.LPUTF8Str)] string kind,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string mode,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string path,
        long durationSecs);

    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    public static extern IntPtr cf_update_config(
        [MarshalAs(UnmanagedType.LPUTF8Str)] string configJson);

    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    public static extern IntPtr cf_clear_history();

    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    public static extern IntPtr cf_update_capture_metadata(
        [MarshalAs(UnmanagedType.LPUTF8Str)] string oldPath,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string? newPath,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string? displayTitle,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string? contentDate,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string? category,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string? appName,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string? summary);

    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    public static extern IntPtr cf_analyze_text_layout_json(
        [MarshalAs(UnmanagedType.LPUTF8Str)] string inputJson);

    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    public static extern IntPtr cf_analyze_video_frames_json(
        [MarshalAs(UnmanagedType.LPUTF8Str)] string inputJson);

    [DllImport(CoreDll, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    public static extern IntPtr cf_format_capture_filename_json(
        [MarshalAs(UnmanagedType.LPUTF8Str)] string inputJson);

    /// <summary>
    /// 安全执行返回 Rust 堆分配 UTF-8 JSON 字符串的原生调用，并在 finally 中无条件交由 cf_string_free 释放。
    /// </summary>
    public static string CallRustJson(Func<IntPtr> nativeCall)
    {
        IntPtr ptr = IntPtr.Zero;
        try
        {
            ptr = nativeCall();
            if (ptr == IntPtr.Zero)
            {
                return "{\"ok\":false,\"message\":\"核心动态库返回空指针\"}";
            }

            return Marshal.PtrToStringUTF8(ptr)
                ?? "{\"ok\":false,\"message\":\"核心返回数据包含无效 UTF-8 编码\"}";
        }
        finally
        {
            if (ptr != IntPtr.Zero)
            {
                cf_string_free(ptr);
            }
        }
    }
}

/// <summary>
/// 强类型 Rust 核心桥接包装类，负责序列化请求、异常包装与中文 UTF-8 往返。
/// </summary>
public sealed class RustCoreBridge
{
    public static readonly JsonSerializerOptions JsonOptions = new()
    {
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping
    };

    public void Initialize() => NativeMethods.cf_init();

    public void Shutdown() => NativeMethods.cf_shutdown();

    public FullSnapshotResponse GetSnapshot()
    {
        string raw = NativeMethods.CallRustJson(NativeMethods.cf_get_snapshot);
        return DeserializeOrFallback(raw, msg => new FullSnapshotResponse { Ok = false, Message = msg });
    }

    public LightSnapshotResponse GetLightSnapshot()
    {
        string raw = NativeMethods.CallRustJson(NativeMethods.cf_get_light_snapshot);
        return DeserializeOrFallback(raw, msg => new LightSnapshotResponse { Ok = false, Message = msg });
    }

    public ConfigUpdateResponse UpdateConfig(AppConfig config)
    {
        string json = JsonSerializer.Serialize(config, JsonOptions);
        string raw = NativeMethods.CallRustJson(() => NativeMethods.cf_update_config(json));
        return DeserializeOrFallback(raw, msg => new ConfigUpdateResponse { Ok = false, Message = msg });
    }

    public ConfigUpdateResponse UpdateConfig(AppConfigPatch patch)
    {
        string json = JsonSerializer.Serialize(patch, JsonOptions);
        string raw = NativeMethods.CallRustJson(() => NativeMethods.cf_update_config(json));
        return DeserializeOrFallback(raw, msg => new ConfigUpdateResponse { Ok = false, Message = msg });
    }

    public RegisterCaptureResponse RegisterCaptureRecord(
        string kind,
        string mode,
        string path,
        long? durationSecs = null)
    {
        long durationParam = durationSecs ?? -1;
        string raw = NativeMethods.CallRustJson(() =>
            NativeMethods.cf_register_capture_record(kind, mode, path, durationParam));
        return DeserializeOrFallback(raw, msg => new RegisterCaptureResponse { Ok = false, Message = msg });
    }

    public BasicOperationResponse ClearHistory()
    {
        string raw = NativeMethods.CallRustJson(NativeMethods.cf_clear_history);
        return DeserializeOrFallback(raw, msg => new BasicOperationResponse { Ok = false, Message = msg });
    }

    public UpdateMetadataResponse UpdateCaptureMetadata(
        string oldPath,
        string? newPath,
        string? displayTitle,
        string? contentDate,
        string? category,
        string? appName,
        string? summary)
    {
        string raw = NativeMethods.CallRustJson(() =>
            NativeMethods.cf_update_capture_metadata(
                oldPath,
                newPath,
                displayTitle,
                contentDate,
                category,
                appName,
                summary));
        return DeserializeOrFallback(raw, msg => new UpdateMetadataResponse { Ok = false, Message = msg });
    }

    public CaptureAnalysisResponse AnalyzeTextLayout(TextLayoutAnalysisRequest request)
    {
        string json = JsonSerializer.Serialize(request, JsonOptions);
        string raw = NativeMethods.CallRustJson(() => NativeMethods.cf_analyze_text_layout_json(json));
        return DeserializeOrFallback(raw, msg => new CaptureAnalysisResponse { Ok = false, Message = msg });
    }

    public CaptureAnalysisResponse AnalyzeVideoFrames(VideoFramesAnalysisRequest request)
    {
        string json = JsonSerializer.Serialize(request, JsonOptions);
        string raw = NativeMethods.CallRustJson(() => NativeMethods.cf_analyze_video_frames_json(json));
        return DeserializeOrFallback(raw, msg => new CaptureAnalysisResponse { Ok = false, Message = msg });
    }

    public FormatFilenameResponse FormatCaptureFilename(FormatFilenameRequest request)
    {
        string json = JsonSerializer.Serialize(request, JsonOptions);
        string raw = NativeMethods.CallRustJson(() => NativeMethods.cf_format_capture_filename_json(json));
        return DeserializeOrFallback(raw, msg => new FormatFilenameResponse { Ok = false, Message = msg });
    }

    private static T DeserializeOrFallback<T>(string rawJson, Func<string, T> fallbackFactory)
    {
        try
        {
            T? parsed = JsonSerializer.Deserialize<T>(rawJson, JsonOptions);
            if (parsed is not null)
            {
                return parsed;
            }
            return fallbackFactory("核心返回的 JSON 为空对象");
        }
        catch (Exception ex)
        {
            return fallbackFactory($"解析核心返回 JSON 失败: {ex.Message}");
        }
    }
}
