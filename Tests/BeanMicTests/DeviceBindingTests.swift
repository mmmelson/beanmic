// SPDX-License-Identifier: Apache-2.0

import Foundation
import Testing
@testable import BeanMic

@Suite("只认你认领的那一颗录音豆")
struct DeviceBindingTests {
    private let mine = BoundDevice(serial: "a1b2c3d4e5f60789", mac: "AA:BB:CC:DD:EE:FF",
                                   uuid: "11111111-1111-1111-1111-111111111111", name: "soundcore Work")

    private func sighting(_ uuid: String, mac: String?, rssi: Int = -60) -> Sighting {
        Sighting(uuid: uuid, mac: mac, rssi: rssi, name: "soundcore Work")
    }

    // MARK: 扫描时挑哪一颗

    @Test("系统标识没变：认得出来")
    func findsBySameIdentifier() {
        let seen = [sighting("11111111-1111-1111-1111-111111111111", mac: "AA:BB:CC:DD:EE:FF")]
        #expect(DeviceChooser.find(mine, in: seen)?.uuid == "11111111-1111-1111-1111-111111111111")
    }

    @Test("系统标识变了：靠广播地址认出来")
    func findsByAddressWhenIdentifierChanged() {
        let seen = [sighting("22222222-2222-2222-2222-222222222222", mac: "aa:bb:cc:dd:ee:ff")]
        #expect(DeviceChooser.find(mine, in: seen)?.uuid == "22222222-2222-2222-2222-222222222222")
    }

    @Test("别人的录音豆信号再强也不选")
    func ignoresStrangersHoweverStrong() {
        let seen = [sighting("33333333-3333-3333-3333-333333333333", mac: "11:22:33:44:55:66", rssi: -30)]
        #expect(DeviceChooser.find(mine, in: seen) == nil)
    }

    @Test("你的和别人的都在：只选你的，哪怕它信号更弱")
    func picksMineAmongOthers() {
        let seen = [
            sighting("33333333-3333-3333-3333-333333333333", mac: "11:22:33:44:55:66", rssi: -35),
            sighting("22222222-2222-2222-2222-222222222222", mac: "AA:BB:CC:DD:EE:FF", rssi: -88),
        ]
        #expect(DeviceChooser.find(mine, in: seen)?.mac == "AA:BB:CC:DD:EE:FF")
    }

    @Test("系统标识相同、广播地址却不同：不是它")
    func sameIdentifierDifferentAddressIsNotMine() {
        let seen = [sighting("11111111-1111-1111-1111-111111111111", mac: "11:22:33:44:55:66")]
        #expect(DeviceChooser.find(mine, in: seen) == nil)
    }

    @Test("广播里没带地址：退回按系统标识认")
    func fallsBackToIdentifierWhenNoAddressAdvertised() {
        let seen = [sighting("11111111-1111-1111-1111-111111111111", mac: nil)]
        #expect(DeviceChooser.find(mine, in: seen) != nil)
        let other = [sighting("44444444-4444-4444-4444-444444444444", mac: nil)]
        #expect(DeviceChooser.find(mine, in: other) == nil)
    }

    @Test("这次运行里核对过不是它的，不再选")
    func skipsRejected() {
        let seen = [sighting("22222222-2222-2222-2222-222222222222", mac: "AA:BB:CC:DD:EE:FF")]
        #expect(DeviceChooser.find(mine, in: seen, rejected: ["22222222-2222-2222-2222-222222222222"]) == nil)
    }

    @Test("核对过不是它的按广播地址记：它换了系统标识也不再选")
    func rejectionFollowsTheAddress() {
        let key = DeviceChooser.rejectionKey(uuid: "22222222-2222-2222-2222-222222222222", mac: "aa:bb:cc:dd:ee:ff")
        #expect(key == "AA:BB:CC:DD:EE:FF")
        let moved = sighting("55555555-5555-5555-5555-555555555555", mac: "AA:BB:CC:DD:EE:FF")
        #expect(DeviceChooser.isRejected(moved, [key]))
        #expect(DeviceChooser.find(mine, in: [moved], rejected: [key]) == nil)
        #expect(DeviceChooser.candidates([moved], rejected: [key]).isEmpty)
        // 广播里没带地址的，只能按系统标识记
        #expect(DeviceChooser.rejectionKey(uuid: "abcdef00-0000-0000-0000-000000000000", mac: nil) == "ABCDEF00-0000-0000-0000-000000000000")
        #expect(DeviceChooser.isRejected(sighting("abcdef00-0000-0000-0000-000000000000", mac: nil), ["ABCDEF00-0000-0000-0000-000000000000"]))
        // 别的录音豆不受影响
        #expect(!DeviceChooser.isRejected(sighting("66666666-6666-6666-6666-666666666666", mac: "11:22:33:44:55:66"), [key]))
    }

