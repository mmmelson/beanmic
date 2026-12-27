// SPDX-License-Identifier: Apache-2.0

import Foundation
import Testing
@testable import BeanMic

/// 生成一帧 20 ms 的正弦，`phase` 跨帧连续
private func sineFrame(amplitude: Float, hz: Double, phase: inout Double) -> [Float] {
    var frame = [Float](repeating: 0, count: 960)
    let step = 2 * Double.pi * hz / 48_000
    for i in 0..<960 {
        frame[i] = amplitude * Float(sin(phase))
        phase += step
    }
    return frame
}

private func rms(_ samples: [Float]) -> Float {
    (samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count)).squareRoot()
}

/// 连续处理若干秒的正弦，返回最后一帧的输出和信息
@discardableResult
private func feed(_ leveler: inout VoiceLeveler, amplitude: Float, hz: Double = 300, seconds: Double,
                  peak: inout Float) -> (last: [Float], info: VoiceLeveler.FrameInfo) {
    var phase = 0.0
    var last: [Float] = []
    var info = VoiceLeveler.FrameInfo(inputPeak: 0, outputPeak: 0, isQuiet: true)
    for _ in 0..<Int(seconds / 0.02) {
        var frame = sineFrame(amplitude: amplitude, hz: hz, phase: &phase)
        info = frame.withUnsafeMutableBufferPointer { leveler.process($0) }
        peak = max(peak, info.outputPeak)
        last = frame
    }
    return (last, info)
}

@Suite("电平处理")
struct VoiceLevelerTests {
    @Test("录音豆的原始音量偏低：慢慢放大到正常麦克风的电平")
    func quietSpeechIsBroughtUp() {
        var leveler = VoiceLeveler()
        var peak: Float = 0
        let result = feed(&leveler, amplitude: 0.03, seconds: 12, peak: &peak)
        // 幅度 0.03 的正弦有效值约 0.021，目标 0.08
        #expect(leveler.gain > 3.0)
        #expect(leveler.gain <= leveler.config.maxGain)
        #expect(abs(rms(result.last) - leveler.config.targetRMS) < 0.02)
        #expect(!result.info.isQuiet)
    }

    @Test("增益往上走得慢：每秒不超过 3 dB")
    func gainRisesSlowly() {
        var leveler = VoiceLeveler()
        let start = leveler.gain
        var peak: Float = 0
        feed(&leveler, amplitude: 0.01, seconds: 1, peak: &peak)
        let risenDB = 20 * log10(leveler.gain / start)
        #expect(risenDB > 0)
        #expect(risenDB <= 3.05)
    }

    @Test("突然很大声：增益很快收回来，输出不会超过上限")
    func loudInputNeverClips() {
        var leveler = VoiceLeveler()
        var peak: Float = 0
        feed(&leveler, amplitude: 0.03, seconds: 8, peak: &peak) // 先学到一个偏高的增益
        let high = leveler.gain
        feed(&leveler, amplitude: 0.9, seconds: 2, peak: &peak)
        #expect(leveler.gain < high)
        #expect(leveler.gain == leveler.config.minGain)
        #expect(peak <= leveler.config.ceiling)
    }

    @Test("没人说话时不动增益，不会把底噪慢慢推上来")
    func silenceDoesNotMoveGain() {
        var leveler = VoiceLeveler()
        var peak: Float = 0
        feed(&leveler, amplitude: 0.03, seconds: 6, peak: &peak)
        let learned = leveler.gain
        let result = feed(&leveler, amplitude: 0.002, seconds: 30, peak: &peak) // 底噪
        #expect(leveler.gain == learned)
        #expect(result.info.isQuiet)
        // 全零输入：高通里的余振散掉之后，输出就是真正的零
        let silent = feed(&leveler, amplitude: 0, seconds: 5, peak: &peak)
        #expect(leveler.gain == learned)
        #expect(silent.info.outputPeak == 0)
    }

    @Test("说话间隙里明显更轻的帧被标成安静")
    func quietFramesAreFlagged() {
        var leveler = VoiceLeveler()
        var peak: Float = 0
        let speaking = feed(&leveler, amplitude: 0.1, seconds: 3, peak: &peak)
        #expect(!speaking.info.isQuiet)
        // 比说话声轻得多（约 −26 dB），但高于噪声门
        let breath = feed(&leveler, amplitude: 0.0106, seconds: 0.1, peak: &peak)
        #expect(breath.info.isQuiet)
    }

