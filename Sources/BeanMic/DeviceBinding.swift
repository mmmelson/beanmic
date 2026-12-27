// SPDX-License-Identifier: Apache-2.0

import Foundation

// MARK: - 哪一颗是你的
//
// 新固件连接时不需要任何密钥：谁都能连上附近任何一颗录音豆，让它开始录音、停掉它正在录的东西。
// 所以 Mac 只认你认领过的那一颗，别的一律不连、不碰。
//
// 拿什么认：
//   · 序列号：握手之后从设备信息里读到，是最终依据。
//   · 广播地址：广播的厂商数据前 6 个字节（设备的 MAC，PROTOCOL.md 第 2 节）。不用连接就能看到，
//     扫描时靠它挑出你的那一颗。
//   · 系统标识：macOS 给每个蓝牙外设的 UUID。它会变（PROTOCOL.md 第 2 节；2026-12-25 一个下午就换过），
//     所以只当作「上次是它」的线索，用来省掉一次扫描，不当身份用。
//
// 第一次用哪一颗，由你在菜单里点一下确认。信号最强的不一定是你的：
// 你的那颗正被手机连着（这时它不广播）而同事的就放在旁边，这种时候自动挑只会挑错。
// 旧版本留下的「上次连的系统标识」也不算认领：那个文件别的同类应用也写，说明不了那一颗是你的。

/// 认领的那一颗录音豆
struct BoundDevice: Codable, Equatable {
    var serial: String?
    var mac: String?
    var uuid: String?
    var name: String?

    /// 有序列号或广播地址才算认准了。只有系统标识的（你选的那一颗广播里没带地址，还没连上读过序列号）不算：
    /// 标识一变就找不回来，这种时候菜单里会继续列出附近的录音豆让你再选
    var isFirm: Bool { !(serial ?? "").isEmpty || !(mac ?? "").isEmpty }

    /// 给人看的简称：名字加广播地址的末两段（没有就用序列号末四位）
    var label: String {
        let base = (name ?? "").isEmpty ? "录音豆" : name!
        if let tail = DeviceChooser.macTail(mac) { return "\(base) · \(tail)" }
        if let serial, serial.count >= 4 { return "\(base) · 序列号尾号 \(serial.suffix(4).uppercased())" }
        return base
    }
}

/// 扫描时看到的一颗录音豆
struct Sighting: Equatable, Sendable {
    var uuid: String
    var mac: String?
    var rssi: Int
    var name: String

    /// 给人看的简称
    var label: String {
        let base = name.isEmpty ? "录音豆" : name
        return DeviceChooser.macTail(mac).map { "\(base) · \($0)" } ?? base
    }

    /// 信号强度读数能不能用。系统读不到时会给 127（或别的非负数），拿它去比大小会排到最前面
    var hasSignal: Bool { rssi < 0 }

    /// 给日志看的信号强度
    var signalText: String { hasSignal ? "\(rssi / 5 * 5) dBm 上下" : "信号读不到" }
}

enum DeviceChooser {
    /// 两个标识都有、而且相同（不分大小写）
    static func same(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b, !a.isEmpty, !b.isEmpty else { return false }
        return a.caseInsensitiveCompare(b) == .orderedSame
    }

    /// 广播地址的末两段，例如 `EE:FF`
    static func macTail(_ mac: String?) -> String? {
        guard let mac, mac.count >= 5 else { return nil }
        return String(mac.suffix(5)).uppercased()
    }

    /// 核对过不是认领的那一颗、暂时不再去连的：按广播地址记（没有地址的才按系统标识记）。
    /// 系统标识隔一阵就换，只按它记的话换了标识就又会去连
    static func isRejected(_ sighting: Sighting, _ rejected: Set<String>) -> Bool {
        if rejected.contains(sighting.uuid.uppercased()) { return true }
        if let mac = sighting.mac, !mac.isEmpty, rejected.contains(mac.uppercased()) { return true }
        return false
    }

    /// 记进「暂时不再去连」时用的键
    static func rejectionKey(uuid: String, mac: String?) -> String {
        if let mac, !mac.isEmpty { return mac.uppercased() }
        return uuid.uppercased()
    }

    /// 序列号像不像样（16 位字母数字；读到一半、读成乱码的不算）。读不出像样的序列号就认不了人
    static func plausibleSerial(_ serial: String) -> Bool {
        serial.count >= 8 && serial.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-") }
    }

