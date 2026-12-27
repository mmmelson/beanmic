// SPDX-License-Identifier: Apache-2.0

import Foundation
import OpenBeanKit

// MARK: - 这段录音是谁的
//
// 录音豆上有两种录音：
//   · 你的录音：按侧键录的。Mac 永远不停、不删、不改。
//   · Mac 的临时收音：有应用要用麦克风时，Mac 发命令让录音豆开始录（实时音频只能从正在录的文件里取）。
//     用完由 Mac 结束并删除，否则每次听写都会变成一条飞书妙记。
//
// 删除不可恢复，所以规则只有一条：**说不清是谁的，就当作是你的。**
// Mac 只在整条证据链完整时才删：是自己发的开始命令、开始前没在录、录音豆为它新建了文件、
// 期间连接没断过、没有任何不是自己引起的录音事件、是自己发的结束命令，
// 而且删之前设备上这个文件的时长、起止时间和这次收音对得上。
//
// 归属条件参考了两处真机验证过的实现：上游 openbean 的 `DictationDeletePolicy`，
// 以及 mas-works/BeanMic 的会话状态机（双向时长核对、收尾时间一致性）。

/// 「需处理」的那段录音（上次的临时收音没有正常收尾、录音豆却还在录），你可以怎么处理
enum OrphanChoice: Equatable, Sendable {
    /// 这是我按侧键录的：继续录，Mac 不碰
    case mine
    /// 由 Mac 结束它，录音保留
    case stopKeep
    /// 由 Mac 结束它并删除
    case stopDelete
}

/// `18/82`（录音控制）帧里的动作：载荷第一个字节
enum RecordVerb: Equatable, Sendable {
    case start, pause, stop
    case other(UInt8?)

    init(firstPayloadByte b: UInt8?) {
        switch b {
        case 0x01: self = .start
        case 0x02: self = .pause
        case 0x00: self = .stop
        default: self = .other(b)
        }
    }
}

/// 一帧 `18/82` 是我们自己命令引起的，还是录音豆主动发来的（有人按了侧键，或设备自己停了）
enum RecordSignal: Equatable, Sendable {
    /// 我们自己命令的回包
    case ack(RecordVerb)
    /// 紧跟在回包后面、动作相同的那一帧：同一条命令引出的状态通知
    case echo(RecordVerb)
    /// 不是我们引起的
    case push(RecordVerb)

    var isForeign: Bool {
        if case .push = self { return true }
        return false
    }
}

/// 区分回包和主动通知。
///
/// 真机记录：
/// - 每条命令回一帧，载荷是「命令字节 + 主机帧的校验字节」共 2 字节（04.82、04.92 都是）。
/// - 侧键结束录音时，录音豆主动发一帧 10 字节载荷、首字节 `00` 的通知（04.82）。
/// - 04.92 上，Mac 自己发的结束命令也会引出这帧通知：回包之后约 0.12 秒到
///   （2026-12-25 实测，载荷 `00 01 0B 00 00 00 00 00 00 00`）。开始、暂停没有这样的第二帧。
///
/// 规则：
/// 1. 我们发过、还没等到回包的命令里，有动作相同的 → 这一帧是它的回包（不看长短）。
/// 2. 否则，如果动作和刚刚确认的那条命令相同，而且还在回声时限内 → 当作那条命令的回声，只认一帧。
///    回包和通知谁先到都一样：先到的算回包，后到的算回声。
/// 3. 其余都不是我们引起的。
///
/// 回声时限按动作分：
/// - 结束：2 秒。我们的结束命令已经生效，这之后不可能再有一次「侧键结束」，放宽没有风险；
///   放窄了反而会把正常的通知当成侧键事件，结果每次收音都不敢删。
/// - 开始、暂停：0.25 秒。实测没有第二帧，留这一点只为防备别的固件；
///   开始之后的「开始」通知可能正是有人按了侧键，所以不能放宽。
struct RecordFrameClassifier {
    /// 回包最晚多久到（命令本身 6 秒超时，多留一点）
    static let ackWindow: TimeInterval = 8

