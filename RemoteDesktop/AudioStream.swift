//
//  AudioStream.swift
//  MacRemoteDesktop
//
//  P0 音频直传管线（PCM 裸传 + 独立 TCP 通道 + 20ms 抖动缓冲 / >60ms 丢旧包）：
//  · 被控端：ScreenCaptureKit(.audio) 48kHz 2ch → 读取实际 CMAudioFormatDescription ASBD → 原样提取 PCM 平面字节
//  · 线协议：28B AudioPacketHeader ("MRA1") + 36B AudioFormatSpec(config) / 原始 PCM 字节(audio)
//  · 主控端：AudioJitterRingBuffer（20ms 预缓冲起播，>60ms 自动裁掉旧帧回到 20ms）
//          → AVAudioEngine + AVAudioSourceNode 实时拉流播放
//

import Foundation
import CoreMedia
import AudioToolbox
import CoreAudio
import AVFoundation
import os

// MARK: - 音频格式描述（36 字节大端定长线格式）

/// 从被控端 `CMAudioFormatDescription` 读取出的 Linear PCM ASBD 参数。
/// 不假设交错/位深：两端的编码打包与解码播放严格以这份描述为准。
struct AudioFormatSpec: Equatable {
    static let encodedSize = 36

    let sampleRate: Double
    let formatID: UInt32
    let formatFlags: UInt32
    let bytesPerPacket: UInt32
    let framesPerPacket: UInt32
    let bytesPerFrame: UInt32
    let channelsPerFrame: UInt32
    let bitsPerChannel: UInt32

    var isNonInterleaved: Bool {
        (formatFlags & kAudioFormatFlagIsNonInterleaved) != 0
    }

    var planeCount: Int {
        isNonInterleaved ? Int(channelsPerFrame) : 1
    }

    var isValidPCM: Bool {
        formatID == kAudioFormatLinearPCM
            && sampleRate.isFinite
            && sampleRate >= 8_000
            && sampleRate <= 384_000
            && channelsPerFrame >= 1
            && channelsPerFrame <= 16
            && framesPerPacket == 1
            && bytesPerFrame > 0
            && bytesPerPacket == bytesPerFrame
            && bitsPerChannel > 0
            && bitsPerChannel <= 64
    }

    func expectedPayloadSize(sampleCount: Int) -> Int? {
        guard isValidPCM, sampleCount > 0 else { return nil }
        let (planeBytes, overflow1) = sampleCount.multipliedReportingOverflow(by: Int(bytesPerFrame))
        guard !overflow1 else { return nil }
        let (totalBytes, overflow2) = planeBytes.multipliedReportingOverflow(by: planeCount)
        guard !overflow2 else { return nil }
        return totalBytes
    }

    init(
        sampleRate: Double,
        formatID: UInt32,
        formatFlags: UInt32,
        bytesPerPacket: UInt32,
        framesPerPacket: UInt32,
        bytesPerFrame: UInt32,
        channelsPerFrame: UInt32,
        bitsPerChannel: UInt32
    ) {
        self.sampleRate = sampleRate
        self.formatID = formatID
        self.formatFlags = formatFlags
        self.bytesPerPacket = bytesPerPacket
        self.framesPerPacket = framesPerPacket
        self.bytesPerFrame = bytesPerFrame
        self.channelsPerFrame = channelsPerFrame
        self.bitsPerChannel = bitsPerChannel
    }

    init(asbd: AudioStreamBasicDescription) {
        self.init(
            sampleRate: asbd.mSampleRate,
            formatID: asbd.mFormatID,
            formatFlags: asbd.mFormatFlags,
            bytesPerPacket: asbd.mBytesPerPacket,
            framesPerPacket: asbd.mFramesPerPacket,
            bytesPerFrame: asbd.mBytesPerFrame,
            channelsPerFrame: asbd.mChannelsPerFrame,
            bitsPerChannel: asbd.mBitsPerChannel
        )
    }

