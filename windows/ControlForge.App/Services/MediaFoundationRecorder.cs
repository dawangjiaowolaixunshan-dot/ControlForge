using System.IO;
using System.Runtime.InteropServices;
using ControlForge.App.Bridge;

namespace ControlForge.App.Services;

/// <summary>基于 Media Foundation（IMFSinkWriter）+ GDI 抓屏 + WASAPI 的零 unsafe MP4 录屏引擎（硬编优先 + 软编兜底）。</summary>
public sealed class MediaFoundationRecorder : IRecordingBackend
{
    private const int AudioPumpIntervalMs = 20, DefaultVideoFps = 30;
    private readonly object _writerLock = new();
    private readonly CancellationTokenSource _stopCts = new();
    private readonly ManualResetEventSlim _startEvent = new(false), _audioInitReady = new(false);

    private RecordingStartOptions? _options;
    private MediaInterop.IMFSinkWriter? _sinkWriter;
    private uint _videoStreamIndex, _audioStreamIndex;
    private bool _hasAudioStream, _usedHardwareEncoder;
    private int _mfStarted, _disposed;
    private long _qpcFrequency, _startTicks;
    private RecordingTimeline? _videoTimeline, _audioTimeline;
    private WasapiAudioCapture? _systemAudio, _micAudio;
    private readonly StreamingStereo48kResampler _systemResampler = new(), _micResampler = new();
    private Thread? _videoThread, _audioThread;
    private volatile bool _audioHardwareAvailable, _aborted, _isFaulted;
    private string? _faultMessage;

    public bool IsFaulted => _isFaulted;
    public string? FaultMessage => _faultMessage;
    public bool UsedHardwareEncoder => _usedHardwareEncoder;

    public bool Start(RecordingStartOptions options, out string? errorMessage)
    {
        ArgumentNullException.ThrowIfNull(options);
        if (string.IsNullOrWhiteSpace(options.OutputPath)) { errorMessage = "录屏输出路径不能为空"; return false; }
        if (options.CaptureRegion.Width < RecordingGeometry.MinRecordingWidth || options.CaptureRegion.Height < RecordingGeometry.MinRecordingHeight
            || (options.CaptureRegion.Width & 1) != 0 || (options.CaptureRegion.Height & 1) != 0)
        { errorMessage = "录屏区域宽高必须为不小于 16 的偶数像素"; return false; }

        _options = options;
        int fps = options.TargetFps > 0 ? options.TargetFps : DefaultVideoFps;
        try
        {
            string? dir = Path.GetDirectoryName(options.OutputPath);
            if (!string.IsNullOrWhiteSpace(dir)) Directory.CreateDirectory(dir);

            if (options.RecordSystemAudio || options.RecordMicrophone)
            {
                _systemResampler.Reset();
                _micResampler.Reset();
                _audioThread = new Thread(AudioThreadEntry) { Name = "ControlForge-AudioPump", IsBackground = true };
                _audioThread.SetApartmentState(ApartmentState.MTA);
                _audioThread.Start();
                _audioInitReady.Wait();
            }
            else _audioHardwareAvailable = false;

            (bool writerOk, string? writerError) = Task.Run(() =>
                InitializeMediaFoundationWriter(options.OutputPath, options.CaptureRegion.Width, options.CaptureRegion.Height, fps, _audioHardwareAvailable))
                .GetAwaiter().GetResult();
            if (!writerOk) { errorMessage = writerError ?? "初始化 Media Foundation 录屏编码器失败"; CleanupUnstarted(); return false; }

            if (!Win32Interop.QueryPerformanceFrequency(out _qpcFrequency) || _qpcFrequency <= 0) _qpcFrequency = 10_000_000L;
            _ = Win32Interop.QueryPerformanceCounter(out _startTicks);
            _videoTimeline = new(_qpcFrequency, _startTicks);
            _audioTimeline = new(_qpcFrequency, _startTicks);

            _videoThread = new Thread(VideoThreadEntry) { Name = "ControlForge-VideoCapture", IsBackground = true };
            _videoThread.SetApartmentState(ApartmentState.MTA);
            _videoThread.Start();
            _startEvent.Set();
            errorMessage = null;
            return true;
        }
        catch (Exception ex) { errorMessage = $"启动录屏引擎失败：{ex.Message}"; CleanupUnstarted(); return false; }
    }

