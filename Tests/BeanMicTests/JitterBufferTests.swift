// SPDX-License-Identifier: Apache-2.0

import Foundation
import Testing
@testable import BeanMic

/// 用模拟时钟驱动缓冲：蓝牙那边按给定的时间表成批送来，声卡这边每 512 个样本（约 10.7 ms）取一次。
private final class JitterSim {
    static let rate = 48_000.0
    static let frame = 960 // 录音豆一帧 20 ms
    static let block = 512

    /// 起点固定成 0.15 秒，测试里的数字不跟着默认值变
    let buffer = JitterBuffer(config: .init(assumedSpread: 0.15))
    private(set) var pushed = 0
    private(set) var clock = 0.0
    private var out = [Float](repeating: 0, count: JitterSim.block)
    private let loud = [Float](repeating: 0.1, count: JitterSim.frame)

    /// 一批到达：`time` 时刻一次到 `frames` 帧
    struct Arrival {
        var time: Double
        var frames: Int
        var quiet = false
    }

    /// 从当前时刻跑到 `until`，期间按 `arrivals` 送数据（时间是绝对的模拟时刻）
    func run(until: Double, arrivals: [Arrival]) {
        var pending = arrivals.sorted { $0.time < $1.time }[...]
        let step = Double(Self.block) / Self.rate
        while clock < until {
            while let next = pending.first, next.time <= clock {
                for _ in 0..<next.frames {
                    loud.withUnsafeBufferPointer { buffer.push($0, quiet: next.quiet, now: next.time) }
                    pushed += Self.frame
                }
                pending = pending.dropFirst()
            }
            out.withUnsafeMutableBufferPointer { buffer.pop(into: $0.baseAddress!, frames: Self.block) }
            clock += step
        }
    }

    /// 每 20 ms 一帧，匀速到达
    static func steady(from start: Double, to end: Double, quiet: Bool = false) -> [Arrival] {
        stride(from: start, to: end, by: 0.02).map { Arrival(time: $0, frames: 1, quiet: quiet) }
    }

    /// 每 `period` 秒成批到一次（一批正好是这段时间的音频）
    static func bursts(from start: Double, to end: Double, period: Double, quiet: Bool = false) -> [Arrival] {
        let frames = Int((period / 0.02).rounded())
        return stride(from: start, to: end, by: period).map { Arrival(time: $0, frames: frames, quiet: quiet) }
    }

    /// 送进去的每个样本都有去处：已播放、还在缓冲里、作为安静帧被收紧、或被丢弃
    var accountedFor: Bool {
        let s = buffer.snapshot()
        let buffered = Int((s.bufferedSeconds * Self.rate).rounded())
        return pushed == s.playedSamples + buffered + s.trimmedQuietSamples + s.droppedSamples
    }
}

/// 用默认设置的缓冲跑一张到达时间表（全是说话声）
private final class JitterSimDefault {
    let buffer = JitterBuffer()
    private var out = [Float](repeating: 0, count: 512)
    private let loud = [Float](repeating: 0.1, count: 960)

    func run(until: Double, arrivals: [(time: Double, frames: Int)]) {
        var pending = arrivals.sorted { $0.time < $1.time }[...]
        var clock = 0.0
        while clock < until {
            while let next = pending.first, next.time <= clock {
                for _ in 0..<next.frames {
                    loud.withUnsafeBufferPointer { buffer.push($0, quiet: false, now: next.time) }
                }
                pending = pending.dropFirst()
            }
            out.withUnsafeMutableBufferPointer { buffer.pop(into: $0.baseAddress!, frames: 512) }
            clock += 512.0 / 48_000
        }
    }
}

@Suite("抖动缓冲")
struct JitterBufferTests {
    @Test("匀速到达：不放空、不丢样本，延迟不超过起播水位")
    func steadyArrival() {
        let sim = JitterSim()
        sim.run(until: 20, arrivals: JitterSim.steady(from: 0, to: 20))
        let s = sim.buffer.snapshot()
        #expect(s.playing)
        #expect(s.underruns == 0)
        #expect(s.droppedSamples == 0)
        #expect(s.trimmedQuietSamples == 0) // 没有安静帧就什么都不丢
        #expect(s.bufferedSeconds < 0.26)
        #expect(sim.accountedFor)
    }