    func makeASBD() -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: formatID,
            mFormatFlags: formatFlags,
            mBytesPerPacket: bytesPerPacket,
            mFramesPerPacket: framesPerPacket,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: channelsPerFrame,
            mBitsPerChannel: bitsPerChannel,
            mReserved: 0
        )
    }

    func makeAVAudioFormat() -> AVAudioFormat? {
        guard isValidPCM else { return nil }
        var asbd = makeASBD()
        return AVAudioFormat(streamDescription: &asbd)
    }

    func encoded() -> Data {
        var data = Data(capacity: Self.encodedSize)
        var rateBE = sampleRate.bitPattern.bigEndian
        Swift.withUnsafeBytes(of: &rateBE) { data.append(contentsOf: $0) }
        data.appendU32BE(formatID)
        data.appendU32BE(formatFlags)
        data.appendU32BE(bytesPerPacket)
        data.appendU32BE(framesPerPacket)
        data.appendU32BE(bytesPerFrame)
        data.appendU32BE(channelsPerFrame)
        data.appendU32BE(bitsPerChannel)
        return data
    }

    static func decode(_ data: Data) -> AudioFormatSpec? {
        guard data.count == encodedSize else { return nil }
        let rateBits = data.readU64BE(0)
        let spec = AudioFormatSpec(
            sampleRate: Double(bitPattern: rateBits),
            formatID: data.readU32BE(8),
            formatFlags: data.readU32BE(12),
            bytesPerPacket: data.readU32BE(16),
            framesPerPacket: data.readU32BE(20),
            bytesPerFrame: data.readU32BE(24),
            channelsPerFrame: data.readU32BE(28),
            bitsPerChannel: data.readU32BE(32)
        )
        return spec.isValidPCM ? spec : nil
    }
}

// MARK: - 音频通道包头（28 字节，"MRA1"）
//
// 0  .. 3   magic "MRA1" (0x4D52_4131)
// 4         type   (0=config, 1=audio)
// 5         flags  (bit2 = AES-GCM 加密载荷)
// 6  .. 7   reserved (0)
// 8  .. 11  frameID
// 12 .. 19  timestamp (被控端 uptime 微秒)
// 20 .. 23  totalLength (载荷字节数，加密时含 24B counter+tag)
// 24 .. 27  sampleCount (本包音频帧数；config 包为 0)

enum AudioPacketType: UInt8 {
    case config = 0
    case audio = 1
}

struct AudioPacketHeader: Equatable {
    static let magic: UInt32 = 0x4D52_4131
    static let size = 28
    static let encryptedFlag: UInt8 = PacketHeader.encryptedFlag

    var type: UInt8 = 0
    var flags: UInt8 = 0
    var reserved: UInt16 = 0
    var frameID: UInt32 = 0
    var timestamp: UInt64 = 0
    var totalLength: UInt32 = 0
    var sampleCount: UInt32 = 0

    func encoded() -> Data {
        var data = Data(count: Self.size)
        data.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress else { return }
            ptr.storeBytes(of: Self.magic.bigEndian, toByteOffset: 0, as: UInt32.self)
            ptr.storeBytes(of: type, toByteOffset: 4, as: UInt8.self)
            ptr.storeBytes(of: flags, toByteOffset: 5, as: UInt8.self)
            ptr.storeBytes(of: reserved.bigEndian, toByteOffset: 6, as: UInt16.self)
            ptr.storeBytes(of: frameID.bigEndian, toByteOffset: 8, as: UInt32.self)
            ptr.storeBytes(of: timestamp.bigEndian, toByteOffset: 12, as: UInt64.self)
            ptr.storeBytes(of: totalLength.bigEndian, toByteOffset: 20, as: UInt32.self)
            ptr.storeBytes(of: sampleCount.bigEndian, toByteOffset: 24, as: UInt32.self)
        }
        return data
    }

    static func decode(_ data: Data) -> AudioPacketHeader? {
        guard data.count >= size, data.readU32BE(0) == magic else { return nil }
        return AudioPacketHeader(
            type: data.readU8(4),
            flags: data.readU8(5),
            reserved: data.readU16BE(6),
            frameID: data.readU32BE(8),
            timestamp: data.readU64BE(12),
            totalLength: data.readU32BE(20),
            sampleCount: data.readU32BE(24)
        )
    }
}

