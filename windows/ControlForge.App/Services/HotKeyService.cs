using System.IO;
using System.Runtime.InteropServices;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Windows.Input;
using System.Windows.Interop;
using ControlForge.App.Bridge;

namespace ControlForge.App.Services;

public enum HotKeyAction { TogglePanel = 1, ScreenshotRegion = 2, ScreenshotFullscreen = 3, ToggleRecordFullscreen = 4, ToggleRecordRegion = 5, EmergencyReset = 6, OcrRegion = 7, VoiceAnnotateRegion = 8 }

public sealed record HotKeyBinding
{
    [JsonPropertyName("action")] public string ActionKey { get; init; } = string.Empty;
    [JsonPropertyName("modifiers")] public uint Modifiers { get; init; }
    [JsonPropertyName("virtual_key")] public uint VirtualKey { get; init; }
    [JsonIgnore] public HotKeyAction Action => HotKeyBindings.ParseActionKey(ActionKey);
    [JsonIgnore] public string DisplayName => HotKeyBindings.GetDisplayName(Action);
    [JsonIgnore] public string ShortcutText => HotKeyBindings.FormatShortcut(Modifiers, VirtualKey);
}

public sealed class HotKeyBindings
{
    private static readonly JsonSerializerOptions JsonOptions = new() { WriteIndented = true, Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping };
    private sealed record Doc { [JsonPropertyName("version")] public int Version { get; init; } = 1; [JsonPropertyName("bindings")] public List<HotKeyBinding> Bindings { get; init; } = []; }

    private static readonly (HotKeyAction Act, string Key, string Name, uint DefaultVk)[] Spec =
    [
        (HotKeyAction.TogglePanel, "togglePanel", "呼出 / 收起控台", 'C'),
        (HotKeyAction.ScreenshotRegion, "screenshotRegion", "极速选区截屏", '4'),
        (HotKeyAction.ScreenshotFullscreen, "screenshotFullscreen", "极速全屏截屏", '3'),
        (HotKeyAction.ToggleRecordFullscreen, "toggleRecordFullscreen", "全屏录屏 / 停录", '5'),
        (HotKeyAction.ToggleRecordRegion, "toggleRecordRegion", "选区录屏 / 停录", '6'),
        (HotKeyAction.EmergencyReset, "emergencyReset", "急救复位录屏", 'X'),
        (HotKeyAction.OcrRegion, "ocrRegion", "框选秒识字（OCR）", 'O'),
        (HotKeyAction.VoiceAnnotateRegion, "voiceAnnotateRegion", "口播批注截屏（二期预留）", 'V'),
    ];

    private readonly Dictionary<HotKeyAction, HotKeyBinding> _bindings = new();

    private HotKeyBindings(IEnumerable<HotKeyBinding> items)
    {
        foreach (var it in items) if (TryParseActionKey(it.ActionKey, out var a)) _bindings[a] = it;
        foreach (var d in CreateDefaultList()) _bindings.TryAdd(d.Action, d);
    }

    public static string DefaultFilePath
    {
        get
        {
            string root = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            if (string.IsNullOrWhiteSpace(root)) root = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            return Path.Combine(root, "ControlForge", "hotkeys.json");
        }
    }

    public IReadOnlyList<HotKeyBinding> OrderedBindings => Enum.GetValues<HotKeyAction>().Select(a => _bindings[a]).ToList();
    public HotKeyBinding GetBinding(HotKeyAction action) => _bindings[action];
    public static HotKeyBindings CreateDefaults() => new(CreateDefaultList());

    public static HotKeyBindings LoadFromFile(string? filePath = null)
    {
        string target = filePath ?? DefaultFilePath;
        try { return File.Exists(target) ? (DeserializeFromJson(File.ReadAllText(target)) ?? CreateDefaults()) : CreateDefaults(); }
        catch { return CreateDefaults(); }
    }

    public void SaveToFile(string? filePath = null)
    {
        string target = filePath ?? DefaultFilePath;
        if (Path.GetDirectoryName(target) is { Length: > 0 } dir) Directory.CreateDirectory(dir);
        string tmp = target + ".tmp";
        File.WriteAllText(tmp, SerializeToJson());
        File.Move(tmp, target, overwrite: true);
    }

    public string SerializeToJson() => JsonSerializer.Serialize(new Doc { Bindings = OrderedBindings.ToList() }, JsonOptions);

    public static HotKeyBindings? DeserializeFromJson(string json)
    {
        if (string.IsNullOrWhiteSpace(json)) return null;
        try { var d = JsonSerializer.Deserialize<Doc>(json, JsonOptions); return d?.Bindings is { Count: > 0 } ? new HotKeyBindings(d.Bindings) : null; }
        catch { return null; }
    }

