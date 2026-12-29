// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import CoreBluetooth
import Foundation
import OpenBeanKit

/// 解码状态，只在蓝牙队列上用。单帧损坏时重建解码器，避免一帧坏掉整路静音（沿用上游做法）
private final class StreamDecoderBox: @unchecked Sendable {
    private var decoder: OpusDecoder?
    private var consecutiveErrors = 0

    init() { decoder = try? OpusDecoder() }

    var isReady: Bool { decoder != nil }

    func decode(_ frame: [UInt8]) -> AVAudioPCMBuffer? {
        if let decoder, let pcm = try? decoder.decode(frame) {
            consecutiveErrors = 0
            return pcm
        }
        consecutiveErrors += 1
        if consecutiveErrors == 1 || consecutiveErrors % 25 == 0 {
            Log.write("解码失败（连续 \(consecutiveErrors) 次），重建解码器")
            decoder = try? OpusDecoder()
        }
        return nil
    }
}

private extension Discovered {
    var sighting: Sighting {
        Sighting(uuid: peripheral.identifier.uuidString, mac: mac, rssi: rssi, name: name)
    }
}

private extension D3200Session {
    /// 只做密钥交换（ECDH），不做绑定认证。
    /// 协议库的 `handshake()` 会紧接着把账号和绑定认证发出去；而我们要先核对「连上的是不是认领的那一颗」，
    /// 核对通过了才发那些。做的事和 `handshake()` 的前半段一样
    func exchangeKeys() async throws {
        let p = try await link.request(Cmd.encryptHandshake(publicKey: crypto.publicKey), timeout: 12,
                                       label: "密钥交换") { $0.type == 0x2E && $0.id == 0x01 }
        guard p.raw.count >= 106 else { throw LinkError.missing("密钥交换的回包太短（\(p.raw.count) 字节）") }
        try crypto.complete(devicePublicKey: Array(p.raw[9..<74]), deviceShared: Array(p.raw[74..<106]))
    }
}

/// 蓝牙队列 → 主线程 的事件
private enum BeanEvent: Sendable {
    case record(RecordSignal, payload: String)
    case newFile(UInt32)
    case fileDone(UInt32?)
    case mark
    case battery(recorder: Int?, chargingCase: Int?)
    case charging(recorder: Bool, chargingCase: Bool)
}

/// 蓝牙队列上的小状态：录音命令的对账，加上音频帧的计数（主线程读）
private final class Wire: @unchecked Sendable {
    /// 只在蓝牙队列上碰
    var classifier = RecordFrameClassifier()
    private var lastMarkAt = Date.distantPast

    private let lock = NSLock()
    private var lastFrameAt: Date?
    private var lastFrameUptime: TimeInterval?
    private var frames = 0
    private var peak: Float = 0
    /// 相邻两帧到达的间隔：最大值，以及落在各档的次数（<40、40–100、100–200、200–400、≥400 ms）
    private var gapMax: TimeInterval = 0
    private var gapBuckets = [Int](repeating: 0, count: 5)
    private var lagMeter = LagMeter()
    /// 这一路流的第一帧，以及按帧序号倒推出的「正在录的这一段是什么时候开始的」（系统运行时间）。
    /// 序号是从文件开头数的帧数，一帧 20 毫秒；实时流从当前位置开始发（PROTOCOL 第 11 节，真机验证过）。
    /// 声音送到要花时间，所以倒推出来的只会偏晚：取头 3 秒里最早的一个，最接近真实
    private var firstFrame: (seq: UInt32, uptime: TimeInterval)?
    private var originUptime: TimeInterval?

    func interpret(_ p: Packet) -> BeanEvent? {
        let payload = Array(p.payload)
        let transport = Rx.isTransport(p)
        switch (p.type, p.id) {
        case (0x18, 0x82):
            let signal = classifier.classify(payload: payload, at: Date())
            return .record(signal, payload: payload.prefix(12).hex)
        case (_, Rx.recordStatus) where transport && payload.count >= 4:
            let id = readU32(payload, 0)
            return id > 0 ? .newFile(id) : nil
        case (_, Rx.fileDone) where transport:
            return .fileDone(payload.count >= 9 ? readU32(payload, 5) : nil)
        case (_, Rx.fileSlice) where transport:
            guard Self.hasMark(p.raw) else { return nil }
            let now = Date()
            guard now.timeIntervalSince(lastMarkAt) > 2 else { return nil }
            lastMarkAt = now
            return .mark
        default:
            switch DeviceEvent(packet: p) {
            case let .battery(recorder, chargingCase): return .battery(recorder: recorder, chargingCase: chargingCase)
            case let .charging(recorder, chargingCase): return .charging(recorder: recorder, chargingCase: chargingCase)
            default: return nil
            }
        }
    }

    /// 切片里有没有「双击顶部」的重点标记：每个单元是 seq(4) + flags(1) + 160 字节音频 + 1 字节填充
    private static func hasMark(_ raw: [UInt8]) -> Bool {
        var i = 9
        while raw.count - i >= 165 {
            if raw[i + 4] & SliceFlags.mark != 0 { return true }
            i += 165
            if i < raw.count { i += 1 }
        }
        return false
    }

    func noteFrame(seq: UInt32, peak framePeak: Float) {
        let uptime = ProcessInfo.processInfo.systemUptime
        lock.lock()
        lagMeter.note(seq: seq, at: uptime)
        if firstFrame == nil { firstFrame = (seq, uptime) }
        if let first = firstFrame, uptime - first.uptime <= 3 {
            let estimate = uptime - Double(seq) * LagMeter.frameSeconds
            if originUptime.map({ estimate < $0 }) ?? true { originUptime = estimate }
        }
        if let last = lastFrameUptime {
            let gap = uptime - last
            if gap > gapMax { gapMax = gap }
            gapBuckets[gap < 0.04 ? 0 : gap < 0.1 ? 1 : gap < 0.2 ? 2 : gap < 0.4 ? 3 : 4] += 1
        }
        lastFrameUptime = uptime
        lastFrameAt = Date()
        frames += 1
        if framePeak > peak { peak = framePeak }
        lock.unlock()
    }

    func resetFrames() {
        lock.lock()
        lastFrameAt = nil
        lastFrameUptime = nil
        frames = 0
        peak = 0
        gapMax = 0
        gapBuckets = [Int](repeating: 0, count: 5)
        lagMeter = LagMeter()
        firstFrame = nil
        originUptime = nil
        lock.unlock()
    }

    /// 这一路流的第一帧序号、倒推出的录音开始时刻（系统运行时间）、第一帧到现在过了多久。还没有帧是 nil
    func origin() -> (firstSeq: UInt32, startedUptime: TimeInterval, age: TimeInterval)? {
        let uptime = ProcessInfo.processInfo.systemUptime
        lock.lock()
        defer { lock.unlock() }
        guard let first = firstFrame, let origin = originUptime else { return nil }
        return (first.seq, origin, uptime - first.uptime)
    }

    /// 送来的声音现在比说话晚了多少秒，以及这一路流里最多晚过多少
    func lag() -> (now: Double, worst: Double) {
        let uptime = ProcessInfo.processInfo.systemUptime
        lock.lock()
        defer { lock.unlock() }
        return (lagMeter.lag(at: uptime), lagMeter.worst)
    }

    /// 到达间隔的一句话概括（写日志用）
    func gapSummary() -> String {
        lock.lock()
        defer { lock.unlock() }
        return String(format: "最长 %.0f ms，40–100 ms %d 次，100–200 ms %d 次，200–400 ms %d 次，≥400 ms %d 次",
                      gapMax * 1000, gapBuckets[1], gapBuckets[2], gapBuckets[3], gapBuckets[4])
    }

    func frameStats() -> (last: Date?, frames: Int, peak: Float) {
        lock.lock()
        defer { lock.unlock() }
        return (lastFrameAt, frames, peak)
    }
}

/// 删除前的核对没通过（不是出错，是「这个文件不该删」）
private struct TempDeleteRefused: Error {
    let reason: String
}

/// 用完之后让录音豆继续待命多久（待命 = 继续录着，下一次开口不用等）
enum KeepWarm: Int, CaseIterable {
    case off = 0
    case oneMinute = 60
    case fiveMinutes = 300

    var label: String {
        switch self {
        case .off: return "用完即停"
        case .oneMinute: return "1 分钟"
        case .fiveMinutes: return "5 分钟"
        }
    }

    /// 最短也留几秒，避免应用连着关开麦克风时来回启停
    var seconds: TimeInterval { max(3, TimeInterval(rawValue)) }
}

@MainActor
final class BeanController {
    enum LinkState: Equatable {
        /// 总开关关着：不连录音豆，蓝牙完全让出来
        case off
        case bluetoothUnavailable(String)
        case searching
        case connecting
        case connected
        /// 主动断开，让手机飞书同步你的录音
        case yielded
    }

    enum Activity: Equatable {
        case idle
        /// Mac 的临时收音：正在让录音豆开始
        case starting
        /// Mac 的临时收音：声音正在送给应用
        case streaming
        /// Mac 的临时收音：没有应用在用了，再待命一会儿
        case cooling(until: Date)
        case stopping
        /// 你的录音（侧键）。listening = 同时有应用在用麦克风，Mac 只旁听
        case userRecording(listening: Bool)
        /// 录音豆在录，但说不清是谁的（上次的临时收音没有正常收尾）
        case orphanRecording(listening: Bool)

        var isMacSession: Bool {
            switch self {
            case .starting, .streaming, .cooling, .stopping: return true
            default: return false
            }
        }

        var isCooling: Bool {
            if case .cooling = self { return true }
            return false
        }
    }

    // MARK: 给界面看的状态

    private(set) var linkState: LinkState = .off { didSet { if oldValue != linkState { changed() } } }
    private(set) var activity: Activity = .idle { didSet { if oldValue != activity { changed() } } }
    private(set) var deviceName = "录音豆"
    private(set) var battery: Int? { didSet { if oldValue != battery { changed() } } }
    private(set) var isCharging = false { didSet { if oldValue != isCharging { changed() } } }
    private(set) var firmware: String?
    /// 正在用「录音豆麦克风」的应用
    private(set) var micUsers: [MicUser] = [] { didSet { if oldValue != micUsers { changed() } } }
    /// 录音豆上等手机同步的录音条数
    private(set) var pendingUserFiles = 0 { didSet { if oldValue != pendingUserFiles { changed() } } }
    private(set) var driverStatus: DriverInstaller.Status = .notBundled { didSet { if oldValue != driverStatus { changed() } } }
    /// 需要用户知道的一句话问题（没有就是 nil）
    private(set) var notice: String? { didSet { if oldValue != notice { changed() } } }
    /// 你的录音 / 临时收音从什么时候开始（界面显示时长用）
    private(set) var activitySince: Date?
    /// 正在做侧键检查
    var checkingSideKey: Bool { sideKeyTest != nil }
    /// 录着的那一段现在是暂停着的（文件开着，但没有在往里写）
    private(set) var recorderPaused = false { didSet { if oldValue != recorderPaused { changed() } } }
    /// 蓝牙信号弱：声音传得比说得慢，听起来会断断续续、越拖越晚
    private(set) var weakLink = false { didSet { if oldValue != weakLink { changed() } } }
    /// 录音豆离得太远，连接随时会断。这时不发起临时收音：开了头、断了线，Mac 就停不掉它了
    private(set) var tooFar = false { didSet { if oldValue != tooFar { changed() } } }
    /// 连着时的信号强度（dBm，平滑过）；还没读到是 nil
    var signal: Int? { gauge.average.map { Int($0.rounded()) } }
    /// 还没有认领录音豆时，附近看到的候选：等你在菜单里确认用哪一颗
    private(set) var claimCandidates: [Sighting] = [] { didSet { if oldValue != claimCandidates { changed() } } }
    /// 认领的那一颗的简称；还没认准是 nil
    var boundLabel: String? { deviceStore.device.flatMap { $0.isFirm ? $0.label : nil } }
    /// 还需要你确认用哪一颗录音豆
    var needsClaim: Bool { !(deviceStore.device?.isFirm ?? false) }
    /// 认领的那一颗找了好几轮都没找到
    var cantFindBound: Bool { !needsClaim && session == nil && linkState == .searching && connectFailures >= 3 }
    /// 上一轮扫描里看到的、不是认领那一颗的录音豆有几颗（Mac 不碰它们）
    private(set) var strangersNearby = 0
    /// 这一轮寻找正在进行（直连加扫描，二十来秒）；false 是两轮之间歇着，或者根本没在找
    private(set) var searchingNow = false { didSet { if oldValue != searchingNow { changed() } } }
    /// 菜单里给不给「立即搜索」：正在找、而且已经落空过（或者还在等你认领）。头一轮正找着的时候不给，免得多一行
    var canSearchNow: Bool {
        enabled && session == nil && linkState == .searching && danglingSince == nil && (connectFailures >= 1 || needsClaim)
    }
    /// 手动搜索的那一轮，落空了也要写进日志（平时落空只记前三次和每二十次）
    private var logNextMiss = false
    /// 认领的那一颗暂时不连：上次连上去，序列号和认领时记下的对不上
    private(set) var boundOnHold = false
    /// 刚认领时的确认（序列号尾号、电量）：显示半小时，认错了还来得及换
    private(set) var claimNote: String? { didSet { if oldValue != claimNote { changed() } } }
    private var claimNoteUntil = Date.distantPast
    /// 连接不在、而录音豆上可能还录着一段 Mac 开始的收音：那次收音是什么时候开始的。
    /// 总开关关着、蓝牙关着、让给了手机时也算：放手时没能结束的收音，正要在这些时候让你知道
    var danglingSince: Date? {
        guard session == nil else { return nil }
        return lostSession?.session.startedAt ?? journal.openEntry?.startedAt
    }
    /// 认领的那一颗上有一次没走完结束流程的收音（换一颗、退出之前要提醒）
    var unfinishedSince: Date? { lostSession?.session.startedAt ?? journal.openEntry?.startedAt }

    var onChange: (() -> Void)?

    // MARK: 设置

    var enabled: Bool {
        didSet {
            guard oldValue != enabled else { return }
            UserDefaults.standard.set(enabled, forKey: Keys.enabled)
            enabled ? turnOn() : turnOff()
            changed()
        }
    }

    var keepWarm: KeepWarm {
        didSet {
            UserDefaults.standard.set(keepWarm.rawValue, forKey: Keys.keepWarm)
            changed()
        }
    }

    private(set) var sideKey: SideKeyBehavior {
        didSet { UserDefaults.standard.set(sideKey.rawValue, forKey: Keys.sideKey) }
    }

    /// 正在进行的这次临时收音，结束后保留录音（不删）。只在 Mac 收音期间有意义
    var keepCurrentRecording: Bool {
        get { mac?.keptByUser ?? false }
        set {
            guard mac != nil, mac?.keptByUser != newValue else { return }
            mac?.keptByUser = newValue
            Log.write(newValue ? "你选择了保留这次收音的录音" : "你取消了保留这次收音的录音")
            changed()
        }
    }

    private enum Keys {
        static let enabled = "enabled"
        static let keepWarm = "keepWarmSeconds"
        static let sideKey = "sideKeyBehavior"
        /// 侧键检查的结果是在哪一颗、哪个固件上测出来的（见 `DeviceTag`）
        static let sideKeyDevice = "sideKeyDevice"
        static let managesDefaultInput = "managesDefaultInput"
        /// 设成录音豆之前，系统默认的是哪个麦克风（UID）：录音豆够不着时换回它
        static let previousInput = "previousDefaultInputUID"
    }

    /// 录音豆麦克风一出现就设为系统默认麦克风；收起之前换回你原来用的那个。
    /// 只在它出现的那一刻设一次：之后你在系统里改成别的，就照你的来，直到它下次出现
    var managesDefaultInput: Bool {
        didSet {
            guard oldValue != managesDefaultInput else { return }
            UserDefaults.standard.set(managesDefaultInput, forKey: Keys.managesDefaultInput)
            Log.write(managesDefaultInput ? "打开：录音豆连着时设为系统默认麦克风" : "关闭：不再管系统默认麦克风")
            if managesDefaultInput {
                if micShown == true { claimDefaultInput(attempts: 20) }
            } else {
                pendingDefaultClaim = 0
                giveBackDefaultInput()
            }
            changed()
        }
    }

    /// 录音豆麦克风现在是不是系统默认麦克风
    var isDefaultInput: Bool {
        guard let mine = VirtualMic.device(uid: VirtualMic.micUID) else { return false }
        return VirtualMic.defaultInput == mine
    }

    // MARK: 内部状态

    private let ble = Link()
    private let wire = Wire()
    private let audio = AudioBridge()
    private let journalStore = JournalStore(url: AppSupport.journalURL)
    private let micListener = MicActivityListener()
    private var journal: Journal { journalStore.journal }

    private var session: D3200Session?
    /// 连接代数：每次连上或断开都加一。异步操作醒来先核对，对不上说明世界变了
    private var epoch = 0
    private var connectTask: Task<Void, Never>?
    private let deviceStore = DeviceStore(url: AppSupport.deviceURL, legacyURL: AppSupport.lastDeviceURL)
    /// 连上核对过、确认不是认领那一颗的：到这个时刻之前不再去连（键见 `DeviceChooser.rejectionKey`）。
    /// 限时而不是一直记着：万一是读错了，过一阵还能再认
    private var rejectedUntil: [String: Date] = [:]
    /// 直连挂着的时候，扫描里看到认领的那一颗换了系统标识：改连这个
    private var movedTo: Discovered?
    /// 现在连着的这一颗是哪一颗、哪个固件（见 `DeviceTag`；侧键检查的结果跟着它走）
    private var deviceTag: String?
    /// 现在连着的这一颗的序列号
    private var connectedSerial: String?
    /// 这台录音豆要先交换密钥才肯给设备信息（第一次连上时试出来的）
    private var infoNeedsKeys = false
    /// 正在换一颗录音豆：这期间不连接、不发起任何操作
    private var switchingDevice = false
    /// 上一次写进日志的文件列表尾巴、不寻常的录音状态（没变就不重复写）
    private var loggedListTail: [UInt8]?
    private var loggedOddState: RecorderState?
    /// 上一次写进日志的「附近有哪些录音豆」（没变就不重复写）
    private var loggedNearby = ""
    /// 这一轮连接走到了哪一步、各用了多久（写日志用）
    private var connectSteps: [String] = []
    /// 上一轮连接循环（可能已取消、还没完全退出）：新一轮等它退出再开始，避免两轮同时操作蓝牙
    private var previousConnectTask: Task<Void, Never>?
    private var connectFailures = 0
    private var tickTimer: Timer?
    private var activityToken: NSObjectProtocol?
    private var gauge = SignalGauge()
    private var signalLogged = false
    /// 连续几次问录音豆状态没有回音
    private var stateCheckFailures = 0
    private var tickCount = 0
    /// 有一个设备操作正在进行（同一时间只做一件）
    private var busy = false
    private var asleep = false
    private var shuttingDown = false

