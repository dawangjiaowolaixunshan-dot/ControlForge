using System.Runtime.InteropServices;

namespace ControlForge.App.Bridge;

/// <summary>
/// Windows 原生 Media Foundation（mfplat / mfreadwrite）与 WASAPI（ole32 / mmdeviceapi / audioclient）
/// 零 unsafe COM 接口、结构体、GUID 与 P/Invoke 声明。
/// 所有 COM 接口均严格按 Windows SDK 头文件完整 vtable 槽位顺序声明，并在派生接口中前置声明基接口方法。
/// </summary>
public static class MediaInterop
{
    // MARK: - COM / Media Foundation / WASAPI 常量

    public const uint COINIT_MULTITHREADED = 0x0;
    public const uint COINIT_APARTMENTTHREADED = 0x2;
    public const uint COINIT_DISABLE_OLE1DDE = 0x4;

    public const uint CLSCTX_INPROC_SERVER = 0x1;
    public const uint CLSCTX_ALL = 0x17;

    // MF_SDK_VERSION (0x0002) << 16 | MF_API_VERSION (0x0070)
    public const uint MF_VERSION = 0x00020070;
    public const uint MFSTARTUP_FULL = 0x0;
    public const uint MFSTARTUP_NOSOCKET = 0x1;

    public const uint MFVideoInterlace_Progressive = 2;

    public const uint MF_SOURCE_READER_FIRST_VIDEO_STREAM = 0xFFFFFFFC;
    public const uint MF_SOURCE_READER_FIRST_AUDIO_STREAM = 0xFFFFFFFD;
    public const uint MF_SOURCE_READER_ALL_STREAMS = 0xFFFFFFFE;
    public const uint MF_SOURCE_READER_MEDIASOURCE = 0xFFFFFFFF;

    public const uint MF_SOURCE_READERF_ERROR = 0x00000001;
    public const uint MF_SOURCE_READERF_ENDOFSTREAM = 0x00000002;
    public const uint MF_SOURCE_READERF_NEWSTREAM = 0x00000004;
    public const uint MF_SOURCE_READERF_NATIVEMEDIATYPECHANGED = 0x00000010;
    public const uint MF_SOURCE_READERF_CURRENTMEDIATYPECHANGED = 0x00000020;
    public const uint MF_SOURCE_READERF_STREAMTICK = 0x00000100;

    public const ushort VT_EMPTY = 0;
    public const ushort VT_I4 = 3;
    public const ushort VT_UI4 = 19;
    public const ushort VT_I8 = 20;
    public const ushort VT_UI8 = 21;

    public const int EDataFlow_eRender = 0;
    public const int EDataFlow_eCapture = 1;
    public const int EDataFlow_eAll = 2;

    public const int ERole_eConsole = 0;
    public const int ERole_eMultimedia = 1;
    public const int ERole_eCommunications = 2;

    public const int AUDCLNT_SHAREMODE_SHARED = 0;
    public const int AUDCLNT_SHAREMODE_EXCLUSIVE = 1;

    public const uint AUDCLNT_STREAMFLAGS_LOOPBACK = 0x00020000;
    public const uint AUDCLNT_STREAMFLAGS_EVENTCALLBACK = 0x00040000;
    public const uint AUDCLNT_STREAMFLAGS_NOPERSIST = 0x00080000;

    public const uint AUDCLNT_BUFFERFLAGS_SILENT = 0x00000002;
    public const int AUDCLNT_S_BUFFER_EMPTY = 0x08890001;
    public const int AUDCLNT_E_DEVICE_INVALIDATED = unchecked((int)0x88890004);

    public const ushort WAVE_FORMAT_PCM = 1;
    public const ushort WAVE_FORMAT_IEEE_FLOAT = 3;
    public const ushort WAVE_FORMAT_EXTENSIBLE = 0xFFFE;

    public const uint DEVICE_STATE_ACTIVE = 0x00000001;

    // MARK: - 常用 CLSID / IID 与 Media Foundation 属性 GUID

    public static readonly Guid CLSID_MMDeviceEnumerator = new("bcde0395-e52f-467c-8e3d-c4579291692e");
    public static readonly Guid IID_IMMDeviceEnumerator = new("a95664d2-9614-4f35-a746-de8db63617e6");
    public static readonly Guid IID_IAudioClient = new("1cb9ad4c-dbfa-4c32-b178-c2f568a703b2");
    public static readonly Guid IID_IAudioCaptureClient = new("c8adbd64-e71e-48a0-a4de-185c395cd317");