    public bool FinalizeRecording(out string? errorMessage)
    {
        _stopCts.Cancel(); _startEvent.Set();
        JoinThreadSafely(_videoThread, 2000); JoinThreadSafely(_audioThread, 2000);
        if (_aborted) { errorMessage = "录屏已被强制中止"; return false; }

        int coHr = MediaInterop.CoInitializeEx(IntPtr.Zero, MediaInterop.COINIT_MULTITHREADED);
        bool coOwned = coHr is 0 or 1;
        try
        {
            int hr = 0;
            lock (_writerLock)
            {
                if (_aborted) { errorMessage = "录屏已被强制中止"; return false; }
                if (_sinkWriter is not null) { hr = _sinkWriter.Finalize(); MediaInterop.SafeReleaseComObject(ref _sinkWriter); }
            }
            ShutdownMediaFoundation();
            if (hr < 0) { errorMessage = $"MP4 封装收尾失败 (0x{hr:X8})"; return false; }
            if (_isFaulted) { errorMessage = _faultMessage ?? "录制过程中发生硬件或编码异常"; return false; }
            if (_options is not null && (!File.Exists(_options.OutputPath) || new FileInfo(_options.OutputPath).Length == 0))
            { errorMessage = "录屏文件未能正常写入或文件为空"; return false; }
            errorMessage = null;
            return true;
        }
        catch (Exception ex) { errorMessage = $"停录收尾异常：{ex.Message}"; return false; }
        finally { if (coOwned) MediaInterop.CoUninitialize(); }
    }

    public void ForceAbort()
    {
        _aborted = true; _stopCts.Cancel(); _startEvent.Set();
        ReleaseRuntimeResources();
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        if (!_aborted) { _stopCts.Cancel(); _startEvent.Set(); }
        ReleaseRuntimeResources();
        _startEvent.Dispose(); _audioInitReady.Dispose(); _stopCts.Dispose();
    }

    private void ReleaseRuntimeResources()
    {
        JoinThreadSafely(_videoThread, 250); JoinThreadSafely(_audioThread, 250);
        _systemAudio?.Dispose(); _systemAudio = null;
        _micAudio?.Dispose(); _micAudio = null;
        if (Monitor.TryEnter(_writerLock, 50))
        {
            try { MediaInterop.SafeReleaseComObject(ref _sinkWriter); }
            finally { Monitor.Exit(_writerLock); }
        }
        ShutdownMediaFoundation();
    }

    private (bool Ok, string? Error) InitializeMediaFoundationWriter(string outputPath, int w, int h, int fps, bool includeAudio)
    {
        int coHr = MediaInterop.CoInitializeEx(IntPtr.Zero, MediaInterop.COINIT_MULTITHREADED);
        bool coOwned = coHr is 0 or 1;
        try
        {
            int hr = MediaInterop.MFStartup(MediaInterop.MF_VERSION, MediaInterop.MFSTARTUP_NOSOCKET);
            if (hr < 0) return (false, $"Media Foundation 启动失败 (0x{hr:X8})");
            Interlocked.Exchange(ref _mfStarted, 1);

            if (TryCreateConfiguredSinkWriter(outputPath, w, h, fps, includeAudio, true, out var hw, out uint hwV, out uint hwA, out string? hwErr))
            {
                _sinkWriter = hw; _videoStreamIndex = hwV; _audioStreamIndex = hwA; _hasAudioStream = includeAudio; _usedHardwareEncoder = true;
                return (true, null);
            }
            TryDeletePartialFile(outputPath);
            if (TryCreateConfiguredSinkWriter(outputPath, w, h, fps, includeAudio, false, out var sw, out uint swV, out uint swA, out string? swErr))
            {
                _sinkWriter = sw; _videoStreamIndex = swV; _audioStreamIndex = swA; _hasAudioStream = includeAudio; _usedHardwareEncoder = false;
                return (true, null);
            }
            return (false, swErr ?? hwErr ?? "初始化 H.264 编码器失败");
        }
        finally { if (coOwned) MediaInterop.CoUninitialize(); }
    }

