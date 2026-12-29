// SPDX-License-Identifier: Apache-2.0

import CoreBluetooth
import Foundation

public enum LinkError: Error, CustomStringConvertible {
    case bluetooth(String)
    case timeout(String)
    case disconnected
    case missing(String)

    public var description: String {
        switch self {
        case let .bluetooth(s): return "蓝牙不可用：\(s)"
        case let .timeout(s): return "超时：\(s)"
        case .disconnected: return "连接断开"
        case let .missing(s): return "没找到 \(s)"
        }
    }
}

public struct Discovered {
    public let peripheral: CBPeripheral
    public let name: String
    public let rssi: Int
    public let mac: String?
    public let bound: Bool?
    public let serviceMatch: Bool
    public let manufacturer: [UInt8]
}

public enum UUIDs {
    public static let service = CBUUID(string: "020CF5DA-0000-1000-8000-00805F9B34FB")
    public static let write = CBUUID(string: "00007777-0000-1000-8000-00805F9B34FB")
    public static let notify = CBUUID(string: "00008888-0000-1000-8000-00805F9B34FB")
}

/// CoreBluetooth 薄封装。所有状态只在 `q` 上读写。
public final class Link: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, TransferChannel, @unchecked Sendable {
    private let q = DispatchQueue(label: "d3200.ble")
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var assembler = FrameAssembler()
    /// 完整连上（通知已打开）之后才为 true；连接过程中失败/超时导致的断开不算「掉线」
    private var established = false

    private var poweredOn: CheckedContinuation<Void, Error>?
    private var connecting: CheckedContinuation<Void, Error>?
    private var found: [UUID: Discovered] = [:]
    private var waiters: [(id: Int, match: (Packet) -> Bool, cont: CheckedContinuation<Packet, Error>)] = []
    private var nextWaiter = 0
    /// 先登记、后等的帧（见 latch）
    private var latches: [(match: (Packet) -> Bool, latch: Latch)] = []

    /// 每收到一帧都会在 BLE 队列上回调（用于收文件分片这类连续数据）。
    public var onPacket: ((Packet) -> Void)?
    /// 常驻：每一帧都会回调（按键、充电这类设备主动发的事件从这里拿），与传输用的 onPacket 互不影响
    public var onEvent: ((Packet) -> Void)?
    /// 连接断开（BLE 队列上回调）
    public var onDisconnect: (() -> Void)?
    public var verbose = false
    /// 连接过程的日志（GATT 已连接、服务、通知、断开…）交给谁；不设就写标准错误（命令行和 Mac App 一直是这样）。
    /// iOS 版设成写进 App 的日志文件，在「设置 → 日志」里看。BLE 队列上回调
    public var logHandler: ((String) -> Void)?
    public private(set) var rxBytes = 0
    /// 最近一次收到「没人在收」的文件分片（没有下载在进行，onPacket 为 nil）的时刻：录音豆还在发上一次请求的数据。
    /// 只在 BLE 队列上改；读用 `straySliceAge`
    private var lastStraySlice: Date?
    private var straySlices = 0

