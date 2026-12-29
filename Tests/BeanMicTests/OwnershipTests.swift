// SPDX-License-Identifier: Apache-2.0

import Foundation
import OpenBeanKit
import Testing
@testable import BeanMic

// 这些测试覆盖「这段录音是谁的、能不能删」的全部纯逻辑。
// 帧的形状取自真机记录：命令回包载荷 2 字节（04.82、04.92），「录音已结束」的通知载荷 10 字节、首字节 00
// （04.82 上见于侧键结束；04.92 上 Mac 自己的结束命令也会引出它）。

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

private func ack(_ verb: UInt8) -> [UInt8] { [verb, 0x9B] }
private func push(_ verb: UInt8) -> [UInt8] { [verb, 0, 0, 0, 0, 0, 0, 0, 0, 0] }

@Suite("录音控制帧：回包还是侧键")
struct RecordFrameClassifierTests {
    @Test("自己发的命令，回包不算外来事件")
    func ownCommandsAreAcks() {
        var c = RecordFrameClassifier()
        c.willSend(.start, at: t0)
        #expect(c.classify(payload: ack(0x01), at: t0 + 0.05) == .ack(.start))
        c.willSend(.pause, at: t0 + 10)
        c.willSend(.stop, at: t0 + 10.1)
        #expect(c.classify(payload: ack(0x02), at: t0 + 10.05) == .ack(.pause))
        #expect(c.classify(payload: ack(0x00), at: t0 + 10.15) == .ack(.stop))
    }

    @Test("没发命令时收到的都是外来事件")
    func unsolicitedFramesArePushes() {
        var c = RecordFrameClassifier()
        #expect(c.classify(payload: push(0x00), at: t0) == .push(.stop))
        #expect(c.classify(payload: push(0x01), at: t0 + 1) == .push(.start))
        #expect(c.classify(payload: ack(0x00), at: t0 + 2) == .push(.stop))
        #expect(c.classify(payload: [], at: t0 + 3) == .push(.other(nil)))
        #expect(c.classify(payload: [0x07], at: t0 + 4) == .push(.other(0x07)))
    }

    @Test("收音中侧键弹起：结束通知被认出来")
    func buttonStopDuringSession() {
        var c = RecordFrameClassifier()
        c.willSend(.start, at: t0)
        #expect(c.classify(payload: ack(0x01), at: t0 + 0.05) == .ack(.start))
        #expect(c.classify(payload: push(0x00), at: t0 + 30).isForeign)
    }

    @Test("04.92 真机上 Mac 结束录音：先回包，约 0.12 秒后再来一帧「录音已结束」，都不算外来事件")
    func ownStopOnFirmware0492() {
        var c = RecordFrameClassifier()
        c.willSend(.pause, at: t0)
        #expect(c.classify(payload: [0x02, 0x9D], at: t0 + 0.04) == .ack(.pause))
        c.willSend(.stop, at: t0 + 0.05)
        #expect(c.classify(payload: [0x00, 0x9B], at: t0 + 0.10) == .ack(.stop))
        #expect(c.classify(payload: [0x00, 0x01, 0x0B, 0, 0, 0, 0, 0, 0, 0], at: t0 + 0.22) == .echo(.stop))
        // 之后再来的结束通知就不是这条命令引出的了
        #expect(c.classify(payload: push(0x00), at: t0 + 0.6) == .push(.stop))
    }

    @Test("回包和通知谁先到都一样：先到的算回包，后到的算回声，第三帧才是外来的")
    func ackAndNoticeInEitherOrder() {
        var c = RecordFrameClassifier()
        c.willSend(.stop, at: t0)
        #expect(c.classify(payload: push(0x00), at: t0 + 0.02) == .ack(.stop))
        #expect(c.classify(payload: ack(0x00), at: t0 + 0.04) == .echo(.stop))
        #expect(c.classify(payload: push(0x00), at: t0 + 0.06) == .push(.stop))
    }

