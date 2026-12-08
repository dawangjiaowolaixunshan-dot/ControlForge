import AppKit
import CoreAudio
import CoreGraphics
import Foundation
import ServiceManagement

enum SystemHardware {
    private static let sysObj = AudioObjectID(kAudioObjectSystemObject)

    private static func addr(_ sel: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, elem: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: elem)
    }

    private static func getProp<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, elem: AudioObjectPropertyElement = kAudioObjectPropertyElementMain, defaultVal: T) -> T? {
        var a = addr(sel, scope: scope, elem: elem)
        guard AudioObjectHasProperty(obj, &a) else { return nil }
        var val = defaultVal
        var sz = UInt32(MemoryLayout<T>.size)
        return withUnsafeMutableBytes(of: &val) { buf in
            AudioObjectGetPropertyData(obj, &a, 0, nil, &sz, buf.baseAddress!) == noErr
        } ? val : nil
    }

    @discardableResult
    private static func setProp<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, elem: AudioObjectPropertyElement = kAudioObjectPropertyElementMain, value: T) -> Bool {
        var a = addr(sel, scope: scope, elem: elem)
        guard AudioObjectHasProperty(obj, &a) else { return false }
        var v = value
        return withUnsafeBytes(of: &v) { buf in
            AudioObjectSetPropertyData(obj, &a, 0, nil, UInt32(MemoryLayout<T>.size), buf.baseAddress!) == noErr
        }
    }

    // MARK: - 系统麦克风一键闭麦（服务于录屏）
    static func defaultInputDeviceID() -> AudioDeviceID { getProp(sysObj, kAudioHardwarePropertyDefaultInputDevice, defaultVal: AudioDeviceID(0)) ?? 0 }

    static func isInputMuted() -> Bool {
        let id = defaultInputDeviceID()
        return id != 0 && (getProp(id, kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeInput, defaultVal: UInt32(0)) ?? 0) != 0
    }

    @discardableResult static func setInputMuted(_ muted: Bool) -> Bool {
        let id = defaultInputDeviceID()
        return id != 0 && setProp(id, kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeInput, value: UInt32(muted ? 1 : 0))
    }

    // MARK: - 剪贴板、文件、权限与开机自启
    @discardableResult
    static func copyImageFileToPasteboard(path: String) -> Bool {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)), let img = NSImage(data: data) else { return false }
        let pb = NSPasteboard.general
        pb.clearContents(); pb.setData(data, forType: .png); pb.writeObjects([img])
        return true
    }
    static func copyTextToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents(); pb.setString(text, forType: .string)
    }
    static func revealInFinder(path: String) {
        let url = URL(fileURLWithPath: path)
        if FileManager.default.fileExists(atPath: path) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        else { NSWorkspace.shared.open(url.deletingLastPathComponent()) }
    }
    static func openFile(path: String) { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
    static func openFolder(path: String) {
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }
    static func openScreenCapturePrivacySettings() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") { NSWorkspace.shared.open(u) }
    }
    static func hasScreenCapturePermission() -> Bool { CGPreflightScreenCaptureAccess() }
    @discardableResult static func requestScreenCapturePermission() -> Bool { CGRequestScreenCaptureAccess() }

    static func chooseDirectory(initialPath: String) -> String? {
        let p = NSOpenPanel()
        p.canChooseFiles = false; p.canChooseDirectories = true; p.canCreateDirectories = true
        p.prompt = "选择目录"; p.directoryURL = URL(fileURLWithPath: initialPath)
        NSApp.activate(ignoringOtherApps: true)
        return p.runModal() == .OK ? p.url?.path : nil
    }

    static func isLaunchAtLoginEnabled() -> Bool { SMAppService.mainApp.status == .enabled }
    static func setLaunchAtLogin(_ enabled: Bool) -> Result<Bool, Error> {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            return .success(SMAppService.mainApp.status == .enabled)
        } catch { return .failure(error) }
    }
}