// MARK: - 被控端音频采样提取

struct CapturedAudioChunk: Sendable {
    let format: AudioFormatSpec
    let pcmData: Data
    let sampleCount: Int
    let timestampMicros: UInt64
}

enum AudioSampleExtractor {
    /// 从 ScreenCaptureKit 输出的 `.audio` CMSampleBuffer 中提取 ASBD 与原始 PCM 平面字节。
    /// 同时兼容交错（1 个 buffer）与非交错（每声道 1 个 buffer）的 Linear PCM 格式。
    static func extract(from sampleBuffer: CMSampleBuffer, timestampMicros: UInt64) -> CapturedAudioChunk? {
        guard CMSampleBufferIsValid(sampleBuffer),
              CMSampleBufferDataIsReady(sampleBuffer),
              let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return nil
        }

        let spec = AudioFormatSpec(asbd: asbdPtr.pointee)
        let sampleCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard let expectedTotalBytes = spec.expectedPayloadSize(sampleCount: sampleCount) else {
            return nil
        }

        var bufferListSizeNeeded = 0
        let sizeStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &bufferListSizeNeeded,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard sizeStatus == noErr, bufferListSizeNeeded >= MemoryLayout<AudioBufferList>.size else {
            return nil
        }

        let rawStorage = UnsafeMutableRawPointer.allocate(
            byteCount: bufferListSizeNeeded,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawStorage.deallocate() }
        let ablPtr = rawStorage.assumingMemoryBound(to: AudioBufferList.self)

        var retainedBlockBuffer: CMBlockBuffer?
        let fillStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: bufferListSizeNeeded,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &retainedBlockBuffer
        )
        guard fillStatus == noErr else { return nil }
        _ = retainedBlockBuffer

        let abl = UnsafeMutableAudioBufferListPointer(ablPtr)
        let planeCount = spec.planeCount
        let expectedPlaneBytes = sampleCount * Int(spec.bytesPerFrame)
        guard abl.count == planeCount else { return nil }

        var payload = Data(capacity: expectedTotalBytes)
        for index in 0..<planeCount {
            let buf = abl[index]
            guard let ptr = buf.mData, Int(buf.mDataByteSize) >= expectedPlaneBytes else {
                return nil
            }
            payload.append(ptr.assumingMemoryBound(to: UInt8.self), count: expectedPlaneBytes)
        }
        guard payload.count == expectedTotalBytes else { return nil }

        return CapturedAudioChunk(
            format: spec,
            pcmData: payload,
            sampleCount: sampleCount,
            timestampMicros: timestampMicros
        )
    }
}

// MARK: - 主控端抖动缓冲（20ms 预缓冲 + >60ms 丢旧包）

struct AudioBufferStats: Equatable {
    let bufferedMs: Double
    let droppedOldFrames: UInt64
    let underrunCount: UInt64
    let isPriming: Bool
}

/// 线程安全的 PCM 环形抖动缓冲：
/// 1. 起始/欠载后等待攒满 `targetBufferMs`（默认 20ms）才开始输出，吸收网络抖动；
/// 2. 积压超过 `maxBufferMs`（默认 60ms）时直接向前跳过最旧帧，把水位拉回 `targetBufferMs`，
///    防止本机与远端晶振频偏或突发拥塞造成音频越积越慢。
final class AudioJitterRingBuffer: @unchecked Sendable {
    static let defaultTargetBufferMs: Double = 20.0
    static let defaultMaxBufferMs: Double = 60.0

