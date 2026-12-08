using System.Diagnostics;
using System.IO;
using ControlForge.App.Bridge;
using ControlForge.App.State;

namespace ControlForge.App.Services;

/// <summary>
/// 录屏实时状态快照（供主控台状态仓储、托盘图标与悬浮红胶囊同步）。
/// </summary>
public sealed record RecordingStatusSnapshot(
    RecordingPhase Phase,
    string Mode,
    ulong ElapsedSecs,
    string? OutputPath,
    PixelRect? Region,
    string? LastError);

/// <summary>
/// 防卡死录屏编排服务：
/// 维护 Idle / Recording / Stopping / Error 四态状态机、仅录屏期间运行的 250ms 看门狗、
/// 2.5s 窗口上下文采样、4.5 秒停录收尾硬超时与一键急救复位。
/// </summary>
public sealed class RecordingService : IDisposable
{
    public static readonly TimeSpan DefaultFinalizeTimeout = TimeSpan.FromMilliseconds(4500);
    public static readonly TimeSpan WatchdogInterval = TimeSpan.FromMilliseconds(250);
    private const int ContextSampleTickModulo = 10; // 10 * 250ms = 2.5s

    private readonly object _stateLock = new();
    private readonly Func<AppConfig> _configProvider;
    private readonly Func<IRecordingBackend> _backendFactory;
    private readonly Func<string, PixelRect, CaptureContextInput?> _contextSamplerFunc;
    private readonly TimeSpan _finalizeTimeout;
    private readonly RecordingContextSampler _contextSampler = new();
    private readonly Stopwatch _elapsedWatch = new();

    private RecordingPhase _phase = RecordingPhase.Idle;
    private string _currentMode = string.Empty;
    private string? _outputPath;
    private PixelRect? _currentRegion;
    private ulong _elapsedSecs;
    private string? _lastError;
    private long _sessionGeneration;

    private IRecordingBackend? _activeBackend;
    private CancellationTokenSource? _watchdogCts;
    private CancellationTokenSource? _stopAbortCts;
    private bool _disposed;

    public RecordingService(ControlCenterStore store)
        : this(
            () => store.Config,
            () => new MediaFoundationRecorder(),
            CreateDefaultContextSampler(new WindowContextService()),
            DefaultFinalizeTimeout)
    {
        ArgumentNullException.ThrowIfNull(store);
    }

    public RecordingService(
        Func<AppConfig> configProvider,
        Func<IRecordingBackend> backendFactory,
        Func<string, PixelRect, CaptureContextInput?>? contextSamplerFunc = null,
        TimeSpan? finalizeTimeout = null)
    {
        _configProvider = configProvider ?? throw new ArgumentNullException(nameof(configProvider));
        _backendFactory = backendFactory ?? throw new ArgumentNullException(nameof(backendFactory));
        _contextSamplerFunc = contextSamplerFunc ?? CreateDefaultContextSampler(new WindowContextService());
        _finalizeTimeout = finalizeTimeout is TimeSpan t && t > TimeSpan.Zero ? t : DefaultFinalizeTimeout;
    }

    public event Action<RecordingStatusSnapshot>? StateChanged;
    public event Action<RecordingSessionResult>? UnexpectedStop;

    public RecordingPhase Phase
    {
        get
        {
            lock (_stateLock)
            {
                return _phase;
            }
        }
    }

    public string CurrentMode
    {
        get
        {
            lock (_stateLock)
            {
                return _currentMode;
            }
        }
    }

    public ulong ElapsedSecs
    {
        get
        {
            lock (_stateLock)
            {
                return _elapsedSecs;
            }
        }
    }

    public string? OutputPath
    {
        get
        {
            lock (_stateLock)
            {
                return _outputPath;
            }
        }
    }

    public PixelRect? CurrentRegion
    {
        get
        {
            lock (_stateLock)
            {
                return _currentRegion;
            }
        }
    }

    public RecordingStatusSnapshot GetSnapshot()
    {
        lock (_stateLock)
        {
            return BuildSnapshotLocked();
        }
    }

    /// <summary>
    /// 按规范生成当前时间戳录屏文件路径（开启系统内录使用 "内录_" 前缀，否则使用 "录屏_" 前缀）。
    /// </summary>
    public static string BuildUniqueOutputPath(string? configuredDir, bool recordSystemAudio, DateTime? timestamp = null)
    {
        string targetDir = ResolveRecordingDirectory(configuredDir);
        Directory.CreateDirectory(targetDir);

        DateTime now = timestamp ?? DateTime.Now;
        string prefix = recordSystemAudio ? "内录" : "录屏";
        string baseName = $"{prefix}_{now:yyyyMMdd_HHmmss}.mp4";
        return ScreenshotService.GenerateUniqueFilePath(targetDir, baseName);
    }