    public static readonly Guid MFMediaType_Video = new("73646976-0000-0010-8000-00aa00389b71");
    public static readonly Guid MFMediaType_Audio = new("73647561-0000-0010-8000-00aa00389b71");

    public static readonly Guid MFVideoFormat_H264 = new("34363248-0000-0010-8000-00aa00389b71");
    public static readonly Guid MFVideoFormat_RGB32 = new("00000016-0000-0010-8000-00aa00389b71");
    public static readonly Guid MFVideoFormat_ARGB32 = new("00000015-0000-0010-8000-00aa00389b71");

    public static readonly Guid MFAudioFormat_AAC = new("00001610-0000-0010-8000-00aa00389b71");
    public static readonly Guid MFAudioFormat_PCM = new("00000001-0000-0010-8000-00aa00389b71");
    public static readonly Guid MFAudioFormat_Float = new("00000003-0000-0010-8000-00aa00389b71");

    public static readonly Guid KSDATAFORMAT_SUBTYPE_PCM = new("00000001-0000-0010-8000-00aa00389b71");
    public static readonly Guid KSDATAFORMAT_SUBTYPE_IEEE_FLOAT = new("00000003-0000-0010-8000-00aa00389b71");

    public static readonly Guid MF_MT_MAJOR_TYPE = new("48eba18e-f8c9-4687-bf11-0a74c9f96a8f");
    public static readonly Guid MF_MT_SUBTYPE = new("f7e34c9a-42e8-4714-b74b-cb29d72c35e5");
    public static readonly Guid MF_MT_AVG_BITRATE = new("20332624-fb0d-4d9e-bd0d-cbf6786c102e");
    public static readonly Guid MF_MT_INTERLACE_MODE = new("e2724bb8-e676-4806-b4b2-a8d6efb44ccd");
    public static readonly Guid MF_MT_FRAME_SIZE = new("1652c33d-d6b2-4012-b834-72030849a37d");
    public static readonly Guid MF_MT_FRAME_RATE = new("c459a2e8-3d2c-4e44-b132-fee5156c7bb0");
    public static readonly Guid MF_MT_PIXEL_ASPECT_RATIO = new("c6376a1e-8d0a-4027-be45-6d9a0ad39bb6");
    public static readonly Guid MF_MT_ALL_SAMPLES_INDEPENDENT = new("c9173739-5e56-461c-b713-46fb995cb95f");
    public static readonly Guid MF_MT_DEFAULT_STRIDE = new("644b4e48-1e02-4516-b0eb-c01ca9d49ac6");

    public static readonly Guid MF_MT_AUDIO_NUM_CHANNELS = new("37e48bf5-645e-4c5b-89de-ada9e29b696a");
    public static readonly Guid MF_MT_AUDIO_SAMPLES_PER_SECOND = new("5faeeae7-0290-4c31-9e8a-c534f68d9dba");
    public static readonly Guid MF_MT_AUDIO_AVG_BYTES_PER_SECOND = new("1aab75c8-cfef-451c-ab95-ac034b8e1731");
    public static readonly Guid MF_MT_AUDIO_BLOCK_ALIGNMENT = new("322de230-9eeb-43bd-ab7a-ff412251541d");
    public static readonly Guid MF_MT_AUDIO_BITS_PER_SAMPLE = new("f2deb57f-40fa-4764-aa33-ed4f2d1ff669");
    public static readonly Guid MF_MT_AUDIO_PREFER_WAVEFORMATEX = new("a901aaba-e037-458a-bdf6-545be2074042");
    public static readonly Guid MF_MT_AAC_PAYLOAD_TYPE = new("bfbabe79-7434-4d1c-94f0-72a3b9e17188");
    public static readonly Guid MF_MT_AAC_AUDIO_PROFILE_LEVEL_INDICATION = new("7632f0e6-95ff-4361-af16-6144c1d07520");
    public static readonly Guid MF_MT_MPEG2_PROFILE = new("ad76a80b-2d5c-4e0b-b375-64e520137036");

    public static readonly Guid MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS = new("a634a91c-822b-41b9-a494-4de4643612b0");
    public static readonly Guid MF_SOURCE_READER_ENABLE_VIDEO_PROCESSING = new("fb394f3d-ccf1-42ee-bbb3-f9b845d5681d");
    public static readonly Guid MF_PD_DURATION = new("6c990d33-bb8e-477a-8598-0d5d96efd88a");
    public static readonly Guid MF_SINK_WRITER_DISABLE_THROTTLING = new("08b845d8-2b74-4afe-9d53-be16d2d5ae4f");
    public static readonly Guid MF_LOW_LATENCY = new("9c27891a-ed7a-40e1-88e8-b22727a024ee");

