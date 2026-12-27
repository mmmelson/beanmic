// SPDX-License-Identifier: Apache-2.0

import Foundation

/// 把录音豆的原始声音整理成「一只正常麦克风」该有的电平：
/// 去掉低频轰鸣 → 慢速自动增益（只在有人说话时调整）→ 软限幅。
///
/// 录音豆的原始电平偏低（正常说话峰值约 0.07–0.16），固定放大要么不够、要么在大声时削顶。
/// 这里的增益只跟着「说话声」走：安静时不动，所以不会把底噪慢慢推上来。
struct VoiceLeveler {
    struct Config: Equatable {
        var sampleRate: Double = 48_000
        /// 高通截止频率：去掉桌面震动、手持摩擦之类的低频
        var highPassHz: Double = 80
        /// 说话声放大后的目标有效值（约 −22 dBFS，峰值落在 0.3 上下）
        var targetRMS: Float = 0.08
        var minGain: Float = 1.0
        var maxGain: Float = 8.0
        var initialGain: Float = 2.5
        /// 低于它当作没人在说话：不更新电平估计，也不动增益
        var gateRMS: Float = 0.004
        /// 增益往上走得慢、往下收得快
        var riseDBPerSecond: Float = 3
        var fallDBPerSecond: Float = 18
        /// 软限幅：拐点以下原样通过，以上平滑压到 ceiling 以内
        var kneeStart: Float = 0.70
        var ceiling: Float = 0.98
    }

    struct FrameInfo: Equatable {
        /// 输入（原始）峰值
        var inputPeak: Float
        /// 输出峰值
        var outputPeak: Float
        /// 这一帧明显比说话声安静（缓冲积压时可以丢掉它来追回延迟）
        var isQuiet: Bool
    }

    let config: Config
    /// 当前增益。跨会话保留：下一次收音直接用上次学到的值，不用从头适应
    private(set) var gain: Float
    /// 说话声电平的估计（高通之后、放大之前）
    private(set) var speechLevel: Float

    // 二阶高通（Butterworth）
    private let b0: Double, b1: Double, b2: Double, a1: Double, a2: Double
    private var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0

    init(config: Config = Config()) {
        self.config = config
        gain = config.initialGain
        speechLevel = config.targetRMS / config.initialGain

        let w0 = 2 * Double.pi * config.highPassHz / config.sampleRate
        let cosw = cos(w0)
        let alpha = sin(w0) / (2 * (1 / 2.0.squareRoot()))
        let a0 = 1 + alpha
        b0 = (1 + cosw) / 2 / a0
        b1 = -(1 + cosw) / a0
        b2 = (1 + cosw) / 2 / a0
        a1 = -2 * cosw / a0
        a2 = (1 - alpha) / a0
    }

    /// 新一路音频流开始：清掉滤波器里上一路留下的状态，增益保留
    mutating func resetStream() {
        x1 = 0; x2 = 0; y1 = 0; y2 = 0
    }

    /// 原地处理一帧（任意长度，录音豆是 960 个样本 = 20 ms）
    mutating func process(_ samples: UnsafeMutableBufferPointer<Float>) -> FrameInfo {
        let n = samples.count
        guard n > 0 else { return FrameInfo(inputPeak: 0, outputPeak: 0, isQuiet: true) }

        // 1. 高通，同时量原始峰值和滤波后的能量
        var inputPeak: Float = 0
        var energy = 0.0
        for i in 0..<n {
            let x = Double(samples[i])
            let ax = Float(abs(x))
            if ax > inputPeak { inputPeak = ax }
            let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            x2 = x1; x1 = x
            y2 = y1; y1 = y
            energy += y * y
            samples[i] = Float(y)
        }
        // 长时间全零输入时别让状态衰减成非规格化数
        if abs(y1) < 1e-30 { y1 = 0; y2 = 0 }
        let rms = Float((energy / Double(n)).squareRoot())
        let dt = Float(Double(n) / config.sampleRate)

        // 2. 有人说话时才更新电平估计和增益
        let previousGain = gain
        if rms > config.gateRMS {
            // 电平估计：变大跟得快（约 0.2 秒），变小放得慢（约 6 秒），近似「这一段说话声的上沿」
            let timeConstant: Float = rms > speechLevel ? 0.2 : 6.0
            speechLevel += (rms - speechLevel) * min(1, dt / timeConstant)
            let wanted = min(config.maxGain, max(config.minGain, config.targetRMS / max(speechLevel, 1e-6)))
            let wantedDB = 20 * log10(wanted / gain)
            let stepDB = wantedDB > 0
                ? min(wantedDB, config.riseDBPerSecond * dt)
                : max(wantedDB, -config.fallDBPerSecond * dt)
            gain = min(config.maxGain, max(config.minGain, gain * pow(10, stepDB / 20)))
        }
        let isQuiet = rms < max(config.gateRMS, speechLevel * 0.2)

        // 3. 增益在一帧内线性过渡，再软限幅
        var outputPeak: Float = 0
        let step = (gain - previousGain) / Float(n)
        var g = previousGain
        for i in 0..<n {
            g += step
            let y = Self.limit(samples[i] * g, knee: config.kneeStart, ceiling: config.ceiling)
            samples[i] = y
            let ay = abs(y)
            if ay > outputPeak { outputPeak = ay }
        }
        return FrameInfo(inputPeak: inputPeak, outputPeak: outputPeak, isQuiet: isQuiet)
    }

    /// 拐点以下不动；以上用 tanh 平滑压缩，不会超过 ceiling
    @inline(__always)
    static func limit(_ x: Float, knee: Float, ceiling: Float) -> Float {
        let a = abs(x)
        if a <= knee { return x }
        let range = ceiling - knee
        let y = knee + range * tanh((a - knee) / range)
        return x < 0 ? -y : y
    }
}