    public static string ResolveRecordingDirectory(string? configuredDir)
    {
        if (!string.IsNullOrWhiteSpace(configuredDir))
        {
            string expanded = Environment.ExpandEnvironmentVariables(configuredDir.Trim());
            if (expanded.StartsWith("~/", StringComparison.Ordinal) || expanded.StartsWith("~\\", StringComparison.Ordinal))
            {
                string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
                expanded = Path.Combine(home, expanded[2..]);
            }
            return expanded;
        }

        string videos = Environment.GetFolderPath(Environment.SpecialFolder.MyVideos);
        if (string.IsNullOrWhiteSpace(videos))
        {
            videos = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        }
        return Path.Combine(videos, "ControlForge");
    }

    /// <summary>
    /// 启动全屏或选区录屏会话。
    /// </summary>
    public RecordingSessionResult StartRecording(string mode, PixelRect rawRegion, PixelRect screenBounds)
    {
        string normalizedMode = string.Equals(mode, "region", StringComparison.OrdinalIgnoreCase)
            ? "region"
            : "fullscreen";

        PixelRect alignedRegion = RecordingGeometry.AlignEvenSize(rawRegion, screenBounds);
        if (alignedRegion.IsEmpty)
        {
            return new RecordingSessionResult(
                Ok: false,
                Cancelled: false,
                Message: "录屏区域过小或超出屏幕边界（宽高均须至少 16 像素）",
                FilePath: null,
                Mode: normalizedMode,
                DurationSecs: 0,
                ForcedReset: false,
                DominantContext: null);
        }

        AppConfig cfg = _configProvider();
        string outputPath = BuildUniqueOutputPath(cfg.RecordingDir, cfg.RecordSystemAudio);

        IRecordingBackend? backend = null;
        CancellationTokenSource? watchdogCts = null;
        long sessionGen;
        RecordingStatusSnapshot snapshot;

        lock (_stateLock)
        {
            if (_disposed)
            {
                return new RecordingSessionResult(false, false, "录屏服务已释放", null, normalizedMode, 0, false, null);
            }

            if (_phase == RecordingPhase.Recording || _phase == RecordingPhase.Stopping)
            {
                return new RecordingSessionResult(
                    Ok: false,
                    Cancelled: false,
                    Message: _phase == RecordingPhase.Stopping ? "正在停录收尾，请稍候" : "当前已有录屏任务正在进行中",
                    FilePath: _outputPath,
                    Mode: _currentMode,
                    DurationSecs: _elapsedSecs,
                    ForcedReset: false,
                    DominantContext: null);
            }

            backend = _backendFactory();
            var options = new RecordingStartOptions(
                OutputPath: outputPath,
                CaptureRegion: alignedRegion,
                RecordSystemAudio: cfg.RecordSystemAudio,
                RecordMicrophone: cfg.RecordMicrophone,
                ShowClicks: cfg.ShowClicksInRecording,
                TargetFps: 30);

            if (!backend.Start(options, out string? startError))
            {
                string errMsg = startError ?? "启动录屏后端失败";
                _phase = RecordingPhase.Error;
                _lastError = errMsg;
                RecordingStatusSnapshot errSnap = BuildSnapshotLocked();
                _phase = RecordingPhase.Idle;

                backend.Dispose();
                NotifyStateChanged(errSnap);
                NotifyStateChanged(GetSnapshot());

                return new RecordingSessionResult(
                    Ok: false,
                    Cancelled: false,
                    Message: errMsg,
                    FilePath: null,
                    Mode: normalizedMode,
                    DurationSecs: 0,
                    ForcedReset: false,
                    DominantContext: null);
            }

            _sessionGeneration++;
            sessionGen = _sessionGeneration;

            _phase = RecordingPhase.Recording;
            _currentMode = normalizedMode;
            _outputPath = outputPath;
            _currentRegion = alignedRegion;
            _elapsedSecs = 0;
            _lastError = null;
            _activeBackend = backend;

            _contextSampler.Reset();
            _elapsedWatch.Restart();

            _watchdogCts?.Cancel();
            _watchdogCts?.Dispose();
            watchdogCts = new CancellationTokenSource();
            _watchdogCts = watchdogCts;

            snapshot = BuildSnapshotLocked();
        }

        // 首次启动即采样一次上下文
        SampleContextSafe(normalizedMode, alignedRegion);
        NotifyStateChanged(snapshot);

        _ = Task.Run(() => RunWatchdogLoopAsync(sessionGen, backend, normalizedMode, alignedRegion, watchdogCts.Token));

        return new RecordingSessionResult(
            Ok: true,
            Cancelled: false,
            Message: normalizedMode == "region" ? "选区录屏已开始" : "全屏录屏已开始",
            FilePath: outputPath,
            Mode: normalizedMode,
            DurationSecs: 0,
            ForcedReset: false,
            DominantContext: null);
    }

