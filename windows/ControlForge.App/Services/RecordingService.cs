using System.Diagnostics;
using System.IO;
using ControlForge.App.Bridge;
using ControlForge.App.State;

namespace ControlForge.App.Services;

public sealed record RecordingStatusSnapshot(RecordingPhase Phase, string Mode, ulong ElapsedSecs, string? OutputPath, PixelRect? Region, string? LastError);

/// <summary>防卡死录屏编排服务：四态状态机、250ms 看门狗、2.5s 上下文采样、4.5s 停录硬超时与急救复位。</summary>
public sealed class RecordingService : IDisposable
{
    public static readonly TimeSpan DefaultFinalizeTimeout = TimeSpan.FromMilliseconds(4500);
    public static readonly TimeSpan WatchdogInterval = TimeSpan.FromMilliseconds(250);
    private const int ContextSampleTickModulo = 10;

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
        : this(() => store.Config, () => new MediaFoundationRecorder(), CreateDefaultContextSampler(new WindowContextService()), DefaultFinalizeTimeout)
        => ArgumentNullException.ThrowIfNull(store);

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

    public RecordingPhase Phase { get { lock (_stateLock) return _phase; } }
    public string CurrentMode { get { lock (_stateLock) return _currentMode; } }
    public ulong ElapsedSecs { get { lock (_stateLock) return _elapsedSecs; } }
    public string? OutputPath { get { lock (_stateLock) return _outputPath; } }
    public PixelRect? CurrentRegion { get { lock (_stateLock) return _currentRegion; } }
    public RecordingStatusSnapshot GetSnapshot() { lock (_stateLock) return BuildSnapshotLocked(); }

    public static string BuildUniqueOutputPath(string? configuredDir, bool recordSystemAudio, DateTime? timestamp = null)
    {
        string targetDir = ResolveRecordingDirectory(configuredDir);
        Directory.CreateDirectory(targetDir);
        DateTime now = timestamp ?? DateTime.Now;
        return ScreenshotService.GenerateUniqueFilePath(targetDir, $"{(recordSystemAudio ? "内录" : "录屏")}_{now:yyyyMMdd_HHmmss}.mp4");
    }