    /// 自检（`--probe`）：不经过任何应用，直接做一次完整的临时收音
    private var probeSeconds: TimeInterval?
    private var probeUntil: Date?

    private var demand = false
    private var demandOffSince: Date?
    private var lastDemandAt = Date.distantPast

    private var mac: MacSession?
    private var stream: RealtimeStream?
    private var streamOpenedAt: Date?
    private var streamRecoveries = 0
    private var streamRefused = false
    private var expectingFileDone = false
    /// 收音中收到了没料到的「传输结束」：要问一下录音豆到底还在不在录
    private var recordingCheckDue = false
    /// 这次临时收音的开始命令是什么时候发的（系统运行时间；和帧序号倒推出的开始时刻对账用）
    private var macStartedUptime: TimeInterval?
    /// 这一路流按帧序号核对过「是不是我们开始的那一段」了
    private var originChecked = false
    /// 断线时正在进行的临时收音：很快连回来的话接着用
    private struct LostSession {
        var session: MacSession
        var at: Date
        var startedUptime: TimeInterval?
        /// 断线前按帧序号倒推出的录音开始时刻
        var origin: TimeInterval?
        /// 断线时如果正在待命倒计时：原来的期限（连回后接着数，不重新计）
        var coolUntil: Date?
        /// 是哪一颗录音豆上的
        var serial: String?
    }

    private var lostSession: LostSession?
    /// 连接刚建立、握手还没做完时到的录音事件：先记着，握手完由 `adopt` 一起判断
    private var early = EarlyEvents()
    /// 断线前按帧序号倒推出的录音开始时刻：连回后拿它和新一路流对，看录着的还是不是同一段
    private var originBeforeGap: TimeInterval?
    /// 短暂断线后接着用的收音，还没能用帧序号核对「录着的还是我们那一段」
    private var resumeUnverified = false
    /// 连回之后给帧序号核对留的时间：这之前先不收尾（收尾时要是还没核对过，就只能问你了）
    private var resumeGraceUntil = Date.distantPast
    /// 这次收音不等待命时间，没有应用在用就马上结束（侧键检查用完之后）
    private var endSessionSoon = false
    /// 最近一次结束命令，等到了它自己的回包（而不是别的录音控制帧）
    private var stopAckSeen = false
    /// 准备开始收音、正在问录音豆状态的那一会儿（还没发开始命令），录音豆报来了录音动作
    private var startRace: (what: String, fileId: UInt32?)?
    /// 暂停着没收尾的那一段，已经靠断开重连让它自己收尾试过几次
    private var pausedReconnects = 0
    /// 你点了「结束录音并删除」的文件：删不成要告诉你
    private var askedToDelete: Set<UInt32> = []
    /// 「说不清归属的录音」下一次拿文件列表再核对的时刻
    private var orphanRecheckAt = Date.distantFuture
    private var userFileId: UInt32?
    private var listenIdleSince: Date?
    /// 主动断开重连之前「你的录音」的开始时间：连回来后接着显示
    private var carriedSince: Date?
    /// 刚出过状况：这个时刻之前不再自动发起收音
    private var macStartNotBefore = Date.distantPast
    /// 连续几次收音没有收到声音
    private var startFailures = 0
    /// 开实时流 / 旁听失败后的退避
    private var retryNotBefore = Date.distantPast
    /// 这个时刻之前发起的收音只停不删（刚有人动过侧键）
    private var cautiousUntil = Date.distantPast
    /// 刚由 Mac 结束、等着删除的临时收音：这期间录音豆有任何异动，就不删了
    private var recentStop: (fileId: UInt32, at: Date)?
    private var deleteNotBefore = Date.distantPast
    /// 结束收音之后，录音豆还在补发没传完的声音（信号弱时实时流会落后，结束后要发完才算收尾）。
    /// 发完之前那个文件删不掉（回包说成功，文件却还在），也不能开下一次收音：收到的会是上一段的尾巴，
    /// 还会被当成新文件的内容去解密。值是开始等的时刻
    private var draining: Date?
    /// 下一次核对「录音豆到底在不在录」
    private var stateCheckAt = Date.distantFuture
    /// 你对「说不清归属的录音」的决定，等空下来执行
    private var orphanDecision: OrphanChoice?

    private var knownFiles: [RecordingFile] = []
    private var haveFileList = false
    private var needsFileRefresh = false
    /// 录音刚结束时列表可能还没更新，过一会儿再补读一次
    private var fileRefreshAt = Date.distantFuture
    /// 判定可删、等着删的临时收音
    private var pendingDeletes: [UInt32] = []

    private var yieldProbeAttempt = 0
    private var yieldedFor: Set<UInt32> = []
    private var userFileIds: [UInt32] = []
    private var nextProbeAt = Date.distantFuture
    /// 连接不在、但仍然让麦克风留在系统里到什么时候（短暂断线、正在连回来）
    private var reachableUntil: Date?

    init() {
        let defaults = UserDefaults.standard
        enabled = defaults.object(forKey: Keys.enabled) == nil ? true : defaults.bool(forKey: Keys.enabled)
        keepWarm = KeepWarm(rawValue: defaults.integer(forKey: Keys.keepWarm)) ?? .off
        sideKey = SideKeyBehavior(rawValue: defaults.string(forKey: Keys.sideKey) ?? "") ?? .unknown
        managesDefaultInput = defaults.object(forKey: Keys.managesDefaultInput) == nil ? true : defaults.bool(forKey: Keys.managesDefaultInput)
    }

    private func changed() { onChange?() }

    /// 自检：连上录音豆后，当作有应用用了 `seconds` 秒麦克风，走一遍完整的临时收音
    /// （开始 → 收声音 → 结束 → 核对 → 删除），每一步都写进日志。没装麦克风驱动也能做，声音解码后直接丢弃。
    /// 用 `BeanMic --probe [秒数]` 启动；排查「录音豆固件换了之后还能不能用」时用。
    func probe(seconds: TimeInterval) {
        probeSeconds = seconds
    }

    private struct EarlyEvents {
        /// 这期间录音豆通知新开始的录音
        var newFile: UInt32?
        /// 这期间不是我们引起的录音控制通知
        var pushes: [RecordVerb] = []
    }

    /// 一次设备操作拿着的「票」：记下发起时的连接，醒来后用它核对连接有没有变
    private struct Ticket {
        let s: D3200Session
        let epoch: Int
    }

    private func ticket() -> Ticket? {
        session.map { Ticket(s: $0, epoch: epoch) }
    }

    private func alive(_ t: Ticket) -> Bool {
        epoch == t.epoch && session === t.s
    }

    /// 发录音控制命令之前登记，好把它的回包和侧键事件分开
    private func willSend(_ verb: RecordVerb) {
        ble.sync { wire.classifier.willSend(verb, at: Date()) }
    }

    // MARK: 启动与关闭