    @Test("动作不同的通知不会被当成回包")
    func differentVerbIsNotAnAck() {
        var c = RecordFrameClassifier()
        c.willSend(.start, at: t0)
        // 开始命令还没回，先来了一帧「结束」：不是回包
        #expect(c.classify(payload: push(0x00), at: t0 + 0.01) == .push(.stop))
        #expect(c.classify(payload: ack(0x01), at: t0 + 0.05) == .ack(.start))
    }

    @Test("结束命令的通知来得慢一点也认得出，过了 2 秒就不算了")
    func stopEchoWindow() {
        var slow = RecordFrameClassifier()
        slow.willSend(.stop, at: t0)
        #expect(slow.classify(payload: ack(0x00), at: t0 + 0.05) == .ack(.stop))
        #expect(slow.classify(payload: push(0x00), at: t0 + 1.5) == .echo(.stop))

        var late = RecordFrameClassifier()
        late.willSend(.stop, at: t0)
        #expect(late.classify(payload: ack(0x00), at: t0 + 0.05) == .ack(.stop))
        let after = RecordFrameClassifier.echoWindow(for: .stop) + 0.1
        #expect(late.classify(payload: push(0x00), at: t0 + 0.05 + after) == .push(.stop))
    }

    @Test("开始命令确认之后的「开始」通知：只有紧跟着的那一帧算回声，稍晚一点就当作有人按了侧键")
    func startEchoWindowStaysNarrow() {
        var c = RecordFrameClassifier()
        c.willSend(.start, at: t0)
        #expect(c.classify(payload: ack(0x01), at: t0 + 0.05) == .ack(.start))
        #expect(c.classify(payload: push(0x01), at: t0 + 0.10) == .echo(.start))
        #expect(c.classify(payload: push(0x01), at: t0 + 0.12) == .push(.start))

        var pressed = RecordFrameClassifier()
        pressed.willSend(.start, at: t0)
        #expect(pressed.classify(payload: ack(0x01), at: t0 + 0.05) == .ack(.start))
        #expect(pressed.classify(payload: push(0x01), at: t0 + 0.6).isForeign)
        #expect(RecordFrameClassifier.echoWindow(for: .start) <= 0.25)
        #expect(RecordFrameClassifier.echoWindow(for: .pause) <= 0.25)
    }

    @Test("命令超时很久之后才来的帧不再算回包")
    func staleCommandExpires() {
        var c = RecordFrameClassifier()
        c.willSend(.start, at: t0)
        #expect(c.classify(payload: ack(0x01), at: t0 + RecordFrameClassifier.ackWindow + 1) == .push(.start))
    }

    @Test("重新连接后清空")
    func resetForgetsPending() {
        var c = RecordFrameClassifier()
        c.willSend(.stop, at: t0)
        c.reset()
        #expect(c.classify(payload: ack(0x00), at: t0 + 0.05) == .push(.stop))
    }
}

@Suite("临时收音删不删")
struct MacSessionVerdictTests {
    /// 一次完全正常的收音
    private func cleanSession() -> MacSession {
        var m = MacSession(startedAt: t0)
        m.endedAt = t0 + 30
        m.fileId = 1_800_000_001
        m.filesBefore = [1_700_000_000]
        m.recordingBeforeStart = false
        m.stoppedByUs = true
        m.doneFileId = 1_800_000_001
        return m
    }

    private func isKept(_ m: MacSession) -> Bool {
        if case .keep = m.verdict() { return true }
        return false
    }

    @Test("证据完整才删")
    func cleanSessionIsDeleted() {
        #expect(cleanSession().verdict() == .delete(fileId: 1_800_000_001))
    }

    @Test("没等到文件关闭通知、没读过文件列表也可以删（其余证据齐全）")
    func optionalEvidence() {
        var m = cleanSession()
        m.doneFileId = nil
        m.filesBefore = nil
        #expect(m.verdict() == .delete(fileId: 1_800_000_001))
    }

    @Test("期间有任何外来录音事件就保留")
    func foreignEventKeeps() {
        var m = cleanSession()
        m.foreign = ["录音被结束"]
        #expect(isKept(m))
    }