    let format: AudioFormatSpec
    let targetFrames: Int
    let maxFrames: Int
    let capacityFrames: Int

    private let planeCount: Int
    private let bytesPerFrame: Int
    private let lock = OSAllocatedUnfairLock()
    private let planes: [UnsafeMutablePointer<UInt8>]

    private var readIndex = 0
    private var writeIndex = 0
    private var bufferedFrames = 0
    private var priming = true
    private var droppedOldFrames: UInt64 = 0
    private var underrunCount: UInt64 = 0

    init(
        format: AudioFormatSpec,
        targetBufferMs: Double = AudioJitterRingBuffer.defaultTargetBufferMs,
        maxBufferMs: Double = AudioJitterRingBuffer.defaultMaxBufferMs
    ) {
        self.format = format
        self.planeCount = format.planeCount
        self.bytesPerFrame = Int(format.bytesPerFrame)

        let target = max(1, Int((format.sampleRate * targetBufferMs / 1000.0).rounded()))
        let maxF = max(target + 1, Int((format.sampleRate * maxBufferMs / 1000.0).rounded()))
        self.targetFrames = target
        self.maxFrames = maxF
        self.capacityFrames = max(maxF * 2, Int((format.sampleRate * 0.25).rounded()))

        let planeBytes = self.capacityFrames * self.bytesPerFrame
        var allocated: [UnsafeMutablePointer<UInt8>] = []
        allocated.reserveCapacity(self.planeCount)
        for _ in 0..<self.planeCount {
            let ptr = UnsafeMutablePointer<UInt8>.allocate(capacity: planeBytes)
            ptr.initialize(repeating: 0, count: planeBytes)
            allocated.append(ptr)
        }
        self.planes = allocated
    }

    deinit {
        let planeBytes = capacityFrames * bytesPerFrame
        for ptr in planes {
            ptr.deinitialize(count: planeBytes)
            ptr.deallocate()
        }
    }

