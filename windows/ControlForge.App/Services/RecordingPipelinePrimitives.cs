using System.Buffers.Binary;

namespace ControlForge.App.Services;

/// <summary>
/// 防卡死录屏四态状态机枚举。
/// </summary>
public enum RecordingPhase
{
    Idle = 0,
    Recording = 1,
    Stopping = 2,
    Error = 3
}

/// <summary>
/// 录屏几何尺寸与对齐纯函数工具。
/// </summary>
public static class RecordingGeometry
{
    public const int MinRecordingWidth = 16;
    public const int MinRecordingHeight = 16;

    /// <summary>
    /// 将选区矩形先钳制到有效屏幕范围，再将宽高向下对齐为偶数；
    /// 若对齐后任一维度低于 16 像素或与屏幕范围无交集，则返回 PixelRect.Empty 予以拦截。
    /// </summary>
    public static PixelRect AlignEvenSize(PixelRect rect, PixelRect bounds)
    {
        if (rect.IsEmpty || bounds.IsEmpty)
        {
            return PixelRect.Empty;
        }

        PixelRect clamped = rect.ClampTo(bounds);
        if (clamped.IsEmpty)
        {
            return PixelRect.Empty;
        }

        int evenWidth = clamped.Width & ~1;
        int evenHeight = clamped.Height & ~1;
        if (evenWidth < MinRecordingWidth || evenHeight < MinRecordingHeight)
        {
            return PixelRect.Empty;
        }

        return new PixelRect(clamped.Left, clamped.Top, evenWidth, evenHeight);
    }
}

/// <summary>
/// 基于单调时钟 ticks 与频率换算相对首帧的 100ns（HNS）时间戳，保证严格单调递增不倒退。
/// </summary>
public sealed class RecordingTimeline
{
    public const long HnsPerSecond = 10_000_000L;

    private readonly object _sync = new();
    private bool _isAnchored;
    private long _anchorTicks;
    private long? _lastTimestampHns;

    public RecordingTimeline(long frequency)
    {
        if (frequency <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(frequency), "单调时钟频率必须大于 0");
        }

        Frequency = frequency;
    }

    public RecordingTimeline(long frequency, long anchorTicks)
        : this(frequency)
    {
        _isAnchored = true;
        _anchorTicks = anchorTicks;
    }

    public long Frequency { get; }

    public bool IsAnchored
    {
        get
        {
            lock (_sync)
            {
                return _isAnchored;
            }
        }
    }

    public long AnchorTicks
    {
        get
        {
            lock (_sync)
            {
                return _anchorTicks;
            }
        }
    }

    public void Reset()
    {
        lock (_sync)
        {
            _isAnchored = false;
            _anchorTicks = 0;
            _lastTimestampHns = null;
        }
    }

    public void Reset(long anchorTicks)
    {
        lock (_sync)
        {
            _isAnchored = true;
            _anchorTicks = anchorTicks;
            _lastTimestampHns = null;
        }
    }

    /// <summary>
    /// 换算当前 ticks 对应的 100ns 相对时间戳：首次调用（未预锚定时）首帧归零，后续严格递增不倒退。
    /// </summary>
    public long NextTimestampHns(long currentTicks)
    {
        lock (_sync)
        {
            if (!_isAnchored)
            {
                _isAnchored = true;
                _anchorTicks = currentTicks;
                _lastTimestampHns = 0;
                return 0;
            }

            long deltaTicks = currentTicks > _anchorTicks ? currentTicks - _anchorTicks : 0L;
            long rawHns = (long)(((Int128)deltaTicks * HnsPerSecond) / Frequency);

            if (_lastTimestampHns is long last && rawHns <= last)
            {
                rawHns = last + 1;
            }

            _lastTimestampHns = rawHns;
            return rawHns;
        }
    }

    public double ElapsedSeconds(long currentTicks)
    {
        lock (_sync)
        {
            if (!_isAnchored)
            {
                return 0.0;
            }

            long deltaTicks = currentTicks > _anchorTicks ? currentTicks - _anchorTicks : 0L;
            return (double)deltaTicks / Frequency;
        }
    }
}

/// <summary>
/// 输入音频 PCM 格式描述。
/// </summary>
public readonly record struct AudioPcmFormat(
    int SampleRate,
    int Channels,
    int BitsPerSample,
    bool IsFloat)
{
    public bool IsValid =>
        SampleRate > 0 &&
        Channels >= 1 &&
        ((IsFloat && BitsPerSample == 32) ||
         (!IsFloat && (BitsPerSample == 16 || BitsPerSample == 24 || BitsPerSample == 32)));

    public int BytesPerSample => BitsPerSample / 8;

    public int BlockAlign => Channels * BytesPerSample;
}