    @Test("你选择保留、刚动过侧键都保留")
    func explicitKeeps() {
        var a = cleanSession()
        a.keptByUser = true
        #expect(isKept(a))
        var b = cleanSession()
        b.keepOnly = "刚有人动过侧键，这一段只停不删"
        #expect(b.verdict() == .keep(reason: "刚有人动过侧键，这一段只停不删"))
    }

    @Test("连接断过就保留")
    func linkGapKeeps() {
        var m = cleanSession()
        m.linkGaps = 1
        #expect(isKept(m))
    }

    @Test("开始前在录音、或读不到状态就保留")
    func recordingBeforeStartKeeps() {
        var a = cleanSession()
        a.recordingBeforeStart = true
        #expect(isKept(a))
        var b = cleanSession()
        b.recordingBeforeStart = nil
        #expect(isKept(b))
    }

    @Test("结束命令没确认、没有结束时刻就保留")
    func unconfirmedStopKeeps() {
        var a = cleanSession()
        a.stoppedByUs = false
        #expect(isKept(a))
        var b = cleanSession()
        b.endedAt = nil
        #expect(isKept(b))
    }

    @Test("录音豆没通知新文件就保留（不靠猜）")
    func unknownFileKeeps() {
        var m = cleanSession()
        m.fileId = nil
        #expect(isKept(m))
    }

    @Test("文件在开始前就存在、或关闭的不是同一个文件就保留")
    func wrongFileKeeps() {
        var a = cleanSession()
        a.filesBefore = [1_800_000_001]
        #expect(isKept(a))
        var b = cleanSession()
        b.doneFileId = 1_799_999_999
        #expect(isKept(b))
        var c = cleanSession()
        c.doneFileId = 0
        #expect(isKept(c))
    }
}

@Suite("删除前核对设备上的文件")
struct TempFileCheckTests {
    private let id: UInt32 = 1_800_000_001

    private func file(seconds: Double, end: UInt32?) -> RecordingFile {
        RecordingFile(id: id, endTime: end, durationMs: UInt32(seconds * 1000))
    }

    @Test("时长和起止时间都对得上")
    func matches() {
        #expect(TempFileCheck.mismatch(file: file(seconds: 29.2, end: id + 29), startedAt: t0, endedAt: t0 + 30) == nil)
        // 没有结束时间的列表格式：只核时长
        #expect(TempFileCheck.mismatch(file: file(seconds: 29.2, end: nil), startedAt: t0, endedAt: t0 + 30) == nil)
    }

    @Test("设备上的录音比这次收音长：里面有别的内容")
    func tooLong() {
        #expect(TempFileCheck.mismatch(file: file(seconds: 120, end: id + 120), startedAt: t0, endedAt: t0 + 30) != nil)
    }

    @Test("设备上的录音比这次收音短得多：不是这一段")
    func tooShort() {
        #expect(TempFileCheck.mismatch(file: file(seconds: 5, end: id + 5), startedAt: t0, endedAt: t0 + 60) != nil)
    }

    @Test("文件还没收尾、结束早于开始：不删")
    func unfinished() {
        #expect(TempFileCheck.mismatch(file: file(seconds: 30, end: 0), startedAt: t0, endedAt: t0 + 30) != nil)
        #expect(TempFileCheck.mismatch(file: file(seconds: 30, end: id - 5), startedAt: t0, endedAt: t0 + 30) != nil)
    }

    @Test("起止相隔和时长不一致：暂停后续写过，不是一段连续的录音")
    func notContinuous() {
        #expect(TempFileCheck.mismatch(file: file(seconds: 30, end: id + 300), startedAt: t0, endedAt: t0 + 30) != nil)
    }

    @Test("允许的误差：3 秒起步，随会话变长而放宽")
    func toleranceScales() {
        #expect(TempFileCheck.tolerance(session: 0) == 3)
        #expect(abs(TempFileCheck.tolerance(session: 10) - 3.3) < 1e-9)
        #expect(abs(TempFileCheck.tolerance(session: 7200) - 219) < 1e-9)
        // 两小时的会议，差 100 秒以内算对得上
        #expect(TempFileCheck.mismatch(file: file(seconds: 7100, end: id + 7100), startedAt: t0, endedAt: t0 + 7200) == nil)
        #expect(TempFileCheck.mismatch(file: file(seconds: 6900, end: id + 6900), startedAt: t0, endedAt: t0 + 7200) != nil)
    }