    @discardableResult
    func enqueue(pcmData: Data, sampleCount: Int) -> Bool {
        guard let expectedBytes = format.expectedPayloadSize(sampleCount: sampleCount),
              pcmData.count == expectedBytes else {
            return false
        }

        let inputPlaneBytes = sampleCount * bytesPerFrame
        // 极端情况下单包比整个环形容量还长，仅截取末尾 maxFrames
        let skipTailOffsetFrames = sampleCount > capacityFrames ? (sampleCount - maxFrames) : 0
        let framesToWrite = sampleCount - skipTailOffsetFrames

        pcmData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            lock.lock()
            defer { lock.unlock() }

            if skipTailOffsetFrames > 0 {
                // 清空旧缓冲并只保留最新片段
                readIndex = 0
                writeIndex = 0
                droppedOldFrames += UInt64(bufferedFrames + skipTailOffsetFrames)
                bufferedFrames = 0
            }

            let firstChunk = min(framesToWrite, capacityFrames - writeIndex)
            let secondChunk = framesToWrite - firstChunk
            let firstBytes = firstChunk * bytesPerFrame
            let secondBytes = secondChunk * bytesPerFrame
            let writeByteOffset = writeIndex * bytesPerFrame
            let srcStartOffsetFrames = skipTailOffsetFrames * bytesPerFrame

            for plane in 0..<planeCount {
                let src = base.advanced(by: plane * inputPlaneBytes + srcStartOffsetFrames)
                let dst = planes[plane]
                memcpy(dst.advanced(by: writeByteOffset), src, firstBytes)
                if secondBytes > 0 {
                    memcpy(dst, src.advanced(by: firstBytes), secondBytes)
                }
            }

            writeIndex = (writeIndex + framesToWrite) % capacityFrames
            bufferedFrames += framesToWrite

            // 超过 60ms 上限：丢弃最旧帧，把延迟拉回 20ms 目标水位
            if bufferedFrames > maxFrames {
                let toDrop = bufferedFrames - targetFrames
                readIndex = (readIndex + toDrop) % capacityFrames
                bufferedFrames = targetFrames
                droppedOldFrames += UInt64(toDrop)
            }

            if priming && bufferedFrames >= targetFrames {
                priming = false
            }
        }
        return true
    }

    /// 从环形缓冲读取 `frameCount` 帧到 `outputData`。返回 `true` 表示当前输出为静音（预缓冲/欠载）。
    /// 注意：在 CoreAudio 实时音频线程调用，不分配内存、不做日志。
    func read(into outputData: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) -> Bool {
        let abl = UnsafeMutableAudioBufferListPointer(outputData)
        guard frameCount > 0 else { return true }

        let requestedBytes = frameCount * bytesPerFrame

        lock.lock()
        if priming || bufferedFrames == 0 || abl.count != planeCount {
            if !priming && bufferedFrames == 0 {
                priming = true
                underrunCount += 1
            }
            lock.unlock()
            for index in 0..<abl.count {
                if let dst = abl[index].mData {
                    let clearBytes = min(Int(abl[index].mDataByteSize), requestedBytes)
                    memset(dst, 0, clearBytes)
                }
            }
            return true
        }

        let toRead = min(frameCount, bufferedFrames)
        let firstChunk = min(toRead, capacityFrames - readIndex)
        let secondChunk = toRead - firstChunk
        let firstBytes = firstChunk * bytesPerFrame
        let secondBytes = secondChunk * bytesPerFrame
        let readByteOffset = readIndex * bytesPerFrame

        for plane in 0..<planeCount {
            guard let dst = abl[plane].mData, Int(abl[plane].mDataByteSize) >= requestedBytes else {
                continue
            }
            let src = planes[plane]
            memcpy(dst, src.advanced(by: readByteOffset), firstBytes)
            if secondBytes > 0 {
                memcpy(dst.advanced(by: firstBytes), src, secondBytes)
            }
            if toRead < frameCount {
                let zeroBytes = (frameCount - toRead) * bytesPerFrame
                memset(dst.advanced(by: firstBytes + secondBytes), 0, zeroBytes)
            }
            abl[plane].mDataByteSize = UInt32(requestedBytes)
        }

        readIndex = (readIndex + toRead) % capacityFrames
        bufferedFrames -= toRead
        if toRead < frameCount {
            priming = true
            underrunCount += 1
        }
        lock.unlock()
        return false
    }

    func reset() {
        lock.lock()
        readIndex = 0
        writeIndex = 0
        bufferedFrames = 0
        priming = true
        lock.unlock()
    }

    func stats() -> AudioBufferStats {
        lock.lock()
        let frames = bufferedFrames
        let dropped = droppedOldFrames
        let underruns = underrunCount
        let isPriming = priming
        lock.unlock()
        let ms = format.sampleRate > 0 ? Double(frames) * 1000.0 / format.sampleRate : 0
        return AudioBufferStats(
            bufferedMs: ms,
            droppedOldFrames: dropped,
            underrunCount: underruns,
            isPriming: isPriming
        )
    }
}

// MARK: - 主控端实时音频播放（AVAudioEngine + AVAudioSourceNode）

final class AudioOutputPlayer: @unchecked Sendable {
    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var ringBuffer: AudioJitterRingBuffer?
    private var currentFormat: AudioFormatSpec?
    private var muted = false
    private var active = false
    private var configObserver: NSObjectProtocol?

    func setMuted(_ muted: Bool) {
        lock.lock()
        self.muted = muted
        let node = sourceNode
        lock.unlock()
        node?.volume = muted ? 0.0 : 1.0
    }

    func configure(format: AudioFormatSpec) {
        lock.lock()
        active = true
        if currentFormat == format, let engine, engine.isRunning {
            lock.unlock()
            return
        }
        let isMuted = muted
        lock.unlock()

        startEngine(format: format, muted: isMuted)
    }

