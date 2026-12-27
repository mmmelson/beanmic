// SPDX-License-Identifier: Apache-2.0

import Foundation

/// 实时流落后了多少。
///
/// 录音豆的「实时流」其实是边录边传录音文件：一帧不丢，按顺序发。蓝牙信号弱的时候传得比录得慢，
/// 送到 Mac 的声音就越来越「旧」，等信号好了再一口气补上。这里用每帧的序号（一帧 20 毫秒）
/// 对照它实际到达的时刻，算出现在比这一路流里最顺的时候晚了多少。
struct LagMeter {
    static let frameSeconds = 0.02
    /// 两边时钟的快慢差：允许基准每秒往后挪这么多，开几个小时的会也不会把时钟误差当成落后
    static let clockDrift = 0.0002
    /// 一批一批地来，两批之间本来就隔着两三百毫秒；停得比这久才算「正卡着」
    static let batchGap = 0.4

    private var first: (seq: UInt32, at: TimeInterval)?
    private var base = 0.0
    private var lastAt: TimeInterval = 0
    private(set) var current = 0.0
    private(set) var worst = 0.0

    mutating func note(seq: UInt32, at now: TimeInterval) {
        guard let start = first, seq >= start.seq else {
            // 第一帧，或者序号往回走了（换了一路流）：从这里重新算
            first = (seq, now)
            base = 0
            lastAt = now
            current = 0
            return
        }
        let offset = (now - start.at) - Double(seq - start.seq) * Self.frameSeconds
        base = min(offset, base + Self.clockDrift * (now - lastAt))
        lastAt = now
        current = offset - base
        if current > worst { worst = current }
    }

    /// 现在落后多少秒。正卡着没来的那段时间也算进去
    func lag(at now: TimeInterval) -> Double {
        guard first != nil else { return 0 }
        return current + max(0, now - lastAt - Self.batchGap)
    }
}

/// 连着时的蓝牙信号强度：把读数平滑一下，并判断录音豆是不是「离得太远」。
///
/// 离得太远时不该发起临时收音：实时流会越拖越晚，更要紧的是连接随时会断，
/// 而断了线 Mac 就停不掉自己开的那段录音了（录音豆会一直录到连回来、有人处理为止）。
/// 2026-12-25 实测：扫描信号 −84 … −96 dBm 时，空闲挂着每几分钟断一次；−85 dBm 时开始收音 5 秒后断线。
struct SignalGauge {
    /// 平滑后低到这个值算太远；回到 `nearAbove` 以上才算回来（中间留 6 dB，免得在边上来回跳）
    static let farBelow = -86.0
    static let nearAbove = -80.0
    /// 新读数占的分量
    static let weight = 0.35

    private(set) var average: Double?
    private(set) var tooFar = false
    private var readings = 0
    private var lastAt: Date?

    /// 记一次读数。同一次读数重复送进来、或者读数无效（系统读不到时给 127）就忽略，返回 false
    @discardableResult
    mutating func note(rssi: Int, at: Date) -> Bool {
        guard rssi < 0, rssi > -128, at != lastAt else { return false }
        lastAt = at
        readings += 1
        let value = Double(rssi)
        let next = average.map { $0 * (1 - Self.weight) + value * Self.weight } ?? value
        average = next
        // 一次读数说明不了什么，至少两次才下结论
        if tooFar {
            if next >= Self.nearAbove { tooFar = false }
        } else if readings >= 2, next <= Self.farBelow {
            tooFar = true
        }
        return true
    }

    mutating func reset() {
        self = SignalGauge()
    }
}
