using System.IO;
using System.Runtime.InteropServices;
using ControlForge.App.Bridge;

namespace ControlForge.App.Services;

/// <summary>
/// 基于 Media Foundation（IMFSinkWriter）+ GDI 抓屏 + WASAPI 的零 unsafe MP4 录屏引擎：
/// 支持硬件编码优先与软件编码自动兜底、30fps 视频节拍、20ms 音频混音泵与静默补帧。
/// </summary>
public sealed class MediaFoundationRecorder : IRecordingBackend
{
    private const int AudioPumpIntervalMs = 20;
    private const int DefaultVideoFps = 30;

    private readonly object _writerLock = new();
    private readonly CancellationTokenSource _stopCts = new();
    private readonly ManualResetEventSlim _startEvent = new(false);
    private readonly ManualResetEventSlim _audioInitReady = new(false);

    private RecordingStartOptions? _options;
    private MediaInterop.IMFSinkWriter? _sinkWriter;
    private uint _videoStreamIndex;
    private uint _audioStreamIndex;
    private bool _hasAudioStream;
    private int _mfStarted;
    private bool _usedHardwareEncoder;

    private long _qpcFrequency;
    private long _startTicks;
    private RecordingTimeline? _videoTimeline;
    private RecordingTimeline? _audioTimeline;

    private WasapiAudioCapture? _systemAudio;
    private WasapiAudioCapture? _micAudio;
    private volatile bool _audioHardwareAvailable;

    private Thread? _videoThread;
    private Thread? _audioThread;

    private volatile bool _aborted;
    private volatile bool _isFaulted;
    private string? _faultMessage;
    private int _disposed;

    public bool IsFaulted => _isFaulted;

    public string? FaultMessage => _faultMessage;

    public bool UsedHardwareEncoder => _usedHardwareEncoder;

    public bool Start(RecordingStartOptions options, out string? errorMessage)
    {
        ArgumentNullException.ThrowIfNull(options);

        if (string.IsNullOrWhiteSpace(options.OutputPath))
        {
            errorMessage = "录屏输出路径不能为空";
            return false;
        }

        if (options.CaptureRegion.Width < RecordingGeometry.MinRecordingWidth
            || options.CaptureRegion.Height < RecordingGeometry.MinRecordingHeight
            || (options.CaptureRegion.Width & 1) != 0
            || (options.CaptureRegion.Height & 1) != 0)
        {
            errorMessage = "录屏区域宽高必须为不小于 16 的偶数像素";
            return false;
        }

        _options = options;
        int fps = options.TargetFps > 0 ? options.TargetFps : DefaultVideoFps;

        try
        {
            string? dir = Path.GetDirectoryName(options.OutputPath);
            if (!string.IsNullOrWhiteSpace(dir))
            {
                Directory.CreateDirectory(dir);
            }

            // 1. 如需录制音频，先在 MTA 线程初始化 WASAPI，探测真实可用音轨
            bool wantsAudio = options.RecordSystemAudio || options.RecordMicrophone;
            if (wantsAudio)
            {
                _audioThread = new Thread(AudioThreadEntry)
                {
                    Name = "ControlForge-AudioPump",
                    IsBackground = true
                };
                _audioThread.SetApartmentState(ApartmentState.MTA);
                _audioThread.Start();

                _audioInitReady.Wait();
            }
            else
            {
                _audioHardwareAvailable = false;
            }

            // 2. 在 MTA 任务上初始化 Media Foundation 与 IMFSinkWriter（硬编优先 + 软编兜底）
            (bool writerOk, string? writerError) = Task.Run(() =>
                InitializeMediaFoundationWriter(options.OutputPath, options.CaptureRegion.Width, options.CaptureRegion.Height, fps, _audioHardwareAvailable))
                .GetAwaiter()
                .GetResult();

            if (!writerOk)
            {
                errorMessage = writerError ?? "初始化 Media Foundation 录屏编码器失败";
                CleanupUnstarted();
                return false;
            }

            // 3. 统一锚定 QPC 单调时钟基准
            if (!Win32Interop.QueryPerformanceFrequency(out _qpcFrequency) || _qpcFrequency <= 0)
            {
                _qpcFrequency = 10_000_000L;
            }
            _ = Win32Interop.QueryPerformanceCounter(out _startTicks);

            _videoTimeline = new RecordingTimeline(_qpcFrequency, _startTicks);
            _audioTimeline = new RecordingTimeline(_qpcFrequency, _startTicks);

            // 4. 启动视频采集线程并放行音视频同步起跑
            _videoThread = new Thread(VideoThreadEntry)
            {
                Name = "ControlForge-VideoCapture",
                IsBackground = true
            };
            _videoThread.SetApartmentState(ApartmentState.MTA);
            _videoThread.Start();

            _startEvent.Set();
            errorMessage = null;
            return true;
        }
        catch (Exception ex)
        {
            errorMessage = $"启动录屏引擎失败：{ex.Message}";
            CleanupUnstarted();
            return false;
        }
    }