    private static bool TryCreateConfiguredSinkWriter(
        string outputPath, int w, int h, int fps, bool includeAudio, bool enableHw,
        out MediaInterop.IMFSinkWriter? sinkWriter, out uint videoIdx, out uint audioIdx, out string? errorMessage)
    {
        sinkWriter = null; videoIdx = 0; audioIdx = 0; errorMessage = null;
        MediaInterop.IMFAttributes? attrs = null;
        MediaInterop.IMFSinkWriter? writer = null;
        MediaInterop.IMFMediaType? vOut = null, vIn = null, aOut = null, aIn = null;
        try
        {
            int hr = MediaInterop.MFCreateAttributes(out attrs, 2);
            if (hr < 0 || attrs is null) { errorMessage = $"创建 SinkWriter 属性失败 (0x{hr:X8})"; return false; }
            Guid hwKey = MediaInterop.MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS;
            if ((hr = attrs.SetUINT32(ref hwKey, enableHw ? 1u : 0u)) < 0) { errorMessage = $"设置编码加速属性失败 (0x{hr:X8})"; return false; }
            if ((hr = MediaInterop.MFCreateSinkWriterFromURL(outputPath, IntPtr.Zero, attrs, out writer)) < 0 || writer is null) { errorMessage = $"创建 MP4 SinkWriter 失败 (0x{hr:X8})"; return false; }

            if ((hr = MediaInterop.MFCreateMediaType(out vOut)) < 0 || vOut is null) { errorMessage = $"创建视频输出媒体类型失败 (0x{hr:X8})"; return false; }
            uint bitrate = (uint)Math.Clamp((long)w * h * 6L, 4_000_000L, 16_000_000L);
            if (!ConfigureVideoType(vOut, MediaInterop.MFVideoFormat_H264, w, h, fps, bitrate, isInput: false, out hr)) { errorMessage = $"配置 H.264 视频输出参数失败 (0x{hr:X8})"; return false; }
            if ((hr = writer.AddStream(vOut, out videoIdx)) < 0) { errorMessage = $"添加 H.264 视频流失败 (0x{hr:X8})"; return false; }

            if ((hr = MediaInterop.MFCreateMediaType(out vIn)) < 0 || vIn is null) { errorMessage = $"创建视频输入媒体类型失败 (0x{hr:X8})"; return false; }
            if (!ConfigureVideoType(vIn, MediaInterop.MFVideoFormat_RGB32, w, h, fps, 0, isInput: true, out hr)) { errorMessage = $"配置 RGB32 视频输入参数失败 (0x{hr:X8})"; return false; }
            if ((hr = writer.SetInputMediaType(videoIdx, vIn, null)) < 0) { errorMessage = $"绑定 H.264 编码输入格式失败 (0x{hr:X8})"; return false; }

            if (includeAudio)
            {
                if ((hr = MediaInterop.MFCreateMediaType(out aOut)) < 0 || aOut is null) { errorMessage = $"创建音频输出媒体类型失败 (0x{hr:X8})"; return false; }
                if (!ConfigureAudioType(aOut, isOutputAac: true, out hr)) { errorMessage = $"配置 AAC 音频输出参数失败 (0x{hr:X8})"; return false; }
                if ((hr = writer.AddStream(aOut, out audioIdx)) < 0) { errorMessage = $"添加 AAC 音频流失败 (0x{hr:X8})"; return false; }

                if ((hr = MediaInterop.MFCreateMediaType(out aIn)) < 0 || aIn is null) { errorMessage = $"创建音频输入媒体类型失败 (0x{hr:X8})"; return false; }
                if (!ConfigureAudioType(aIn, isOutputAac: false, out hr)) { errorMessage = $"配置 PCM 音频输入参数失败 (0x{hr:X8})"; return false; }
                if ((hr = writer.SetInputMediaType(audioIdx, aIn, null)) < 0) { errorMessage = $"绑定 AAC 编码输入格式失败 (0x{hr:X8})"; return false; }
            }

            if ((hr = writer.BeginWriting()) < 0) { errorMessage = $"启动 MP4 写入管线失败 (0x{hr:X8})"; return false; }
            sinkWriter = writer; writer = null;
            return true;
        }
        catch (Exception ex) { errorMessage = $"配置 Media Foundation 异常：{ex.Message}"; return false; }
        finally
        {
            MediaInterop.SafeReleaseComObject(ref aIn); MediaInterop.SafeReleaseComObject(ref aOut);
            MediaInterop.SafeReleaseComObject(ref vIn); MediaInterop.SafeReleaseComObject(ref vOut);
            MediaInterop.SafeReleaseComObject(ref writer); MediaInterop.SafeReleaseComObject(ref attrs);
        }
    }

