using System.Buffers.Binary;
using System.IO;
using ControlForge.App.Bridge;
using ControlForge.App.Services;
using Xunit;

namespace ControlForge.Core.Tests;

public sealed class RecordingPipelineTests
{
    [Fact]
    public void RecordingGeometry_AlignEvenSize_EnforcesEvenDimensionsMin16AndMultiMonitorClamping()
    {
        var primaryBounds = new PixelRect(0, 0, 1920, 1080);

        // 奇数宽高向下对齐偶数
        PixelRect oddRect = new(100, 200, 641, 483);
        Assert.Equal(new PixelRect(100, 200, 640, 482), RecordingGeometry.AlignEvenSize(oddRect, primaryBounds));

        // 17x17 对齐为 16x16（恰好达标）
        Assert.Equal(new PixelRect(10, 20, 16, 16), RecordingGeometry.AlignEvenSize(new PixelRect(10, 20, 17, 17), primaryBounds));

        // 最小 16x16 拦截（含对齐后跌破 16 的情况，如 15 或 16x15）
        Assert.True(RecordingGeometry.AlignEvenSize(new PixelRect(10, 20, 15, 100), primaryBounds).IsEmpty);
        Assert.True(RecordingGeometry.AlignEvenSize(new PixelRect(10, 20, 100, 15), primaryBounds).IsEmpty);
        Assert.True(RecordingGeometry.AlignEvenSize(new PixelRect(1910, 1070, 50, 50), primaryBounds).IsEmpty);

        // 负坐标副屏边界钳制与偶数对齐
        var virtualBounds = new PixelRect(-1920, 0, 3840, 1080);
        var overflowNegative = new PixelRect(-2050, -30, 501, 301);
        // 钳制后 Left=-1920, Top=0, Width=371, Height=271 -> 对齐偶数 370x270
        PixelRect clampedEven = RecordingGeometry.AlignEvenSize(overflowNegative, virtualBounds);
        Assert.Equal(new PixelRect(-1920, 0, 370, 270), clampedEven);
    }

    [Fact]
    public void RecordingTimeline_ConvertsQpcTicksToMonotonicHnsWithZeroOrigin()
    {
        const long freq = 10_000_000L; // 10 MHz
        var timeline = new RecordingTimeline(freq);

        // 首帧归零
        long t0 = timeline.NextTimestampHns(50_000_000L);
        Assert.Equal(0L, t0);
        Assert.True(timeline.IsAnchored);

        // 相同或倒退 ticks 必须严格单调递增不倒退
        long tSame = timeline.NextTimestampHns(50_000_000L);
        long tBack = timeline.NextTimestampHns(49_999_000L);
        Assert.True(tSame > t0);
        Assert.True(tBack > tSame);

        // 推进 0.5 秒（5,000,000 ticks -> 5,000,000 HNS）
        long tHalfSec = timeline.NextTimestampHns(55_000_000L);
        Assert.Equal(5_000_000L, tHalfSec);

        // 推进 2.0 秒（20,000,000 ticks -> 20,000,000 HNS）
        long tTwoSec = timeline.NextTimestampHns(70_000_000L);
        Assert.Equal(20_000_000L, tTwoSec);

        // 非 10MHz 常见频率（例如 3,579,545 Hz）长时标度无溢出精确换算
        var customFreqTimeline = new RecordingTimeline(1_000_000L, anchorTicks: 1000L);
        Assert.Equal(0L, customFreqTimeline.NextTimestampHns(1000L));
        Assert.Equal(10_000_000L, customFreqTimeline.NextTimestampHns(1_001_000L));
    }