    public bool FinalizeRecording(out string? errorMessage)
    {
        _stopCts.Cancel();
        _startEvent.Set();

        JoinThreadSafely(_videoThread, 2000);
        JoinThreadSafely(_audioThread, 2000);

        if (_aborted)
        {
            errorMessage = "录屏已被强制中止";
            return false;
        }

        int coHr = MediaInterop.CoInitializeEx(IntPtr.Zero, MediaInterop.COINIT_MULTITHREADED);
        bool coOwned = coHr == 0 || coHr == 1;
        try
        {
            int hr = 0;
            lock (_writerLock)
            {
                if (_aborted)
                {
                    errorMessage = "录屏已被强制中止";
                    return false;
                }

                if (_sinkWriter is not null)
                {
                    hr = _sinkWriter.Finalize();
                    MediaInterop.SafeReleaseComObject(ref _sinkWriter);
                }
            }

            ShutdownMediaFoundation();

            if (hr < 0)
            {
                errorMessage = $"MP4 封装收尾失败 (0x{hr:X8})";
                return false;
            }

            if (_isFaulted)
            {
                errorMessage = _faultMessage ?? "录制过程中发生硬件或编码异常";
                return false;
            }

            if (_options is not null
                && (!File.Exists(_options.OutputPath) || new FileInfo(_options.OutputPath).Length == 0))
            {
                errorMessage = "录屏文件未能正常写入或文件为空";
                return false;
            }

            errorMessage = null;
            return true;
        }
        catch (Exception ex)
        {
            errorMessage = $"停录收尾异常：{ex.Message}";
            return false;
        }
        finally
        {
            if (coOwned)
            {
                MediaInterop.CoUninitialize();
            }
        }
    }

    public void ForceAbort()
    {
        _aborted = true;
        _stopCts.Cancel();
        _startEvent.Set();

        // 急救中止绝不阻塞等待可能卡死的 IMFSinkWriter.Finalize()
        JoinThreadSafely(_videoThread, 250);
        JoinThreadSafely(_audioThread, 250);

        _systemAudio?.Dispose();
        _systemAudio = null;
        _micAudio?.Dispose();
        _micAudio = null;

        if (Monitor.TryEnter(_writerLock, 50))
        {
            try
            {
                MediaInterop.SafeReleaseComObject(ref _sinkWriter);
            }
            finally
            {
                Monitor.Exit(_writerLock);
            }
        }

        ShutdownMediaFoundation();
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0)
        {
            return;
        }

        if (!_aborted)
        {
            _stopCts.Cancel();
            _startEvent.Set();
            JoinThreadSafely(_videoThread, 250);
            JoinThreadSafely(_audioThread, 250);
        }

        _systemAudio?.Dispose();
        _systemAudio = null;
        _micAudio?.Dispose();
        _micAudio = null;

        if (Monitor.TryEnter(_writerLock, 50))
        {
            try
            {
                MediaInterop.SafeReleaseComObject(ref _sinkWriter);
            }
            finally
            {
                Monitor.Exit(_writerLock);
            }
        }

        ShutdownMediaFoundation();