    static func echoWindow(for verb: RecordVerb) -> TimeInterval {
        verb == .stop ? 2.0 : 0.25
    }

    private var pending: [(verb: RecordVerb, at: Date)] = []
    private var lastAck: (verb: RecordVerb, at: Date)?

    mutating func willSend(_ verb: RecordVerb, at now: Date) {
        pending.append((verb, now))
    }

    mutating func classify(payload: [UInt8], at now: Date) -> RecordSignal {
        let verb = RecordVerb(firstPayloadByte: payload.first)
        pending.removeAll { now.timeIntervalSince($0.at) > Self.ackWindow }
        if let index = pending.firstIndex(where: { $0.verb == verb }) {
            pending.remove(at: index)
            lastAck = (verb, now)
            return .ack(verb)
        }
        if let last = lastAck, last.verb == verb, now.timeIntervalSince(last.at) <= Self.echoWindow(for: verb) {
            lastAck = nil
            return .echo(verb)
        }
        return .push(verb)
    }

    mutating func reset() {
        pending.removeAll()
        lastAck = nil
    }
}

/// 一次 Mac 临时收音留下的证据，边收音边记
struct MacSession: Equatable {
    /// 发开始命令的时刻
    var startedAt: Date
    /// 发暂停命令（收音结束）的时刻
    var endedAt: Date?
    /// 录音豆为这次收音新建的文件（`1A/06` 通知的）。没收到通知就是 nil
    var fileId: UInt32?
    /// 发开始命令前最近一次读到的设备文件；没读过是 nil
    var filesBefore: Set<UInt32>?
    /// 发开始命令前录音豆在不在录；没读到是 nil
    var recordingBeforeStart: Bool?
    /// 开始命令得到了回包。按事件到达的先后记：新文件通知要是到得比回包还早，就不是这条命令引起的
    /// （录音豆先回包，再过大半秒才报新文件）
    var startAcked = false
    /// 期间不是我们引起的录音事件。非空就不再是「Mac 的临时收音」
    var foreign: [String] = []
    /// 录音已经被别人停了（收到了不是我们发的结束 / 暂停 / 关闭通知）
    var deviceStopped = false
    /// 期间连接断过几次
    var linkGaps = 0
    /// 我们的结束命令得到了回包
    var stoppedByUs = false
    /// 结束后录音豆报告关闭的文件（`1A/0A`）
    var doneFileId: UInt32?
    /// 这一段只停不删的原因（刚有人动过侧键、做过重点标记……）
    var keepOnly: String?
    /// 你在菜单里选了「保留这次收音的录音」
    var keptByUser = false

    var isClean: Bool { foreign.isEmpty }

    init(startedAt: Date) { self.startedAt = startedAt }
}

enum Disposal: Equatable {
    case delete(fileId: UInt32)
    case keep(reason: String)
}

extension MacSession {
    /// 收音结束之后，光看这次收音自己的记录：这段临时录音删不删。
    /// 判定可删的还要在真正删除前，用设备上的文件再核一次（`TempFileCheck`）。
    func verdict() -> Disposal {
        guard foreign.isEmpty else { return .keep(reason: "收音期间有别的录音操作：" + foreign.joined(separator: "、")) }
        if keptByUser { return .keep(reason: "你选择了保留") }
        if let keepOnly { return .keep(reason: keepOnly) }
        guard linkGaps == 0 else { return .keep(reason: "收音中连接断过，期间发生了什么无法确认") }
        guard recordingBeforeStart == false else { return .keep(reason: "开始前录音豆就在录音，或读不到状态") }
        guard stoppedByUs else { return .keep(reason: "结束命令没有得到确认") }
        guard endedAt != nil else { return .keep(reason: "没有记录到结束时刻") }
        guard let id = fileId else { return .keep(reason: "录音豆没有通知新建了哪个文件") }
        if let before = filesBefore, before.contains(id) { return .keep(reason: "这个文件在开始之前就存在") }
        if let done = doneFileId, done != id { return .keep(reason: "结束的文件（\(done)）不是开始时新建的（\(id)）") }
        return .delete(fileId: id)
    }
}

