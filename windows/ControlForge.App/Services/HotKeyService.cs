using System.IO;
using System.Runtime.InteropServices;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Windows.Input;
using System.Windows.Interop;
using ControlForge.App.Bridge;

namespace ControlForge.App.Services;

/// <summary>
/// 与 macOS FloatingSupport.swift 对齐的 8 组全局快捷键动作枚举。
/// </summary>
public enum HotKeyAction
{
    TogglePanel = 1,
    ScreenshotRegion = 2,
    ScreenshotFullscreen = 3,
    ToggleRecordFullscreen = 4,
    ToggleRecordRegion = 5,
    EmergencyReset = 6,
    OcrRegion = 7,
    VoiceAnnotateRegion = 8
}

public sealed record HotKeyBinding
{
    [JsonPropertyName("action")]
    public string ActionKey { get; init; } = string.Empty;

    [JsonPropertyName("modifiers")]
    public uint Modifiers { get; init; }

    [JsonPropertyName("virtual_key")]
    public uint VirtualKey { get; init; }

    [JsonIgnore]
    public HotKeyAction Action => HotKeyBindings.ParseActionKey(ActionKey);

    [JsonIgnore]
    public string DisplayName => HotKeyBindings.GetDisplayName(Action);

    [JsonIgnore]
    public string ShortcutText => HotKeyBindings.FormatShortcut(Modifiers, VirtualKey);
}