    @Test("匀速到达且有安静的间隙：延迟被收紧到很低，说话声一个样本都不丢")
    func steadyArrivalTrimsInQuiet() {
        let sim = JitterSim()
        // 前 3 秒在说话，之后是安静的间隙
        sim.run(until: 3, arrivals: JitterSim.steady(from: 0, to: 3))
        let before = sim.buffer.snapshot()
        sim.run(until: 20, arrivals: JitterSim.steady(from: 3, to: 20, quiet: true))
        let after = sim.buffer.snapshot()
        #expect(after.underruns == 0)
        #expect(after.droppedSamples == 0)
        #expect(after.trimmedQuietSamples > 0)
        #expect(after.bufferedSeconds < before.bufferedSeconds)
        #expect(after.bufferedSeconds < 0.12)
        #expect(sim.accountedFor)
    }

    @Test("每 280 ms 成批到达（上游 issue #3 的情形）：自己学到要多攒一点，之后不再断")
    func burstyArrival() {
        let sim = JitterSim()
        sim.run(until: 10, arrivals: JitterSim.bursts(from: 0, to: 10, period: 0.28))
        let early = sim.buffer.snapshot()
        sim.run(until: 40, arrivals: JitterSim.bursts(from: 10.08, to: 40, period: 0.28))
        let late = sim.buffer.snapshot()
        // 只在最开始适应时允许断一两次
        #expect(early.underruns <= 2)
        #expect(late.underruns == early.underruns)
        #expect(late.droppedSamples == 0)
        #expect(late.trimmedQuietSamples == 0)
        #expect(late.spreadSeconds > 0.2)
        #expect(late.bufferedSeconds < 0.7)
        #expect(sim.accountedFor)
    }

    @Test("成批到达且有安静的间隙：多余的延迟被收掉，但不至于断流")
    func burstyArrivalTrimsInQuiet() {
        let sim = JitterSim()
        sim.run(until: 6, arrivals: JitterSim.bursts(from: 0, to: 6, period: 0.28))
        let before = sim.buffer.snapshot()
        sim.run(until: 40, arrivals: JitterSim.bursts(from: 6.16, to: 40, period: 0.28, quiet: true))
        let after = sim.buffer.snapshot()
        #expect(after.underruns == before.underruns)
        #expect(after.droppedSamples == 0)
        #expect(after.trimmedQuietSamples > 0)
        #expect(sim.accountedFor)
    }

    @Test("中途卡顿 300 ms：断一次，积压的声音随后补上，不丢")
    func singleStall() {
        let sim = JitterSim()
        sim.run(until: 8, arrivals: JitterSim.steady(from: 0, to: 8))
        #expect(sim.buffer.snapshot().underruns == 0)
        // 8.0–8.3 秒什么都没到，8.3 秒时一次补齐这 15 帧，然后恢复匀速
        var arrivals = [JitterSim.Arrival(time: 8.3, frames: 15)]
        arrivals += JitterSim.steady(from: 8.3, to: 20)
        sim.run(until: 20, arrivals: arrivals)
        let s = sim.buffer.snapshot()
        #expect(s.underruns == 1)
        #expect(s.droppedSamples == 0)
        #expect(s.playing)
        #expect(sim.accountedFor)
    }

    @Test("没卡顿却多倒出一大段（2.5 秒）：整段丢掉，落回起播水位，延迟不会长期挂着")
    func backlogDump() {
        let sim = JitterSim()
        sim.run(until: 5, arrivals: JitterSim.steady(from: 0, to: 5))
        let before = sim.buffer.snapshot()
        var arrivals = [JitterSim.Arrival(time: 5, frames: 125)] // 2.5 秒
        arrivals += JitterSim.steady(from: 5, to: 10)
        sim.run(until: 10, arrivals: arrivals)
        let s = sim.buffer.snapshot()
        #expect(s.droppedSamples > 48_000 * 2)
        #expect(s.playing)
        #expect(s.underruns == 0)
        #expect(s.bufferedSeconds < 0.4)
        #expect(s.prebufferSeconds <= before.prebufferSeconds) // 这次倾倒没有被当成抖动
        #expect(sim.accountedFor)
    }

