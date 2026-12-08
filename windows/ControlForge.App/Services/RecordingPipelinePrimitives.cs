using System.Buffers;
using System.Buffers.Binary;
using System.IO;

namespace ControlForge.App.Services;

public enum RecordingPhase { Idle = 0, Recording = 1, Stopping = 2, Error = 3 }

/// <summary>录屏几何尺寸与对齐纯函数工具。</summary>
public static class RecordingGeometry
{
    public const int MinRecordingWidth = 16;
    public const int MinRecordingHeight = 16;

    public static PixelRect AlignEvenSize(PixelRect rect, PixelRect bounds)
    {
        if (rect.IsEmpty || bounds.IsEmpty) return PixelRect.Empty;
        PixelRect clamped = rect.ClampTo(bounds);
        if (clamped.IsEmpty) return PixelRect.Empty;
        int w = clamped.Width & ~1, h = clamped.Height & ~1;
        return w < MinRecordingWidth || h < MinRecordingHeight ? PixelRect.Empty : new PixelRect(clamped.Left, clamped.Top, w, h);
    }
}

/// <summary>基于单调时钟换算相对首帧的 100ns（HNS）时间戳，严格单调递增不倒退。</summary>
public sealed class RecordingTimeline
{
    public const long HnsPerSecond = 10_000_000L;

    private readonly object _sync = new();
    private bool _isAnchored;
    private long _anchorTicks;
    private long? _lastTimestampHns;

    public RecordingTimeline(long frequency)
    {
        if (frequency <= 0) throw new ArgumentOutOfRangeException(nameof(frequency), "单调时钟频率必须大于 0");
        Frequency = frequency;
    }

    public RecordingTimeline(long frequency, long anchorTicks) : this(frequency) { _isAnchored = true; _anchorTicks = anchorTicks; }

    public long Frequency { get; }
    public bool IsAnchored { get { lock (_sync) return _isAnchored; } }
    public long AnchorTicks { get { lock (_sync) return _anchorTicks; } }

    public void Reset() { lock (_sync) { _isAnchored = false; _anchorTicks = 0; _lastTimestampHns = null; } }
    public void Reset(long anchorTicks) { lock (_sync) { _isAnchored = true; _anchorTicks = anchorTicks; _lastTimestampHns = null; } }

    public long NextTimestampHns(long currentTicks)
    {
        lock (_sync)
        {
            if (!_isAnchored) { _isAnchored = true; _anchorTicks = currentTicks; _lastTimestampHns = 0; return 0; }
            long delta = currentTicks > _anchorTicks ? currentTicks - _anchorTicks : 0L;
            long hns = (long)(((Int128)delta * HnsPerSecond) / Frequency);
            if (_lastTimestampHns is long last && hns <= last) hns = last + 1;
            _lastTimestampHns = hns;
            return hns;
        }
    }

    public double ElapsedSeconds(long currentTicks)
    {
        lock (_sync)
        {
            if (!_isAnchored) return 0.0;
            return (double)(currentTicks > _anchorTicks ? currentTicks - _anchorTicks : 0L) / Frequency;
        }
    }
}

public readonly record struct AudioPcmFormat(int SampleRate, int Channels, int BitsPerSample, bool IsFloat)
{
    public bool IsValid => SampleRate > 0 && Channels >= 1 && ((IsFloat && BitsPerSample == 32) || (!IsFloat && (BitsPerSample is 16 or 24 or 32)));
    public int BytesPerSample => BitsPerSample / 8;
    public int BlockAlign => Channels * BytesPerSample;
}

/// <summary>纯托管音频线性重采样与双路软限幅混音器（统一输出 48000Hz / 立体声 / 16-bit PCM）。</summary>
public static class AudioPcmMixer
{
    public const int TargetSampleRate = 48000;
    public const int TargetChannels = 2;
    public const int TargetBitsPerSample = 16;
    public const int TargetBytesPerFrame = TargetChannels * (TargetBitsPerSample / 8);