    private static bool SetGuid(MediaInterop.IMFMediaType t, Guid k, Guid v, out int hr) => (hr = t.SetGUID(ref k, ref v)) >= 0;
    private static bool SetU32(MediaInterop.IMFMediaType t, Guid k, uint v, out int hr) => (hr = t.SetUINT32(ref k, v)) >= 0;

    private static bool ConfigureVideoType(MediaInterop.IMFMediaType t, Guid subType, int w, int h, int fps, uint bitrate, bool isInput, out int hr) =>
        SetGuid(t, MediaInterop.MF_MT_MAJOR_TYPE, MediaInterop.MFMediaType_Video, out hr)
        && SetGuid(t, MediaInterop.MF_MT_SUBTYPE, subType, out hr)
        && (isInput ? SetU32(t, MediaInterop.MF_MT_ALL_SAMPLES_INDEPENDENT, 1, out hr) && SetU32(t, MediaInterop.MF_MT_DEFAULT_STRIDE, checked((uint)(w * 4)), out hr)
                    : SetU32(t, MediaInterop.MF_MT_AVG_BITRATE, bitrate, out hr))
        && SetU32(t, MediaInterop.MF_MT_INTERLACE_MODE, MediaInterop.MFVideoInterlace_Progressive, out hr)
        && (hr = MediaInterop.MFSetAttributeSize(t, MediaInterop.MF_MT_FRAME_SIZE, (uint)w, (uint)h)) >= 0
        && (hr = MediaInterop.MFSetAttributeRatio(t, MediaInterop.MF_MT_FRAME_RATE, (uint)fps, 1)) >= 0
        && (hr = MediaInterop.MFSetAttributeRatio(t, MediaInterop.MF_MT_PIXEL_ASPECT_RATIO, 1, 1)) >= 0;

    private static bool ConfigureAudioType(MediaInterop.IMFMediaType t, bool isOutputAac, out int hr) =>
        SetGuid(t, MediaInterop.MF_MT_MAJOR_TYPE, MediaInterop.MFMediaType_Audio, out hr)
        && SetGuid(t, MediaInterop.MF_MT_SUBTYPE, isOutputAac ? MediaInterop.MFAudioFormat_AAC : MediaInterop.MFAudioFormat_PCM, out hr)
        && SetU32(t, MediaInterop.MF_MT_AUDIO_BITS_PER_SAMPLE, AudioPcmMixer.TargetBitsPerSample, out hr)
        && SetU32(t, MediaInterop.MF_MT_AUDIO_SAMPLES_PER_SECOND, AudioPcmMixer.TargetSampleRate, out hr)
        && SetU32(t, MediaInterop.MF_MT_AUDIO_NUM_CHANNELS, AudioPcmMixer.TargetChannels, out hr)
        && (isOutputAac
            ? SetU32(t, MediaInterop.MF_MT_AUDIO_AVG_BYTES_PER_SECOND, 24000, out hr)
              && SetU32(t, MediaInterop.MF_MT_AAC_PAYLOAD_TYPE, 0, out hr)
              && SetU32(t, MediaInterop.MF_MT_AAC_AUDIO_PROFILE_LEVEL_INDICATION, 0x29, out hr)
            : SetU32(t, MediaInterop.MF_MT_AUDIO_BLOCK_ALIGNMENT, AudioPcmMixer.TargetBytesPerFrame, out hr)
              && SetU32(t, MediaInterop.MF_MT_AUDIO_AVG_BYTES_PER_SECOND, AudioPcmMixer.TargetSampleRate * AudioPcmMixer.TargetBytesPerFrame, out hr)
              && SetU32(t, MediaInterop.MF_MT_ALL_SAMPLES_INDEPENDENT, 1, out hr));

