//
//  CaptureEncoder.swift
//  MacRemoteDesktop
//
//  被控端的采集 + 编码流水线：
//    ScreenCaptureKit(60fps, NV12) → CVPixelBuffer → VideoToolbox HEVC 硬编 → 裸 HEVC(HVCC 4字节长度前缀)
//
//  关键点（想微调请看 makeCompressionSession 里的注释）：
//    1. RealTime = true，编码器不会为了压缩率而攒帧；
//    2. AllowFrameReordering = false，禁用 B 帧，输出即解码顺序，省掉重排延迟；
//    3. 关闭码率平滑带来的缓冲，配合 DataRateLimits 给硬上限；
//    4. 一帧编码完立刻回调，绝不排队。
//

import Foundation
import AVFoundation
import ScreenCaptureKit
import VideoToolbox
import CoreMedia
import CoreVideo
import Metal

struct EncodedFrame {
    let blockBuffer: CMBlockBuffer
    let byteLength: Int
    let isKeyframe: Bool
    let isProRes: Bool
    let codecFourCC: CMVideoCodecType
    let width: Int
    let height: Int
    /// 只在 HEVC 关键帧上携带 VPS/SPS/PPS，主控端用它构造 CMVideoFormatDescription
    let parameterSets: [[UInt8]]?
    /// 被控端采集时刻（uptime 微秒），主控端用它算端到端延迟
    let timestampMicros: UInt64
    /// 编码耗时（微秒）：主控端用它把端到端拆成「编码 + 网络」
    let encodeMicros: UInt16
}

/// 一路流的色彩标签三件套（primaries / transfer / YCbCr matrix）。
///
/// 全链路只有两档：
/// - `bt709`（默认）：BT.709 原色 + BT.709 传递函数 + BT.709 矩阵，与历史行为完全一致；
/// - `displayP3`（广色域开关打开）：**P3-D65 原色 + sRGB 传递函数 + BT.709 矩阵**。
///
/// 注意矩阵位在广色域下**仍然是 BT.709**：YCbCr↔RGB 矩阵描述的是「亮度/色差怎么组合成 RGB」，
/// 与色域大小无关；Display P3 的惯例就是 709 矩阵（`kCVImageBufferYCbCrMatrix_P3_D65` 已被 Apple
/// 标记 deprecated 并注明不再支持）。
///
/// 被控端（VT 会话属性、Metal 转换器输出的 CVBuffer 附件）与主控端（格式描述 extension）
/// 共用这一份定义，避免两端标签漂移导致「像素是 P3、标签写 709」。
struct VideoColorTags {
    let primaries: CFString
    let transfer: CFString
    let matrix: CFString

    static let bt709 = VideoColorTags(primaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
                                      transfer: kCVImageBufferTransferFunction_ITU_R_709_2,
                                      matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2)

    static let displayP3 = VideoColorTags(primaries: kCVImageBufferColorPrimaries_P3_D65,
                                          transfer: kCVImageBufferTransferFunction_sRGB,
                                          matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2)

    static func resolved(wideGamut: Bool) -> VideoColorTags {
        wideGamut ? .displayP3 : .bt709
    }

    /// CVBuffer 附件 / VT 属性用的字典形式（键是 CVImageBuffer 的键名）
    var bufferAttachments: CFDictionary {
        [
            kCVImageBufferColorPrimariesKey: primaries,
            kCVImageBufferTransferFunctionKey: transfer,
            kCVImageBufferYCbCrMatrixKey: matrix
        ] as CFDictionary
    }

    /// CMFormatDescription extension 用的字典形式。
    /// 键名与 `kCVImageBuffer*Key` 是同一个字符串（见 CMFormatDescription.h 里
    /// `#define kCMFormatDescriptionExtension_ColorPrimaries kCVImageBufferColorPrimariesKey`）。
    var formatDescriptionExtensions: [CFString: Any] {
        [
            kCMFormatDescriptionExtension_ColorPrimaries: primaries,
            kCMFormatDescriptionExtension_TransferFunction: transfer,
            kCMFormatDescriptionExtension_YCbCrMatrix: matrix
        ]
    }
}

/// 采集→编码流水线的实时遥测：上报给主控端定位积压/丢帧原因。
/// `pending` 是 VideoToolbox 内部排队等待编码的帧数，`inFlight` 是我们已经提交、
/// 还没等到回调的帧数；两者相加才是「提交→回调」的真实积压。
struct EncoderTelemetry: Equatable {
    let inFlight: Int
    let pending: Int
    let encodedTotal: UInt64
    let droppedTotal: UInt64
}

final class CaptureEncoder: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {

    var onFrame: ((EncodedFrame) -> Void)?
    var onAudioChunk: ((CapturedAudioChunk) -> Void)?
    var onError: ((String) -> Void)?
    var onStreamInterrupted: ((_ message: String, _ recoverable: Bool) -> Void)?

    /// 最近一个 IDR：用于「屏幕静止时新客户端接入」的秒开
    private var lastKeyframe: EncodedFrame?

    /// 线程安全的读取（写入发生在 VideoToolbox 的输出队列）
    var cachedKeyframe: EncodedFrame? {
        lock.lock()
        defer { lock.unlock() }
        return lastKeyframe
    }

    /// 已提交但还没等到 VT 回调的帧数（提交侧积压的实时值）
    var inFlight: Int {
        lock.lock()
        defer { lock.unlock() }
        return inFlightFrames
    }