    public static int EstimateResampledFrameCount(int inputFrames, int inputSampleRate) =>
        inputFrames <= 0 || inputSampleRate <= 0 ? 0 :
        inputSampleRate == TargetSampleRate ? inputFrames :
        Math.Max(1, (int)Math.Round(inputFrames * (double)TargetSampleRate / inputSampleRate));

    public static byte[] CreateSilenceFrameBytes(int durationMs)
    {
        if (durationMs <= 0) return [];
        int frames = (int)Math.Round(TargetSampleRate * (durationMs / 1000.0));
        return frames > 0 ? new byte[frames * TargetBytesPerFrame] : [];
    }

    public static float SoftLimitSample(float value)
    {
        if (float.IsNaN(value)) return 0f;
        if (float.IsInfinity(value)) return value > 0f ? 1f : -1f;
        float abs = MathF.Abs(value);
        const float knee = 0.8f;
        if (abs <= knee) return value;
        return MathF.CopySign(Math.Min(1f, knee + (1f - knee) * MathF.Tanh((abs - knee) / (1f - knee))), value);
    }

    public static byte[] ConvertToStereo48kPcm16(ReadOnlySpan<byte> inputBytes, AudioPcmFormat format)
    {
        if (!format.IsValid) throw new ArgumentException("不支持的输入 PCM 格式参数", nameof(format));
        int blockAlign = format.BlockAlign, inputFrames = inputBytes.Length / blockAlign;
        if (inputFrames <= 0) return [];

        float[] srcL = ArrayPool<float>.Shared.Rent(inputFrames);
        float[] srcR = ArrayPool<float>.Shared.Rent(inputFrames);
        try
        {
            DecodeToStereoFloat(inputBytes, format, inputFrames, srcL, srcR);

            int outFrames = EstimateResampledFrameCount(inputFrames, format.SampleRate);
            var output = new byte[outFrames * TargetBytesPerFrame];
            if (format.SampleRate == TargetSampleRate)
            {
                for (int i = 0; i < outFrames; i++) WriteFrame(output, i, srcL[i], srcR[i]);
                return output;
            }
            double step = (double)format.SampleRate / TargetSampleRate;
            int lastIdx = inputFrames - 1;
            for (int i = 0; i < outFrames; i++)
            {
                double pos = i * step;
                int idx0 = (int)pos;
                if (idx0 >= lastIdx) WriteFrame(output, i, srcL[lastIdx], srcR[lastIdx]);
                else
                {
                    float frac = (float)(pos - idx0);
                    WriteFrame(output, i, srcL[idx0] + (srcL[idx0 + 1] - srcL[idx0]) * frac, srcR[idx0] + (srcR[idx0 + 1] - srcR[idx0]) * frac);
                }
            }
            return output;
        }
        finally
        {
            ArrayPool<float>.Shared.Return(srcL);
            ArrayPool<float>.Shared.Return(srcR);
        }
    }

    internal static void DecodeToStereoFloat(ReadOnlySpan<byte> inputBytes, AudioPcmFormat format, int inputFrames, float[] dstL, float[] dstR)
    {
        int blockAlign = format.BlockAlign, bps = format.BytesPerSample, ch = format.Channels;
        for (int f = 0; f < inputFrames; f++)
        {
            int off = f * blockAlign;
            float c0 = ReadSample(inputBytes.Slice(off, bps), format);
            if (ch == 1) { dstL[f] = c0; dstR[f] = c0; }
            else if (ch == 2) { dstL[f] = c0; dstR[f] = ReadSample(inputBytes.Slice(off + bps, bps), format); }
            else
            {
                float c1 = ReadSample(inputBytes.Slice(off + bps, bps), format);
                float mid = ReadSample(inputBytes.Slice(off + 2 * bps, bps), format);
                float l = c0 + 0.70710677f * mid, r = c1 + 0.70710677f * mid;
                if (ch >= 6)
                {
                    l += 0.5f * ReadSample(inputBytes.Slice(off + 4 * bps, bps), format);
                    r += 0.5f * ReadSample(inputBytes.Slice(off + 5 * bps, bps), format);
                }
                dstL[f] = SoftLimitSample(l);
                dstR[f] = SoftLimitSample(r);
            }
        }
    }