    /// 比信号强弱用的数：读不到的排在最后
    private static func strength(_ s: Sighting) -> Int { s.hasSignal ? s.rssi : Int.min }

    /// 看到的这些里面，哪一个是认领的那颗；没有返回 nil。`rejected` 见 `isRejected`
    static func find(_ bound: BoundDevice, in sightings: [Sighting], rejected: Set<String> = []) -> Sighting? {
        let usable = sightings.filter { !isRejected($0, rejected) }
        if let mac = bound.mac, !mac.isEmpty {
            // 广播地址对得上的就是它，系统标识变没变都认
            if let hit = usable.filter({ same($0.mac, mac) }).max(by: { strength($0) < strength($1) }) { return hit }
            // 广播里没带地址的，退回按系统标识认；带了地址却对不上的不是它
            return usable.first { ($0.mac ?? "").isEmpty && same($0.uuid, bound.uuid) }
        }
        return usable.first { same($0.uuid, bound.uuid) }
    }

    /// 握手之后的核对：连上的这台是不是认领的那颗。是返回 nil，不是返回原因
    static func mismatch(_ bound: BoundDevice, serial: String, uuid: String, mac: String?) -> String? {
        if let want = bound.serial, !want.isEmpty {
            if serial.isEmpty { return "读不到它的序列号" }
            return same(want, serial) ? nil : "序列号对不上"
        }
        // 还没记过序列号（刚在菜单里选的）：广播地址或系统标识对得上才认
        if same(bound.mac, mac) || same(bound.uuid, uuid) { return nil }
        return "不是你选的那一颗"
    }

    /// 核对通过之后，把这次看到的信息并进认领记录
    static func merged(_ bound: BoundDevice, serial: String, uuid: String, mac: String?, name: String?) -> BoundDevice {
        var next = bound
        if !serial.isEmpty { next.serial = serial }
        if let mac, !mac.isEmpty { next.mac = mac.uppercased() }
        next.uuid = uuid
        if let name, !name.isEmpty { next.name = name }
        return next
    }

    /// 没认领时拿给你选的候选：信号从强到弱，同一颗只留一条
    static func candidates(_ sightings: [Sighting], rejected: Set<String> = []) -> [Sighting] {
        var seen: Set<String> = []
        return sightings
            .filter { !isRejected($0, rejected) }
            .sorted { strength($0) != strength($1) ? strength($0) > strength($1) : $0.uuid < $1.uuid }
            .filter { seen.insert(($0.mac ?? "").isEmpty ? $0.uuid : $0.mac!.uppercased()).inserted }
    }

    /// 候选不止一颗时，最强的那颗是不是明显离得最近（强出 12 dB 以上，约四倍距离）
    static func clearlyNearest(_ candidates: [Sighting]) -> Bool {
        // 两个读数都得是真的：读不到的那个可能就在手边
        guard candidates.count >= 2, candidates.allSatisfy(\.hasSignal) else { return false }
        return candidates[0].rssi - candidates[1].rssi >= 12
    }
}

/// 认领记录的读写（`device.json`）
final class DeviceStore {
    private let url: URL
    private let legacyURL: URL?
    private(set) var device: BoundDevice?

    /// `legacyURL`：旧版本只记了「上次连的系统标识」的那个文件。它不算认领（见文件开头），这里不读；
    /// 等你认准了一颗之后顺手删掉
    init(url: URL, legacyURL: URL? = nil) {
        self.url = url
        self.legacyURL = legacyURL
        if let data = try? Data(contentsOf: url), let decoded = try? JSONDecoder().decode(BoundDevice.self, from: data) {
            device = decoded
        }
        dropLegacyIfSettled()
    }

    func save(_ next: BoundDevice) {
        guard next != device else { return }
        device = next
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(next) {
            try? data.write(to: url, options: .atomic)
            // 里面有序列号和广播地址，只给自己看
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        dropLegacyIfSettled()
    }

    func clear() {
        device = nil
        try? FileManager.default.removeItem(at: url)
        if let legacyURL { try? FileManager.default.removeItem(at: legacyURL) }
    }

    /// 认准了之后，旧版本留下的那个文件就用不着了
    private func dropLegacyIfSettled() {
        if let legacyURL, device?.isFirm == true { try? FileManager.default.removeItem(at: legacyURL) }
    }
}