    public override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: q)
    }

    #if os(iOS)
    /// iOS：带状态恢复标识建 CBCentralManager。App 被系统结束后，挂着的连接、连上的设备有事件时系统会在后台把 App 拉起来，
    /// 在 `centralManager(_:willRestoreState:)` 里交还当时的设备（取用见 `takeRestored`）
    public init(restoreIdentifier: String) {
        super.init()
        central = CBCentralManager(delegate: self, queue: q, options: [CBCentralManagerOptionRestoreIdentifierKey: restoreIdentifier])
    }

    /// 系统恢复时交还的设备（第一个是我们的录音豆）
    private var restored: [CBPeripheral] = []

    public func centralManager(_ c: CBCentralManager, willRestoreState dict: [String: Any]) {
        let ps = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        restored = ps
        for p in ps { p.delegate = self }
        log("系统恢复了蓝牙状态：\(ps.map { "\($0.identifier.uuidString) 状态 \($0.state.rawValue)" }.joined(separator: "，"))")
    }

    /// 取走系统恢复时交还的设备（取一次就清掉）
    public func takeRestored() -> [CBPeripheral] {
        q.sync { defer { restored = [] }; return restored }
    }

    /// 取消挂着的 connect（iOS 的 connect 可以不超时，「忘掉这台设备」时要能叫停）
    public func cancelConnect() {
        q.sync {
            stopAssistScan()
            if let p = peripheral { central.cancelPeripheralConnection(p) }
            finishConnect(.failure(LinkError.disconnected))
        }
    }
    #endif

    // MARK: 准备

    public func waitPoweredOn() async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            q.async {
                if self.central.state == .poweredOn { c.resume(); return }
                self.poweredOn = c
                // 偶发：系统蓝牙服务十几秒才回报状态
                self.q.asyncAfter(deadline: .now() + 20) {
                    guard let p = self.poweredOn else { return }
                    self.poweredOn = nil
                    p.resume(throwing: LinkError.bluetooth(self.stateName))
                }
            }
        }
    }

    private var stateName: String {
        switch central.state {
        case .unauthorized: return "没有蓝牙权限（系统设置 → 隐私与安全性 → 蓝牙，给运行这个命令的 App 打开）"
        case .poweredOff: return "蓝牙已关闭"
        case .unsupported: return "不支持"
        default:
            // 系统弹出的「要不要允许使用蓝牙」还没有回答时，状态一直是「未知」
            if CBCentralManager.authorization == .notDetermined {
                return "还没有蓝牙权限（系统正在询问，请在弹出的提示里点「允许」）"
            }
            return "状态 \(central.state.rawValue)"
        }
    }

    public func centralManagerDidUpdateState(_ c: CBCentralManager) {
        guard let p = poweredOn else { return }
        if c.state == .poweredOn { poweredOn = nil; p.resume() }
        else if c.state == .unauthorized || c.state == .unsupported || c.state == .poweredOff {
            poweredOn = nil; p.resume(throwing: LinkError.bluetooth(stateName))
        }
    }

    // MARK: 扫描

    /// 扫描 `seconds` 秒。`all` 为 true 时也返回不像 D3200 的有名设备，便于排查。
    /// `services`：只扫这些服务（iOS 在后台必须这样，`nil` 在后台什么都收不到）；Mac 不传
    public func scan(seconds: Double, all: Bool = false, services: [CBUUID]? = nil) async -> [Discovered] {
        q.sync { found = [:]; central.scanForPeripherals(withServices: services, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]) }
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
        return q.sync {
            central.stopScan()
            return found.values.filter { all || $0.serviceMatch || $0.name.lowercased().contains("soundcore") }
                .sorted { $0.rssi > $1.rssi }
        }
    }

    public func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral,
                               advertisementData ad: [String: Any], rssi: NSNumber) {
        heardIDs.insert(p.identifier)
        let services = (ad[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? [])
            + (ad[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID] ?? [])
            + Array((ad[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] ?? [:]).keys)
        let match = services.contains { $0 == UUIDs.service || $0.uuidString.uppercased().contains("F5DA") }
        var mfr = (ad[CBAdvertisementDataManufacturerDataKey] as? Data).map { Array($0) } ?? []
        var name = (ad[CBAdvertisementDataLocalNameKey] as? String) ?? p.name ?? ""
        // 同一台设备的广播分好几种包（有的带服务和厂商数据，有的只带名字），系统可能分几次报上来。
        // 合并着记：后到的包不能把先到的包认出来的东西冲掉，不然一台录音豆会时而「像」时而「不像」、地址时有时无
        let old = found[p.identifier]
        guard match || !name.isEmpty || old != nil else { return }
        let anyMatch = match || (old?.serviceMatch ?? false)
        if mfr.isEmpty { mfr = old?.manufacturer ?? [] }
        if name.isEmpty { name = old?.name ?? "" }
        var mac: String?
        var bound: Bool?
        if anyMatch, mfr.count >= 7 {
            mac = mfr[0..<6].map { String(format: "%02X", $0) }.joined(separator: ":")
            bound = (mfr[6] & 0x80) != 0
        }
        // 信号强度读不到时系统给 127：不拿它盖掉读到过的。读到的取这一轮里最强的一次：
        // 同一台设备的单个广播包读数受反射影响，前后能差出四五十 dB（2026-12-26 实测 −35 … −85），最强的那次最接近真实距离
        let oldStrength = old.map(\.rssi).flatMap { $0 < 0 ? $0 : nil }
        let strength = rssi.intValue < 0 ? max(rssi.intValue, oldStrength ?? Int.min) : (old?.rssi ?? rssi.intValue)
        found[p.identifier] = Discovered(peripheral: p, name: name, rssi: strength, mac: mac ?? old?.mac,
                                         bound: bound ?? old?.bound, serviceMatch: anyMatch, manufacturer: mfr)
    }

    /// 之前连过的设备，直接用系统记住的 identifier 取回来。
    public func retrieve(_ id: UUID) -> CBPeripheral? {
        q.sync { central.retrievePeripherals(withIdentifiers: [id]).first }
    }

    /// 系统里已经连着（例如在系统蓝牙里配对、或其它进程连着）的录音豆，不广播也能直接取回来。
    public func retrieveConnected() -> [CBPeripheral] {
        q.sync { central.retrieveConnectedPeripherals(withServices: [UUIDs.service]) }
    }

    // MARK: 连接

    /// `scanAssist`：连接挂着的同时开着扫描。按系统记住的 identifier 直连时，系统要先收到设备的广播才连得上；
    /// 新启动的进程里光等常常 8 秒都等不到（开发版日志里启动后的直连约八成超时，改扫描后几秒就连上），
    /// 主动扫描让系统更快看到广播。连上、失败或超时都会停掉扫描。
    ///
    /// `timeout` 为 nil：不超时（iOS：挂着等录音豆进范围，系统在后台也会连上）。`scanServices`：辅助扫描只扫这些服务
    /// （iOS 后台必须指定）；Mac 都不传，行为不变
    public func connect(_ p: CBPeripheral, timeout: Double? = 25, scanAssist: Bool = false, scanServices: [CBUUID]? = nil) async throws {
        // CBUUID 不是 Sendable，但创建后不可变，带进 BLE 队列没问题
        nonisolated(unsafe) let scanServices = scanServices
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            q.async {
                self.peripheral = p
                self.writeChar = nil
                self.assembler = FrameAssembler()
                p.delegate = self
                self.connecting = c
                #if os(iOS)
                // 系统恢复时交还的、已经连着的设备：不用再连，直接重新发现服务、打开通知
                if p.state == .connected {
                    self.log("设备已经连着（系统恢复），重新发现服务…")
                    p.discoverServices(nil)
                } else {
                    self.central.connect(p)
                }
                #else
                self.central.connect(p)
                #endif
                if scanAssist {
                    self.assistScanning = true
                    self.central.scanForPeripherals(withServices: scanServices, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
                }
                guard let timeout else { return }
                self.q.asyncAfter(deadline: .now() + timeout) {
                    guard let c = self.connecting else { return }
                    self.connecting = nil
                    self.stopAssistScan()
                    self.central.cancelPeripheralConnection(p)
                    c.resume(throwing: LinkError.timeout("连接 / 发现服务"))
                }
            }
        }
    }

    private var assistScanning = false
    private func stopAssistScan() {
        guard assistScanning else { return }
        assistScanning = false
        central.stopScan()
    }

    private func finishConnect(_ r: Result<Void, Error>) {
        guard let c = connecting else { return }
        connecting = nil
        stopAssistScan()
        if case .success = r { established = true }
        c.resume(with: r)
    }

    /// 这个回调是不是「现在这条连接」的。之前叫停的连接、核对后放掉的另一台设备，
    /// 它们迟到的回调不能算到现在这条头上
    private func isCurrent(_ p: CBPeripheral) -> Bool {
        #if os(iOS)
        return true // iOS 有系统恢复交还设备的流程（那时还没有「现在这条」），保持原样
        #else
        return p.identifier == peripheral?.identifier
        #endif
    }

    public func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        #if !os(iOS)
        // 连上的不是现在要连的那一台，或者已经没人在等这次连接（叫停、超时之后系统才连上）：放掉，别让它挂着
        guard isCurrent(p), connecting != nil else {
            log("连上了一条已经不要的连接，放掉")
            c.cancelPeripheralConnection(p)
            return
        }
        #endif
        log("GATT 已连接，发现服务…")
        stopAssistScan()
        p.discoverServices(nil)
    }

    public func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        guard isCurrent(p) else { return }
        finishConnect(.failure(error ?? LinkError.disconnected))
    }

    public func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        // 没连成就被叫停的连接，系统事后补报的「正常断开」不记：找不到录音豆时每一轮都有一条，会把日志淹掉
        if error != nil || established { log("断开：\(error?.localizedDescription ?? "正常")") }
        guard isCurrent(p) else { return }
        finishConnect(.failure(LinkError.disconnected))
        if p.identifier == peripheral?.identifier, established {
            established = false
            onDisconnect?()
        }
        let w = waiters
        waiters = []
        w.forEach { $0.cont.resume(throwing: LinkError.disconnected) }
    }

    public func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard isCurrent(p) else { return }
        let services = p.services ?? []
        log("服务：" + services.map(\.uuid.uuidString).joined(separator: ", "))
        // D3200 服务排前面
        for s in services.sorted(by: { a, _ in a.uuid == UUIDs.service }) {
            p.discoverCharacteristics(nil, for: s)
        }
        if services.isEmpty { finishConnect(.failure(LinkError.missing("GATT 服务"))) }
    }

    public func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        guard isCurrent(p) else { return }
        for ch in s.characteristics ?? [] {
            if verbose { log("  \(s.uuid) / \(ch.uuid) props=\(ch.properties.rawValue)") }
            if ch.uuid == UUIDs.write, writeChar == nil { writeChar = ch }
            if ch.uuid == UUIDs.notify, ch.properties.contains(.notify) || ch.properties.contains(.indicate) {
                p.setNotifyValue(true, for: ch)
            }
        }
    }

    public func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor ch: CBCharacteristic, error: Error?) {
        guard isCurrent(p) else { return }
        if let error { finishConnect(.failure(error)); return }
        guard ch.uuid == UUIDs.notify, ch.isNotifying else { return }
        if writeChar == nil { finishConnect(.failure(LinkError.missing("写特征 …7777…"))); return }
        log("通知已打开，MTU 写入上限 \(p.maximumWriteValueLength(for: .withoutResponse)) 字节")
        finishConnect(.success(()))
    }

    // MARK: 收发

    public func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        #if !os(iOS)
        // 已经放掉的连接（握手没过、核对后不是要连的那一台）在真正断开之前还会来几帧：不收
        guard established, isCurrent(p) else { return }
        #endif
        guard ch.uuid == UUIDs.notify, let v = ch.value else { return }
        rxBytes += v.count
        for pkt in assembler.feed(Array(v)) {
            // 普通音频片太多不打印；1A/12（可能是重点标记）照常打印
            if verbose, !(Rx.isTransport(pkt) && pkt.id == Rx.fileSlice) {
                log("\(pkt)  \(pkt.raw.prefix(48).hex)\(pkt.raw.count > 48 ? " …" : "")")
            }
            if onPacket == nil, Rx.isTransport(pkt), pkt.id == Rx.fileSlice || pkt.id == Rx.fileSliceMark {
                lastStraySlice = Date()
                straySlices += 1
            }
            onPacket?(pkt)
            onEvent?(pkt)
            for l in latches where l.latch.packet == nil && l.match(pkt) { l.latch.packet = pkt }
            if let idx = waiters.firstIndex(where: { $0.match(pkt) }) {
                waiters.remove(at: idx).cont.resume(returning: pkt)
            }
        }
    }

    public func send(_ frame: [UInt8]) throws {
        try q.sync { try sendOnQueue(frame) }
    }

    /// 发一条命令并等第一条满足 `match` 的回包。
    public func request(_ frame: [UInt8], timeout: Double = 6, label: String,
                        match: @escaping (Packet) -> Bool) async throws -> Packet {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Packet, Error>) in
            q.async {
                let id = self.nextWaiter
                self.nextWaiter += 1
                self.waiters.append((id, match, c))
                do { try self.sendOnQueue(frame) } catch {
                    self.waiters.removeAll { $0.id == id }
                    c.resume(throwing: error)
                    return
                }
                self.q.asyncAfter(deadline: .now() + timeout) {
                    guard let i = self.waiters.firstIndex(where: { $0.id == id }) else { return }
                    self.waiters.remove(at: i).cont.resume(throwing: LinkError.timeout(label))
                }
            }
        }
    }

    /// 只等不发。
    public func wait(timeout: Double, label: String, match: @escaping (Packet) -> Bool) async throws -> Packet {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Packet, Error>) in
            q.async {
                let id = self.nextWaiter
                self.nextWaiter += 1
                self.waiters.append((id, match, c))
                self.q.asyncAfter(deadline: .now() + timeout) {
                    guard let i = self.waiters.firstIndex(where: { $0.id == id }) else { return }
                    self.waiters.remove(at: i).cont.resume(throwing: LinkError.timeout(label))
                }
            }
        }
    }

    /// 一个登记好的等待：登记之后到的第一条匹配帧会被记住
    public final class Latch: @unchecked Sendable {
        fileprivate var packet: Packet?
    }

    /// 先登记、后等：发命令之前登记，命令的后续帧（比如结束录音回包之后紧跟的 1A/0A）来得再快也不会错过。
    /// 登记之后要用 `value(of:timeout:)` 取，取完就注销。
    public func latch(match: @escaping (Packet) -> Bool) -> Latch {
        q.sync {
            let l = Latch()
            latches.append((match, l))
            return l
        }
    }

    /// 等登记过的帧，最多 `timeout` 秒：到了返回这一帧，超时返回 nil。之后不再记录。
    public func value(of l: Latch, timeout: Double) async -> Packet? {
        let end = Date().addingTimeInterval(timeout)
        while true {
            let p = q.sync { l.packet }
            if p != nil || Date() >= end {
                q.sync { latches.removeAll { $0.latch === l } }
                return p
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func sendOnQueue(_ frame: [UInt8]) throws {
        guard let p = peripheral, let ch = writeChar, p.state == .connected else { throw LinkError.disconnected }
        if verbose { log("TX \(frame.hex)") }
        let type: CBCharacteristicWriteType = ch.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        let chunk = max(20, p.maximumWriteValueLength(for: type))
        for start in stride(from: 0, to: frame.count, by: chunk) {
            p.writeValue(Data(frame[start..<min(start + chunk, frame.count)]), for: ch, type: type)
        }
    }

    /// 现在一次能写多少字节（没连着为 nil）。刚连上、MTU 还没协商完时是 20
    public var writeLimit: Int? {
        q.sync {
            guard let p = peripheral, let ch = writeChar, p.state == .connected else { return nil }
            return p.maximumWriteValueLength(for: ch.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse)
        }
    }

    /// 等写入上限超过 20 字节（MTU 协商完），最多等 `timeout` 秒；返回最后看到的上限
    public func waitForWriteLimit(timeout: Double = 3) async -> Int? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let n = writeLimit
            if n == nil || n! > 20 || Date() >= deadline { return n }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// 放掉这条连接，不回调 `onDisconnect`（连接还没建立好、握手没成功时用：调用方自己的重试会重新连，
    /// 不该再被当成一次掉线）
    public func dropConnection() {
        q.sync {
            established = false
            if let p = peripheral { central.cancelPeripheralConnection(p) }
        }
    }

    /// 在 BLE 队列上执行一段代码（给 onPacket 回调之外的状态读写用）。
    public func sync<T>(_ body: () throws -> T) rethrows -> T { try q.sync(execute: body) }

    /// 离上次收到没人在收的文件分片过了多少秒（没收到过为 nil），和累计收到几包这样的分片
    public func straySliceAge(now: Date = Date()) -> (age: Double?, count: Int) {
        q.sync { (lastStraySlice.map { now.timeIntervalSince($0) }, straySlices) }
    }

    /// 连着、通知已打开。只在 `sync` 里读
    public var isConnected: Bool { established && peripheral?.state == .connected }

    /// 实验用：开 / 关通知特征的订阅（不断开连接）
    public func setNotify(_ on: Bool) {
        q.sync {
            guard let p = peripheral else { return }
            for sv in p.services ?? [] { for ch in sv.characteristics ?? [] where ch.uuid == UUIDs.notify { p.setNotifyValue(on, for: ch) } }
        }
    }

    public func disconnect() {
        q.sync { if let p = peripheral { central.cancelPeripheralConnection(p) } }
    }

    // MARK: BeanMic 菜单栏版加的
    //
    // 上面原有的方法改了两处，都只在 macOS 上生效（iOS 的系统恢复流程保持原样）：
    //   · `didDiscover`：同一台设备的几种广播包合并着记；信号强度取这一轮里最强的一次，读不到的不覆盖读到过的。
    //   · 各个回调先核对是不是「现在这条连接」的（`isCurrent`）；已经放掉的连接上迟到的数据不收；
    //     没人在等的连接连上了就放掉。
    //   · 没连成的连接事后补报的「正常断开」不写日志；`didDiscover` 顺带数一下听到了多少台设备。
    // 其余都是下面新增的方法。

    /// 叫停挂着的 connect，让它的调用方马上收到 `LinkError.disconnected`；没有在连就什么都不做。
    /// macOS 上取消一条还没连上的连接，系统不回调 `didDisconnectPeripheral`，不叫停的话调用方要一直等到超时。
    /// （iOS 的 `cancelConnect` 不看有没有在连，会把已经建立好的连接也断掉，所以另写一个）
    public func abortConnect() {
        q.sync {
            guard connecting != nil else { return }
            if let p = peripheral { central.cancelPeripheralConnection(p) }
            finishConnect(.failure(LinkError.disconnected))
        }
    }

    /// 扫描最多 `seconds` 秒；一看到满足 `until` 的设备就提前结束（要找的那台出现了，不必扫满）。
    /// 返回和 `scan(seconds:)` 一样：像录音豆的设备，信号从强到弱
    public func scan(upTo seconds: Double, until: (Discovered) -> Bool) async -> [Discovered] {
        q.sync { found = [:]; central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]) }
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if q.sync(execute: { found.values.contains(where: until) }) { break }
        }
        return q.sync {
            central.stopScan()
            return found.values.filter { $0.serviceMatch || $0.name.lowercased().contains("soundcore") }
                .sorted { $0.rssi > $1.rssi }
        }
    }

    /// 清掉记着的扫描结果。之后 `sightings()` 只会有从这一刻起看到的设备
    public func clearSightings() {
        q.sync { found = [:] }
    }

    /// 最近看到的设备：包括连接挂着时辅助扫描看到的（那期间没有别的办法知道周围有什么）
    public func sightings() -> [Discovered] {
        q.sync { Array(found.values) }
    }

    /// 从上次 `resetHeard()` 起，扫描里听到过广播的设备（任何蓝牙设备都算，不只是录音豆）
    private var heardIDs = Set<UUID>()

    /// 重新开始数「听到了多少台设备的广播」
    public func resetHeard() {
        q.sync { heardIDs = [] }
    }

    /// 从上次 `resetHeard()` 起听到多少台蓝牙设备的广播。
    /// 用来分清「录音豆没在广播」（周围别的设备照样听得到）和「这台 Mac 这会儿什么都扫不到」
    public func heardCount() -> Int {
        q.sync { heardIDs.count }
    }

    private var lastSignal: (rssi: Int, at: Date)?

    /// 请系统读一次已连接设备的信号强度；结果稍后用 `signal()` 取。没连着就什么都不做
    public func refreshSignal() {
        q.async {
            guard self.established, let p = self.peripheral, p.state == .connected else { return }
            p.readRSSI()
        }
    }

    public func peripheral(_ p: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard error == nil, p.identifier == peripheral?.identifier else { return }
        lastSignal = (RSSI.intValue, Date())
    }

    /// 最近一次读到的信号强度（dBm）和读到的时刻；没读到过是 nil
    public func signal() -> (rssi: Int, at: Date)? {
        q.sync { lastSignal }
    }

    private func log(_ s: String) {
        if let logHandler { logHandler(s); return }
        FileHandle.standardError.write(Data("  · \(s)\n".utf8))
    }
}