    @Test("结束时刻早于开始时刻：不删")
    func negativeSession() {
        #expect(TempFileCheck.mismatch(file: file(seconds: 1, end: id + 1), startedAt: t0, endedAt: t0 - 5) != nil)
    }
}

@Suite("落盘的记录")
struct JournalTests {
    private func file(_ id: UInt32, seconds: Double, closed: Bool = true) -> RecordingFile {
        RecordingFile(id: id, endTime: closed ? id + UInt32(seconds) : 0, durationMs: UInt32(seconds * 1000))
    }

    @Test("正常收尾：开始 → 记下文件 → 判定可删 → 删除成功后不再记")
    func normalLifecycle() {
        var j = Journal()
        j.begin(at: t0)
        #expect(j.openEntry != nil)
        j.noteFile(100)
        #expect(j.openEntry?.fileId == 100)
        j.close(.delete(fileId: 100), endedAt: t0 + 30)
        #expect(j.openEntry == nil)
        #expect(j.pendingDelete(fileId: 100)?.endedAt == t0 + 30)
        j.forget(fileId: 100)
        #expect(j.entries.isEmpty)
    }

    @Test("判定保留的不再记；交还给你的不再记")
    func keptOrAbandoned() {
        var j = Journal()
        j.begin(at: t0)
        j.noteFile(100)
        j.close(.keep(reason: "x"), endedAt: t0 + 30)
        #expect(j.entries.isEmpty)
        j.begin(at: t0)
        j.abandonOpen()
        #expect(j.entries.isEmpty)
    }

    @Test("同一时间只有一次进行中的收音；待删除的不受影响")
    func singleOpenEntry() {
        var j = Journal()
        j.begin(at: t0)
        j.noteFile(100)
        j.close(.delete(fileId: 100), endedAt: t0 + 10)
        j.begin(at: t0 + 20)
        j.begin(at: t0 + 40)
        #expect(j.entries.filter { $0.state == .open }.count == 1)
        #expect(j.openEntry?.startedAt == t0 + 40)
        #expect(j.pendingDelete(fileId: 100) != nil)
    }

    @Test("待删除：文件还在且对得上才删")
    func retryableDeletes() {
        var j = Journal()
        j.begin(at: t0)
        j.noteFile(100)
        j.close(.delete(fileId: 100), endedAt: t0 + 30)
        // 对得上
        #expect(j.retryableDeletes(files: [file(100, seconds: 29)], now: t0 + 40) == [100])
        #expect(j.pendingDelete(fileId: 100) != nil)
        // 对不上（文件比收音长得多）：不删，也不再记
        #expect(j.retryableDeletes(files: [file(100, seconds: 600)], now: t0 + 40).isEmpty)
        #expect(j.entries.isEmpty)
    }

    @Test("待删除：刚结束时列表里还没有就先留着，过了宽限期才放弃")
    func missingFromListing() {
        var j = Journal()
        j.begin(at: t0)
        j.noteFile(100)
        j.close(.delete(fileId: 100), endedAt: t0 + 30)
        #expect(j.retryableDeletes(files: [], now: t0 + 40).isEmpty)
        #expect(j.pendingDelete(fileId: 100) != nil)
        #expect(j.retryableDeletes(files: [], now: t0 + 30 + Journal.listingGrace + 1).isEmpty)
        #expect(j.entries.isEmpty)
    }

    @Test("删除失败最多试三次")
    func deleteAttempts() {
        var j = Journal()
        j.begin(at: t0)
        j.noteFile(100)
        j.close(.delete(fileId: 100), endedAt: t0 + 30)
        let first = j.noteDeleteFailure(fileId: 100)
        let second = j.noteDeleteFailure(fileId: 100)
        let third = j.noteDeleteFailure(fileId: 100)
        #expect(first)
        #expect(second)
        #expect(!third)
        #expect(j.entries.isEmpty)
        let unknown = j.noteDeleteFailure(fileId: 999)
        #expect(!unknown)
    }

