// SPDX-License-Identifier: Apache-2.0

import Foundation
import OpenBeanKit
import Testing
@testable import BeanMic

/// 一帧设备信息（`01/01`）：9 字节帧头，后面是各个字段，最后一个字节是校验。
/// 布局和协议库 `DeviceInfo(frame:)` 的解析一致；`state` 是录音状态字节，`length` 可以把帧截短
private func deviceInfoFrame(state: UInt8, length: Int = 66) -> [UInt8] {
    var raw = [UInt8](repeating: 0, count: 66)
    raw[9] = 1 // 连接状态
    raw[10] = 8 // 电量档
    raw[11] = 0 // 充电
    Array("04.92".utf8).enumerated().forEach { raw[12 + $0.offset] = $0.element }
    Array("A1B2C3D4E5F60789".utf8).enumerated().forEach { raw[17 + $0.offset] = $0.element }
    raw[59] = state
    return Array(raw.prefix(length))
}

@Suite("设备信息里的录音状态字节")
struct RecorderStateTests {
    @Test("三种取值：空着、录音中、暂停着")
    func threeStates() {
        #expect(RecorderState(deviceInfoFrame: deviceInfoFrame(state: 0)) == .idle)
        #expect(RecorderState(deviceInfoFrame: deviceInfoFrame(state: 1)) == .recording)
        #expect(RecorderState(deviceInfoFrame: deviceInfoFrame(state: 2)) == .paused)
    }

    @Test("不认识的取值、读不到这个字节：都不能当成「空着」")
    func neverMistakenForIdle() {
        #expect(RecorderState(deviceInfoFrame: deviceInfoFrame(state: 7)) == .other(7))
        // 帧在这个字节之前就断了（最后一个字节是校验，不算数据）
        #expect(RecorderState(deviceInfoFrame: deviceInfoFrame(state: 1, length: 60)) == .unreadable)
        #expect(RecorderState(deviceInfoFrame: deviceInfoFrame(state: 1, length: 20)) == .unreadable)
        #expect(RecorderState(deviceInfoFrame: []) == .unreadable)
        // 刚好够长
        #expect(RecorderState(deviceInfoFrame: deviceInfoFrame(state: 1, length: 61)) == .recording)
    }

    @Test("读的和协议库是同一个字节；协议库把「暂停着」读成没在录，所以不能只看它的布尔量")
    func sameByteAsTheLibrary() throws {
        let idle = try #require(DeviceInfo(frame: deviceInfoFrame(state: 0)))
        let recording = try #require(DeviceInfo(frame: deviceInfoFrame(state: 1)))
        let paused = try #require(DeviceInfo(frame: deviceInfoFrame(state: 2)))
        #expect(idle.recording == false)
        #expect(recording.recording == true)
        #expect(paused.recording == false) // 文件其实还开着
        #expect(recording.firmware == "04.92")
        #expect(recording.serial == "a1b2c3d4e5f60789")
        // 帧短到协议库也读不到的时候，两边都说读不到
        let short = try #require(DeviceInfo(frame: deviceInfoFrame(state: 1, length: 60)))
        #expect(short.recording == nil)
    }

    @Test("写进日志的说法")
    func text() {
        #expect(RecorderState.idle.text == "空着")
        #expect(RecorderState.other(0x7F).text == "不认识的状态 0x7F")
    }
}

@Suite("文件列表回包里条目之后的字节")
struct FileListTailTests {
    private func entry(_ id: UInt32) -> [UInt8] {
        [UInt8(id & 0xFF), UInt8(id >> 8 & 0xFF), UInt8(id >> 16 & 0xFF), UInt8(id >> 24), 0, 0, 0, 0, 0, 0, 0, 0]
    }

    @Test("两条之后跟着 8 个字节：取出来，前 4 个读成文件号")
    func tailAfterEntries() {
        let payload: [UInt8] = [2, 0] + entry(1_798_189_056) + entry(1_798_189_100) + [0x40, 0x4B, 0x2E, 0x6B, 1, 2, 3, 4]
        let tail = FileListTail.bytes(payload: payload)
        #expect(tail == [0x40, 0x4B, 0x2E, 0x6B, 1, 2, 3, 4])
        #expect(FileListTail.leadingId(tail) == 0x6B2E_4B40)
    }

    @Test("没有文件时尾巴紧跟在条数后面")
    func emptyListing() {
        #expect(FileListTail.bytes(payload: [0, 0, 0, 0, 0, 0, 9, 9, 9, 9]) == [0, 0, 0, 0, 9, 9, 9, 9])
        #expect(FileListTail.leadingId([0, 0, 0, 0, 9, 9, 9, 9]) == 0)
    }

    @Test("没有尾巴、回包不完整：都是空的")
    func noTail() {
        #expect(FileListTail.bytes(payload: [1, 0] + entry(100)).isEmpty)
        #expect(FileListTail.bytes(payload: [3, 0] + entry(100)).isEmpty) // 说有 3 条，只来了 1 条
        #expect(FileListTail.bytes(payload: [1]).isEmpty)
        #expect(FileListTail.bytes(payload: []).isEmpty)
        #expect(FileListTail.leadingId([1, 2, 3]) == nil)
    }
}

