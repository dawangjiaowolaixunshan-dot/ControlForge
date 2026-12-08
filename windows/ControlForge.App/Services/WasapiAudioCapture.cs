using System.Buffers;
using System.IO;
using System.Runtime.InteropServices;
using ControlForge.App.Bridge;

namespace ControlForge.App.Services;

/// <summary>基于 Windows 原生 WASAPI 的音频采集器（支持系统 Loopback 内录与麦克风采集）。</summary>
public sealed class WasapiAudioCapture : IDisposable
{
    private readonly bool _isLoopback;
    private readonly object _sync = new();
    private readonly StreamingStereo48kResampler _defaultResampler = new();
    private MediaInterop.IMMDeviceEnumerator? _enumerator;
    private MediaInterop.IMMDevice? _device;
    private MediaInterop.IAudioClient? _audioClient;
    private MediaInterop.IAudioCaptureClient? _captureClient;
    private bool _isActive, _disposed;

    public WasapiAudioCapture(bool isLoopback) => _isLoopback = isLoopback;

    public bool IsLoopback => _isLoopback;
    public bool IsActive { get { lock (_sync) return _isActive; } }
    public bool DeviceLost { get; private set; }
    public AudioPcmFormat DeviceFormat { get; private set; }

    public bool TryStart(out string? errorMessage)
    {
        lock (_sync)
        {
            if (_disposed) { errorMessage = "音频采集器已释放"; return false; }
            if (_isActive) { errorMessage = null; return true; }
            DeviceLost = false;
            IntPtr mixFormatPtr = IntPtr.Zero;
            bool Fail(string msg, out string? err) { err = msg; ReleaseAllComObjectsLocked(); return false; }

            try
            {
                Guid clsid = MediaInterop.CLSID_MMDeviceEnumerator, iidEnum = MediaInterop.IID_IMMDeviceEnumerator;
                int hr = MediaInterop.CoCreateInstance(ref clsid, IntPtr.Zero, MediaInterop.CLSCTX_ALL, ref iidEnum, out object? enumObj);
                if (hr < 0 || enumObj is not MediaInterop.IMMDeviceEnumerator enumerator) return Fail($"创建 MMDeviceEnumerator 失败 (0x{hr:X8})", out errorMessage);
                _enumerator = enumerator;

                int flow = _isLoopback ? MediaInterop.EDataFlow_eRender : MediaInterop.EDataFlow_eCapture;
                int fallbackRole = _isLoopback ? MediaInterop.ERole_eMultimedia : MediaInterop.ERole_eCommunications;
                hr = _enumerator.GetDefaultAudioEndpoint(flow, MediaInterop.ERole_eConsole, out MediaInterop.IMMDevice? device);
                if (hr < 0 || device is null) hr = _enumerator.GetDefaultAudioEndpoint(flow, fallbackRole, out device);
                if (hr < 0 || device is null)
                    return Fail(_isLoopback ? $"未检测到可用的默认系统播放设备 (0x{hr:X8})" : $"未检测到可用的默认麦克风设备 (0x{hr:X8})", out errorMessage);
                _device = device;

                Guid iidClient = MediaInterop.IID_IAudioClient;
                hr = _device.Activate(ref iidClient, MediaInterop.CLSCTX_ALL, IntPtr.Zero, out object? clientObj);
                if (hr < 0 || clientObj is not MediaInterop.IAudioClient audioClient) return Fail($"激活 IAudioClient 失败 (0x{hr:X8})", out errorMessage);
                _audioClient = audioClient;

                hr = _audioClient.GetMixFormat(out mixFormatPtr);
                if (hr < 0 || mixFormatPtr == IntPtr.Zero) return Fail($"读取设备原生 WAVEFORMATEX 失败 (0x{hr:X8})", out errorMessage);
                if (!TryParseWaveFormat(mixFormatPtr, out AudioPcmFormat parsed)) return Fail("不支持的设备原生音频格式", out errorMessage);
                DeviceFormat = parsed;

                uint flags = _isLoopback ? MediaInterop.AUDCLNT_STREAMFLAGS_LOOPBACK : 0U;
                hr = _audioClient.Initialize(MediaInterop.AUDCLNT_SHAREMODE_SHARED, flags, 1_000_000L, 0, mixFormatPtr, IntPtr.Zero);
                if (hr < 0) return Fail(_isLoopback ? $"初始化 WASAPI Loopback 失败 (0x{hr:X8})" : $"初始化 WASAPI 麦克风采集失败 (0x{hr:X8})", out errorMessage);

                Guid iidCap = MediaInterop.IID_IAudioCaptureClient;
                hr = _audioClient.GetService(ref iidCap, out object? capObj);
                if (hr < 0 || capObj is not MediaInterop.IAudioCaptureClient capClient) return Fail($"获取 IAudioCaptureClient 失败 (0x{hr:X8})", out errorMessage);
                _captureClient = capClient;

                hr = _audioClient.Start();
                if (hr < 0) return Fail($"启动 WASAPI 采集流失败 (0x{hr:X8})", out errorMessage);

                _defaultResampler.Reset();
                _isActive = true; errorMessage = null; return true;
            }
            catch (Exception ex) { return Fail($"WASAPI 初始化异常：{ex.Message}", out errorMessage); }
            finally { if (mixFormatPtr != IntPtr.Zero) Marshal.FreeCoTaskMem(mixFormatPtr); }
        }
    }