    @Test("卡了 2.5 秒后一口气补发：只断这一次，恢复后回到实时，之后的延迟不受影响")
    func longStallThenFlush() {
        let sim = JitterSim()
        sim.run(until: 5, arrivals: JitterSim.steady(from: 0, to: 5))
        let before = sim.buffer.snapshot()
        var arrivals = [JitterSim.Arrival(time: 7.5, frames: 125)]
        arrivals += JitterSim.steady(from: 7.5, to: 12)
        sim.run(until: 12, arrivals: arrivals)
        let s = sim.buffer.snapshot()
        #expect(s.underruns == before.underruns + 1)
        #expect(s.playing)
        #expect(s.droppedSamples > 48_000 * 2)
        #expect(s.bufferedSeconds < 0.4)
        #expect(s.prebufferSeconds <= before.prebufferSeconds)
        #expect(sim.accountedFor)
    }

    @Test("补发分几批到：倒完时仍然落在起播水位附近，而不是停在「刚好没到上限」")
    func flushInBatches() {
        let sim = JitterSim()
        sim.run(until: 5, arrivals: JitterSim.steady(from: 0, to: 5))
        var arrivals = [0.0, 0.1, 0.2].map { JitterSim.Arrival(time: 8 + $0, frames: 50) }
        arrivals += JitterSim.steady(from: 8.2, to: 14)
        sim.run(until: 14, arrivals: arrivals)
        let s = sim.buffer.snapshot()
        #expect(s.underruns == 1)
        #expect(s.playing)
        #expect(s.bufferedSeconds < 0.4)
        #expect(sim.accountedFor)
    }

    @Test("卡住的那段设备没有补发（中间丢了一段）：链路一恢复就接着放，不多等")
    func gapWithoutFlush() {
        let sim = JitterSim()
        sim.run(until: 5, arrivals: JitterSim.steady(from: 0, to: 5))
        let before = sim.buffer.snapshot()
        let arrivals = JitterSim.steady(from: 7, to: 12)
        sim.run(until: 7.35, arrivals: arrivals.filter { $0.time < 7.35 })
        #expect(sim.buffer.snapshot().playing) // 恢复后约 0.2 秒就续上了
        sim.run(until: 12, arrivals: arrivals.filter { $0.time >= 7.35 })
        let s = sim.buffer.snapshot()
        #expect(s.underruns == 1)
        #expect(s.droppedSamples == 0)
        #expect(s.bufferedSeconds < 0.3)
        #expect(s.prebufferSeconds <= before.prebufferSeconds)
        #expect(sim.accountedFor)
    }

    @Test("卡一秒左右的补发不丢：话都留着，等安静的间隙再把延迟收回来")
    func moderateStallKeepsSpeech() {
        let sim = JitterSim()
        sim.run(until: 8, arrivals: JitterSim.steady(from: 0, to: 8))
        var arrivals = [JitterSim.Arrival(time: 9, frames: 50)] // 这 1 秒里说的话
        arrivals += JitterSim.steady(from: 9, to: 11)
        sim.run(until: 11, arrivals: arrivals)
        let kept = sim.buffer.snapshot()
        #expect(kept.droppedSamples == 0)
        #expect(kept.trimmedQuietSamples == 0)
        #expect(kept.bufferedSeconds > 0.9)

        sim.run(until: 20, arrivals: JitterSim.steady(from: 11, to: 20, quiet: true))
        let s = sim.buffer.snapshot()
        #expect(s.droppedSamples == 0)
        #expect(s.underruns == 1)
        #expect(s.bufferedSeconds < 0.15)
        #expect(sim.accountedFor)
    }

    @Test("成批到达的链路卡了两秒：学到的抖动还在，恢复后不用重新适应")
    func burstyLinkSurvivesStall() {
        let sim = JitterSim()
        sim.run(until: 9.9, arrivals: JitterSim.bursts(from: 0, to: 9.9, period: 0.28))
        let before = sim.buffer.snapshot()
        // 10.08–11.76 的 7 批没到，12.04 时连同这一批一次补齐，之后照常
        var arrivals = [JitterSim.Arrival(time: 12.04, frames: 112)]
        arrivals += JitterSim.bursts(from: 12.32, to: 30, period: 0.28)
        sim.run(until: 30, arrivals: arrivals)
        let s = sim.buffer.snapshot()
        #expect(s.underruns == before.underruns + 1)
        #expect(s.droppedSamples > 0)
        #expect(abs(s.spreadSeconds - before.spreadSeconds) < 0.03)
        #expect(s.bufferedSeconds < 0.7)
        #expect(sim.accountedFor)
    }