    public static bool ValidateCombination(uint modifiers, uint virtualKey, out string? errorMessage)
    {
        if (virtualKey == 0) { errorMessage = "请按下有效的主键（字母、数字或功能键）"; return false; }
        if ((NormalizeModifiers(modifiers) & (Win32Interop.MOD_ALT | Win32Interop.MOD_CONTROL | Win32Interop.MOD_WIN)) == 0)
        { errorMessage = "快捷键至少需包含 Alt、Ctrl 或 Win 修饰键之一，以免与打字输入冲突"; return false; }
        errorMessage = null; return true;
    }

    public HotKeyAction? FindInternalConflict(HotKeyAction self, uint modifiers, uint vk)
    {
        uint clean = NormalizeModifiers(modifiers);
        foreach (var (a, b) in _bindings) if (a != self && NormalizeModifiers(b.Modifiers) == clean && b.VirtualKey == vk) return a;
        return null;
    }

    public void SetBinding(HotKeyAction action, uint modifiers, uint vk) =>
        _bindings[action] = new HotKeyBinding { ActionKey = GetActionKey(action), Modifiers = NormalizeModifiers(modifiers), VirtualKey = vk };

    public void ResetDefaults() { foreach (var d in CreateDefaultList()) _bindings[d.Action] = d; }

    public static uint NormalizeModifiers(uint m) => m & (Win32Interop.MOD_ALT | Win32Interop.MOD_CONTROL | Win32Interop.MOD_SHIFT | Win32Interop.MOD_WIN);

    public static bool TryConvertWpfKeyEvent(Key key, Key sysKey, ModifierKeys wpfMods, out uint winMods, out uint vk)
    {
        winMods = 0; vk = 0;
        Key real = key == Key.System ? sysKey : key;
        if (real is Key.None or Key.LeftAlt or Key.RightAlt or Key.LeftCtrl or Key.RightCtrl or Key.LeftShift or Key.RightShift or Key.LWin or Key.RWin) return false;
        int code = KeyInterop.VirtualKeyFromKey(real);
        if (code <= 0) return false;
        if (wpfMods.HasFlag(ModifierKeys.Control)) winMods |= Win32Interop.MOD_CONTROL;
        if (wpfMods.HasFlag(ModifierKeys.Alt)) winMods |= Win32Interop.MOD_ALT;
        if (wpfMods.HasFlag(ModifierKeys.Shift)) winMods |= Win32Interop.MOD_SHIFT;
        if (wpfMods.HasFlag(ModifierKeys.Windows)) winMods |= Win32Interop.MOD_WIN;
        vk = (uint)code; return true;
    }

    public static string FormatShortcut(uint modifiers, uint vk)
    {
        uint m = NormalizeModifiers(modifiers);
        var parts = new List<string>(5);
        if ((m & Win32Interop.MOD_CONTROL) != 0) parts.Add("Ctrl");
        if ((m & Win32Interop.MOD_ALT) != 0) parts.Add("Alt");
        if ((m & Win32Interop.MOD_SHIFT) != 0) parts.Add("Shift");
        if ((m & Win32Interop.MOD_WIN) != 0) parts.Add("Win");
        parts.Add(FormatVirtualKey(vk));
        return string.Join(" + ", parts);
    }

    public static string FormatVirtualKey(uint vk) => vk switch
    {
        >= 0x30 and <= 0x39 or >= 0x41 and <= 0x5A => ((char)vk).ToString(),
        >= 0x70 and <= 0x7B => $"F{vk - 0x6F}",
        0x20 => "Space", 0x09 => "Tab", 0x0D => "Enter", 0x24 => "Home", 0x23 => "End",
        0x21 => "PageUp", 0x22 => "PageDown", 0x25 => "Left", 0x26 => "Up", 0x27 => "Right", 0x28 => "Down",
        0x2D => "Insert", 0x2E => "Delete", 0xBD => "-", 0xBB => "=", 0xDB => "[", 0xDD => "]",
        0xDC => "\\", 0xBA => ";", 0xDE => "'", 0xBC => ",", 0xBE => ".", 0xBF => "/", 0xC0 => "`",
        _ => $"VK_0x{vk:X2}"
    };

    public static string GetActionKey(HotKeyAction a) => Spec.FirstOrDefault(s => s.Act == a).Key ?? "togglePanel";
    public static string GetDisplayName(HotKeyAction a) => Spec.FirstOrDefault(s => s.Act == a).Name ?? "未知动作";
    public static HotKeyAction ParseActionKey(string k) => TryParseActionKey(k, out var a) ? a : HotKeyAction.TogglePanel;
    private static bool TryParseActionKey(string? k, out HotKeyAction a)
    {
        foreach (var s in Spec) if (s.Key == k) { a = s.Act; return true; }
        a = HotKeyAction.TogglePanel; return false;
    }
    private static List<HotKeyBinding> CreateDefaultList() =>
        Spec.Select(s => new HotKeyBinding { ActionKey = s.Key, Modifiers = Win32Interop.MOD_ALT | Win32Interop.MOD_SHIFT, VirtualKey = s.DefaultVk }).ToList();
}

