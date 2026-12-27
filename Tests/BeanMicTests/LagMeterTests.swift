// SPDX-License-Identifier: Apache-2.0

import Foundation
import Testing
@testable import BeanMic

@Suite("实时流落后多少")
struct LagMeterTests {
    /// 真机的节奏：每 220 毫秒到一批，一批 11 帧
    private func feedBatches(_ meter: inout LagMeter, from seq: inout UInt32, at time: inout Double,
                             seconds: Double, framesPerBatch: Int = 11, every: Double = 0.22) {
        let end = time + seconds
        while time < end {
            for _ in 0 ..< framesPerBatch {
                meter.note(seq: seq, at: time)
                seq += 1
            }
            time += every
        }
    }

    @Test("信号好：一批一批按时到，落后量很小")
    func healthy() {
        var meter = LagMeter()
        var seq: UInt32 = 40
        var time = 100.0
        feedBatches(&meter, from: &seq, at: &time, seconds: 60)
        #expect(meter.worst < 0.3)
        #expect(meter.lag(at: time) < 0.3)
    }

    @Test("信号弱：只送得过来一半，落后量越来越大；信号好了一口气补上，落后量回到零附近")
    func fallsBehindThenCatchesUp() {
        var meter = LagMeter()
        var seq: UInt32 = 0
        var time = 0.0
        feedBatches(&meter, from: &seq, at: &time, seconds: 5)
        #expect(meter.lag(at: time) < 0.3)

        // 10 秒里每批只来一半
        feedBatches(&meter, from: &seq, at: &time, seconds: 10, framesPerBatch: 5, every: 0.2)
        #expect(meter.lag(at: time) > 4)
        #expect(meter.lag(at: time) < 6)

        // 补发：两秒里把欠的都送来
        feedBatches(&meter, from: &seq, at: &time, seconds: 2, framesPerBatch: 37, every: 0.2)
        feedBatches(&meter, from: &seq, at: &time, seconds: 3)
        #expect(meter.lag(at: time) < 0.4)
        #expect(meter.worst > 4)
    }

    @Test("完全停住：没有新的帧，落后量也照样往上走")
    func stall() {
        var meter = LagMeter()
        var seq: UInt32 = 0
        var time = 0.0
        feedBatches(&meter, from: &seq, at: &time, seconds: 3)
        #expect(meter.lag(at: time + 0.3) < 0.4)
        #expect(meter.lag(at: time + 3) > 2.3)
    }

    @Test("两边时钟有快慢：开三个小时的会，不会把时钟误差当成落后")
    func clockDrift() {
        var meter = LagMeter()
        var seq: UInt32 = 0
        var time = 0.0
        // 录音豆的时钟慢万分之一：每批之间多隔一点
        feedBatches(&meter, from: &seq, at: &time, seconds: 3 * 3600, every: 0.22 * 1.0001)
        #expect(meter.worst < 0.4)
    }

    @Test("换了一路流（序号从头来）：重新算，不带着上一路的落后量")
    func restart() {
        var meter = LagMeter()
        var seq: UInt32 = 500
        var time = 0.0
        feedBatches(&meter, from: &seq, at: &time, seconds: 2, framesPerBatch: 5, every: 0.2)
        seq = 0
        time += 10
        feedBatches(&meter, from: &seq, at: &time, seconds: 5)
        #expect(meter.lag(at: time) < 0.3)
    }

    @Test("还没收到任何帧：不算落后")
    func empty() {
        #expect(LagMeter().lag(at: 123) == 0)
    }
}

@Suite("信号强度：离得太远就不收音")
struct SignalGaugeTests {
    private func feed(_ gauge: inout SignalGauge, _ values: [Int], from start: Date = Date(timeIntervalSince1970: 1_000)) {
        for (index, value) in values.enumerated() {
            gauge.note(rssi: value, at: start.addingTimeInterval(Double(index) * 3))
        }
    }

    @Test("就在电脑旁边：不算远")
    func nearby() {
        var gauge = SignalGauge()
        feed(&gauge, [-52, -55, -49, -60, -58])
        #expect(!gauge.tooFar)
        #expect(gauge.average! > -62 && gauge.average! < -48)
    }

    @Test("一直很弱：算太远")
    func farAway() {
        var gauge = SignalGauge()
        feed(&gauge, [-90, -88, -92, -91])
        #expect(gauge.tooFar)
    }

    @Test("只有一次弱读数：不下结论")
    func singleReading() {
        var gauge = SignalGauge()
        feed(&gauge, [-95])
        #expect(!gauge.tooFar)
    }

    @Test("偶尔一次弱读数：不算太远")
    func oneDip() {
        var gauge = SignalGauge()
        feed(&gauge, [-60, -62, -93, -61, -63])
        #expect(!gauge.tooFar)
    }

    @Test("在门槛附近晃：不会来回跳")
    func hysteresis() {
        var gauge = SignalGauge()
        feed(&gauge, [-88, -88, -88, -88])
        #expect(gauge.tooFar)
        // 稍微好一点还不够
        feed(&gauge, [-84, -83, -84, -83], from: Date(timeIntervalSince1970: 2_000))
        #expect(gauge.tooFar)
        // 明显走近了才恢复
        feed(&gauge, [-70, -68, -66, -65], from: Date(timeIntervalSince1970: 3_000))
        #expect(!gauge.tooFar)
    }

    @Test("同一次读数送两遍、无效读数：都不算数")
    func ignoresDuplicatesAndInvalid() {
        var gauge = SignalGauge()
        let at = Date(timeIntervalSince1970: 1_000)
        // note 会改 gauge 自己，先取结果再断言
        let first = gauge.note(rssi: -90, at: at)
        let repeated = gauge.note(rssi: -90, at: at)
        let positive = gauge.note(rssi: 127, at: at.addingTimeInterval(3))
        let zero = gauge.note(rssi: 0, at: at.addingTimeInterval(6))
        #expect(first)
        #expect(!repeated)
        #expect(!positive)
        #expect(!zero)
        #expect(!gauge.tooFar)
    }
}