    /// <summary>
    /// 正常停录：切换至 Stopping 状态并执行 Finalize，超过 4.5 秒硬超时则强杀管线并强制复位到 Idle。
    /// </summary>
    public async Task<RecordingSessionResult> StopAsync()
    {
        IRecordingBackend? backend;
        string? outputPath;
        string mode;
        ulong durationSecs;
        long sessionGen;
        CancellationTokenSource stopAbortCts;
        RecordingStatusSnapshot stoppingSnap;

        lock (_stateLock)
        {
            if (_phase == RecordingPhase.Idle)
            {
                return new RecordingSessionResult(
                    Ok: false,
                    Cancelled: true,
                    Message: "当前没有进行中的录屏",
                    FilePath: null,
                    Mode: string.Empty,
                    DurationSecs: 0,
                    ForcedReset: false,
                    DominantContext: null);
            }

            if (_phase == RecordingPhase.Stopping)
            {
                return new RecordingSessionResult(
                    Ok: false,
                    Cancelled: false,
                    Message: "正在停录收尾，请稍候",
                    FilePath: _outputPath,
                    Mode: _currentMode,
                    DurationSecs: _elapsedSecs,
                    ForcedReset: false,
                    DominantContext: null);
            }

            _phase = RecordingPhase.Stopping;
            backend = _activeBackend;
            outputPath = _outputPath;
            mode = _currentMode;
            durationSecs = ComputeCurrentDurationSecsLocked();
            _elapsedSecs = durationSecs;
            sessionGen = _sessionGeneration;

            _watchdogCts?.Cancel();
            _watchdogCts?.Dispose();
            _watchdogCts = null;

            _stopAbortCts?.Cancel();
            _stopAbortCts?.Dispose();
            stopAbortCts = new CancellationTokenSource();
            _stopAbortCts = stopAbortCts;

            stoppingSnap = BuildSnapshotLocked();
        }

        NotifyStateChanged(stoppingSnap);

        if (backend is null)
        {
            ResetToIdleIfGenerationMatches(sessionGen, errorMessage: null);
            return new RecordingSessionResult(false, false, "录屏后端已丢失，已复位为空闲状态", null, mode, durationSecs, true, null);
        }

        string? finalizeError = null;
        Task<bool> finalizeTask = Task.Run(() =>
        {
            try
            {
                return backend.FinalizeRecording(out finalizeError);
            }
            catch (Exception ex)
            {
                finalizeError = ex.Message;
                return false;
            }
        });

        Task timeoutTask = Task.Delay(_finalizeTimeout, stopAbortCts.Token);
        Task completed = await Task.WhenAny(finalizeTask, timeoutTask).ConfigureAwait(false);

        if (completed == finalizeTask && !stopAbortCts.IsCancellationRequested)
        {
            bool finOk = await finalizeTask.ConfigureAwait(false);
            CaptureContextInput? dominant = _contextSampler.ResolveDominantContext();

            try
            {
                backend.Dispose();
            }
            catch
            {
                // 清理容错
            }

            ResetToIdleIfGenerationMatches(sessionGen, finOk ? null : finalizeError);

            string msg = finOk
                ? "录屏已保存"
                : (string.IsNullOrWhiteSpace(finalizeError) ? "停录收尾失败" : finalizeError!);

            return new RecordingSessionResult(
                Ok: finOk,
                Cancelled: false,
                Message: msg,
                FilePath: finOk ? outputPath : null,
                Mode: mode,
                DurationSecs: durationSecs,
                ForcedReset: false,
                DominantContext: dominant);
        }

        // 超过 4.5s 硬超时或被急救复位中断：立即强制中止管线并回到 Idle
        bool abortedByEmergency = stopAbortCts.IsCancellationRequested;
        CaptureContextInput? timeoutContext = _contextSampler.ResolveDominantContext();

        try
        {
            backend.ForceAbort();
            backend.Dispose();
        }
        catch
        {
            // 强制中止容错
        }

        ResetToIdleIfGenerationMatches(
            sessionGen,
            abortedByEmergency ? null : "停录收尾超时（4.5 秒）已强制复位");

        string forcedMsg = abortedByEmergency
            ? "已强制中止录屏并复位为空闲状态"
            : "停录收尾超过 4.5 秒，已强制中止管线并复位为空闲状态";

        return new RecordingSessionResult(
            Ok: false,
            Cancelled: false,
            Message: forcedMsg,
            FilePath: null,
            Mode: mode,
            DurationSecs: durationSecs,
            ForcedReset: true,
            DominantContext: timeoutContext);
    }