public sealed class HotKeyService : IDisposable
{
    private readonly HwndSource _messageWindow;
    private readonly string _storagePath;
    private readonly HashSet<HotKeyAction> _registered = [];
    private bool _isSuspended, _disposed;

    public HotKeyService(string? storagePath = null)
    {
        _storagePath = storagePath ?? HotKeyBindings.DefaultFilePath;
        Bindings = HotKeyBindings.LoadFromFile(_storagePath);
        _messageWindow = new HwndSource(new HwndSourceParameters("ControlForgeHotKeyWindow") { Width = 0, Height = 0, WindowStyle = 0 });
        _messageWindow.AddHook(WndProc);
    }

    public HotKeyBindings Bindings { get; }
    public event Action<HotKeyAction>? HotKeyPressed;

    public IReadOnlyList<string> RegisterAll()
    {
        var warns = new List<string>();
        UnregisterAll();
        foreach (var b in Bindings.OrderedBindings) if (!TryRegister(b, out var e)) warns.Add(e!);
        _isSuspended = false; return warns;
    }

    public void SuspendAll() { if (_disposed || _isSuspended) return; UnregisterAll(); _isSuspended = true; }
    public IReadOnlyList<string> ResumeAll() => _disposed ? [] : RegisterAll();

    public bool TryRebind(HotKeyAction action, uint modifiers, uint vk, out string message)
    {
        if (!HotKeyBindings.ValidateCombination(modifiers, vk, out var err)) { message = err!; return false; }
        if (Bindings.FindInternalConflict(action, modifiers, vk) is HotKeyAction other)
        { message = $"该组合键与「{HotKeyBindings.GetDisplayName(other)}」冲突，请更换组合"; return false; }
        var prev = Bindings.GetBinding(action);
        if (_registered.Remove(action)) Win32Interop.UnregisterHotKey(_messageWindow.Handle, (int)action);
        var cand = new HotKeyBinding { ActionKey = HotKeyBindings.GetActionKey(action), Modifiers = HotKeyBindings.NormalizeModifiers(modifiers), VirtualKey = vk };
        if (!TryRegister(cand, out var regErr)) { _ = TryRegister(prev, out _); message = regErr!; return false; }
        Bindings.SetBinding(action, cand.Modifiers, cand.VirtualKey);
        try { Bindings.SaveToFile(_storagePath); } catch (Exception ex) { message = $"热键已生效，但写入配置失败：{ex.Message}"; return true; }
        message = $"「{cand.DisplayName}」已更新为 {cand.ShortcutText}"; return true;
    }

    public bool ResetToDefaults(out string message)
    {
        UnregisterAll(); Bindings.ResetDefaults();
        var warns = RegisterAll();
        try { Bindings.SaveToFile(_storagePath); } catch (Exception ex) { message = $"已恢复默认，但保存文件失败：{ex.Message}"; return false; }
        if (warns.Count > 0) { message = $"已恢复默认热键，但部分组合被系统占用：{warns[0]}"; return false; }
        message = "已恢复 8 组默认全局快捷键"; return true;
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true; UnregisterAll(); _messageWindow.RemoveHook(WndProc); _messageWindow.Dispose();
    }

    private bool TryRegister(HotKeyBinding b, out string? err)
    {
        uint mods = HotKeyBindings.NormalizeModifiers(b.Modifiers) | Win32Interop.MOD_NOREPEAT;
        if (Win32Interop.RegisterHotKey(_messageWindow.Handle, (int)b.Action, mods, b.VirtualKey))
        { _registered.Add(b.Action); err = null; return true; }
        int code = Marshal.GetLastWin32Error();
        err = code == Win32Interop.ERROR_HOTKEY_ALREADY_REGISTERED
            ? $"组合键 {b.ShortcutText} 已被 Windows 系统或其他软件占用（{b.DisplayName}）"
            : $"注册快捷键 {b.ShortcutText} 失败（Win32 错误码 {code}）";
        return false;
    }

    private void UnregisterAll() { foreach (var a in _registered.ToList()) Win32Interop.UnregisterHotKey(_messageWindow.Handle, (int)a); _registered.Clear(); }

    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (msg == Win32Interop.WM_HOTKEY && !_isSuspended && Enum.IsDefined(typeof(HotKeyAction), wParam.ToInt32()))
        { handled = true; HotKeyPressed?.Invoke((HotKeyAction)wParam.ToInt32()); }
        return IntPtr.Zero;
    }
}