    // MARK: - 音频格式结构体（1 字节对齐，匹配 mmreg.h pshpack1）

    [StructLayout(LayoutKind.Sequential, Pack = 1)]
    public struct WAVEFORMATEX
    {
        public ushort wFormatTag;
        public ushort nChannels;
        public uint nSamplesPerSec;
        public uint nAvgBytesPerSec;
        public ushort nBlockAlign;
        public ushort wBitsPerSample;
        public ushort cbSize;
    }

    [StructLayout(LayoutKind.Sequential, Pack = 1)]
    public struct WAVEFORMATEXTENSIBLE
    {
        public WAVEFORMATEX Format;
        public ushort wValidBitsPerSample;
        public uint dwChannelMask;
        public Guid SubFormat;
    }

    // MARK: - PROPVARIANT（用于读取 MF_PD_DURATION 与 IMFSourceReader::SetCurrentPosition，24 字节兼容 x64）

    [StructLayout(LayoutKind.Explicit, Size = 24)]
    public struct PROPVARIANT
    {
        [FieldOffset(0)]
        public ushort vt;

        [FieldOffset(2)]
        public ushort wReserved1;

        [FieldOffset(4)]
        public ushort wReserved2;

        [FieldOffset(6)]
        public ushort wReserved3;

        [FieldOffset(8)]
        public int lVal;

        [FieldOffset(8)]
        public uint ulVal;

        [FieldOffset(8)]
        public long hVal;

        [FieldOffset(8)]
        public ulong uhVal;

        [FieldOffset(8)]
        public IntPtr ptrVal;

        [FieldOffset(16)]
        public IntPtr ptrVal2;

        public static PROPVARIANT FromInt64(long value)
        {
            return new PROPVARIANT
            {
                vt = VT_I8,
                hVal = value
            };
        }

        public readonly bool TryGetInt64(out long value)
        {
            switch (vt)
            {
                case VT_I8:
                    value = hVal;
                    return true;
                case VT_UI8:
                    value = uhVal <= long.MaxValue ? (long)uhVal : long.MaxValue;
                    return true;
                case VT_I4:
                    value = lVal;
                    return true;
                case VT_UI4:
                    value = ulVal;
                    return true;
                default:
                    value = 0;
                    return false;
            }
        }
    }

    // MARK: - DllImport 声明

    [DllImport("ole32.dll", ExactSpelling = true)]
    public static extern int CoInitializeEx(IntPtr pvReserved, uint dwCoInit);

    [DllImport("ole32.dll", ExactSpelling = true)]
    public static extern void CoUninitialize();

    [DllImport("ole32.dll", ExactSpelling = true)]
    public static extern int CoCreateInstance(
        [In] ref Guid rclsid,
        IntPtr pUnkOuter,
        uint dwClsContext,
        [In] ref Guid riid,
        [MarshalAs(UnmanagedType.IUnknown)] out object? ppv);

    [DllImport("ole32.dll", ExactSpelling = true)]
    public static extern int PropVariantClear(ref PROPVARIANT pvar);

    [DllImport("mfplat.dll", ExactSpelling = true)]
    public static extern int MFStartup(uint Version, uint dwFlags);

    [DllImport("mfplat.dll", ExactSpelling = true)]
    public static extern int MFShutdown();

    [DllImport("mfplat.dll", ExactSpelling = true)]
    public static extern int MFCreateAttributes(
        [MarshalAs(UnmanagedType.Interface)] out IMFAttributes? ppMFAttributes,
        uint cInitialSize);

    [DllImport("mfplat.dll", ExactSpelling = true)]
    public static extern int MFCreateMediaType(
        [MarshalAs(UnmanagedType.Interface)] out IMFMediaType? ppMFType);

    [DllImport("mfplat.dll", ExactSpelling = true)]
    public static extern int MFCreateSample(
        [MarshalAs(UnmanagedType.Interface)] out IMFSample? ppIMFSample);

    [DllImport("mfplat.dll", ExactSpelling = true)]
    public static extern int MFCreateMemoryBuffer(
        uint cbMaxLength,
        [MarshalAs(UnmanagedType.Interface)] out IMFMediaBuffer? ppBuffer);