    public static byte[] MixToStereo48kPcm16(ReadOnlySpan<byte> primaryPcm48kStereo16, ReadOnlySpan<byte> secondaryPcm48kStereo16)
    {
        int pFrames = primaryPcm48kStereo16.Length / TargetBytesPerFrame, sFrames = secondaryPcm48kStereo16.Length / TargetBytesPerFrame;
        int outFrames = Math.Max(pFrames, sFrames);
        if (outFrames <= 0) return [];
        int pSamples = pFrames * TargetChannels, sSamples = sFrames * TargetChannels, total = outFrames * TargetChannels;
        var mixed = new byte[outFrames * TargetBytesPerFrame];
        for (int s = 0; s < total; s++)
        {
            int bi = s * 2;
            float a = s < pSamples ? BinaryPrimitives.ReadInt16LittleEndian(primaryPcm48kStereo16.Slice(bi, 2)) / 32768f : 0f;
            float b = s < sSamples ? BinaryPrimitives.ReadInt16LittleEndian(secondaryPcm48kStereo16.Slice(bi, 2)) / 32768f : 0f;
            BinaryPrimitives.WriteInt16LittleEndian(mixed.AsSpan(bi, 2), FloatToInt16(SoftLimitSample(a + b)));
        }
        return mixed;
    }

    public static byte[] ResampleAndMix(ReadOnlySpan<byte> systemBytes, AudioPcmFormat? systemFormat, ReadOnlySpan<byte> micBytes, AudioPcmFormat? micFormat)
    {
        byte[] sys = !systemBytes.IsEmpty && systemFormat is AudioPcmFormat sf && sf.IsValid ? ConvertToStereo48kPcm16(systemBytes, sf) : [];
        byte[] mic = !micBytes.IsEmpty && micFormat is AudioPcmFormat mf && mf.IsValid ? ConvertToStereo48kPcm16(micBytes, mf) : [];
        return sys.Length == 0 ? mic : mic.Length == 0 ? sys : MixToStereo48kPcm16(sys, mic);
    }

    private static float ReadSample(ReadOnlySpan<byte> s, AudioPcmFormat f)
    {
        if (f.IsFloat)
        {
            float v = BinaryPrimitives.ReadSingleLittleEndian(s);
            return float.IsNaN(v) ? 0f : float.IsInfinity(v) ? (v > 0f ? 1f : -1f) : v;
        }
        return f.BitsPerSample switch
        {
            16 => BinaryPrimitives.ReadInt16LittleEndian(s) / 32768f,
            24 => (s[0] | (s[1] << 8) | ((sbyte)s[2] << 16)) / 8388608f,
            32 => BinaryPrimitives.ReadInt32LittleEndian(s) / 2147483648f,
            _ => 0f
        };
    }

    internal static void WriteFrame(byte[] dst, int idx, float l, float r)
    {
        int off = idx * TargetBytesPerFrame;
        BinaryPrimitives.WriteInt16LittleEndian(dst.AsSpan(off, 2), FloatToInt16(SoftLimitSample(l)));
        BinaryPrimitives.WriteInt16LittleEndian(dst.AsSpan(off + 2, 2), FloatToInt16(SoftLimitSample(r)));
    }

    private static short FloatToInt16(float value) => (short)Math.Clamp((int)MathF.Round(value * 32767f), short.MinValue, short.MaxValue);
}

/// <summary>有状态流式音频重采样器：跨分包连续保持小数相位与上一包尾帧，基于 ArrayPool 消除高频 GC 分配。</summary>
public sealed class StreamingStereo48kResampler
{
    private readonly object _sync = new();
    private AudioPcmFormat _format;
    private bool _hasFormat;
    private double _phase;
    private float _prevL;
    private float _prevR;
    private bool _hasPrev;