/// <summary>
/// 纯托管音频重采样与双路实时混音器：
/// 将任意输入 PCM 线性重采样并规整为 48000 Hz / 立体声 / 16-bit PCM，支持软限幅防削波与静默静音帧生成。
/// </summary>
public static class AudioPcmMixer
{
    public const int TargetSampleRate = 48000;
    public const int TargetChannels = 2;
    public const int TargetBitsPerSample = 16;
    public const int TargetBytesPerFrame = TargetChannels * (TargetBitsPerSample / 8);

    public static int EstimateResampledFrameCount(int inputFrames, int inputSampleRate)
    {
        if (inputFrames <= 0 || inputSampleRate <= 0)
        {
            return 0;
        }

        if (inputSampleRate == TargetSampleRate)
        {
            return inputFrames;
        }

        return Math.Max(1, (int)Math.Round(inputFrames * (double)TargetSampleRate / inputSampleRate));
    }

    /// <summary>
    /// 生成指定毫秒数的 48000 Hz / 立体声 / 16-bit 静音帧字节数组（如 20ms -> 3840 字节）。
    /// </summary>
    public static byte[] CreateSilenceFrameBytes(int durationMs)
    {
        if (durationMs <= 0)
        {
            return [];
        }

        int frames = (int)Math.Round(TargetSampleRate * (durationMs / 1000.0));
        return frames > 0 ? new byte[frames * TargetBytesPerFrame] : [];
    }

    /// <summary>
    /// 平滑膝点软限幅器：|x| &lt;= 0.8 无损直通，超出部分向 ±1.0 平滑压缩，杜绝多路叠加溢出回绕爆音。
    /// </summary>
    public static float SoftLimitSample(float value)
    {
        if (float.IsNaN(value))
        {
            return 0f;
        }

        if (float.IsInfinity(value))
        {
            return value > 0f ? 1f : -1f;
        }

        float abs = MathF.Abs(value);
        const float knee = 0.8f;
        if (abs <= knee)
        {
            return value;
        }

        float compressed = knee + (1f - knee) * MathF.Tanh((abs - knee) / (1f - knee));
        return MathF.CopySign(Math.Min(1f, compressed), value);
    }

    /// <summary>
    /// 将任意声道/采样率/位深的输入 PCM 转换为 48000 Hz / 立体声 / 16-bit 小端 PCM。
    /// </summary>
    public static byte[] ConvertToStereo48kPcm16(ReadOnlySpan<byte> inputBytes, AudioPcmFormat format)
    {
        if (!format.IsValid)
        {
            throw new ArgumentException("不支持的输入 PCM 格式参数", nameof(format));
        }

        int blockAlign = format.BlockAlign;
        int inputFrames = inputBytes.Length / blockAlign;
        if (inputFrames <= 0)
        {
            return [];
        }

        var srcLeft = new float[inputFrames];
        var srcRight = new float[inputFrames];
        int bytesPerSample = format.BytesPerSample;
        int channels = format.Channels;

        for (int frame = 0; frame < inputFrames; frame++)
        {
            int frameOffset = frame * blockAlign;
            float ch0 = ReadNormalizedSample(inputBytes.Slice(frameOffset, bytesPerSample), format);

            if (channels == 1)
            {
                srcLeft[frame] = ch0;
                srcRight[frame] = ch0;
            }
            else if (channels == 2)
            {
                float ch1 = ReadNormalizedSample(inputBytes.Slice(frameOffset + bytesPerSample, bytesPerSample), format);
                srcLeft[frame] = ch0;
                srcRight[frame] = ch1;
            }
            else
            {
                float ch1 = ReadNormalizedSample(inputBytes.Slice(frameOffset + bytesPerSample, bytesPerSample), format);
                float center = ReadNormalizedSample(inputBytes.Slice(frameOffset + 2 * bytesPerSample, bytesPerSample), format);
                float left = ch0 + 0.70710677f * center;
                float right = ch1 + 0.70710677f * center;

                if (channels >= 6)
                {
                    float ls = ReadNormalizedSample(inputBytes.Slice(frameOffset + 4 * bytesPerSample, bytesPerSample), format);
                    float rs = ReadNormalizedSample(inputBytes.Slice(frameOffset + 5 * bytesPerSample, bytesPerSample), format);
                    left += 0.5f * ls;
                    right += 0.5f * rs;
                }

                srcLeft[frame] = SoftLimitSample(left);
                srcRight[frame] = SoftLimitSample(right);
            }
        }

        int outputFrames = EstimateResampledFrameCount(inputFrames, format.SampleRate);
        var output = new byte[outputFrames * TargetBytesPerFrame];

        if (format.SampleRate == TargetSampleRate)
        {
            for (int i = 0; i < outputFrames; i++)
            {
                WriteStereoInt16Frame(output, i, srcLeft[i], srcRight[i]);
            }

            return output;
        }

        double step = (double)format.SampleRate / TargetSampleRate;
        int lastSrcIndex = inputFrames - 1;

        for (int i = 0; i < outputFrames; i++)
        {
            double srcPos = i * step;
            int idx0 = (int)srcPos;
            float l;
            float r;

            if (idx0 >= lastSrcIndex)
            {
                l = srcLeft[lastSrcIndex];
                r = srcRight[lastSrcIndex];
            }
            else
            {
                float frac = (float)(srcPos - idx0);
                int idx1 = idx0 + 1;
                l = srcLeft[idx0] + (srcLeft[idx1] - srcLeft[idx0]) * frac;
                r = srcRight[idx0] + (srcRight[idx1] - srcRight[idx0]) * frac;
            }

            WriteStereoInt16Frame(output, i, l, r);
        }

        return output;
    }

