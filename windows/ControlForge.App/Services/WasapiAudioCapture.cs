using System.IO;
using System.Runtime.InteropServices;
using ControlForge.App.Bridge;

namespace ControlForge.App.Services;

/// <summary>
/// 基于 Windows 原生 WASAPI 的音频采集器：
/// 支持免虚拟声卡系统内录（eRender + AUDCLNT_STREAMFLAGS_LOOPBACK）与麦克风采集（eCapture），
/// 硬件缺失或权限受限时优雅降级并在 finally 中释放全部 COM 对象。
/// </summary>
public sealed class WasapiAudioCapture : IDisposable
{
    private readonly bool _isLoopback;
    private readonly object _sync = new();

    private MediaInterop.IMMDeviceEnumerator? _enumerator;
    private MediaInterop.IMMDevice? _device;
    private MediaInterop.IAudioClient? _audioClient;
    private MediaInterop.IAudioCaptureClient? _captureClient;
    private bool _isActive;
    private bool _disposed;

    public WasapiAudioCapture(bool isLoopback)
    {
        _isLoopback = isLoopback;
    }

    public bool IsLoopback => _isLoopback;

    public bool IsActive
    {
        get
        {
            lock (_sync)
            {
                return _isActive;
            }
        }
    }

    public bool DeviceLost { get; private set; }

    public AudioPcmFormat DeviceFormat { get; private set; }