/// 删除之前，用设备上的文件信息核对「这就是那次临时收音、而且里面没有别的内容」
enum TempFileCheck {
    /// 允许的误差：3 秒，加会话时长的 3%（发命令、回包、录音豆启动都要时间）
    static func tolerance(session: TimeInterval) -> TimeInterval { 3 + max(0, session) * 0.03 }

    /// 对得上返回 nil，否则返回对不上的原因
    static func mismatch(file: RecordingFile, startedAt: Date, endedAt: Date) -> String? {
        let session = endedAt.timeIntervalSince(startedAt)
        guard session >= 0 else { return "结束时刻早于开始时刻" }
        let allowed = tolerance(session: session)
        let device = file.durationSeconds
        if abs(device - session) > allowed {
            return String(format: "设备上 %.1f 秒，这次收音 %.1f 秒，对不上", device, session)
        }
        if let end = file.endTime {
            // 收尾时间是 0：文件还开着
            if end == 0 { return "这个文件还没有收尾" }
            if end < file.id { return "文件的结束时间早于开始时间" }
            // 起止时间差和时长一致，说明是一段连续的录音（没有暂停后续写别的内容）
            if abs(Double(end - file.id) - device) > allowed {
                return String(format: "文件起止相隔 %d 秒，时长却是 %.1f 秒，不是一段连续的录音", end - file.id, device)
            }
        }
        return nil
    }
}

// MARK: - 落盘的记录
//
// 应用可能在收音中途崩溃、被强退，或者删除那一步没来得及做（连接正好断了）。
// 这份记录让下次连上时还能分清：哪些文件是 Mac 自己的临时收音（可以补删），
// 哪些说不清（保留），以及哪些是你的录音、正在等手机同步。

struct Journal: Codable, Equatable {
    struct Entry: Codable, Equatable {
        enum State: String, Codable {
            /// 已经发了开始命令，还没走完结束流程
            case open
            /// 结束流程走完、判定可以删，还没删
            case pendingDelete
        }
        var fileId: UInt32?
        var startedAt: Date
        var endedAt: Date?
        var state: State
        /// 删除失败过几次
        var attempts: Int?
    }

    /// 删除最多试几次
    static let maxDeleteAttempts = 3
    /// 刚结束的录音可能还没出现在文件列表里：这么久之内列表里找不到也先不放弃
    static let listingGrace: TimeInterval = 120

    var entries: [Entry] = []
    /// 你的录音（等手机同步）各自让出蓝牙到什么时候。键是文件号
    var yieldUntil: [String: Date] = [:]
    /// 这份记录是哪一颗录音豆的（序列号）。文件号只在同一颗上才有意义，
    /// 所以换一颗的时候这份记录会另存起来、换回来再接着用（见 `JournalStore.switchDevice`）
    var device: String?

    /// 没走完结束流程的那次收音（正在进行，或者上次崩溃、强退、中途断线留下的）
    var openEntry: Entry? { entries.last { $0.state == .open } }

    /// 还有没做完的事：没收尾的收音、等着删的临时收音、等手机同步的录音
    var hasUnfinishedBusiness: Bool { !entries.isEmpty || !yieldUntil.isEmpty }

    mutating func begin(at date: Date) {
        entries.removeAll { $0.state == .open }
        entries.append(Entry(fileId: nil, startedAt: date, endedAt: nil, state: .open, attempts: nil))
    }

    mutating func noteFile(_ id: UInt32) {
        guard let i = entries.lastIndex(where: { $0.state == .open }) else { return }
        entries[i].fileId = id
    }