    @Test("你的录音 = 列表里除了 Mac 记着的临时收音和还在录的文件")
    func userFiles() {
        var j = Journal()
        j.begin(at: t0)
        j.noteFile(100)
        j.close(.delete(fileId: 100), endedAt: t0 + 30)
        j.begin(at: t0 + 60)
        j.noteFile(200)
        let files = [file(100, seconds: 30), file(200, seconds: 5), file(300, seconds: 600), file(400, seconds: 60, closed: false),
                     RecordingFile(id: 500, endTime: nil, durationMs: 1000)]
        #expect(j.userFiles(in: files).map(\.id) == [300, 500])
    }

    @Test("让给手机：新录音给期限，同步走了就清掉，手动可重计时或不再让")
    func yielding() {
        var j = Journal()
        #expect(!j.shouldYield(now: t0))
        j.noteUserFiles([300], now: t0)
        #expect(j.shouldYield(now: t0 + 60))
        #expect(j.yieldDeadline(now: t0) == t0 + Journal.yieldWindow)
        #expect(!j.shouldYield(now: t0 + Journal.yieldWindow + 1))
        // 已经见过的录音不会因为再读一次列表而重新计时
        j.noteUserFiles([300], now: t0 + 600)
        #expect(j.yieldDeadline(now: t0 + 600) == t0 + Journal.yieldWindow)
        // 新出现的录音有自己的期限
        j.noteUserFiles([300, 301], now: t0 + 600)
        #expect(j.yieldDeadline(now: t0 + 600) == t0 + 600 + Journal.yieldWindow)
        // 手动「现在就连回来」
        j.stopYielding()
        #expect(!j.shouldYield(now: t0 + 601))
        // 手动「让给手机同步」
        j.restartYield(now: t0 + 700)
        #expect(j.shouldYield(now: t0 + 701))
        // 被手机同步走了
        j.noteUserFiles([], now: t0 + 800)
        #expect(!j.shouldYield(now: t0 + 801))
        #expect(j.yieldUntil.isEmpty)
    }

    @Test("让出期间回来看一眼的间隔：先勤后疏")
    func probeDelays() {
        #expect((0..<6).map { Journal.probeDelay(attempt: $0) } == [45, 90, 180, 300, 300, 300])
        #expect(Journal.probeDelay(attempt: -1) == 45)
    }

    @Test("读写文件：重启后记录还在")
    func storeRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("beanmic-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("journal.json")

        let store = JournalStore(url: url)
        store.update {
            $0.begin(at: t0)
            $0.noteFile(100)
            $0.close(.delete(fileId: 100), endedAt: t0 + 30)
            $0.begin(at: t0 + 60)
            $0.noteUserFiles([300], now: t0)
        }
        let reloaded = JournalStore(url: url)
        #expect(reloaded.journal == store.journal)
        #expect(reloaded.journal.pendingDelete(fileId: 100) != nil)
        #expect(reloaded.journal.openEntry?.startedAt == t0 + 60)
        #expect(reloaded.journal.shouldYield(now: t0 + 1))

        // 损坏的文件不会让应用起不来
        try Data("not json".utf8).write(to: url)
        #expect(JournalStore(url: url).journal == Journal())
    }

    private func temporaryURL() -> (dir: URL, url: URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("beanmic-tests-\(UUID().uuidString)")
        return (dir, dir.appendingPathComponent("journal.json"))
    }

    @Test("记录文件读不懂：改名留底，不悄悄当成空的")
    func unreadableFileIsKept() throws {
        let (dir, url) = temporaryURL()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)

