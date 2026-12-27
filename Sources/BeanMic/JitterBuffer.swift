// SPDX-License-Identifier: Apache-2.0

import Foundation
import os.lock

/// 蓝牙送来的声音是一阵一阵的（真机上每 0.1–0.3 秒成批到一次），而麦克风必须匀速往外出声音。
/// 这个缓冲负责把「成批到达」变成「匀速播放」，并且把延迟压到当前连接质量允许的最小值：
///
/// - 先攒够一段（prebuffer）再开始放，攒多少由最近量到的到达抖动决定；
/// - 放空了就重新攒，而不是断断续续地吐零碎声音；
/// - 积压出多余延迟时，只丢「安静的帧」来追，不裁掉说话声；
/// - 只有积压到离谱（卡了很久之后一口气倒出来）才整段丢弃，并且倒完时落回正常水位；
/// - 卡顿、丢段、倒积压都不算抖动，不会让之后的延迟跟着变大。
///
/// 写入方（蓝牙队列）调 `push`，读取方（Core Audio 实时线程）调 `pop`；两边靠一把自旋等待极短的锁隔开，
/// `pop` 里不分配内存。
final class JitterBuffer: @unchecked Sendable {
    struct Config: Equatable {
        var sampleRate: Double = 48_000
        var capacitySeconds: Double = 3.0
        /// 起播水位的上下限
        var minPrebuffer: Double = 0.06
        var maxPrebuffer: Double = 0.9
        /// 还没量到抖动时，先按这么大的抖动准备。
        /// 真机上（固件 04.92）录音豆大约每 0.1–0.3 秒成批送来一次，量到的抖动约 0.31 秒
        var assumedSpread: Double = 0.30
        /// 抖动统计窗口的半长（实际看最近 1–2 个半窗）
        var spreadHalfWindow: Double = 6.0
        /// 起播水位 = 抖动 ×(1 + spreadMargin) + headroom
        var spreadMargin: Double = 0.25
        var headroom: Double = 0.02
        /// 最低水位比需要的多出这么多，才开始在安静处收紧
        var excessTolerance: Double = 0.06
        /// 最低水位统计窗口的半长
        var levelHalfWindow: Double = 2.0
        /// 积压超过它：直接丢到起播水位（异常情况）。等于正常情况下可能到的最高水位
        var hardCeiling: Double = 1.6
        /// 丢过一次之后的这段时间里，设备多半还在接着倒：上限收紧到正常会到的最高水位
        var flushHold: Double = 0.5
        var flushSlack: Double = 0.1
        /// 断流/续上时的淡出淡入
        var fade: Double = 0.005
    }

    struct Stats: Equatable {
        var bufferedSeconds: Double = 0
        var prebufferSeconds: Double = 0
        var spreadSeconds: Double = 0
        var playing = false
        /// 放空次数
        var underruns = 0
        /// 为追延迟丢掉的安静样本数
        var trimmedQuietSamples = 0
        /// 因异常积压或溢出丢掉的样本数（可能含说话声）
        var droppedSamples = 0
        /// 已经播放出去的样本数
        var playedSamples = 0
    }

    let config: Config
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private let storage: UnsafeMutablePointer<Float>
    private let capacity: Int
    private var readIndex = 0
    private var count = 0
    private var playing = false
    private var fadeInRemaining = 0
    private let fadeSamples: Int

    // 到达抖动。每帧算一个「到达时刻 − 媒体时刻」，窗口里最小的那个代表「最及时」的到达（基准）；
    // 一帧比它到达当时的基准晚多少，就是它的迟到量，窗口内最大的迟到量就是需要垫的缓冲。
    // 只记迟到，不拿旧的最大值去减新的最小值：设备一口气倒出积压时基准会前移，那不是抖动。
    private var mediaTime = 0.0
    private var haveOffsets = false
    private var warmedUp = false
    private var edge = [Double.infinity, Double.infinity]
    private var lateness = [0.0, 0.0]
    private var offsetBucketStart = 0.0
    /// 愿意为抖动垫的缓冲的上限；迟到超过它的算断流，不算抖动
    private let spreadCap: Double
    /// 上一路流学到的抖动，作为新一路流的起点
    private var carriedSpread: Double?
    /// 这个时刻之前都按「设备还在倒积压」处理
    private var flushUntil = -Double.infinity