    /// <summary>
    /// 初始化并启动 WASAPI 采集流。设备缺失、权限拒绝或不支持格式时返回 false，不抛出异常。
    /// </summary>
    public bool TryStart(out string? errorMessage)
    {
        lock (_sync)
        {
            if (_disposed)
            {
                errorMessage = "音频采集器已释放";
                return false;
            }

            if (_isActive)
            {
                errorMessage = null;
                return true;
            }

            DeviceLost = false;
            IntPtr mixFormatPtr = IntPtr.Zero;

            try
            {
                Guid clsid = MediaInterop.CLSID_MMDeviceEnumerator;
                Guid iidEnum = MediaInterop.IID_IMMDeviceEnumerator;
                int hr = MediaInterop.CoCreateInstance(
                    ref clsid,
                    IntPtr.Zero,
                    MediaInterop.CLSCTX_ALL,
                    ref iidEnum,
                    out object? enumObj);
                if (hr < 0 || enumObj is not MediaInterop.IMMDeviceEnumerator enumerator)
                {
                    errorMessage = $"创建 MMDeviceEnumerator 失败 (0x{hr:X8})";
                    ReleaseAllComObjectsLocked();
                    return false;
                }

                _enumerator = enumerator;

                int dataFlow = _isLoopback
                    ? MediaInterop.EDataFlow_eRender
                    : MediaInterop.EDataFlow_eCapture;
                int primaryRole = MediaInterop.ERole_eConsole;
                int fallbackRole = _isLoopback
                    ? MediaInterop.ERole_eMultimedia
                    : MediaInterop.ERole_eCommunications;

                hr = _enumerator.GetDefaultAudioEndpoint(dataFlow, primaryRole, out MediaInterop.IMMDevice? device);
                if (hr < 0 || device is null)
                {
                    hr = _enumerator.GetDefaultAudioEndpoint(dataFlow, fallbackRole, out device);
                }

                if (hr < 0 || device is null)
                {
                    errorMessage = _isLoopback
                        ? $"未检测到可用的默认系统播放设备 (0x{hr:X8})"
                        : $"未检测到可用的默认麦克风设备 (0x{hr:X8})";
                    ReleaseAllComObjectsLocked();
                    return false;
                }

                _device = device;

                Guid iidAudioClient = MediaInterop.IID_IAudioClient;
                hr = _device.Activate(
                    ref iidAudioClient,
                    MediaInterop.CLSCTX_ALL,
                    IntPtr.Zero,
                    out object? clientObj);
                if (hr < 0 || clientObj is not MediaInterop.IAudioClient audioClient)
                {
                    errorMessage = $"激活 IAudioClient 失败 (0x{hr:X8})";
                    ReleaseAllComObjectsLocked();
                    return false;
                }

                _audioClient = audioClient;

                hr = _audioClient.GetMixFormat(out mixFormatPtr);
                if (hr < 0 || mixFormatPtr == IntPtr.Zero)
                {
                    errorMessage = $"读取设备原生 WAVEFORMATEX 失败 (0x{hr:X8})";
                    ReleaseAllComObjectsLocked();
                    return false;
                }

                if (!TryParseWaveFormat(mixFormatPtr, out AudioPcmFormat parsedFormat))
                {
                    errorMessage = "不支持的设备原生音频格式";
                    ReleaseAllComObjectsLocked();
                    return false;
                }

                DeviceFormat = parsedFormat;

                // 100ms 共享模式缓冲，配合 20ms 音频泵平稳排包
                const long bufferDurationHns = 1_000_000L;
                uint streamFlags = _isLoopback ? MediaInterop.AUDCLNT_STREAMFLAGS_LOOPBACK : 0U;

                hr = _audioClient.Initialize(
                    MediaInterop.AUDCLNT_SHAREMODE_SHARED,
                    streamFlags,
                    bufferDurationHns,
                    0,
                    mixFormatPtr,
                    IntPtr.Zero);
                if (hr < 0)
                {
                    errorMessage = _isLoopback
                        ? $"初始化 WASAPI Loopback 失败 (0x{hr:X8})"
                        : $"初始化 WASAPI 麦克风采集失败 (0x{hr:X8})";
                    ReleaseAllComObjectsLocked();
                    return false;
                }

                Guid iidCapture = MediaInterop.IID_IAudioCaptureClient;
                hr = _audioClient.GetService(ref iidCapture, out object? captureObj);
                if (hr < 0 || captureObj is not MediaInterop.IAudioCaptureClient captureClient)
                {
                    errorMessage = $"获取 IAudioCaptureClient 失败 (0x{hr:X8})";
                    ReleaseAllComObjectsLocked();
                    return false;
                }

                _captureClient = captureClient;

                hr = _audioClient.Start();
                if (hr < 0)
                {
                    errorMessage = $"启动 WASAPI 采集流失败 (0x{hr:X8})";
                    ReleaseAllComObjectsLocked();
                    return false;
                }

                _isActive = true;
                errorMessage = null;
                return true;
            }
            catch (Exception ex)
            {
                errorMessage = $"WASAPI 初始化异常：{ex.Message}";
                ReleaseAllComObjectsLocked();
                return false;
            }
            finally
            {
                if (mixFormatPtr != IntPtr.Zero)
                {
                    Marshal.FreeCoTaskMem(mixFormatPtr);
                }
            }
        }
    }