    public byte[] ReadAvailablePcm48kStereo16() => ReadAvailablePcm48kStereo16(_defaultResampler);

    public byte[] ReadAvailablePcm48kStereo16(StreamingStereo48kResampler resampler)
    {
        ArgumentNullException.ThrowIfNull(resampler);
        lock (_sync)
        {
            if (!_isActive || _captureClient is null) return [];
            using var stream = new MemoryStream();
            int blockAlign = DeviceFormat.BlockAlign;

            while (true)
            {
                int hr = _captureClient.GetNextPacketSize(out uint packetFrames);
                if (hr == MediaInterop.AUDCLNT_E_DEVICE_INVALIDATED) { DeviceLost = true; StopAndReleaseLocked(); break; }
                if (hr < 0 || packetFrames == 0) break;

                hr = _captureClient.GetBuffer(out IntPtr dataPtr, out uint framesToRead, out uint flags, out _, out _);
                if (hr == MediaInterop.AUDCLNT_S_BUFFER_EMPTY) break;
                if (hr == MediaInterop.AUDCLNT_E_DEVICE_INVALIDATED) { DeviceLost = true; StopAndReleaseLocked(); break; }
                if (hr < 0 || framesToRead == 0) break;

                byte[]? rentedRaw = null;
                try
                {
                    int bytes = checked((int)framesToRead * blockAlign);
                    if (bytes > 0)
                    {
                        rentedRaw = ArrayPool<byte>.Shared.Rent(bytes);
                        if ((flags & MediaInterop.AUDCLNT_BUFFERFLAGS_SILENT) != 0 || dataPtr == IntPtr.Zero)
                            Array.Clear(rentedRaw, 0, bytes);
                        else
                            Marshal.Copy(dataPtr, rentedRaw, 0, bytes);

                        resampler.ConvertToStereo48kPcm16(rentedRaw.AsSpan(0, bytes), DeviceFormat, stream);
                    }
                }
                finally
                {
                    if (rentedRaw is not null) ArrayPool<byte>.Shared.Return(rentedRaw);
                    _ = _captureClient.ReleaseBuffer(framesToRead);
                }
            }
            return stream.Length > 0 ? stream.ToArray() : [];
        }
    }

    public void Stop() { lock (_sync) StopAndReleaseLocked(); }
    public void Dispose() { lock (_sync) { if (_disposed) return; _disposed = true; StopAndReleaseLocked(); } }

    private void StopAndReleaseLocked()
    {
        _isActive = false;
        try { if (_audioClient is not null) _ = _audioClient.Stop(); } catch { }
        finally { ReleaseAllComObjectsLocked(); }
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
        if (formatPtr == IntPtr.Zero) return false;
        var wfx = Marshal.PtrToStructure<MediaInterop.WAVEFORMATEX>(formatPtr);
        if (wfx.nSamplesPerSec == 0 || wfx.nChannels == 0) return false;

        bool isFloat;
        if (wfx.wFormatTag == MediaInterop.WAVE_FORMAT_IEEE_FLOAT) isFloat = true;
        else if (wfx.wFormatTag == MediaInterop.WAVE_FORMAT_PCM) isFloat = false;
        else if (wfx.wFormatTag == MediaInterop.WAVE_FORMAT_EXTENSIBLE && wfx.cbSize >= 22)
        {
            var wfxe = Marshal.PtrToStructure<MediaInterop.WAVEFORMATEXTENSIBLE>(formatPtr);
            if (wfxe.SubFormat == MediaInterop.KSDATAFORMAT_SUBTYPE_IEEE_FLOAT) isFloat = true;
            else if (wfxe.SubFormat == MediaInterop.KSDATAFORMAT_SUBTYPE_PCM) isFloat = false;
            else return false;
        }
        else return false;

        var candidate = new AudioPcmFormat(checked((int)wfx.nSamplesPerSec), wfx.nChannels, wfx.wBitsPerSample, isFloat);
        if (!candidate.IsValid) return false;
        format = candidate;
        return true;
    }
}