    @Test("只有系统标识的认领（广播里没带地址，还没读过序列号）：标识对得上才选")
    func identifierOnlyClaimMatchesIdentifierOnly() {
        let hint = BoundDevice(serial: nil, mac: nil, uuid: "11111111-1111-1111-1111-111111111111", name: nil)
        #expect(!hint.isFirm)
        #expect(DeviceChooser.find(hint, in: [sighting("11111111-1111-1111-1111-111111111111", mac: "AA:BB:CC:DD:EE:FF")]) != nil)
        #expect(DeviceChooser.find(hint, in: [sighting("22222222-2222-2222-2222-222222222222", mac: "AA:BB:CC:DD:EE:FF")]) == nil)
    }

    // MARK: 握手之后的核对

    @Test("序列号一致：是它，系统标识和广播地址变没变都不要紧")
    func serialMatches() {
        #expect(DeviceChooser.mismatch(mine, serial: "A1B2C3D4E5F60789", uuid: "99999999-9999-9999-9999-999999999999", mac: nil) == nil)
    }

    @Test("序列号不一致：不是它，哪怕系统标识和广播地址都对得上")
    func serialDiffers() {
        #expect(DeviceChooser.mismatch(mine, serial: "ffffffffffffffff", uuid: mine.uuid!, mac: mine.mac) != nil)
    }

    @Test("记过序列号、这次却读不出来：不认")
    func serialUnreadable() {
        #expect(DeviceChooser.mismatch(mine, serial: "", uuid: mine.uuid!, mac: mine.mac) != nil)
    }

    @Test("刚在菜单里选的（还没记过序列号）：广播地址或系统标识对得上才认")
    func freshClaimNeedsAddressOrIdentifier() {
        let chosen = BoundDevice(serial: nil, mac: "AA:BB:CC:DD:EE:FF", uuid: "11111111-1111-1111-1111-111111111111", name: nil)
        #expect(DeviceChooser.mismatch(chosen, serial: "s1", uuid: "22222222-2222-2222-2222-222222222222", mac: "AA:BB:CC:DD:EE:FF") == nil)
        #expect(DeviceChooser.mismatch(chosen, serial: "s1", uuid: "11111111-1111-1111-1111-111111111111", mac: nil) == nil)
        #expect(DeviceChooser.mismatch(chosen, serial: "s1", uuid: "22222222-2222-2222-2222-222222222222", mac: "11:22:33:44:55:66") != nil)
        #expect(DeviceChooser.mismatch(chosen, serial: "s1", uuid: "22222222-2222-2222-2222-222222222222", mac: nil) != nil)
    }

    @Test("序列号要像样才拿来认人：空的、太短的、带乱码的都不算")
    func plausibleSerials() {
        #expect(DeviceChooser.plausibleSerial("a1b2c3d4e5f60789"))
        #expect(DeviceChooser.plausibleSerial("AB12-CD34-EF56"))
        #expect(!DeviceChooser.plausibleSerial(""))
        #expect(!DeviceChooser.plausibleSerial("a1b2"))
        #expect(!DeviceChooser.plausibleSerial("a1b2c3d4\u{01}\u{02}"))
        #expect(!DeviceChooser.plausibleSerial("a1b2c3d4 e5f6"))
        #expect(!DeviceChooser.plausibleSerial("序列号读成了乱码一二三四"))
    }