    /// <summary>
    /// 排空当前缓冲区内全部可用数据包，并实时重采样规整为 48000 Hz / 立体声 / 16-bit PCM。
    /// 若当前处于静默无包期，返回空数组由混音泵补静音帧。
    /// </summary>
    public byte[] ReadAvailablePcm48kStereo16()
    {
        lock (_sync)
        {
            if (!_isActive || _captureClient is null)
            {
                return [];
            }

            using var stream = new MemoryStream();
            int blockAlign = DeviceFormat.BlockAlign;

            while (true)
            {
                int hr = _captureClient.GetNextPacketSize(out uint packetFrames);
                if (hr == MediaInterop.AUDCLNT_E_DEVICE_INVALIDATED)
                {
                    DeviceLost = true;
                    StopAndReleaseLocked();
                    break;
                }

                if (hr < 0 || packetFrames == 0)
                {
                    break;
                }

                hr = _captureClient.GetBuffer(
                    out IntPtr dataPtr,
                    out uint numFramesToRead,
                    out uint flags,
                    out _,
                    out _);

                if (hr == MediaInterop.AUDCLNT_S_BUFFER_EMPTY)
                {
                    break;
                }

                if (hr == MediaInterop.AUDCLNT_E_DEVICE_INVALIDATED)
                {
                    DeviceLost = true;
                    StopAndReleaseLocked();
                    break;
                }

                if (hr < 0 || numFramesToRead == 0)
                {
                    break;
                }

                try
                {
                    bool isSilent = (flags & MediaInterop.AUDCLNT_BUFFERFLAGS_SILENT) != 0 || dataPtr == IntPtr.Zero;
                    if (isSilent)
                    {
                        int silenceFrames = AudioPcmMixer.EstimateResampledFrameCount(
                            checked((int)numFramesToRead),
                            DeviceFormat.SampleRate);
                        int silenceBytes = silenceFrames * AudioPcmMixer.TargetBytesPerFrame;
                        if (silenceBytes > 0)
                        {
                            stream.Write(new byte[silenceBytes]);
                        }
                    }
                    else
                    {
                        int byteCount = checked((int)numFramesToRead * blockAlign);
                        if (byteCount > 0)
                        {
                            var raw = new byte[byteCount];
                            Marshal.Copy(dataPtr, raw, 0, byteCount);
                            byte[] normalized = AudioPcmMixer.ConvertToStereo48kPcm16(raw, DeviceFormat);
                            if (normalized.Length > 0)
                            {
                                stream.Write(normalized);
                            }
                        }
                    }
                }
                finally
                {
                    _ = _captureClient.ReleaseBuffer(numFramesToRead);
                }
            }

            return stream.Length > 0 ? stream.ToArray() : [];
        }
    }

    public void Stop()
    {
        lock (_sync)
        {
            StopAndReleaseLocked();
        }
    }

    public void Dispose()
    {
        lock (_sync)
        {
            if (_disposed)
            {
                return;
            }

            _disposed = true;
            StopAndReleaseLocked();
        }
    }

    private void StopAndReleaseLocked()
    {
        _isActive = false;
        try
        {
            if (_audioClient is not null)
            {
                _ = _audioClient.Stop();
            }
        }
        catch
        {
            // 停止阶段容错（如设备已热拔出）
        }
        finally
        {
            ReleaseAllComObjectsLocked();
        }
    }

    private void ReleaseAllComObjectsLocked()
    {
        MediaInterop.SafeReleaseComObject(ref _captureClient);
        MediaInterop.SafeReleaseComObject(ref _audioClient);
        MediaInterop.SafeReleaseComObject(ref _device);
        MediaInterop.SafeReleaseComObject(ref _enumerator);
    }

    internal static bool TryParseWaveFormat(IntPtr formatPtr, out AudioPcmFormat format)
    {
        format = default;
        if (formatPtr == IntPtr.Zero)
        {
            return false;
        }

        var wfx = Marshal.PtrToStructure<MediaInterop.WAVEFORMATEX>(formatPtr);
        if (wfx.nSamplesPerSec == 0 || wfx.nChannels == 0)
        {
            return false;
        }

        bool isFloat;
        if (wfx.wFormatTag == MediaInterop.WAVE_FORMAT_IEEE_FLOAT)
        {
            isFloat = true;
        }
        else if (wfx.wFormatTag == MediaInterop.WAVE_FORMAT_PCM)
        {
            isFloat = false;
        }
        else if (wfx.wFormatTag == MediaInterop.WAVE_FORMAT_EXTENSIBLE && wfx.cbSize >= 22)
        {
            var wfxe = Marshal.PtrToStructure<MediaInterop.WAVEFORMATEXTENSIBLE>(formatPtr);
            if (wfxe.SubFormat == MediaInterop.KSDATAFORMAT_SUBTYPE_IEEE_FLOAT)
            {
                isFloat = true;
            }
            else if (wfxe.SubFormat == MediaInterop.KSDATAFORMAT_SUBTYPE_PCM)
            {
                isFloat = false;
            }
            else
            {
                return false;
            }
        }
        else
        {
            return false;
        }

        var candidate = new AudioPcmFormat(
            checked((int)wfx.nSamplesPerSec),
            wfx.nChannels,
            wfx.wBitsPerSample,
            isFloat);
        if (!candidate.IsValid)
        {
            return false;
        }

        format = candidate;
        return true;
    }
}