    /// 结束流程走完了。要删的转成待删除，等删除成功再 `forget`；保留的直接不再记
    mutating func close(_ disposal: Disposal, endedAt: Date) {
        guard let i = entries.lastIndex(where: { $0.state == .open }) else { return }
        switch disposal {
        case let .delete(fileId):
            entries[i].fileId = fileId
            entries[i].endedAt = endedAt
            entries[i].state = .pendingDelete
        case .keep:
            entries.remove(at: i)
        }
    }

    /// 不再当作 Mac 的临时收音（交给你了，或者说不清）
    mutating func abandonOpen() {
        entries.removeAll { $0.state == .open }
    }

    mutating func forget(fileId: UInt32) {
        entries.removeAll { $0.fileId == fileId }
    }

    func pendingDelete(fileId: UInt32) -> Entry? {
        entries.first { $0.state == .pendingDelete && $0.fileId == fileId }
    }

    /// 记一次删除失败。返回 true 表示还可以再试
    mutating func noteDeleteFailure(fileId: UInt32) -> Bool {
        guard let i = entries.firstIndex(where: { $0.state == .pendingDelete && $0.fileId == fileId }) else { return false }
        let attempts = (entries[i].attempts ?? 0) + 1
        if attempts >= Self.maxDeleteAttempts {
            entries.remove(at: i)
            return false
        }
        entries[i].attempts = attempts
        return true
    }

    /// 判定可以删、还没删的文件里，现在仍然可以安全删除的。
    /// 设备上已经没有的（被手机同步走了）顺手清掉记录；和设备上的文件对不上的不删，也不再记。
    mutating func retryableDeletes(files: [RecordingFile], now: Date) -> [UInt32] {
        var result: [UInt32] = []
        var kept: [Entry] = []
        for e in entries {
            guard e.state == .pendingDelete else { kept.append(e); continue }
            guard let id = e.fileId, let ended = e.endedAt else { continue }
            guard let file = files.first(where: { $0.id == id }) else {
                // 刚结束的文件可能还没列出来，先留着
                if now.timeIntervalSince(ended) < Self.listingGrace { kept.append(e) }
                continue
            }
            if TempFileCheck.mismatch(file: file, startedAt: e.startedAt, endedAt: ended) == nil {
                result.append(id)
                kept.append(e)
            }
        }
        entries = kept
        return result
    }

    /// 设备上属于你、已经录完、还没被手机同步走的录音：
    /// 列表里除了 Mac 自己记着的临时收音、以及还没收尾（正在录）的文件之外的全部
    func userFiles(in files: [RecordingFile]) -> [RecordingFile] {
        let mine = Set(entries.compactMap(\.fileId))
        return files.filter { !mine.contains($0.id) && $0.endTime != 0 }
    }

    /// 录音豆正在录音，而记录里有一次没走完结束流程的收音：现在录着的还是不是那一段
    enum Standing: Equatable {
        /// 列表表明就是它：它还没收尾，而且还在长
        case same
        /// 说不清（刚开始的录音大约一分钟后才出现在列表里）：只能请你决定
        case unknown
        /// 不是它了。附带原因
        case gone(String)
    }

    /// 正在录的文件最久多长时间会更新进列表一次（实测约一分钟），多留些余量
    static let listingLag: TimeInterval = 180
    /// 一次收音最久能有多长：04.92 录满 6 小时会自己换一个文件接着录
    static let longestSession: TimeInterval = 6 * 3600