    /// 因提交侧积压被丢掉的采集帧累计数
    var backpressureDrops: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return droppedByBackpressureCount
    }

    /// 只读快照，不跨队列调 VideoToolbox（`pending` 来自 VT 回调里缓存的采样值）
    func telemetry() -> EncoderTelemetry {
        lock.lock()
        defer { lock.unlock() }
        return EncoderTelemetry(inFlight: inFlightFrames,
                                pending: pendingSnapshot,
                                encodedTotal: encodedTotal,
                                droppedTotal: droppedByBackpressureCount)
    }

    private(set) var captureWidth = 0
    private(set) var captureHeight = 0
    private(set) var effectiveFPS: Double = Double(Config.targetFPS)
    private(set) var activeDisplayID: CGDirectDisplayID = 0

    var captureDescription: String {
        "\(captureWidth)×\(captureHeight)"
    }

    static func selectDisplay<T>(
        from displays: [T],
        idOf: (T) -> CGDirectDisplayID,
        preferredDisplayID: CGDirectDisplayID?,
        mainDisplayID: CGDirectDisplayID
    ) -> T? {
        if let preferredDisplayID {
            return displays.first(where: { idOf($0) == preferredDisplayID })
        }
        return displays.first(where: { idOf($0) == mainDisplayID }) ?? displays.first
    }

    static func resolvedTargetFPS(displayRefreshRate: Double, preferredMaxFPS: Double?) -> Double {
        if let preferredMaxFPS, preferredMaxFPS.isFinite {
            let clamped = min(
                max(preferredMaxFPS, RefreshRateValidator.validRange.lowerBound),
                RefreshRateValidator.validRange.upperBound
            )
            if displayRefreshRate > 0 {
                return min(clamped, max(displayRefreshRate, RefreshRateValidator.validRange.lowerBound))
            }
            return clamped
        }
        // 已具备提交侧积压保护（maxInFlightFrames=2），默认跟随屏幕真实刷新率，不再钉死 60fps
        guard displayRefreshRate.isFinite, displayRefreshRate > 0 else {
            return Double(Config.targetFPS)
        }
        return min(
            max(displayRefreshRate, RefreshRateValidator.validRange.lowerBound),
            RefreshRateValidator.validRange.upperBound
        )
    }

    static func captureDimensions(rawWidth: Int, rawHeight: Int, maxWidth: Int) -> (width: Int, height: Int) {
        var width = max(rawWidth, 2)
        var height = max(rawHeight, 2)
        if maxWidth > 0, width > maxWidth {
            let ratio = Double(maxWidth) / Double(width)
            width = maxWidth
            height = Int((Double(height) * ratio).rounded())
        }
        // HEVC / 4:2:0 要求宽高为偶数
        width = max(width - (width % 2), 2)
        height = max(height - (height % 2), 2)
        return (width, height)
    }

    /// `kVTCompressionPropertyKey_DataRateLimits` 的单位是 `[字节数, 秒数]`。
    /// 用显式 `bps → bytes` 换算，避免手算 `bitrate / N` 时混淆 bit 与 byte。
    static func dataRateLimitBytes(
        bitrateBps: Int,
        burstMultiplier: Double,
        windowSeconds: Double = 0.5
    ) -> Int {
        guard bitrateBps > 0,
              burstMultiplier.isFinite, burstMultiplier > 0,
              windowSeconds.isFinite, windowSeconds > 0 else {
            return 0
        }
        let bytes = (Double(bitrateBps) * burstMultiplier / 8.0) * windowSeconds
        return max(Int(bytes.rounded()), 1)
    }

    /// 运行期改码率时要写到 VT 会话上的那组属性（纯值，便于单测核对）。
    struct BitrateUpdate: Equatable {
        let averageBitRateBps: Int
        let dataRateLimitBytes: Int
        let dataRateLimitWindowSeconds: Double
        let maxKeyFrameIntervalFrames: Int
        let maxKeyFrameIntervalDurationSeconds: Int
    }

    /// 把目标码率 / 突发系数 / GOP 换算成 VT 属性值；参数非法返回 nil。
    static func bitrateUpdate(
        bps: Int,
        burstMultiplier: Double,
        keyFrameIntervalSeconds: Int,
        fps: Double
    ) -> BitrateUpdate? {
        guard bps > 0, keyFrameIntervalSeconds > 0 else { return nil }
        let fpsInt = max(Int((fps.isFinite ? fps : Double(Config.targetFPS)).rounded()), 1)
        let burstBytes = dataRateLimitBytes(bitrateBps: bps, burstMultiplier: burstMultiplier, windowSeconds: 0.5)
        guard burstBytes > 0 else { return nil }
        return BitrateUpdate(
            averageBitRateBps: bps,
            dataRateLimitBytes: burstBytes,
            dataRateLimitWindowSeconds: 0.5,
            maxKeyFrameIntervalFrames: fpsInt * keyFrameIntervalSeconds,
            maxKeyFrameIntervalDurationSeconds: keyFrameIntervalSeconds
        )
    }

    /// 提交侧积压上限：同时在编码器里（已提交未回调）的帧数。
    /// VideoToolbox 只会排队、不会丢帧，4K@120 实测提交→回调 p50 64.7ms、积压 6–7 帧，
    /// 越排越久；在提交前就把超出的采集帧丢掉，才能把延迟钉住。
    static let maxInFlightFrames = 2
    /// 4:4:4 Metal 输出缓冲池最小帧数：maxInFlightFrames(2) + latestPixelBuffer(1) + 1 帧余量
    static let pixelBufferPoolMinCount = 4

    static func shouldDropForBackpressure(inFlight: Int, maxInFlight: Int = maxInFlightFrames) -> Bool {
        inFlight >= maxInFlight
    }

    private let queue = DispatchQueue(label: "macrd.capture.encode", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "macrd.capture.audio", qos: .userInteractive)
    private let lock = NSLock()

    private var _running = false
    var running: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _running
        }
        set {
            lock.lock()
            _running = newValue
            lock.unlock()
        }
    }
    private var stream: SCStream?
    private var session: VTCompressionSession?
    private var metalConverter: Metal444Converter?
    private var pixelBufferPool: CVPixelBufferPool?
    private var activeCodec: CodecPreset = .hevc444
    private var rawNativeWidth = 0
    private var rawNativeHeight = 0
    private var expectedInputPixFmt: OSType = 0
    private var encodedCount = 0
    /// 累计编码帧数（跨编码器重建保持单调）：hostStats 的采集 FPS 用它算差分
    private var encodedTotal: UInt64 = 0
    private var inFlightFrames = 0
    private var droppedByBackpressureCount: UInt64 = 0
    /// 最近一次编码回调（成功或失败）的时刻：inFlight 看门狗用它判断「是不是回调断了」
    private var lastCallbackNanos: UInt64 = 0
    /// 看门狗日志节流（按 uptime 单调时钟的差值，避免 120fps 下刷屏）
    private var lastStaleLogNanos: UInt64 = 0
    private var staleInFlightResets: UInt64 = 0
    /// `kVTCompressionPropertyKey_NumberOfPendingFrames` 的缓存值：
    /// 只在 VT 输出回调里读（每 8 帧一次），telemetry() 只返回缓存，避免跨队列调 VT
    private var pendingSnapshot = 0
    private(set) var bitrate = 0
    private var forceKeyframe = true
    private var audioExtractionEnabled = false
    private var constantFPSMode = false
    /// 广色域（Display P3）开关：`start` 时确定，整条流水线（SCK 输出缓冲色彩空间、
    /// VT 会话标签、Metal 444 转换器输出附件）都按它取值
    private var wideGamut = false
    private var latestPixelBuffer: CVPixelBuffer?
    private var lastCaptureNanos: UInt64 = 0
    private var lastEncodePTS: CMTime = .invalid
    private var keepaliveTimer: DispatchSourceTimer?

    /// 静止补帧的最小间隔：1 秒。
    ///
    /// 为什么不是「按目标帧率补」：重复帧**不会让画面更流畅** —— 上一帧本来就在
    /// AVSampleBufferDisplayLayer 里展示着，合成器只在收到新帧时才更新；而按 120fps
    /// 重复编码会白烧编码器预算（4K 每帧 6–15ms），并且**挤占 VT 的 2 个在途名额**，
    /// 真实画面变化反而被提交侧丢帧保护丢掉 —— 越"补"越卡。ProRes 下更是纯带宽浪费
    /// （4K 一帧 ~0.6MB × 120fps ≈ 585Mbps 全是同一张图）。
    ///
    /// 这个开关现在只保留两个真实价值：静止时仍有延迟采样、编码器不彻底冷掉。1Hz 足够。
    static let keepaliveIntervalNanos: UInt64 = 950_000_000

    static func shouldEmitKeepaliveFrame(
        nowNanos: UInt64,
        lastCaptureNanos: UInt64,
        intervalNanos: UInt64 = keepaliveIntervalNanos
    ) -> Bool {
        guard lastCaptureNanos > 0, intervalNanos > 0, nowNanos >= lastCaptureNanos else {
            return false
        }
        return (nowNanos - lastCaptureNanos) >= intervalNanos
    }

    // MARK: - 生命周期

    /// 提前校验屏幕录制权限，不创建 SCStream / 编码器，确保空闲挂机零资源占用。
    static func preflightPermission() async throws {
        do {
            _ = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            if !isRecoverableStreamError(error) {
                throw RDError.screenPermission
            }
            throw error
        }
    }

    /// 区分可自动恢复的采集中断与需要用户授权才能解决的 TCC 权限拒绝（`SCStreamErrorDomain` `-3801`）。
    static func isRecoverableStreamError(_ error: Error) -> Bool {
        if case RDError.screenPermission = error {
            return false
        }
        let ns = error as NSError
        return !(ns.domain == SCStreamErrorDomain && ns.code == -3801)
    }

    func start(profile: CaptureProfile,
               codec: CodecPreset = .hevc444,
               preferredDisplayID: CGDirectDisplayID? = nil,
               targetFPS: Double? = nil,
               constantFPS: Bool = false,
               wideGamut: Bool = false,
               linkPreset: LinkPreset = .local) async throws {
        activeCodec = codec
        self.wideGamut = wideGamut
        MRDLog.log("capture: requesting SCShareableContent (可能弹屏幕录制授权)")

        var selectedDisplay: SCDisplay?
        let maxAttempts = preferredDisplayID == nil ? 1 : 4
        for attempt in 0..<maxAttempts {
            let content: SCShareableContent
            do {
                content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            } catch {
                if !Self.isRecoverableStreamError(error) {
                    throw RDError.screenPermission
                }
                throw error
            }
            MRDLog.log("capture: 拿到 \(content.displays.count) 个显示器")
            if let matched = Self.selectDisplay(
                from: content.displays,
                idOf: { $0.displayID },
                preferredDisplayID: preferredDisplayID,
                mainDisplayID: CGMainDisplayID()
            ) {
                selectedDisplay = matched
                break
            }
            if attempt + 1 < maxAttempts {
                try await Task.sleep(nanoseconds: 100_000_000)
            }
        }

        guard let display = selectedDisplay else {
            throw RDError.noDisplay
        }
        activeDisplayID = display.displayID

        // ★ 关键：SCDisplay.width/height 是「点」，不是像素。
        //   4K 屏缩放显示为 1080p 时，点是 1920×1080、像素是 3840×2160，
        //   直接按 1920 采集等于丢掉一半像素 → 主控端放大后必然糊。
        //   用 filter.pointPixelScale 把点换算成真实像素，才能采到面板原生分辨率。
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let pointPixelScale = max(CGFloat(filter.pointPixelScale), 1)
        let contentRect = filter.contentRect
        var width = Int((contentRect.width * pointPixelScale).rounded())
        var height = Int((contentRect.height * pointPixelScale).rounded())
        if width <= 0 || height <= 0 {
            width = Int((CGFloat(display.width) * pointPixelScale).rounded())
            height = Int((CGFloat(display.height) * pointPixelScale).rounded())
        }
        rawNativeWidth = width
        rawNativeHeight = height
        (width, height) = Self.captureDimensions(rawWidth: width, rawHeight: height, maxWidth: profile.maxWidth)
        captureWidth = width
        captureHeight = height
        MRDLog.log("capture: contentRect=\(contentRect.size) scale=\(pointPixelScale) -> \(width)x\(height) [\(profile.title) / \(codec.title)]")

        let resources = try buildEncoderResources(width: width,
                                                  height: height,
                                                  displayID: display.displayID,
                                                  codec: codec,
                                                  targetFPS: targetFPS,
                                                  wideGamut: wideGamut,
                                                  linkPreset: linkPreset)
        session = resources.session
        metalConverter = resources.converter
        pixelBufferPool = resources.pool
        effectiveFPS = resources.effectiveFPS
        bitrate = resources.bitrate
        expectedInputPixFmt = resources.sckPixelFormat

        let configuration = makeStreamConfiguration(width: width,
                                                    height: height,
                                                    effectiveFPS: resources.effectiveFPS,
                                                    codec: codec,
                                                    wideGamut: wideGamut)

        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        lock.lock()
        self.stream = stream
        lock.unlock()

        do {
            try await stream.startCapture()
        } catch {
            lock.lock()
            if self.stream === stream {
                self.stream = nil
            }
            lock.unlock()
            teardownEncoderResources()
            throw error
        }

        lock.lock()
        let stillCurrent = self.stream === stream
        if stillCurrent {
            _running = true
        }
        lock.unlock()
        guard stillCurrent else {
            stream.stopCapture { _ in }
            teardownEncoderResources()
            throw CancellationError()
        }
        configureKeepaliveTimer(enabled: constantFPS)
    }

    func canHotReconfigure(displayID: CGDirectDisplayID) -> Bool {
        lock.lock()
        let ok = _running && stream != nil && activeDisplayID == displayID && rawNativeWidth > 0 && rawNativeHeight > 0
        lock.unlock()
        return ok
    }

    /// 通过 `SCStream.updateConfiguration` 无黑屏热切换分辨率/帧率/编码/色域，保留现有采集流与音频流。
    /// 若当前未运行或流已切换，返回 `false` 供上层回退到完整重启。
    func reconfigure(profile: CaptureProfile,
                     codec: CodecPreset,
                     targetFPS: Double?,
                     constantFPS: Bool,
                     wideGamut: Bool,
                     linkPreset: LinkPreset) async throws -> Bool {
        lock.lock()
        let currentStream = stream
        let isRunning = _running
        let displayID = activeDisplayID
        let rawW = rawNativeWidth
        let rawH = rawNativeHeight
        lock.unlock()

        guard isRunning, let currentStream, displayID != 0, rawW > 0, rawH > 0 else {
            return false
        }

        let (newWidth, newHeight) = Self.captureDimensions(rawWidth: rawW, rawHeight: rawH, maxWidth: profile.maxWidth)
        let resources = try buildEncoderResources(width: newWidth,
                                                  height: newHeight,
                                                  displayID: displayID,
                                                  codec: codec,
                                                  targetFPS: targetFPS,
                                                  wideGamut: wideGamut,
                                                  linkPreset: linkPreset)
        let newConfig = makeStreamConfiguration(width: newWidth,
                                                height: newHeight,
                                                effectiveFPS: resources.effectiveFPS,
                                                codec: codec,
                                                wideGamut: wideGamut)

        do {
            try await currentStream.updateConfiguration(newConfig)
        } catch {
            VTCompressionSessionInvalidate(resources.session)
            throw error
        }

        lock.lock()
        let stillCurrent = _running && (self.stream === currentStream)
        lock.unlock()
        guard stillCurrent else {
            VTCompressionSessionInvalidate(resources.session)
            throw CancellationError()
        }

        queue.sync {
            let oldSession = self.session
            let oldConverter = self.metalConverter
            let oldPool = self.pixelBufferPool

            self.session = resources.session
            self.metalConverter = resources.converter
            self.pixelBufferPool = resources.pool
            self.activeCodec = codec
            self.wideGamut = wideGamut
            self.captureWidth = newWidth
            self.captureHeight = newHeight
            self.expectedInputPixFmt = resources.sckPixelFormat
            self.effectiveFPS = resources.effectiveFPS
            self.bitrate = resources.bitrate
            self.latestPixelBuffer = nil
            self.lastEncodePTS = .invalid

            self.lock.lock()
            self.lastKeyframe = nil
            self.encodedCount = 0
            self.forceKeyframe = true
            self.inFlightFrames = 0
            self.pendingSnapshot = 0
            self.lastCallbackNanos = 0
            self.lock.unlock()

            if let oldSession {
                VTCompressionSessionCompleteFrames(oldSession, untilPresentationTimeStamp: .invalid)
                VTCompressionSessionInvalidate(oldSession)
            }
            _ = oldConverter
            _ = oldPool
        }

        configureKeepaliveTimer(enabled: constantFPS)
        MRDLog.log("capture: hot reconfigured -> \(newWidth)x\(newHeight)@\(Int(resources.effectiveFPS.rounded())) [\(profile.title) / \(codec.title)]")
        return true
    }

    private func makeStreamConfiguration(width: Int,
                                         height: Int,
                                         effectiveFPS: Double,
                                         codec: CodecPreset,
                                         wideGamut: Bool) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.captureResolution = .best
        configuration.minimumFrameInterval = CMTime(value: 100, timescale: CMTimeScale((effectiveFPS * 100).rounded()))
        configuration.queueDepth = 4
        switch codec {
        case .hevcHigh:
            configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        case .hevc444, .proResProxy, .proRes4444:
            configuration.pixelFormat = kCVPixelFormatType_32BGRA
        }
        configuration.scalesToFit = true
        // 显式指定输出缓冲色彩空间，保证与 VideoColorTags（P3 vs BT.709）同源：
        // 避免显示器/虚拟屏本身是 P3 时，关广色域却输出 P3 像素 + 709 标签造成过饱和。
        configuration.colorSpaceName = wideGamut ? CGColorSpace.displayP3 : CGColorSpace.sRGB
        configuration.showsCursor = false
        configuration.capturesAudio = true
        configuration.sampleRate = 48_000
        configuration.channelCount = 2
        configuration.excludesCurrentProcessAudio = true
        return configuration
    }

    private func configureKeepaliveTimer(enabled: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.keepaliveTimer?.cancel()
            self.keepaliveTimer = nil
            self.constantFPSMode = enabled
            self.lastEncodePTS = .invalid
            if !enabled {
                self.latestPixelBuffer = nil
                return
            }
            let interval = Double(Self.keepaliveIntervalNanos) / 1_000_000_000
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + interval, repeating: interval)
            timer.setEventHandler { [weak self] in
                guard let self, self.running, self.constantFPSMode,
                      let pb = self.latestPixelBuffer,
                      let activeSession = self.session else { return }
                let now = DispatchTime.now().uptimeNanoseconds
                guard Self.shouldEmitKeepaliveFrame(
                    nowNanos: now,
                    lastCaptureNanos: self.lastCaptureNanos
                ) else {
                    return
                }
                guard let force = self.tryAcquireEncodeSlot() else { return }
                self.lastCaptureNanos = now
                self.encode(pixelBuffer: pb,
                            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                            session: activeSession,
                            forceKeyframe: force)
            }
            timer.resume()
            self.keepaliveTimer = timer
        }
    }

    func stop() {
        lock.lock()
        _running = false
        let oldStream = stream
        stream = nil
        lock.unlock()
        oldStream?.stopCapture { _ in }
        teardownEncoderResources()
    }

    private func teardownEncoderResources() {
        activeDisplayID = 0
        rawNativeWidth = 0
        rawNativeHeight = 0
        expectedInputPixFmt = 0
        let oldSession = session
        session = nil
        let oldConverter = metalConverter
        metalConverter = nil
        let oldPool = pixelBufferPool
        pixelBufferPool = nil

        lock.lock()
        lastKeyframe = nil
        encodedCount = 0
        forceKeyframe = true
        // 在途帧随旧编码器一起作废；累计编码数/丢帧数故意不清零（hostStats 靠差分算 FPS，
        // 清零会让重建编码器后的第一个统计窗口出现负增量）
        inFlightFrames = 0
        pendingSnapshot = 0
        lastCallbackNanos = 0
        lock.unlock()

        // 在 queue 上释放编码器和池，确保不会与正在进行的回调并发失效导致卡死
        queue.async { [weak self] in
            self?.keepaliveTimer?.cancel()
            self?.keepaliveTimer = nil
            self?.constantFPSMode = false
            self?.latestPixelBuffer = nil
            self?.lastCaptureNanos = 0
            self?.lastEncodePTS = .invalid
            if let oldSession {
                VTCompressionSessionCompleteFrames(oldSession, untilPresentationTimeStamp: .invalid)
                VTCompressionSessionInvalidate(oldSession)
            }
            _ = oldConverter
            _ = oldPool
        }
    }

    /// 运行期在现有 VTCompressionSession 上改码率 / DataRateLimits / GOP，不重建管线。
    /// 调用方在 captureStateQueue 上调用；内部用 `queue.sync` 包住 VT 调用与 session 读取（与 reconfigure 一致）。
    /// 仅以 `AverageBitRate` 成功为准：成功则更新 `bitrate` 并请求下一帧强制 IDR，失败返回 false。
    @discardableResult
    func applyBitrate(bps: Int, burstMultiplier: Double, keyFrameIntervalSeconds: Int) -> Bool {
        queue.sync {
            guard let session else { return false }
            guard let update = Self.bitrateUpdate(
                bps: bps,
                burstMultiplier: burstMultiplier,
                keyFrameIntervalSeconds: keyFrameIntervalSeconds,
                fps: effectiveFPS
            ) else { return false }

            let status = VTSessionSetProperty(
                session,
                key: kVTCompressionPropertyKey_AverageBitRate as CFString,
                value: NSNumber(value: update.averageBitRateBps) as CFTypeRef
            )
            guard status == noErr else {
                NSLog("[VT] applyBitrate AverageBitRate failed: %d", status)
                return false
            }
            let limitsStatus = VTSessionSetProperty(
                session,
                key: kVTCompressionPropertyKey_DataRateLimits as CFString,
                value: [
                    NSNumber(value: update.dataRateLimitBytes),
                    NSNumber(value: update.dataRateLimitWindowSeconds)
                ] as CFArray
            )
            if limitsStatus != noErr {
                NSLog("[VT] applyBitrate DataRateLimits failed: %d", limitsStatus)
            }
            let intervalStatus = VTSessionSetProperty(
                session,
                key: kVTCompressionPropertyKey_MaxKeyFrameInterval as CFString,
                value: NSNumber(value: update.maxKeyFrameIntervalFrames) as CFTypeRef
            )
            if intervalStatus != noErr {
                NSLog("[VT] applyBitrate MaxKeyFrameInterval failed: %d", intervalStatus)
            }
            let durationStatus = VTSessionSetProperty(
                session,
                key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration as CFString,
                value: NSNumber(value: update.maxKeyFrameIntervalDurationSeconds) as CFTypeRef
            )
            if durationStatus != noErr {
                NSLog("[VT] applyBitrate MaxKeyFrameIntervalDuration failed: %d", durationStatus)
            }
            bitrate = bps
            requestKeyframe()
            MRDLog.log("encoder: applyBitrate \(bps / 1_000_000)Mbps burst=\(burstMultiplier)x gop=\(keyFrameIntervalSeconds)s")
            return true
        }
    }

    /// 按链路预设重算码率与 GOP 并运行期应用到当前编码器（不改分辨率/帧率，不重建管线）。
    /// 先用预设的 maxFPS 夹住当前帧率再算码率，否则从高刷屏直接切到 wan 会按未限帧的 fps 算出高一档码率。
    @discardableResult
    func applyLinkPreset(_ preset: LinkPreset) -> Bool {
        let bps = LinkPreset.runtimeBitrate(
            preset: preset,
            width: captureWidth,
            height: captureHeight,
            effectiveFPS: effectiveFPS,
            codec: activeCodec
        )
        let gop = preset.resolvedKeyFrameIntervalSeconds(codec: activeCodec)
        return applyBitrate(bps: bps, burstMultiplier: preset.burstMultiplier, keyFrameIntervalSeconds: gop)
    }

    /// 有新的主控端接入 / 主控端检测到丢包时调用，下一帧强制 IDR
    func requestKeyframe() {
        lock.lock()
        forceKeyframe = true
        lock.unlock()
    }

    /// 仅在至少存在一个音频对端时才从 SCStream 提取并拷贝 PCM，避免无音频连接时空转分配。
    func setAudioExtractionEnabled(_ enabled: Bool) {
        lock.lock()
        audioExtractionEnabled = enabled
        lock.unlock()
    }

    private var isAudioExtractionEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return audioExtractionEnabled
    }

    // MARK: - VideoToolbox 编码器

    private struct EncoderResources {
        let session: VTCompressionSession
        let converter: Metal444Converter?
        let pool: CVPixelBufferPool?
        let sckPixelFormat: OSType
        let effectiveFPS: Double
        let bitrate: Int
    }

    private func buildEncoderResources(width: Int,
                                       height: Int,
                                       displayID: CGDirectDisplayID,
                                       codec: CodecPreset,
                                       targetFPS: Double?,
                                       wideGamut: Bool,
                                       linkPreset: LinkPreset) throws -> EncoderResources {
        // 不设置 EnableLowLatencyRateControl：该选项会把编码器路由到 hevc.rtvc（实测 4K ~18.5ms/帧），
        // 关闭后走更快的 ave.hevc（实测 4K ~14.5ms/帧），配合 RealTime=true 与 AllowFrameReordering=false 同样即时出帧。
        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true
        ]

        let sckPixFmt: OSType
        let targetPixFmt: OSType
        var createdConverter: Metal444Converter?
        var createdPool: CVPixelBufferPool?
        let tags = VideoColorTags.resolved(wideGamut: wideGamut)

        switch codec {
        case .hevcHigh:
            sckPixFmt = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            targetPixFmt = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        case .hevc444:
            sckPixFmt = kCVPixelFormatType_32BGRA
            targetPixFmt = kCVPixelFormatType_444YpCbCr8BiPlanarFullRange
            (createdConverter, createdPool) = try make444ConverterResources(width: width, height: height, colorTags: tags)
        case .proResProxy, .proRes4444:
            sckPixFmt = kCVPixelFormatType_32BGRA
            targetPixFmt = kCVPixelFormatType_32BGRA
        }

        let imageAttributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: NSNumber(value: targetPixFmt),
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
            kCVPixelBufferMetalCompatibilityKey: true
        ]

        let refresh = CGDisplayCopyDisplayMode(displayID)?.refreshRate ?? 60
        let effectivePreferredFPS = LinkPreset.cappedPreferredFPS(
            preferredMaxFPS: targetFPS,
            presetMaxFPS: linkPreset.maxFPS
        )
        let resolvedFPS = Self.resolvedTargetFPS(displayRefreshRate: refresh, preferredMaxFPS: effectivePreferredFPS)
        let fpsInt = Int(resolvedFPS.rounded())
        let computed = LinkPreset.resolvedBitrate(
            preset: linkPreset,
            width: width,
            height: height,
            fps: resolvedFPS,
            codec: codec
        )
        MRDLog.log("encoder: \(codec.title) bitrate=\(computed / 1_000_000)Mbps for \(width)x\(height)@\(fpsInt) [\(linkPreset.title)预设]")

        let codecType = codec.cmCodecType

        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: kCFAllocatorDefault,
                                                width: Int32(width),
                                                height: Int32(height),
                                                codecType: codecType,
                                                encoderSpecification: encoderSpec as CFDictionary,
                                                imageBufferAttributes: imageAttributes as CFDictionary,
                                                compressedDataAllocator: nil,
                                                outputCallback: nil,
                                                refcon: nil,
                                                compressionSessionOut: &session)
        guard status == noErr, let session else {
            throw RDError.encoderCreate(status)
        }

        func set(_ key: CFString, _ value: CFTypeRef, required: Bool = false) {
            let result = VTSessionSetProperty(session, key: key, value: value)
            if result != noErr {
                NSLog("[VT] set %@ failed: %d", key as String, result)
                if required {
                    NSLog("[VT] ⚠️ 关键参数设置失败，延迟可能不达预期")
                }
            }
        }

        /// 正确性相关的属性（色彩标签、profile）用这个：设不上就抛错，不带着错标签继续编。
        func require(_ key: CFString, _ value: CFTypeRef) throws {
            let result = VTSessionSetProperty(session, key: key, value: value)
            guard result == noErr else {
                NSLog("[VT] ❌ 必要参数设置失败 %@: %d", key as String, result)
                throw RDError.encoderCreate(result)
            }
        }

        // ★ 实时模式 + 禁用 B 帧重排 + 统一色彩标签（709 或 P3）
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue, required: true)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse, required: true)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: fpsInt))
        // 色彩标签必须设置成功，失败**绝不**退回 709 继续跑：把 P3 像素标成 709
        // 会让主控端按错矩阵/原色显示（偏色），比直接报错更糟。
        try require(kVTCompressionPropertyKey_ColorPrimaries, tags.primaries)
        try require(kVTCompressionPropertyKey_TransferFunction, tags.transfer)
        try require(kVTCompressionPropertyKey_YCbCrMatrix, tags.matrix)

        if !codec.isProRes {
            let profileLevel: CFString = codec == .hevc444
                ? ("HEVC_Main444_AutoLevel" as CFString)
                : kVTProfileLevel_HEVC_Main_AutoLevel
            // 同理：profile 设不上去就说明这个档位根本编不出预期码流，直接失败让上层报错
            try require(kVTCompressionPropertyKey_ProfileLevel, profileLevel)

            let keyIntervalSeconds = linkPreset.resolvedKeyFrameIntervalSeconds(codec: codec)
            set(kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: fpsInt * keyIntervalSeconds))
            set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: keyIntervalSeconds))
            set(kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: computed))
            // DataRateLimits 语义是 [字节数, 秒数]，按 0.5 秒窗口允许预设突发（local 4×，wifi 2×，wan 1.5×）
            let burstBytes = Self.dataRateLimitBytes(bitrateBps: computed, burstMultiplier: linkPreset.burstMultiplier, windowSeconds: 0.5)
            set(kVTCompressionPropertyKey_DataRateLimits,
                [NSNumber(value: burstBytes), NSNumber(value: 0.5)] as CFArray)
            set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue)
        }

        VTCompressionSessionPrepareToEncodeFrames(session)
        return EncoderResources(
            session: session,
            converter: createdConverter,
            pool: createdPool,
            sckPixelFormat: sckPixFmt,
            effectiveFPS: resolvedFPS,
            bitrate: computed
        )
    }

    private func make444ConverterResources(
        width: Int,
        height: Int,
        colorTags: VideoColorTags
    ) throws -> (Metal444Converter?, CVPixelBufferPool?) {
        // 用 Metal Compute Kernel 在 GPU 上直接完成 BGRA → 4:4:4 BiPlanar FullRange（4K < 1ms），
        // 避开 VTPixelTransferSession 在 Apple Silicon IOSurfaceAccelerator 上可能发生的内核态卡死。
        let converter: Metal444Converter
        do {
            converter = try Metal444Converter(colorTags: colorTags)
        } catch {
            MRDLog.log("encoder: Metal 4:4:4 转换器初始化失败，回退直传 BGRA: \(error)")
            return (nil, nil)
        }

        let poolAttrs: [CFString: Any] = [kCVPixelBufferPoolMinimumBufferCountKey: Self.pixelBufferPoolMinCount]
        let bufAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: NSNumber(value: kCVPixelFormatType_444YpCbCr8BiPlanarFullRange),
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        var pool: CVPixelBufferPool?
        let pStatus = CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, bufAttrs as CFDictionary, &pool)
        guard pStatus == kCVReturnSuccess, let pool else {
            throw RDError.encoderCreate(pStatus)
        }
        return (converter, pool)
    }

    // MARK: - 采集回调

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .audio {
            guard running, isAudioExtractionEnabled else { return }
            let ts = DispatchTime.now().uptimeNanoseconds / 1000
            if let chunk = AudioSampleExtractor.extract(from: sampleBuffer, timestampMicros: ts) {
                onAudioChunk?(chunk)
            }
            return
        }
        guard running, type == .screen, CMSampleBufferIsValid(sampleBuffer) else { return }
        guard isCompleteFrame(sampleBuffer) else { return }
        guard let activeSession = session else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        // 热切换期间跳过尺寸或像素格式尚属于旧配置的过渡帧，避免尺寸/格式不匹配报错
        guard CVPixelBufferGetWidth(pixelBuffer) == captureWidth,
              CVPixelBufferGetHeight(pixelBuffer) == captureHeight,
              expectedInputPixFmt == 0 || CVPixelBufferGetPixelFormatType(pixelBuffer) == expectedInputPixFmt else {
            return
        }

        lastCaptureNanos = DispatchTime.now().uptimeNanoseconds
        guard let force = tryAcquireEncodeSlot() else { return }

        var inputBuffer = pixelBuffer
        if activeCodec == .hevc444,
           let converter = metalConverter,
           let pool = pixelBufferPool {
            var converted: CVPixelBuffer?
            if CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &converted) == kCVReturnSuccess,
               let converted,
               converter.convert(bgra: pixelBuffer, to444: converted, width: captureWidth, height: captureHeight) {
                inputBuffer = converted
            }
        }

        if constantFPSMode {
            latestPixelBuffer = inputBuffer
        }
        encode(pixelBuffer: inputBuffer,
               presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
               session: activeSession,
               forceKeyframe: force)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock()
        guard self.stream === stream, _running else {
            lock.unlock()
            return
        }
        _running = false
        self.stream = nil
        lock.unlock()

        teardownEncoderResources()

        let recoverable = Self.isRecoverableStreamError(error)
        let message = "屏幕采集中断：\(error.localizedDescription)"
        if let onStreamInterrupted {
            onStreamInterrupted(message, recoverable)
        } else {
            onError?(message)
        }
    }

    /// SCK 会先给到「空帧/占位帧」，只处理 status == .complete
    private func isCompleteFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) else {
            return true
        }
        guard let dictionary = (attachments as NSArray).firstObject as? NSDictionary else { return true }
        guard let raw = dictionary[SCStreamFrameInfo.status.rawValue] as? Int else { return true }
        return raw == SCFrameStatus.complete.rawValue
    }

    // MARK: - 编码

    /// 尝试预占一个提交槽位；触发提交侧背压时累计丢帧并返回 nil，放在 Metal 转换之前调用以省掉无用 GPU 开销。
    private func tryAcquireEncodeSlot() -> Bool? {
        lock.lock()
        let force = forceKeyframe
        var inFlight = inFlightFrames
        // 看门狗：VideoToolbox 偶尔可能不回回调（会话被外部 invalidate、内部静默丢弃），
        // 那样 inFlight 会永久虚高，之后每一帧都被当成"积压"丢掉 → 直接黑屏。
        // 超过 1 秒没有任何回调就视为陈旧计数（任何合法单帧编码都不可能这么久），重置它。
        if inFlight > 0, lastCallbackNanos > 0 {
            let nowNanos = DispatchTime.now().uptimeNanoseconds
            if nowNanos &- lastCallbackNanos > 1_000_000_000 {
                inFlightFrames = 0
                inFlight = 0
                staleInFlightResets &+= 1
                if nowNanos &- lastStaleLogNanos > 5_000_000_000 {
                    lastStaleLogNanos = nowNanos
                    NSLog("[VT] ⚠️ inFlight 看门狗触发：1s 内没有编码回调，已重置在途计数（累计 %llu 次）", staleInFlightResets)
                }
            }
        }
        if Self.shouldDropForBackpressure(inFlight: inFlight) {
            // ★ 提交侧丢帧：这一帧根本没有提交给 VideoToolbox，编码器完全看不到它，
            //   所以 HEVC 参考链依然连续，**不需要请求 IDR**（这一点与 HostTransport 的
            //   「per-peer 发送侧丢帧」不同：那里丢掉的是已编码的 P 帧，必须补 IDR）。
            //   forceKeyframe 故意保持不变：下一帧仍然按要求出 IDR，不会因为丢帧而丢掉关键帧请求。
            droppedByBackpressureCount &+= 1
            lock.unlock()
            return nil
        }
        forceKeyframe = false
        inFlightFrames += 1
        lock.unlock()
        return force
    }

    private func releaseEncodeSlot() {
        lock.lock()
        lastCallbackNanos = DispatchTime.now().uptimeNanoseconds
        if inFlightFrames > 0 { inFlightFrames -= 1 }
        lock.unlock()
    }

    private func encode(pixelBuffer: CVPixelBuffer,
                        presentationTimeStamp: CMTime,
                        session: VTCompressionSession,
                        forceKeyframe force: Bool) {
        // 采集时间戳用单调时钟（微秒），主控端配合心跳算出的时钟偏移即可还原端到端延迟
        let stamp = DispatchTime.now().uptimeNanoseconds / 1000
        let properties: CFDictionary? = force
            ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary)
            : nil

        let nextPTS: CMTime
        if lastEncodePTS.isValid && CMTimeCompare(presentationTimeStamp, lastEncodePTS) <= 0 {
            nextPTS = CMTimeAdd(lastEncodePTS, CMTime(value: 1, timescale: 10_000))
        } else {
            nextPTS = presentationTimeStamp
        }
        lastEncodePTS = nextPTS

        let status = VTCompressionSessionEncodeFrame(session,
                                                     imageBuffer: pixelBuffer,
                                                     presentationTimeStamp: nextPTS,
                                                     duration: .invalid,
                                                     frameProperties: properties,
                                                     infoFlagsOut: nil) { [weak self] status, _, sampleBuffer in
            guard let self else { return }
            // 先扣掉在途计数（无论成功与否），否则失败帧会让 inFlight 永久虚高、把后续帧全丢掉
            self.releaseEncodeSlot()
            guard status == noErr, let sampleBuffer else { return }
            self.deliver(sampleBuffer, timestamp: stamp)
        }
        if status != noErr {
            // 提交失败：帧没进编码器，立刻归还在途名额
            releaseEncodeSlot()
            NSLog("[VT] encode failed: %d", status)
        }
    }

    /// 读取 VideoToolbox 内部排队帧数。必须在 VT 输出回调线程调用（`deliver` 里），
    /// 结果缓存到 `pendingSnapshot` 供 `telemetry()` 跨队列读取。
    private func refreshPendingSnapshot() {
        guard let session else { return }
        var value: CFTypeRef?
        // VTSessionCopyProperty 是 Copy 语义：返回值 +1，SDK 明确写「caller must release」，
        // 且该头文件对调用方关闭了隐式桥接（Swift 签名是裸 void*）—— 编译器不会替我们释放。
        // 用 withUnsafeMutablePointer 而不是 &value，避免 Swift 对「对象可选类型取裸指针」的告警。
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            VTSessionCopyProperty(session,
                                  key: kVTCompressionPropertyKey_NumberOfPendingFrames as CFString,
                                  allocator: kCFAllocatorDefault,
                                  valueOut: UnsafeMutableRawPointer(pointer))
        }
        guard status == noErr, let value else { return }
        // Swift 里 CFRelease 不可用（CoreFoundation 对象默认自动管理），用 passUnretained + release
        // 精确归还我们自己持有的那份引用。
        defer { Unmanaged<CFTypeRef>.passUnretained(value).release() }
        guard let number = value as? NSNumber else { return }
        let pending = max(number.intValue, 0)
        lock.lock()
        pendingSnapshot = pending
        lock.unlock()
    }

    private func deliver(_ sampleBuffer: CMSampleBuffer, timestamp: UInt64) {
        lock.lock()
        encodedTotal &+= 1
        let total = encodedTotal
        lock.unlock()
        // 每 8 帧采一次 VT 排队数（在这个回调线程上读是安全的），其余帧复用缓存值
        if total % 8 == 0 {
            refreshPendingSnapshot()
        }

        guard let rawBlock = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        let length = CMBlockBufferGetDataLength(rawBlock)
        guard length > 0 else { return }

        // 零拷贝直接保留连续 CMBlockBuffer（极少数非连续块再合并一次）
        let blockBuffer: CMBlockBuffer
        if CMBlockBufferIsRangeContiguous(rawBlock, atOffset: 0, length: length) {
            blockBuffer = rawBlock
        } else {
            var contiguous: CMBlockBuffer?
            guard CMBlockBufferCreateContiguous(allocator: kCFAllocatorDefault,
                                                sourceBuffer: rawBlock,
                                                blockAllocator: kCFAllocatorDefault,
                                                customBlockSource: nil,
                                                offsetToData: 0,
                                                dataLength: length,
                                                flags: 0,
                                                blockBufferOut: &contiguous) == kCMBlockBufferNoErr,
                  let contiguous else { return }
            blockBuffer = contiguous
        }

        let isProRes = activeCodec.isProRes
        let keyframe = isProRes ? true : !isNotSync(sampleBuffer)
        var parameterSets: [[UInt8]]?
        if !isProRes, keyframe, let format = CMSampleBufferGetFormatDescription(sampleBuffer) {
            // 每个 HEVC IDR 都带上参数集：晚加入的主控端也能立刻开始解码
            parameterSets = Self.hevcParameterSets(from: format)
        }

        let nowMicros = DispatchTime.now().uptimeNanoseconds / 1000
        let elapsed = nowMicros > timestamp ? nowMicros - timestamp : 0
        let frame = EncodedFrame(blockBuffer: blockBuffer,
                                 byteLength: length,
                                 isKeyframe: keyframe,
                                 isProRes: isProRes,
                                 codecFourCC: activeCodec.cmCodecType,
                                 width: captureWidth,
                                 height: captureHeight,
                                 parameterSets: parameterSets,
                                 timestampMicros: timestamp,
                                 encodeMicros: UInt16(min(elapsed, 65_535)))
        if keyframe && (isProRes || parameterSets != nil) {
            lock.lock()
            lastKeyframe = frame
            lock.unlock()
        }
        encodedCount += 1
        if encodedCount == 1 {
            NSLog("[MRD] first encoded frame %dx%d codec=%@ bytes=%d key=%d",
                  captureWidth, captureHeight, activeCodec.rawValue, length, keyframe ? 1 : 0)
        }
        onFrame?(frame)
    }

    private func isNotSync(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) else {
            return false
        }
        guard let dictionary = (attachments as NSArray).firstObject as? NSDictionary else { return false }
        return (dictionary[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
    }

    private static func hevcParameterSets(from format: CMFormatDescription) -> [[UInt8]]? {
        var count = 0
        var nalLength: Int32 = 0
        guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format,
                                                                parameterSetIndex: 0,
                                                                parameterSetPointerOut: nil,
                                                                parameterSetSizeOut: nil,
                                                                parameterSetCountOut: &count,
                                                                nalUnitHeaderLengthOut: &nalLength) == noErr,
              count > 0 else { return nil }

        var sets: [[UInt8]] = []
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format,
                                                                    parameterSetIndex: index,
                                                                    parameterSetPointerOut: &pointer,
                                                                    parameterSetSizeOut: &size,
                                                                    parameterSetCountOut: nil,
                                                                    nalUnitHeaderLengthOut: nil) == noErr,
                  let pointer, size > 0 else { return nil }
            sets.append(Array(UnsafeBufferPointer(start: pointer, count: size)))
        }
        return sets
    }
}