    public void Reset()
    {
        lock (_sync)
        {
            ResetLocked();
        }
    }

    public byte[] ConvertToStereo48kPcm16(ReadOnlySpan<byte> inputBytes, AudioPcmFormat format)
        => ProcessInternal(inputBytes, format, destination: null) ?? [];

    public void ConvertToStereo48kPcm16(ReadOnlySpan<byte> inputBytes, AudioPcmFormat format, Stream destination)
    {
        ArgumentNullException.ThrowIfNull(destination);
        _ = ProcessInternal(inputBytes, format, destination);
    }

    private void ResetLocked()
    {
        _format = default;
        _hasFormat = false;
        _phase = 0.0;
        _prevL = 0f;
        _prevR = 0f;
        _hasPrev = false;
    }

    private byte[]? ProcessInternal(ReadOnlySpan<byte> inputBytes, AudioPcmFormat format, Stream? destination)
    {
        if (!format.IsValid) throw new ArgumentException("不支持的输入 PCM 格式参数", nameof(format));

        lock (_sync)
        {
            if (_hasFormat && _format != format) ResetLocked();
            _format = format;
            _hasFormat = true;

            int inputFrames = inputBytes.Length / format.BlockAlign;
            if (inputFrames <= 0) return destination is null ? [] : null;

            float[] srcL = ArrayPool<float>.Shared.Rent(inputFrames);
            float[] srcR = ArrayPool<float>.Shared.Rent(inputFrames);
            byte[]? outBuf = null;
            try
            {
                AudioPcmMixer.DecodeToStereoFloat(inputBytes, format, inputFrames, srcL, srcR);
                int lastIdx = inputFrames - 1;

                if (format.SampleRate == AudioPcmMixer.TargetSampleRate && _phase == 0.0)
                {
                    int outBytes = inputFrames * AudioPcmMixer.TargetBytesPerFrame;
                    outBuf = ArrayPool<byte>.Shared.Rent(outBytes);
                    for (int i = 0; i < inputFrames; i++) AudioPcmMixer.WriteFrame(outBuf, i, srcL[i], srcR[i]);

                    _prevL = srcL[lastIdx];
                    _prevR = srcR[lastIdx];
                    _hasPrev = true;
                    _phase = 0.0;

                    if (destination is not null) { destination.Write(outBuf, 0, outBytes); return null; }
                    return outBuf.AsSpan(0, outBytes).ToArray();
                }

                double step = (double)format.SampleRate / AudioPcmMixer.TargetSampleRate;
                double pos = _phase;
                if (pos > lastIdx)
                {
                    _prevL = srcL[lastIdx];
                    _prevR = srcR[lastIdx];
                    _hasPrev = true;
                    _phase = pos - inputFrames;
                    return destination is null ? [] : null;
                }

                int maxOutFrames = Math.Max(1, (int)Math.Floor((lastIdx - pos) / step) + 4);
                outBuf = ArrayPool<byte>.Shared.Rent(maxOutFrames * AudioPcmMixer.TargetBytesPerFrame);
                int outFrames = 0;

                while (pos <= lastIdx && outFrames < maxOutFrames)
                {
                    float l, r;
                    if (pos < 0.0)
                    {
                        if (_hasPrev)
                        {
                            float frac = (float)Math.Clamp(pos + 1.0, 0.0, 1.0);
                            l = _prevL + (srcL[0] - _prevL) * frac;
                            r = _prevR + (srcR[0] - _prevR) * frac;
                        }
                        else
                        {
                            l = srcL[0];
                            r = srcR[0];
                        }
                    }
                    else
                    {
                        int idx0 = (int)pos;
                        if (idx0 >= lastIdx)
                        {
                            l = srcL[lastIdx];
                            r = srcR[lastIdx];
                        }
                        else
                        {
                            float frac = (float)(pos - idx0);
                            l = srcL[idx0] + (srcL[idx0 + 1] - srcL[idx0]) * frac;
                            r = srcR[idx0] + (srcR[idx0 + 1] - srcR[idx0]) * frac;
                        }
                    }

                    AudioPcmMixer.WriteFrame(outBuf, outFrames++, l, r);
                    pos += step;
                }

                _prevL = srcL[lastIdx];
                _prevR = srcR[lastIdx];
                _hasPrev = true;
                _phase = pos - inputFrames;

                int totalOutBytes = outFrames * AudioPcmMixer.TargetBytesPerFrame;
                if (destination is not null)
                {
                    if (totalOutBytes > 0) destination.Write(outBuf, 0, totalOutBytes);
                    return null;
                }
                return totalOutBytes > 0 ? outBuf.AsSpan(0, totalOutBytes).ToArray() : [];
            }
            finally
            {
                if (outBuf is not null) ArrayPool<byte>.Shared.Return(outBuf);
                ArrayPool<float>.Shared.Return(srcL);
                ArrayPool<float>.Shared.Return(srcR);
            }
        }
    }
}