    [Fact]
    public void AudioPcmMixer_ResamplesMono44100AndFloat48000_SoftLimitsFullScaleAndCreatesExactSilence()
    {
        // 1. 精确 20ms 静音帧长度（48000 Hz * 0.02s * 2ch * 2bytes = 3840 字节）
        byte[] silence20ms = AudioPcmMixer.CreateSilenceFrameBytes(20);
        Assert.Equal(3840, silence20ms.Length);
        Assert.All(silence20ms, b => Assert.Equal((byte)0, b));

        // 2. 44100 Hz 单声道 16-bit PCM（441 帧 = 10ms）重采样为 48000 Hz 立体声 16-bit PCM（480 帧 = 1920 字节）
        var mono44kFmt = new AudioPcmFormat(44100, 1, 16, IsFloat: false);
        var mono44kBytes = new byte[441 * 2];
        for (int i = 0; i < 441; i++)
        {
            BinaryPrimitives.WriteInt16LittleEndian(mono44kBytes.AsSpan(i * 2, 2), 12000);
        }

        byte[] resampled44k = AudioPcmMixer.ConvertToStereo48kPcm16(mono44kBytes, mono44kFmt);
        Assert.Equal(480 * 4, resampled44k.Length);
        short left0 = BinaryPrimitives.ReadInt16LittleEndian(resampled44k.AsSpan(0, 2));
        short right0 = BinaryPrimitives.ReadInt16LittleEndian(resampled44k.AsSpan(2, 2));
        Assert.InRange(left0, 11900, 12100);
        Assert.Equal(left0, right0);

        // 3. 48000 Hz 32-bit 浮点双声道（960 帧 = 20ms）规整为 16-bit PCM（3840 字节）
        var float48kFmt = new AudioPcmFormat(48000, 2, 32, IsFloat: true);
        var float48kBytes = new byte[960 * 8];
        for (int i = 0; i < 960; i++)
        {
            int offset = i * 8;
            BinaryPrimitives.WriteSingleLittleEndian(float48kBytes.AsSpan(offset, 4), 0.5f);
            BinaryPrimitives.WriteSingleLittleEndian(float48kBytes.AsSpan(offset + 4, 4), -0.5f);
        }

        byte[] normalizedFloat = AudioPcmMixer.ConvertToStereo48kPcm16(float48kBytes, float48kFmt);
        Assert.Equal(3840, normalizedFloat.Length);
        short fLeft = BinaryPrimitives.ReadInt16LittleEndian(normalizedFloat.AsSpan(0, 2));
        short fRight = BinaryPrimitives.ReadInt16LittleEndian(normalizedFloat.AsSpan(2, 2));
        Assert.InRange(fLeft, 16300, 16450);
        Assert.InRange(fRight, -16450, -16300);

        // 4. 双路满幅混音软限幅不溢出（绝不回绕爆音）
        var posFull = new byte[4 * 4];
        var negFull = new byte[4 * 4];
        for (int i = 0; i < 8; i++)
        {
            BinaryPrimitives.WriteInt16LittleEndian(posFull.AsSpan(i * 2, 2), short.MaxValue);
            BinaryPrimitives.WriteInt16LittleEndian(negFull.AsSpan(i * 2, 2), short.MinValue);
        }

        byte[] mixedPos = AudioPcmMixer.MixToStereo48kPcm16(posFull, posFull);
        byte[] mixedNeg = AudioPcmMixer.MixToStereo48kPcm16(negFull, negFull);
        for (int i = 0; i < 8; i++)
        {
            short p = BinaryPrimitives.ReadInt16LittleEndian(mixedPos.AsSpan(i * 2, 2));
            short n = BinaryPrimitives.ReadInt16LittleEndian(mixedNeg.AsSpan(i * 2, 2));
            Assert.InRange(p, 28000, short.MaxValue);
            Assert.InRange(n, short.MinValue, -28000);
        }
    }

