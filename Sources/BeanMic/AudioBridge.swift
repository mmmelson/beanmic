// SPDX-License-Identifier: Apache-2.0

import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation

/// 把录音豆的声音送进「录音豆麦克风」。
///
/// 用 Core Audio 的 HALOutput 单元硬绑定到驱动的隐藏输出镜像（按 UID 找，不跟随系统默认输出），
/// 所以无论系统输出怎么切换，这路声音都不可能从扬声器放出来。
/// 解码后的声音先过 `VoiceLeveler`（电平），再进 `JitterBuffer`（匀速），由渲染回调取走。
final class AudioBridge {
    enum BridgeError: LocalizedError {
        case driverMissing
        case step(String, OSStatus)

        var errorDescription: String? {
            switch self {
            case .driverMissing: return "没有找到「\(VirtualMic.displayName)」，可能还没安装"
            case let .step(what, status): return "\(what)失败（\(status)）"
            }
        }
    }

    let jitter = JitterBuffer()
    private var leveler = VoiceLeveler()
    private let feedLock = NSLock()
    private var scratch = [Float](repeating: 0, count: 5760)
    private var audioUnit: AudioComponentInstance?
    private var boundDevice: AudioDeviceID?

    deinit { stop() }

    /// 输出单元在跑，而且仍然绑在我们的隐藏镜像上
    var isRunning: Bool {
        guard let au = audioUnit, let bound = boundDevice else { return false }
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioUnitGetProperty(au, kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0,
                                   &running, &size) == noErr, running != 0 else { return false }
        // 驱动被重装、音频服务重启之后设备编号会变
        return VirtualMic.device(uid: VirtualMic.mirrorUID) == bound
    }

    /// 新一路音频流开始：清空缓冲，保留学到的增益和抖动
    func beginStream() {
        feedLock.lock()
        leveler.resetStream()
        feedLock.unlock()
        jitter.reset()
    }

    /// 送一帧解码后的声音（蓝牙队列上调用）
    @discardableResult
    func feed(_ pcm: AVAudioPCMBuffer) -> VoiceLeveler.FrameInfo? {
        guard let channel = pcm.floatChannelData?[0] else { return nil }
        let frames = Int(pcm.frameLength)
        guard frames > 0 else { return nil }
        feedLock.lock()
        defer { feedLock.unlock() }
        if scratch.count < frames { scratch = [Float](repeating: 0, count: frames) }
        return scratch.withUnsafeMutableBufferPointer { buffer -> VoiceLeveler.FrameInfo in
            let slice = UnsafeMutableBufferPointer(rebasing: buffer[0..<frames])
            slice.baseAddress!.update(from: channel, count: frames)
            let info = leveler.process(slice)
            jitter.push(UnsafeBufferPointer(slice), quiet: info.isQuiet, now: ProcessInfo.processInfo.systemUptime)
            return info
        }
    }

    var currentGain: Float {
        feedLock.lock()
        defer { feedLock.unlock() }
        return leveler.gain
    }

    func ensureRunning() throws {
        if isRunning { return }
        try start()
    }

    func start() throws {
        stop()
        guard let device = VirtualMic.device(uid: VirtualMic.mirrorUID) else { throw BridgeError.driverMissing }

        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &desc) else {
            throw BridgeError.step("查找系统输出单元", -1)
        }
        var instance: AudioComponentInstance?
        var status = AudioComponentInstanceNew(component, &instance)
        guard status == noErr, let au = instance else { throw BridgeError.step("创建输出单元", status) }

        func check(_ what: String, _ status: OSStatus) throws {
            guard status == noErr else {
                AudioComponentInstanceDispose(au)
                throw BridgeError.step(what, status)
            }
        }

        // 只开输出（总线 0），关掉输入（总线 1）
        var on: UInt32 = 1
        var off: UInt32 = 0
        try check("打开输出", AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0,
                                                &on, UInt32(MemoryLayout<UInt32>.size)))
        try check("关闭输入", AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
                                                &off, UInt32(MemoryLayout<UInt32>.size)))

        // 硬绑定到隐藏镜像，并回读确认
        var target = device
        try check("绑定到\(VirtualMic.displayName)",
                  AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &target, UInt32(MemoryLayout<AudioDeviceID>.size)))
        var actual: AudioDeviceID = 0
        var actualSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        status = AudioUnitGetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                      &actual, &actualSize)
        try check("确认输出设备", status == noErr && actual == device ? noErr : -1)

        var format = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        try check("设置音频格式", AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                                  &format, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)))

        // 渲染回调：从缓冲取单声道，复制到所有声道。回调里不分配内存
        var callback = AURenderCallbackStruct(
            inputProc: { refCon, _, _, _, frameCount, ioData -> OSStatus in
                guard let ioData else { return noErr }
                let buffers = UnsafeMutableAudioBufferListPointer(ioData)
                guard let first = buffers.first?.mData?.assumingMemoryBound(to: Float.self) else { return noErr }
                let jitter = Unmanaged<JitterBuffer>.fromOpaque(refCon).takeUnretainedValue()
                let frames = Int(frameCount)
                jitter.pop(into: first, frames: frames)
                for index in 1..<max(1, buffers.count) {
                    if let other = buffers[index].mData {
                        memcpy(other, first, frames * MemoryLayout<Float>.size)
                    }
                }
                return noErr
            },
            inputProcRefCon: Unmanaged.passUnretained(jitter).toOpaque())
        try check("设置渲染回调", AudioUnitSetProperty(au, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                                  &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)))
        try check("初始化输出单元", AudioUnitInitialize(au))
        status = AudioOutputUnitStart(au)
        if status != noErr {
            AudioUnitUninitialize(au)
            try check("启动输出单元", status)
        }

        audioUnit = au
        boundDevice = device
        Log.write("音频桥已接到\(VirtualMic.displayName)（设备 \(device)）")
    }

    func stop() {
        guard let au = audioUnit else { return }
        AudioOutputUnitStop(au)
        AudioUnitUninitialize(au)
        AudioComponentInstanceDispose(au)
        audioUnit = nil
        boundDevice = nil
        jitter.reset()
    }
}