    /// <summary>
    /// 将两路已规整为 48000 Hz / 立体声 / 16-bit 的 PCM 流进行软限幅实时混音。
    /// </summary>
    public static byte[] MixToStereo48kPcm16(
        ReadOnlySpan<byte> primaryPcm48kStereo16,
        ReadOnlySpan<byte> secondaryPcm48kStereo16)
    {
        int primaryFrames = primaryPcm48kStereo16.Length / TargetBytesPerFrame;
        int secondaryFrames = secondaryPcm48kStereo16.Length / TargetBytesPerFrame;
        int outputFrames = Math.Max(primaryFrames, secondaryFrames);
        if (outputFrames <= 0)
        {
            return [];
        }

        int primarySamples = primaryFrames * TargetChannels;
        int secondarySamples = secondaryFrames * TargetChannels;
        int totalSamples = outputFrames * TargetChannels;
        var mixed = new byte[outputFrames * TargetBytesPerFrame];

        for (int s = 0; s < totalSamples; s++)
        {
            int byteIdx = s * 2;
            float a = s < primarySamples
                ? BinaryPrimitives.ReadInt16LittleEndian(primaryPcm48kStereo16.Slice(byteIdx, 2)) / 32768f
                : 0f;
            float b = s < secondarySamples
                ? BinaryPrimitives.ReadInt16LittleEndian(secondaryPcm48kStereo16.Slice(byteIdx, 2)) / 32768f
                : 0f;

            float limited = SoftLimitSample(a + b);
            short pcm = FloatToInt16(limited);
            BinaryPrimitives.WriteInt16LittleEndian(mixed.AsSpan(byteIdx, 2), pcm);
        }

        return mixed;
    }

    /// <summary>
    /// 一站式将系统内录流与麦克风流分别重采样并混音为 48000 Hz / 立体声 / 16-bit PCM。
    /// </summary>
    public static byte[] ResampleAndMix(
        ReadOnlySpan<byte> systemBytes,
        AudioPcmFormat? systemFormat,
        ReadOnlySpan<byte> micBytes,
        AudioPcmFormat? micFormat)
    {
        byte[] sys48k = (!systemBytes.IsEmpty && systemFormat is AudioPcmFormat sf && sf.IsValid)
            ? ConvertToStereo48kPcm16(systemBytes, sf)
            : [];
        byte[] mic48k = (!micBytes.IsEmpty && micFormat is AudioPcmFormat mf && mf.IsValid)
            ? ConvertToStereo48kPcm16(micBytes, mf)
            : [];

        if (sys48k.Length == 0)
        {
            return mic48k;
        }

        if (mic48k.Length == 0)
        {
            return sys48k;
        }

        return MixToStereo48kPcm16(sys48k, mic48k);
    }

    private static float ReadNormalizedSample(ReadOnlySpan<byte> sampleBytes, AudioPcmFormat format)
    {
        if (format.IsFloat)
        {
            float val = BinaryPrimitives.ReadSingleLittleEndian(sampleBytes);
            if (float.IsNaN(val))
            {
                return 0f;
            }
            if (float.IsInfinity(val))
            {
                return val > 0f ? 1f : -1f;
            }
            return val;
        }

        return format.BitsPerSample switch
        {
            16 => BinaryPrimitives.ReadInt16LittleEndian(sampleBytes) / 32768f,
            24 => (sampleBytes[0] | (sampleBytes[1] << 8) | ((sbyte)sampleBytes[2] << 16)) / 8388608f,
            32 => BinaryPrimitives.ReadInt32LittleEndian(sampleBytes) / 2147483648f,
            _ => 0f
        };
    }