    [DllImport("mfreadwrite.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    public static extern int MFCreateSinkWriterFromURL(
        [MarshalAs(UnmanagedType.LPWStr)] string? pwszOutputURL,
        IntPtr pByteStream,
        [In, MarshalAs(UnmanagedType.Interface)] IMFAttributes? pAttributes,
        [MarshalAs(UnmanagedType.Interface)] out IMFSinkWriter? ppSinkWriter);

    [DllImport("mfreadwrite.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    public static extern int MFCreateSourceReaderFromURL(
        [MarshalAs(UnmanagedType.LPWStr)] string? pwszURL,
        [In, MarshalAs(UnmanagedType.Interface)] IMFAttributes? pAttributes,
        [MarshalAs(UnmanagedType.Interface)] out IMFSourceReader? ppSourceReader);

    // MARK: - Media Foundation 内联属性辅助方法

    public static int MFSetAttributeSize(IMFMediaType mediaType, Guid guidKey, uint width, uint height)
    {
        ulong packed = ((ulong)width << 32) | height;
        return mediaType.SetUINT64(ref guidKey, packed);
    }

    public static int MFGetAttributeSize(IMFMediaType mediaType, Guid guidKey, out uint width, out uint height)
    {
        int hr = mediaType.GetUINT64(ref guidKey, out ulong packed);
        if (hr >= 0)
        {
            width = (uint)(packed >> 32);
            height = (uint)(packed & 0xFFFFFFFF);
        }
        else
        {
            width = 0;
            height = 0;
        }
        return hr;
    }

    public static int MFSetAttributeRatio(IMFMediaType mediaType, Guid guidKey, uint numerator, uint denominator)
    {
        ulong packed = ((ulong)numerator << 32) | denominator;
        return mediaType.SetUINT64(ref guidKey, packed);
    }

    public static void SafeReleaseComObject<T>(ref T? comObject) where T : class
    {
        T? obj = comObject;
        comObject = null;
        if (obj is null)
        {
            return;
        }

        try
        {
            if (Marshal.IsComObject(obj))
            {
                _ = Marshal.FinalReleaseComObject(obj);
            }
        }
        catch
        {
            // 释放阶段容错，防止二次异常遮蔽主流程错误
        }
    }

    // MARK: - COM 接口声明（严格匹配 Windows SDK vtable 槽位顺序）

    [ComImport]
    [Guid("2cd2d921-c447-44a7-a13c-4adabfc247e3")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IMFAttributes
    {
        [PreserveSig]
        int GetItem([In] ref Guid guidKey, IntPtr pValue);

        [PreserveSig]
        int GetItemType([In] ref Guid guidKey, out int pType);

        [PreserveSig]
        int CompareItem([In] ref Guid guidKey, IntPtr Value, [MarshalAs(UnmanagedType.Bool)] out bool pbResult);

        [PreserveSig]
        int Compare([In, MarshalAs(UnmanagedType.Interface)] IMFAttributes pTheirs, int MatchType, [MarshalAs(UnmanagedType.Bool)] out bool pbResult);

        [PreserveSig]
        int GetUINT32([In] ref Guid guidKey, out uint punValue);

        [PreserveSig]
        int GetUINT64([In] ref Guid guidKey, out ulong punValue);

        [PreserveSig]
        int GetDouble([In] ref Guid guidKey, out double pfValue);

        [PreserveSig]
        int GetGUID([In] ref Guid guidKey, out Guid pguidValue);

        [PreserveSig]
        int GetStringLength([In] ref Guid guidKey, out uint pcchLength);

        [PreserveSig]
        int GetString([In] ref Guid guidKey, [Out, MarshalAs(UnmanagedType.LPWStr)] char[] pwszValue, uint cchBufSize, out uint pcchLength);

        [PreserveSig]
        int GetAllocatedString([In] ref Guid guidKey, out IntPtr ppwszValue, out uint pcchLength);

        [PreserveSig]
        int GetBlobSize([In] ref Guid guidKey, out uint pcbBlobSize);

        [PreserveSig]
        int GetBlob([In] ref Guid guidKey, [Out] byte[] pBuf, uint cbBufSize, out uint pcbBlobSize);

        [PreserveSig]
        int GetAllocatedBlob([In] ref Guid guidKey, out IntPtr ppBuf, out uint pcbSize);

        [PreserveSig]
        int GetUnknown([In] ref Guid guidKey, [In] ref Guid riid, [MarshalAs(UnmanagedType.IUnknown)] out object? ppv);

        [PreserveSig]
        int SetItem([In] ref Guid guidKey, IntPtr Value);

        [PreserveSig]
        int DeleteItem([In] ref Guid guidKey);

        [PreserveSig]
        int DeleteAllItems();

        [PreserveSig]
        int SetUINT32([In] ref Guid guidKey, uint unValue);

        [PreserveSig]
        int SetUINT64([In] ref Guid guidKey, ulong unValue);

        [PreserveSig]
        int SetDouble([In] ref Guid guidKey, double fValue);

        [PreserveSig]
        int SetGUID([In] ref Guid guidKey, [In] ref Guid guidValue);

        [PreserveSig]
        int SetString([In] ref Guid guidKey, [In, MarshalAs(UnmanagedType.LPWStr)] string wszValue);

        [PreserveSig]
        int SetBlob([In] ref Guid guidKey, [In] byte[] pBuf, uint cbBufSize);

        [PreserveSig]
        int SetUnknown([In] ref Guid guidKey, [In, MarshalAs(UnmanagedType.IUnknown)] object? pUnknown);

        [PreserveSig]
        int LockStore();

        [PreserveSig]
        int UnlockStore();

        [PreserveSig]
        int GetCount(out uint pcItems);

        [PreserveSig]
        int GetItemByIndex(uint unIndex, out Guid pguidKey, IntPtr pValue);

        [PreserveSig]
        int CopyAllItems([In, MarshalAs(UnmanagedType.Interface)] IMFAttributes pDest);
    }

    [ComImport]
    [Guid("44ae0fa8-ea31-4109-8d2e-4cae4997c555")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IMFMediaType
    {
        // IMFAttributes 基接口槽位（30 个方法）
        [PreserveSig]
        int GetItem([In] ref Guid guidKey, IntPtr pValue);

        [PreserveSig]
        int GetItemType([In] ref Guid guidKey, out int pType);

        [PreserveSig]
        int CompareItem([In] ref Guid guidKey, IntPtr Value, [MarshalAs(UnmanagedType.Bool)] out bool pbResult);

        [PreserveSig]
        int Compare([In, MarshalAs(UnmanagedType.Interface)] IMFAttributes pTheirs, int MatchType, [MarshalAs(UnmanagedType.Bool)] out bool pbResult);

        [PreserveSig]
        int GetUINT32([In] ref Guid guidKey, out uint punValue);

        [PreserveSig]
        int GetUINT64([In] ref Guid guidKey, out ulong punValue);

        [PreserveSig]
        int GetDouble([In] ref Guid guidKey, out double pfValue);

        [PreserveSig]
        int GetGUID([In] ref Guid guidKey, out Guid pguidValue);

        [PreserveSig]
        int GetStringLength([In] ref Guid guidKey, out uint pcchLength);

        [PreserveSig]
        int GetString([In] ref Guid guidKey, [Out, MarshalAs(UnmanagedType.LPWStr)] char[] pwszValue, uint cchBufSize, out uint pcchLength);

        [PreserveSig]
        int GetAllocatedString([In] ref Guid guidKey, out IntPtr ppwszValue, out uint pcchLength);

        [PreserveSig]
        int GetBlobSize([In] ref Guid guidKey, out uint pcbBlobSize);

        [PreserveSig]
        int GetBlob([In] ref Guid guidKey, [Out] byte[] pBuf, uint cbBufSize, out uint pcbBlobSize);

        [PreserveSig]
        int GetAllocatedBlob([In] ref Guid guidKey, out IntPtr ppBuf, out uint pcbSize);

        [PreserveSig]
        int GetUnknown([In] ref Guid guidKey, [In] ref Guid riid, [MarshalAs(UnmanagedType.IUnknown)] out object? ppv);

        [PreserveSig]
        int SetItem([In] ref Guid guidKey, IntPtr Value);

        [PreserveSig]
        int DeleteItem([In] ref Guid guidKey);

        [PreserveSig]
        int DeleteAllItems();

        [PreserveSig]
        int SetUINT32([In] ref Guid guidKey, uint unValue);

        [PreserveSig]
        int SetUINT64([In] ref Guid guidKey, ulong unValue);

        [PreserveSig]
        int SetDouble([In] ref Guid guidKey, double fValue);

        [PreserveSig]
        int SetGUID([In] ref Guid guidKey, [In] ref Guid guidValue);

        [PreserveSig]
        int SetString([In] ref Guid guidKey, [In, MarshalAs(UnmanagedType.LPWStr)] string wszValue);

        [PreserveSig]
        int SetBlob([In] ref Guid guidKey, [In] byte[] pBuf, uint cbBufSize);

        [PreserveSig]
        int SetUnknown([In] ref Guid guidKey, [In, MarshalAs(UnmanagedType.IUnknown)] object? pUnknown);

        [PreserveSig]
        int LockStore();

        [PreserveSig]
        int UnlockStore();

        [PreserveSig]
        int GetCount(out uint pcItems);

        [PreserveSig]
        int GetItemByIndex(uint unIndex, out Guid pguidKey, IntPtr pValue);

        [PreserveSig]
        int CopyAllItems([In, MarshalAs(UnmanagedType.Interface)] IMFAttributes pDest);

        // IMFMediaType 自有槽位（5 个方法）
        [PreserveSig]
        int GetMajorType(out Guid pguidMajorType);

        [PreserveSig]
        int IsCompressedFormat([MarshalAs(UnmanagedType.Bool)] out bool pfCompressed);

        [PreserveSig]
        int IsEqual([In, MarshalAs(UnmanagedType.Interface)] IMFMediaType pIMediaType, out uint pdwFlags);

        [PreserveSig]
        int GetRepresentation([In] Guid guidRepresentation, out IntPtr ppvRepresentation);

        [PreserveSig]
        int FreeRepresentation([In] Guid guidRepresentation, IntPtr pvRepresentation);
    }

    [ComImport]
    [Guid("045fa593-8799-42b8-bc8d-8968c6453507")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IMFMediaBuffer
    {
        [PreserveSig]
        int Lock(out IntPtr ppbBuffer, out uint pcbMaxLength, out uint pcbCurrentLength);

        [PreserveSig]
        int Unlock();

        [PreserveSig]
        int GetCurrentLength(out uint pcbCurrentLength);

        [PreserveSig]
        int SetCurrentLength(uint cbCurrentLength);

        [PreserveSig]
        int GetMaxLength(out uint pcbMaxLength);
    }

    [ComImport]
    [Guid("c40a00f2-b93a-4d80-ae8c-5a1c634f58e4")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IMFSample
    {
        // IMFAttributes 基接口槽位（30 个方法）
        [PreserveSig]
        int GetItem([In] ref Guid guidKey, IntPtr pValue);

        [PreserveSig]
        int GetItemType([In] ref Guid guidKey, out int pType);

        [PreserveSig]
        int CompareItem([In] ref Guid guidKey, IntPtr Value, [MarshalAs(UnmanagedType.Bool)] out bool pbResult);

        [PreserveSig]
        int Compare([In, MarshalAs(UnmanagedType.Interface)] IMFAttributes pTheirs, int MatchType, [MarshalAs(UnmanagedType.Bool)] out bool pbResult);

        [PreserveSig]
        int GetUINT32([In] ref Guid guidKey, out uint punValue);

        [PreserveSig]
        int GetUINT64([In] ref Guid guidKey, out ulong punValue);

        [PreserveSig]
        int GetDouble([In] ref Guid guidKey, out double pfValue);

        [PreserveSig]
        int GetGUID([In] ref Guid guidKey, out Guid pguidValue);

        [PreserveSig]
        int GetStringLength([In] ref Guid guidKey, out uint pcchLength);

        [PreserveSig]
        int GetString([In] ref Guid guidKey, [Out, MarshalAs(UnmanagedType.LPWStr)] char[] pwszValue, uint cchBufSize, out uint pcchLength);

        [PreserveSig]
        int GetAllocatedString([In] ref Guid guidKey, out IntPtr ppwszValue, out uint pcchLength);

        [PreserveSig]
        int GetBlobSize([In] ref Guid guidKey, out uint pcbBlobSize);

        [PreserveSig]
        int GetBlob([In] ref Guid guidKey, [Out] byte[] pBuf, uint cbBufSize, out uint pcbBlobSize);

        [PreserveSig]
        int GetAllocatedBlob([In] ref Guid guidKey, out IntPtr ppBuf, out uint pcbSize);

        [PreserveSig]
        int GetUnknown([In] ref Guid guidKey, [In] ref Guid riid, [MarshalAs(UnmanagedType.IUnknown)] out object? ppv);

        [PreserveSig]
        int SetItem([In] ref Guid guidKey, IntPtr Value);

        [PreserveSig]
        int DeleteItem([In] ref Guid guidKey);

        [PreserveSig]
        int DeleteAllItems();

        [PreserveSig]
        int SetUINT32([In] ref Guid guidKey, uint unValue);

        [PreserveSig]
        int SetUINT64([In] ref Guid guidKey, ulong unValue);

        [PreserveSig]
        int SetDouble([In] ref Guid guidKey, double fValue);

        [PreserveSig]
        int SetGUID([In] ref Guid guidKey, [In] ref Guid guidValue);

        [PreserveSig]
        int SetString([In] ref Guid guidKey, [In, MarshalAs(UnmanagedType.LPWStr)] string wszValue);

        [PreserveSig]
        int SetBlob([In] ref Guid guidKey, [In] byte[] pBuf, uint cbBufSize);

        [PreserveSig]
        int SetUnknown([In] ref Guid guidKey, [In, MarshalAs(UnmanagedType.IUnknown)] object? pUnknown);

        [PreserveSig]
        int LockStore();

        [PreserveSig]
        int UnlockStore();

        [PreserveSig]
        int GetCount(out uint pcItems);

        [PreserveSig]
        int GetItemByIndex(uint unIndex, out Guid pguidKey, IntPtr pValue);

        [PreserveSig]
        int CopyAllItems([In, MarshalAs(UnmanagedType.Interface)] IMFAttributes pDest);

        // IMFSample 自有槽位（14 个方法）
        [PreserveSig]
        int GetSampleFlags(out uint pdwSampleFlags);

        [PreserveSig]
        int SetSampleFlags(uint dwSampleFlags);

        [PreserveSig]
        int GetSampleTime(out long phnsSampleTime);

        [PreserveSig]
        int SetSampleTime(long hnsSampleTime);

        [PreserveSig]
        int GetSampleDuration(out long phnsSampleDuration);

        [PreserveSig]
        int SetSampleDuration(long hnsSampleDuration);

        [PreserveSig]
        int GetBufferCount(out uint pdwBufferCount);

        [PreserveSig]
        int GetBufferByIndex(uint dwIndex, [MarshalAs(UnmanagedType.Interface)] out IMFMediaBuffer? ppBuffer);

        [PreserveSig]
        int ConvertToContiguousBuffer([MarshalAs(UnmanagedType.Interface)] out IMFMediaBuffer? ppBuffer);

        [PreserveSig]
        int AddBuffer([In, MarshalAs(UnmanagedType.Interface)] IMFMediaBuffer pBuffer);

        [PreserveSig]
        int RemoveBufferByIndex(uint dwIndex);

        [PreserveSig]
        int RemoveAllBuffers();

        [PreserveSig]
        int GetTotalLength(out uint pcbTotalLength);

        [PreserveSig]
        int CopyToBuffer([In, MarshalAs(UnmanagedType.Interface)] IMFMediaBuffer pBuffer);
    }

    [ComImport]
    [Guid("3137f1cd-fe5e-4805-a5d8-fb477448cb3d")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IMFSinkWriter
    {
        [PreserveSig]
        int AddStream([In, MarshalAs(UnmanagedType.Interface)] IMFMediaType pTargetMediaType, out uint pdwStreamIndex);

        [PreserveSig]
        int SetInputMediaType(
            uint dwStreamIndex,
            [In, MarshalAs(UnmanagedType.Interface)] IMFMediaType pInputMediaType,
            [In, MarshalAs(UnmanagedType.Interface)] IMFAttributes? pEncodingParameters);

        [PreserveSig]
        int BeginWriting();

        [PreserveSig]
        int WriteSample(uint dwStreamIndex, [In, MarshalAs(UnmanagedType.Interface)] IMFSample pSample);

        [PreserveSig]
        int SendStreamTick(uint dwStreamIndex, long llTimestamp);

        [PreserveSig]
        int PlaceMarker(uint dwStreamIndex, IntPtr pvContext);

        [PreserveSig]
        int NotifyEndOfSegment(uint dwStreamIndex);

        [PreserveSig]
        int Flush(uint dwStreamIndex);

#pragma warning disable CS0465
        [PreserveSig]
        int Finalize();
#pragma warning restore CS0465

        [PreserveSig]
        int GetServiceForStream(
            uint dwStreamIndex,
            [In] ref Guid guidService,
            [In] ref Guid riid,
            [MarshalAs(UnmanagedType.IUnknown)] out object? ppvObject);

        [PreserveSig]
        int GetStatistics(uint dwStreamIndex, IntPtr pStats);
    }

    [ComImport]
    [Guid("70ae66f2-c809-4e4f-8915-bdcb406b7993")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IMFSourceReader
    {
        [PreserveSig]
        int GetStreamSelection(uint dwStreamIndex, [MarshalAs(UnmanagedType.Bool)] out bool pfSelected);

        [PreserveSig]
        int SetStreamSelection(uint dwStreamIndex, [MarshalAs(UnmanagedType.Bool)] bool fSelected);

        [PreserveSig]
        int GetNativeMediaType(
            uint dwStreamIndex,
            uint dwMediaTypeIndex,
            [MarshalAs(UnmanagedType.Interface)] out IMFMediaType? ppMediaType);

        [PreserveSig]
        int GetCurrentMediaType(
            uint dwStreamIndex,
            [MarshalAs(UnmanagedType.Interface)] out IMFMediaType? ppMediaType);

        [PreserveSig]
        int SetCurrentMediaType(
            uint dwStreamIndex,
            IntPtr pdwReserved,
            [In, MarshalAs(UnmanagedType.Interface)] IMFMediaType pMediaType);

        [PreserveSig]
        int SetCurrentPosition([In] ref Guid guidTimeFormat, [In] ref PROPVARIANT varPosition);

        [PreserveSig]
        int ReadSample(
            uint dwStreamIndex,
            uint dwControlFlags,
            out uint pdwActualStreamIndex,
            out uint pdwStreamFlags,
            out long pllTimestamp,
            [MarshalAs(UnmanagedType.Interface)] out IMFSample? ppSample);

        [PreserveSig]
        int Flush(uint dwStreamIndex);

        [PreserveSig]
        int GetServiceForStream(
            uint dwStreamIndex,
            [In] ref Guid guidService,
            [In] ref Guid riid,
            [MarshalAs(UnmanagedType.IUnknown)] out object? ppvObject);

        [PreserveSig]
        int GetPresentationAttribute(
            uint dwStreamIndex,
            [In] ref Guid guidAttribute,
            out PROPVARIANT pvarAttribute);
    }

    [ComImport]
    [Guid("a95664d2-9614-4f35-a746-de8db63617e6")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IMMDeviceEnumerator
    {
        [PreserveSig]
        int EnumAudioEndpoints(int dataFlow, uint dwStateMask, out IntPtr ppDevices);

        [PreserveSig]
        int GetDefaultAudioEndpoint(int dataFlow, int role, [MarshalAs(UnmanagedType.Interface)] out IMMDevice? ppEndpoint);

        [PreserveSig]
        int GetDevice([In, MarshalAs(UnmanagedType.LPWStr)] string pwstrId, [MarshalAs(UnmanagedType.Interface)] out IMMDevice? ppDevice);

        [PreserveSig]
        int RegisterEndpointNotificationCallback(IntPtr pClient);

        [PreserveSig]
        int UnregisterEndpointNotificationCallback(IntPtr pClient);
    }

    [ComImport]
    [Guid("d666063f-1587-4e43-81f1-b948e807363f")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IMMDevice
    {
        [PreserveSig]
        int Activate(
            [In] ref Guid iid,
            uint dwClsCtx,
            IntPtr pActivationParams,
            [MarshalAs(UnmanagedType.IUnknown)] out object? ppInterface);

        [PreserveSig]
        int OpenPropertyStore(uint stgmAccess, out IntPtr ppProperties);

        [PreserveSig]
        int GetId(out IntPtr ppstrId);

        [PreserveSig]
        int GetState(out uint pdwState);
    }

    [ComImport]
    [Guid("1cb9ad4c-dbfa-4c32-b178-c2f568a703b2")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IAudioClient
    {
        [PreserveSig]
        int Initialize(
            int ShareMode,
            uint StreamFlags,
            long hnsBufferDuration,
            long hnsPeriodicity,
            IntPtr pFormat,
            IntPtr AudioSessionGuid);

        [PreserveSig]
        int GetBufferSize(out uint pNumBufferFrames);

        [PreserveSig]
        int GetStreamLatency(out long phnsLatency);

        [PreserveSig]
        int GetCurrentPadding(out uint pNumPaddingFrames);

        [PreserveSig]
        int IsFormatSupported(int ShareMode, IntPtr pFormat, out IntPtr ppClosestMatch);

        [PreserveSig]
        int GetMixFormat(out IntPtr ppDeviceFormat);

        [PreserveSig]
        int GetDevicePeriod(out long phnsDefaultDevicePeriod, out long phnsMinimumDevicePeriod);

        [PreserveSig]
        int Start();

        [PreserveSig]
        int Stop();

        [PreserveSig]
        int Reset();

        [PreserveSig]
        int SetEventHandle(IntPtr eventHandle);

        [PreserveSig]
        int GetService([In] ref Guid riid, [MarshalAs(UnmanagedType.IUnknown)] out object? ppv);
    }

    [ComImport]
    [Guid("c8adbd64-e71e-48a0-a4de-185c395cd317")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IAudioCaptureClient
    {
        [PreserveSig]
        int GetBuffer(
            out IntPtr ppData,
            out uint pNumFramesToRead,
            out uint pdwFlags,
            out ulong pu64DevicePosition,
            out ulong pu64QPCPosition);

        [PreserveSig]
        int ReleaseBuffer(uint NumFramesRead);

        [PreserveSig]
        int GetNextPacketSize(out uint pNumFramesInNextPacket);
    }
}
