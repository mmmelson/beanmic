// SPDX-License-Identifier: Apache-2.0

import AppKit
import Foundation
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let controller = BeanController()
    private let power = PowerEvents()
    private let menu = NSMenu()
    /// 菜单最上面那一块：立体的录音豆和现在的状态
    private let header = BeanHeaderView()
    /// 开发用：顶上那一块强制显示成这个样子（见 `--demo-look`）
    private var demoContent: BeanHeaderView.Content?
    /// 「搜索录音豆」那一行：点了以后菜单不收起，留在原地看着它找
    private let searchRow = MenuActionRow(title: "搜索录音豆", width: BeanHeaderView.width)
    private weak var searchItem: NSMenuItem?
    /// 刚点了搜索：在这个时刻之前先当作「正在找」，不等蓝牙那边的状态跟上来
    private var searchClickedUntil = Date.distantPast
    /// 开发用：不管真实状态，菜单里都放上「搜索录音豆」，点了只演示样子、不真的去找（见 `--demo-search`）
    private var demoSearch = false
    private var menuIsOpen = false
    private var optionHeld = false
    private var shownStructure = ""
    private var terminating = false
    private var readyToTerminate = false
    private var systemIsWaiting = false
    private var installing = false
    private var signalSources: [DispatchSourceSignal] = []
    /// 现在叠着几层对话框；侧键检查的那个对话框在第几层（没开着是 nil）
    private var modalDepth = 0
    private var sideKeyDialogDepth: Int?
    private var sideKeyFlowRunning = false
    /// 同时开着的、也会去连录音豆的别的应用（打开菜单时更新）
    private var rivals: [String] = []

    // MARK: 生命周期

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        Log.rotateIfNeeded()
        Log.write("=== BeanMic 启动 ===")

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = "BeanMic" // 记住你把图标拖到了菜单栏的哪个位置
        statusItem.button?.imagePosition = .imageLeading
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu

        controller.onChange = { [weak self] in self?.refresh() }
        controller.onSideKeyCheckAborted = { [weak self] in self?.dismissSideKeyDialog() }
        rivals = rivalApps()
        if !rivals.isEmpty {
            Log.write("注意：「\(rivals.joined(separator: "」「"))」也在运行。它们同样会去连录音豆，两边会互相干扰，请只留一个")
        }
        power.onWillSleep = { [weak self] done in
            Task { @MainActor in
                await self?.controller.prepareForSleep()
                done()
            }
        }
        power.onDidWake = { [weak self] in self?.controller.didWake() }
        power.start()
        controller.start()
        refresh()
        quitGracefullyOnSignals()

        if let index = CommandLine.arguments.firstIndex(of: "--probe") {
            // 自检：见 BeanController.probe
            let seconds = CommandLine.arguments.dropFirst(index + 1).first.flatMap(Double.init) ?? 6
            controller.probe(seconds: min(max(seconds, 2), 60))
        }
        if let index = CommandLine.arguments.firstIndex(of: "--snap-icon"),
           let path = CommandLine.arguments.dropFirst(index + 1).first {
            // 开发用：启动 6 秒后把菜单栏上自己的那个图标（只有它）存成图片，核对真实菜单栏里的大小和样子
            let snap = Timer(timeInterval: 6, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let button = self?.statusItem.button,
                          let rep = button.bitmapImageRepForCachingDisplay(in: button.bounds) else { return }
                    button.cacheDisplay(in: button.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    Log.write("开发：菜单栏图标 \(Int(button.bounds.width))×\(Int(button.bounds.height)) pt，"
                        + "\(button.effectiveAppearance.name.rawValue)")
                }
            }
            RunLoop.main.add(snap, forMode: .common)
        }
        if let index = CommandLine.arguments.firstIndex(of: "--open-menu") {
            // 开发用：启动后自动展开菜单几秒钟再收起，方便截图核对界面（`--open-menu 9`：9 秒后再展开，等扫描结果出来）。
            // 用运行循环的定时器而不是主队列：菜单展开期间会原地转事件循环，在主队列任务里开会把主队列堵住
            let delay = CommandLine.arguments.dropFirst(index + 1).first.flatMap(Double.init).map { min(max($0, 1), 60) } ?? 1.5
            let open = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    if let frame = self?.statusItem.button?.window?.frame, let screen = NSScreen.screens.first {
                        Log.write("开发：菜单栏图标在 x=\(Int(frame.minX)) y=\(Int(screen.frame.height - frame.maxY))，"
                            + "屏幕 \(Int(screen.frame.width))x\(Int(screen.frame.height))")
                    }
                    self?.statusItem.button?.performClick(nil)
                }
            }
            // 菜单展开后记下它的窗口编号：截图时只截这一个窗口，不带上屏幕上别的东西
            let locate = Timer(timeInterval: delay + 0.8, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    if let window = self?.header.window {
                        Log.write("开发：菜单窗口 \(window.windowNumber)，宽 \(Int(window.frame.width)) 高 \(Int(window.frame.height))")
                    }
                }
            }
            // `--demo-look searching,ready,capturing`：顶上那一块不看真实状态，按这个顺序每 2.6 秒换一个样子，
            // 用来核对各种状态的样子和它们之间的过渡
            var demos: [BeanHeaderView.Content] = []
            if let at = CommandLine.arguments.firstIndex(of: "--demo-look"),
               let names = CommandLine.arguments.dropFirst(at + 1).first {
                demos = names.split(separator: ",").compactMap { Self.demoContent(String($0)) }
                demoContent = demos.first
                for (index, demo) in demos.enumerated().dropFirst() {
                    let change = Timer(timeInterval: delay + 2.6 * Double(index), repeats: false) { [weak self] _ in
                        MainActor.assumeIsolated {
                            self?.demoContent = demo
                            self?.refresh()
                        }
                    }
                    RunLoop.main.add(change, forMode: .common)
                }
            }
            // `--demo-search`：不管真实状态，菜单里都放上「搜索录音豆」；点了只演示六秒钟「正在找」的样子，不真的去找。
            // 菜单多留一会儿（30 秒），好用真的鼠标去点（系统菜单只认真的鼠标，往事件队列里塞的假事件它不理）
            demoSearch = CommandLine.arguments.contains("--demo-search")
            let stayOpen = max(demoSearch ? 30 : 7, 2.6 * Double(demos.count) + 1)
            let close = Timer(timeInterval: delay + stayOpen, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.menu.cancelTracking() }
            }
            RunLoop.main.add(open, forMode: .common)
            RunLoop.main.add(locate, forMode: .common)
            RunLoop.main.add(close, forMode: .common)
        }
    }

    /// 被 `kill`、重新安装时的替换等方式要求结束时，也走正常的退出流程，
    /// 不把一段没人管的临时收音留在录音豆上
    private func quitGracefullyOnSignals() {
        for number in [SIGTERM, SIGINT, SIGHUP] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { MainActor.assumeIsolated { [weak self] in self?.beginQuit() } }
            source.resume()
            signalSources.append(source)
        }
    }

    /// 退出：先把自己开的临时收音收尾并删除（最多等 8 秒），然后才真正结束进程。
    ///
    /// 收尾是异步的，要靠主队列继续转。所以自己发起的退出（菜单、信号）不在这里直接调
    /// `NSApp.terminate`：那样会在调用者的栈上原地等回复，而调用者如果正处在主队列的一个任务里，
    /// 收尾就永远排不上，应用会卡死。先收尾，收完再 terminate。
    private func beginQuit() {
        guard !terminating else { return }
        terminating = true
        refresh()
        finishUp()
    }

    private func finishUp() {
        var finished = false
        let finish: @MainActor () -> Void = { [weak self] in
            guard let self, !finished else { return }
            finished = true
            Log.write("=== BeanMic 退出 ===")
            self.readyToTerminate = true
            if !self.systemIsWaiting, let since = self.controller.unfinishedSince {
                // 没能在退出前确认结束：退出之后就没人提醒了，现在说一声
                Log.write("退出前没能确认 \(self.clock(since)) 开始的收音已经结束")
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = "录音豆可能还在录音"
                alert.informativeText = "Mac 在 \(self.clock(since)) 开始的一次收音，退出前没能确认已经结束。录音豆可能还在录，录下的内容会由手机飞书照常同步。\n\n想让它停下：重新打开 BeanMic，把录音豆放在电脑旁边，连上之后在菜单里处理。"
                alert.addButton(withTitle: "好")
                alert.runModal()
            }
            self.terminateWhenNoDialogs(attempt: 0)
        }
        Task { @MainActor in
            await self.controller.shutdown()
            finish()
        }
        Task { @MainActor in
            // 正常 3–6 秒收完；信号差时多给一点，但不能让退出一直卡着
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            finish()
        }
    }

    /// 对话框开着的时候结束进程不一定生效（模态循环还在转）：先把对话框一层层撤掉，再结束
    private func terminateWhenNoDialogs(attempt: Int) {
        if modalDepth > 0, attempt < 20 {
            closeTopDialog()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                MainActor.assumeIsolated { self?.terminateWhenNoDialogs(attempt: attempt + 1) }
            }
            return
        }
        if systemIsWaiting {
            NSApp.reply(toApplicationShouldTerminate: true)
        } else {
            NSApp.terminate(nil)
        }
    }

    /// 撤掉最上面那一层对话框（它的调用方会收到「没有点任何按钮」）
    private func closeTopDialog() {
        NSApp.stopModal(withCode: .abort)
        // stopModal 只是立个标记，模态循环要等下一个事件才会看到：补一个空事件
        if let wake = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                         windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
            NSApp.postEvent(wake, atStart: true)
        }
    }

    /// 系统要求退出（注销、关机、别的程序让它退出）：请系统等一下，收尾完再回复
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if readyToTerminate { return .terminateNow }
        systemIsWaiting = true
        if !terminating {
            terminating = true
            refresh()
            finishUp()
        }
        return .terminateLater
    }

    // MARK: 状态 → 文案

    private struct Status {
        var icon: BarIcon
        var title: String
        var detail: String?
        /// 需要你动手处理：菜单栏图标旁边带一个提示
        var attention: String?
    }

    private var needsDriver: Bool {
        switch controller.driverStatus {
        case .notInstalled, .outdated, .installedNotLoaded: return true
        case .ready, .notBundled: return false
        }
    }

    private func currentStatus() -> Status {
        let c = controller
        if terminating {
            return Status(icon: .off, title: "正在退出…", detail: "先把这次收音收尾")
        }
        // 要紧的先说：Mac 开的收音没能结束、连接又不在（总开关关着、蓝牙关着也一样要说）
        if let since = c.danglingSince { return danglingStatus(since) }
        guard c.enabled else {
            return Status(icon: .off, title: "未启用", detail: nil)
        }
        // 录音豆上有一段没人管的录音，比「驱动还没装」重要
        if c.linkState == .connected, case .orphanRecording = c.activity { return activityStatus() }
        // 第一次用：先确认是哪一颗，再装驱动（安装驱动的那一项照样列在下面）
        if c.needsClaim, c.linkState == .searching || c.linkState == .connecting { return linkStatus() }
        if c.driverStatus == .notInstalled {
            return Status(icon: .setup, title: "还差一步",
                          detail: "装好麦克风，应用里就能选它")
        }
        if c.driverStatus == .notBundled, !VirtualMic.isLoaded {
            return Status(icon: .off, title: "缺少麦克风驱动", detail: "请用 scripts/build-app.sh 打包后运行")
        }
        if c.checkingSideKey {
            return Status(icon: .ready, title: "正在检查侧键…", detail: "照弹出的提示做")
        }
        return linkStatus()
    }

    /// Mac 开的收音还没结束，连接就没了：录音豆那边多半还在录，得让你知道
    private func danglingStatus(_ since: Date) -> Status {
        let c = controller
        let how: String
        if !c.enabled {
            how = "打开「用作 Mac 麦克风」，靠近电脑，连上后才能结束"
        } else if case .bluetoothUnavailable = c.linkState {
            how = "打开蓝牙，靠近电脑，连上后才能结束"
        } else {
            how = "靠近电脑，连回后才能结束"
        }
        return Status(icon: .alert, title: c.enabled ? "连接断开了" : "录音豆可能还在收音",
                      detail: "\(clock(since)) 开始的收音没结束，录音豆可能还在录。" + how, attention: "需处理")
    }

    private func linkStatus() -> Status {
        let c = controller
        switch c.linkState {
        case .off:
            return Status(icon: .off, title: "未启用", detail: nil)
        case let .bluetoothUnavailable(message):
            return Status(icon: .off, title: "蓝牙不可用", detail: shortBluetoothMessage(message))
        case .searching, .connecting:
            if let since = c.danglingSince { return danglingStatus(since) }
            if c.linkState == .connecting {
                return Status(icon: .off, title: "正在连接…", detail: nil)
            }
            if c.needsClaim {
                // 第一次用：要你确认是哪一颗（信号最强的不一定是你的）
                switch c.claimCandidates.count {
                case 0:
                    return Status(icon: .off, title: "正在搜索…", detail: "把录音豆放在电脑旁边")
                case 1:
                    return Status(icon: .setup, title: "找到一颗录音豆", detail: "是你的吗？只需确认一次")
                default:
                    return Status(icon: .setup, title: "附近有 \(c.claimCandidates.count) 颗录音豆",
                                  detail: "选你的那一颗，只需一次")
                }
            }
            if c.cantFindBound, c.boundOnHold {
                return Status(icon: .off, title: "暂时不连这颗录音豆",
                              detail: "序列号和认领时不一致。换过的话，请换一颗")
            }
            if c.cantFindBound {
                // 找了几轮都落空：照实说现在是正在找，还是歇着等下一轮
                return c.searchingNow
                    ? Status(icon: .off, title: "正在搜索…", detail: "可能不在旁边、没电，或正被手机连着")
                    : Status(icon: .off, title: "没找到录音豆", detail: "可能不在旁边、没电，或正被手机连着")
            }
            return Status(icon: .off, title: "正在搜索…", detail: nil)
        case .yielded:
            let n = c.pendingUserFiles
            return Status(icon: .phone, title: "已让给手机",
                          detail: n > 0 ? "等飞书同步 \(n) 条录音" : "要用麦克风时自动连回")
        case .connected:
            return activityStatus()
        }
    }

    private func activityStatus() -> Status {
        let c = controller
        let users = c.micUsers.map(\.name).joined(separator: "、")
        let time = elapsed(since: c.activitySince)
        switch c.activity {
        case .idle:
            if c.tooFar {
                // 连是连着，但随时会断：这时让它收音，开了头就可能停不掉
                return Status(icon: .off, title: "离得太远",
                              detail: "靠近电脑才能当麦克风")
            }
            // 电量画在顶上那一块里；连电量都不知道时，才用一句话顶上
            return Status(icon: c.notice == nil ? .ready : .notice, title: "已就绪",
                          detail: c.battery == nil ? "有应用用麦克风时自动收音" : nil)
        case .starting:
            return Status(icon: .live, title: "正在开始收音…", detail: users.isEmpty ? nil : users)
        case .streaming:
            let who = c.weakLink ? "信号弱，声音会断断续续" : (users.isEmpty ? nil : users)
            let detail = [who, time].compactMap { $0 }.joined(separator: " · ")
            return Status(icon: .live, title: "正在收音", detail: detail.isEmpty ? nil : detail)
        case let .cooling(until):
            let left = max(0, Int(until.timeIntervalSinceNow.rounded(.up)))
            return Status(icon: .live, title: "待命中", detail: left > 0 ? "\(left) 秒后停" : "即将停止")
        case .stopping:
            return Status(icon: .live, title: "正在结束收音…", detail: nil)
        case let .userRecording(listening):
            if c.recorderPaused {
                return Status(icon: .paused, title: "录音暂停着", detail: "你的录音，Mac 不碰")
            }
            let what = listening && c.weakLink ? "信号弱，声音会断断续续"
                : listening && !users.isEmpty ? "同时给\(users)当麦克风" : "你的录音，Mac 不碰"
            return Status(icon: .recording, title: "正在录音（侧键）",
                          detail: [what, time].compactMap { $0 }.joined(separator: " · "))
        case .orphanRecording:
            let what = c.unfinishedSince.map { "\(clock($0)) 开始的那次收音" } ?? "上一次收音"
            return Status(icon: .alert,
                          title: c.recorderPaused ? "有一段没结束的录音" : "录音豆仍在录音",
                          detail: "\(what)没正常结束，请选择怎么处理", attention: "需处理")
        }
    }

    private func clock(_ date: Date) -> String { BeanController.clock(date) }

    /// 也会去连录音豆的别的应用。同时开着的话，两边各发各的录音命令，谁也分不清哪段录音是谁开的
    private func rivalApps() -> [String] {
        let mine = Bundle.main.bundleIdentifier
        let me = ProcessInfo.processInfo.processIdentifier
        let names: Set<String> = ["BeanMic", "OpenBean", "AI Passport Mic"]
        var found: [String] = []
        for app in NSWorkspace.shared.runningApplications where app.processIdentifier != me && !app.isTerminated {
            guard let name = app.localizedName, names.contains(name) else { continue }
            if let mine, app.bundleIdentifier == mine { continue }
            if !found.contains(name) { found.append(name) }
        }
        return found
    }

    private func shortBluetoothMessage(_ message: String) -> String {
        if message.contains("权限") { return "请允许 BeanMic 使用蓝牙" }
        if message.contains("关闭") { return "请打开 Mac 的蓝牙" }
        return "请打开蓝牙，并允许 BeanMic 使用"
    }

    private func elapsed(since start: Date?) -> String? {
        guard let start else { return nil }
        let seconds = max(0, Int(Date().timeIntervalSince(start)))
        return seconds >= 3600
            ? String(format: "%d:%02d:%02d", seconds / 3600, seconds % 3600 / 60, seconds % 60)
            : String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    // MARK: 菜单

    private enum Tag: Int {
        case status = 1
    }

    private func refresh() {
        let status = currentStatus()
        if let button = statusItem?.button {
            button.image = status.icon.image(description: "BeanMic：\(status.title)")
            button.title = status.attention.map { " \($0)" } ?? ""
            button.toolTip = "录音豆：\(status.title)"
        }
        guard menuIsOpen else { return }
        if structureSignature() == shownStructure {
            searchRow.isBusy = searchIsBusy
            searchItem?.isEnabled = !searchRow.isBusy
            // 文字多了一行、少了一行，这一块的高度会变：那就整个重排
            let needed = header.show(headerContent(status))
            if abs(needed - header.frame.height) > 0.5 { rebuildMenu() }
        } else {
            rebuildMenu()
        }
    }

    private static func demoContent(_ name: String) -> BeanHeaderView.Content? {
        switch name {
        case "off": return .init(title: "未启用", look: .off)
        case "searching": return .init(title: "正在搜索…", look: .searching)
        case "missing": return .init(title: "没找到录音豆", detail: "可能不在旁边、没电，或正被手机连着", look: .missing)
        case "connecting": return .init(title: "正在连接…", look: .connecting)
        case "ready": return .init(title: "已就绪", battery: 100, look: .ready)
        case "capturing": return .init(title: "正在收音", detail: "飞书 · 00:42", look: .capturing)
        case "recording": return .init(title: "正在录音（侧键）", detail: "你的录音，Mac 不碰 · 03:18", look: .recording)
        case "away": return .init(title: "已让给手机", detail: "等飞书同步 2 条录音", look: .away, badge: "iphone")
        case "far": return .init(title: "离得太远", detail: "靠近电脑才能当麦克风", battery: 80, look: .far)
        default: return nil
        }
    }

    /// 顶上那颗录音豆现在该是什么样子
    private func headerContent(_ status: Status) -> BeanHeaderView.Content {
        if let demoContent { return demoContent }
        let c = controller
        var content = BeanHeaderView.Content(title: status.title, detail: status.detail, look: .off)
        if terminating { return content }
        if c.danglingSince != nil {
            content.look = .missing
            content.badge = "exclamationmark.circle.fill"
            content.urgent = true
            return content
        }
        guard c.enabled else { return content }
        switch c.linkState {
        case .off, .bluetoothUnavailable:
            content.look = .off
        case .searching:
            content.look = c.cantFindBound && (c.boundOnHold || !c.searchingNow) ? .missing : .searching
        case .connecting:
            content.look = .connecting
        case .yielded:
            content.look = .away
            content.badge = "iphone"
        case .connected:
            var showBattery = false
            switch c.activity {
            case .idle:
                content.look = c.tooFar ? .far : .ready
                showBattery = true
            case .starting, .streaming, .cooling, .stopping:
                content.look = .capturing
            case .userRecording:
                content.look = .recording
            case .orphanRecording:
                content.look = .recording
                content.badge = "exclamationmark.circle.fill"
                content.urgent = true
            }
            // 平时只在待命时显示电量；快没电了什么时候都显示
            if let level = c.battery, showBattery || level <= 20 {
                content.battery = level
                content.charging = c.isCharging
            }
        }
        return content
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        optionHeld = NSEvent.modifierFlags.contains(.option)
        rivals = rivalApps()
        controller.refreshDriverStatus()
        rebuildMenu()
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        menuIsOpen = true
        header.menuOpened()
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        menuIsOpen = false
        header.menuClosed()
    }

    /// 菜单里有哪些行（不含会变的文字）。只有它变了才整个重建，避免菜单开着时闪动
    private func structureSignature() -> String {
        let c = controller
        var parts = ["enabled=\(c.enabled)", "driver=\(c.driverStatus)", "option=\(optionHeld)",
                     "notice=\(c.notice ?? "")", "warm=\(c.keepWarm)", "sideKey=\(c.sideKey)",
                     "pending=\(c.pendingUserFiles)", "canYield=\(c.canYieldNow)", "checking=\(c.checkingSideKey)",
                     "canCheck=\(c.canCheckSideKey)", "mac=\(c.activity.isMacSession)", "keep=\(c.keepCurrentRecording)",
                     "far=\(c.tooFar)", "paused=\(c.recorderPaused)", "cantFind=\(c.cantFindBound)",
                     "strangers=\(c.strangersNearby)", "dangling=\(c.danglingSince != nil)", "canSearch=\(c.canSearchNow || demoSearch)",
                     "onHold=\(c.boundOnHold)", "claimNote=\(c.claimNote != nil)", "defaultMic=\(c.managesDefaultInput)",
                     "rivals=\(rivals.joined(separator: ","))"]
        switch c.linkState {
        case .bluetoothUnavailable: parts.append("link=bluetooth")
        case .yielded: parts.append("link=yielded")
        case .connected: parts.append("link=connected")
        default: parts.append("link=other")
        }
        if case .orphanRecording = c.activity { parts.append("orphan") }
        if c.needsClaim {
            parts.append("claim=" + c.claimCandidates.map(\.uuid).joined(separator: ",")
                + (DeviceChooser.clearlyNearest(c.claimCandidates) ? "!" : ""))
        }
        parts.append("bound=\(c.boundLabel ?? "")")
        return parts.joined(separator: "|")
    }

    private func rebuildMenu() {
        let c = controller
        shownStructure = structureSignature()
        // 顶上那一块一直是同一个视图（重排菜单时动画不断）：先从旧的那一行上摘下来
        for item in menu.items where item.view != nil { item.view = nil }
        menu.removeAllItems()

        // 1. 现在怎么样
        let status = currentStatus()
        let statusLine = NSMenuItem(title: status.title, action: nil, keyEquivalent: "")
        statusLine.tag = Tag.status.rawValue
        statusLine.isEnabled = false
        let height = header.show(headerContent(status))
        header.setFrameSize(NSSize(width: max(header.frame.width, BeanHeaderView.width), height: height))
        statusLine.view = header
        menu.addItem(statusLine)
        if let notice = c.notice, !notice.isEmpty {
            menu.addItem(info(notice))
        }
        if !rivals.isEmpty {
            menu.addItem(info("「\(rivals.joined(separator: "」「"))」也开着，会抢同一颗录音豆，请只留一个"))
        }

        // 2. 现在可以做 / 需要你做的事（平时没有）
        var actions: [NSMenuItem] = []
        if c.enabled {
            switch c.driverStatus {
            case .notInstalled:
                actions.append(action("安装「\(VirtualMic.displayName)」…", #selector(installDriver)))
            case .outdated:
                actions.append(action("更新「\(VirtualMic.displayName)」…", #selector(installDriver)))
            case .installedNotLoaded:
                actions.append(action("重新载入「\(VirtualMic.displayName)」…", #selector(installDriver)))
            case .ready, .notBundled:
                break
            }
            if case let .bluetoothUnavailable(message) = c.linkState, message.contains("权限") {
                actions.append(action("打开蓝牙权限设置…", #selector(openBluetoothSettings)))
            }
            if c.needsClaim, !c.claimCandidates.isEmpty {
                let candidates = c.claimCandidates.prefix(5)
                let nearest = DeviceChooser.clearlyNearest(c.claimCandidates)
                for (index, candidate) in candidates.enumerated() {
                    var title = candidates.count == 1 ? "用这一颗（\(candidate.label)）" : "用「\(candidate.label)」"
                    if index == 0, nearest { title += " · 最近" }
                    let item = action(title, #selector(claimDevice(_:)))
                    item.representedObject = candidate.uuid
                    item.toolTip = "确认之后，这台 Mac 只会连这一颗录音豆，别的不碰。以后可以按住 ⌥ 打开菜单更换。"
                    actions.append(item)
                }
                if candidates.count > 1 {
                    actions.append(info("分不清？把你的放到电脑旁，最近的排最前"))
                } else {
                    actions.append(info("正连着手机的录音豆不会出现在这里"))
                }
            }
            if let note = c.claimNote { actions.append(info(note)) }
            if case .orphanRecording = c.activity {
                let mine = action("这是我在录的，继续录", #selector(orphanIsMine))
                mine.toolTip = "侧键现在是按下（锁住）的，就是你在录。选了之后 Mac 不会停止、也不会删除这段录音。"
                actions.append(mine)
                actions.append(action("结束录音并保留…", #selector(keepOrphan)))
                actions.append(action("结束录音并删除…", #selector(deleteOrphan)))
            }
            if c.canSearchNow || demoSearch {
                // 这一行用自己画的视图：点了以后菜单不收起，可以留在原地看着它找。正在找的那二十来秒里它是灰的
                let item = action("搜索录音豆", #selector(searchNow))
                searchRow.toolTip = "现在就找一遍，大约二十秒。平时每隔半分钟到一分钟会自动找一次，找到就自动连上。"
                searchRow.onClick = { [weak self] in self?.searchNow() }
                searchRow.isBusy = searchIsBusy
                item.view = searchRow
                item.isEnabled = !searchRow.isBusy
                searchItem = item
                actions.append(item)
            }
            if c.cantFindBound {
                if c.strangersNearby > 0 {
                    actions.append(info("附近另有 \(c.strangersNearby) 颗录音豆，不是你的，Mac 不碰"))
                }
                actions.append(action("换一颗录音豆…", #selector(forgetDevice)))
            }
            if c.linkState == .connected, c.activity.isMacSession {
                let item = action("保留这次录音", #selector(toggleKeepCurrent))
                item.state = c.keepCurrentRecording ? .on : .off
                item.toolTip = "勾选后，这段声音结束时留在录音豆上，像侧键录的一样由手机飞书同步。不勾选则用完即删。"
                actions.append(item)
            }
            if c.linkState == .yielded {
                actions.append(action("立即连回", #selector(returnFromYield)))
            } else if c.linkState == .connected, c.pendingUserFiles > 0 {
                let item = action("让手机同步（\(c.pendingUserFiles) 条）", #selector(yieldToPhone))
                item.isEnabled = c.canYieldNow
                item.toolTip = "断开蓝牙，让手机上的飞书连上录音豆把录音同步走。有应用要用麦克风时会自动连回。"
                actions.append(item)
            }
            if c.sideKey == .unknown, c.linkState == .connected, !needsDriver, !c.checkingSideKey {
                let item = action("侧键检查…", #selector(checkSideKey))
                item.isEnabled = c.canCheckSideKey
                item.toolTip = "花一分钟确认：Mac 正在收音时按下侧键，录音豆会不会告诉 Mac。建议做一次。"
                actions.append(item)
            }
        }
        if !actions.isEmpty {
            menu.addItem(.separator())
            actions.forEach(menu.addItem)
        }

        // 3. 设置
        menu.addItem(.separator())
        let toggle = action("用作 Mac 麦克风", #selector(toggleEnabled))
        toggle.state = c.enabled ? .on : .off
        menu.addItem(toggle)

        let defaultMic = action("设为系统默认麦克风", #selector(toggleDefaultInput))
        defaultMic.state = c.managesDefaultInput ? .on : .off
        defaultMic.toolTip = "录音豆连着时，系统默认的麦克风就是它，跟随系统的应用（飞书会议、多数听写工具）不用再一个个去选；录音豆够不着时，自动换回你原来用的麦克风。"
        menu.addItem(defaultMic)

        let warm = NSMenuItem(title: "用完后保持待命", action: nil, keyEquivalent: "")
        let warmMenu = NSMenu()
        warmMenu.autoenablesItems = false
        for option in KeepWarm.allCases {
            let item = action(option.label, #selector(selectKeepWarm(_:)))
            item.representedObject = option.rawValue
            item.state = option == c.keepWarm ? .on : .off
            warmMenu.addItem(item)
        }
        warmMenu.addItem(.separator())
        warmMenu.addItem(info("待命时保持收音，再开口不用等"))
        if c.sideKey == .silent || c.sideKey == .toggles {
            warmMenu.addItem(info("收音中按侧键不可靠，建议「用完即停」"))
        } else if c.sideKey == .unknown {
            warmMenu.addItem(info("做侧键检查之前，建议「用完即停」"))
        }
        warm.submenu = warmMenu
        menu.addItem(warm)

        let login = action("登录时打开", #selector(toggleLaunchAtLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)

        // 4. 按住 ⌥ 打开菜单才出现的
        if optionHeld {
            menu.addItem(.separator())
            if c.sideKey != .unknown {
                let item = action("重新做侧键检查…", #selector(checkSideKey))
                item.isEnabled = c.canCheckSideKey
                menu.addItem(item)
            }
            let reconnect = action("重新连接", #selector(reconnect))
            reconnect.isEnabled = c.enabled
            menu.addItem(reconnect)
            if c.boundLabel != nil, !c.cantFindBound {
                menu.addItem(action("换一颗录音豆…", #selector(forgetDevice)))
            }
            menu.addItem(action("显示日志", #selector(showLog)))
            if c.driverStatus == .ready || c.driverStatus == .outdated || c.driverStatus == .installedNotLoaded {
                menu.addItem(action("移除「\(VirtualMic.displayName)」…", #selector(uninstallDriver)))
            }
            var about = "BeanMic \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版")"
            if let firmware = c.firmware { about += " · 固件 \(firmware)" }
            if c.linkState == .connected, let signal = c.signal { about += " · 信号 \(signal) dBm" }
            menu.addItem(info(about))
            if let label = c.boundLabel { menu.addItem(info("已认领：\(label)")) }
        }

        menu.addItem(.separator())
        let quit = action("退出", #selector(quit))
        quit.keyEquivalent = "q"
        menu.addItem(quit)
    }

    private func action(_ title: String, _ selector: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = self
        return item
    }

    private func info(_ text: String) -> NSMenuItem {
        let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    // MARK: 动作

    @objc private func toggleEnabled() {
        guard controller.enabled, let warning = leftoverWarning(.turnOff) else {
            controller.enabled.toggle()
            return
        }
        Task { @MainActor in
            if await self.confirm("仍然关闭？", warning, confirmTitle: "仍然关闭") { self.controller.enabled = false }
        }
    }

    private enum LettingGo { case quit, turnOff, forget }

    /// 现在放手（退出、关掉开关、换一颗）的话，录音豆上会不会留下一段没人结束的收音。会就返回要对你说的话。
    /// 正常进行中的收音不算：放手之前 Mac 会先把它结束
    private func leftoverWarning(_ action: LettingGo) -> String? {
        let c = controller
        let later: String
        switch action {
        case .quit: later = "下次打开 BeanMic、连上它的时候，如果它还在录，会再请你决定。"
        case .turnOff: later = "下次打开这个开关、连上它的时候，如果它还在录，会再请你决定。"
        case .forget: later = "这件事的记录会跟着这一颗另存；换回它的时候，如果它还在录，会再请你决定。"
        }
        if case .orphanRecording = c.activity {
            return "录音豆上有一段等你处理的录音（上一次收音没有正常结束）。放手之后 Mac 不再管它，它会照现在的样子一直录下去。\n\n建议先在菜单里选好怎么处理它。\(later)"
        }
        if let since = c.danglingSince {
            let advice = c.enabled ? "建议把录音豆拿到电脑旁边，等菜单显示「已就绪」之后再操作。"
                : "建议先打开「用作 Mac 麦克风」，把录音豆拿到电脑旁边，连上后在菜单里处理。"
            return "Mac 在 \(clock(since)) 开始的一次收音没能正常结束，而录音豆现在连不上：它可能还在录。\n\n\(advice)\(later)"
        }
        return nil
    }

    @objc private func toggleKeepCurrent() { controller.keepCurrentRecording.toggle() }
    @objc private func toggleDefaultInput() { controller.managesDefaultInput.toggle() }

    @objc private func selectKeepWarm(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? Int, let option = KeepWarm(rawValue: raw) {
            controller.keepWarm = option
        }
    }

    @objc private func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            Log.write("切换登录时打开失败：\(error.localizedDescription)")
            let reason = error.localizedDescription
            Task { @MainActor in await self.alert("没能更改「登录时打开」", reason) }
        }
    }

    @objc private func yieldToPhone() { controller.yieldToPhoneNow() }
    @objc private func returnFromYield() { controller.returnFromYield() }
    @objc private func reconnect() { controller.reconnectNow() }
    /// 这会儿是不是正在找（刚点完的那一小会儿也算）
    private var searchIsBusy: Bool { controller.searchingNow || Date() < searchClickedUntil }

    @objc private func searchNow() {
        guard !searchIsBusy else { return }
        if demoSearch {
            searchClickedUntil = Date().addingTimeInterval(6)
            demoContent = Self.demoContent("searching")
            refresh()
            let done = Timer(timeInterval: 6.1, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.demoContent = Self.demoContent("missing")
                    self?.refresh()
                }
            }
            RunLoop.main.add(done, forMode: .common)
            return
        }
        searchClickedUntil = Date().addingTimeInterval(1.5)
        controller.searchNow()
        refresh()
        // 万一那边没有真的开始找（比如正好连上了），到点把这一行放回来
        let settle = Timer(timeInterval: 1.6, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        RunLoop.main.add(settle, forMode: .common)
    }
    @objc private func orphanIsMine() { controller.resolveOrphan(.mine) }
    @objc private func keepOrphan() { endOrphan(delete: false) }
    @objc private func deleteOrphan() { endOrphan(delete: true) }

    /// 「结束录音…」：先看一眼录音豆上最新的情况，把知道的、不知道的都说清楚，再请你确认
    private func endOrphan(delete: Bool) {
        Task { @MainActor in
            let brief: BeanController.OrphanBrief
            switch await self.controller.orphanLook() {
            case let .settled(text):
                await self.alert("不用处理了", text)
                return
            case let .unavailable(text):
                await self.alert("现在处理不了", text)
                return
            case let .brief(found):
                brief = found
            }
            let state = brief.paused ? "暂停着" : "录着"
            var text = "Mac 在 \(self.clock(brief.startedAt)) 开始过一次收音，没有正常结束。"
            text += brief.confirmedSame
                ? "录音豆上的记录表明，现在\(state)的就是那一段。"
                : "但现在没法确认\(state)的就是那一段，也可能是你后来用侧键开始的录音。"
            text += "\n\n请看一眼录音豆：侧键要是按下（锁住）的，那就是你在录。请点「取消」，再选「这是我在录的，继续录」。\n\n"
            let reallyDelete = delete && brief.fileKnown
            if reallyDelete {
                text += "结束之后，Mac 会再核对一次这个文件，确实是那次收音才删除，删除后无法恢复；核对不上就保留在录音豆上。"
            } else if delete {
                text += "Mac 不知道那次收音是哪个文件，所以只能结束、没法删除：录音会保留在录音豆上，可以在手机飞书里删。"
            } else {
                text += "结束之后，录音保留在录音豆上，由手机飞书照常同步。"
            }
            guard await self.confirm(reallyDelete ? "结束并删除这段录音？" : "结束这段录音？", text,
                                     confirmTitle: reallyDelete ? "结束并删除" : "结束录音", destructive: reallyDelete) else { return }
            self.controller.resolveOrphan(reallyDelete ? .stopDelete : .stopKeep)
        }
    }

    @objc private func claimDevice(_ sender: NSMenuItem) {
        if let uuid = sender.representedObject as? String { controller.claim(uuid: uuid) }
    }

    @objc private func forgetDevice() {
        Task { @MainActor in
            var text = "现在认领的是「\(self.controller.boundLabel ?? "录音豆")」。\n\n换了之后，这台 Mac 不再连它；附近的录音豆会重新列在菜单里，由你确认用哪一颗，侧键检查也需要重新做一次。"
            if let warning = self.leftoverWarning(.forget) { text += "\n\n" + warning }
            guard await self.confirm("换一颗录音豆？", text, confirmTitle: "换一颗") else { return }
            await self.controller.forgetDevice()
        }
    }

    @objc private func showLog() { NSWorkspace.shared.open(Log.fileURL) }

    @objc private func openBluetoothSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quit() {
        guard !terminating, let warning = leftoverWarning(.quit) else {
            beginQuit()
            return
        }
        Task { @MainActor in
            if await self.confirm("仍然退出？", warning, confirmTitle: "仍然退出") { self.beginQuit() }
        }
    }

    @objc private func installDriver() {
        guard !installing else { return }
        installing = true
        DriverInstaller.install { [weak self] message in
            guard let self else { return }
            self.installing = false
            self.controller.refreshDriverStatus()
            Task { @MainActor in
                if let message {
                    if !message.isEmpty { await self.alert("没能安装「\(VirtualMic.displayName)」", message) }
                    return
                }
                Log.write("已安装「\(VirtualMic.displayName)」")
                // 音频服务重启需要一两秒，驱动才会被加载
                for _ in 0..<20 where !VirtualMic.isLoaded { try? await Task.sleep(nanoseconds: 300_000_000) }
                self.controller.refreshDriverStatus()
                if VirtualMic.isLoaded {
                    await self.alert("「\(VirtualMic.displayName)」已安装",
                                     (self.controller.managesDefaultInput
                                         ? "录音豆连着时，它就是系统默认的麦克风（菜单里的「设为系统默认麦克风」）。应用的麦克风设置选「跟随系统」或「系统默认」，就不用再一个个去选了。"
                                         : "在飞书会议、听写工具等应用的麦克风列表里选择「\(VirtualMic.displayName)」，或在「系统设置 › 声音 › 输入」里把它设为默认。")
                                     + "\n\n应用一打开麦克风，录音豆就会自动开始收音；录音豆不在身边时，这个麦克风会自动收起，应用改用电脑自己的麦克风。")
                } else {
                    await self.alert("驱动装好了，但系统还没有载入它", "请重启电脑后再试。")
                }
            }
        }
    }

    @objc private func uninstallDriver() {
        Task { @MainActor in
            guard await self.confirm("移除「\(VirtualMic.displayName)」？",
                                     "移除后，各应用的麦克风列表里不再有它。以后可以从这个菜单重新安装。",
                                     confirmTitle: "移除", destructive: true) else { return }
            DriverInstaller.uninstall { [weak self] message in
                self?.controller.refreshDriverStatus()
                if let message, !message.isEmpty {
                    Task { @MainActor in await self?.alert("没能移除", message) }
                }
            }
        }
    }

    // MARK: 侧键检查

    @objc private func checkSideKey() {
        guard controller.canCheckSideKey, !sideKeyFlowRunning else { return }
        sideKeyFlowRunning = true
        Task { @MainActor in
            defer { self.sideKeyFlowRunning = false }
            let label = self.controller.boundLabel ?? "录音豆"
            guard await self.confirm(
                "侧键检查",
                "确认一件事：Mac 正在用录音豆收音时，你按下侧键想线下录音，录音豆会不会告诉 Mac。\n\n做法：Mac 开始一小段测试收音，请你把侧键按下去，再让它弹起。大约一分钟；每一步最多等 2 分钟，超时自动中止。\n\n开始前请确认：\n· 现在连着的是「\(label)」，它就在电脑旁边；\n· 侧键是弹起的，没有在录音；\n· 这一分钟里不要用侧键录要紧的内容。\n\n测试用的那一小段：侧键可能碰过它，所以 Mac 只停不删，它会留在录音豆上，可以在手机飞书里删。只有在下一步就点「取消」时，Mac 才会把它删掉。",
                confirmTitle: "开始") else { return }
            if let why = await self.controller.sideKeyCheckBegin() {
                await self.alert("现在没法检查", why)
                return
            }
            guard await self.sideKeyStep("现在按下侧键",
                                         "录音豆已经开始了一段测试收音。\n\n把侧键按下去，直到它锁住，然后再点「已按下」。\n\n请先按、后点：点早了结果不准。",
                                         confirmTitle: "已按下", cancelTitle: "取消") else {
                if let why = self.controller.takeSideKeyAbortReason() {
                    await self.sideKeyAborted(why)
                } else {
                    self.controller.sideKeyCheckCancel()
                }
                return
            }
            guard await self.controller.sideKeyCheckPressed() else {
                await self.sideKeyAborted(self.controller.takeSideKeyAbortReason() ?? "检查被中止了。")
                return
            }
            _ = await self.sideKeyStep("现在让侧键弹起", "再按一下侧键，让它弹起来，然后点「已弹起」。",
                                       confirmTitle: "已弹起", cancelTitle: nil)
            if let why = self.controller.takeSideKeyAbortReason() {
                await self.sideKeyAborted(why)
                return
            }
            await self.showSideKeyResult(await self.controller.sideKeyCheckReleased())
        }
    }

    private func sideKeyAborted(_ why: String) async {
        await alert("检查中止了", why + "\n\n稍后可以从菜单里再做一次。")
    }

    /// 侧键检查中途等你动手的对话框。检查被中止（断线、超时、退出…）时会被自动撤掉；返回 true 表示你点了确认
    private func sideKeyStep(_ title: String, _ text: String, confirmTitle: String, cancelTitle: String?) async -> Bool {
        guard controller.checkingSideKey else { return false }
        let buttons = [confirmTitle] + (cancelTitle.map { [$0] } ?? [])
        return await present(title: title, text: text, buttons: buttons, destructive: false, forSideKeyCheck: true) == 0
    }

    /// 检查已经中止，对话框还开着：撤掉它
    private func dismissSideKeyDialog() {
        // 只撤最上面一层，而且得正好是它（上面还叠着别的对话框时不动，等你点完自然会看到中止的说明）
        guard let depth = sideKeyDialogDepth, depth == modalDepth else { return }
        closeTopDialog()
    }

    private func showSideKeyResult(_ outcome: BeanController.SideKeyOutcome) async {
        let note = outcome.note.map { "\n\n\($0)" } ?? ""
        switch outcome.result {
        case .announces:
            await alert("没问题：按下侧键，Mac 会立刻知道",
                        "任何时候按侧键都可以正常录音，包括 Mac 正在用它收音的时候：那一整段录音归你，Mac 不会停止也不会删除。\n\n刚才测试的那一小段也是按这个规矩办的，它留在了录音豆上，可以在手机飞书里删掉。" + note)
        case .silent:
            await alert("需要留意：收音中按侧键，Mac 察觉不到",
                        "菜单栏图标是实心麦克风时，Mac 正让录音豆录着一段临时收音。这时按下侧键，录音豆不会通知 Mac：应用不用麦克风之后，这段录音可能被 Mac 停止并删除。\n\n· 想线下录音：图标是空心的时候再按侧键。\n· 想在 Mac 上开会的同时留下录音：先按侧键再开会，或者在菜单里勾选「保留这次录音」。\n\n「用完后保持待命」建议保持「用完即停」，让这个时间窗口尽量短。\n\n刚才测试的那一小段留在了录音豆上，可以在手机飞书里删掉。" + note)
        case .toggles:
            await alert("需要留意：收音中按侧键，会先停掉当前收音",
                        "菜单栏图标是实心麦克风时按下侧键，录音豆会把正在进行的收音停掉，而不是开始录音。这时让侧键弹起、再按下一次，才会开始你的录音。\n\n图标是空心的时候按侧键不受影响。\n\n刚才测试的那一小段留在了录音豆上，可以在手机飞书里删掉。" + note)
        case .unknown:
            await alert("检查没有完成", outcome.note ?? "可以稍后从菜单里再做一次。")
        }
    }

    // MARK: 对话框

    /// 弹出对话框并等用户点完。
    ///
    /// 对话框显示期间会原地转一个事件循环。如果在主队列的任务里直接转，主队列就停在那里了：
    /// 蓝牙事件、收音的启停、退出前的收尾全都排不上，直到对话框关掉。所以交给主运行循环去调，
    /// 这样对话框开着的时候其它事情照常进行（侧键检查正需要这一点：对话框开着时要能收到按键通知）。
    ///
    /// 返回点的是第几个按钮（从 0 起）；没有点、被程序撤掉的是负数。
    private func present(title: String, text: String, buttons: [String], destructive: Bool,
                         forSideKeyCheck: Bool = false) async -> Int {
        await withCheckedContinuation { (continuation: CheckedContinuation<Int, Never>) in
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated {
                    // 正在退出：不再弹任何对话框。排队等着弹出的这一会儿，侧键检查也可能已经中止了
                    if self.terminating || (forSideKeyCheck && !self.controller.checkingSideKey) {
                        continuation.resume(returning: -1)
                        return
                    }
                    let alert = NSAlert()
                    alert.messageText = title
                    alert.informativeText = text
                    for (index, label) in buttons.enumerated() {
                        let button = alert.addButton(withTitle: label)
                        if index == 0 { button.hasDestructiveAction = destructive }
                    }
                    NSApp.activate(ignoringOtherApps: true)
                    self.modalDepth += 1
                    if forSideKeyCheck { self.sideKeyDialogDepth = self.modalDepth }
                    let response = alert.runModal()
                    if forSideKeyCheck { self.sideKeyDialogDepth = nil }
                    self.modalDepth -= 1
                    let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
                    continuation.resume(returning: index >= 0 && index < buttons.count ? index : -1)
                }
            }
        }
    }

    private func alert(_ title: String, _ text: String) async {
        _ = await present(title: title, text: text, buttons: ["好"], destructive: false)
    }

    private func confirm(_ title: String, _ text: String, confirmTitle: String,
                         cancelTitle: String? = "取消", destructive: Bool = false) async -> Bool {
        let buttons = [confirmTitle] + (cancelTitle.map { [$0] } ?? [])
        return await present(title: title, text: text, buttons: buttons, destructive: destructive) == 0
    }
}

/// 同一时间只跑一个。两个进程会抢同一颗录音豆，各发各的录音命令，谁也分不清哪段录音是谁开的。
/// 更新时旧的那个要花几秒收尾，所以先等一等，它还不走才放弃
private func yieldToRunningInstance() {
    guard let id = Bundle.main.bundleIdentifier else { return } // 没打包、直接跑的开发构建不管
    let me = ProcessInfo.processInfo.processIdentifier
    let others = NSRunningApplication.runningApplications(withBundleIdentifier: id).map(\.processIdentifier).filter { $0 != me }
    guard !others.isEmpty else { return }
    let deadline = Date().addingTimeInterval(12)
    while Date() < deadline {
        if others.allSatisfy({ kill($0, 0) != 0 }) { return }
        Thread.sleep(forTimeInterval: 0.25)
    }
    Log.write("已经有一个 BeanMic 在运行（进程 \(others.map(String.init).joined(separator: "、"))），这一个不启动")
    exit(0)
}

MainActor.assumeIsolated {
    if let index = CommandLine.arguments.firstIndex(of: "--render-header"),
       let path = CommandLine.arguments.dropFirst(index + 1).first {
        // 开发用：把菜单顶部那一块按几种状态、深浅两种菜单各画一遍，存成一张图就退出（不连蓝牙、不出现在菜单栏）
        _ = NSApplication.shared
        BeanHeaderView.renderSheet(to: URL(fileURLWithPath: path))
        exit(0)
    }
    if let index = CommandLine.arguments.firstIndex(of: "--render-app-icon"),
       let path = CommandLine.arguments.dropFirst(index + 1).first {
        // 打包用：把应用图标的各种尺寸渲染进一个 .iconset 目录就退出（`scripts/build-app.sh` 每次构建都会调）
        _ = NSApplication.shared
        exit(AppIcon.writeIconset(to: URL(fileURLWithPath: path)) ? 0 : 1)
    }
    if let index = CommandLine.arguments.firstIndex(of: "--render-icons"),
       let path = CommandLine.arguments.dropFirst(index + 1).first {
        // 开发用：把菜单栏图标的各种状态在深浅两种菜单栏上各画一遍（1 倍和 2 倍），存成一张图就退出
        _ = NSApplication.shared
        BarIcon.renderSheet(to: URL(fileURLWithPath: path))
        exit(0)
    }
    yieldToRunningInstance()
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