    private static void WriteStereoInt16Frame(byte[] destination, int frameIndex, float left, float right)
    {
        int offset = frameIndex * TargetBytesPerFrame;
        short lSample = FloatToInt16(SoftLimitSample(left));
        short rSample = FloatToInt16(SoftLimitSample(right));
        BinaryPrimitives.WriteInt16LittleEndian(destination.AsSpan(offset, 2), lSample);
        BinaryPrimitives.WriteInt16LittleEndian(destination.AsSpan(offset + 2, 2), rSample);
    }

    private static short FloatToInt16(float value)
    {
        int scaled = (int)MathF.Round(value * 32767f);
        return (short)Math.Clamp(scaled, short.MinValue, short.MaxValue);
    }
}

/// <summary>
/// 悬浮停录红胶囊与选区红框纯函数布局计算器。
/// </summary>
public static class RecordingHudLayout
{
    public const int DefaultRegionGap = 10;
    public const int DefaultEdgeMargin = 14;

    /// <summary>
    /// 计算悬浮停录红胶囊的停靠坐标：
    /// 选区模式优先贴选区正下缘留 10px，底部空间不足自动翻转到正上缘，仍不足则贴工作区右上角；
    /// 全屏模式直接贴工作区右上角；全程自动钳制不超出工作区。
    /// </summary>
    public static PixelRect ComputeCapsulePosition(
        bool isRegionMode,
        PixelRect? regionBounds,
        PixelRect workArea,
        int capsuleWidth,
        int capsuleHeight,
        int gap = DefaultRegionGap,
        int edgeMargin = DefaultEdgeMargin)
    {
        int width = Math.Max(1, capsuleWidth);
        int height = Math.Max(1, capsuleHeight);

        int maxLeft = Math.Max(workArea.Left, workArea.Right - width);
        int maxTop = Math.Max(workArea.Top, workArea.Bottom - height);

        PixelRect ClampPoint(int x, int y)
        {
            int cx = Math.Clamp(x, workArea.Left, maxLeft);
            int cy = Math.Clamp(y, workArea.Top, maxTop);
            return new PixelRect(cx, cy, width, height);
        }

        PixelRect topRightFallback = ClampPoint(
            workArea.Right - width - edgeMargin,
            workArea.Top + edgeMargin);

        if (!isRegionMode || regionBounds is null || regionBounds.Value.IsEmpty)
        {
            return topRightFallback;
        }

        PixelRect region = regionBounds.Value;
        int centeredX = region.Left + (region.Width - width) / 2;
        int clampedX = Math.Clamp(centeredX, workArea.Left, maxLeft);

        int belowY = region.Bottom + gap;
        if (belowY + height <= workArea.Bottom)
        {
            return ClampPoint(clampedX, belowY);
        }

        int aboveY = region.Top - gap - height;
        if (aboveY >= workArea.Top)
        {
            return ClampPoint(clampedX, aboveY);
        }

        return topRightFallback;
    }

    /// <summary>
    /// 计算紧贴录制选区外缘的红框窗口矩形（避免遮挡录制区域本身）。
    /// </summary>
    public static PixelRect ComputeRegionBorderBounds(PixelRect region, int borderThickness = 3)
    {
        int pad = Math.Max(1, borderThickness);
        return new PixelRect(
            region.Left - pad,
            region.Top - pad,
            Math.Max(1, region.Width) + pad * 2,
            Math.Max(1, region.Height) + pad * 2);
    }

    public static string FormatElapsedTime(ulong elapsedSecs)
    {
        if (elapsedSecs >= 3600)
        {
            ulong hours = elapsedSecs / 3600;
            ulong mins = (elapsedSecs % 3600) / 60;
            ulong secs = elapsedSecs % 60;
            return $"{hours:D2}:{mins:D2}:{secs:D2}";
        }

        return $"{elapsedSecs / 60:D2}:{elapsedSecs % 60:D2}";
    }
}

/// <summary>
/// 录屏启动参数配置。
/// </summary>
public sealed record RecordingStartOptions(
    string OutputPath,
    PixelRect CaptureRegion,
    bool RecordSystemAudio,
    bool RecordMicrophone,
    bool ShowClicks,
    int TargetFps = 30);

/// <summary>
/// 录屏会话完成/中断结果。
/// </summary>
public sealed record RecordingSessionResult(
    bool Ok,
    bool Cancelled,
    string Message,
    string? FilePath,
    string Mode,
    ulong DurationSecs,
    bool ForcedReset,
    ControlForge.App.Bridge.CaptureContextInput? DominantContext);

/// <summary>
/// 录屏后端抽象接口：生产环境由 MediaFoundationRecorder 实现，无头单元测试可注入模拟后端。
/// </summary>
public interface IRecordingBackend : IDisposable
{
    bool IsFaulted { get; }
    string? FaultMessage { get; }

    bool Start(RecordingStartOptions options, out string? errorMessage);
    bool FinalizeRecording(out string? errorMessage);
    void ForceAbort();
}