    [Fact]
    public void RecordingHudLayout_PlacesCapsuleBelowAboveOrTopRightWithWorkAreaClamping()
    {
        var workArea = new PixelRect(0, 0, 1920, 1040);
        const int capW = 340;
        const int capH = 44;

        // 1. 选区下方空间充足 -> 贴选区正下缘留 10px，水平居中于选区
        var midRegion = new PixelRect(500, 300, 400, 260);
        PixelRect below = RecordingHudLayout.ComputeCapsulePosition(true, midRegion, workArea, capW, capH);
        Assert.Equal(530, below.Left); // 500 + (400 - 340) / 2
        Assert.Equal(570, below.Top);  // 300 + 260 + 10

        // 2. 选区贴近屏幕底部，下方空间不足 -> 自动翻转到正上缘
        var bottomRegion = new PixelRect(500, 820, 400, 200); // Bottom = 1020, 1020 + 10 + 44 = 1074 > 1040
        PixelRect above = RecordingHudLayout.ComputeCapsulePosition(true, bottomRegion, workArea, capW, capH);
        Assert.Equal(530, above.Left);
        Assert.Equal(766, above.Top); // 820 - 10 - 44

        // 3. 上下都放不下（贴顶贴底高选区）-> 回退贴工作区右上角
        var tallRegion = new PixelRect(200, 20, 400, 1000);
        PixelRect fallbackTopRight = RecordingHudLayout.ComputeCapsulePosition(true, tallRegion, workArea, capW, capH);
        Assert.Equal(1920 - capW - 14, fallbackTopRight.Left);
        Assert.Equal(14, fallbackTopRight.Top);

        // 4. 全屏模式直接贴工作区右上角
        PixelRect fullscreenCapsule = RecordingHudLayout.ComputeCapsulePosition(false, null, workArea, capW, capH);
        Assert.Equal(1920 - capW - 14, fullscreenCapsule.Left);
        Assert.Equal(14, fullscreenCapsule.Top);

        // 5. 选区靠左边缘或负坐标副屏 -> 防出界钳制
        var negWorkArea = new PixelRect(-1920, 0, 1920, 1040);
        var leftEdgeRegion = new PixelRect(-1920, 200, 120, 200);
        PixelRect clampedLeft = RecordingHudLayout.ComputeCapsulePosition(true, leftEdgeRegion, negWorkArea, capW, capH);
        Assert.Equal(-1920, clampedLeft.Left);
        Assert.Equal(410, clampedLeft.Top);
    }

