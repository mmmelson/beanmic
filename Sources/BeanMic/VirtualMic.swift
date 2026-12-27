// SPDX-License-Identifier: Apache-2.0

import AppKit
import CoreAudio
import Darwin
import Foundation

/// 正在从「录音豆麦克风」取声音的一个应用
struct MicUser: Equatable, Sendable {
    var pid: pid_t
    var bundleID: String
    var name: String
}

/// 对「录音豆麦克风」虚拟声卡的全部系统调用都收在这里。
/// 驱动由 `scripts/build-driver.sh` 编出来，包含一个对外可见的输入设备和一个隐藏的输出镜像，
/// 两者外面套着一个 Box：Box 的 acquired 开关决定设备在不在系统里出现。
enum VirtualMic {
    static let displayName = "录音豆麦克风"
    static let micUID = "BeanMic_UID"
    static let mirrorUID = "BeanMic_2_UID"
    static let boxUID = "BeanMic_UID"

    // MARK: 查找

    static func device(uid: String) -> AudioDeviceID? {
        translate(uid: uid, selector: kAudioHardwarePropertyTranslateUIDToDevice)
    }

    /// 驱动已经被系统加载（不管麦克风现在显不显示）
    static var isLoaded: Bool { box() != nil }

    private static func box() -> AudioObjectID? {
        translate(uid: boxUID, selector: kAudioHardwarePropertyTranslateUIDToBox)
    }