/// <summary>悬浮停录红胶囊与选区红框纯函数布局计算器。</summary>
public static class RecordingHudLayout
{
    public const int DefaultRegionGap = 10;
    public const int DefaultEdgeMargin = 14;

    public static PixelRect ComputeCapsulePosition(
        bool isRegionMode, PixelRect? regionBounds, PixelRect workArea,
        int capsuleWidth, int capsuleHeight, int gap = DefaultRegionGap, int edgeMargin = DefaultEdgeMargin)
    {
        int w = Math.Max(1, capsuleWidth), h = Math.Max(1, capsuleHeight);
        int maxL = Math.Max(workArea.Left, workArea.Right - w), maxT = Math.Max(workArea.Top, workArea.Bottom - h);
        PixelRect Clamp(int x, int y) => new(Math.Clamp(x, workArea.Left, maxL), Math.Clamp(y, workArea.Top, maxT), w, h);
        PixelRect fallback = Clamp(workArea.Right - w - edgeMargin, workArea.Top + edgeMargin);
        if (!isRegionMode || regionBounds is null || regionBounds.Value.IsEmpty) return fallback;

        PixelRect region = regionBounds.Value;
        int cx = Math.Clamp(region.Left + (region.Width - w) / 2, workArea.Left, maxL);
        if (region.Bottom + gap + h <= workArea.Bottom) return Clamp(cx, region.Bottom + gap);
        if (region.Top - gap - h >= workArea.Top) return Clamp(cx, region.Top - gap - h);
        return fallback;
    }

    public static PixelRect ComputeRegionBorderBounds(PixelRect region, int borderThickness = 3)
    {
        int p = Math.Max(1, borderThickness);
        return new PixelRect(region.Left - p, region.Top - p, Math.Max(1, region.Width) + p * 2, Math.Max(1, region.Height) + p * 2);
    }

    public static string FormatElapsedTime(ulong s) =>
        s >= 3600 ? $"{s / 3600:D2}:{(s % 3600) / 60:D2}:{s % 60:D2}" : $"{s / 60:D2}:{s % 60:D2}";
}

public sealed record RecordingStartOptions(string OutputPath, PixelRect CaptureRegion, bool RecordSystemAudio, bool RecordMicrophone, bool ShowClicks, int TargetFps = 30);

public sealed record RecordingSessionResult(bool Ok, bool Cancelled, string Message, string? FilePath, string Mode, ulong DurationSecs, bool ForcedReset, ControlForge.App.Bridge.CaptureContextInput? DominantContext);

public interface IRecordingBackend : IDisposable
{
    bool IsFaulted { get; }
    string? FaultMessage { get; }
    bool Start(RecordingStartOptions options, out string? errorMessage);
    bool FinalizeRecording(out string? errorMessage);
    void ForceAbort();
}