        let store = JournalStore(url: url)
        #expect(store.journal == Journal())
        let backup = try #require(store.unreadableBackup)
        #expect(try String(contentsOf: backup, encoding: .utf8) == "not json")
        #expect(!FileManager.default.fileExists(atPath: url.path))
        // 正常的文件没有留底
        store.update { $0.begin(at: t0) }
        #expect(JournalStore(url: url).unreadableBackup == nil)
    }

    @Test("记录只给自己看")
    func filePermissions() throws {
        let (dir, url) = temporaryURL()
        defer { try? FileManager.default.removeItem(at: dir) }
        JournalStore(url: url).update { $0.begin(at: t0) }
        let mode = try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)
        #expect(mode.intValue == 0o600)
    }

    @Test("换了一颗录音豆：没做完的记录按原来那一颗另存，换回来时取回")
    func journalFollowsTheDevice() {
        let (dir, url) = temporaryURL()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = JournalStore(url: url)

        // 第一次连上 A：手上是空的，直接记成 A 的
        let first = store.switchDevice(to: "serial-a")
        #expect(first == (false, false))
        #expect(store.journal.device == "serial-a")
        // 还是 A（大小写不同也算同一颗）：不动
        store.update { $0.begin(at: t0); $0.noteFile(100) }
        #expect(store.switchDevice(to: "SERIAL-A") == (false, false))
        #expect(store.journal.openEntry?.fileId == 100)

        // 连上了 B：A 没收尾的那次收音不能算到 B 头上
        let toB = store.switchDevice(to: "serial-b")
        #expect(toB == (true, false))
        #expect(store.journal.device == "serial-b")
        #expect(store.journal.openEntry == nil)
        #expect(FileManager.default.fileExists(atPath: store.parkedURL(for: "serial-a").path))
        // 重启也一样：手上是 B 的空记录
        #expect(JournalStore(url: url).journal.device == "serial-b")

        // 换回 A：取回来接着用；B 没有没做完的事，不另存
        let back = store.switchDevice(to: "serial-a")
        #expect(back == (false, true))
        #expect(store.journal.device == "serial-a")
        #expect(store.journal.openEntry?.fileId == 100)
        #expect(!FileManager.default.fileExists(atPath: store.parkedURL(for: "serial-a").path))
        #expect(!FileManager.default.fileExists(atPath: store.parkedURL(for: "serial-b").path))
    }

    @Test("在菜单里选「换一颗」：手上的记录另存，接下来是哪一颗还不知道")
    func forgettingParksTheJournal() {
        let (dir, url) = temporaryURL()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = JournalStore(url: url)
        store.switchDevice(to: "serial-a")
        store.update { $0.begin(at: t0) }

        #expect(store.switchDevice(to: nil) == (true, false))
        #expect(store.journal == Journal())
        // 新认领的是另一颗：从空的开始
        #expect(store.switchDevice(to: "serial-b") == (false, false))
        #expect(store.journal.openEntry == nil)
        // 又换回 A：没收尾的那次收音还在
        store.switchDevice(to: nil)
        #expect(store.switchDevice(to: "serial-a") == (false, true))
        #expect(store.journal.openEntry?.startedAt == t0)
    }

    @Test("旧版本留下的记录没写是哪一颗的：归给接下来连上的这一颗，不丢")
    func unlabelledJournalIsAdopted() {
        let (dir, url) = temporaryURL()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = JournalStore(url: url)
        store.update { $0.begin(at: t0); $0.noteFile(100) }
        #expect(store.journal.device == nil)

        #expect(store.switchDevice(to: "serial-a") == (false, false))
        #expect(store.journal.device == "serial-a")
        #expect(store.journal.openEntry?.fileId == 100)
        #expect(JournalStore(url: url).journal.device == "serial-a")
    }

    @Test("没有没做完的事：换设备不留下另存的文件")
    func nothingToPark() {
        let (dir, url) = temporaryURL()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = JournalStore(url: url)
        store.switchDevice(to: "serial-a")
        #expect(!store.journal.hasUnfinishedBusiness)
        #expect(store.switchDevice(to: "serial-b") == (false, false))
        #expect(!FileManager.default.fileExists(atPath: store.parkedURL(for: "serial-a").path))
        // 等着删的、等手机同步的也算没做完的事
        store.update { $0.noteUserFiles([300], now: t0) }
        #expect(store.journal.hasUnfinishedBusiness)
        #expect(store.switchDevice(to: "serial-a") == (true, false))
    }
}

@Suite("没走完结束流程的收音：现在录着的还是不是它")
struct StandingTests {
    /// 发开始命令的时刻（电脑的钟）
    private let started = Date(timeIntervalSince1970: 1_800_000_000)
    private let id: UInt32 = 1_800_000_000