    func start() {
        refreshDriverStatus()
        if let backup = journalStore.unreadableBackup {
            // 读不懂不等于没有记录：留底、说一声。之前没收尾的临时收音认不出来了，遇到正在录的只能当作你的
            Log.write("记录文件读不懂，已改名留在 \(backup.lastPathComponent)，重新开始记")
        }
        let wire = self.wire
        ble.sync {
            ble.logHandler = { Log.write("蓝牙：\($0)") }
            ble.onDisconnect = { [weak self] in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.linkLost(reason: "连接断开") } }
            }
            ble.onEvent = { [weak self] packet in
                guard let event = wire.interpret(packet) else { return }
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.handle(event) } }
            }
        }
        micListener.onChange = { [weak self] in
            MainActor.assumeIsolated { self?.tick() }
        }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer

        if enabled { turnOn() } else { linkState = .off }
    }

    private func turnOn() {
        guard !shuttingDown else { return }
        Log.write("打开：用作 Mac 麦克风")
        linkState = .searching
        startConnectLoop(after: 0)
    }

    private func turnOff() {
        Log.write("关闭：不再连接录音豆")
        Task { @MainActor in
            await self.releaseBean(reason: "总开关关闭")
            if !self.enabled { self.linkState = .off }
        }
    }

    /// 退出应用前调用：把自己开的临时收音收尾，放开蓝牙，收起麦克风
    func shutdown() async {
        shuttingDown = true
        await releaseBean(reason: "退出")
        tickTimer?.invalidate()
        tickTimer = nil
        giveBackDefaultInput()
        VirtualMic.setVisible(false)
    }

    func prepareForSleep() async {
        guard enabled, !asleep else { return }
        asleep = true
        await releaseBean(reason: "电脑睡眠")
    }

    func didWake() {
        guard asleep else { return }
        asleep = false
        guard enabled, !shuttingDown else { return }
        Log.write("电脑唤醒，重新连接录音豆")
        linkState = .searching
        startConnectLoop(after: 1)
    }

    /// 干净地放开录音豆：自己开的临时收音停掉并删除；你的录音不碰（断开连接不影响它继续录）
    private func releaseBean(reason: String) async {
        // 侧键检查做到一半：中止。它发起的那次收音照下面的流程由 Mac 结束，只停不删
        abortSideKeyCheck(reason)
        connectTask?.cancel()
        connectTask = nil
        // 等正在进行的操作做完（最多 4 秒）
        var waited = 0.0
        while busy, waited < 4 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            waited += 0.1
        }
        if !busy, let t = ticket() {
            busy = true
            if mac != nil { await endMacSession(t, reason: reason) }
            await flushDeletes(t)
            busy = false
        }
        dropLink()
        updateMicVisibility()
    }

    /// 主动断开（不触发「连接断开」的处理）
    private func dropLink() {
        epoch += 1
        connectTask?.cancel()
        connectTask = nil
        closeStream()
        audio.stop()
        if mac != nil {
            // 没能收尾就断开了：这段录音不再当作 Mac 的（记录留着，下次连上再判断）
            Log.write("临时收音没来得及收尾就断开了，录音留在设备上")
            mac = nil
        }
        lostSession = nil
        session = nil
        connectedSerial = nil
        clearSideKeyTest(reason: "连接断开了")
        ble.dropConnection()
        // 这条连接上发过、还没等到回包的命令不作数了：新连接上的帧不能拿去和它们对账
        ble.sync { wire.classifier.reset() }
        resetActivity()
    }

    private func resetActivity() {
        activity = .idle
        activitySince = nil
        userFileId = nil
        listenIdleSince = nil
        streamRefused = false
        expectingFileDone = false
        orphanDecision = nil
        recentStop = nil
        pendingDeletes = []
        needsFileRefresh = false
        fileRefreshAt = .distantFuture
        stateCheckAt = .distantFuture
        haveFileList = false
        draining = nil
        recordingCheckDue = false
        originChecked = false
        macStartedUptime = nil
        originBeforeGap = nil
        resumeUnverified = false
        resumeGraceUntil = .distantPast
        endSessionSoon = false
        stopAckSeen = false
        recorderPaused = false
        orphanRecheckAt = .distantFuture
    }

    // MARK: 连接

    private func startConnectLoop(after delay: TimeInterval) {
        guard connectTask == nil, enabled, !asleep, !shuttingDown, !switchingDevice, session == nil else { return }
        let previous = previousConnectTask
        let task = Task { @MainActor [weak self] in
            await previous?.value
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            var backoff = 2.0
            while let self, !Task.isCancelled, self.enabled, !self.asleep, self.session == nil {
                do {
                    let asked = Date()
                    try await self.ble.waitPoweredOn()
                    let waited = Date().timeIntervalSince(asked)
                    if waited > 1 { Log.write(String(format: "系统蓝牙过了 %.1f 秒才就绪", waited)) }
                    self.searchingNow = true
                    try await self.connectOnce()
                    self.searchingNow = false
                    break
                } catch {
                    self.searchingNow = false
                    if Task.isCancelled { break }
                    self.connectFailed(error)
                    if self.linkState == .yielded { break } // 让出期间只探一次，不反复重试
                    try? await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000))
                    // 录音豆不在身边时放慢，别一直扫描
                    backoff = min(backoff * 1.6, self.connectFailures > 8 ? 30 : 12)
                }
            }
            if let self, !Task.isCancelled { self.connectTask = nil }
        }
        connectTask = task
        previousConnectTask = task
    }

    /// 还没认领录音豆：附近的候选已经列在菜单里，等你选
    private struct AwaitingClaim: Error {}
    /// 连上的不是认领的那一颗：已经断开
    private struct NotMine: Error {}
    /// 连上了，但读不出像样的序列号，认不了是不是认领的那一颗：已经断开，稍后再试
    private struct Unverified: Error, CustomStringConvertible {
        var description: String { "读不到序列号，没法确认是不是你的那一颗" }
    }

    private func connectFailed(_ error: Error) {
        if error is AwaitingClaim || error is NotMine {
            // 不算「没连上」：一个在等你确认，一个是本来就不该连
            if linkState != .yielded { linkState = .searching }
            return
        }
        connectFailures += 1
        if connectFailures == 3 { changed() } // 界面上开始提示「没找到你的那一颗」
        if connectFailures <= 3 || connectFailures % 20 == 0 || logNextMiss {
            logNextMiss = false
            let steps = connectSteps.isEmpty ? "" : "（\(connectSteps.joined(separator: "，"))）"
            Log.write("没连上录音豆（第 \(connectFailures) 次）：\(error)\(steps)")
        }
        if linkState == .yielded {
            // 让出期间探不到：多半手机正连着，或者录音豆不在身边
            scheduleNextProbe()
        } else if case let LinkError.bluetooth(message) = error {
            linkState = .bluetoothUnavailable(message)
        } else {
            linkState = .searching
        }
    }

    /// 连接录音豆，最多等 `seconds` 秒；超时和任务被取消时都立刻放手。
    /// 协议库自带的超时取消不掉，靠它的话关掉开关、睡眠、点「重新连接」之后都得干等到超时，下一轮才开始。
    private func connect(_ p: CBPeripheral, within seconds: TimeInterval) async throws {
        let ble = self.ble
        for attempt in 1 ... 2 {
            // 已经被取消的任务不会再触发下面的取消回调，先看一眼
            if Task.isCancelled { throw CancellationError() }
            let began = Date()
            let deadline = Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                // 已经连上、只差发现服务和打开通知（一两秒的事）：让它做完，别在最后一步掐掉
                if !Task.isCancelled, ble.sync({ p.state == .connected }) {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                }
                if !Task.isCancelled { ble.abortConnect() }
            }
            defer { deadline.cancel() }
            do {
                try await withTaskCancellationHandler {
                    try await ble.connect(p, timeout: nil, scanAssist: true)
                } onCancel: {
                    ble.abortConnect()
                }
                return
            } catch LinkError.disconnected where !Task.isCancelled {
                let spent = Date().timeIntervalSince(began)
                if spent >= seconds - 0.1 { throw LinkError.timeout("连接") }
                // 刚开始连就收到「断开」：那是上一次被叫停的连接迟到的回调，不是这一次的，再连一次
                if spent < 0.5, attempt == 1 { continue }
                throw LinkError.disconnected
            }
        }
    }

    private func connectOnce() async throws {
        let probing = linkState == .yielded
        if !probing { linkState = .searching }
        connectSteps = []
        ble.resetHeard()
        // 握手期间记下的录音事件只算这一次连接的：上一条连接迟到的事件不带进来
        early = EarlyEvents()
        func stillWanted() throws {
            if Task.isCancelled || !enabled || asleep || shuttingDown || switchingDevice {
                ble.dropConnection()
                throw CancellationError()
            }
        }
        func took(_ since: Date) -> String { String(format: "%.1f 秒", Date().timeIntervalSince(since)) }

        let bound = deviceStore.device
        var target: CBPeripheral?
        /// 这一轮从广播里看到的它的地址
        var seenMac: String?
        let rejected = rejectedNow()
        /// 认领的那一颗自己正在「暂时不连」里（上次连上去，序列号对不上）
        let cooling = bound.map { DeviceChooser.isRejected(Sighting(uuid: $0.uuid ?? "", mac: $0.mac, rssi: -1, name: ""), rejected) } ?? false
        boundOnHold = cooling

        // 1. 系统里已经连着的（不广播也能直接拿到）：只认认领的那一颗
        if let bound, !cooling,
           let p = ble.retrieveConnected().first(where: { DeviceChooser.same($0.identifier.uuidString, bound.uuid) }) {
            target = p
            connectSteps.append("系统里已经连着")
        }

        // 2. 认准了的那一颗：按上次的系统标识挂着直连，同时开着扫描帮系统收它的广播。
        //    实测（信号 −90 dBm 上下）连得上的话 3–13 秒，比先扫描再连（扫 6 秒 + 连 6–13 秒）快；
        //    两次等满 30 秒的都没连上，所以 15 秒不成就换扫描那条路，不多等。
        //    系统标识会变（实测隔了一刻钟以上再连，多半已经换了）：扫描里一看到同一个广播地址
        //    挂在别的标识下，就放弃旧标识，直接连新的。
        if target == nil, let bound, bound.isFirm, !cooling, let saved = bound.uuid,
           let uuid = UUID(uuidString: saved), let p = ble.retrieve(uuid) {
            let began = Date()
            let ble = self.ble
            movedTo = nil
            ble.clearSightings()
            let watcher = Task { @MainActor [weak self] in
                // 没记过广播地址就认不出换了标识的它
                guard !(bound.mac ?? "").isEmpty else { return }
                // 太早叫停会被当成「上一次连接迟到的断开回调」而重连旧标识，稍等一下再看
                try? await Task.sleep(nanoseconds: 600_000_000)
                while !Task.isCancelled {
                    let seen = ble.sightings().filter(\.serviceMatch)
                    if let hit = DeviceChooser.find(bound, in: seen.map(\.sighting), rejected: rejected), hit.uuid != saved,
                       let found = seen.first(where: { $0.peripheral.identifier.uuidString == hit.uuid }) {
                        self?.movedTo = found
                        ble.abortConnect()
                        return
                    }
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
            }
            do {
                try await connect(p, within: 15)
                watcher.cancel()
                target = p
                connectSteps.append("直连 " + took(began))
            } catch {
                watcher.cancel()
                try stillWanted()
                if let moved = movedTo {
                    target = moved.peripheral
                    seenMac = moved.mac
                    connectSteps.append("它换了系统标识（\(took(began))后在扫描里看到），改连新的")
                } else {
                    connectSteps.append("直连 \(took(began))没连上")
                }
            }
            movedTo = nil
            if seenMac == nil, let target {
                seenMac = ble.sightings().first { $0.peripheral.identifier == target.identifier }?.mac
            }
        }
        try stillWanted()

        // 3. 扫描。认准了的：一看到它就停，不用扫满；别的录音豆一律不碰。
        //    还没认领的：把附近的列出来，等你在菜单里确认（只需一次）
        if target == nil {
            let found: [Discovered]
            if let bound, bound.isFirm {
                found = await ble.scan(upTo: 8) { $0.serviceMatch && DeviceChooser.find(bound, in: [$0.sighting], rejected: rejected) != nil }
            } else {
                found = await ble.scan(seconds: 6)
            }
            try stillWanted()
            let nearby = found.filter(\.serviceMatch)
            let sightings = nearby.map(\.sighting)
            if let bound, let hit = DeviceChooser.find(bound, in: sightings, rejected: rejected),
               let chosen = nearby.first(where: { $0.peripheral.identifier.uuidString == hit.uuid }) {
                connectSteps.append("扫描到 \(hit.label)（\(hit.hasSignal ? "信号 \(hit.rssi) dBm" : "信号读不到")）")
                target = chosen.peripheral
                seenMac = chosen.mac
                claimCandidates = []
                strangersNearby = 0
            } else if let bound, bound.isFirm {
                claimCandidates = []
                let others = DeviceChooser.candidates(sightings).count
                strangersNearby = others
                connectSteps.append(cooling ? "你的那一颗暂时不连（上次连上去，序列号对不上）"
                    : others > 0 ? "扫描没看到你的那一颗（附近另有 \(others) 颗录音豆，不碰）" : "扫描没看到")
                // 周围别的蓝牙设备听得到、唯独没有它：是它没在广播（多半正被手机连着）。一台都听不到：是这台 Mac 这边的事
                connectSteps.append("这一轮听到 \(ble.heardCount()) 台蓝牙设备的广播")
                throw LinkError.missing("录音豆")
            } else {
                let candidates = DeviceChooser.candidates(sightings, rejected: rejected)
                noteNearby(candidates)
                claimCandidates = candidates
                if candidates.isEmpty {
                    connectSteps.append("扫描没看到录音豆，这一轮听到 \(ble.heardCount()) 台蓝牙设备的广播")
                    throw LinkError.missing("录音豆")
                }
                throw AwaitingClaim()
            }
        }
        guard let peripheral = target, let bound else { throw LinkError.missing("录音豆") }

        if !ble.sync({ ble.isConnected }) {
            if linkState == .searching { linkState = .connecting }
            // 新连接上的帧从头对账：上一条连接留下的、没等到回包的命令不作数
            ble.sync { wire.classifier.reset() }
            let began = Date()
            do {
                try await connect(peripheral, within: 15)
            } catch {
                connectSteps.append("连接 \(took(began))没连上")
                throw error
            }
            connectSteps.append("连接 " + took(began))
        }
        try stillWanted()
        if linkState == .searching { linkState = .connecting }
        let linked = Date()
        _ = await ble.waitForWriteLimit(timeout: 2)

        let s = D3200Session(link: ble)
        let uuid = peripheral.identifier.uuidString
        if seenMac == nil { seenMac = ble.sightings().first { $0.peripheral.identifier == peripheral.identifier }?.mac }
        do {
            // 先认人，再办事。核对序列号之前只读设备信息（读不到就先交换一次密钥再读）：
            // 不发账号、不做绑定认证、不对时间、不读文件，更不发任何录音命令
            var keyed = false
            var first: BeanStatus?
            if !infoNeedsKeys { first = try? await readStatus(timeout: 2.5) }
            try stillWanted()
            if first == nil {
                try await s.exchangeKeys()
                keyed = true
                try stillWanted()
                first = try await readStatus()
                try stillWanted()
                if !infoNeedsKeys {
                    infoNeedsKeys = true
                    Log.write("这台录音豆要先交换密钥才肯给设备信息：以后先交换再读")
                }
            }
            guard let first else { throw LinkError.missing("设备信息") }
            let serial = first.info.serial
            guard DeviceChooser.plausibleSerial(serial) else {
                // 认不了人就不用它，也不拉黑：可能就是你的那一颗，只是这次没读好
                Log.write("读不到这颗录音豆的序列号（读到 \(serial.count) 个字符）：断开，稍后再试")
                throw Unverified()
            }
            if let why = DeviceChooser.mismatch(bound, serial: serial, uuid: uuid, mac: seenMac) {
                rejectedUntil[DeviceChooser.rejectionKey(uuid: uuid, mac: seenMac)] = Date().addingTimeInterval(30 * 60)
                Log.write("连上的不是认领的那一颗（\(why)），断开，不碰它；半小时内不再连它")
                throw NotMine()
            }

            // 认准了
            let name = peripheral.name.flatMap { $0.isEmpty ? nil : $0 }
            let hadSerial = !(bound.serial ?? "").isEmpty
            let sameIdentifier = DeviceChooser.same(bound.uuid, uuid)
            deviceStore.save(DeviceChooser.merged(bound, serial: serial, uuid: uuid, mac: seenMac, name: name))
            if !hadSerial, let label = boundLabel {
                Log.write("认准了这一颗录音豆：\(label)（序列号尾号 \(DeviceTag.tail(serial))），以后只连它")
                // 刚在菜单里点选的：把认得出它的几样说给你，认错了还来得及换
                let charge = first.info.micBattery.map { "，电量 \($0)%" } ?? ""
                claimNote = "已认领「\(label)」：序列号尾号 \(DeviceTag.tail(serial))\(charge)。认错了？按住 ⌥ 换一颗"
                claimNoteUntil = Date().addingTimeInterval(30 * 60)
            }
            // 留证：系统标识隔一阵就换，广播地址应当不变。两样都记个头尾，事后好对
            Log.write("这次连接：系统标识 \(uuid.prefix(8))…\(sameIdentifier ? "" : "（和上次记的不同）")，"
                + "广播地址尾号 \(DeviceChooser.macTail(seenMac) ?? "这一轮没看到")")
            if let name { deviceName = name }
            claimCandidates = []

            if !keyed {
                try await s.exchangeKeys()
                try stillWanted()
            }
            await s.authenticateIfConfigured()
            try stillWanted()
            noteAuthStatus(s)
            if s.authResult == .ok { try? await s.syncTime() }
            let files = try await listFiles(s)
            try stillWanted()
            // 上面几步花了一两秒：录音状态以最新的为准
            let status = (try? await readStatus(timeout: 3)) ?? first
            try stillWanted()
            connectSteps.append("握手 " + took(linked))
            Log.write("连接过程：" + connectSteps.joined(separator: "，"))
            adopt(s, status: status, files: files)
        } catch {
            // 没握上手：放掉连接，不算一次「掉线」
            if error is NotMine || error is Unverified {
                // 握手那一会儿记下的录音事件是另一颗（或没认出来的）录音豆的，不带到下一次
                early = EarlyEvents()
            } else {
                connectSteps.append("握手 \(took(linked))没完成")
            }
            ble.dropConnection()
            throw error
        }
    }

    /// 现在还在「暂时不连」里的（过期的顺手清掉）
    private func rejectedNow() -> Set<String> {
        let now = Date()
        rejectedUntil = rejectedUntil.filter { $0.value > now }
        return Set(rejectedUntil.keys)
    }

    /// 录音豆现在的状态：协议库解析出的设备信息，加上原始的录音状态字节
    private struct BeanStatus {
        let info: DeviceInfo
        let state: RecorderState
        /// 序列号之后的原始字节（写日志留证用）
        let tail: [UInt8]
    }

    /// 读一次设备信息。不用 `D3200Session.deviceInfo()`，是为了拿到原始的录音状态字节（见 `RecorderState`）
    private func readStatus(timeout: Double = 6) async throws -> BeanStatus {
        let packet = try await ble.request(Cmd.getDeviceInfo(), timeout: timeout, label: "设备信息") {
            $0.type == 0x01 && $0.id == 0x01
        }
        guard let info = DeviceInfo(frame: packet.raw) else { throw LinkError.missing("设备信息") }
        let state = RecorderState(deviceInfoFrame: packet.raw)
        switch state {
        case .paused, .other:
            // 留证：这两种取值我们的真机上还没见过
            if state != loggedOddState {
                loggedOddState = state
                Log.write("录音豆报告的录音状态：\(state.text)，设备信息尾部 \(DeviceInfoTail.forLog(Array(packet.raw.dropFirst(33))))")
            }
        default:
            loggedOddState = nil
        }
        return BeanStatus(info: info, state: state, tail: Array(packet.raw.dropFirst(33)))
    }

    /// 读文件列表。顺带把第一页回包里条目之后的尾巴记进日志（见 `FileListTail`：只留证，不拿它做决定）
    private func listFiles(_ s: D3200Session) async throws -> [RecordingFile] {
        let firstPage = ble.latch { Rx.isTransport($0) && $0.id == Rx.fileList }
        let files: [RecordingFile]
        do {
            files = try await s.listFiles()
        } catch {
            _ = await ble.value(of: firstPage, timeout: 0)
            throw error
        }
        if let page = await ble.value(of: firstPage, timeout: 0), page.type == 0x1B {
            let tail = FileListTail.bytes(payload: Array(page.payload))
            if tail != loggedListTail {
                loggedListTail = tail
                Log.write("文件列表尾部：\(tail.isEmpty ? "没有" : tail.hex)"
                    + (FileListTail.leadingId(tail).map { "（前 4 个字节读成数是 \($0)；参考实现说这是正在录的文件号，还没核对）" } ?? ""))
            }
        }
        return files
    }

    /// 还没认领时，把附近看到的录音豆记进日志（没变化就不重复记）
    private func noteNearby(_ candidates: [Sighting]) {
        // 只在看到的录音豆变了时记；信号强弱每次扫描都不一样，不算变化
        let key = candidates.map(\.label).joined(separator: "、")
        guard key != loggedNearby else { return }
        loggedNearby = key
        let summary = candidates.map { "\($0.label)（\($0.signalText)）" }.joined(separator: "、")
        Log.write(candidates.isEmpty ? "附近没有看到录音豆" : "还没有认领录音豆。附近有：\(summary)，等你在菜单里确认用哪一颗")
    }

    /// 你在菜单里确认了用哪一颗
    func claim(uuid: String) {
        guard needsClaim, let chosen = claimCandidates.first(where: { $0.uuid == uuid }) else { return }
        Log.write("你确认了用这一颗录音豆：\(chosen.label)")
        deviceStore.save(BoundDevice(serial: nil, mac: chosen.mac?.uppercased(), uuid: chosen.uuid,
                                     name: chosen.name.isEmpty ? nil : chosen.name))
        claimCandidates = []
        loggedNearby = ""
        rejectedUntil = [:]
        connectFailures = 0
        guard enabled, !asleep, !shuttingDown, !switchingDevice else { return }
        connectTask?.cancel()
        connectTask = nil
        linkState = .searching
        startConnectLoop(after: 0)
    }

    /// 换一颗录音豆：先把手上的事收尾、断开，再忘掉现在认领的这一颗。
    ///
    /// 它身上没做完的事不丢：临时收音的记录按它另存，换回来时还能接着收尾。
    /// 侧键检查的结果只对它有效，作废。
    func forgetDevice() async {
        guard !switchingDevice else { return }
        // 从这一刻起不连接、不发起任何操作，直到忘干净为止
        switchingDevice = true
        // 上一轮连接可能正做到一半：等它彻底退出。不然它会在我们忘掉之后，又把旧的那一颗连上、接着用
        connectTask?.cancel()
        connectTask = nil
        ble.abortConnect()
        await previousConnectTask?.value
        await releaseBean(reason: "换一颗录音豆")

        let parked = journalStore.switchDevice(to: nil).parked
        deviceStore.clear()
        sideKey = .unknown
        UserDefaults.standard.removeObject(forKey: Keys.sideKeyDevice)
        deviceTag = nil
        connectedSerial = nil
        lostSession = nil
        carriedSince = nil
        early = EarlyEvents()
        rejectedUntil = [:]
        claimCandidates = []
        claimNote = nil
        boundOnHold = false
        loggedNearby = ""
        connectFailures = 0
        strangersNearby = 0
        deviceName = "录音豆"
        firmware = nil
        battery = nil
        notice = nil
        knownFiles = []
        userFileIds = []
        pendingUserFiles = 0
        Log.write("已经忘掉之前认领的录音豆" + (parked ? "（它没做完的记录另存着，换回来时接着用）" : "")
            + "，等你在菜单里确认新的一颗")
        switchingDevice = false
        if enabled, !asleep, !shuttingDown {
            linkState = .searching
            startConnectLoop(after: 0)
        }
        changed()
    }

    private func noteAuthStatus(_ s: D3200Session) {
        guard case .loaded = s.authLoadStatus else { return }
        switch s.authResult {
        case .ok?: Log.write("绑定授权已通过")
        case nil: Log.write("绑定授权没有回包")
        case let other?: Log.write("绑定授权未通过：\(other)")
        }
    }

    /// 连上、认准了、握手成功
    private func adopt(_ s: D3200Session, status: BeanStatus, files: [RecordingFile]) {
        let info = status.info
        epoch += 1
        session = s
        connectFailures = 0
        strangersNearby = 0
        reachableUntil = nil
        streamRecoveries = 0
        stateCheckFailures = 0
        apply(info)
        linkState = .connected
        Log.write("已连接 \(deviceName)：固件 \(info.firmware)，电量 \(info.micBattery.map(String.init) ?? "?")%，"
            + "录音状态：\(status.state.text)，设备上 \(files.count) 个文件")
        noteDevice(serial: info.serial, firmware: info.firmware)

        let lost = lostSession
        lostSession = nil
        let since = carriedSince
        carriedSince = nil
        let seen = early
        early = EarlyEvents()
        let open = journal.openEntry
        let now = Date()

        switch status.state {
        case .recording, .paused:
            // 留证：正在录的文件在列表里长什么样（「没收尾的文件结束时间是 0」目前只有这一处来源）
            let listed = files.prefix(3).map { "\($0.id)（结束 \($0.endTime.map(String.init) ?? "无")，\(Int($0.durationSeconds)) 秒）" }
            Log.write("录音豆\(status.state == .paused ? "上有一段暂停着的录音" : "正在录音")。列表里最新的文件：\(listed.isEmpty ? "无" : listed.joined(separator: "、"))")
            recorderPaused = status.state == .paused

            if let started = seen.newFile {
                // 握手那一两秒里录音豆报了新录音：是刚刚按侧键开始的，和之前的收音无关
                if open != nil { journalStore.update { $0.abandonOpen() } }
                Log.write("录音豆刚开始了一段新录音（侧键）：Mac 不碰")
                activity = .userRecording(listening: false)
                activitySince = now
                userFileId = started
                stateCheckAt = now.addingTimeInterval(20)
            } else if status.state == .recording, let lost, let entry = open,
                      lost.serial == info.serial, lost.session.endedAt == nil,
                      lost.session.fileId != nil, lost.session.isClean, seen.pushes.isEmpty,
                      now.timeIntervalSince(lost.at) <= 20,
                      { if case .gone = Journal.standing(of: entry, files: files, now: now) { return false } else { return true } }() {
                // 只是短暂断线：录音还在，接着用。断线那一会儿发生了什么没法确认，所以这一段结束时只停不删；
                // 连回后还要用帧序号核对录着的是不是同一段（见 `checkOrigin`），核对之前不会由 Mac 结束它
                // （已经在收尾途中断线的不走这里：那一段连回后还在录，就请你决定）
                Log.write("短暂断线后连回，临时收音继续（这一段结束后保留，不删除）")
                mac = lost.session
                macStartedUptime = lost.startedUptime
                originBeforeGap = lost.origin
                originChecked = false
                resumeUnverified = true
                resumeGraceUntil = now.addingTimeInterval(6)
                // 断线前已经在待命倒计时的，接着原来的期限数
                if let until = lost.coolUntil, !demand { activity = .cooling(until: until) } else { activity = .streaming }
                activitySince = lost.session.startedAt
                stateCheckAt = now.addingTimeInterval(20)
            } else {
                enterForeignRecording(files: files, since: since, now: now)
            }

        case .idle:
            pausedReconnects = 0
            activity = .idle
            activitySince = nil
            stateCheckAt = now.addingTimeInterval(300)
            if open != nil {
                // 录音在我们不在的时候结束了，不是我们停的：保留
                Log.write("上次的临时收音不是由 Mac 结束的，录音保留在设备上")
                journalStore.update { $0.abandonOpen() }
            }
            if !seen.pushes.isEmpty || seen.newFile != nil {
                // 握手那一会儿有录音操作，现在又不在录：多半是一段很短的侧键录音，读一下列表
                needsFileRefresh = true
            }

        case .other, .unreadable:
            // 读不到、读不懂：没有「上次的收音已经结束」的证据，记录不动，过几秒再问
            activity = .idle
            activitySince = nil
            stateCheckAt = now.addingTimeInterval(5)
            Log.write("读不到录音豆的录音状态（\(status.state.text)）" + (open != nil ? "：上次没收尾的临时收音记录先留着" : ""))
        }
        setFiles(files)
        updateMicVisibility()
        pump()
    }

    /// 录音豆上有一段正在进行的录音（在录，或者暂停着没收尾），而它不是这次连接里看着 Mac 开始的。
    /// 记录里没有没收尾的收音：就是你的录音。有：用文件列表看还是不是那一段，说得清不是的归你，其余请你决定
    private func enterForeignRecording(files: [RecordingFile]?, since: Date?, now: Date = Date()) {
        listenIdleSince = nil
        userFileId = nil
        orphanDecision = nil
        stateCheckAt = now.addingTimeInterval(20)
        guard let open = journal.openEntry else {
            Log.write("这是你的录音（侧键）：Mac 不碰")
            activity = .userRecording(listening: false)
            activitySince = since
            return
        }
        if let files, case let .gone(why) = Journal.standing(of: open, files: files, now: now) {
            journalStore.update { $0.abandonOpen() }
            Log.write("这是你的录音（侧键）：Mac 不碰。上次没收尾的临时收音不是这一段（\(why)）")
            activity = .userRecording(listening: false)
            activitySince = since
        } else {
            Log.write("上次的临时收音（\(Self.clock(open.startedAt)) 开始）没有正常收尾，说不清现在这一段是不是它：等你决定")
            activity = .orphanRecording(listening: false)
            activitySince = open.startedAt
            orphanRecheckAt = now.addingTimeInterval(70)
        }
    }

    /// 写日志、给界面用的钟点
    static func clock(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm" : "M 月 d 日 HH:mm"
        return f.string(from: date)
    }

    /// 记录和侧键检查的结果都只对「这一颗、这个固件」有效
    private func noteDevice(serial: String, firmware: String) {
        connectedSerial = serial
        // 记录跟着录音豆走：手上这份要是另一颗的，另存起来，换回那一颗时接着用
        let moved = journalStore.switchDevice(to: serial)
        if moved.parked { Log.write("手上的记录是另一颗录音豆的：另存起来，换回那一颗时接着用") }
        if moved.restored { Log.write("取回了这一颗录音豆以前存下的记录") }
        if journalStore.lastWriteFailed { Log.write("记录文件没写成：这次运行里的临时收音，退出后就认不出来了") }

        deviceTag = DeviceTag.make(serial: serial, firmware: firmware)
        if sideKey != .unknown, UserDefaults.standard.string(forKey: Keys.sideKeyDevice) != deviceTag {
            Log.write("换了录音豆或固件：侧键检查的结果作废，需要重新做一次")
            sideKey = .unknown
        }
    }

    private func apply(_ info: DeviceInfo) {
        if let b = info.micBattery { battery = b }
        isCharging = info.micCharging
        if !info.firmware.isEmpty { firmware = info.firmware }
    }

    /// 更新文件列表，以及由它推出来的：等着删的临时收音、等手机同步的录音
    private func setFiles(_ files: [RecordingFile]) {
        knownFiles = files
        haveFileList = true
        needsFileRefresh = false
        let current = mac?.fileId
        var retry: [UInt32] = []
        var users: [UInt32] = []
        journalStore.update { journal in
            retry = journal.retryableDeletes(files: files, now: Date())
            // 正在进行的临时收音不算你的录音
            users = journal.userFiles(in: files).map(\.id).filter { $0 != current }
            journal.noteUserFiles(users, now: Date())
        }
        pendingDeletes = retry
        userFileIds = users
        pendingUserFiles = users.count
        reassessOrphan(files)
    }

    /// 「说不清归属的录音」：列表更新之后再看一次。证据确凿不是我们那一段的，就是你的录音，不用再问你
    private func reassessOrphan(_ files: [RecordingFile]) {
        guard case .orphanRecording = activity, let open = journal.openEntry,
              case let .gone(why) = Journal.standing(of: open, files: files, now: Date()) else { return }
        claimOrphanForUser("现在录着的不是上次没收尾的那段临时收音（\(why)）")
    }

    /// 「需处理」的那一段从现在起算你的录音：Mac 不停、不删，也不再问
    private func claimOrphanForUser(_ why: String) {
        guard case let .orphanRecording(listening) = activity else { return }
        journalStore.update { $0.abandonOpen() }
        Log.write("\(why)：这是你的录音，Mac 不碰")
        orphanDecision = nil
        orphanRecheckAt = .distantFuture
        activity = .userRecording(listening: listening)
    }

    /// 连接意外断开
    private func linkLost(reason: String) {
        guard session != nil else { return }
        Log.write("\(reason)，当前 \(activity)" + (signal.map { "，断开前信号 \($0) dBm" } ?? ""))
        epoch += 1
        session = nil
        // 侧键检查做到一半：中止。它发起的那次收音和别的收音一样，记在下面，连回后接着处理（只停不删）
        abortSideKeyCheck("连接断开了")
        // 这条连接上发过、还没等到回包的命令不作数了
        ble.sync { wire.classifier.reset() }
        let anchor = (stream != nil ? wire.origin()?.startedUptime : nil) ?? originBeforeGap
        closeStream()
        audio.stop()
        if var m = mac {
            // 临时收音进行中断线：录音豆那边可能还在录。很快连回来就接着用（结束时只停不删），
            // 否则等连回来再看：证据表明还是那一段的话请你决定，不是的话就归你
            m.linkGaps += 1
            var coolUntil: Date?
            if case let .cooling(until) = activity { coolUntil = until }
            lostSession = LostSession(session: m, at: Date(), startedUptime: macStartedUptime, origin: anchor,
                                      coolUntil: coolUntil, serial: connectedSerial)
            mac = nil
        }
        switch activity {
        case .userRecording, .orphanRecording: carriedSince = activitySince
        default: break
        }
        resetActivity()
        linkState = .searching
        reachableUntil = Date().addingTimeInterval(8)
        connectTask?.cancel()
        connectTask = nil
        startConnectLoop(after: 1)
        updateMicVisibility()
    }

    /// 连接假死（命令不回）或需要重置：自己断开重连
    private func forceReconnect(_ why: String) {
        Log.write("重新连接：\(why)")
        ble.dropConnection()
        linkLost(reason: why)
    }

    /// 菜单里的「立即搜索」：不等下一轮，现在就找一遍，之后几轮也找得勤一些
    func searchNow() {
        guard canSearchNow else { return }
        Log.write("手动搜索录音豆")
        logNextMiss = true
        reconnectNow()
    }

    func reconnectNow() {
        guard enabled else { return }
        if linkState == .yielded { returnFromYield(); return }
        if session != nil {
            if mac != nil {
                // 自己开的收音先停掉再断开：断开之后就停不了它了。手上有操作在做的，等它做完（最多 4 秒）
                Task { @MainActor in
                    var waited = 0.0
                    while self.busy, waited < 4 {
                        try? await Task.sleep(nanoseconds: 100_000_000)
                        waited += 0.1
                    }
                    guard self.session != nil else { return }
                    if self.mac != nil, !self.busy, let t = self.ticket() {
                        self.run {
                            await self.endMacSession(t, reason: "手动重新连接")
                            if self.alive(t) { self.forceReconnect("手动重新连接") }
                        }
                    } else {
                        // 收音已经结束了，或者一直在忙：照样重连（记录还开着的，连回后接着处理）
                        self.forceReconnect("手动重新连接")
                    }
                }
            } else {
                forceReconnect("手动重新连接")
            }
        } else {
            connectTask?.cancel()
            connectTask = nil
            ble.dropConnection() // 已经连上、正在握手的也放掉，不等它做完
            linkState = .searching
            startConnectLoop(after: 0)
        }
    }

    // MARK: 让给手机

    /// 现在能不能手动让给手机（供菜单用）
    var canYieldNow: Bool {
        linkState == .connected && activity == .idle && !demand && pendingUserFiles > 0 && !busy && !checkingSideKey
    }

    func yieldToPhoneNow() {
        guard canYieldNow, let t = ticket() else { return }
        journalStore.update { $0.restartYield(now: Date()) }
        run {
            await self.flushDeletes(t)
            guard self.alive(t), self.activity == .idle, !self.demand else { return }
            // 临时收音还没删掉就让出去，手机会把它也同步成一条录音。先不让，删掉之后会自动让
            guard self.pendingDeletes.isEmpty else {
                Log.write("还有临时收音没删掉，删掉之后再让给手机")
                return
            }
            self.beginYield(reason: "手动让给手机同步")
        }
    }

    func returnFromYield() {
        guard linkState == .yielded else { return }
        journalStore.update { $0.stopYielding() }
        leaveYield(reason: "结束让出，连回录音豆")
    }

    private func beginYield(reason: String) {
        Log.write("\(reason)：断开蓝牙，等手机飞书同步 \(pendingUserFiles) 条录音")
        // 还是同一批录音就接着之前的节奏探，别每次都从头
        let files = Set(userFileIds)
        if files != yieldedFor {
            yieldedFor = files
            yieldProbeAttempt = 0
        }
        dropLink()
        linkState = .yielded
        scheduleNextProbe()
        updateMicVisibility()
    }

    private func leaveYield(reason: String) {
        Log.write(reason)
        linkState = .searching
        reachableUntil = Date().addingTimeInterval(8)
        nextProbeAt = .distantFuture
        startConnectLoop(after: 0)
    }

    private func scheduleNextProbe() {
        nextProbeAt = Date().addingTimeInterval(Journal.probeDelay(attempt: yieldProbeAttempt))
        yieldProbeAttempt += 1
    }

    private func shouldYield(now: Date) -> Bool {
        // 刚用过麦克风就先不让：连着说几段话的间隙里断开，下一句要多等好几秒
        pendingUserFiles > 0 && pendingDeletes.isEmpty && journal.shouldYield(now: now)
            && now.timeIntervalSince(lastDemandAt) >= 60
    }

    // MARK: 每半秒一次

    private func tick() {
        guard !shuttingDown else { return }
        tickCount += 1
        if tickCount % 4 == 0 { refreshDriverLoaded() }
        refreshDemand()
        updateMicVisibility()
        keepResponsive(enabled && !asleep && (demand || activity != .idle || busy || checkingSideKey))
        noteLinkQuality()
        noteSignal()
        checkOrigin()
        watchSideKeyTest()
        if pendingDefaultClaim > 0 { claimDefaultInput() }
        if claimNote != nil, Date() >= claimNoteUntil { claimNote = nil }
        guard enabled, !asleep, !switchingDevice else { return }
        let now = Date()

        switch linkState {
        case .yielded:
            if demand {
                leaveYield(reason: "有应用要用麦克风，结束让出")
            } else if !journal.shouldYield(now: now) {
                leaveYield(reason: "让出时间到，连回录音豆")
            } else if now >= nextProbeAt, connectTask == nil {
                nextProbeAt = .distantFuture
                startConnectLoop(after: 0) // 连上之后由 pump 决定是留下还是继续让
            }
        case .connected:
            // 系统偶尔不通知断开（比如蓝牙被整个关掉）：自己看一眼连接还在不在
            if tickCount % 4 == 0, session != nil, !ble.sync({ ble.isConnected }) {
                linkLost(reason: "连接已经不在了")
                break
            }
            if tickCount % 6 == 0 { ble.refreshSignal() }
            if tickCount % 4 == 0 { watchStream(now: now) }
        case .searching, .connecting, .bluetoothUnavailable:
            if connectTask == nil { startConnectLoop(after: 0) }
        case .off:
            break
        }
        pump()
        if tickCount % 2 == 0, activity != .idle { changed() } // 时长 / 倒计时显示
    }

    /// 声音落后超过 1.2 秒算信号弱，回到 0.4 秒以内才算恢复
    private func noteLinkQuality() {
        guard stream != nil else {
            weakLink = false
            return
        }
        let lag = wire.lag().now
        if weakLink {
            if lag < 0.4 {
                weakLink = false
                Log.write("信号恢复，声音跟上了")
            }
        } else if lag > 1.2 {
            weakLink = true
            Log.write(String(format: "信号弱：送来的声音比说话晚了 %.1f 秒", lag))
        }
    }

    /// 读信号强度，判断录音豆是不是离得太远（见 `SignalGauge`）
    private func noteSignal() {
        guard linkState == .connected, session != nil else {
            if gauge.average != nil { gauge.reset() }
            signalLogged = false
            tooFar = false
            return
        }
        // 上一条连接留下的旧读数不算
        guard let reading = ble.signal(), Date().timeIntervalSince(reading.at) < 10,
              gauge.note(rssi: reading.rssi, at: reading.at), let level = signal else { return }
        if gauge.tooFar != tooFar {
            tooFar = gauge.tooFar
            signalLogged = true
            Log.write(tooFar ? "信号太弱（\(level) dBm）：录音豆离得太远，先不收音" : "信号回来了（\(level) dBm），可以收音了")
            updateMicVisibility()
            pump()
        } else if !signalLogged {
            signalLogged = true
            Log.write("信号 \(level) dBm")
        }
    }

    /// 用帧序号核对：录音豆现在录着的，是不是 Mac 发开始命令时才开始的那一段。
    ///
    /// 实时流里每一帧的序号是它在文件里的位置（一帧 20 毫秒），所以「现在 − 序号 × 20 毫秒」就是这段录音
    /// 开始的时刻：
    ///   · 推出来比我们发开始命令还早半秒以上，是确凿的「在我们之前就开始了」（推算只会偏晚；
    ///     12-26 真机上 Mac 自己开始的那次推出来是命令后 0.4 秒）。多半是你在开始命令前一刻按了侧键，
    ///     它的新文件通知又刚好排在回包后面。有文件号的交还给你；没有的说不清是谁的，请你决定。
    ///   · 断过线的收音，推出来比断线前晚了一大截：断线那一会儿录音豆开始了另一段。也交还给你。
    private func checkOrigin() {
        guard !originChecked, stream != nil, var m = mac, m.isClean, let sent = macStartedUptime,
              let origin = wire.origin(), origin.age >= 1 else { return }
        switch activity {
        case .streaming, .cooling: break
        default: return
        }
        // 录音比开始命令晚多少秒开始；负数就是更早
        let offset = origin.startedUptime - sent
        if offset < -0.5 {
            originChecked = true
            resumeUnverified = false
            Log.write(String(format: "第一帧序号 %d：这段录音在 Mac 发出开始命令之前 %.1f 秒就开始了", origin.firstSeq, -offset))
            if m.fileId != nil {
                m.foreign.append("这段录音在 Mac 发出开始命令之前就已经在进行")
                mac = m
            } else {
                // 没有新文件通知、内容又比这次收音长：是接着一个已经开着的文件往下录的。
                // 那个文件是谁的说不清：不由 Mac 结束，也不算你的，请你决定
                parkAsOrphan(m, why: "这段录音比开始命令还早、又没有新文件通知")
            }
            pump()
            return
        }
        guard m.linkGaps > 0 else {
            originChecked = true
            Log.write(String(format: "第一帧序号 %d，推算录音在发出开始命令后 %.1f 秒开始", origin.firstSeq, offset))
            return
        }
        // 断过线的：等头 3 秒看全再下结论，免得开头卡一下被当成「晚了一截」
        guard origin.age >= 3 else { return }
        originChecked = true
        let before = originBeforeGap.map { $0 - sent }
        // 断线前量到过就和它比；没量到（断线前一帧都没收到）就按「开始命令后一秒左右」算
        let drift = offset - (before ?? 1)
        if drift > 2.5 {
            Log.write(String(format: "连回后第一帧序号 %d：现在录着的这一段比 Mac 开始的那段晚了 %.1f 秒才开始", origin.firstSeq, drift))
            m.foreign.append("断线期间录音豆开始了另一段录音")
            mac = m
            pump()
        } else {
            resumeUnverified = false
            Log.write(String(format: "连回后第一帧序号 %d，和断线前是同一段录音（相差 %.1f 秒）", origin.firstSeq, drift))
        }
    }

    /// 有事在办（有应用在用麦克风、正在收音或收尾）时不让系统给应用降速：
    /// 菜单栏应用没有窗口，闲着的时候系统会拖慢它的定时器；平时无所谓，收音时不行
    private func keepResponsive(_ on: Bool) {
        if on, activityToken == nil {
            activityToken = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "录音豆正在当麦克风用")
        } else if !on, let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
    }

    /// `immediate`：没人用了就立刻算数，不等那 1.5 秒（侧键检查用完之后，不能让这点余量又发起一次收音）
    private func refreshDemand(immediate: Bool = false) {
        let device = VirtualMic.device(uid: VirtualMic.micUID)
        micListener.attach(to: device)
        var wanted = false
        var users: [MicUser] = []
        if let device, VirtualMic.isRunningSomewhere(device) {
            (wanted, users) = MicDemandFilter.demand(users: VirtualMic.inputUsers(of: device), runningSomewhere: true)
        }
        // 自检会真的让录音豆录一段：等读到信号强度再说，离得太远就不做
        if let seconds = probeSeconds, linkState == .connected, activity == .idle, !busy, let level = signal {
            probeSeconds = nil
            if tooFar || level <= Int(SignalGauge.farBelow) {
                Log.write("自检：录音豆离得太远（信号 \(level) dBm），这次不做。把它放到电脑旁边再试")
            } else {
                probeUntil = Date().addingTimeInterval(seconds)
                Log.write("自检：当作有应用使用麦克风 \(Int(seconds)) 秒（信号 \(level) dBm）")
            }
        }
        if let until = probeUntil {
            if Date() < until {
                wanted = true
                users = [MicUser(pid: 0, bundleID: "", name: "自检")]
            } else {
                probeUntil = nil
            }
        }
        // 侧键检查：替应用要一次麦克风，平时的逻辑就会发起一次临时收音。只要那一次，它结束了就不再要
        if let test = sideKeyTest, test.wantsMic,
           test.sessionStartedAt == nil || (mac != nil && mac?.startedAt == test.sessionStartedAt) {
            wanted = true
            if users.isEmpty { users = [MicUser(pid: 0, bundleID: "", name: "侧键检查")] }
        }
        micUsers = users
        if wanted {
            demandOffSince = nil
            lastDemandAt = Date()
            if !demand {
                demand = true
                Log.write("麦克风被使用：\(users.map(\.name).joined(separator: "、"))")
            }
        } else if demand {
            // 应用常常关了马上又开：持续 1.5 秒没人用才算结束
            if immediate || demandOffSince.map({ Date().timeIntervalSince($0) >= 1.5 }) ?? false {
                demand = false
                demandOffSince = nil
                Log.write("没有应用在用麦克风了")
            } else if demandOffSince == nil {
                demandOffSince = Date()
            }
        }
    }

    /// 麦克风只在录音豆够得着的时候出现在系统里；够不着就收起来，应用会自动改用电脑自己的麦克风
    private func updateMicVisibility() {
        let visible: Bool
        if !enabled || shuttingDown || asleep {
            visible = false
        } else {
            switch linkState {
            // 离得太远和够不着一样对待：收起来，让应用改用电脑自己的麦克风。正在收音、旁听的不打断
            case .connected: visible = !tooFar || stream != nil || activity.isMacSession
            case .yielded: visible = true
            case .searching, .connecting: visible = reachableUntil.map { Date() < $0 } ?? false
            case .off, .bluetoothUnavailable: visible = false
            }
        }
        if let current = VirtualMic.isVisible, current != visible {
            // 收起之前先把系统默认换回你原来的麦克风，免得系统随手挑一个
            if !visible { giveBackDefaultInput() }
            if VirtualMic.setVisible(visible) {
                Log.write(visible ? "「\(VirtualMic.displayName)」出现在系统里" : "「\(VirtualMic.displayName)」从系统里收起")
            }
        }
        // 刚出现（包括启动时它已经在系统里）：设为系统默认。设备要过一会儿才查得到，`tick` 里接着试
        let shown = VirtualMic.isVisible ?? false
        if shown != micShown {
            micShown = shown
            if shown, managesDefaultInput { claimDefaultInput(attempts: 20) } else if !shown { pendingDefaultClaim = 0 }
        }
    }

    /// 录音豆麦克风现在是不是显示在系统里（上一次看到的）
    private var micShown: Bool?
    /// 还要再试几次把它设为系统默认（每半秒一次）
    private var pendingDefaultClaim = 0

    /// 把录音豆麦克风设为系统默认麦克风，记下原来那个
    private func claimDefaultInput(attempts: Int? = nil) {
        if let attempts { pendingDefaultClaim = attempts }
        guard managesDefaultInput, pendingDefaultClaim > 0 else { return }
        pendingDefaultClaim -= 1
        guard let mine = VirtualMic.device(uid: VirtualMic.micUID) else {
            if pendingDefaultClaim == 0 { Log.write("「\(VirtualMic.displayName)」还查不到，没能设为系统默认麦克风") }
            return
        }
        let current = VirtualMic.defaultInput
        if current == mine {
            pendingDefaultClaim = 0
            return
        }
        if let current, let uid = VirtualMic.uid(of: current) {
            UserDefaults.standard.set(uid, forKey: Keys.previousInput)
        }
        let before = current.map(VirtualMic.name(of:)) ?? "没有"
        if VirtualMic.setDefaultInput(mine) {
            pendingDefaultClaim = 0
            Log.write("已把「\(VirtualMic.displayName)」设为系统默认麦克风（原来是「\(before)」）")
            changed()
        } else if pendingDefaultClaim == 0 {
            Log.write("没能把「\(VirtualMic.displayName)」设为系统默认麦克风")
        }
    }

    /// 系统默认麦克风是录音豆的话，换回原来那个（它还在的话；不在了就交给系统挑）
    private func giveBackDefaultInput() {
        guard let mine = VirtualMic.device(uid: VirtualMic.micUID), VirtualMic.defaultInput == mine else { return }
        guard let uid = UserDefaults.standard.string(forKey: Keys.previousInput),
              let previous = VirtualMic.device(uid: uid), previous != mine else { return }
        if VirtualMic.setDefaultInput(previous) {
            Log.write("系统默认麦克风换回「\(VirtualMic.name(of: previous))」")
        }
    }

    func refreshDriverStatus() {
        driverStatus = DriverInstaller.status
    }

    private func refreshDriverLoaded() {
        // 完整的状态判断要读文件，只在必要时做；平时只看驱动有没有被系统加载
        let loaded = VirtualMic.isLoaded
        if loaded != (driverStatus == .ready) { refreshDriverStatus() }
    }

    // MARK: 决定下一步做什么

    private func run(_ operation: @escaping @MainActor () async -> Void) {
        guard !busy else { return }
        busy = true
        Task { @MainActor in
            await operation()
            self.busy = false
            self.pump()
        }
    }

    private func pump() {
        guard !busy, enabled, !asleep, !shuttingDown, !switchingDevice else { return }
        guard linkState == .connected, let t = ticket() else { return }
        let now = Date()

        switch activity {
        case .idle:
            // 有应用等着用就少等一会儿
            guard drained(now: now, patience: demand ? 6 : 20) else { return }
            if demand, !tooFar {
                // 侧键检查只发起一次收音：它那一次开过之后，到检查做完之前都不再发起新的
                if let test = sideKeyTest, test.sessionStartedAt != nil || !test.wantsMic { return }
                guard now >= macStartNotBefore, VirtualMic.isLoaded || probeUntil != nil || sideKeyTest != nil else { return }
                run { await self.startMacSession(t) }
            } else if needsFileRefresh || now >= fileRefreshAt {
                run { await self.refreshFiles(t) }
            } else if let id = pendingDeletes.first, now >= deleteNotBefore {
                run { await self.deleteTemp(t, id: id) }
            } else if now >= stateCheckAt {
                run { await self.checkState(t) }
            } else if sideKeyTest == nil, shouldYield(now: now) {
                beginYield(reason: "录音豆上有你的新录音")
            }

        case .starting, .stopping:
            break

        case .streaming, .cooling:
            guard let m = mac else {
                activity = .idle
                activitySince = nil
                return
            }
            if !m.isClean {
                handOff()
                pump()
                return
            }
            if recordingCheckDue {
                recordingCheckDue = false
                run { await self.confirmRecording(t) }
                return
            }
            if streamRefused {
                run { await self.endMacSession(t, reason: "录音豆拒绝了实时收音") }
                return
            }
            if endSessionSoon {
                endSessionSoon = false
                if !demand {
                    run { await self.endMacSession(t, reason: "侧键检查用完了") }
                    return
                }
            }
            // 断线连回后还没能用帧序号核对的：先把实时流接上、给它几秒核对，再谈收尾
            // （没核对过就收尾的话，结束前只能靠文件列表判断，多半要来问你）
            let verifying = resumeUnverified && now < resumeGraceUntil
            if case let .cooling(until) = activity {
                if demand {
                    activity = .streaming
                } else if verifying {
                    // 等核对
                } else if now >= until {
                    run { await self.endMacSession(t, reason: "没有应用在用了") }
                    return
                } else if weakLink || tooFar {
                    // 待命中信号变弱，多半是人带着录音豆走开了：趁还连着赶紧收尾。
                    // 等断了线就停不掉了，录音豆会自己一直录到你回来
                    run { await self.endMacSession(t, reason: "待命中信号变弱，提前结束") }
                    return
                }
            } else if !demand {
                activity = .cooling(until: now.addingTimeInterval(keepWarm.seconds))
            } else if weakLink, tooFar {
                // 还有应用在用，但声音已经断断续续、越拖越晚，连接也快撑不住了：
                // 趁还连着把自己开的这段录音停掉。之后麦克风会收起来，应用改用电脑自己的麦克风
                run { await self.endMacSession(t, reason: "信号太弱，趁还连着先结束收音") }
                return
            }
            if stream == nil, now >= retryNotBefore { reopenStream(t) }

        case let .userRecording(listening), let .orphanRecording(listening):
            if case .orphanRecording = activity, let choice = orphanDecision {
                orphanDecision = nil
                run { await self.finishOrphan(t, choice: choice) }
            } else if case .orphanRecording = activity, now >= orphanRecheckAt {
                // 刚开始的录音大约一分钟后才出现在列表里：到时候再看一次，能分清就不用问你了
                orphanRecheckAt = now.addingTimeInterval(70)
                run { await self.refreshFiles(t) }
            } else if demand, !listening, !recorderPaused {
                listenIdleSince = nil
                // 上一路流还没收尾时不能请求新的：收到的会是上一段的尾巴
                if now >= retryNotBefore, drained(now: now, patience: 20) { startListening(t) }
            } else if !demand, listening, sideKeyTest == nil {
                // 旁听过之后录音豆会一直往外发音频，只有断开才停。没人用满一分钟就断开重连一次
                // （侧键检查做着的时候不断：断开会把检查中止掉）
                if let since = listenIdleSince {
                    if now.timeIntervalSince(since) >= 60 { relinkAfterListening() }
                } else {
                    listenIdleSince = now
                }
            } else {
                listenIdleSince = nil
                // 没在旁听时收不到声音，定时问一下录音豆还在不在录，免得漏掉结束通知后一直卡在这里
                if !listening, now >= stateCheckAt { run { await self.checkState(t) } }
            }
        }
    }

    /// 上一路实时流收尾了没有：录音豆把落后的声音补发完、发过「传输结束」了。
    /// 没收尾之前不能请求新的实时流（收到的会是上一段的尾巴，还会按新文件的密钥去解），那个文件也删不掉。
    /// 以收到「传输结束」为准（`handle` 里清）；万一没收到，没人收的分片停了 4 秒也算。
    /// 等过了 `patience` 秒还在发，就断开重连：那是唯一能让它停下的办法。返回 false 时调用方什么都别做
    private func drained(now: Date, patience: TimeInterval) -> Bool {
        guard let since = draining else { return true }
        let waited = now.timeIntervalSince(since)
        let quiet = ble.straySliceAge(now: now).age.map { $0 >= 4 } ?? true
        if waited >= 1.5, quiet {
            draining = nil
            Log.write(String(format: "上一段声音传完了（等了 %.1f 秒，没有等到结束通知）", waited))
            return true
        }
        if waited > patience { forceReconnect("上一段声音迟迟没有传完，断开让录音豆停下") }
        return false
    }

    /// 收音中收到了没料到的「传输结束」：问一下录音豆，录音到底还在不在
    private func confirmRecording(_ t: Ticket) async {
        guard let status = try? await readStatus() else {
            // 问不到：声音要是真断了，3.5 秒后的断流检查会接手
            return
        }
        guard alive(t), mac != nil else { return }
        apply(status.info)
        switch status.state {
        case .idle:
            mac?.foreign.append("录音已经被结束（不是 Mac 结束的）")
            mac?.deviceStopped = true
        case .paused:
            mac?.foreign.append("录音被暂停了（不是 Mac 暂停的）")
            mac?.deviceStopped = true
        case .recording:
            Log.write("录音还在继续，只是一路传输收尾了")
        case .other, .unreadable:
            break
        }
    }

    // MARK: 录音豆发来的事件

    private func handle(_ event: BeanEvent) {
        guard session != nil else {
            // 连接刚建立、握手还没做完：还不知道录音豆的状态，也分不清这些事件是谁引起的。
            // 先记下来，握手完由 `adopt` 一起判断；这里不改任何状态
            switch event {
            case let .record(signal, payload):
                Log.write("录音控制帧 \(signal)（\(payload)），握手还没完成")
                if case let .push(verb) = signal { early.pushes.append(verb) }
            case let .newFile(id):
                Log.write("新录音文件 \(id)，握手还没完成")
                early.newFile = id
            case let .fileDone(id):
                Log.write("传输结束通知 \(id.map(String.init) ?? "?")，握手还没完成")
            case .mark, .battery, .charging:
                // 还没核对过这是不是认领的那一颗：它的电量之类先不往界面上放
                break
            }
            return
        }
        switch event {
        case let .record(signal, payload):
            Log.write("录音控制帧 \(signal)（\(payload)），当前 \(activity)")
            if case .ack(.start) = signal, activity == .starting { mac?.startAcked = true }
            if case .ack(.stop) = signal { stopAckSeen = true }
            guard case let .push(verb) = signal else { return }
            // 不是我们发的命令引起的：有人动了侧键，或者设备自己停了
            foreignRecordEvent(verb)

        case let .newFile(id):
            Log.write("新录音文件 \(id)，当前 \(activity)")
            newFile(id)

        case let .fileDone(id):
            // 这是「一路传输结束了」，不是「录音结束了」：信号弱时要等落后的声音补发完才来，
            // 没有传输在进行时结束录音，里面的文件号是 0
            Log.write("传输结束通知 \(id.map(String.init) ?? "?")，当前 \(activity)")
            if let m = mac {
                if expectingFileDone {
                    // 我们自己发了结束，这是它的收尾
                    if m.doneFileId == nil { mac?.doneFileId = id }
                } else if let ours = m.fileId, id == nil || id == 0 || id == ours {
                    // 这段录音的传输结束了，而我们没有发结束。可能真被别人停了，也可能只是这一路流断了。
                    // 不凭这一条改归属（判错了，Mac 自己开的录音就没人停了）：问录音豆，停了才算
                    recordingCheckDue = true
                } else {
                    // 别的传输（上一段收音、旁听）迟到的收尾，或者这次收音还没拿到文件号：和这次收音无关
                    Log.write("这条通知不是这次收音的，忽略")
                }
                pump()
            } else {
                // 文件号是 0 的那种说的是「没有传输在进行时录音结束了」，不是哪一路传输收尾
                if let since = draining, id != 0 {
                    draining = nil
                    Log.write(String(format: "上一段声音传完了（等了 %.1f 秒）", Date().timeIntervalSince(since)))
                    pump()
                }
                switch activity {
                case .userRecording, .orphanRecording:
                    // 多半是录音结束了：马上核对一次
                    stateCheckAt = Date()
                    pump()
                default:
                    break
                }
            }

        case .mark:
            // 双击顶部的重点标记。Mac 自己开的收音不因为它保留：这个标记很容易在拿起、放下录音豆时碰出来
            // （实测 48 次听写里有 3 次，都不像有意做的，结果三段听写被留下、同步到了飞书）。
            // 标记不改变「这一段是 Mac 开的」，所以照常按证据处理。想留下这一段：菜单里的「保留这次录音」，或者先按侧键
            if mac != nil {
                Log.write("收音期间有重点标记：不因此保留，这段临时收音照常处理")
            } else if case .orphanRecording = activity {
                // 说不清归属的那一段上有人做了重点标记：有人在用它录东西
                claimOrphanForUser("录音期间做了重点标记")
            }

        case let .battery(recorder, _):
            if let recorder { battery = recorder }

        case let .charging(recorder, _):
            isCharging = recorder
        }
    }

    /// 收到不是我们引起的录音控制通知
    private func foreignRecordEvent(_ verb: RecordVerb) {
        if var m = mac {
            switch verb {
            case .stop:
                m.foreign.append("录音被结束")
                m.deviceStopped = true
            case .pause:
                m.foreign.append("录音被暂停")
                m.deviceStopped = true
            default:
                m.foreign.append("录音豆上有别的录音操作")
            }
            mac = m
        } else {
            doubtRecentStop("刚结束收音就收到录音豆的录音通知")
            switch (activity, verb) {
            case (.starting, _):
                // 正要开始收音：先记下，问完状态由 `startMacSession` 处理（这次不开始）
                if startRace == nil { startRace = ("录音控制通知", nil) }
            case (.userRecording, .stop), (.orphanRecording, .stop):
                recordingEnded()
            case (.orphanRecording, _):
                // 说不清归属的时候录音豆上有了别的录音操作：有人在动侧键，这一段从现在起算你的
                claimOrphanForUser("录音豆上有新的录音操作")
                stateCheckAt = Date()
            case (.idle, .start):
                Log.write("录音豆开始了录音（侧键）")
                noteSideKeyRestart()
                // 侧键这一刻才开始录：不管之前留着什么记录，现在这一段都是你的
                if journal.openEntry != nil { journalStore.update { $0.abandonOpen() } }
                enterUserRecording(fileId: nil, since: Date())
            case (.idle, .stop):
                // 多半是侧键弹起：读一下列表看有没有新录音
                needsFileRefresh = true
            default:
                // 说不清现在是什么状态：马上问一下录音豆
                stateCheckAt = Date()
            }
        }
        pump()
    }

    private func newFile(_ id: UInt32) {
        if var m = mac {
            if m.fileId == id {
                // 重复的通知
            } else if m.fileId != nil {
                m.foreign.append("开始了另一段新录音")
                userFileId = id
            } else if !m.startAcked {
                // 开始命令还没被确认，新文件就报来了：不是这条命令引起的（录音豆先回包，再过大半秒才报新文件；
                // 两者走同一条通知通道、按先后送到这里）。多半是你刚好在这一刻按下了侧键
                m.foreign.append("发出开始命令时录音豆已经在开始另一段录音")
                userFileId = id
            } else if activity == .starting {
                m.fileId = id
                journalStore.update { $0.noteFile(id) }
            } else if m.isClean, m.endedAt == nil, activity == .streaming || activity.isCooling,
                      Date().timeIntervalSince(m.startedAt) <= 20 {
                // 等了 2.5 秒没等到、之后才来的第一条新文件通知：开始命令确认过、期间没有别的录音事件，
                // 所以还是这次收音的文件（通知不会丢，只会晚）。认下来，结束时才能把它停掉；
                // 文件号和开始时刻对不上（录音豆的时钟不准，或者别的原因）就只停不删
                m.fileId = id
                journalStore.update { $0.noteFile(id) }
                let offset = Double(id) - m.startedAt.timeIntervalSince1970
                if abs(offset) > 3, m.keepOnly == nil { m.keepOnly = "新文件通知来得晚，文件号和开始时刻也对不上" }
                Log.write(String(format: "新文件通知来晚了，仍然认作这次收音的文件（文件号比开始时刻晚 %.0f 秒）", offset))
            } else {
                m.foreign.append("开始了另一段新录音")
                userFileId = id
            }
            mac = m
        } else {
            doubtRecentStop("刚结束收音，录音豆又开始了新录音")
            switch activity {
            case .idle:
                Log.write("录音豆开始了录音（侧键）")
                noteSideKeyRestart()
                if journal.openEntry != nil { journalStore.update { $0.abandonOpen() } }
                enterUserRecording(fileId: id, since: Date())
            case .userRecording:
                userFileId = id
            case .orphanRecording:
                // 开始了新的一段：原来那段已经结束，现在这段是侧键录的
                claimOrphanForUser("录音豆开始了新的一段录音")
                activitySince = Date()
                userFileId = id
            case .starting:
                // 正要开始收音、还没发开始命令：这是你的新录音。问完状态由 `startMacSession` 处理
                startRace = ("新录音文件", id)
            default:
                break
            }
        }
        pump()
    }

    private func enterUserRecording(fileId: UInt32?, since: Date?) {
        activity = .userRecording(listening: false)
        activitySince = since
        userFileId = fileId
        listenIdleSince = nil
        recorderPaused = false
        stateCheckAt = Date().addingTimeInterval(20)
    }

    /// 你的录音（或说不清的那段）自己结束了
    private func recordingEnded() {
        switch activity {
        case .userRecording, .orphanRecording: break
        default: return
        }
        Log.write("录音结束了")
        closeStream(tail: true)
        audio.stop()
        if journal.openEntry != nil { journalStore.update { $0.abandonOpen() } }
        activity = .idle
        activitySince = nil
        userFileId = nil
        listenIdleSince = nil
        orphanDecision = nil
        recorderPaused = false
        pausedReconnects = 0
        needsFileRefresh = true
        fileRefreshAt = Date().addingTimeInterval(70) // 列表大约一分钟更新一次，再补读一遍
        stateCheckAt = Date().addingTimeInterval(300)
    }

    /// Mac 的临时收音期间出现了不是我们引起的录音事件：这段录音从现在起归你，Mac 不停、不删
    private func handOff() {
        guard let m = mac else { return }
        Log.write("临时收音期间\(m.foreign.joined(separator: "、"))：这段录音交还给你，Mac 不会停止或删除它")
        journalStore.update { $0.abandonOpen() }
        mac = nil
        macStartedUptime = nil
        resumeUnverified = false
        recordingCheckDue = false
        expectingFileDone = false
        streamRefused = false
        endSessionSoon = false
        cautiousUntil = Date().addingTimeInterval(120)
        if sideKeyTest != nil {
            // 侧键检查发起的那次收音被交还了：这正是检查要看的。不再替应用要麦克风，免得紧接着又开一次
            if sideKeyTest?.handOff == nil, let phase = sideKeyTest?.phase {
                sideKeyTest?.handOff = (m.deviceStopped, phase)
                sideKeyTest?.handOffUptime = ProcessInfo.processInfo.systemUptime
            }
            sideKeyTest?.wantsMic = false
            refreshDemand(immediate: true)
        }
        if m.deviceStopped {
            let silent = wire.frameStats().frames == 0
            closeStream(tail: true)
            audio.stop()
            activity = .idle
            activitySince = nil
            needsFileRefresh = true
            fileRefreshAt = Date().addingTimeInterval(70)
            stateCheckAt = Date().addingTimeInterval(3)
            macStartNotBefore = Date().addingTimeInterval(2)
            // 一帧声音都没收到录音就停了（放在充电盒里会这样）：别紧接着再试，越试越慢
            if silent { noteStartFailure() }
        } else {
            activity = .userRecording(listening: stream != nil)
            activitySince = m.startedAt
            listenIdleSince = nil
            stateCheckAt = Date().addingTimeInterval(3)
        }
        changed()
    }

    /// 刚结束的临时收音如果和侧键有牵连，就不删了
    private func doubtRecentStop(_ reason: String) {
        guard let recent = recentStop else { return }
        recentStop = nil
        guard Date().timeIntervalSince(recent.at) < 10, pendingDeletes.contains(recent.fileId) else { return }
        pendingDeletes.removeAll { $0 == recent.fileId }
        journalStore.update { $0.forget(fileId: recent.fileId) }
        cautiousUntil = Date().addingTimeInterval(120)
        needsFileRefresh = true
        Log.write("\(reason)：刚结束的临时收音 \(recent.fileId) 保留，不删除")
    }

    // MARK: Mac 的临时收音

    /// Mac 开的这次收音说不清了（录着的可能已经不是它开始的那一段，或者结束没生效）：
    /// 不再由 Mac 结束，也不当成你的录音，转进「需处理」请你决定。记录照旧开着
    private func parkAsOrphan(_ m: MacSession, why: String) {
        Log.write("\(why)：不发结束，等你决定")
        mac = nil
        macStartedUptime = nil
        resumeUnverified = false
        recordingCheckDue = false
        endSessionSoon = false
        orphanDecision = nil
        activity = .orphanRecording(listening: stream != nil)
        activitySince = m.startedAt
        orphanRecheckAt = Date().addingTimeInterval(70)
        stateCheckAt = Date().addingTimeInterval(20)
        listenIdleSince = nil
        changed()
    }

    private func startMacSession(_ t: Ticket) async {
        activity = .starting
        notice = nil
        startRace = nil
        do {
            try audio.ensureRunning()
        } catch {
            if probeUntil != nil || sideKeyTest != nil, case AudioBridge.BridgeError.driverMissing = error {
                // 自检和侧键检查不需要把声音送给谁：没装驱动也照做
                Log.write("\(probeUntil != nil ? "自检" : "侧键检查")：没有装麦克风驱动，声音解码后直接丢弃")
            } else {
                Log.write("音频桥启动失败：\(error.localizedDescription)")
                notice = error.localizedDescription
                activity = .idle
                macStartNotBefore = Date().addingTimeInterval(5)
                return
            }
        }
        audio.beginStream()

        do {
            let before = try await readStatus()
            guard alive(t) else { return }
            apply(before.info)
            switch before.state {
            case .idle:
                pausedReconnects = 0
                if let race = startRace {
                    // 问状态的那一会儿录音豆有了录音动作（多半是你刚好按了侧键）：读到的「空着」已经过时了。
                    // 这次不发开始命令；有新文件的，那一段是你的
                    startRace = nil
                    Log.write("问状态时录音豆有了录音动作（\(race.what)）：这次不开始收音")
                    audio.stop()
                    activity = .idle
                    activitySince = nil
                    macStartNotBefore = Date().addingTimeInterval(2)
                    if let id = race.fileId {
                        if journal.openEntry != nil { journalStore.update { $0.abandonOpen() } }
                        enterUserRecording(fileId: id, since: Date())
                    } else {
                        stateCheckAt = Date()
                        needsFileRefresh = true
                    }
                    return
                }
            case .recording, .paused:
                // 已经在录（或者有一段暂停着没收尾的）、而我们没看到开始：不发任何录音命令。
                // 暂停着的文件再发「开始」会接着往里写，那就动了别人的录音
                Log.write("录音豆\(before.state == .paused ? "上有一段暂停着的录音" : "已经在录音")：Mac 不开始新的收音")
                doubtRecentStop("刚结束收音，录音豆又在录音")
                // 记录里有没收尾的收音的话，得看清楚是不是那一段，不能直接当成你的
                let files = journal.openEntry == nil ? nil : try? await listFiles(t.s)
                guard alive(t) else { return }
                recorderPaused = before.state == .paused
                if recorderPaused { audio.stop() }
                enterForeignRecording(files: files, since: nil)
                return
            case .other, .unreadable:
                // 读不到状态就没法确认「开始前没在录」，宁可不用
                Log.write("读不到录音豆的录音状态（\(before.state.text)）：不发开始命令")
                notice = "读不到录音豆的录音状态，暂时没法收音"
                audio.stop()
                activity = .idle
                macStartNotBefore = Date().addingTimeInterval(30)
                return
            }

            var m = MacSession(startedAt: Date())
            m.recordingBeforeStart = false
            m.filesBefore = haveFileList ? Set(knownFiles.map(\.id)) : nil
            if Date() < cautiousUntil { m.keepOnly = "刚有人动过侧键，这一段只停不删" }
            mac = m
            activitySince = m.startedAt
            journalStore.update { $0.begin(at: m.startedAt) }
            if journalStore.lastWriteFailed, mac?.keepOnly == nil {
                // 记录没落盘：万一中途退出，下次就认不出这是 Mac 开的。这一段只停不删
                Log.write("记录文件没写成：这次收音结束后只停不删")
                mac?.keepOnly = "记录文件没写成"
            }
            wire.resetFrames()
            macStartedUptime = ProcessInfo.processInfo.systemUptime

            willSend(.start)
            let ack = try await ble.request(Cmd.startRecord(), label: "开始录音") { $0.type == 0x18 && $0.id == 0x82 }
            guard alive(t) else { return }
            if !ack.isSuccess {
                // 录音豆没有说「成功」：之后就算录起来了，也不敢说是这条命令开始的
                Log.write(String(format: "开始命令的回包状态是 %02X：这一段只停不删", ack.status))
                if mac != nil, mac?.keepOnly == nil { mac?.keepOnly = "开始命令没有被录音豆确认成功" }
            }

            // 等录音豆报新文件号（实测回包后 0.75–0.81 秒）
            let asked = Date()
            while Date().timeIntervalSince(asked) < 2.5, alive(t), let current = mac, current.fileId == nil, current.isClean {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            let waited = Date().timeIntervalSince(asked)
            guard alive(t) else { return }
            if let pending = mac, pending.isClean, pending.fileId == nil {
                // 没等到。开始命令到底生效了没有，问一下：没在录就是没生效（比如它在充电盒里），
                // 这次干净地放弃，不发结束命令；在录就照常收音，只是结束后不删
                let check = try? await readStatus()
                guard alive(t) else { return }
                if let check, check.state == .idle, let still = mac, still.isClean, still.fileId == nil {
                    Log.write("开始命令没有生效（录音豆没在录音），这次不收音")
                    journalStore.update { $0.abandonOpen() }
                    mac = nil
                    macStartedUptime = nil
                    audio.stop()
                    activity = .idle
                    activitySince = nil
                    noteStartFailure()
                    return
                }
            }
            guard let current = mac else {
                activity = .idle
                activitySince = nil
                return
            }
            if !current.isClean { handOff(); return }
            if current.fileId == nil { Log.write("没等到新文件通知：照常收音，但结束后不删除") }

            try openStream(t.s, fileId: current.fileId ?? knownFiles.first?.id ?? 0)
            activity = demand ? .streaming : .cooling(until: Date().addingTimeInterval(keepWarm.seconds))
            Log.write("临时收音开始，文件 \(current.fileId.map(String.init) ?? "?")，等新文件通知 \(Int(waited * 1000)) ms")
            if probeUntil != nil, let during = try? await readStatus(), alive(t) {
                // 「录音豆已经在录就不碰」全靠这个状态读得准，自检时顺便核对一次
                Log.write("自检：收音中读到的录音状态：\(during.state.text)（应为录音中），设备信息尾部 \(DeviceInfoTail.forLog(during.tail))")
            }
        } catch {
            guard alive(t) else { return }
            Log.write("临时收音没能开始：\(error)")
            noteStartFailure()
            if mac != nil {
                // 开始命令可能已经生效：按正常流程收尾（该不该删由证据决定）
                await endMacSession(t, reason: "启动失败")
            } else {
                audio.stop()
                activity = .idle
                activitySince = nil
            }
        }
    }

    /// 一次收音没有收到声音：越连着失败，下次等得越久，免得反复折腾录音豆
    private func noteStartFailure() {
        startFailures += 1
        let delay = min(60, 5 * pow(2, Double(startFailures - 1)))
        macStartNotBefore = Date().addingTimeInterval(delay)
        if startFailures >= 2 {
            notice = "录音豆没有开始收音。它在充电盒里的话，请拿出来"
        }
    }

    private func openStream(_ s: D3200Session, fileId: UInt32) throws {
        closeStream()
        let decoder = StreamDecoderBox()
        guard decoder.isReady else { throw LinkError.missing("系统 Opus 解码器") }
        wire.resetFrames()
        originChecked = false
        streamRefused = false
        let wire = self.wire
        let audio = self.audio
        stream = try s.startRealtime(
            fileId: fileId,
            discardFrames: true,
            onRefused: { [weak self] code in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.streamWasRefused(code) } }
            },
            onFrame: { seq, frame in
                guard let pcm = decoder.decode(frame), let info = audio.feed(pcm) else { return }
                wire.noteFrame(seq: seq, peak: info.inputPeak)
            })
        streamOpenedAt = Date()
    }

    /// `tail`：录音这就要收尾（或者已经被停了），录音豆得把没发完的声音补发完才算完；
    /// 这之前不能请求新的实时流，见 `drained`
    private func closeStream(tail: Bool = false) {
        if tail, stream != nil, session != nil, wire.frameStats().frames > 0 { draining = Date() }
        stream?.stop()
        stream = nil
        streamOpenedAt = nil
    }

    private func streamWasRefused(_ code: UInt8) {
        guard stream != nil else { return }
        Log.write(String(format: "录音豆拒绝了实时收音（0x%02X）", code))
        notice = "录音豆拒绝实时收音，可能需要先在手机飞书里完成绑定"
        closeStream()
        if mac != nil {
            streamRefused = true
            macStartNotBefore = Date().addingTimeInterval(30)
        } else {
            retryNotBefore = Date().addingTimeInterval(30)
            switch activity {
            case .userRecording: activity = .userRecording(listening: false)
            case .orphanRecording: activity = .orphanRecording(listening: false)
            default: break
            }
        }
        pump()
    }

    /// 收音进行中、实时流不在（短暂断线连回之后）：重新接上
    private func reopenStream(_ t: Ticket) {
        do {
            try audio.ensureRunning()
            audio.beginStream()
            try openStream(t.s, fileId: mac?.fileId ?? knownFiles.first?.id ?? 0)
            Log.write("实时流已重新接上")
        } catch {
            Log.write("重新接实时流失败：\(error)")
            retryNotBefore = Date().addingTimeInterval(3)
        }
    }

    /// 结束 Mac 的临时收音：暂停 → 结束。删不删先按这次收音自己的记录判断，
    /// 判定可删的过几秒再去核对设备上的文件并删除（见 `deleteTemp`），这样结束之后马上又能开始下一次。
    private func endMacSession(_ t: Ticket, reason: String) async {
        guard mac != nil else { return }
        activity = .stopping
        Log.write("结束临时收音：\(reason)")
        if mac?.isClean == false { handOff(); return }

        if resumeUnverified, let m = mac {
            // 断线连回之后一帧声音都没收到，没能用帧序号核对「录着的还是不是 Mac 开始的那一段」。
            // 看文件列表：列表也说不清，就不发结束，请你决定（宁可多问一次，也不停掉可能是你的录音）
            let files = try? await listFiles(t.s)
            guard alive(t) else { return }
            if mac?.isClean == false { handOff(); return }
            let entry = Journal.Entry(fileId: m.fileId, startedAt: m.startedAt, endedAt: nil, state: .open, attempts: nil)
            switch files.map({ Journal.standing(of: entry, files: $0, now: Date()) }) ?? .unknown {
            case .same:
                resumeUnverified = false
            case let .gone(why):
                mac?.foreign.append("断线之后录着的已经不是 Mac 开始的那一段（\(why)）")
                handOff()
                return
            case .unknown:
                parkAsOrphan(m, why: "断线连回后没能确认录着的还是 Mac 开始的那一段")
                return
            }
        }

        // 先暂停再结束，是真机验证过的顺序。暂停还有一层用处：按 04.82 上的记录，暂停着的文件
        // 一断开蓝牙录音豆就会自己收尾，所以即使结束命令没发成，这段录音多半也不会一直录下去
        mac?.endedAt = Date()
        willSend(.pause)
        _ = try? await t.s.pauseRecording()
        guard alive(t) else { return }
        if mac?.isClean == false { handOff(); return }

        expectingFileDone = true
        /// 结束命令得到了它自己的回包
        var confirmed = false
        /// 问过录音豆：确实空着了
        var stoppedAnyway = false
        /// 回包到了，问过两次录音豆却都说还在录：这条结束没生效，或者侧键按着
        var stillRecording = false
        for attempt in 1 ... 2 {
            stopAckSeen = false
            willSend(.stop)
            do {
                let done = try await t.s.stopRecording(fileDoneTimeout: 1.5)
                // 协议库把等到的第一帧录音控制帧都算作回包；这里再认一遍：得是「结束」的回包才算
                if stopAckSeen {
                    confirmed = true
                    if mac?.doneFileId == nil { mac?.doneFileId = done }
                } else {
                    Log.write("等到的那一帧不是结束命令的回包（第 \(attempt) 次）")
                }
            } catch {
                Log.write("结束命令没有得到确认（第 \(attempt) 次）：\(error)")
            }
            guard alive(t) else { return }
            // 回包只说明录音豆收到了命令：以读到「空着」为准。没回包的，问一下到底停了没有
            guard let status = try? await readStatus() else { break }
            guard alive(t) else { return }
            if mac?.isClean == false { break }
            if status.state == .idle {
                stoppedAnyway = true
                break
            }
            guard confirmed else { continue } // 没回包、还在录：再发一次
            // 回包到了却还在录：状态可能还没跟上，等一秒再问。还在录就不再发结束（可能是侧键按着）
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard alive(t) else { return }
            if mac?.isClean == false { break }
            if let again = try? await readStatus() {
                guard alive(t) else { return }
                if again.state == .idle {
                    stoppedAnyway = true
                } else if again.state == .recording || again.state == .paused {
                    stillRecording = true
                }
            }
            break
        }
        expectingFileDone = false
        guard alive(t) else { return }
        if mac?.isClean == false { handOff(); return }
        if stillRecording, let m = mac {
            // 不当成你的录音（那样 Mac 开的这段就没人停了），也不再发命令（万一是侧键按着）：请你决定
            parkAsOrphan(m, why: "结束命令有回包，录音豆却还在录")
            return
        }
        guard confirmed || stoppedAnyway else {
            // 停不下来，或者连问都问不到：这条连接靠不住了。断开重连，由连回之后的核对接手。
            // 记录还开着，所以连回时要是还在录，会接着收尾或者请你决定，不会被悄悄当成你的录音
            forceReconnect("结束命令没有得到确认")
            return
        }
        mac?.stoppedByUs = confirmed

        let stats = wire.frameStats()
        logStreamStats(stats)
        closeStream()
        audio.stop()
        streamRefused = false
        if stats.frames > 0, mac?.doneFileId == nil {
            // 没等到「传输结束」：录音豆还在补发落后的声音
            draining = Date()
        }
        if stats.frames > 0 {
            startFailures = 0
        } else if reason != "启动失败" {
            Log.write("这次收音一帧声音都没有收到")
            noteStartFailure()
        }

        guard let finished = mac else {
            activity = .idle
            activitySince = nil
            return
        }
        mac = nil
        macStartedUptime = nil
        resumeUnverified = false
        recordingCheckDue = false
        endSessionSoon = false
        settle(finished)
        activity = .idle
        activitySince = nil
        // 很快核对一次：结束命令明明确认了、录音豆却还在录，多半是侧键按着（那就是你的录音）
        stateCheckAt = Date().addingTimeInterval(6)
        changed()
    }

    /// 收音结束后的判定：保留，还是排进待删除
    private func settle(_ finished: MacSession) {
        let verdict = finished.verdict()
        let ended = finished.endedAt ?? Date()
        journalStore.update { $0.close(verdict, endedAt: ended) }
        switch verdict {
        case let .keep(reason):
            Log.write("临时收音保留在设备上：\(reason)")
            needsFileRefresh = true
        case let .delete(fileId):
            // 过几秒再删：马上又有人要用麦克风时先让它用；也给侧键的异动留出被看到的时间
            recentStop = (fileId, Date())
            if !pendingDeletes.contains(fileId) { pendingDeletes.append(fileId) }
            deleteNotBefore = Date().addingTimeInterval(4)
        }
    }

    /// 删除一段判定可删的临时收音。删之前用设备上最新的文件信息再核一次
    private func deleteTemp(_ t: Ticket, id: UInt32) async {
        guard let entry = journal.pendingDelete(fileId: id), let ended = entry.endedAt else {
            pendingDeletes.removeAll { $0 == id }
            return
        }
        do {
            let after = try await t.s.deleteFile(id: id) { file in
                if let why = TempFileCheck.mismatch(file: file, startedAt: entry.startedAt, endedAt: ended) {
                    throw TempDeleteRefused(reason: why)
                }
            }
            journalStore.update { $0.forget(fileId: id) }
            pendingDeletes.removeAll { $0 == id }
            if recentStop?.fileId == id { recentStop = nil }
            askedToDelete.remove(id)
            Log.write("已删除临时收音 \(id)")
            if alive(t) { setFiles(after) }
        } catch let refused as TempDeleteRefused {
            // 和这次收音对不上：里面可能有别的内容，保留
            journalStore.update { $0.forget(fileId: id) }
            pendingDeletes.removeAll { $0 == id }
            if recentStop?.fileId == id { recentStop = nil }
            Log.write("临时收音 \(id) 保留在设备上：\(refused.reason)")
            if askedToDelete.remove(id) != nil { notice = "那段录音没有删除，保留在录音豆上：\(refused.reason)" }
            if alive(t) { needsFileRefresh = true }
        } catch DeleteError.refused(.recording) {
            // 录音豆正在录音：现在不能删。要是刚结束就又在录，多半是侧键按着，那一段也不删了
            Log.write("录音豆正在录音，临时收音 \(id) 暂不删除")
            guard alive(t) else { return }
            doubtRecentStop("结束之后录音豆仍在录音")
            deleteNotBefore = Date().addingTimeInterval(30)
            stateCheckAt = Date()
        } catch DeleteError.refused(.notOnRecorder) {
            // 列表里没有：已经被手机同步走了，或者列表还没更新
            if Date().timeIntervalSince(ended) >= Journal.listingGrace {
                journalStore.update { $0.forget(fileId: id) }
                pendingDeletes.removeAll { $0 == id }
                if recentStop?.fileId == id { recentStop = nil }
                askedToDelete.remove(id)
                Log.write("临时收音 \(id) 已经不在录音豆上")
            } else {
                deleteNotBefore = Date().addingTimeInterval(20)
            }
        } catch {
            if case DeleteError.stillPresent = error, Date().timeIntervalSince(ended) < 300 {
                // 录音豆说删了、文件却还在：它还在补发这一段没传完的声音，传完之前删不掉。
                // 这不是出错，不占那三次机会，过一会儿再删
                Log.write("临时收音 \(id) 暂时删不掉（录音豆还在补发它的声音），稍后再试")
                deleteNotBefore = Date().addingTimeInterval(20)
                return
            }
            var again = false
            journalStore.update { again = $0.noteDeleteFailure(fileId: id) }
            if again {
                Log.write("临时收音 \(id) 没删成，稍后再试：\(error)")
                deleteNotBefore = Date().addingTimeInterval(15)
            } else {
                pendingDeletes.removeAll { $0 == id }
                if recentStop?.fileId == id { recentStop = nil }
                Log.write("临时收音 \(id) 多次没删成，留在设备上：\(error)")
                if askedToDelete.remove(id) != nil { notice = "那段录音没能删除，还在录音豆上" }
                if alive(t) { needsFileRefresh = true }
            }
        }
    }

    /// 放开录音豆之前，把等着删的临时收音删掉
    private func flushDeletes(_ t: Ticket) async {
        guard alive(t), !pendingDeletes.isEmpty else { return }
        // 结束之后至少观察 2.5 秒：侧键其实按着的话，录音豆可能自己又录起来
        if let recent = recentStop {
            let wait = 2.5 - Date().timeIntervalSince(recent.at)
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
        }
        // 录音豆还在补发上一段声音：这时候删不掉。等它一小会儿，等不到就留到下次连上再删
        if let since = draining {
            var waited = 0.0
            while draining != nil, waited < 3, alive(t) {
                try? await Task.sleep(nanoseconds: 100_000_000)
                waited += 0.1
                // 以收到「传输结束」为准（`handle` 里会清掉 draining）；没人收的分片停了 4 秒也算
                let quiet = ble.straySliceAge().age.map { $0 >= 4 } ?? true
                if quiet, Date().timeIntervalSince(since) >= 1.5 { draining = nil }
            }
            guard alive(t) else { return }
            if draining != nil {
                Log.write("录音豆还在补发上一段声音，临时收音留到下次连上再删")
                return
            }
        }
        for id in pendingDeletes {
            guard alive(t), pendingDeletes.contains(id) else { continue }
            await deleteTemp(t, id: id)
        }
    }

    private func logStreamStats(_ frames: (last: Date?, frames: Int, peak: Float)) {
        let j = audio.jitter.snapshot()
        Log.write(String(format: "音频统计：%d 帧，原始峰值 %.3f，增益 %.1f，放空 %d 次，安静处收紧 %.0f ms，丢弃 %.0f ms，抖动 %.0f ms",
                         frames.frames, frames.peak, audio.currentGain, j.underruns,
                         Double(j.trimmedQuietSamples) / 48, Double(j.droppedSamples) / 48, j.spreadSeconds * 1000)
            + String(format: "，最多落后 %.1f 秒", wire.lag().worst)
            + "；到达间隔" + wire.gapSummary())
    }

    // MARK: 你的录音进行时

    /// 录音豆正在录你的录音，而有应用要用麦克风：只请求实时流旁听，不发任何录音命令
    private func startListening(_ t: Ticket) {
        do {
            try audio.ensureRunning()
            audio.beginStream()
            try openStream(t.s, fileId: userFileId ?? knownFiles.first?.id ?? 0)
            switch activity {
            case .orphanRecording: activity = .orphanRecording(listening: true)
            default: activity = .userRecording(listening: true)
            }
            Log.write("旁听正在进行的录音（不影响录音本身）")
        } catch {
            Log.write("旁听失败：\(error)")
            notice = error.localizedDescription
            retryNotBefore = Date().addingTimeInterval(5)
        }
    }

    /// 旁听结束：断开重连，让录音豆停止往外发音频（录音本身继续）
    private func relinkAfterListening() {
        Log.write("旁听结束，断开重连让录音豆停止发送音频（录音不受影响）")
        ble.dropConnection()
        linkLost(reason: "旁听结束")
        reachableUntil = Date().addingTimeInterval(15)
        updateMicVisibility()
    }

    /// 你点「结束录音…」时，确认框里要说清楚的事
    struct OrphanBrief {
        /// Mac 是什么时候开始那次收音的
        var startedAt: Date
        /// 列表表明现在录着的就是那一段
        var confirmedSame: Bool
        /// 知道那次收音的文件号（不知道就删不了）
        var fileKnown: Bool
        /// 现在是暂停着的
        var paused: Bool
    }

    enum OrphanLook {
        case brief(OrphanBrief)
        /// 已经不用处理了（附一句话原因）
        case settled(String)
        /// 现在读不到录音豆的情况（附一句话原因）
        case unavailable(String)
    }

    /// 你点了「结束录音…」：先看一眼最新的情况，确认框里的话用这次读到的写。
    /// 这一步只读不动
    func orphanLook() async -> OrphanLook {
        guard case .orphanRecording = activity else { return .settled("这段录音已经不需要处理了。") }
        guard !busy, let t = ticket() else { return .unavailable("录音豆正忙，请过几秒再试。") }
        busy = true
        defer {
            busy = false
            pump()
        }
        guard let status = try? await readStatus(), let files = try? await listFiles(t.s) else {
            return .unavailable("现在读不到录音豆的状态，请过几秒再试。")
        }
        guard alive(t) else { return .unavailable("连接断开了，连回之后再处理。") }
        apply(status.info)
        guard case .orphanRecording = activity else { return .settled("这段录音已经不需要处理了。") }
        if status.state == .idle {
            recordingEnded()
            return .settled("这段录音已经自己结束了，保留在录音豆上。")
        }
        recorderPaused = status.state == .paused
        setFiles(files) // 列表说得清不是那一段的话，这里就已经归你了
        guard case .orphanRecording = activity, let entry = journal.openEntry else {
            return .settled("现在录着的是你的录音，Mac 不会动它。")
        }
        return .brief(OrphanBrief(startedAt: entry.startedAt,
                                  confirmedSame: Journal.standing(of: entry, files: files, now: Date()) == .same,
                                  fileKnown: entry.fileId != nil,
                                  paused: status.state == .paused))
    }

    /// 你对「需处理」的那段录音的决定
    func resolveOrphan(_ choice: OrphanChoice) {
        guard case .orphanRecording = activity else { return }
        if choice == .mine {
            // 不用动录音豆：从现在起它就是你的录音
            notice = nil
            claimOrphanForUser("你确认了这是你在录的")
            pump()
            return
        }
        orphanDecision = choice
        pump()
    }

    /// 按你的选择由 Mac 结束那段录音。动手之前再看一次最新的情况；结束要确认，确认不了就留在「需处理」
    private func finishOrphan(_ t: Ticket, choice: OrphanChoice) async {
        guard case .orphanRecording = activity, let entry = journal.openEntry else { return }
        let delete = choice == .stopDelete
        Log.write("按你的选择结束这段录音，\(delete ? "并删除" : "保留")")

        /// 还是不是当初你做决定时的那个局面（期间断线、侧键有动静，都不是了）
        func unchanged() -> Bool {
            guard alive(t), case .orphanRecording = activity else { return false }
            return true
        }
        guard let status = try? await readStatus(), let files = try? await listFiles(t.s) else {
            if unchanged() { notice = "读不到录音豆的状态，没有动这段录音。请再试一次" }
            return
        }
        guard unchanged() else { return }
        apply(status.info)
        if status.state == .idle {
            recordingEnded()
            notice = "这段录音已经自己结束了，保留在录音豆上"
            return
        }
        guard status.state == .recording || status.state == .paused else {
            notice = "读不到录音豆的录音状态，没有动这段录音。请再试一次"
            return
        }
        if case .gone = Journal.standing(of: entry, files: files, now: Date()) {
            reassessOrphan(files)
            notice = "现在录着的是你的录音，Mac 没有动它"
            return
        }

        if case .orphanRecording(true) = activity { activity = .orphanRecording(listening: false) }
        closeStream(tail: true)
        audio.stop()
        let endedAt = Date()
        /// 命令发出去之后局面变了（侧键有了动静、断线）：照新局面办，但你选的「删除」不作数了，得说一声
        func interrupted() {
            if delete, session != nil { notice = "结束的过程中录音豆有了别的动静，这段录音保留着，没有删除" }
        }
        willSend(.pause)
        _ = try? await t.s.pauseRecording()
        guard unchanged() else { interrupted(); return }
        var stopped = false
        for attempt in 1 ... 2 {
            stopAckSeen = false
            willSend(.stop)
            do {
                _ = try await t.s.stopRecording(fileDoneTimeout: 1.5)
            } catch {
                Log.write("结束命令没有得到确认（第 \(attempt) 次）：\(error)")
            }
            guard unchanged() else { interrupted(); return }
            // 以读到「空着」为准：回包只说明录音豆收到了命令
            guard let after = try? await readStatus() else { break }
            guard unchanged() else { interrupted(); return }
            if after.state == .idle {
                stopped = true
                break
            }
        }
        guard stopped else {
            // 没停下来：记录不动，留在「需处理」，别让它悄悄变成「你的录音」一直录下去
            Log.write("这段录音没能结束，留在需处理")
            notice = "没能结束这段录音，请再试一次"
            orphanRecheckAt = Date().addingTimeInterval(70)
            stateCheckAt = Date().addingTimeInterval(20)
            return
        }

        notice = nil
        recorderPaused = false
        pausedReconnects = 0
        if delete, let id = entry.fileId {
            // 删除走平时那条路：过几秒，用设备上的文件再核一次（就是那个文件、已经收尾、
            // 时长和「那时开始、现在结束」对得上、是一段连续的录音），对得上才删
            journalStore.update { $0.close(.delete(fileId: id), endedAt: endedAt) }
            askedToDelete.insert(id)
            recentStop = (id, Date())
            if !pendingDeletes.contains(id) { pendingDeletes.append(id) }
            deleteNotBefore = Date().addingTimeInterval(4)
        } else {
            journalStore.update { $0.abandonOpen() }
            if delete {
                Log.write("不知道这段录音的文件号，保留在设备上")
                notice = "认不出是哪个文件，这段录音保留在录音豆上（可以在手机飞书里删）"
            } else {
                Log.write("这段录音已结束，保留在设备上")
            }
            needsFileRefresh = true
        }
        activity = .idle
        activitySince = nil
        userFileId = nil
        listenIdleSince = nil
        fileRefreshAt = Date().addingTimeInterval(70)
        stateCheckAt = Date().addingTimeInterval(6)
        changed()
    }

    // MARK: 维护

    private func refreshFiles(_ t: Ticket) async {
        // 录音刚结束时列表可能还没更新，稍等一下
        if needsFileRefresh { try? await Task.sleep(nanoseconds: 800_000_000) }
        if Date() >= fileRefreshAt { fileRefreshAt = .distantFuture }
        do {
            let files = try await listFiles(t.s)
            guard alive(t) else { return }
            setFiles(files)
        } catch {
            Log.write("读取文件列表失败：\(error)")
            needsFileRefresh = false
        }
    }

    /// 问一下录音豆现在的状态（电量，以及到底在不在录），和我们以为的对一对
    private func checkState(_ t: Ticket) async {
        stateCheckAt = Date().addingTimeInterval(activity == .idle ? 300 : 20)
        guard let status = try? await readStatus() else {
            guard alive(t) else { return }
            // 问了不答：连接多半已经假死。再问一次还不答就断开重连
            stateCheckFailures += 1
            if stateCheckFailures >= 2 {
                stateCheckFailures = 0
                forceReconnect("录音豆没有响应")
            } else {
                stateCheckAt = Date().addingTimeInterval(3)
            }
            return
        }
        guard alive(t) else { return }
        stateCheckFailures = 0
        apply(status.info)
        switch activity {
        case .idle:
            switch status.state {
            case .recording, .paused:
                Log.write("录音豆\(status.state == .paused ? "上有一段暂停着的录音" : "正在录音")（没有收到开始通知）")
                doubtRecentStop("结束之后录音豆又在录音")
                // 记录里有没收尾的收音的话，得看清楚是不是那一段，不能直接当成你的
                let files = journal.openEntry == nil ? nil : try? await listFiles(t.s)
                guard alive(t), activity == .idle, mac == nil else { return }
                recorderPaused = status.state == .paused
                enterForeignRecording(files: files, since: nil)
            case .idle:
                pausedReconnects = 0
                if journal.openEntry != nil, mac == nil {
                    // 之前读不到状态时留着的记录：现在确实没在录，那次收音早就结束了（不是 Mac 结束的）
                    Log.write("上次的临时收音已经不在录了（不是由 Mac 结束的），录音保留在设备上")
                    journalStore.update { $0.abandonOpen() }
                }
            case .other, .unreadable:
                break
            }
        case .userRecording, .orphanRecording:
            switch status.state {
            case .idle:
                recordingEnded()
            case .recording:
                recorderPaused = false
            case .paused:
                recorderPaused = true
                if case .orphanRecording(true) = activity { stopListening() }
                if case .userRecording(true) = activity { stopListening() }
                // 上次没收尾的收音停在「暂停」上（多半是只来得及发暂停，结束没发成）。
                // 断开蓝牙，录音豆会自己把暂停着的文件收尾（参考实现在 04.82、04.92 上的记录，不一定一次成功）。
                // 这不算对它发命令。试两次还不行，就留在「需处理」请你决定
                if case .orphanRecording = activity, pausedReconnects < 2, orphanDecision == nil {
                    pausedReconnects += 1
                    forceReconnect("上次的收音停在暂停上：断开让录音豆自己收尾（第 \(pausedReconnects) 次）")
                }
            case .other, .unreadable:
                break
            }
        default:
            break
        }
    }

    /// 不再旁听（录音本身不受影响）
    private func stopListening() {
        closeStream()
        audio.stop()
        retryNotBefore = Date().addingTimeInterval(30)
        switch activity {
        case .userRecording: activity = .userRecording(listening: false)
        case .orphanRecording: activity = .orphanRecording(listening: false)
        default: break
        }
    }

    /// 音频断流的自愈：3.5 秒没有声音帧就查一下设备
    private func watchStream(now: Date) {
        guard stream != nil, !busy, let t = ticket(), let opened = streamOpenedAt else { return }
        let stats = wire.frameStats()
        guard now.timeIntervalSince(stats.last ?? opened) >= 3.5 else {
            if stats.frames > 0 { streamRecoveries = 0 }
            return
        }
        run { await self.recoverStream(t) }
    }

    private func recoverStream(_ t: Ticket) async {
        streamRecoveries += 1
        Log.write("超过 3.5 秒没有收到声音，检查录音豆（第 \(streamRecoveries) 次）")
        guard let status = try? await readStatus() else {
            if alive(t) { forceReconnect("录音豆没有响应") }
            return
        }
        guard alive(t) else { return }
        apply(status.info)
        switch status.state {
        case .idle:
            if mac != nil {
                // 录音已经停了，而我们没收到通知：不是我们停的
                mac?.foreign.append("录音已经停止（没有收到通知）")
                mac?.deviceStopped = true
            } else {
                recordingEnded()
            }
            return
        case .paused:
            if mac != nil {
                mac?.foreign.append("录音被暂停了（不是 Mac 暂停的）")
                mac?.deviceStopped = true
            } else {
                // 暂停着就没有声音可听：不再旁听，录音本身不碰
                recorderPaused = true
                stopListening()
            }
            return
        case .recording, .other, .unreadable:
            break
        }
        if streamRecoveries > 3 {
            // 录音豆答得上话、也在录，可就是不往这边发声音，试了几次都一样。
            if mac != nil {
                // 自己开的收音：趁还连着先把它停掉。这时候断开重连的话，连回来多半就停不掉了
                notice = "一直收不到录音豆的声音，先停止收音"
                macStartNotBefore = Date().addingTimeInterval(30)
                await endMacSession(t, reason: "一直收不到声音")
            } else {
                // 旁听你的录音：断开重连不影响录音本身
                forceReconnect("旁听一直收不到声音")
            }
            return
        }
        // 还在录，只是不发了：重新请求实时流
        do {
            try openStream(t.s, fileId: mac?.fileId ?? userFileId ?? knownFiles.first?.id ?? 0)
        } catch {
            Log.write("重新请求实时流失败：\(error)")
            retryNotBefore = Date().addingTimeInterval(3)
        }
    }

    // MARK: 侧键检查
    //
    // 「Mac 正在收音时按下侧键，录音豆会怎么反应」各固件不一样，而这决定了收音中按侧键是否可靠。
    //
    // 检查不另起一套流程：它就是一次普通的临时收音（由检查替应用「要一次麦克风」），中途请你按一下侧键，
    // 然后看平时那套归属逻辑看到了什么。好处是测出来的就是平时真实会发生的事；
    // 断线、超时、退出、你中途取消，也都走平时那条收尾的路，不用另写一套「清理」。
    // 这里只管三件事：发起、看结果、限时。

    private struct SideKeyTest {
        enum Phase { case starting, waitingPress, judging, waitingRelease, closing }
        var phase = Phase.starting
        /// 这是第几次检查。等对话框、等录音豆的那些步骤醒来先对一下，对不上说明检查已经结束或换了一次
        let generation: Int
        /// 这次检查是在哪一颗、哪个固件上做的
        let tag: String
        /// 检查替应用要麦克风：为真时当作有应用在用
        var wantsMic = true
        /// 检查发起的那次收音（用开始时刻认）；还没开始是 nil
        var sessionStartedAt: Date?
        /// 等你点按钮的期限（系统运行时间）；不在等就是 nil
        var deadlineUptime: TimeInterval?
        /// 那次收音被交还（期间出现了不是 Mac 引起的录音事件）时记下的：录音是不是被停掉了、当时走到哪一步
        var handOff: (stopped: Bool, phase: Phase)?
        /// 交还的时刻（系统运行时间）
        var handOffUptime: TimeInterval?
        /// 录音被停掉、隔了一阵又开始了新的一段：侧键按了不止一次。第一下是把录音停掉了
        var restartedLate = false
        var verdict = SideKeyBehavior.unknown
    }

    /// 检查发起的那次收音从请你按侧键起就只停不删：没点「已按下」之前，侧键也可能已经碰过它
    private static let sideKeyKeep = "侧键检查期间，侧键可能碰过这一段"

    /// 等你点按钮最多等多久。到时自动中止：检查期间录音豆是一直录着的，不能没完没了
    private static let sideKeyPatience: TimeInterval = 120

    private var sideKeyTest: SideKeyTest? {
        didSet { if (oldValue == nil) != (sideKeyTest == nil) { changed() } }
    }

    private var sideKeyGeneration = 0
    /// 检查被中止的原因（界面取走后清掉）
    private var sideKeyAbortReason: String?
    /// 检查被控制器中止了（断线、超时、退出…）：界面把还开着的对话框撤掉
    var onSideKeyCheckAborted: (() -> Void)?

    struct SideKeyOutcome {
        var result: SideKeyBehavior
        /// 结论之外要告诉你的话（中止的原因、录音豆现在的情况…）
        var note: String?
    }

    /// 现在能不能做检查
    var canCheckSideKey: Bool {
        linkState == .connected && activity == .idle && !demand && !busy && sideKeyTest == nil && !tooFar
            && deviceTag != nil && draining == nil && pendingDeletes.isEmpty && recentStop == nil
            && journal.openEntry == nil && !switchingDevice
    }

    /// 取走中止的原因
    func takeSideKeyAbortReason() -> String? {
        defer { sideKeyAbortReason = nil }
        return sideKeyAbortReason
    }

    /// 第一步：发起一次临时收音。返回 nil 表示已经开始、可以请你按侧键了；否则返回没法做的原因
    func sideKeyCheckBegin() async -> String? {
        guard canCheckSideKey, let t = ticket(), let tag = deviceTag else {
            return "请确认录音豆已经连上、就在电脑旁边、没有在录音，也没有应用正在用麦克风，然后再试一次。"
        }
        // 先看一眼状态，顺便量一下一问一答要多久：信号不好的话，检查做到一半连接就断了
        busy = true
        let asked = ProcessInfo.processInfo.systemUptime
        let status = try? await readStatus()
        let took = ProcessInfo.processInfo.systemUptime - asked
        busy = false
        guard alive(t) else { return "连接断开了，请稍后再试。" }
        guard let status else {
            pump()
            return "读不到录音豆的状态，请稍后再试。"
        }
        apply(status.info)
        Log.write(String(format: "侧键检查·开始前：%@，一问一答 %.2f 秒，设备信息尾部 %@", status.state.text, took, DeviceInfoTail.forLog(status.tail)))
        guard status.state == .idle else {
            stateCheckAt = Date()
            pump()
            return "录音豆正在录音（或者有一段没有结束的录音）。等它结束之后再做检查。"
        }
        guard took < 1.5 else {
            pump()
            return "信号太弱，检查做到一半可能会断。把录音豆拿到电脑旁边再做。"
        }
        guard canCheckSideKey else {
            pump()
            return "录音豆正忙，请过几秒再试。"
        }

        sideKeyGeneration += 1
        let generation = sideKeyGeneration
        sideKeyAbortReason = nil
        sideKeyTest = SideKeyTest(generation: generation, tag: tag)
        Log.write("侧键检查：发起一次临时收音")
        refreshDemand()
        pump()

        // 等收音真的开始：录音豆为它新建了文件，声音在送
        let began = ProcessInfo.processInfo.systemUptime
        while ProcessInfo.processInfo.systemUptime - began < 10 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard let test = sideKeyTest, test.generation == generation else {
                return takeSideKeyAbortReason() ?? "检查被中止了。"
            }
            if test.handOff != nil { break }
            if let m = mac, m.isClean, let fileId = m.fileId, activity == .streaming, wire.frameStats().frames > 0 {
                sideKeyTest?.sessionStartedAt = m.startedAt
                sideKeyTest?.phase = .waitingPress
                sideKeyTest?.deadlineUptime = ProcessInfo.processInfo.systemUptime + Self.sideKeyPatience
                // 从现在起侧键随时可能碰它（察觉不到的固件上 Mac 看不出来）：只停不删，除非你在这一步就取消
                if mac?.keepOnly == nil { mac?.keepOnly = Self.sideKeyKeep }
                Log.write("侧键检查：测试收音已经开始（文件 \(fileId)），等你按下侧键")
                return nil
            }
        }
        // 没开成
        let why: String
        if sideKeyTest?.handOff != nil {
            why = "检查刚开始，录音豆上就有了别的录音操作（侧键被按下了？）。请等提示出现之后再按侧键。"
        } else if !activity.isMacSession, activity != .idle {
            why = "录音豆上有别的录音在进行，等它结束之后再做检查。"
        } else {
            why = "录音豆没有按预期开始测试收音。" + (notice.map { "\n\n\($0)" } ?? "它在充电盒里的话，请拿出来再试。")
        }
        Log.write("侧键检查没能开始")
        finishSideKeyTest(confirmed: false)
        return why
    }

    /// 第二步（你说已经按下之后）：看按下前后平时的归属逻辑看到了什么。返回 false 表示检查已经中止
    func sideKeyCheckPressed() async -> Bool {
        guard var test = sideKeyTest, test.phase == .waitingPress else { return false }
        let generation = test.generation
        test.phase = .judging
        test.deadlineUptime = nil
        sideKeyTest = test
        // 留一点时间让按下之后的通知到齐
        try? await Task.sleep(nanoseconds: 800_000_000)
        guard sideKeyTest?.generation == generation else { return false }

        // 读一次状态（等手上的操作做完，最多 4 秒）
        var status: BeanStatus?
        if let t = ticket() {
            var waited = 0.0
            while busy, waited < 4 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                waited += 0.1
            }
            guard sideKeyTest?.generation == generation else { return false }
            if !busy, alive(t) {
                busy = true
                status = try? await readStatus()
                busy = false
            }
        }
        guard var now = sideKeyTest, now.generation == generation else { return false }
        if let status {
            apply(status.info)
            Log.write("侧键检查·按下后：\(status.state.text)，设备信息尾部 \(DeviceInfoTail.forLog(status.tail))")
        }
        let handedOff = now.handOff != nil
        var verdict = SideKeyJudge.verdict(handedOff: handedOff, state: status?.state)
        if verdict == .unknown, let handOff = now.handOff {
            // 状态没读到：按交还之后的情形判断。交还之后又成了「你的录音」，说明通知到了、而且还在录
            if case .userRecording = activity { verdict = .announces } else if handOff.stopped, activity == .idle { verdict = .toggles }
        }
        if now.handOff?.stopped == true, now.restartedLate {
            // 按下的那一下先把录音停掉了，隔了一阵才又开始新的一段（侧键按了不止一次）：第一下的反应才是结论
            verdict = .toggles
            Log.write("侧键检查：录音先被停掉、过了一阵才又开始，按「会先停掉」算")
        }
        now.verdict = verdict
        now.phase = .waitingRelease
        now.deadlineUptime = ProcessInfo.processInfo.systemUptime + Self.sideKeyPatience
        sideKeyTest = now
        Log.write("侧键检查：按下后\(handedOff ? "看到了" : "没有看到")侧键的动静，初步结论 \(verdict.rawValue)")
        // 侧键碰过检查发起的这一段了（就算 Mac 没察觉）：只停不删
        if let m = mac, m.isClean, m.startedAt == now.sessionStartedAt, m.keepOnly == nil || m.keepOnly == Self.sideKeyKeep {
            mac?.keepOnly = "侧键检查时按过侧键"
        }
        // 录音停了而我们没收到通知：照平时的规矩，这一段不再当作 Mac 的
        if let state = status?.state, state == .idle || state == .paused, mac?.isClean == true {
            mac?.foreign.append("录音已经被结束（不是 Mac 结束的）")
            mac?.deviceStopped = true
        }
        pump()
        return true
    }

    /// 第三步（你说已经弹起之后）：收尾，给结论
    func sideKeyCheckReleased() async -> SideKeyOutcome {
        guard var test = sideKeyTest, test.phase == .waitingRelease else {
            return SideKeyOutcome(result: .unknown, note: takeSideKeyAbortReason())
        }
        let generation = test.generation
        test.phase = .closing
        test.deadlineUptime = nil
        sideKeyTest = test
        // 让弹起之后的通知到齐
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        guard let done = sideKeyTest, done.generation == generation else {
            return SideKeyOutcome(result: .unknown, note: takeSideKeyAbortReason())
        }
        var result = done.verdict
        var note: String?
        // 当时没看到任何动静，点完「已按下」之后却看到侧键开始了录音：按键晚于点击，前面的结论不作数
        let startedLate = done.handOff.map { !$0.stopped } ?? false
        if SideKeyJudge.pressedLate(verdict: result, startedAfterJudging: startedLate) {
            result = .unknown
            note = "看起来侧键是在点了「已按下」之后才按下去的，这次的结果不作数。\n\n请重做一次：先把侧键按到锁住，再点按钮。"
            Log.write("侧键检查：按键晚于点击，结果不作数")
        }
        let tag = done.tag
        finishSideKeyTest(confirmed: true)

        // 等检查发起的那次收音收完尾（最多 8 秒），好把录音豆现在的情况说清楚
        let waitFrom = ProcessInfo.processInfo.systemUptime
        while ProcessInfo.processInfo.systemUptime - waitFrom < 8, activity.isMacSession || busy {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        if result != .unknown {
            sideKey = result
            UserDefaults.standard.set(tag, forKey: Keys.sideKeyDevice)
            Log.write("侧键检查的结论：\(result.rawValue)")
            changed()
        }
        if note == nil {
            switch activity {
            case .userRecording:
                note = "录音豆现在还在录音：侧键要是还按着，让它弹起就会结束。这段录音归你，Mac 不会动它。"
            case .orphanRecording:
                note = "检查用的那段收音没能正常结束，请在菜单里选择怎么处理。"
            default:
                break
            }
        }
        return SideKeyOutcome(result: result, note: note)
    }

    /// 你在中途点了取消。你人在场，所以照平时的规矩收尾：在「按下侧键」这一步就取消、期间又没有别的动静，
    /// 就由 Mac 结束并删除；点过「已按下」之后，侧键碰过它，只停不删
    func sideKeyCheckCancel() {
        guard let test = sideKeyTest else { return }
        Log.write("侧键检查：你取消了")
        if test.phase == .waitingPress, mac?.keepOnly == Self.sideKeyKeep { mac?.keepOnly = nil }
        finishSideKeyTest(confirmed: true)
    }

    /// 控制器这边中止检查（断线、超时、退出、换设备…）
    private func abortSideKeyCheck(_ why: String) {
        guard sideKeyTest != nil else { return }
        Log.write("侧键检查中止：\(why)")
        finishSideKeyTest(confirmed: false)
        sideKeyAbortReason = why + "\n\n" + sideKeySituation()
        onSideKeyCheckAborted?()
    }

    /// 只把检查的状态清掉（连接已经主动断开、没有收音需要收尾时用）
    private func clearSideKeyTest(reason: String) {
        guard sideKeyTest != nil else { return }
        Log.write("侧键检查中止：\(reason)")
        sideKeyTest = nil
        sideKeyGeneration += 1
        sideKeyAbortReason = reason + "\n\n" + sideKeySituation()
        onSideKeyCheckAborted?()
    }

    /// 检查中止之后录音豆是什么情况，照实说
    private func sideKeySituation() -> String {
        let release = "侧键如果还锁着，请让它弹起。"
        if session == nil {
            if mac != nil || lostSession != nil || journal.openEntry != nil {
                return "连接不在了，测试收音可能还在录：连回后 Mac 会把它结束（保留在录音豆上，不删）；连不回的话，菜单里会提示你。" + release
            }
            return release
        }
        switch activity {
        case .userRecording:
            return "录音豆现在还在录音（侧键锁着）：这段录音归你，Mac 不会动它，让侧键弹起就会结束。"
        case .orphanRecording:
            return "测试收音没能正常结束，请在菜单里选择怎么处理。"
        default:
            if mac != nil {
                return "测试收音马上由 Mac 结束，保留在录音豆上（不删），可以在手机飞书里删掉。" + release
            }
            return release + "测试收音要是留在了录音豆上，可以在手机飞书里删掉。"
        }
    }

    /// 检查中，录音被停掉之后隔了一阵又开始了新录音：侧键按了不止一次
    private func noteSideKeyRestart() {
        guard let test = sideKeyTest, test.handOff?.stopped == true, let at = test.handOffUptime else { return }
        if ProcessInfo.processInfo.systemUptime - at > 2 { sideKeyTest?.restartedLate = true }
    }

    /// 检查结束（做完、取消、中止都走这里）：不再替应用要麦克风，检查发起的那次收音按平时的规矩收尾。
    /// `confirmed` 为 false（没有人在场确认的中止）时，那一段只停不删
    private func finishSideKeyTest(confirmed: Bool) {
        guard let test = sideKeyTest else { return }
        sideKeyTest = nil
        sideKeyGeneration += 1
        // 检查前后侧键都动过：接下来两分钟发起的收音只停不删
        cautiousUntil = Date().addingTimeInterval(120)
        if let m = mac, activity.isMacSession, test.sessionStartedAt == nil || m.startedAt == test.sessionStartedAt {
            if !confirmed, m.keepOnly == nil { mac?.keepOnly = "侧键检查没有做完" }
            // 不等待命时间：没有别的应用在用就马上结束
            endSessionSoon = true
        }
        if activity == .idle { stateCheckAt = Date() }
        refreshDemand(immediate: true)
        pump()
    }

    /// 每半秒看一次：等你点按钮等过了头，或者检查发起的那次收音自己没了，就中止
    private func watchSideKeyTest() {
        guard let test = sideKeyTest else { return }
        if let deadline = test.deadlineUptime, ProcessInfo.processInfo.systemUptime > deadline {
            abortSideKeyCheck("等了两分钟没有继续，检查自动中止了")
        } else if let started = test.sessionStartedAt, test.handOff == nil, test.phase != .closing, mac?.startedAt != started {
            // 没有被交还、却不在了：收音自己结束了（信号太弱提前收尾、一直收不到声音之类）
            abortSideKeyCheck("测试收音意外结束了，多半是信号不稳")
        }
    }
}