    @Test("核对通过后把序列号、新的系统标识和广播地址记下来")
    func mergeRecordsWhatWasSeen() {
        let chosen = BoundDevice(serial: nil, mac: nil, uuid: "11111111-1111-1111-1111-111111111111", name: nil)
        let merged = DeviceChooser.merged(chosen, serial: "a1b2", uuid: "22222222-2222-2222-2222-222222222222",
                                          mac: "aa:bb:cc:dd:ee:ff", name: "soundcore Work")
        #expect(merged == BoundDevice(serial: "a1b2", mac: "AA:BB:CC:DD:EE:FF",
                                      uuid: "22222222-2222-2222-2222-222222222222", name: "soundcore Work"))
        #expect(merged.isFirm)
        // 这次没看到广播地址：原来记的不丢
        let again = DeviceChooser.merged(merged, serial: "a1b2", uuid: "33333333-3333-3333-3333-333333333333", mac: nil, name: nil)
        #expect(again.mac == "AA:BB:CC:DD:EE:FF")
        #expect(again.name == "soundcore Work")
        #expect(again.uuid == "33333333-3333-3333-3333-333333333333")
    }

    // MARK: 第一次用时拿给你选的候选

    @Test("候选按信号从强到弱排，核对过不是的不列")
    func candidatesSortedByStrength() {
        let seen = [
            sighting("A", mac: "00:00:00:00:00:01", rssi: -80),
            sighting("B", mac: "00:00:00:00:00:02", rssi: -45),
            sighting("C", mac: "00:00:00:00:00:03", rssi: -60),
        ]
        #expect(DeviceChooser.candidates(seen).map(\.uuid) == ["B", "C", "A"])
        #expect(DeviceChooser.candidates(seen, rejected: ["B"]).map(\.uuid) == ["C", "A"])
    }

    @Test("信号强度读不到（系统给 127）：不当成最强的")
    func unreadableSignalSortsLast() {
        let seen = [
            sighting("A", mac: "00:00:00:00:00:01", rssi: 127),
            sighting("B", mac: "00:00:00:00:00:02", rssi: -70),
            sighting("C", mac: "00:00:00:00:00:03", rssi: 0),
        ]
        #expect(DeviceChooser.candidates(seen).map(\.uuid) == ["B", "A", "C"])
        #expect(!seen[0].hasSignal)
        #expect(seen[0].signalText == "信号读不到")
        // 两个读数都得是真的，才敢说哪一颗「离得最近」
        #expect(!DeviceChooser.clearlyNearest([seen[1], seen[0]]))
        #expect(!DeviceChooser.clearlyNearest([seen[0], seen[1]]))
        // 同一颗出现两次：取读得到信号的那一条
        let twice = [sighting("X", mac: "AA:BB:CC:DD:EE:FF", rssi: 127), sighting("Y", mac: "AA:BB:CC:DD:EE:FF", rssi: -80)]
        #expect(DeviceChooser.find(mine, in: twice)?.uuid == "Y")
    }

    @Test("同一颗在两个系统标识下各出现一次：只列一条")
    func candidatesDeduplicatedByAddress() {
        let seen = [
            sighting("A", mac: "00:00:00:00:00:01", rssi: -80),
            sighting("B", mac: "00:00:00:00:00:01", rssi: -70),
        ]
        #expect(DeviceChooser.candidates(seen).map(\.uuid) == ["B"])
    }

    @Test("强出 12 dB 以上才说「离得最近」")
    func nearestOnlyWhenClearlyStronger() {
        let close = [sighting("A", mac: "00:00:00:00:00:01", rssi: -45), sighting("B", mac: "00:00:00:00:00:02", rssi: -70)]
        let similar = [sighting("A", mac: "00:00:00:00:00:01", rssi: -60), sighting("B", mac: "00:00:00:00:00:02", rssi: -66)]
        #expect(DeviceChooser.clearlyNearest(close))
        #expect(!DeviceChooser.clearlyNearest(similar))
        #expect(!DeviceChooser.clearlyNearest([close[0]]))
    }

    @Test("简称只露出广播地址末两段")
    func labelShowsOnlyTail() {
        #expect(mine.label == "soundcore Work · EE:FF")
        #expect(BoundDevice(serial: "a1b2c3d4e5f60789", mac: nil, uuid: nil, name: nil).label == "录音豆 · 序列号尾号 0789")
        #expect(sighting("A", mac: nil).label == "soundcore Work")
    }

    // MARK: 落盘

    private func temporaryDirectory() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("beanmic-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("认领记录存下来，下次启动还在")
    func storeRoundTrip() {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("device.json")
        DeviceStore(url: url).save(mine)
        #expect(DeviceStore(url: url).device == mine)
        let store = DeviceStore(url: url)
        store.clear()
        #expect(DeviceStore(url: url).device == nil)
    }

    @Test("认领记录只给自己看")
    func filePermissions() throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("device.json")
        DeviceStore(url: url).save(mine)
        let mode = try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)
        #expect(mode.intValue == 0o600)
    }

    @Test("旧版本留下的「上次连的系统标识」不算认领；认准一颗之后那个文件就删掉")
    func legacyHintIsNotAClaim() throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("device.json")
        let legacy = dir.appendingPathComponent("last-device.txt")
        try "11111111-1111-1111-1111-111111111111\n".write(to: legacy, atomically: true, encoding: .utf8)

        // 那个文件别的同类应用也写，说明不了那一颗是你的：照样要你在菜单里确认
        let store = DeviceStore(url: url, legacyURL: legacy)
        #expect(store.device == nil)
        #expect(FileManager.default.fileExists(atPath: legacy.path))

        // 你选了一颗，但还没认准（广播里没带地址，序列号也还没读到）：文件先留着
        let chosen = BoundDevice(serial: nil, mac: nil, uuid: "22222222-2222-2222-2222-222222222222", name: nil)
        store.save(chosen)
        #expect(FileManager.default.fileExists(atPath: legacy.path))

        // 认准了：用不着了
        store.save(DeviceChooser.merged(chosen, serial: "a1b2c3d4e5f60789", uuid: "22222222-2222-2222-2222-222222222222",
                                        mac: nil, name: nil))
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
        #expect(DeviceStore(url: url, legacyURL: legacy).device?.serial == "a1b2c3d4e5f60789")
    }
}