    private func entry(fileId: UInt32?, startedAt: Date? = nil) -> Journal.Entry {
        Journal.Entry(fileId: fileId, startedAt: startedAt ?? started, endedAt: nil, state: .open, attempts: nil)
    }

    /// 还在录的文件：没有结束时间，时长是到上一次更新为止
    private func open(_ id: UInt32, seconds: Double) -> RecordingFile {
        RecordingFile(id: id, endTime: 0, durationMs: UInt32(seconds * 1000))
    }

    private func closed(_ id: UInt32, seconds: Double) -> RecordingFile {
        RecordingFile(id: id, endTime: id + UInt32(seconds), durationMs: UInt32(seconds * 1000))
    }

    @Test("列表里它还没收尾、还在长：就是它")
    func stillOpen() {
        let now = started.addingTimeInterval(270)
        #expect(Journal.standing(of: entry(fileId: id), files: [open(id, seconds: 240)], now: now) == .same)
    }

    @Test("刚开始不到一分钟，列表里还没有它：说不清")
    func tooYoungToBeListed() {
        let now = started.addingTimeInterval(39)
        #expect(Journal.standing(of: entry(fileId: id), files: [], now: now) == .unknown)
    }

    @Test("它早就收尾了，现在录着的是别的（你的侧键录音）：不是它")
    func closedLongAgo() {
        let now = started.addingTimeInterval(3600)
        let files = [closed(id, seconds: 30), open(id + 3500, seconds: 60)]
        if case .gone = Journal.standing(of: entry(fileId: id), files: files, now: now) {} else { Issue.record("应当判成不是它") }
    }

    @Test("它刚刚才收尾：先不下结论")
    func closedJustNow() {
        let now = started.addingTimeInterval(100)
        #expect(Journal.standing(of: entry(fileId: id), files: [closed(id, seconds: 60)], now: now) == .unknown)
    }

    @Test("很久以前留下的记录，文件早被手机同步走了，现在是你在录：不是它")
    func staleEntryFileSyncedAway() {
        let now = started.addingTimeInterval(86_400)
        let files = [open(id + 86_300, seconds: 60)]
        if case .gone = Journal.standing(of: entry(fileId: id), files: files, now: now) {} else { Issue.record("应当判成不是它") }
    }

    @Test("列表里找不到它不算证据：记录再旧也只是说不清，请你决定")
    func absenceIsNotEvidence() {
        // 列表是空的：可能是你刚按下侧键不到一分钟，也可能是列表没读全。两种都看不出来
        #expect(Journal.standing(of: entry(fileId: id), files: [], now: started.addingTimeInterval(86_400)) == .unknown)
        // 列表里只有别的已经收尾的文件：也说明不了现在录着的是谁的
        let others = [closed(id + 600, seconds: 60)]
        #expect(Journal.standing(of: entry(fileId: id), files: others, now: started.addingTimeInterval(3600)) == .unknown)
    }

    @Test("列表里有两个没收尾的文件：分不清录着的是哪一个，说不清")
    func twoUnfinishedFiles() {
        let now = started.addingTimeInterval(270)
        let files = [open(id, seconds: 240), open(id - 5000, seconds: 5200)]
        #expect(Journal.standing(of: entry(fileId: id), files: files, now: now) == .unknown)
        #expect(Journal.standing(of: entry(fileId: nil), files: [open(id + 1, seconds: 240), open(id - 5000, seconds: 5200)], now: now) == .unknown)
    }

    @Test("它的时长比这次收音开始到现在还长：对不上，说不清")
    func longerThanTheSession() {
        let now = started.addingTimeInterval(270)
        #expect(Journal.standing(of: entry(fileId: id), files: [open(id, seconds: 400)], now: now) == .unknown)
        #expect(Journal.standing(of: entry(fileId: nil), files: [open(id + 1, seconds: 400)], now: now) == .unknown)
        // 差在几秒以内的算对得上（两边的钟、列表更新的时刻都有出入）
        #expect(Journal.standing(of: entry(fileId: id), files: [open(id, seconds: 275)], now: now) == .same)
    }