    private void VideoThreadEntry()
    {
        int coHr = MediaInterop.CoInitializeEx(IntPtr.Zero, MediaInterop.COINIT_MULTITHREADED);
        try { RunVideoCaptureLoop(); } finally { if (coHr is 0 or 1) MediaInterop.CoUninitialize(); }
    }

    private void RunVideoCaptureLoop()
    {
        if (_options is not RecordingStartOptions options) return;
        PixelRect region = options.CaptureRegion;
        int w = region.Width, h = region.Height, fps = options.TargetFps > 0 ? options.TargetFps : DefaultVideoFps;
        long frameIntervalTicks = Math.Max(1L, _qpcFrequency / fps), frameDurationHns = RecordingTimeline.HnsPerSecond / fps;
        IntPtr screenDc = IntPtr.Zero, memDc = IntPtr.Zero, hBitmap = IntPtr.Zero, oldBitmap = IntPtr.Zero;
        try
        {
            screenDc = Win32Interop.GetDC(IntPtr.Zero);
            memDc = Win32Interop.CreateCompatibleDC(screenDc);
            hBitmap = Win32Interop.CreateCompatibleBitmap(screenDc, w, h);
            if (screenDc == IntPtr.Zero || memDc == IntPtr.Zero || hBitmap == IntPtr.Zero) { SetFault("初始化 GDI 屏幕抓取资源失败"); return; }
            oldBitmap = Win32Interop.SelectObject(memDc, hBitmap);
            if (oldBitmap == IntPtr.Zero) { SetFault("绑定兼容位图到内存 DC 失败"); return; }

            int byteCount = checked(w * 4 * h);
            var pixelBuf = new byte[byteCount];
            var bmi = new Win32Interop.BITMAPINFO { bmiHeader = new() { biSize = (uint)Marshal.SizeOf<Win32Interop.BITMAPINFOHEADER>(), biWidth = w, biHeight = -h, biPlanes = 1, biBitCount = 32, biCompression = Win32Interop.BI_RGB, biSizeImage = (uint)byteCount } };
            _startEvent.Wait(_stopCts.Token);
            long frameIndex = 0;

            while (!_stopCts.IsCancellationRequested)
            {
                _ = Win32Interop.QueryPerformanceCounter(out long frameTicks);
                if (!Win32Interop.BitBlt(memDc, 0, 0, w, h, screenDc, region.Left, region.Top, Win32Interop.SRCCOPY | Win32Interop.CAPTUREBLT)) { SetFault("GDI 屏幕抓帧失败"); break; }
                if (options.ShowClicks) DrawCursorOverlay(memDc, region);
                _ = Win32Interop.SelectObject(memDc, oldBitmap);
                int lines = Win32Interop.GetDIBits(memDc, hBitmap, 0, (uint)h, pixelBuf, ref bmi, Win32Interop.DIB_RGB_COLORS);
                _ = Win32Interop.SelectObject(memDc, hBitmap);
                if (lines <= 0) { SetFault("读取 32 位视频帧像素失败"); break; }

                long ts = _videoTimeline?.NextTimestampHns(frameTicks) ?? 0L;
                if (!WriteSampleBytes(_videoStreamIndex, pixelBuf, ts, frameDurationHns, out string? writeErr))
                {
                    if (!_stopCts.IsCancellationRequested && !_aborted) SetFault(writeErr ?? "写入 H.264 视频样本失败");
                    break;
                }
                frameIndex++;
                _ = Win32Interop.QueryPerformanceCounter(out long afterTicks);
                long rem = (_startTicks + frameIndex * frameIntervalTicks) - afterTicks;
                if (rem > 0 && _stopCts.Token.WaitHandle.WaitOne((int)Math.Clamp((rem * 1000L) / _qpcFrequency, 1L, 100L))) break;
            }
        }
        catch (OperationCanceledException) { }
        catch (Exception ex) { if (!_stopCts.IsCancellationRequested && !_aborted) SetFault($"视频捕获线程异常：{ex.Message}"); }
        finally
        {
            if (memDc != IntPtr.Zero && oldBitmap != IntPtr.Zero) _ = Win32Interop.SelectObject(memDc, oldBitmap);
            if (hBitmap != IntPtr.Zero) _ = Win32Interop.DeleteObject(hBitmap);
            if (memDc != IntPtr.Zero) _ = Win32Interop.DeleteDC(memDc);
            if (screenDc != IntPtr.Zero) _ = Win32Interop.ReleaseDC(IntPtr.Zero, screenDc);
        }
    }