// MARK: - Metal 4:4:4 色彩空间转换

/// 使用 Metal Compute Kernel 将 BGRA8Unorm 直接转为 444YpCbCr8BiPlanarFullRange（BT.709 矩阵），
/// 全程在 GPU 显存内完成，4K 仅 ~0.9ms，避免 VTPixelTransferSession 在 IOSurfaceAccelerator 上可能发生的内核态卡死。
///
/// kernel 里的 Y/Cb/Cr 系数**始终是 BT.709**：矩阵与色域无关，广色域只改原色/传递函数标签，
/// 所以广色域下唯一变的是输出 CVBuffer 上的 `attachments`。
private final class Metal444Converter {
    private let commandQueue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let textureCache: CVMetalTextureCache
    /// 输出 444 缓冲的色彩标签（P3 或 709），由编码器按当前开关决定
    private let attachments: CFDictionary

    init(colorTags: VideoColorTags = .bt709) throws {
        self.attachments = colorTags.bufferAttachments
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            throw RDError.encoderCreate(-1)
        }
        let source = """
        #include <metal_stdlib>
        using namespace metal;

        kernel void bgraTo444f(
            texture2d<half, access::read>  src   [[texture(0)]],
            texture2d<half, access::write> dstY  [[texture(1)]],
            texture2d<half, access::write> dstUV [[texture(2)]],
            uint2 gid [[thread_position_in_grid]])
        {
            if (gid.x >= dstY.get_width() || gid.y >= dstY.get_height()) return;
            half4 c = src.read(gid);
            half r = c.r, g = c.g, b = c.b;
            half y  = clamp( 0.2126h * r + 0.7152h * g + 0.0722h * b, 0.0h, 1.0h);
            half cb = clamp(-0.114572h * r - 0.385428h * g + 0.5h * b + 0.5h, 0.0h, 1.0h);
            half cr = clamp( 0.5h * r - 0.454153h * g - 0.045847h * b + 0.5h, 0.0h, 1.0h);
            dstY.write(half4(y, 0.0h, 0.0h, 1.0h), gid);
            dstUV.write(half4(cb, cr, 0.0h, 1.0h), gid);
        }
        """
        let library = try device.makeLibrary(source: source, options: nil)
        guard let function = library.makeFunction(name: "bgraTo444f") else {
            throw RDError.encoderCreate(-1)
        }
        self.pipeline = try device.makeComputePipelineState(function: function)
        self.commandQueue = queue