    @Test("记录超过 6 小时：一次收音录不了这么久（录音豆会自己换文件），说不清")
    func olderThanLongestSession() {
        let age = Journal.longestSession + 600
        let now = started.addingTimeInterval(age)
        #expect(Journal.standing(of: entry(fileId: id), files: [open(id, seconds: age - 30)], now: now) == .unknown)
        #expect(Journal.standing(of: entry(fileId: nil), files: [open(id + 1, seconds: age - 30)], now: now) == .unknown)
        // 没到 6 小时的照常认
        let within = started.addingTimeInterval(5 * 3600)
        #expect(Journal.standing(of: entry(fileId: id), files: [open(id, seconds: 5 * 3600 - 30)], now: within) == .same)
    }

    @Test("列表里没有它，却有一个更新的文件正在写：不是它")
    func anotherFileIsLive() {
        let now = started.addingTimeInterval(120)
        let files = [open(id + 50, seconds: 60)]
        if case .gone = Journal.standing(of: entry(fileId: id), files: files, now: now) {} else { Issue.record("应当判成不是它") }
    }

    @Test("录音豆的钟和电脑差了一个小时：照样认得出")
    func deviceClockOff() {
        // 文件号用的是录音豆的钟（慢一小时）
        let deviceId = id - 3600
        let now = started.addingTimeInterval(270)
        #expect(Journal.standing(of: entry(fileId: deviceId), files: [open(deviceId, seconds: 240)], now: now) == .same)
        // 它早就收尾了：也认得出
        let later = started.addingTimeInterval(7200)
        if case .gone = Journal.standing(of: entry(fileId: deviceId), files: [closed(deviceId, seconds: 30)], now: later) {}
        else { Issue.record("应当判成不是它") }
    }

    @Test("它没收尾，可是内容很久没有增长（被暂停了之类）：说不清")
    func openButStalled() {
        let now = started.addingTimeInterval(1200)
        let result = Journal.standing(of: entry(fileId: id), files: [open(id, seconds: 60)], now: now)
        if case .same = result { Issue.record("不该直接认定是它") }
    }

    @Test("不知道文件号：正在写的文件是那个时刻开始的，就是它")
    func unknownIdMatchesStartTime() {
        let now = started.addingTimeInterval(200)
        #expect(Journal.standing(of: entry(fileId: nil), files: [open(id + 1, seconds: 180)], now: now) == .same)
    }

    @Test("不知道文件号：正在写的文件是很久之后才开始的，不是它")
    func unknownIdDifferentStartTime() {
        let now = started.addingTimeInterval(7200)
        let files = [open(id + 7000, seconds: 180)]
        if case .gone = Journal.standing(of: entry(fileId: nil), files: files, now: now) {} else { Issue.record("应当判成不是它") }
    }

    @Test("不知道文件号：开始时刻只差几十秒，可能只是钟不准，说不清")
    func unknownIdSlightlyOff() {
        let now = started.addingTimeInterval(200)
        #expect(Journal.standing(of: entry(fileId: nil), files: [open(id + 40, seconds: 150)], now: now) == .unknown)
    }

    @Test("不知道文件号、列表里也没有正在写的文件：过多久都只是说不清")
    func unknownIdNothingLive() {
        #expect(Journal.standing(of: entry(fileId: nil), files: [], now: started.addingTimeInterval(30)) == .unknown)
        #expect(Journal.standing(of: entry(fileId: nil), files: [], now: started.addingTimeInterval(600)) == .unknown)
    }

    @Test("旧固件的列表不带结束时间：看不出收没收尾，都算说不清")
    func listWithoutEndTime() {
        let growing = RecordingFile(id: id, endTime: nil, durationMs: 240_000)
        #expect(Journal.standing(of: entry(fileId: id), files: [growing], now: started.addingTimeInterval(270)) == .unknown)
        let stale = RecordingFile(id: id, endTime: nil, durationMs: 30_000)
        #expect(Journal.standing(of: entry(fileId: id), files: [stale], now: started.addingTimeInterval(3600)) == .unknown)
    }
}