/// <summary>
/// 纯逻辑全局热键配置管理：校验、内部冲突检测与 %LOCALAPPDATA%\ControlForge\hotkeys.json 持久化。
/// </summary>
public sealed class HotKeyBindings
{
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true,
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping
    };

    private sealed record StoredHotKeysDocument
    {
        [JsonPropertyName("version")]
        public int Version { get; init; } = 1;

        [JsonPropertyName("bindings")]
        public List<HotKeyBinding> Bindings { get; init; } = [];
    }

    private readonly Dictionary<HotKeyAction, HotKeyBinding> _bindings = new();

    private HotKeyBindings(IEnumerable<HotKeyBinding> items)
    {
        foreach (HotKeyBinding item in items)
        {
            if (TryParseActionKey(item.ActionKey, out HotKeyAction action))
            {
                _bindings[action] = item;
            }
        }

        // 补齐缺失项以保持向后兼容
        foreach (HotKeyBinding def in CreateDefaultList())
        {
            if (!_bindings.ContainsKey(def.Action))
            {
                _bindings[def.Action] = def;
            }
        }
    }

    public static string DefaultFilePath
    {
        get
        {
            string localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            if (string.IsNullOrWhiteSpace(localAppData))
            {
                localAppData = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            }
            return Path.Combine(localAppData, "ControlForge", "hotkeys.json");
        }
    }

    public IReadOnlyList<HotKeyBinding> OrderedBindings =>
        Enum.GetValues<HotKeyAction>()
            .Select(a => _bindings[a])
            .ToList();

    public HotKeyBinding GetBinding(HotKeyAction action) => _bindings[action];

    public static HotKeyBindings CreateDefaults() => new(CreateDefaultList());

    public static HotKeyBindings LoadFromFile(string? filePath = null)
    {
        string target = filePath ?? DefaultFilePath;
        try
        {
            if (!File.Exists(target))
            {
                return CreateDefaults();
            }

            string json = File.ReadAllText(target);
            return DeserializeFromJson(json) ?? CreateDefaults();
        }
        catch
        {
            return CreateDefaults();
        }
    }

    public void SaveToFile(string? filePath = null)
    {
        string target = filePath ?? DefaultFilePath;
        string? dir = Path.GetDirectoryName(target);
        if (!string.IsNullOrWhiteSpace(dir))
        {
            Directory.CreateDirectory(dir);
        }

        string tmpPath = target + ".tmp";
        string json = SerializeToJson();
        File.WriteAllText(tmpPath, json);
        File.Move(tmpPath, target, overwrite: true);
    }

    public string SerializeToJson()
    {
        var doc = new StoredHotKeysDocument
        {
            Version = 1,
            Bindings = OrderedBindings.ToList()
        };
        return JsonSerializer.Serialize(doc, JsonOptions);
    }

    public static HotKeyBindings? DeserializeFromJson(string json)
    {
        if (string.IsNullOrWhiteSpace(json))
        {
            return null;
        }

        try
        {
            var doc = JsonSerializer.Deserialize<StoredHotKeysDocument>(json, JsonOptions);
            if (doc?.Bindings is null || doc.Bindings.Count == 0)
            {
                return null;
            }
            return new HotKeyBindings(doc.Bindings);
        }
        catch
        {
            return null;
        }
    }

    public static bool ValidateCombination(uint modifiers, uint virtualKey, out string? errorMessage)
    {
        uint cleanMods = NormalizeModifiers(modifiers);
        if (virtualKey == 0)
        {
            errorMessage = "请按下有效的主键（字母、数字或功能键）";
            return false;
        }

        bool hasPrimaryModifier =
            (cleanMods & (Win32Interop.MOD_ALT | Win32Interop.MOD_CONTROL | Win32Interop.MOD_WIN)) != 0;
        if (!hasPrimaryModifier)
        {
            errorMessage = "快捷键至少需包含 Alt、Ctrl 或 Win 修饰键之一，以免与打字输入冲突";
            return false;
        }

        errorMessage = null;
        return true;
    }

    public HotKeyAction? FindInternalConflict(HotKeyAction selfAction, uint modifiers, uint virtualKey)
    {
        uint cleanMods = NormalizeModifiers(modifiers);
        foreach ((HotKeyAction action, HotKeyBinding binding) in _bindings)
        {
            if (action == selfAction)
            {
                continue;
            }

            if (NormalizeModifiers(binding.Modifiers) == cleanMods && binding.VirtualKey == virtualKey)
            {
                return action;
            }
        }
        return null;
    }

    public void SetBinding(HotKeyAction action, uint modifiers, uint virtualKey)
    {
        _bindings[action] = new HotKeyBinding
        {
            ActionKey = GetActionKey(action),
            Modifiers = NormalizeModifiers(modifiers),
            VirtualKey = virtualKey
        };
    }

    public void ResetDefaults()
    {
        foreach (HotKeyBinding item in CreateDefaultList())
        {
            _bindings[item.Action] = item;
        }
    }

    public static uint NormalizeModifiers(uint modifiers)
    {
        const uint validMask =
            Win32Interop.MOD_ALT |
            Win32Interop.MOD_CONTROL |
            Win32Interop.MOD_SHIFT |
            Win32Interop.MOD_WIN;
        return modifiers & validMask;
    }

    public static bool TryConvertWpfKeyEvent(
        Key key,
        Key systemKey,
        ModifierKeys wpfModifiers,
        out uint win32Modifiers,
        out uint virtualKey)
    {
        Key realKey = key == Key.System ? systemKey : key;
        if (realKey is Key.None or Key.LeftAlt or Key.RightAlt or Key.LeftCtrl or Key.RightCtrl
            or Key.LeftShift or Key.RightShift or Key.LWin or Key.RWin)
        {
            win32Modifiers = 0;
            virtualKey = 0;
            return false;
        }

        uint mods = 0;
        if (wpfModifiers.HasFlag(ModifierKeys.Control)) mods |= Win32Interop.MOD_CONTROL;
        if (wpfModifiers.HasFlag(ModifierKeys.Alt)) mods |= Win32Interop.MOD_ALT;
        if (wpfModifiers.HasFlag(ModifierKeys.Shift)) mods |= Win32Interop.MOD_SHIFT;
        if (wpfModifiers.HasFlag(ModifierKeys.Windows)) mods |= Win32Interop.MOD_WIN;

        int vk = KeyInterop.VirtualKeyFromKey(realKey);
        if (vk <= 0)
        {
            win32Modifiers = 0;
            virtualKey = 0;
            return false;
        }

        win32Modifiers = mods;
        virtualKey = (uint)vk;
        return true;
    }

    public static string FormatShortcut(uint modifiers, uint virtualKey)
    {
        var parts = new List<string>(5);
        uint cleanMods = NormalizeModifiers(modifiers);
        if ((cleanMods & Win32Interop.MOD_CONTROL) != 0) parts.Add("Ctrl");
        if ((cleanMods & Win32Interop.MOD_ALT) != 0) parts.Add("Alt");
        if ((cleanMods & Win32Interop.MOD_SHIFT) != 0) parts.Add("Shift");
        if ((cleanMods & Win32Interop.MOD_WIN) != 0) parts.Add("Win");
        parts.Add(FormatVirtualKey(virtualKey));
        return string.Join(" + ", parts);
    }

    public static string FormatVirtualKey(uint vk) => vk switch
    {
        >= 0x30 and <= 0x39 => ((char)vk).ToString(),
        >= 0x41 and <= 0x5A => ((char)vk).ToString(),
        >= 0x70 and <= 0x7B => $"F{vk - 0x6F}",
        0x20 => "Space",
        0x09 => "Tab",
        0x0D => "Enter",
        0x24 => "Home",
        0x23 => "End",
        0x21 => "PageUp",
        0x22 => "PageDown",
        0x25 => "Left",
        0x26 => "Up",
        0x27 => "Right",
        0x28 => "Down",
        0x2D => "Insert",
        0x2E => "Delete",
        0xBD => "-",
        0xBB => "=",
        0xDB => "[",
        0xDD => "]",
        0xDC => "\\",
        0xBA => ";",
        0xDE => "'",
        0xBC => ",",
        0xBE => ".",
        0xBF => "/",
        0xC0 => "`",
        _ => $"VK_0x{vk:X2}"
    };

    public static string GetActionKey(HotKeyAction action) => action switch
    {
        HotKeyAction.TogglePanel => "togglePanel",
        HotKeyAction.ScreenshotRegion => "screenshotRegion",
        HotKeyAction.ScreenshotFullscreen => "screenshotFullscreen",
        HotKeyAction.ToggleRecordFullscreen => "toggleRecordFullscreen",
        HotKeyAction.ToggleRecordRegion => "toggleRecordRegion",
        HotKeyAction.EmergencyReset => "emergencyReset",
        HotKeyAction.OcrRegion => "ocrRegion",
        HotKeyAction.VoiceAnnotateRegion => "voiceAnnotateRegion",
        _ => "togglePanel"
    };

    public static string GetDisplayName(HotKeyAction action) => action switch
    {
        HotKeyAction.TogglePanel => "呼出 / 收起控台",
        HotKeyAction.ScreenshotRegion => "极速选区截屏",
        HotKeyAction.ScreenshotFullscreen => "极速全屏截屏",
        HotKeyAction.ToggleRecordFullscreen => "全屏录屏 / 停录",
        HotKeyAction.ToggleRecordRegion => "选区录屏 / 停录",
        HotKeyAction.EmergencyReset => "急救复位录屏",
        HotKeyAction.OcrRegion => "框选秒识字（OCR）",
        HotKeyAction.VoiceAnnotateRegion => "口播批注截屏（二期预留）",
        _ => "未知动作"
    };

    public static HotKeyAction ParseActionKey(string actionKey) =>
        TryParseActionKey(actionKey, out HotKeyAction action) ? action : HotKeyAction.TogglePanel;

    private static bool TryParseActionKey(string? actionKey, out HotKeyAction action)
    {
        switch (actionKey)
        {
            case "togglePanel":
                action = HotKeyAction.TogglePanel;
                return true;
            case "screenshotRegion":
                action = HotKeyAction.ScreenshotRegion;
                return true;
            case "screenshotFullscreen":
                action = HotKeyAction.ScreenshotFullscreen;
                return true;
            case "toggleRecordFullscreen":
                action = HotKeyAction.ToggleRecordFullscreen;
                return true;
            case "toggleRecordRegion":
                action = HotKeyAction.ToggleRecordRegion;
                return true;
            case "emergencyReset":
                action = HotKeyAction.EmergencyReset;
                return true;
            case "ocrRegion":
                action = HotKeyAction.OcrRegion;
                return true;
            case "voiceAnnotateRegion":
                action = HotKeyAction.VoiceAnnotateRegion;
                return true;
            default:
                action = HotKeyAction.TogglePanel;
                return false;
        }
    }

    private static List<HotKeyBinding> CreateDefaultList()
    {
        const uint altShift = Win32Interop.MOD_ALT | Win32Interop.MOD_SHIFT;
        return
        [
            new HotKeyBinding { ActionKey = "togglePanel", Modifiers = altShift, VirtualKey = 'C' },
            new HotKeyBinding { ActionKey = "screenshotRegion", Modifiers = altShift, VirtualKey = '4' },
            new HotKeyBinding { ActionKey = "screenshotFullscreen", Modifiers = altShift, VirtualKey = '3' },
            new HotKeyBinding { ActionKey = "toggleRecordFullscreen", Modifiers = altShift, VirtualKey = '5' },
            new HotKeyBinding { ActionKey = "toggleRecordRegion", Modifiers = altShift, VirtualKey = '6' },
            new HotKeyBinding { ActionKey = "emergencyReset", Modifiers = altShift, VirtualKey = 'X' },
            new HotKeyBinding { ActionKey = "ocrRegion", Modifiers = altShift, VirtualKey = 'O' },
            new HotKeyBinding { ActionKey = "voiceAnnotateRegion", Modifiers = altShift, VirtualKey = 'V' }
        ];
    }
}