    private static func translate(uid: String, selector: AudioObjectPropertySelector) -> AudioObjectID? {
        var addr = address(selector)
        var cfUID: CFString = uid as CFString
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &cfUID) { qualifier in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                       UInt32(MemoryLayout<CFString>.size), qualifier, &size, &object)
        }
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }

    // MARK: 显隐

    /// 麦克风现在是否出现在系统里；驱动没加载返回 nil
    static var isVisible: Bool? {
        guard let box = box() else { return nil }
        return readUInt32(box, kAudioBoxPropertyAcquired).map { $0 != 0 }
    }

    /// 让麦克风在系统里出现 / 消失。消失时，正在用它的应用会自动退回别的麦克风。
    @discardableResult
    static func setVisible(_ visible: Bool) -> Bool {
        guard let box = box() else { return false }
        if readUInt32(box, kAudioBoxPropertyAcquired).map({ $0 != 0 }) == visible { return true }
        var addr = address(kAudioBoxPropertyAcquired)
        var value: UInt32 = visible ? 1 : 0
        return AudioObjectSetPropertyData(box, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }

    // MARK: 谁在用

    /// 有任何进程正在这个设备上跑 IO
    static func isRunningSomewhere(_ device: AudioDeviceID) -> Bool {
        readUInt32(device, kAudioDevicePropertyDeviceIsRunningSomewhere) == 1
    }

    /// 设备的输入被系统静音了（有些「一键静音麦克风」工具会这么做）
    static func isMuted(_ device: AudioDeviceID) -> Bool {
        readUInt32(device, kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeInput) == 1
    }

    /// 正在从这个设备录音的进程。系统不支持按进程查询时返回 nil。
    static func inputUsers(of device: AudioDeviceID) -> [MicUser]? {
        guard let processes: [AudioObjectID] = readArray(AudioObjectID(kAudioObjectSystemObject),
                                                         kAudioHardwarePropertyProcessObjectList) else { return nil }
        let myPID = getpid()
        var users: [MicUser] = []
        for process in processes {
            guard readUInt32(process, kAudioProcessPropertyIsRunningInput) == 1 else { continue }
            let devices: [AudioObjectID] = readArray(process, kAudioProcessPropertyDevices,
                                                     scope: kAudioObjectPropertyScopeInput) ?? []
            guard devices.contains(device) else { continue }
            let pid = readPID(process) ?? 0
            guard pid != myPID else { continue }
            let bundleID = readString(process, kAudioProcessPropertyBundleID) ?? ""
            users.append(MicUser(pid: pid, bundleID: bundleID, name: appName(pid: pid, bundleID: bundleID)))
        }
        return users
    }

    /// 把进程翻译成用户认识的应用名。浏览器、Electron 应用实际开麦克风的是它们的辅助进程
    static func appName(pid: pid_t, bundleID: String) -> String {
        if let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy != .prohibited,
           let name = app.localizedName {
            return name
        }
        if !bundleID.isEmpty {
            // 辅助进程的 bundle id 一般以主应用的 bundle id 开头，取匹配最长的那个
            let owner = NSWorkspace.shared.runningApplications
                .filter { app in
                    guard let id = app.bundleIdentifier, !id.isEmpty else { return false }
                    return bundleID == id || bundleID.hasPrefix(id + ".")
                }
                .max { ($0.bundleIdentifier?.count ?? 0) < ($1.bundleIdentifier?.count ?? 0) }
            if let name = owner?.localizedName { return name }
            if bundleID.hasPrefix("com.apple.WebKit") { return "Safari 浏览器" }
        }
        var buffer = [CChar](repeating: 0, count: 256)
        if proc_name(pid, &buffer, UInt32(buffer.count)) > 0 {
            let name = String(cString: buffer)
            if !name.isEmpty { return name }
        }
        return bundleID.isEmpty ? "未知应用" : bundleID
    }

    // MARK: 系统默认麦克风

    /// 系统现在的默认输入设备
    static var defaultInput: AudioDeviceID? {
        readUInt32(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice)
            .flatMap { $0 == kAudioObjectUnknown ? nil : $0 }
    }

    /// 改系统的默认输入设备。跟随系统默认的应用（飞书会议、多数听写工具）会跟着换
    @discardableResult
    static func setDefaultInput(_ device: AudioDeviceID) -> Bool {
        var addr = address(kAudioHardwarePropertyDefaultInputDevice)
        var value = device
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil,
                                          UInt32(MemoryLayout<AudioDeviceID>.size), &value) == noErr
    }

    static func uid(of device: AudioDeviceID) -> String? { readString(device, kAudioDevicePropertyDeviceUID) }

    static func name(of device: AudioDeviceID) -> String { readString(device, kAudioObjectPropertyName) ?? "另一个麦克风" }

    // MARK: 属性读写

    private static func address(_ selector: AudioObjectPropertySelector,
                                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func readUInt32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                   scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        var addr = address(selector, scope: scope)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func readPID(_ object: AudioObjectID) -> pid_t? {
        var addr = address(kAudioProcessPropertyPID)
        var value: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        return AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func readString(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &addr, 0, nil, &size, $0)
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func readArray(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                  scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID]? {
        var addr = address(selector, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr else { return nil }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        guard count > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &ids) == noErr else { return nil }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }
}

/// 哪些「用麦克风的进程」不算数。
///
/// 这些系统组件会在用户没有真正要录音时长期占着默认输入设备（系统设置的声音面板一直开着、
/// 「嘿 Siri」常驻监听……）。如果把它们也算作需求，录音豆会被一直唤着录音。
/// 被忽略的进程从「录音豆麦克风」读到的是静音。
enum MicDemandFilter {
    static let ignoredBundlePrefixes = [
        "com.apple.systempreferences",
        "com.apple.SystemSettings",
        "com.apple.Sound-Settings",
        "com.apple.loginwindow",
        "com.apple.corespeech",
        "com.apple.CoreSpeech",
        "com.apple.siri",
        "com.apple.Siri",
        "com.apple.assistant",
    ]

    static func counts(_ user: MicUser) -> Bool {
        !ignoredBundlePrefixes.contains { user.bundleID.hasPrefix($0) }
    }

    /// 算数的使用者；`users` 为 nil（系统查不到进程）时退回「有人在用就算」
    static func demand(users: [MicUser]?, runningSomewhere: Bool) -> (wanted: Bool, by: [MicUser]) {
        guard let users else { return (runningSomewhere, []) }
        let real = users.filter(counts)
        return (!real.isEmpty, real)
    }
}

/// 设备一有人开始/停止使用就通知（主线程回调）。设备每次重新出现编号都会变，所以要能重新挂接。
final class MicActivityListener {
    var onChange: (() -> Void)?
    private var device: AudioDeviceID?
    private var block: AudioObjectPropertyListenerBlock?

    func attach(to newDevice: AudioDeviceID?) {
        guard newDevice != device else { return }
        detach()
        guard let newDevice else { return }
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.onChange?() }
        if AudioObjectAddPropertyListenerBlock(newDevice, &addr, DispatchQueue.main, block) == noErr {
            device = newDevice
            self.block = block
        }
    }

    func detach() {
        if let device, let block {
            var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                                                  mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(device, &addr, DispatchQueue.main, block)
        }
        device = nil
        block = nil
    }

    deinit { detach() }
}