    // 最低水位（播放中每次取完之后的水位），用来判断有没有多余延迟
    private var levelMin = [Int.max, Int.max]
    private var levelBucketStart = 0.0
    private var trimBudget = 0

    private var stats = Stats()

    init(config: Config = Config()) {
        self.config = config
        capacity = Int(config.capacitySeconds * config.sampleRate)
        storage = .allocate(capacity: capacity)
        storage.initialize(repeating: 0, count: capacity)
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
        fadeSamples = max(1, Int(config.fade * config.sampleRate))
        spreadCap = max(0, (config.maxPrebuffer - config.headroom) / (1 + config.spreadMargin))
    }

    deinit {
        storage.deallocate()
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    /// 新一路音频流：清空内容和计数，保留上一路学到的抖动
    func reset() {
        os_unfair_lock_lock(lock)
        if haveOffsets {
            // 这一路流越长，越相信它量到的；很短的流（一次听写只有两三秒）只让之前的结论淡一点，
            // 这样一次偶然的卡顿不会一直留在之后每一次的起播延迟里
            let trust = min(1, mediaTime / config.spreadHalfWindow)
            let prior = carriedSpread ?? config.assumedSpread
            carriedSpread = max(max(lateness[0], lateness[1]), prior * (1 - trust))
        }
        readIndex = 0
        count = 0
        playing = false
        fadeInRemaining = 0
        mediaTime = 0
        haveOffsets = false
        warmedUp = false
        edge = [.infinity, .infinity]
        lateness = [0, 0]
        flushUntil = -.infinity
        levelMin = [Int.max, Int.max]
        trimBudget = 0
        stats = Stats()
        os_unfair_lock_unlock(lock)
    }

    func snapshot() -> Stats {
        os_unfair_lock_lock(lock)
        var s = stats
        s.bufferedSeconds = Double(count) / config.sampleRate
        s.prebufferSeconds = Double(prebufferSamples()) / config.sampleRate
        s.spreadSeconds = currentSpread()
        s.playing = playing
        os_unfair_lock_unlock(lock)
        return s
    }

    // MARK: 写入（蓝牙队列）

    /// - Parameters:
    ///   - quiet: 这一帧明显比说话声安静；积压时可以不放进来
    ///   - now: 单调时钟的当前时刻（秒）
    func push(_ samples: UnsafeBufferPointer<Float>, quiet: Bool, now: TimeInterval) {
        let n = samples.count
        guard n > 0, let base = samples.baseAddress else { return }
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }

        noteArrival(samples: n, now: now)
        rotateLevelWindowIfNeeded(now: now)

        // 有多余延迟、而这一帧是安静的：不放进来，等于把时间追回 n 个样本
        if quiet, playing, trimBudget >= n {
            trimBudget -= n
            if levelMin[0] != Int.max { levelMin[0] -= n }
            if levelMin[1] != Int.max { levelMin[1] -= n }
            stats.trimmedQuietSamples += n
            return
        }

        // 装不下：丢最旧的
        if n >= capacity {
            dropOldest(count)
            copyIn(base + (n - capacity), capacity)
            stats.droppedSamples += n - capacity
            return
        }
        if count + n > capacity {
            let overflow = count + n - capacity
            dropOldest(overflow)
            stats.droppedSamples += overflow
        }
        copyIn(base, n)

        // 积压得离谱（卡了很久之后一口气倒出来）：那些话已经过时太久，整段丢到起播水位，不让延迟长期挂着。
        // 设备往往分几批倒完，所以丢过之后的一小段时间里把上限收紧，倒完时正好落在起播水位附近，
        // 而不是停在「刚好没到上限」的地方。
        let keep = prebufferSamples()
        let rate = config.sampleRate
        let limit = now < flushUntil
            ? keep + Int(max(config.flushSlack, currentSpread()) * rate)
            : Int(config.hardCeiling * rate)
        if count > max(limit, keep) {
            let drop = count - keep
            dropOldest(drop)
            stats.droppedSamples += drop
            trimBudget = 0
            levelMin = [Int.max, Int.max]
            if playing { fadeInRemaining = fadeSamples }
            flushUntil = now + config.flushHold
        }
    }

    private func copyIn(_ src: UnsafePointer<Float>, _ n: Int) {
        let writeIndex = (readIndex + count) % capacity
        let first = min(n, capacity - writeIndex)
        (storage + writeIndex).update(from: src, count: first)
        if first < n { storage.update(from: src + first, count: n - first) }
        count += n
    }