/// <summary>
/// Win32 全局热键注册中心：支持 MOD_NOREPEAT 防重触发、1409 系统占用检测与自动回退。
/// </summary>
public sealed class HotKeyService : IDisposable
{
    private readonly HwndSource _messageWindow;
    private readonly string _storagePath;
    private readonly HashSet<HotKeyAction> _registeredActions = [];
    private bool _isSuspended;
    private bool _disposed;

    public HotKeyService(string? storagePath = null)
    {
        _storagePath = storagePath ?? HotKeyBindings.DefaultFilePath;
        Bindings = HotKeyBindings.LoadFromFile(_storagePath);

        var parameters = new HwndSourceParameters("ControlForgeHotKeyWindow")
        {
            Width = 0,
            Height = 0,
            PositionX = 0,
            PositionY = 0,
            WindowStyle = 0
        };

        _messageWindow = new HwndSource(parameters);
        _messageWindow.AddHook(WndProc);
    }

    public HotKeyBindings Bindings { get; }

    public event Action<HotKeyAction>? HotKeyPressed;

    public IReadOnlyList<string> RegisterAll()
    {
        var warnings = new List<string>();
        UnregisterAll();

        foreach (HotKeyBinding binding in Bindings.OrderedBindings)
        {
            if (!TryRegisterSingle(binding, out string? err))
            {
                warnings.Add(err!);
            }
        }

        _isSuspended = false;
        return warnings;
    }