    [Fact]
    public async Task RecordingService_StateMachine_TimeoutForcedReset_And_EmergencyReset()
    {
        Assert.Equal(TimeSpan.FromMilliseconds(4500), RecordingService.DefaultFinalizeTimeout);

        string tempDir = Path.Combine(Path.GetTempPath(), $"cf_m4_rec_{Guid.NewGuid():N}");
        Directory.CreateDirectory(tempDir);

        try
        {
            var sysAudioConfig = new AppConfig
            {
                RecordingDir = tempDir,
                RecordSystemAudio = true,
                RecordMicrophone = false,
                ShowClicksInRecording = true
            };

            // 1. 正常开/停录流程与内录前缀、上下文投票
            var normalBackend = new MockRecordingBackend(hangOnFinalize: false);
            using var normalService = new RecordingService(
                () => sysAudioConfig,
                () => normalBackend,
                (mode, rect) => new CaptureContextInput { AppName = "chrome.exe", WindowTitle = "演示页面" },
                finalizeTimeout: TimeSpan.FromMilliseconds(300));

            Assert.Equal(RecordingPhase.Idle, normalService.Phase);

            RecordingSessionResult startRes = normalService.StartRecording(
                "fullscreen",
                new PixelRect(0, 0, 1920, 1080),
                new PixelRect(0, 0, 1920, 1080));
            Assert.True(startRes.Ok, startRes.Message);
            Assert.Equal(RecordingPhase.Recording, normalService.Phase);
            Assert.NotNull(startRes.FilePath);
            Assert.StartsWith("内录_", Path.GetFileName(startRes.FilePath!));
            Assert.EndsWith(".mp4", startRes.FilePath!);

            RecordingSessionResult stopRes = await normalService.StopAsync();
            Assert.True(stopRes.Ok, stopRes.Message);
            Assert.False(stopRes.ForcedReset);
            Assert.Equal(RecordingPhase.Idle, normalService.Phase);
            Assert.True(normalBackend.FinalizeCalled);
            Assert.False(normalBackend.ForceAbortCalled);
            Assert.NotNull(stopRes.DominantContext);
            Assert.Equal("chrome.exe", stopRes.DominantContext!.AppName);

            // 2. 卡死 Finalize 超时自动强杀并复位回 Idle
            var noSysConfig = sysAudioConfig with { RecordSystemAudio = false };
            var hungBackend = new MockRecordingBackend(hangOnFinalize: true);
            using var timeoutService = new RecordingService(
                () => noSysConfig,
                () => hungBackend,
                (mode, rect) => null,
                finalizeTimeout: TimeSpan.FromMilliseconds(180));

            RecordingSessionResult rec2 = timeoutService.StartRecording(
                "region",
                new PixelRect(100, 100, 641, 481),
                new PixelRect(0, 0, 1920, 1080));
            Assert.True(rec2.Ok, rec2.Message);
            Assert.StartsWith("录屏_", Path.GetFileName(rec2.FilePath!));
            Assert.Equal(new PixelRect(100, 100, 640, 480), hungBackend.StartedOptions?.CaptureRegion);

            RecordingSessionResult timeoutStop = await timeoutService.StopAsync();
            Assert.False(timeoutStop.Ok);
            Assert.True(timeoutStop.ForcedReset);
            Assert.True(hungBackend.ForceAbortCalled);
            Assert.Equal(RecordingPhase.Idle, timeoutService.Phase);
            hungBackend.ReleaseHungFinalize();

            // 3. EmergencyReset 一键急救复位
            var emergencyBackend = new MockRecordingBackend(hangOnFinalize: true);
            using var emergencyService = new RecordingService(
                () => noSysConfig,
                () => emergencyBackend,
                (mode, rect) => null,
                finalizeTimeout: TimeSpan.FromMilliseconds(500));

            RecordingSessionResult rec3 = emergencyService.StartRecording(
                "fullscreen",
                new PixelRect(0, 0, 1280, 720),
                new PixelRect(0, 0, 1280, 720));
            Assert.True(rec3.Ok);
            Assert.Equal(RecordingPhase.Recording, emergencyService.Phase);

            RecordingSessionResult emergencyRes = emergencyService.EmergencyReset();
            Assert.True(emergencyRes.Ok);
            Assert.True(emergencyRes.ForcedReset);
            Assert.True(emergencyBackend.ForceAbortCalled);
            Assert.Equal(RecordingPhase.Idle, emergencyService.Phase);

            // 空闲状态下再次调用 EmergencyReset 保持幂等
            RecordingSessionResult idleEmergency = emergencyService.EmergencyReset();
            Assert.True(idleEmergency.Ok);
            Assert.False(idleEmergency.ForcedReset);
            Assert.Equal(RecordingPhase.Idle, emergencyService.Phase);
        }
        finally
        {
            if (Directory.Exists(tempDir))
            {
                Directory.Delete(tempDir, recursive: true);
            }
        }
    }