    private func dropOldest(_ n: Int) {
        guard n > 0 else { return }
        let d = min(n, count)
        readIndex = (readIndex + d) % capacity
        count -= d
    }

    private func noteArrival(samples n: Int, now: TimeInterval) {
        let offset = now - mediaTime
        mediaTime += Double(n) / config.sampleRate
        if !haveOffsets {
            haveOffsets = true
            offsetBucketStart = now
        } else if now - offsetBucketStart >= config.spreadHalfWindow {
            edge[1] = edge[0]; lateness[1] = lateness[0]
            edge[0] = .infinity; lateness[0] = 0
            offsetBucketStart = now
            warmedUp = true
        }
        let late = offset - min(edge[0], edge[1])
        if late > spreadCap {
            // 晚得超出了愿意缓冲的上限：这是断流（卡住了很久，或者中间丢了一段），不是抖动。
            // 从这一帧重新定基准，不让它把之后十几秒的起播水位都撑大
            edge = [offset, offset]
            return
        }
        if offset < edge[0] { edge[0] = offset }
        if late > lateness[0] { lateness[0] = late }
    }

    /// 最近量到的到达抖动（秒）
    private func currentSpread() -> Double {
        let measured = max(lateness[0], lateness[1])
        if warmedUp { return measured }
        // 刚开始的几秒样本太少：不低于上一路流学到的值（没有就用假设值）
        return max(measured, carriedSpread ?? config.assumedSpread)
    }

    private func prebufferSamples() -> Int {
        let seconds = currentSpread() * (1 + config.spreadMargin) + config.headroom
        let clamped = min(config.maxPrebuffer, max(config.minPrebuffer, seconds))
        return min(capacity, Int(clamped * config.sampleRate))
    }

    /// 播放中水位最低时至少要留多少
    private func floorSamples() -> Int {
        Int((currentSpread() * config.spreadMargin + config.headroom) * config.sampleRate)
    }

    private func rotateLevelWindowIfNeeded(now: TimeInterval) {
        guard playing else { levelBucketStart = now; return }
        guard now - levelBucketStart >= config.levelHalfWindow else { return }
        // 两个半窗都有数据才下结论，避免刚起播就误判
        if levelMin[0] != Int.max, levelMin[1] != Int.max {
            let low = min(levelMin[0], levelMin[1])
            let excess = low - floorSamples()
            let tolerance = Int(config.excessTolerance * config.sampleRate)
            trimBudget = excess > tolerance ? excess - tolerance / 2 : 0
        }
        levelMin[1] = levelMin[0]
        levelMin[0] = Int.max
        levelBucketStart = now
    }

    // MARK: 读取（实时线程）

    /// 取 `frames` 个样本；不够的部分补零。
    func pop(into out: UnsafeMutablePointer<Float>, frames: Int) {
        guard frames > 0 else { return }
        os_unfair_lock_lock(lock)

        if !playing {
            if count >= prebufferSamples(), count > 0 {
                playing = true
                fadeInRemaining = fadeSamples
            } else {
                os_unfair_lock_unlock(lock)
                out.update(repeating: 0, count: frames)
                return
            }
        }

        let take = min(frames, count)
        let first = min(take, capacity - readIndex)
        out.update(from: storage + readIndex, count: first)
        if first < take { (out + first).update(from: storage, count: take - first) }
        readIndex = (readIndex + take) % capacity
        count -= take
        stats.playedSamples += take

        let fadeIn = min(fadeInRemaining, take)
        let fadeInStart = fadeSamples - fadeInRemaining
        fadeInRemaining -= fadeIn

        let ranDry = take < frames
        if ranDry {
            playing = false
            stats.underruns += 1
            levelMin = [Int.max, Int.max]
            trimBudget = 0
        } else if count < levelMin[0] {
            levelMin[0] = count
        }
        os_unfair_lock_unlock(lock)

        if fadeIn > 0 {
            let scale = 1 / Float(fadeSamples)
            for i in 0..<fadeIn { out[i] *= Float(fadeInStart + i + 1) * scale }
        }
        if ranDry {
            // 把最后一小段淡出，避免戛然而止的咔哒声
            let tail = min(take, fadeSamples)
            if tail > 0 {
                let scale = 1 / Float(tail)
                for i in 0..<tail { out[take - tail + i] *= Float(tail - 1 - i) * scale }
            }
            (out + take).update(repeating: 0, count: frames - take)
        }
    }
}