    public void SuspendAll()
    {
        if (_disposed || _isSuspended)
        {
            return;
        }
        UnregisterAll();
        _isSuspended = true;
    }

    public IReadOnlyList<string> ResumeAll()
    {
        if (_disposed)
        {
            return [];
        }
        return RegisterAll();
    }

    public bool TryRebind(HotKeyAction action, uint modifiers, uint virtualKey, out string message)
    {
        if (!HotKeyBindings.ValidateCombination(modifiers, virtualKey, out string? validationError))
        {
            message = validationError!;
            return false;
        }

        HotKeyAction? conflict = Bindings.FindInternalConflict(action, modifiers, virtualKey);
        if (conflict is HotKeyAction other)
        {
            message = $"该组合键与「{HotKeyBindings.GetDisplayName(other)}」冲突，请更换组合";
            return false;
        }

        HotKeyBinding previous = Bindings.GetBinding(action);
        UnregisterSingle(action);

        var candidate = new HotKeyBinding
        {
            ActionKey = HotKeyBindings.GetActionKey(action),
            Modifiers = HotKeyBindings.NormalizeModifiers(modifiers),
            VirtualKey = virtualKey
        };

        if (!TryRegisterSingle(candidate, out string? regError))
        {
            // 自动回退旧热键
            _ = TryRegisterSingle(previous, out _);
            message = regError!;
            return false;
        }

        Bindings.SetBinding(action, candidate.Modifiers, candidate.VirtualKey);
        try
        {
            Bindings.SaveToFile(_storagePath);
        }
        catch (Exception ex)
        {
            message = $"热键已生效，但写入配置失败：{ex.Message}";
            return true;
        }

        message = $"「{candidate.DisplayName}」已更新为 {candidate.ShortcutText}";
        return true;
    }