        var cache: CVMetalTextureCache?
        let status = CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        guard status == kCVReturnSuccess, let cache else {
            throw RDError.encoderCreate(status)
        }
        self.textureCache = cache
    }

    func convert(bgra src: CVPixelBuffer, to444 dst: CVPixelBuffer, width: Int, height: Int) -> Bool {
        var srcTexRef: CVMetalTexture?
        var yTexRef: CVMetalTexture?
        var uvTexRef: CVMetalTexture?

        guard CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, src, nil, .bgra8Unorm, width, height, 0, &srcTexRef) == kCVReturnSuccess,
              CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, dst, nil, .r8Unorm, width, height, 0, &yTexRef) == kCVReturnSuccess,
              CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, dst, nil, .rg8Unorm, width, height, 1, &uvTexRef) == kCVReturnSuccess,
              let srcTex = srcTexRef.flatMap(CVMetalTextureGetTexture),
              let yTex = yTexRef.flatMap(CVMetalTextureGetTexture),
              let uvTex = uvTexRef.flatMap(CVMetalTextureGetTexture),
              let cmd = commandQueue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else {
            return false
        }

        enc.setComputePipelineState(pipeline)
        enc.setTexture(srcTex, index: 0)
        enc.setTexture(yTex, index: 1)
        enc.setTexture(uvTex, index: 2)
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let ng = MTLSize(width: (width + 15) / 16, height: (height + 15) / 16, depth: 1)
        enc.dispatchThreadgroups(ng, threadsPerThreadgroup: tg)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        CVMetalTextureCacheFlush(textureCache, 0)

        guard cmd.error == nil else { return false }
        CVBufferSetAttachments(dst, attachments, .shouldPropagate)
        return true
    }
}