    public static string ResolveRecordingDirectory(string? configuredDir)
    {
        if (!string.IsNullOrWhiteSpace(configuredDir))
        {
            string exp = Environment.ExpandEnvironmentVariables(configuredDir.Trim());
            if (exp.StartsWith("~/", StringComparison.Ordinal) || exp.StartsWith("~\\", StringComparison.Ordinal))
                exp = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), exp[2..]);
            return exp;
        }
        string videos = Environment.GetFolderPath(Environment.SpecialFolder.MyVideos);
        if (string.IsNullOrWhiteSpace(videos)) videos = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        return Path.Combine(videos, "ControlForge");
    }

    public RecordingSessionResult StartRecording(string mode, PixelRect rawRegion, PixelRect screenBounds)
    {
        string normalizedMode = string.Equals(mode, "region", StringComparison.OrdinalIgnoreCase) ? "region" : "fullscreen";
        PixelRect aligned = RecordingGeometry.AlignEvenSize(rawRegion, screenBounds);
        if (aligned.IsEmpty)
            return new(false, false, "录屏区域过小或超出屏幕边界（宽高均须至少 16 像素）", null, normalizedMode, 0, false, null);

        AppConfig cfg = _configProvider();
        string outputPath = BuildUniqueOutputPath(cfg.RecordingDir, cfg.RecordSystemAudio);
        IRecordingBackend backend;
        CancellationTokenSource watchdogCts;
        long sessionGen;
        RecordingStatusSnapshot snapshot;

        lock (_stateLock)
        {
            if (_disposed) return new(false, false, "录屏服务已释放", null, normalizedMode, 0, false, null);
            if (_phase is RecordingPhase.Recording or RecordingPhase.Stopping)
                return new(false, false, _phase == RecordingPhase.Stopping ? "正在停录收尾，请稍候" : "当前已有录屏任务正在进行中", _outputPath, _currentMode, _elapsedSecs, false, null);

            backend = _backendFactory();
            var options = new RecordingStartOptions(outputPath, aligned, cfg.RecordSystemAudio, cfg.RecordMicrophone, cfg.ShowClicksInRecording, 30);
            if (!backend.Start(options, out string? startError))
            {
                string errMsg = startError ?? "启动录屏后端失败";
                _phase = RecordingPhase.Error; _lastError = errMsg;
                RecordingStatusSnapshot errSnap = BuildSnapshotLocked();
                _phase = RecordingPhase.Idle;
                backend.Dispose();
                StateChanged?.Invoke(errSnap);
                StateChanged?.Invoke(GetSnapshot());
                return new(false, false, errMsg, null, normalizedMode, 0, false, null);
            }

            sessionGen = ++_sessionGeneration;
            _phase = RecordingPhase.Recording;
            _currentMode = normalizedMode;
            _outputPath = outputPath;
            _currentRegion = aligned;
            _elapsedSecs = 0;
            _lastError = null;
            _activeBackend = backend;
            _contextSampler.Reset();
            _elapsedWatch.Restart();
            _watchdogCts?.Cancel(); _watchdogCts?.Dispose();
            watchdogCts = new CancellationTokenSource();
            _watchdogCts = watchdogCts;
            snapshot = BuildSnapshotLocked();
        }

        SampleContextSafe(normalizedMode, aligned);
        StateChanged?.Invoke(snapshot);
        _ = Task.Run(() => RunWatchdogLoopAsync(sessionGen, backend, normalizedMode, aligned, watchdogCts.Token));
        return new(true, false, normalizedMode == "region" ? "选区录屏已开始" : "全屏录屏已开始", outputPath, normalizedMode, 0, false, null);
    }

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
            if (_phase == RecordingPhase.Idle) return new(false, true, "当前没有进行中的录屏", null, string.Empty, 0, false, null);
            if (_phase == RecordingPhase.Stopping) return new(false, false, "正在停录收尾，请稍候", _outputPath, _currentMode, _elapsedSecs, false, null);

            _phase = RecordingPhase.Stopping;
            backend = _activeBackend; outputPath = _outputPath; mode = _currentMode;
            durationSecs = ComputeDurationLocked(); _elapsedSecs = durationSecs; sessionGen = _sessionGeneration;
            _watchdogCts?.Cancel(); _watchdogCts?.Dispose(); _watchdogCts = null;
            _stopAbortCts?.Cancel(); _stopAbortCts?.Dispose();
            stopAbortCts = new CancellationTokenSource(); _stopAbortCts = stopAbortCts;
            stoppingSnap = BuildSnapshotLocked();
        }

        StateChanged?.Invoke(stoppingSnap);
        if (backend is null)
        {
            ResetToIdleIfGenerationMatches(sessionGen, null);
            return new(false, false, "录屏后端已丢失，已复位为空闲状态", null, mode, durationSecs, true, null);
        }

        string? finalizeError = null;
        Task<bool> finalizeTask = Task.Run(() => { try { return backend.FinalizeRecording(out finalizeError); } catch (Exception ex) { finalizeError = ex.Message; return false; } });
        Task completed = await Task.WhenAny(finalizeTask, Task.Delay(_finalizeTimeout, stopAbortCts.Token)).ConfigureAwait(false);

        if (completed == finalizeTask && !stopAbortCts.IsCancellationRequested)
        {
            bool finOk = await finalizeTask.ConfigureAwait(false);
            CaptureContextInput? dominant = _contextSampler.ResolveDominantContext();
            try { backend.Dispose(); } catch { }
            ResetToIdleIfGenerationMatches(sessionGen, finOk ? null : finalizeError);
            return new(finOk, false, finOk ? "录屏已保存" : (string.IsNullOrWhiteSpace(finalizeError) ? "停录收尾失败" : finalizeError!), finOk ? outputPath : null, mode, durationSecs, false, dominant);
        }

        bool abortedByEmergency = stopAbortCts.IsCancellationRequested;
        CaptureContextInput? timeoutCtx = _contextSampler.ResolveDominantContext();
        try { backend.ForceAbort(); backend.Dispose(); } catch { }
        ResetToIdleIfGenerationMatches(sessionGen, abortedByEmergency ? null : "停录收尾超时（4.5 秒）已强制复位");
        return new(false, false, abortedByEmergency ? "已强制中止录屏并复位为空闲状态" : "停录收尾超过 4.5 秒，已强制中止管线并复位为空闲状态", null, mode, durationSecs, true, timeoutCtx);
    }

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
            prevMode = _currentMode; prevDuration = ComputeDurationLocked();
            _sessionGeneration++;
            backend = _activeBackend; _activeBackend = null;
            _watchdogCts?.Cancel(); _watchdogCts?.Dispose(); _watchdogCts = null;
            _stopAbortCts?.Cancel(); _stopAbortCts?.Dispose(); _stopAbortCts = null;
            ClearSessionStateLocked();
            idleSnap = BuildSnapshotLocked();
        }

        if (backend is not null) { try { backend.ForceAbort(); backend.Dispose(); } catch { } }
        StateChanged?.Invoke(idleSnap);
        return new(true, false, hadActive ? "已强制中止卡死录屏并复位为空闲状态" : "当前无活跃录屏，状态已确认空闲", null, prevMode, prevDuration, hadActive, null);
    }

    public void Dispose()
    {
        lock (_stateLock) { if (_disposed) return; _disposed = true; }
        _ = EmergencyReset();
    }

    private async Task RunWatchdogLoopAsync(long sessionGen, IRecordingBackend backend, string mode, PixelRect region, CancellationToken token)
    {
        using var timer = new PeriodicTimer(WatchdogInterval);
        int tickCount = 0;
        try
        {
            while (await timer.WaitForNextTickAsync(token).ConfigureAwait(false))
            {
                tickCount++;
                bool faulted = backend.IsFaulted;
                RecordingStatusSnapshot? errorSnap = null, updateSnap = null;
                RecordingSessionResult? unexpected = null;

                lock (_stateLock)
                {
                    if (_sessionGeneration != sessionGen || _phase != RecordingPhase.Recording) break;
                    ulong nowSecs = ComputeDurationLocked();
                    if (faulted)
                    {
                        string faultMsg = backend.FaultMessage ?? "录屏采集或编码管线意外中断";
                        string? failedPath = _outputPath;
                        _sessionGeneration++; _activeBackend = null;
                        _phase = RecordingPhase.Error; _lastError = faultMsg;
                        errorSnap = BuildSnapshotLocked();
                        CaptureContextInput? dominant = _contextSampler.ResolveDominantContext();
                        ClearSessionStateLocked();
                        updateSnap = BuildSnapshotLocked();
                        unexpected = new(false, false, faultMsg, failedPath, mode, nowSecs, true, dominant);
                    }
                    else if (nowSecs != _elapsedSecs) { _elapsedSecs = nowSecs; updateSnap = BuildSnapshotLocked(); }
                }

                if (unexpected is not null)
                {
                    try { backend.ForceAbort(); backend.Dispose(); } catch { }
                    if (errorSnap is not null) StateChanged?.Invoke(errorSnap);
                    if (updateSnap is not null) StateChanged?.Invoke(updateSnap);
                    UnexpectedStop?.Invoke(unexpected);
                    break;
                }
                if (updateSnap is not null) StateChanged?.Invoke(updateSnap);
                if (tickCount % ContextSampleTickModulo == 0) SampleContextSafe(mode, region);
            }
        }
        catch (OperationCanceledException) { }
    }

    private void SampleContextSafe(string mode, PixelRect region) { try { _contextSampler.RecordSample(_contextSamplerFunc(mode, region)); } catch { } }

    private static Func<string, PixelRect, CaptureContextInput?> CreateDefaultContextSampler(WindowContextService service) => (mode, region) =>
    {
        if (string.Equals(mode, "region", StringComparison.OrdinalIgnoreCase))
        {
            CaptureContextInput? ctx = WindowContextService.ToCaptureContext(WindowContextService.MatchBestWindowForRegion(region, service.EnumerateVisibleWindows()));
            if (ctx is not null) return ctx;
        }
        return service.CaptureForegroundContext();
    };

    private void ResetToIdleIfGenerationMatches(long sessionGen, string? errorMessage)
    {
        RecordingStatusSnapshot? errSnap = null, idleSnap = null;
        lock (_stateLock)
        {
            if (_sessionGeneration != sessionGen) return;
            _sessionGeneration++; _activeBackend = null;
            _watchdogCts?.Cancel(); _watchdogCts?.Dispose(); _watchdogCts = null;
            _stopAbortCts?.Dispose(); _stopAbortCts = null;
            if (!string.IsNullOrWhiteSpace(errorMessage)) { _phase = RecordingPhase.Error; _lastError = errorMessage; errSnap = BuildSnapshotLocked(); }
            ClearSessionStateLocked();
            idleSnap = BuildSnapshotLocked();
        }
        if (errSnap is not null) StateChanged?.Invoke(errSnap);
        if (idleSnap is not null) StateChanged?.Invoke(idleSnap);
    }

    private void ClearSessionStateLocked()
    {
        _phase = RecordingPhase.Idle; _currentMode = string.Empty; _outputPath = null; _currentRegion = null;
        _elapsedSecs = 0; _lastError = null; _elapsedWatch.Reset(); _contextSampler.Reset();
    }

    private ulong ComputeDurationLocked() => _elapsedWatch.IsRunning ? (ulong)Math.Max(0L, (long)_elapsedWatch.Elapsed.TotalSeconds) : _elapsedSecs;
    private RecordingStatusSnapshot BuildSnapshotLocked() => new(_phase, _currentMode, _elapsedSecs, _outputPath, _currentRegion, _lastError);
}
