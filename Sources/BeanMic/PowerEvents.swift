// SPDX-License-Identifier: Apache-2.0

import Foundation
import IOKit
import IOKit.pwr_mgt

/// 电脑睡眠 / 唤醒。
///
/// 合盖时如果 Mac 正让录音豆录着临时收音，必须先把它停掉、删掉再睡——否则连接一断，
/// 录音豆会自己一直录下去。普通的「即将睡眠」通知不等异步操作，所以用 IOKit 的电源通知：
/// 收到「要睡了」之后系统最多等 30 秒，等我们回一句「可以了」。
@MainActor
final class PowerEvents {
    /// 要睡了。收尾完成后调用 `done`（只需调用一次；超时会自动放行）
    var onWillSleep: ((_ done: @escaping @MainActor () -> Void) -> Void)?
    var onDidWake: (() -> Void)?

    /// 最多拖住睡眠多久
    static let maxDelay: TimeInterval = 12

    private var rootPort: io_connect_t = 0
    private var notifyPort: IONotificationPortRef?
    private var notifier: io_object_t = 0

    // IOKit 的消息常量是宏，Swift 里拿不到
    private static let canSystemSleep: UInt32 = 0xE000_0270
    private static let systemWillSleep: UInt32 = 0xE000_0280
    private static let systemHasPoweredOn: UInt32 = 0xE000_0300

    func start() {
        guard notifyPort == nil else { return }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        rootPort = IORegisterForSystemPower(refcon, &notifyPort, { refcon, _, messageType, argument in
            guard let refcon else { return }
            let events = Unmanaged<PowerEvents>.fromOpaque(refcon).takeUnretainedValue()
            let token = Int(bitPattern: argument)
            MainActor.assumeIsolated { events.handle(messageType: messageType, token: token) }
        }, &notifier)
        guard rootPort != 0, let notifyPort else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(notifyPort).takeUnretainedValue(), .commonModes)
    }

    func stop() {
        guard let notifyPort else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(notifyPort).takeUnretainedValue(), .commonModes)
        IODeregisterForSystemPower(&notifier)
        IOServiceClose(rootPort)
        IONotificationPortDestroy(notifyPort)
        self.notifyPort = nil
        rootPort = 0
    }

    private func handle(messageType: UInt32, token: Int) {
        switch messageType {
        case Self.canSystemSleep:
            // 空闲睡眠的询问：不拦
            IOAllowPowerChange(rootPort, token)
        case Self.systemWillSleep:
            var allowed = false
            let allow: @MainActor () -> Void = { [weak self] in
                guard let self, !allowed else { return }
                allowed = true
                IOAllowPowerChange(self.rootPort, token)
            }
            if let onWillSleep {
                onWillSleep(allow)
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: UInt64(Self.maxDelay * 1_000_000_000))
                    allow()
                }
            } else {
                allow()
            }
        case Self.systemHasPoweredOn:
            onDidWake?()
        default:
            break
        }
    }
}