    [Fact]
    public void StreamingStereo48kResampler_Resamples44100HzSineIn10msChunks_ContinuouslyWithoutBoundaryClicks()
    {
        const int sampleRate = 44100;
        const int chunkFrames = 441;
        const int chunkCount = 20;
        const int totalInputFrames = chunkFrames * chunkCount;
        const double toneHz = 440.0;
        const double amplitude = 20000.0;
        var format = new AudioPcmFormat(sampleRate, 1, 16, IsFloat: false);

        var fullInput = new byte[totalInputFrames * 2];
        for (int i = 0; i < totalInputFrames; i++)
        {
            short sample = (short)Math.Round(amplitude * Math.Sin(2.0 * Math.PI * toneHz * i / sampleRate));
            BinaryPrimitives.WriteInt16LittleEndian(fullInput.AsSpan(i * 2, 2), sample);
        }

        byte[] oneShotPcm = AudioPcmMixer.ConvertToStereo48kPcm16(fullInput, format);
        Assert.Equal(9600 * AudioPcmMixer.TargetBytesPerFrame, oneShotPcm.Length);

        var resampler = new StreamingStereo48kResampler();
        using var streamed = new MemoryStream();
        int minPacketFrames = int.MaxValue;
        int maxPacketFrames = 0;

        for (int c = 0; c < chunkCount; c++)
        {
            ReadOnlySpan<byte> chunk = fullInput.AsSpan(c * chunkFrames * 2, chunkFrames * 2);
            byte[] outChunk = resampler.ConvertToStereo48kPcm16(chunk, format);
            int outFrames = outChunk.Length / AudioPcmMixer.TargetBytesPerFrame;
            minPacketFrames = Math.Min(minPacketFrames, outFrames);
            maxPacketFrames = Math.Max(maxPacketFrames, outFrames);
            streamed.Write(outChunk);
        }

        Assert.InRange(minPacketFrames, 479, 480);
        Assert.InRange(maxPacketFrames, 479, 480);

        byte[] streamedPcm = streamed.ToArray();
        int streamedFrames = streamedPcm.Length / AudioPcmMixer.TargetBytesPerFrame;
        Assert.Equal(9599, streamedFrames);

        int maxStepDelta = 0;
        int maxDiffVsOneShot = 0;
        short prevL = 0;
        for (int f = 0; f < streamedFrames; f++)
        {
            int off = f * AudioPcmMixer.TargetBytesPerFrame;
            short l = BinaryPrimitives.ReadInt16LittleEndian(streamedPcm.AsSpan(off, 2));
            short r = BinaryPrimitives.ReadInt16LittleEndian(streamedPcm.AsSpan(off + 2, 2));
            Assert.Equal(l, r);

            short refL = BinaryPrimitives.ReadInt16LittleEndian(oneShotPcm.AsSpan(off, 2));
            maxDiffVsOneShot = Math.Max(maxDiffVsOneShot, Math.Abs(l - refL));

            if (f > 0)
            {
                maxStepDelta = Math.Max(maxStepDelta, Math.Abs(l - prevL));
            }
            prevL = l;
        }

        Assert.True(maxStepDelta <= 1250, $"检测到包边界差分异常过大: {maxStepDelta}");
        Assert.True(maxDiffVsOneShot <= 1, $"流式输出与整段重采样偏差过大: {maxDiffVsOneShot}");

        resampler.Reset();
        byte[] oddChunk1 = resampler.ConvertToStereo48kPcm16(fullInput.AsSpan(0, 448 * 2), format);
        byte[] oddChunk2 = resampler.ConvertToStereo48kPcm16(fullInput.AsSpan(448 * 2, 448 * 2), format);
        Assert.True(oddChunk1.Length > 0 && oddChunk2.Length > 0);
        short tailL = BinaryPrimitives.ReadInt16LittleEndian(oddChunk1.AsSpan(oddChunk1.Length - 4, 2));
        short headL = BinaryPrimitives.ReadInt16LittleEndian(oddChunk2.AsSpan(0, 2));
        Assert.True(Math.Abs(headL - tailL) <= 1250, $"非整除分包边界发生跳变: {Math.Abs(headL - tailL)}");

        var fmt16k = new AudioPcmFormat(16000, 1, 16, IsFloat: false);
        byte[] out16k = resampler.ConvertToStereo48kPcm16(new byte[160 * 2], fmt16k);
        Assert.True(out16k.Length > 0);
    }

    private sealed class MockRecordingBackend : IRecordingBackend
    {
        private readonly bool _hangOnFinalize;
        private readonly ManualResetEventSlim _releaseHang = new(false);

        public MockRecordingBackend(bool hangOnFinalize)
        {
            _hangOnFinalize = hangOnFinalize;
        }

        public bool IsFaulted => false;
        public string? FaultMessage => null;

        public RecordingStartOptions? StartedOptions { get; private set; }
        public bool FinalizeCalled { get; private set; }
        public bool ForceAbortCalled { get; private set; }

        public bool Start(RecordingStartOptions options, out string? errorMessage)
        {
            StartedOptions = options;
            errorMessage = null;
            return true;
        }

        public bool FinalizeRecording(out string? errorMessage)
        {
            FinalizeCalled = true;
            if (_hangOnFinalize)
            {
                _releaseHang.Wait(TimeSpan.FromSeconds(10));
            }
            errorMessage = null;
            return true;
        }

        public void ForceAbort()
        {
            ForceAbortCalled = true;
            _releaseHang.Set();
        }

        public void ReleaseHungFinalize()
        {
            _releaseHang.Set();
        }

        public void Dispose()
        {
            _releaseHang.Set();
            _releaseHang.Dispose();
        }
    }
}