        _startEvent.Dispose();
        _audioInitReady.Dispose();
        _stopCts.Dispose();
    }

    private (bool Ok, string? Error) InitializeMediaFoundationWriter(
        string outputPath,
        int width,
        int height,
        int fps,
        bool includeAudio)
    {
        int coHr = MediaInterop.CoInitializeEx(IntPtr.Zero, MediaInterop.COINIT_MULTITHREADED);
        bool coOwned = coHr == 0 || coHr == 1;
        try
        {
            int hr = MediaInterop.MFStartup(MediaInterop.MF_VERSION, MediaInterop.MFSTARTUP_NOSOCKET);
            if (hr < 0)
            {
                return (false, $"Media Foundation 启动失败 (0x{hr:X8})");
            }
            Interlocked.Exchange(ref _mfStarted, 1);

            // 先尝试硬编（MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS = 1）
            if (TryCreateConfiguredSinkWriter(
                outputPath,
                width,
                height,
                fps,
                includeAudio,
                enableHardwareTransforms: true,
                out MediaInterop.IMFSinkWriter? hwWriter,
                out uint hwVideoIdx,
                out uint hwAudioIdx,
                out string? hwErr))
            {
                _sinkWriter = hwWriter;
                _videoStreamIndex = hwVideoIdx;
                _audioStreamIndex = hwAudioIdx;
                _hasAudioStream = includeAudio;
                _usedHardwareEncoder = true;
                return (true, null);
            }

            // 硬编失败时清理残留半成品文件并自动回退软件 H.264 编码器
            TryDeletePartialFile(outputPath);

            if (TryCreateConfiguredSinkWriter(
                outputPath,
                width,
                height,
                fps,
                includeAudio,
                enableHardwareTransforms: false,
                out MediaInterop.IMFSinkWriter? swWriter,
                out uint swVideoIdx,
                out uint swAudioIdx,
                out string? swErr))
            {
                _sinkWriter = swWriter;
                _videoStreamIndex = swVideoIdx;
                _audioStreamIndex = swAudioIdx;
                _hasAudioStream = includeAudio;
                _usedHardwareEncoder = false;
                return (true, null);
            }

            return (false, swErr ?? hwErr ?? "初始化 H.264 编码器失败");
        }
        finally
        {
            if (coOwned)
            {
                MediaInterop.CoUninitialize();
            }
        }
    }

    private static bool TryCreateConfiguredSinkWriter(
        string outputPath,
        int width,
        int height,
        int fps,
        bool includeAudio,
        bool enableHardwareTransforms,
        out MediaInterop.IMFSinkWriter? sinkWriter,
        out uint videoStreamIndex,
        out uint audioStreamIndex,
        out string? errorMessage)
    {
        sinkWriter = null;
        videoStreamIndex = 0;
        audioStreamIndex = 0;

        MediaInterop.IMFAttributes? writerAttrs = null;
        MediaInterop.IMFSinkWriter? writer = null;
        MediaInterop.IMFMediaType? videoOutType = null;
        MediaInterop.IMFMediaType? videoInType = null;
        MediaInterop.IMFMediaType? audioOutType = null;
        MediaInterop.IMFMediaType? audioInType = null;

        try
        {
            int hr = MediaInterop.MFCreateAttributes(out writerAttrs, 2);
            if (hr < 0 || writerAttrs is null)
            {
                errorMessage = $"创建 SinkWriter 属性失败 (0x{hr:X8})";
                return false;
            }

            Guid hwKey = MediaInterop.MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS;
            hr = writerAttrs.SetUINT32(ref hwKey, enableHardwareTransforms ? 1u : 0u);
            if (hr < 0)
            {
                errorMessage = $"设置编码加速属性失败 (0x{hr:X8})";
                return false;
            }

            hr = MediaInterop.MFCreateSinkWriterFromURL(outputPath, IntPtr.Zero, writerAttrs, out writer);
            if (hr < 0 || writer is null)
            {
                errorMessage = $"创建 MP4 SinkWriter 失败 (0x{hr:X8})";
                return false;
            }

            // 配置视频输出流（H.264）
            hr = MediaInterop.MFCreateMediaType(out videoOutType);
            if (hr < 0 || videoOutType is null)
            {
                errorMessage = $"创建视频输出媒体类型失败 (0x{hr:X8})";
                return false;
            }

            uint bitrate = (uint)Math.Clamp((long)width * height * 6L, 4_000_000L, 16_000_000L);
            if (!TryConfigureVideoOutputType(videoOutType, width, height, fps, bitrate, out hr))
            {
                errorMessage = $"配置 H.264 视频输出参数失败 (0x{hr:X8})";
                return false;
            }

            hr = writer.AddStream(videoOutType, out videoStreamIndex);
            if (hr < 0)
            {
                errorMessage = $"添加 H.264 视频流失败 (0x{hr:X8})";
                return false;
            }

            // 配置视频输入流（Top-down RGB32 / BGRA）
            hr = MediaInterop.MFCreateMediaType(out videoInType);
            if (hr < 0 || videoInType is null)
            {
                errorMessage = $"创建视频输入媒体类型失败 (0x{hr:X8})";
                return false;
            }

            if (!TryConfigureVideoInputType(videoInType, width, height, fps, out hr))
            {
                errorMessage = $"配置 RGB32 视频输入参数失败 (0x{hr:X8})";
                return false;
            }

            hr = writer.SetInputMediaType(videoStreamIndex, videoInType, null);
            if (hr < 0)
            {
                errorMessage = $"绑定 H.264 编码输入格式失败 (0x{hr:X8})";
                return false;
            }

            // 配置单路立体声 AAC 192kbps 音轨（48000 Hz / 2ch / 16-bit PCM 输入）
            if (includeAudio)
            {
                hr = MediaInterop.MFCreateMediaType(out audioOutType);
                if (hr < 0 || audioOutType is null)
                {
                    errorMessage = $"创建音频输出媒体类型失败 (0x{hr:X8})";
                    return false;
                }

                if (!TryConfigureAudioOutputType(audioOutType, out hr))
                {
                    errorMessage = $"配置 AAC 音频输出参数失败 (0x{hr:X8})";
                    return false;
                }

                hr = writer.AddStream(audioOutType, out audioStreamIndex);
                if (hr < 0)
                {
                    errorMessage = $"添加 AAC 音频流失败 (0x{hr:X8})";
                    return false;
                }

                hr = MediaInterop.MFCreateMediaType(out audioInType);
                if (hr < 0 || audioInType is null)
                {
                    errorMessage = $"创建音频输入媒体类型失败 (0x{hr:X8})";
                    return false;
                }

                if (!TryConfigureAudioInputType(audioInType, out hr))
                {
                    errorMessage = $"配置 PCM 音频输入参数失败 (0x{hr:X8})";
                    return false;
                }

                hr = writer.SetInputMediaType(audioStreamIndex, audioInType, null);
                if (hr < 0)
                {
                    errorMessage = $"绑定 AAC 编码输入格式失败 (0x{hr:X8})";
                    return false;
                }
            }

            hr = writer.BeginWriting();
            if (hr < 0)
            {
                errorMessage = $"启动 MP4 写入管线失败 (0x{hr:X8})";
                return false;
            }

            sinkWriter = writer;
            writer = null;
            errorMessage = null;
            return true;
        }
        catch (Exception ex)
        {
            errorMessage = $"配置 Media Foundation 异常：{ex.Message}";
            return false;
        }
        finally
        {
            MediaInterop.SafeReleaseComObject(ref audioInType);
            MediaInterop.SafeReleaseComObject(ref audioOutType);
            MediaInterop.SafeReleaseComObject(ref videoInType);
            MediaInterop.SafeReleaseComObject(ref videoOutType);
            MediaInterop.SafeReleaseComObject(ref writer);
            MediaInterop.SafeReleaseComObject(ref writerAttrs);
        }
    }

    private static bool TryConfigureVideoOutputType(
        MediaInterop.IMFMediaType type,
        int width,
        int height,
        int fps,
        uint bitrate,
        out int hr)
    {
        Guid majorKey = MediaInterop.MF_MT_MAJOR_TYPE;
        Guid majorVal = MediaInterop.MFMediaType_Video;
        hr = type.SetGUID(ref majorKey, ref majorVal);
        if (hr < 0) return false;

        Guid subKey = MediaInterop.MF_MT_SUBTYPE;
        Guid subVal = MediaInterop.MFVideoFormat_H264;
        hr = type.SetGUID(ref subKey, ref subVal);
        if (hr < 0) return false;

        Guid bitrateKey = MediaInterop.MF_MT_AVG_BITRATE;
        hr = type.SetUINT32(ref bitrateKey, bitrate);
        if (hr < 0) return false;

        Guid interlaceKey = MediaInterop.MF_MT_INTERLACE_MODE;
        hr = type.SetUINT32(ref interlaceKey, MediaInterop.MFVideoInterlace_Progressive);
        if (hr < 0) return false;

        hr = MediaInterop.MFSetAttributeSize(type, MediaInterop.MF_MT_FRAME_SIZE, (uint)width, (uint)height);
        if (hr < 0) return false;

        hr = MediaInterop.MFSetAttributeRatio(type, MediaInterop.MF_MT_FRAME_RATE, (uint)fps, 1);
        if (hr < 0) return false;

        hr = MediaInterop.MFSetAttributeRatio(type, MediaInterop.MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
        return hr >= 0;
    }

    private static bool TryConfigureVideoInputType(
        MediaInterop.IMFMediaType type,
        int width,
        int height,
        int fps,
        out int hr)
    {
        Guid majorKey = MediaInterop.MF_MT_MAJOR_TYPE;
        Guid majorVal = MediaInterop.MFMediaType_Video;
        hr = type.SetGUID(ref majorKey, ref majorVal);
        if (hr < 0) return false;

        Guid subKey = MediaInterop.MF_MT_SUBTYPE;
        Guid subVal = MediaInterop.MFVideoFormat_RGB32;
        hr = type.SetGUID(ref subKey, ref subVal);
        if (hr < 0) return false;

        Guid interlaceKey = MediaInterop.MF_MT_INTERLACE_MODE;
        hr = type.SetUINT32(ref interlaceKey, MediaInterop.MFVideoInterlace_Progressive);
        if (hr < 0) return false;

        Guid indepKey = MediaInterop.MF_MT_ALL_SAMPLES_INDEPENDENT;
        hr = type.SetUINT32(ref indepKey, 1);
        if (hr < 0) return false;

        // 正步长（width * 4）明确标识 top-down DIB，与 GetDIBits(biHeight = -height) 对齐
        Guid strideKey = MediaInterop.MF_MT_DEFAULT_STRIDE;
        hr = type.SetUINT32(ref strideKey, checked((uint)(width * 4)));
        if (hr < 0) return false;

        hr = MediaInterop.MFSetAttributeSize(type, MediaInterop.MF_MT_FRAME_SIZE, (uint)width, (uint)height);
        if (hr < 0) return false;

        hr = MediaInterop.MFSetAttributeRatio(type, MediaInterop.MF_MT_FRAME_RATE, (uint)fps, 1);
        if (hr < 0) return false;

        hr = MediaInterop.MFSetAttributeRatio(type, MediaInterop.MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
        return hr >= 0;
    }

    private static bool TryConfigureAudioOutputType(MediaInterop.IMFMediaType type, out int hr)
    {
        Guid majorKey = MediaInterop.MF_MT_MAJOR_TYPE;
        Guid majorVal = MediaInterop.MFMediaType_Audio;
        hr = type.SetGUID(ref majorKey, ref majorVal);
        if (hr < 0) return false;

        Guid subKey = MediaInterop.MF_MT_SUBTYPE;
        Guid subVal = MediaInterop.MFAudioFormat_AAC;
        hr = type.SetGUID(ref subKey, ref subVal);
        if (hr < 0) return false;

        Guid bitsKey = MediaInterop.MF_MT_AUDIO_BITS_PER_SAMPLE;
        hr = type.SetUINT32(ref bitsKey, AudioPcmMixer.TargetBitsPerSample);
        if (hr < 0) return false;

        Guid spsKey = MediaInterop.MF_MT_AUDIO_SAMPLES_PER_SECOND;
        hr = type.SetUINT32(ref spsKey, AudioPcmMixer.TargetSampleRate);
        if (hr < 0) return false;

        Guid chKey = MediaInterop.MF_MT_AUDIO_NUM_CHANNELS;
        hr = type.SetUINT32(ref chKey, AudioPcmMixer.TargetChannels);
        if (hr < 0) return false;

        // 192 kbps = 24000 bytes/sec
        Guid bpsKey = MediaInterop.MF_MT_AUDIO_AVG_BYTES_PER_SECOND;
        hr = type.SetUINT32(ref bpsKey, 24000);
        if (hr < 0) return false;

        // Raw AAC payload for MP4 container
        Guid payloadKey = MediaInterop.MF_MT_AAC_PAYLOAD_TYPE;
        hr = type.SetUINT32(ref payloadKey, 0);
        if (hr < 0) return false;

        Guid profileKey = MediaInterop.MF_MT_AAC_AUDIO_PROFILE_LEVEL_INDICATION;
        hr = type.SetUINT32(ref profileKey, 0x29);
        return hr >= 0;
    }

    private static bool TryConfigureAudioInputType(MediaInterop.IMFMediaType type, out int hr)
    {
        Guid majorKey = MediaInterop.MF_MT_MAJOR_TYPE;
        Guid majorVal = MediaInterop.MFMediaType_Audio;
        hr = type.SetGUID(ref majorKey, ref majorVal);
        if (hr < 0) return false;

        Guid subKey = MediaInterop.MF_MT_SUBTYPE;
        Guid subVal = MediaInterop.MFAudioFormat_PCM;
        hr = type.SetGUID(ref subKey, ref subVal);
        if (hr < 0) return false;

        Guid bitsKey = MediaInterop.MF_MT_AUDIO_BITS_PER_SAMPLE;
        hr = type.SetUINT32(ref bitsKey, AudioPcmMixer.TargetBitsPerSample);
        if (hr < 0) return false;

        Guid spsKey = MediaInterop.MF_MT_AUDIO_SAMPLES_PER_SECOND;
        hr = type.SetUINT32(ref spsKey, AudioPcmMixer.TargetSampleRate);
        if (hr < 0) return false;

        Guid chKey = MediaInterop.MF_MT_AUDIO_NUM_CHANNELS;
        hr = type.SetUINT32(ref chKey, AudioPcmMixer.TargetChannels);
        if (hr < 0) return false;

        Guid alignKey = MediaInterop.MF_MT_AUDIO_BLOCK_ALIGNMENT;
        hr = type.SetUINT32(ref alignKey, AudioPcmMixer.TargetBytesPerFrame);
        if (hr < 0) return false;

        Guid bpsKey = MediaInterop.MF_MT_AUDIO_AVG_BYTES_PER_SECOND;
        hr = type.SetUINT32(ref bpsKey, AudioPcmMixer.TargetSampleRate * AudioPcmMixer.TargetBytesPerFrame);
        if (hr < 0) return false;

        Guid indepKey = MediaInterop.MF_MT_ALL_SAMPLES_INDEPENDENT;
        hr = type.SetUINT32(ref indepKey, 1);
        return hr >= 0;
    }

    private void VideoThreadEntry()
    {
        int coHr = MediaInterop.CoInitializeEx(IntPtr.Zero, MediaInterop.COINIT_MULTITHREADED);
        bool coOwned = coHr == 0 || coHr == 1;
        try
        {
            RunVideoCaptureLoop();
        }
        finally
        {
            if (coOwned)
            {
                MediaInterop.CoUninitialize();
            }
        }
    }

    private void RunVideoCaptureLoop()
    {
        RecordingStartOptions? options = _options;
        if (options is null)
        {
            return;
        }

        PixelRect region = options.CaptureRegion;
        int width = region.Width;
        int height = region.Height;
        int fps = options.TargetFps > 0 ? options.TargetFps : DefaultVideoFps;
        long frameIntervalTicks = Math.Max(1L, _qpcFrequency / fps);
        long frameDurationHns = RecordingTimeline.HnsPerSecond / fps;

        IntPtr screenDc = IntPtr.Zero;
        IntPtr memDc = IntPtr.Zero;
        IntPtr hBitmap = IntPtr.Zero;
        IntPtr oldBitmap = IntPtr.Zero;

        try
        {
            screenDc = Win32Interop.GetDC(IntPtr.Zero);
            memDc = Win32Interop.CreateCompatibleDC(screenDc);
            hBitmap = Win32Interop.CreateCompatibleBitmap(screenDc, width, height);
            if (screenDc == IntPtr.Zero || memDc == IntPtr.Zero || hBitmap == IntPtr.Zero)
            {
                SetFault("初始化 GDI 屏幕抓取资源失败");
                return;
            }

            oldBitmap = Win32Interop.SelectObject(memDc, hBitmap);
            if (oldBitmap == IntPtr.Zero)
            {
                SetFault("绑定兼容位图到内存 DC 失败");
                return;
            }

            int stride = checked(width * 4);
            int byteCount = checked(stride * height);
            var pixelBuffer = new byte[byteCount];
            var bmi = new Win32Interop.BITMAPINFO
            {
                bmiHeader = new Win32Interop.BITMAPINFOHEADER
                {
                    biSize = (uint)Marshal.SizeOf<Win32Interop.BITMAPINFOHEADER>(),
                    biWidth = width,
                    biHeight = -height,
                    biPlanes = 1,
                    biBitCount = 32,
                    biCompression = Win32Interop.BI_RGB,
                    biSizeImage = (uint)byteCount
                }
            };

            _startEvent.Wait(_stopCts.Token);
            long frameIndex = 0;

            while (!_stopCts.IsCancellationRequested)
            {
                _ = Win32Interop.QueryPerformanceCounter(out long frameTicks);

                bool bltOk = Win32Interop.BitBlt(
                    memDc,
                    0,
                    0,
                    width,
                    height,
                    screenDc,
                    region.Left,
                    region.Top,
                    Win32Interop.SRCCOPY | Win32Interop.CAPTUREBLT);
                if (!bltOk)
                {
                    SetFault("GDI 屏幕抓帧失败");
                    break;
                }

                if (options.ShowClicks)
                {
                    DrawCursorOverlay(memDc, region);
                }

                // GetDIBits 前必须暂离 DC 选区
                _ = Win32Interop.SelectObject(memDc, oldBitmap);
                int scanLines = Win32Interop.GetDIBits(
                    memDc,
                    hBitmap,
                    0,
                    (uint)height,
                    pixelBuffer,
                    ref bmi,
                    Win32Interop.DIB_RGB_COLORS);
                _ = Win32Interop.SelectObject(memDc, hBitmap);

                if (scanLines <= 0)
                {
                    SetFault("读取 32 位视频帧像素失败");
                    break;
                }

                long sampleTime = _videoTimeline?.NextTimestampHns(frameTicks) ?? 0L;
                if (!WriteSampleBytes(_videoStreamIndex, pixelBuffer, sampleTime, frameDurationHns, out string? writeErr))
                {
                    if (!_stopCts.IsCancellationRequested && !_aborted)
                    {
                        SetFault(writeErr ?? "写入 H.264 视频样本失败");
                    }
                    break;
                }

                frameIndex++;
                long nextTargetTicks = _startTicks + frameIndex * frameIntervalTicks;
                _ = Win32Interop.QueryPerformanceCounter(out long afterTicks);
                long remainingTicks = nextTargetTicks - afterTicks;
                if (remainingTicks > 0)
                {
                    int waitMs = (int)Math.Clamp((remainingTicks * 1000L) / _qpcFrequency, 1L, 100L);
                    if (_stopCts.Token.WaitHandle.WaitOne(waitMs))
                    {
                        break;
                    }
                }
            }
        }
        catch (OperationCanceledException)
        {
            // 正常停止信号
        }
        catch (Exception ex)
        {
            if (!_stopCts.IsCancellationRequested && !_aborted)
            {
                SetFault($"视频捕获线程异常：{ex.Message}");
            }
        }
        finally
        {
            if (memDc != IntPtr.Zero && oldBitmap != IntPtr.Zero)
            {
                _ = Win32Interop.SelectObject(memDc, oldBitmap);
            }

            if (hBitmap != IntPtr.Zero)
            {
                _ = Win32Interop.DeleteObject(hBitmap);
            }

            if (memDc != IntPtr.Zero)
            {
                _ = Win32Interop.DeleteDC(memDc);
            }

            if (screenDc != IntPtr.Zero)
            {
                _ = Win32Interop.ReleaseDC(IntPtr.Zero, screenDc);
            }
        }
    }

    private void AudioThreadEntry()
    {
        int coHr = MediaInterop.CoInitializeEx(IntPtr.Zero, MediaInterop.COINIT_MULTITHREADED);
        bool coOwned = coHr == 0 || coHr == 1;

        try
        {
            RecordingStartOptions? options = _options;
            if (options is not null)
            {
                if (options.RecordSystemAudio)
                {
                    var sys = new WasapiAudioCapture(isLoopback: true);
                    if (sys.TryStart(out _))
                    {
                        _systemAudio = sys;
                    }
                    else
                    {
                        sys.Dispose();
                    }
                }

                if (options.RecordMicrophone)
                {
                    var mic = new WasapiAudioCapture(isLoopback: false);
                    if (mic.TryStart(out _))
                    {
                        _micAudio = mic;
                    }
                    else
                    {
                        mic.Dispose();
                    }
                }
            }

            _audioHardwareAvailable = _systemAudio is not null || _micAudio is not null;
            _audioInitReady.Set();

            if (!_audioHardwareAvailable)
            {
                return;
            }

            _startEvent.Wait(_stopCts.Token);
            if (_stopCts.IsCancellationRequested || !_hasAudioStream)
            {
                return;
            }

            byte[] cachedSilence20Ms = AudioPcmMixer.CreateSilenceFrameBytes(AudioPumpIntervalMs);

            while (!_stopCts.IsCancellationRequested)
            {
                if (_stopCts.Token.WaitHandle.WaitOne(AudioPumpIntervalMs))
                {
                    break;
                }

                _ = Win32Interop.QueryPerformanceCounter(out long audioTicks);

                byte[] sysBytes = _systemAudio?.ReadAvailablePcm48kStereo16() ?? [];
                byte[] micBytes = _micAudio?.ReadAvailablePcm48kStereo16() ?? [];

                byte[] pcmOut;
                if (sysBytes.Length == 0 && micBytes.Length == 0)
                {
                    // WASAPI 静默无包期填充精确 20ms 静音帧，保证时间轴不漂移断层
                    pcmOut = cachedSilence20Ms;
                }
                else if (sysBytes.Length > 0 && micBytes.Length == 0)
                {
                    pcmOut = sysBytes;
                }
                else if (micBytes.Length > 0 && sysBytes.Length == 0)
                {
                    pcmOut = micBytes;
                }
                else
                {
                    pcmOut = AudioPcmMixer.MixToStereo48kPcm16(sysBytes, micBytes);
                }

                if (pcmOut.Length == 0)
                {
                    continue;
                }

                int frameCount = pcmOut.Length / AudioPcmMixer.TargetBytesPerFrame;
                long sampleTime = _audioTimeline?.NextTimestampHns(audioTicks) ?? 0L;
                long sampleDuration = (long)(((Int128)frameCount * RecordingTimeline.HnsPerSecond) / AudioPcmMixer.TargetSampleRate);

                if (!WriteSampleBytes(_audioStreamIndex, pcmOut, sampleTime, sampleDuration, out _))
                {
                    if (_stopCts.IsCancellationRequested || _aborted)
                    {
                        break;
                    }
                }
            }
        }
        catch (OperationCanceledException)
        {
            // 正常取消退出
        }
        catch (Exception ex)
        {
            if (!_stopCts.IsCancellationRequested && !_aborted)
            {
                SetFault($"音频混音线程异常：{ex.Message}");
            }
        }
        finally
        {
            _audioInitReady.Set();
            _systemAudio?.Dispose();
            _systemAudio = null;
            _micAudio?.Dispose();
            _micAudio = null;

            if (coOwned)
            {
                MediaInterop.CoUninitialize();
            }
        }
    }

    private bool WriteSampleBytes(
        uint streamIndex,
        byte[] data,
        long sampleTimeHns,
        long sampleDurationHns,
        out string? errorMessage)
    {
        if (_stopCts.IsCancellationRequested || _aborted)
        {
            errorMessage = null;
            return false;
        }

        MediaInterop.IMFSample? sample = null;
        MediaInterop.IMFMediaBuffer? buffer = null;

        try
        {
            int hr = MediaInterop.MFCreateMemoryBuffer(checked((uint)data.Length), out buffer);
            if (hr < 0 || buffer is null)
            {
                errorMessage = $"分配媒体缓冲区失败 (0x{hr:X8})";
                return false;
            }

            hr = buffer.Lock(out IntPtr bufferPtr, out _, out _);
            if (hr < 0 || bufferPtr == IntPtr.Zero)
            {
                errorMessage = $"锁定媒体缓冲区失败 (0x{hr:X8})";
                return false;
            }

            try
            {
                Marshal.Copy(data, 0, bufferPtr, data.Length);
            }
            finally
            {
                _ = buffer.Unlock();
            }

            hr = buffer.SetCurrentLength(checked((uint)data.Length));
            if (hr < 0)
            {
                errorMessage = $"设置缓冲区有效长度失败 (0x{hr:X8})";
                return false;
            }

            hr = MediaInterop.MFCreateSample(out sample);
            if (hr < 0 || sample is null)
            {
                errorMessage = $"创建媒体样本失败 (0x{hr:X8})";
                return false;
            }

            hr = sample.AddBuffer(buffer);
            if (hr < 0)
            {
                errorMessage = $"绑定样本缓冲区失败 (0x{hr:X8})";
                return false;
            }

            hr = sample.SetSampleTime(sampleTimeHns);
            if (hr < 0)
            {
                errorMessage = $"设置样本时间戳失败 (0x{hr:X8})";
                return false;
            }

            hr = sample.SetSampleDuration(Math.Max(1L, sampleDurationHns));
            if (hr < 0)
            {
                errorMessage = $"设置样本时长失败 (0x{hr:X8})";
                return false;
            }

            lock (_writerLock)
            {
                if (_sinkWriter is null || _aborted)
                {
                    errorMessage = "编码写入器已关闭";
                    return false;
                }

                hr = _sinkWriter.WriteSample(streamIndex, sample);
            }

            if (hr < 0)
            {
                errorMessage = $"IMFSinkWriter.WriteSample 失败 (0x{hr:X8})";
                return false;
            }

            errorMessage = null;
            return true;
        }
        finally
        {
            MediaInterop.SafeReleaseComObject(ref buffer);
            MediaInterop.SafeReleaseComObject(ref sample);
        }
    }

    private static void DrawCursorOverlay(IntPtr memDc, PixelRect region)
    {
        var ci = new Win32Interop.CURSORINFO
        {
            cbSize = (uint)Marshal.SizeOf<Win32Interop.CURSORINFO>()
        };

        if (!Win32Interop.GetCursorInfo(ref ci)
            || (ci.flags & Win32Interop.CURSOR_SHOWING) == 0
            || ci.hCursor == IntPtr.Zero)
        {
            return;
        }

        int drawX = ci.ptScreenPos.X - region.Left;
        int drawY = ci.ptScreenPos.Y - region.Top;

        if (Win32Interop.GetIconInfo(ci.hCursor, out Win32Interop.ICONINFO iconInfo))
        {
            drawX -= iconInfo.xHotspot;
            drawY -= iconInfo.yHotspot;

            if (iconInfo.hbmMask != IntPtr.Zero)
            {
                _ = Win32Interop.DeleteObject(iconInfo.hbmMask);
            }

            if (iconInfo.hbmColor != IntPtr.Zero)
            {
                _ = Win32Interop.DeleteObject(iconInfo.hbmColor);
            }
        }

        _ = Win32Interop.DrawIconEx(
            memDc,
            drawX,
            drawY,
            ci.hCursor,
            0,
            0,
            0,
            IntPtr.Zero,
            Win32Interop.DI_NORMAL);
    }

    private void SetFault(string message)
    {
        _faultMessage ??= message;
        _isFaulted = true;
    }

    private void CleanupUnstarted()
    {
        _stopCts.Cancel();
        _startEvent.Set();
        _audioInitReady.Set();
        JoinThreadSafely(_audioThread, 500);
        JoinThreadSafely(_videoThread, 500);

        lock (_writerLock)
        {
            MediaInterop.SafeReleaseComObject(ref _sinkWriter);
        }

        ShutdownMediaFoundation();
    }

    private void ShutdownMediaFoundation()
    {
        if (Interlocked.Exchange(ref _mfStarted, 0) == 1)
        {
            try
            {
                _ = MediaInterop.MFShutdown();
            }
            catch
            {
                // 清理阶段容错
            }
        }
    }

    private static void JoinThreadSafely(Thread? thread, int timeoutMs)
    {
        if (thread is not null && thread.IsAlive)
        {
            try
            {
                _ = thread.Join(timeoutMs);
            }
            catch
            {
                // 忽略线程状态竞态
            }
        }
    }

    private static void TryDeletePartialFile(string path)
    {
        try
        {
            if (File.Exists(path))
            {
                File.Delete(path);
            }
        }
        catch
        {
            // 清理临时半成品容错
        }
    }
}