    /// 用设备上的文件列表判断。
    ///
    /// 两头都只认看得见的证据：
    ///   · 说「就是它」：之后 Mac 会不问你就把它停掉，所以要列表明确标着它没收尾、没收尾的只有它一个、
    ///     它还在长、时长不比这次收音还长、记录也不太旧。
    ///   · 说「不是它了」：之后这段录音归你、Mac 再也不碰，要是说错了，Mac 自己开的录音就没人停了。
    ///     所以要列表里看得到它已经收尾，或者看得到另一个更新的文件正在写。
    ///   · 列表里找不到它不算证据（刚开始的录音约一分钟后才列出来，列表也可能没读全）：算说不清，请你决定。
    ///
    /// 依据（PROTOCOL 第 7、11 节和 2026-12-25 的真机记录）：文件号是开始那一刻的 unix 秒；
    /// 正在录的文件大约一分钟后出现在列表里，之后时长每分钟更新；收尾后带上结束时间。
    static func standing(of entry: Entry, files: [RecordingFile], now: Date) -> Standing {
        let age = now.timeIntervalSince(entry.startedAt)
        let mac = now.timeIntervalSince1970

        /// 列表里看起来「现在正在写」的文件：没有结束时间，而且内容一直写到了最近
        func live(_ file: RecordingFile, deviceNow: Double) -> Bool {
            if let end = file.endTime, end != 0 { return false }
            return deviceNow - (Double(file.id) + file.durationSeconds) <= listingLag
        }
        /// 列表明确标着没有收尾的文件（旧固件的列表不带结束时间，这里就是空的）
        let unfinished = files.filter { $0.endTime == 0 }

        if let id = entry.fileId {
            // 知道文件号：录音豆的钟和电脑的钟差多少可以现算（文件号是它的钟，开始时刻是电脑的钟）
            let deviceNow = mac + (Double(id) - entry.startedAt.timeIntervalSince1970)
            if let file = files.first(where: { $0.id == id }) {
                if let end = file.endTime, end != 0 {
                    // 它已经收尾了，现在录着的不会是它。刚收尾的先不下结论：列表和录音状态可能差着一拍
                    return deviceNow - Double(end) > 120 ? .gone("那段录音早就收尾了") : .unknown
                }
                // 没收尾、可是内容很久没长：可能被暂停了，也可能只是列表没更新。说不清
                guard live(file, deviceNow: deviceNow) else { return .unknown }
                guard file.endTime == 0, unfinished.count == 1,
                      file.durationSeconds <= age + 10, age <= longestSession else { return .unknown }
                return .same
            }
            // 列表里没有它，却看得到一个更新的文件正在写
            if files.contains(where: { $0.id > id && live($0, deviceNow: deviceNow) }) {
                return .gone("现在录着的是另一个更新的文件")
            }
            return .unknown
        }

        // 不知道文件号（开始命令发出后还没等到通知就断了）：只能拿正在写的文件的开始时刻和记录对
        let writing = files.filter { live($0, deviceNow: mac) }
        if let current = writing.max(by: { $0.id < $1.id }) {
            let offset = Double(current.id) - entry.startedAt.timeIntervalSince1970
            if offset >= -5, offset <= 15 {
                return current.endTime == 0 && unfinished.count == 1 && current.durationSeconds <= age + 10
                    && age <= longestSession ? .same : .unknown
            }
            // 差得很远才下结论；差一点可能只是两边的钟不准
            return abs(offset) > 120 ? .gone("现在录着的那段不是那个时候开始的") : .unknown
        }
        return .unknown
    }
}

// MARK: - 把蓝牙让给手机
//
// 录音豆同一时间只让一台设备连着。你的录音要靠手机飞书同步，所以设备上有你的新录音、
// 而 Mac 上又没有应用在用麦克风时，Mac 主动断开，把连接让出来；
// 录音被同步走（从设备上消失）或者等够了时间，Mac 再回来。

extension Journal {
    /// 一条新录音最多让多久
    static let yieldWindow: TimeInterval = 30 * 60

    /// 记下现在设备上的用户录音：新出现的给一个让出期限，已经不在设备上的清掉
    mutating func noteUserFiles(_ ids: [UInt32], now: Date) {
        let present = Set(ids.map(String.init))
        yieldUntil = yieldUntil.filter { present.contains($0.key) }
        for key in present where yieldUntil[key] == nil {
            yieldUntil[key] = now.addingTimeInterval(Self.yieldWindow)
        }
    }

    /// 现在该不该让：还有没到期限的用户录音
    func shouldYield(now: Date) -> Bool {
        yieldUntil.values.contains { $0 > now }
    }