    /// <summary>
    /// 一键急救复位：无条件强行终止任何进行中或卡死的录屏状态，立即回到 Idle。
    /// </summary>
    public RecordingSessionResult EmergencyReset()
    {
        IRecordingBackend? backend;
        bool hadActive;
        string prevMode;
        ulong prevDuration;
        RecordingStatusSnapshot idleSnap;

        lock (_stateLock)
        {
            hadActive = _phase != RecordingPhase.Idle || _activeBackend is not null;
            prevMode = _currentMode;
            prevDuration = ComputeCurrentDurationSecsLocked();

            _sessionGeneration++;
            backend = _activeBackend;
            _activeBackend = null;

            _watchdogCts?.Cancel();
            _watchdogCts?.Dispose();
            _watchdogCts = null;

            _stopAbortCts?.Cancel();
            _stopAbortCts?.Dispose();
            _stopAbortCts = null;

            _phase = RecordingPhase.Idle;
            _currentMode = string.Empty;
            _outputPath = null;
            _currentRegion = null;
            _elapsedSecs = 0;
            _lastError = null;

            _elapsedWatch.Reset();
            _contextSampler.Reset();
            idleSnap = BuildSnapshotLocked();
        }

        if (backend is not null)
        {
            try
            {
                backend.ForceAbort();
                backend.Dispose();
            }
            catch
            {
                // 急救复位绝不抛异常
            }
        }

        NotifyStateChanged(idleSnap);

        return new RecordingSessionResult(
            Ok: true,
            Cancelled: false,
            Message: hadActive
                ? "已强制中止卡死录屏并复位为空闲状态"
                : "当前无活跃录屏，状态已确认空闲",
            FilePath: null,
            Mode: prevMode,
            DurationSecs: prevDuration,
            ForcedReset: hadActive,
            DominantContext: null);
    }

    public void Dispose()
    {
        lock (_stateLock)
        {
            if (_disposed)
            {
                return;
            }
            _disposed = true;
        }

        _ = EmergencyReset();
    }

    private async Task RunWatchdogLoopAsync(
        long sessionGen,
        IRecordingBackend backend,
        string mode,
        PixelRect region,
        CancellationToken token)
    {
        using var timer = new PeriodicTimer(WatchdogInterval);
        int tickCount = 0;

        try
        {
            while (await timer.WaitForNextTickAsync(token).ConfigureAwait(false))
            {
                tickCount++;

                bool faulted = backend.IsFaulted;
                RecordingStatusSnapshot? errorSnap = null;
                RecordingStatusSnapshot? updateSnap = null;
                RecordingSessionResult? unexpectedResult = null;

                lock (_stateLock)
                {
                    if (_sessionGeneration != sessionGen || _phase != RecordingPhase.Recording)
                    {
                        break;
                    }

                    ulong nowSecs = ComputeCurrentDurationSecsLocked();
                    if (faulted)
                    {
                        string faultMsg = backend.FaultMessage ?? "录屏采集或编码管线意外中断";
                        string? failedPath = _outputPath;
                        _sessionGeneration++;
                        _activeBackend = null;

                        _phase = RecordingPhase.Error;
                        _lastError = faultMsg;
                        errorSnap = BuildSnapshotLocked();

                        _phase = RecordingPhase.Idle;
                        _currentMode = string.Empty;
                        _outputPath = null;
                        _currentRegion = null;
                        _elapsedSecs = 0;
                        _elapsedWatch.Reset();

                        RecordingStatusSnapshot idleSnap = BuildSnapshotLocked();
                        CaptureContextInput? dominant = _contextSampler.ResolveDominantContext();
                        _contextSampler.Reset();

                        unexpectedResult = new RecordingSessionResult(
                            Ok: false,
                            Cancelled: false,
                            Message: faultMsg,
                            FilePath: failedPath,
                            Mode: mode,
                            DurationSecs: nowSecs,
                            ForcedReset: true,
                            DominantContext: dominant);

                        updateSnap = idleSnap;
                    }
                    else if (nowSecs != _elapsedSecs)
                    {
                        _elapsedSecs = nowSecs;
                        updateSnap = BuildSnapshotLocked();
                    }
                }

                if (unexpectedResult is not null)
                {
                    try
                    {
                        backend.ForceAbort();
                        backend.Dispose();
                    }
                    catch
                    {
                        // 看门狗清理容错
                    }

                    if (errorSnap is not null)
                    {
                        NotifyStateChanged(errorSnap);
                    }

                    if (updateSnap is not null)
                    {
                        NotifyStateChanged(updateSnap);
                    }

                    UnexpectedStop?.Invoke(unexpectedResult);
                    break;
                }

                if (updateSnap is not null)
                {
                    NotifyStateChanged(updateSnap);
                }

                if (tickCount % ContextSampleTickModulo == 0)
                {
                    SampleContextSafe(mode, region);
                }
            }
        }
        catch (OperationCanceledException)
        {
            // 正常停止看门狗
        }
    }

