// SPDX-License-Identifier: Apache-2.0

import CryptoKit
import Foundation
import OpenBeanKit

// MARK: - 从录音豆读回来的几样原始事实
//
// 这里的东西都是「协议库解析时丢掉、而我们做判断时用得上」的字节。
// 其中两样（录音状态的第三种取值、文件列表的尾巴）出自参考实现的记录，我们自己的真机上还没有核对过，
// 所以用法有分寸：录音状态只往更保守的方向用，列表尾巴只写日志对照，不拿它做任何决定。

/// 设备信息（`01/01`）里的录音状态字节。
///
/// 协议库把它读成布尔量（等于 1 才算在录）。参考实现（openbean、mas-works，都记着在 04.92 上实测过）说它有三种取值：
/// 0 没在录、1 录音中、2 暂停着（文件还开着，没有收尾）。暂停着的文件再发「开始」会接着往里写，
/// 而且不会有新文件通知。所以「录音豆空着、可以由 Mac 发起收音」必须读到 0 才算，
/// 「Mac 的结束生效了」也必须读到 0 才算。
enum RecorderState: Equatable, Sendable {
    case idle
    case recording
    /// 有一个文件开着，但没有在往里写
    case paused
    /// 不认识的取值
    case other(UInt8)
    /// 帧太短，读不到这个字节
    case unreadable

    /// 这个字节在整帧里的位置（和协议库 `DeviceInfo` 的解析是同一处：
    /// 9 字节帧头 + 连接状态 1 + 电量 1 + 充电 1 + 固件 5 + 序列号 16 + 容量 8 + 充电盒 13 + 颜色等 5）
    static let offset = 59

    init(deviceInfoFrame raw: [UInt8]) {
        // 最后一个字节是校验，不算数据
        guard raw.count - 1 > Self.offset else {
            self = .unreadable
            return
        }
        switch raw[Self.offset] {
        case 0: self = .idle
        case 1: self = .recording
        case 2: self = .paused
        case let b: self = .other(b)
        }
    }

    /// 给日志看的写法
    var text: String {
        switch self {
        case .idle: return "空着"
        case .recording: return "录音中"
        case .paused: return "暂停着（文件没有收尾）"
        case let .other(b): return String(format: "不认识的状态 0x%02X", b)
        case .unreadable: return "读不到"
        }
    }
}

/// `1B/0E`（文件列表）第一页回包里，条目之后多出来的字节。
///
/// 协议库只取条目，后面的丢掉。参考实现说这里有 8 个字节，前 4 个是「正在录的那个文件的文件号」（没在录是 0）。
/// 要是在我们的固件上也成立，它就是「现在录着的是不是 Mac 开始的那一段」最直接的证据；
/// 没核对之前只把它写进日志，和新文件通知里的文件号放在一起对照。
enum FileListTail {
    /// 每条 12 字节（文件号、结束时间、时长），前面 2 字节是这一页的条数
    static func bytes(payload p: [UInt8]) -> [UInt8] {
        guard p.count >= 2 else { return [] }
        let count = Int(p[0]) | Int(p[1]) << 8
        let end = 2 + count * 12
        return p.count > end ? Array(p[end...]) : []
    }

    /// 尾巴的前 4 个字节按小端读成一个数；不够 4 个字节是 nil
    static func leadingId(_ tail: [UInt8]) -> UInt32? {
        guard tail.count >= 4 else { return nil }
        return UInt32(tail[0]) | UInt32(tail[1]) << 8 | UInt32(tail[2]) << 16 | UInt32(tail[3]) << 24
    }
}

/// 设备信息里序列号之后的那些字节（日志留证用：录音状态、以及参考项目没记录的「当前文件号」都在这里）。
/// 第 15–20 个字节是充电盒的完整地址，写日志前遮掉
enum DeviceInfoTail {
    static let caseAddress = 15 ..< 21

    static func forLog(_ tail: [UInt8]) -> String {
        tail.enumerated()
            .map { caseAddress.contains($0.offset) ? "xx" : String(format: "%02X", $0.element) }
            .joined(separator: " ")
    }
}

/// 「哪一颗、哪个固件」的短摘要。侧键检查的结果跟着它走，日志和设置里不留完整的序列号
enum DeviceTag {
    static func make(serial: String, firmware: String) -> String? {
        guard !serial.isEmpty else { return nil }
        return digest("\(serial.lowercased())|\(firmware)")
    }

    /// 序列号的短摘要：用作文件名的一部分（序列号是设备报上来的，不直接拿来拼路径）
    static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    /// 写日志用：只露出末四位
    static func tail(_ serial: String) -> String {
        serial.count > 4 ? "…" + serial.suffix(4).uppercased() : (serial.isEmpty ? "读不到" : "…")
    }
}