    @Test("高通去掉直流和低频轰鸣")
    func highPassRemovesRumble() {
        var leveler = VoiceLeveler()
        var frame = [Float](repeating: 0.2, count: 960) // 纯直流
        var info = VoiceLeveler.FrameInfo(inputPeak: 0, outputPeak: 0, isQuiet: false)
        for _ in 0..<50 {
            frame = [Float](repeating: 0.2, count: 960)
            info = frame.withUnsafeMutableBufferPointer { leveler.process($0) }
        }
        #expect(info.inputPeak == 0.2)
        #expect(info.outputPeak < 0.001)

        // 20 Hz 的轰鸣被明显压低，300 Hz 的人声基本不受影响
        var low = VoiceLeveler(config: .init(minGain: 1, maxGain: 1, initialGain: 1))
        var mid = VoiceLeveler(config: .init(minGain: 1, maxGain: 1, initialGain: 1))
        var p: Float = 0
        let rumble = feed(&low, amplitude: 0.2, hz: 20, seconds: 1, peak: &p)
        let voice = feed(&mid, amplitude: 0.2, hz: 300, seconds: 1, peak: &p)
        #expect(rms(rumble.last) < rms(voice.last) * 0.15)
        #expect(abs(rms(voice.last) - 0.1414) < 0.01)
    }

    @Test("新一路流开始：滤波状态清掉，学到的增益保留")
    func resetKeepsGain() {
        var leveler = VoiceLeveler()
        var peak: Float = 0
        feed(&leveler, amplitude: 0.03, seconds: 8, peak: &peak)
        let learned = leveler.gain
        leveler.resetStream()
        #expect(leveler.gain == learned)
    }

    @Test("软限幅：拐点以下原样通过，以上单调压缩，不会超过上限")
    func limiter() {
        let knee: Float = 0.7
        let ceiling: Float = 0.98
        #expect(VoiceLeveler.limit(0.5, knee: knee, ceiling: ceiling) == 0.5)
        #expect(VoiceLeveler.limit(-0.5, knee: knee, ceiling: ceiling) == -0.5)
        var previous: Float = 0
        for i in 0...400 {
            let x = Float(i) / 100
            let y = VoiceLeveler.limit(x, knee: knee, ceiling: ceiling)
            #expect(y >= previous)
            #expect(y <= ceiling)
            #expect(VoiceLeveler.limit(-x, knee: knee, ceiling: ceiling) == -y)
            previous = y
        }
        #expect(VoiceLeveler.limit(0.85, knee: knee, ceiling: ceiling) < 0.85)
    }
}

@Suite("哪些进程算在用麦克风")
struct MicDemandFilterTests {
    private func user(_ bundleID: String) -> MicUser { MicUser(pid: 1, bundleID: bundleID, name: bundleID) }

    @Test("系统设置、Siri 这类常驻监听的不算")
    func systemListenersAreIgnored() {
        for id in ["com.apple.systempreferences", "com.apple.SystemSettings.extension", "com.apple.corespeechd",
                   "com.apple.CoreSpeech", "com.apple.siri.something", "com.apple.assistantd", "com.apple.loginwindow"] {
            #expect(!MicDemandFilter.counts(user(id)), "\(id)")
        }
    }

    @Test("会议、听写、浏览器、没有 bundle id 的进程都算")
    func realAppsCount() {
        for id in ["com.electron.lark", "com.bytedance.macos.feishu", "com.typeless.app", "com.apple.Safari",
                   "com.apple.WebKit.GPU", "com.google.Chrome.helper", "com.apple.FaceTime", "us.zoom.xos", ""] {
            #expect(MicDemandFilter.counts(user(id)), "\(id)")
        }
    }

    @Test("只有被忽略的进程在用：不算有需求")
    func demand() {
        let ignored = user("com.apple.SystemSettings")
        let real = user("com.electron.lark")
        #expect(MicDemandFilter.demand(users: [ignored], runningSomewhere: true).wanted == false)
        let both = MicDemandFilter.demand(users: [ignored, real], runningSomewhere: true)
        #expect(both.wanted)
        #expect(both.by == [real])
        #expect(MicDemandFilter.demand(users: [], runningSomewhere: true).wanted == false)
    }

    @Test("系统查不到是哪些进程时，退回「有人在用就算」")
    func fallbackWithoutProcessList() {
        #expect(MicDemandFilter.demand(users: nil, runningSomewhere: true).wanted)
        #expect(!MicDemandFilter.demand(users: nil, runningSomewhere: false).wanted)
    }
}
