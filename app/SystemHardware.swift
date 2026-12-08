import AppKit
import AudioToolbox
import CoreAudio
import CoreGraphics
import Darwin
import Foundation
import ServiceManagement

struct AudioOutputDevice: Identifiable, Equatable {
    let id: AudioDeviceID
    let name: String
    let uid: String
}

struct BluetoothHardwareState: Equatable {
    let available: Bool
    let poweredOn: Bool
}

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

    static func listOutputDevices() -> [AudioOutputDevice] {
        var a = addr(kAudioHardwarePropertyDevices)
        var sz: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(sysObj, &a, 0, nil, &sz) == noErr, sz > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(sz) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(sysObj, &a, 0, nil, &sz, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            guard hasOutputChannels(id) else { return nil }
            let name = strProp(id, kAudioObjectPropertyName) ?? "未知输出设备"
            let uid = strProp(id, kAudioDevicePropertyDeviceUID) ?? "\(id)"
            return AudioOutputDevice(id: id, name: name, uid: uid)
        }
    }

    private static func hasOutputChannels(_ id: AudioDeviceID) -> Bool {
        var a = addr(kAudioDevicePropertyStreamConfiguration, scope: kAudioDevicePropertyScopeOutput)
        var sz: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &sz) == noErr, sz >= UInt32(MemoryLayout<AudioBufferList>.size) else { return false }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(sz), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &sz, raw) == noErr else { return false }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self)).reduce(0) { $0 + $1.mNumberChannels } > 0
    }

    private static func strProp(_ id: AudioDeviceID, _ sel: AudioObjectPropertySelector) -> String? {
        var a = addr(sel)
        var cf: Unmanaged<CFString>?
        var sz = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &sz, &cf) == noErr ? cf?.takeRetainedValue() as String? : nil
    }

    static func defaultOutputDeviceID() -> AudioDeviceID { getProp(sysObj, kAudioHardwarePropertyDefaultOutputDevice, defaultVal: AudioDeviceID(0)) ?? 0 }
    @discardableResult static func setDefaultOutputDevice(_ id: AudioDeviceID) -> Bool { setProp(sysObj, kAudioHardwarePropertyDefaultOutputDevice, value: id) }
    static func defaultInputDeviceID() -> AudioDeviceID { getProp(sysObj, kAudioHardwarePropertyDefaultInputDevice, defaultVal: AudioDeviceID(0)) ?? 0 }

    static func getOutputVolume() -> Float {
        let id = defaultOutputDeviceID()
        guard id != 0 else { return 0.5 }
        if let v: Float32 = getProp(id, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioDevicePropertyScopeOutput, defaultVal: 0.5) {
            return min(max(v, 0), 1)
        }
        for e: UInt32 in [0, 1, 2] {
            if let v: Float32 = getProp(id, kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, elem: e, defaultVal: 0.5) {
                return min(max(v, 0), 1)
            }
        }
        return 0.5
    }

    static func setOutputVolume(_ value: Float) {
        let id = defaultOutputDeviceID()
        guard id != 0 else { return }
        let clamped = Float32(min(max(value, 0), 1))
        if setProp(id, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioDevicePropertyScopeOutput, value: clamped) {
            if clamped > 0.01 { setOutputMuted(false) }
            return
        }
        for e: UInt32 in [0, 1, 2] { _ = setProp(id, kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, elem: e, value: clamped) }
    }

    static func isOutputMuted() -> Bool {
        let id = defaultOutputDeviceID()
        return id != 0 && (getProp(id, kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput, defaultVal: UInt32(0)) ?? 0) != 0
    }
    static func setOutputMuted(_ muted: Bool) {
        let id = defaultOutputDeviceID()
        if id != 0 { _ = setProp(id, kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput, value: UInt32(muted ? 1 : 0)) }
    }
    static func isInputMuted() -> Bool {
        let id = defaultInputDeviceID()
        return id != 0 && (getProp(id, kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeInput, defaultVal: UInt32(0)) ?? 0) != 0
    }
    @discardableResult static func setInputMuted(_ muted: Bool) -> Bool {
        let id = defaultInputDeviceID()
        return id != 0 && setProp(id, kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeInput, value: UInt32(muted ? 1 : 0))
    }

    // MARK: - 亮度与蓝牙动态符号
    private typealias GetBrightFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetBrightFn = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private typealias GetBTFn = @convention(c) () -> Int32
    private typealias SetBTFn = @convention(c) (Int32) -> Void

    private static func loadSym<T>(_ path: String, _ name: String, as type: T.Type) -> T? {
        guard let h = dlopen(path, RTLD_LAZY), let s = dlsym(h, name) else { return nil }
        return unsafeBitCast(s, to: T.self)
    }
    private static let dsPath = "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices"
    private static let btPath = "/System/Library/Frameworks/IOBluetooth.framework/IOBluetooth"
    private static let getBright = loadSym(dsPath, "DisplayServicesGetBrightness", as: GetBrightFn.self)
    private static let setBright = loadSym(dsPath, "DisplayServicesSetBrightness", as: SetBrightFn.self)
    private static let getBT = loadSym(btPath, "IOBluetoothPreferenceGetControllerPowerState", as: GetBTFn.self)
    private static let setBT = loadSym(btPath, "IOBluetoothPreferenceSetControllerPowerState", as: SetBTFn.self)

    static func getMainDisplayBrightness() -> Float? {
        guard let fn = getBright else { return nil }
        var v: Float = 0.5
        return fn(CGMainDisplayID(), &v) == 0 ? min(max(v, 0), 1) : nil
    }
    @discardableResult static func setMainDisplayBrightness(_ v: Float) -> Bool {
        setBright?(CGMainDisplayID(), min(max(v, 0.02), 1.0)) == 0
    }
    static func getBluetoothState() -> BluetoothHardwareState {
        guard let fn = getBT else { return BluetoothHardwareState(available: false, poweredOn: false) }
        return BluetoothHardwareState(available: true, poweredOn: fn() != 0)
    }
    @discardableResult static func setBluetoothPowered(_ enabled: Bool) -> Bool {
        guard let fn = setBT else { return false }
        fn(enabled ? 1 : 0); return true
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
    static func openBluetoothSettings() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings") { NSWorkspace.shared.open(u) }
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