    @Test("一次偶然的卡顿不会一直留在之后每一次的起播延迟里")
    func carriedSpreadFades() {
        let sim = JitterSim()
        // 第一路：中途卡了 0.5 秒
        var arrivals = JitterSim.steady(from: 0, to: 2)
        arrivals.append(JitterSim.Arrival(time: 2.5, frames: 25))
        arrivals += JitterSim.steady(from: 2.5, to: 4)
        sim.run(until: 4, arrivals: arrivals)
        #expect(sim.buffer.snapshot().prebufferSeconds > 0.6)
        sim.buffer.reset()
        // 紧接着的下一路还记着
        #expect(sim.buffer.snapshot().prebufferSeconds > 0.6)
        // 之后三路都很顺，每路 3 秒（一次听写的长度）
        for round in 0..<3 {
            let from = 4 + Double(round) * 3
            sim.run(until: from + 3, arrivals: JitterSim.steady(from: from, to: from + 3))
            #expect(sim.buffer.snapshot().underruns == 0)
            sim.buffer.reset()
        }
        #expect(sim.buffer.snapshot().prebufferSeconds < 0.25)
    }

    @Test("真机的到达节奏（固件 04.92：每 0.1–0.3 秒一批）：默认设置下从第一句话起就不断流")
    func realDevicePattern() {
        // 2026-12-25 实测 11 秒：约 50 批，相邻两批间隔 40–300 ms，每批是这段时间里攒下的声音
        let sim = JitterSimDefault()
        let gaps = [0.22, 0.30, 0.16, 0.26, 0.12, 0.28, 0.20, 0.30, 0.10, 0.24, 0.18, 0.28]
        var arrivals: [(time: Double, frames: Int)] = []
        var t = 0.0
        var index = 0
        while t < 40 {
            let gap = gaps[index % gaps.count]
            index += 1
            t += gap
            arrivals.append((t, Int((gap / 0.02).rounded())))
        }
        sim.run(until: 40, arrivals: arrivals)
        let s = sim.buffer.snapshot()
        #expect(s.playing)
        #expect(s.underruns == 0)
        #expect(s.droppedSamples == 0)
        #expect(s.spreadSeconds > 0.2 && s.spreadSeconds < 0.35)
        #expect(s.bufferedSeconds < 0.8)
    }

    @Test("没有数据时输出静音；新一路流开始时清空")
    func silenceAndReset() {
        let buffer = JitterBuffer()
        var out = [Float](repeating: 1, count: 256)
        out.withUnsafeMutableBufferPointer { buffer.pop(into: $0.baseAddress!, frames: 256) }
        #expect(out.allSatisfy { $0 == 0 })

        let sim = JitterSim()
        sim.run(until: 2, arrivals: JitterSim.steady(from: 0, to: 2))
        #expect(sim.buffer.snapshot().playing)
        sim.buffer.reset()
        let s = sim.buffer.snapshot()
        #expect(!s.playing)
        #expect(s.bufferedSeconds == 0)
        #expect(s.playedSamples == 0)
    }

    @Test("起播时淡入，放空时淡出，不出咔哒声")
    func fades() {
        let buffer = JitterBuffer(config: .init(assumedSpread: 0.15))
        let frame = [Float](repeating: 0.5, count: 960)
        // 一次送够起播水位
        for _ in 0..<15 { frame.withUnsafeBufferPointer { buffer.push($0, quiet: false, now: 0) } }
        var out = [Float](repeating: 0, count: 512)
        out.withUnsafeMutableBufferPointer { buffer.pop(into: $0.baseAddress!, frames: 512) }
        #expect(out[0] < 0.01) // 从接近 0 开始
        #expect(out[511] == 0.5) // 很快到满幅

        // 取到放空：最后一块的末尾淡出到 0，后面补零
        var last = [Float](repeating: 1, count: 512)
        for _ in 0..<40 {
            last.withUnsafeMutableBufferPointer { buffer.pop(into: $0.baseAddress!, frames: 512) }
            if buffer.snapshot().underruns > 0 { break }
        }
        #expect(buffer.snapshot().underruns == 1)
        #expect(last[511] == 0)
        let firstZero = last.firstIndex(of: 0) ?? 0
        if firstZero > 1 { #expect(last[firstZero - 1] < 0.02) }
    }
}