    func enqueue(pcmData: Data, sampleCount: Int) {
        lock.lock()
        let buffer = ringBuffer
        lock.unlock()
        buffer?.enqueue(pcmData: pcmData, sampleCount: sampleCount)
    }

    func stats() -> AudioBufferStats? {
        lock.lock()
        let buffer = ringBuffer
        lock.unlock()
        return buffer?.stats()
    }

    func stop() {
        lock.lock()
        active = false
        let oldObserver = configObserver
        configObserver = nil
        let oldEngine = engine
        engine = nil
        sourceNode = nil
        ringBuffer = nil
        currentFormat = nil
        lock.unlock()

        if let oldObserver {
            NotificationCenter.default.removeObserver(oldObserver)
        }
        oldEngine?.stop()
    }

    private func startEngine(format: AudioFormatSpec, muted: Bool) {
        guard let avFormat = format.makeAVAudioFormat() else {
            MRDLog.log("audio: invalid PCM format \(format)")
            return
        }

        let newRing = AudioJitterRingBuffer(format: format)
        let newNode = AVAudioSourceNode(format: avFormat) { isSilence, _, frameCount, outputData in
            let silent = newRing.read(into: outputData, frameCount: Int(frameCount))
            isSilence.pointee = ObjCBool(silent)
            return noErr
        }
        newNode.volume = muted ? 0.0 : 1.0

        let newEngine = AVAudioEngine()
        newEngine.attach(newNode)
        newEngine.connect(newNode, to: newEngine.mainMixerNode, format: avFormat)

        do {
            try newEngine.start()
        } catch {
            MRDLog.log("audio: AVAudioEngine start failed: \(error.localizedDescription)")
            return
        }

        lock.lock()
        guard active else {
            lock.unlock()
            newEngine.stop()
            return
        }
        let oldObserver = configObserver
        let oldEngine = engine
        configObserver = nil
        engine = newEngine
        sourceNode = newNode
        ringBuffer = newRing
        currentFormat = format

        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: newEngine,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.handleConfigurationChange()
        }
        configObserver = observer
        lock.unlock()

        if let oldObserver {
            NotificationCenter.default.removeObserver(oldObserver)
        }
        oldEngine?.stop()
        MRDLog.log("audio: player started \(Int(format.sampleRate))Hz \(format.channelsPerFrame)ch \(format.bitsPerChannel)bit nonInterleaved=\(format.isNonInterleaved)")
    }

    private func handleConfigurationChange() {
        lock.lock()
        guard active, let format = currentFormat else {
            lock.unlock()
            return
        }
        let isMuted = muted
        let currentEngine = engine
        lock.unlock()

        if let currentEngine, !currentEngine.isRunning {
            do {
                try currentEngine.start()
                currentEngine.mainMixerNode.outputVolume = 1.0
                MRDLog.log("audio: AVAudioEngine restarted after output route change")
            } catch {
                MRDLog.log("audio: AVAudioEngine restart failed, rebuilding: \(error.localizedDescription)")
                startEngine(format: format, muted: isMuted)
            }
        }
    }
}

// MARK: - 被控端推流期间自动静音本机扬声器（断开/退出自动恢复）

protocol SystemAudioMuting: AnyObject, Sendable {
    func defaultOutputDeviceID() -> AudioObjectID?
    func isMuted(deviceID: AudioObjectID) -> Bool?
    @discardableResult
    func setMuted(_ muted: Bool, deviceID: AudioObjectID) -> Bool
    func volume(deviceID: AudioObjectID) -> Float32?
    @discardableResult
    func setVolume(_ volume: Float32, deviceID: AudioObjectID) -> Bool
}

final class NoOpSystemAudioMuter: SystemAudioMuting {
    func defaultOutputDeviceID() -> AudioObjectID? { nil }
    func isMuted(deviceID: AudioObjectID) -> Bool? { nil }
    func setMuted(_ muted: Bool, deviceID: AudioObjectID) -> Bool { false }
    func volume(deviceID: AudioObjectID) -> Float32? { nil }
    func setVolume(_ volume: Float32, deviceID: AudioObjectID) -> Bool { false }
}