@Suite("哪一颗、哪个固件")
struct DeviceTagTests {
    @Test("同一颗同一个固件摘要相同；换了固件或换了一颗就不同")
    func tagFollowsDeviceAndFirmware() {
        let tag = DeviceTag.make(serial: "A1B2C3D4E5F60789", firmware: "04.92")
        #expect(tag == DeviceTag.make(serial: "a1b2c3d4e5f60789", firmware: "04.92"))
        #expect(tag != DeviceTag.make(serial: "a1b2c3d4e5f60789", firmware: "04.93"))
        #expect(tag != DeviceTag.make(serial: "a1b2c3d4e5f60780", firmware: "04.92"))
        #expect(DeviceTag.make(serial: "", firmware: "04.92") == nil)
    }

    @Test("摘要里看不出序列号，也能安全地用在文件名里")
    func digestHidesTheSerial() throws {
        let tag = try #require(DeviceTag.make(serial: "a1b2c3d4e5f60789", firmware: "04.92"))
        #expect(tag.count == 12)
        #expect(tag.allSatisfy { $0.isHexDigit })
        #expect(!tag.contains("a1b2c3d4"))
        // 设备报上来的序列号里就算带着路径字符，摘要里也没有
        #expect(DeviceTag.digest("../../etc/passwd").allSatisfy { $0.isHexDigit })
    }

    @Test("日志里只露出末四位")
    func tailForLogs() {
        #expect(DeviceTag.tail("a1b2c3d4e5f60789") == "…0789")
        #expect(DeviceTag.tail("") == "读不到")
        #expect(DeviceTag.tail("ab") == "…")
    }
}

@Suite("侧键检查：按下之后看到了什么")
struct SideKeyJudgeTests {
    @Test("看到了侧键的动静，而且还在录：按下会通知 Mac")
    func announces() {
        #expect(SideKeyJudge.verdict(handedOff: true, state: .recording) == .announces)
        #expect(SideKeyBehavior.announces.isSafe)
    }

    @Test("什么都没看到，还在录：Mac 察觉不到")
    func silent() {
        #expect(SideKeyJudge.verdict(handedOff: false, state: .recording) == .silent)
        #expect(!SideKeyBehavior.silent.isSafe)
    }

    @Test("按下之后录音停了或暂停了：不管有没有通知，都算会停掉当前收音")
    func toggles() {
        #expect(SideKeyJudge.verdict(handedOff: true, state: .idle) == .toggles)
        #expect(SideKeyJudge.verdict(handedOff: false, state: .idle) == .toggles)
        #expect(SideKeyJudge.verdict(handedOff: true, state: .paused) == .toggles)
        #expect(!SideKeyBehavior.toggles.isSafe)
    }

    @Test("读不到、读不懂状态：不下结论")
    func unknown() {
        #expect(SideKeyJudge.verdict(handedOff: true, state: nil) == .unknown)
        #expect(SideKeyJudge.verdict(handedOff: false, state: .unreadable) == .unknown)
        #expect(SideKeyJudge.verdict(handedOff: true, state: .other(9)) == .unknown)
        #expect(!SideKeyBehavior.unknown.isSafe)
    }

    @Test("点了「已按下」之后才看到侧键开始录音：按键晚于点击，「察觉不到」的结论不作数")
    func pressedLate() {
        #expect(SideKeyJudge.pressedLate(verdict: .silent, startedAfterJudging: true))
        #expect(!SideKeyJudge.pressedLate(verdict: .silent, startedAfterJudging: false))
        // 别的结论不受影响：它们本来就是看到了动静才下的
        #expect(!SideKeyJudge.pressedLate(verdict: .announces, startedAfterJudging: true))
        #expect(!SideKeyJudge.pressedLate(verdict: .toggles, startedAfterJudging: true))
    }

    @Test("以前存下的「按着时 Mac 停不掉」这个结论已经取消：读出来当作没检查过")
    func retiredVerdict() {
        #expect(SideKeyBehavior(rawValue: "enforces") == nil)
        #expect(SideKeyBehavior(rawValue: "announces") == .announces)
    }
}

@Suite("设备信息尾部写日志")
struct DeviceInfoTailTests {
    @Test("充电盒地址和协议库解析的是同一处，写日志时遮掉")
    func caseAddressHidden() {
        var raw = deviceInfoFrame(state: 1)
        let address: [UInt8] = [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xF1]
        address.enumerated().forEach { raw[48 + $0.offset] = $0.element }
        let tail = Array(raw.dropFirst(33))
        #expect(Array(tail[DeviceInfoTail.caseAddress]) == address)
        let text = DeviceInfoTail.forLog(tail)
        #expect(!text.contains("AA BB"))
        #expect(!text.contains("F1"))
        #expect(text.split(separator: " ").count == tail.count)
        // 录音状态那一位照常留着
        #expect(text.split(separator: " ")[RecorderState.offset - 33] == "01")
    }
}