    private void AudioThreadEntry()
    {
        int coHr = MediaInterop.CoInitializeEx(IntPtr.Zero, MediaInterop.COINIT_MULTITHREADED);
        try
        {
            if (_options is RecordingStartOptions opt)
            {
                if (opt.RecordSystemAudio) { var s = new WasapiAudioCapture(true); if (s.TryStart(out _)) _systemAudio = s; else s.Dispose(); }
                if (opt.RecordMicrophone) { var m = new WasapiAudioCapture(false); if (m.TryStart(out _)) _micAudio = m; else m.Dispose(); }
            }
            _audioHardwareAvailable = _systemAudio is not null || _micAudio is not null;
            _audioInitReady.Set();
            if (!_audioHardwareAvailable) return;

            _startEvent.Wait(_stopCts.Token);
            if (_stopCts.IsCancellationRequested || !_hasAudioStream) return;
            byte[] silence20Ms = AudioPcmMixer.CreateSilenceFrameBytes(AudioPumpIntervalMs);

            while (!_stopCts.IsCancellationRequested && !_stopCts.Token.WaitHandle.WaitOne(AudioPumpIntervalMs))
            {
                _ = Win32Interop.QueryPerformanceCounter(out long audioTicks);
                byte[] sys = _systemAudio?.ReadAvailablePcm48kStereo16(_systemResampler) ?? [], mic = _micAudio?.ReadAvailablePcm48kStereo16(_micResampler) ?? [];
                byte[] pcm = (sys.Length, mic.Length) switch
                {
                    (0, 0) => silence20Ms,
                    (> 0, 0) => sys,
                    (0, > 0) => mic,
                    _ => AudioPcmMixer.MixToStereo48kPcm16(sys, mic)
                };
                if (pcm.Length == 0) continue;
                int frames = pcm.Length / AudioPcmMixer.TargetBytesPerFrame;
                long dur = (long)(((Int128)frames * RecordingTimeline.HnsPerSecond) / AudioPcmMixer.TargetSampleRate);
                if (!WriteSampleBytes(_audioStreamIndex, pcm, _audioTimeline?.NextTimestampHns(audioTicks) ?? 0L, dur, out _) && (_stopCts.IsCancellationRequested || _aborted)) break;
            }
        }
        catch (OperationCanceledException) { }
        catch (Exception ex) { if (!_stopCts.IsCancellationRequested && !_aborted) SetFault($"音频混音线程异常：{ex.Message}"); }
        finally
        {
            _audioInitReady.Set();
            _systemAudio?.Dispose(); _systemAudio = null;
            _micAudio?.Dispose(); _micAudio = null;
            if (coHr is 0 or 1) MediaInterop.CoUninitialize();
        }
    }