    private void SampleContextSafe(string mode, PixelRect region)
    {
        try
        {
            CaptureContextInput? ctx = _contextSamplerFunc(mode, region);
            _contextSampler.RecordSample(ctx);
        }
        catch
        {
            // 上下文采样仅作辅助元数据，绝不干扰录屏主流程
        }
    }

    private static Func<string, PixelRect, CaptureContextInput?> CreateDefaultContextSampler(WindowContextService service)
    {
        return (mode, region) =>
        {
            if (string.Equals(mode, "region", StringComparison.OrdinalIgnoreCase))
            {
                IReadOnlyList<WindowInfo> visible = service.EnumerateVisibleWindows();
                WindowInfo? matched = WindowContextService.MatchBestWindowForRegion(region, visible);
                CaptureContextInput? regionCtx = WindowContextService.ToCaptureContext(matched);
                if (regionCtx is not null)
                {
                    return regionCtx;
                }
            }

            return service.CaptureForegroundContext();
        };
    }

    private void ResetToIdleIfGenerationMatches(long sessionGen, string? errorMessage)
    {
        RecordingStatusSnapshot? errSnap = null;
        RecordingStatusSnapshot? idleSnap = null;

        lock (_stateLock)
        {
            if (_sessionGeneration != sessionGen)
            {
                return;
            }

            _sessionGeneration++;
            _activeBackend = null;
            _watchdogCts?.Cancel();
            _watchdogCts?.Dispose();
            _watchdogCts = null;

            _stopAbortCts?.Dispose();
            _stopAbortCts = null;

            if (!string.IsNullOrWhiteSpace(errorMessage))
            {
                _phase = RecordingPhase.Error;
                _lastError = errorMessage;
                errSnap = BuildSnapshotLocked();
            }

            _phase = RecordingPhase.Idle;
            _currentMode = string.Empty;
            _outputPath = null;
            _currentRegion = null;
            _elapsedSecs = 0;
            _elapsedWatch.Reset();
            _contextSampler.Reset();

            idleSnap = BuildSnapshotLocked();
        }

        if (errSnap is not null)
        {
            NotifyStateChanged(errSnap);
        }

        if (idleSnap is not null)
        {
            NotifyStateChanged(idleSnap);
        }
    }

    private ulong ComputeCurrentDurationSecsLocked()
    {
        return _elapsedWatch.IsRunning
            ? (ulong)Math.Max(0L, (long)_elapsedWatch.Elapsed.TotalSeconds)
            : _elapsedSecs;
    }

    private RecordingStatusSnapshot BuildSnapshotLocked()
    {
        return new RecordingStatusSnapshot(
            Phase: _phase,
            Mode: _currentMode,
            ElapsedSecs: _elapsedSecs,
            OutputPath: _outputPath,
            Region: _currentRegion,
            LastError: _lastError);
    }

    private void NotifyStateChanged(RecordingStatusSnapshot snapshot)
    {
        StateChanged?.Invoke(snapshot);
    }
}