final class CoreAudioSystemMuter: SystemAudioMuting {
    func defaultOutputDeviceID() -> AudioObjectID? {
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != AudioObjectID(kAudioObjectUnknown) else { return nil }
        return deviceID
    }

    func isMuted(deviceID: AudioObjectID) -> Bool? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return nil }
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &muted)
        guard status == noErr else { return nil }
        return muted != 0
    }

    @discardableResult
    func setMuted(_ muted: Bool, deviceID: AudioObjectID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable: DarwinBoolean = false
        guard AudioObjectHasProperty(deviceID, &addr),
              AudioObjectIsPropertySettable(deviceID, &addr, &settable) == noErr,
              settable.boolValue else {
            return false
        }
        var value: UInt32 = muted ? 1 : 0
        let size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectSetPropertyData(deviceID, &addr, 0, nil, size, &value) == noErr
    }

    func volume(deviceID: AudioObjectID) -> Float32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return nil }
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &value)
        guard status == noErr else { return nil }
        return value
    }

    @discardableResult
    func setVolume(_ volume: Float32, deviceID: AudioObjectID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable: DarwinBoolean = false
        guard AudioObjectHasProperty(deviceID, &addr),
              AudioObjectIsPropertySettable(deviceID, &addr, &settable) == noErr,
              settable.boolValue else {
            return false
        }
        var clamped = min(max(volume, 0), 1)
        let size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectSetPropertyData(deviceID, &addr, 0, nil, size, &clamped) == noErr
    }
}

/// 被控端接管本机音频输出的看护器：
/// · 只在连接前本来未静音时才静音本机扬声器（避免影响用户原本就手动静音的状态）；
/// · 断开、关闭开关、停止共享或进程退出时自动恢复。
final class HostOutputMuteGuard: @unchecked Sendable {
    private let muter: SystemAudioMuting
    private let lock = NSLock()
    private var mutedDeviceID: AudioObjectID?
    private var previousVolume: Float32?

    init(muter: SystemAudioMuting = CoreAudioSystemMuter()) {
        self.muter = muter
    }

    deinit {
        releaseMute()
    }

    func acquireMute() {
        lock.lock()
        defer { lock.unlock() }
        guard mutedDeviceID == nil, previousVolume == nil else { return }
        guard let deviceID = muter.defaultOutputDeviceID() else { return }

        if let alreadyMuted = muter.isMuted(deviceID: deviceID) {
            if alreadyMuted {
                // 本机在连接前就处于静音状态，不接管，断开时也不会误打开声音
                return
            }
            if muter.setMuted(true, deviceID: deviceID) {
                mutedDeviceID = deviceID
                MRDLog.log("audio: host output muted (device=\(deviceID))")
                return
            }
        }

        // 部分外置声卡不暴露 mute 属性，改用虚拟主音量归零并在断开时恢复
        if let currentVolume = muter.volume(deviceID: deviceID), currentVolume > 0 {
            if muter.setVolume(0, deviceID: deviceID) {
                mutedDeviceID = deviceID
                previousVolume = currentVolume
                MRDLog.log("audio: host output volume zeroed (device=\(deviceID), prev=\(currentVolume))")
            }
        }
    }

    func releaseMute() {
        lock.lock()
        let deviceID = mutedDeviceID
        let savedVolume = previousVolume
        mutedDeviceID = nil
        previousVolume = nil
        lock.unlock()

        guard let deviceID else { return }
        if let savedVolume {
            _ = muter.setVolume(savedVolume, deviceID: deviceID)
            MRDLog.log("audio: host output volume restored (device=\(deviceID), vol=\(savedVolume))")
        } else {
            _ = muter.setMuted(false, deviceID: deviceID)
            MRDLog.log("audio: host output unmuted (device=\(deviceID))")
        }
    }
}