    private bool WriteSampleBytes(uint streamIndex, byte[] data, long sampleTimeHns, long sampleDurationHns, out string? errorMessage)
    {
        errorMessage = null;
        if (_stopCts.IsCancellationRequested || _aborted) return false;
        MediaInterop.IMFSample? sample = null; MediaInterop.IMFMediaBuffer? buf = null;
        try
        {
            int hr = MediaInterop.MFCreateMemoryBuffer(checked((uint)data.Length), out buf);
            if (hr < 0 || buf is null) { errorMessage = $"分配媒体缓冲区失败 (0x{hr:X8})"; return false; }
            if ((hr = buf.Lock(out IntPtr ptr, out _, out _)) < 0 || ptr == IntPtr.Zero) { errorMessage = $"锁定媒体缓冲区失败 (0x{hr:X8})"; return false; }
            try { Marshal.Copy(data, 0, ptr, data.Length); } finally { _ = buf.Unlock(); }
            if ((hr = buf.SetCurrentLength(checked((uint)data.Length))) < 0) { errorMessage = $"设置缓冲区有效长度失败 (0x{hr:X8})"; return false; }
            if ((hr = MediaInterop.MFCreateSample(out sample)) < 0 || sample is null) { errorMessage = $"创建媒体样本失败 (0x{hr:X8})"; return false; }
            if ((hr = sample.AddBuffer(buf)) < 0 || (hr = sample.SetSampleTime(sampleTimeHns)) < 0 || (hr = sample.SetSampleDuration(Math.Max(1L, sampleDurationHns))) < 0)
            { errorMessage = $"配置媒体样本属性失败 (0x{hr:X8})"; return false; }

            lock (_writerLock)
            {
                if (_sinkWriter is null || _aborted) { errorMessage = "编码写入器已关闭"; return false; }
                hr = _sinkWriter.WriteSample(streamIndex, sample);
            }
            if (hr < 0) { errorMessage = $"IMFSinkWriter.WriteSample 失败 (0x{hr:X8})"; return false; }
            return true;
        }
        finally { MediaInterop.SafeReleaseComObject(ref buf); MediaInterop.SafeReleaseComObject(ref sample); }
    }

    private static void DrawCursorOverlay(IntPtr memDc, PixelRect region)
    {
        var ci = new Win32Interop.CURSORINFO { cbSize = (uint)Marshal.SizeOf<Win32Interop.CURSORINFO>() };
        if (!Win32Interop.GetCursorInfo(ref ci) || (ci.flags & Win32Interop.CURSOR_SHOWING) == 0 || ci.hCursor == IntPtr.Zero) return;
        int x = ci.ptScreenPos.X - region.Left, y = ci.ptScreenPos.Y - region.Top;
        if (Win32Interop.GetIconInfo(ci.hCursor, out Win32Interop.ICONINFO info))
        {
            x -= info.xHotspot; y -= info.yHotspot;
            if (info.hbmMask != IntPtr.Zero) _ = Win32Interop.DeleteObject(info.hbmMask);
            if (info.hbmColor != IntPtr.Zero) _ = Win32Interop.DeleteObject(info.hbmColor);
        }
        _ = Win32Interop.DrawIconEx(memDc, x, y, ci.hCursor, 0, 0, 0, IntPtr.Zero, Win32Interop.DI_NORMAL);
    }

    private void SetFault(string message) { _faultMessage ??= message; _isFaulted = true; }

    private void CleanupUnstarted()
    {
        _stopCts.Cancel(); _startEvent.Set(); _audioInitReady.Set();
        JoinThreadSafely(_audioThread, 500); JoinThreadSafely(_videoThread, 500);
        lock (_writerLock) MediaInterop.SafeReleaseComObject(ref _sinkWriter);
        ShutdownMediaFoundation();
    }

    private void ShutdownMediaFoundation() { if (Interlocked.Exchange(ref _mfStarted, 0) == 1) { try { _ = MediaInterop.MFShutdown(); } catch { } } }
    private static void JoinThreadSafely(Thread? t, int ms) { if (t is not null && t.IsAlive) { try { _ = t.Join(ms); } catch { } } }
    private static void TryDeletePartialFile(string path) { try { if (File.Exists(path)) File.Delete(path); } catch { } }
}
