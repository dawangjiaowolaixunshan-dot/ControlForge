using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using ControlForge.App.Bridge;

namespace ControlForge.App.State;

/// <summary>
/// 全局桌面状态仓储：承载配置、最近 20 条记录与当前录屏状态，空闲 CPU 占用为 0%（绝不后台轮询外部进程）。
/// </summary>
public sealed class ControlCenterStore : INotifyPropertyChanged
{
    private readonly RustCoreBridge _bridge;
    private AppConfig _config = new();
    private RecorderStateSnapshot _recorder = new();
    private string _statusMessage = "已就绪 · 空闲常驻";
    private bool _isBusy;

    public ControlCenterStore()
        : this(new RustCoreBridge())
    {
    }

    public ControlCenterStore(RustCoreBridge bridge)
    {
        _bridge = bridge;
    }

    public event PropertyChangedEventHandler? PropertyChanged;

    public ObservableCollection<CaptureRecord> History { get; } = [];

    public AppConfig Config
    {
        get => _config;
        private set
        {
            if (_config != value)
            {
                _config = value;
                OnPropertyChanged();
                OnPropertyChanged(nameof(NamingStyle));
            }
        }
    }

    public RecorderStateSnapshot Recorder
    {
        get => _recorder;
        private set
        {
            if (_recorder != value)
            {
                _recorder = value;
                OnPropertyChanged();
                OnPropertyChanged(nameof(IsRecording));
                OnPropertyChanged(nameof(RecorderSummaryText));
            }
        }
    }

    public string StatusMessage
    {
        get => _statusMessage;
        private set
        {
            if (_statusMessage != value)
            {
                _statusMessage = value;
                OnPropertyChanged();
            }
        }
    }

    public bool IsBusy
    {
        get => _isBusy;
        private set
        {
            if (_isBusy != value)
            {
                _isBusy = value;
                OnPropertyChanged();
            }
        }
    }

    public bool IsRecording => string.Equals(Recorder.Phase, "recording", StringComparison.OrdinalIgnoreCase);

    public bool IsHistoryEmpty => History.Count == 0;

    public string HistoryCountText => History.Count == 0
        ? "暂无最近捕获记录"
        : $"最近 {History.Count} 条记录";

    public string NamingStyle => Config.NamingStyle;

    public string RecorderSummaryText => IsRecording
        ? $"正在录屏 · {Recorder.ElapsedSecs} 秒"
        : "空闲就绪 · 零后台轮询";

    public void Initialize()
    {
        _bridge.Initialize();
        RefreshLight();
    }

    public void Shutdown()
    {
        _bridge.Shutdown();
    }

    public bool RefreshLight()
    {
        IsBusy = true;
        try
        {
            LightSnapshotResponse snap = _bridge.GetLightSnapshot();
            if (!snap.Ok)
            {
                StatusMessage = snap.Message ?? "读取状态快照失败";
                return false;
            }

            if (snap.Config is not null)
            {
                Config = snap.Config;
            }

            if (snap.Recorder is not null)
            {
                Recorder = snap.Recorder;
            }

            SyncHistory(snap.History);
            return true;
        }
        finally
        {
            IsBusy = false;
        }
    }

    public bool UpdateConfig(AppConfigPatch patch, string? customSuccessMessage = null)
    {
        IsBusy = true;
        try
        {
            ConfigUpdateResponse resp = _bridge.UpdateConfig(patch);
            if (!resp.Ok)
            {
                StatusMessage = resp.Message ?? "保存设置失败";
                return false;
            }

            if (resp.Config is not null)
            {
                Config = resp.Config;
            }

            StatusMessage = customSuccessMessage ?? resp.Message ?? "设置已保存";
            return true;
        }
        finally
        {
            IsBusy = false;
        }
    }

    public bool ClearHistory()
    {
        IsBusy = true;
        try
        {
            BasicOperationResponse resp = _bridge.ClearHistory();
            if (!resp.Ok)
            {
                StatusMessage = resp.Message ?? "清空最近记录失败";
                return false;
            }

            History.Clear();
            OnPropertyChanged(nameof(IsHistoryEmpty));
            OnPropertyChanged(nameof(HistoryCountText));
            StatusMessage = resp.Message ?? "最近记录已清空";
            return true;
        }
        finally
        {
            IsBusy = false;
        }
    }

    public bool RegisterCaptureRecord(string kind, string mode, string path, long? durationSecs = null)
    {
        IsBusy = true;
        try
        {
            RegisterCaptureResponse resp = _bridge.RegisterCaptureRecord(kind, mode, path, durationSecs);
            if (!resp.Ok)
            {
                StatusMessage = resp.Message ?? "登记捕获记录失败";
                return false;
            }

            RefreshLight();
            StatusMessage = resp.Message ?? "已记录最近文件";
            return true;
        }
        finally
        {
            IsBusy = false;
        }
    }

    public void SetStatus(string message)
    {
        StatusMessage = message;
    }

    private void SyncHistory(List<CaptureRecord>? items)
    {
        History.Clear();
        if (items is not null)
        {
            foreach (CaptureRecord item in items)
            {
                History.Add(item);
            }
        }

        OnPropertyChanged(nameof(IsHistoryEmpty));
        OnPropertyChanged(nameof(HistoryCountText));
    }

    private void OnPropertyChanged([CallerMemberName] string? propertyName = null)
    {
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(propertyName));
    }
}