    public bool ResetToDefaults(out string message)
    {
        UnregisterAll();
        Bindings.ResetDefaults();

        IReadOnlyList<string> warnings = RegisterAll();
        try
        {
            Bindings.SaveToFile(_storagePath);
        }
        catch (Exception ex)
        {
            message = $"已恢复默认，但保存文件失败：{ex.Message}";
            return false;
        }

        if (warnings.Count > 0)
        {
            message = $"已恢复默认热键，但部分组合被系统占用：{warnings[0]}";
            return false;
        }

        message = "已恢复 8 组默认全局快捷键";
        return true;
    }

    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }

        _disposed = true;
        UnregisterAll();
        _messageWindow.RemoveHook(WndProc);
        _messageWindow.Dispose();
    }

    private bool TryRegisterSingle(HotKeyBinding binding, out string? errorMessage)
    {
        uint mods = HotKeyBindings.NormalizeModifiers(binding.Modifiers) | Win32Interop.MOD_NOREPEAT;
        bool ok = Win32Interop.RegisterHotKey(
            _messageWindow.Handle,
            (int)binding.Action,
            mods,
            binding.VirtualKey);

        if (ok)
        {
            _registeredActions.Add(binding.Action);
            errorMessage = null;
            return true;
        }

        int errCode = Marshal.GetLastWin32Error();
        errorMessage = errCode == Win32Interop.ERROR_HOTKEY_ALREADY_REGISTERED
            ? $"组合键 {binding.ShortcutText} 已被 Windows 系统或其他软件占用（{binding.DisplayName}）"
            : $"注册快捷键 {binding.ShortcutText} 失败（Win32 错误码 {errCode}）";
        return false;
    }

    private void UnregisterSingle(HotKeyAction action)
    {
        if (_registeredActions.Remove(action))
        {
            Win32Interop.UnregisterHotKey(_messageWindow.Handle, (int)action);
        }
    }

    private void UnregisterAll()
    {
        foreach (HotKeyAction action in _registeredActions.ToList())
        {
            Win32Interop.UnregisterHotKey(_messageWindow.Handle, (int)action);
        }
        _registeredActions.Clear();
    }

    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (msg == Win32Interop.WM_HOTKEY && !_isSuspended)
        {
            int id = wParam.ToInt32();
            if (Enum.IsDefined(typeof(HotKeyAction), id))
            {
                handled = true;
                HotKeyPressed?.Invoke((HotKeyAction)id);
            }
        }

        return IntPtr.Zero;
    }
}