    /// 最晚让到什么时候
    func yieldDeadline(now: Date) -> Date? {
        yieldUntil.values.filter { $0 > now }.max()
    }

    /// 手动「让给手机同步」：所有待同步录音重新计时
    mutating func restartYield(now: Date) {
        for key in yieldUntil.keys { yieldUntil[key] = now.addingTimeInterval(Self.yieldWindow) }
    }

    /// 手动「现在就连回来」：这些录音不再触发让出
    mutating func stopYielding() {
        for key in yieldUntil.keys { yieldUntil[key] = .distantPast }
    }

    /// 让出期间第几次回来看一眼之前等多久（秒）：先勤后疏
    static func probeDelay(attempt: Int) -> TimeInterval {
        let steps: [TimeInterval] = [45, 90, 180, 300]
        return steps[min(max(attempt, 0), steps.count - 1)]
    }
}

/// 记录文件的读写。
///
/// 记录是跟着录音豆走的（文件号只在同一颗上才有意义）。换一颗的时候，手上这份不丢：
/// 有没做完的事（没收尾的收音、等着删的、等手机同步的）就按那一颗另存一份，换回来时接着用。
final class JournalStore {
    private let url: URL
    private(set) var journal: Journal
    /// 启动时发现记录文件读不懂：已经改名留在旁边（值是留底的位置）。读不懂不等于没有记录，不能悄悄当成空的
    private(set) var unreadableBackup: URL?
    /// 最近一次落盘没成功
    private(set) var lastWriteFailed = false

    init(url: URL) {
        self.url = url
        guard let data = try? Data(contentsOf: url) else {
            journal = Journal()
            return
        }
        if let decoded = try? Self.decoder.decode(Journal.self, from: data) {
            journal = decoded
        } else {
            let backup = url.deletingPathExtension().appendingPathExtension("unreadable.json")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.moveItem(at: url, to: backup)
            unreadableBackup = backup
            journal = Journal()
        }
    }

    /// 改完立即落盘
    func update(_ change: (inout Journal) -> Void) {
        let before = journal
        change(&journal)
        guard journal != before else { return }
        lastWriteFailed = !Self.write(journal, to: url)
    }

    /// 另一颗录音豆的记录存在哪里。文件名用序列号的摘要：序列号是设备报上来的，不直接拿来拼路径
    func parkedURL(for serial: String) -> URL {
        url.deletingLastPathComponent().appendingPathComponent("journal-\(DeviceTag.digest(serial.lowercased())).json")
    }

    /// 换成 `serial` 那一颗的记录（nil：还不知道接下来是哪一颗）。
    /// 返回值：手上那份是不是另存了、有没有取回以前存下的
    @discardableResult
    func switchDevice(to serial: String?) -> (parked: Bool, restored: Bool) {
        let current = journal.device
        if current == serial { return (false, false) }
        if let current, let serial, current.caseInsensitiveCompare(serial) == .orderedSame { return (false, false) }
        if current == nil, journal.hasUnfinishedBusiness {
            // 还没写明归属的记录（旧版本留下的）：归给这一颗
            update { $0.device = serial }
            return (false, false)
        }
        var parked = false
        if let current, journal.hasUnfinishedBusiness {
            parked = Self.write(journal, to: parkedURL(for: current))
            // 另存没成功就不换：宁可这份记录留在手上
            guard parked else { return (false, false) }
        }
        var next = Journal()
        var restored = false
        if let serial {
            let from = parkedURL(for: serial)
            if let data = try? Data(contentsOf: from), let saved = try? Self.decoder.decode(Journal.self, from: data) {
                next = saved
                restored = true
                try? FileManager.default.removeItem(at: from)
            }
            next.device = serial
        }
        journal = next
        lastWriteFailed = !Self.write(journal, to: url)
        return (parked, restored)
    }

    @discardableResult
    private static func write(_ journal: Journal, to url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(journal).write(to: url, options: .atomic)
            // 里面有序列号和录音的时间，只给自己看
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return true
        } catch {
            return false
        }
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}
