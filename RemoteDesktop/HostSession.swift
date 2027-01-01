//
//  HostSession.swift
//  MacRemoteDesktop
//
//  被控端编排：
//    · Bonjour 广播 + TCP 控制监听 + TCP 视频监听 + TCP 文件监听
//    · 收到控制消息 → CGEvent 注入（需要「辅助功能」权限，且必须关闭 App Sandbox）
//    · 编码帧 → 零拷贝广播给所有已握手的视频对端
//

import Foundation
import Network
import AppKit
import CryptoKit
import CoreMedia
import SystemConfiguration
@preconcurrency import CoreGraphics

private final class BlockBufferHold: @unchecked Sendable {
    let buffer: CMBlockBuffer
    init(_ buffer: CMBlockBuffer) { self.buffer = buffer }
}

// MARK: - 被控端会话

final class HostSession: @unchecked Sendable {

    typealias PersistentDisplaySnapshot = (displayID: CGDirectDisplayID, refreshRate: Double)

    var onStatus: ((String) -> Void)?
    var onPeers: ((Int) -> Void)?
    var onBridgeRouteReadyChanged: ((Bool) -> Void)?
    var onError: ((String) -> Void)?
    var onPairingApprovalRequest: ((PairingApprovalRequest) -> Void)?
    var onPairingApprovalCancelled: ((UUID) -> Void)?
    var onTrustedPeersChanged: (() -> Void)?

    private let encoder = CaptureEncoder()
    private let transport: HostTransport
    private let injector = InputInjector()
    private let clipboard = ClipboardMonitor()
    private let cursorShape = CursorShapeMonitor()
    private let virtualDisplay = VirtualDisplayManager(
        displayName: "MacRD Virtual Display",
        serialNum: 1
    ) { MRDLog.log($0) }
    private let persistentDisplayProvider: (() -> PersistentDisplaySnapshot?)?
    private let captureStateQueue = DispatchQueue(label: "macrd.host.captureState")
    private var profile: CaptureProfile = CaptureProfile.saved
    private var preferredCodec: CodecPreset = CodecPreset.saved
    private var effectiveCodec: CodecPreset = HostSession.resolvedCodec(
        preferred: CodecPreset.saved,
        hasActivePeers: false,
        allPeersUseBridge: false,
        hostHasBridgeInterface: NetworkInterfaces.availableIPv4().contains(where: { $0.isBridge })
    )
    private var lastPeerCount = 0
    private var lastAllPeersUseBridge = false
    private var receivedCounts: [String: Int] = [:]
    private var proResFrameCounter = 0
    private var encoderDesired = false
    private var allClientsPaused = false
    private var encoderTask: Task<Void, Never>?
    private var idleStopWorkItem: DispatchWorkItem?
    private var pendingClientInfo: ControlMessage?
    private var transportReady = false
    private var usingPersistentDisplay = false
    private var constantFPS: Bool
    /// 目标帧率覆盖（只在 captureStateQueue 上读写）：nil = 默认（沿用 ≤60 的既有行为）
    private var targetFPSOverride: Int?
    /// 当前聚合后的链路预设（只在 captureStateQueue 上写入）
    private var linkPreset: LinkPreset = .local
    /// 广色域（Display P3）开关（只在 captureStateQueue 上读写）：默认关 = BT.709
    private var wideGamut = false
    /// 连接远端音频时自动静音被控端本机扬声器（只在 captureStateQueue 上读写）
    private var muteHostAudio: Bool
    private var hasRemoteAudioPeer = false
    private let hostAudioMuter: HostOutputMuteGuard
    /// 采集/编码遥测上报定时器（只在 captureStateQueue 上启停）
    private var hostStatsTimer: DispatchSourceTimer?
    private var lastHostStatsSample: (encodedTotal: UInt64, atNanos: UInt64)?
    private let resourceSampler = ProcessResourceSampler()

    static func hasTuningChanged(
        currentConstantFPS: Bool,
        incomingConstantFPS: Bool?
    ) -> Bool {
        guard let incomingConstantFPS else { return false }
        return incomingConstantFPS != currentConstantFPS
    }

    static func resolvedCodec(
        preferred: CodecPreset,
        hasActivePeers: Bool,
        allPeersUseBridge: Bool,
        hostHasBridgeInterface: Bool
    ) -> CodecPreset {
        guard preferred.requiresThunderboltBridge else { return preferred }
        if hasActivePeers {
            return allPeersUseBridge ? preferred : .hevc444
        }
        return hostHasBridgeInterface ? preferred : .hevc444
    }

    static func canSelectCodec(
        _ preset: CodecPreset,
        mode: AppState.Mode,
        hasActivePeers: Bool,
        allPeersUseBridge: Bool,
        hostHasBridgeInterface: Bool
    ) -> Bool {
        guard preset.requiresThunderboltBridge, mode == .host else { return true }
        return hasActivePeers ? allPeersUseBridge : hostHasBridgeInterface
    }

    init(
        initialConstantFPS: Bool = false,
        initialMuteHostAudio: Bool = true,
        audioMuter: SystemAudioMuting = CoreAudioSystemMuter(),
        identityStore: DeviceIdentityStoring = FileDeviceIdentityStore(),
        trustedPeerStore: TrustedPeerStoring = FileTrustedPeerStore(),
        pairingCodeStore: PairingCodeStoring = FilePairingCodeStore(),
        encryptTransportProvider: @escaping @Sendable () -> Bool = { false },
        persistentDisplayProvider: (() -> PersistentDisplaySnapshot?)? = nil
    ) {
        self.constantFPS = initialConstantFPS
        self.muteHostAudio = initialMuteHostAudio
        self.hostAudioMuter = HostOutputMuteGuard(muter: audioMuter)
        self.transport = HostTransport(
            identityStore: identityStore,
            trustedPeerStore: trustedPeerStore,
            pairingCodeStore: pairingCodeStore,
            encryptTransportProvider: encryptTransportProvider
        )
        self.persistentDisplayProvider = persistentDisplayProvider
    }

    func revokePeer(peerID: String) {
        transport.revokePeer(peerID: peerID)
    }

    static func shouldResizeFallbackDisplay(usingPersistentDisplay: Bool, fallbackActive: Bool) -> Bool {
        !usingPersistentDisplay && fallbackActive
    }

    enum ReloadAction: Equatable {
        case reload
        case stop
    }

    static func reloadAction(encoderDesired: Bool) -> ReloadAction {
        encoderDesired ? .reload : .stop
    }

    static func shouldRunCapture(encoderDesired: Bool, allClientsPaused: Bool) -> Bool {
        encoderDesired && !allClientsPaused
    }

    static let maxStreamRecoveryAttempts = 5

    /// 采集中断后的指数退避等待时间（500ms, 1s, 2s, 4s, 8s）；超出重试上限或非正次数返回 nil。
    static func streamRecoveryDelayNanoseconds(
        attempt: Int,
        maxAttempts: Int = maxStreamRecoveryAttempts
    ) -> UInt64? {
        guard attempt >= 1, maxAttempts >= 1, attempt <= maxAttempts else { return nil }
        let shift = attempt - 1
        guard shift < 36 else { return nil }
        return 500_000_000 << shift
    }

    private var encoderGeneration: UInt64 = 0
    private var streamRecoveryAttempt = 0

    func start() async throws {
        MRDLog.log("host: start() (on-demand standby)")
        // 1. 先检查屏幕录制权限，但不急着拉起采集流（无主控端连接时保持零采集/零编码）
        try await CaptureEncoder.preflightPermission()

        clipboard.onLocalChange = { [weak self] message in
            self?.transport.broadcastControl(message)
        }
        cursorShape.onShapeChange = { [weak self] message in
            self?.transport.broadcastControl(message)
        }
        injector.onCopyShortcut = { [weak self] in
            self?.clipboard.triggerImmediateCheck(afterDelay: 0.08)
            self?.clipboard.triggerImmediateCheck(afterDelay: 0.22)
        }

        transport.onControl = { [weak self] message in
            guard let self else { return }
            let n = (self.receivedCounts[message.type] ?? 0) + 1
            self.receivedCounts[message.type] = n
            if n <= 3 {
                let trusted = AXIsProcessTrusted()
                MRDLog.log("host: recv \(message.type) #\(n) keyCode=\(message.keyCode.map(String.init) ?? "-") trusted=\(trusted)")
                if n == 1 {
                    NSLog("[MRD] host recv %@ trusted=%d", message.type, trusted ? 1 : 0)
                }
            }
            switch message.type {
            case Msg.keyframe:
                // 运行期恢复只请求最新 IDR，不重发旧缓存关键帧（避免与后续 P 帧参考链错配触发 -12909）
                self.encoder.requestKeyframe()
            case Msg.clientInfo:
                self.handleClientInfo(message)
            case Msg.streamTuning:
                self.handleStreamTuning(constantFPS: message.constantFPS)
            case Msg.clipboard:
                self.clipboard.applyRemote(message)
            default:
                self.injector.handle(message)
            }
        }
        transport.onNeedKeyframe = { [weak self] peerID in
            // 新观众入场：仅向该新对端补发缓存 IDR（避免污染其他在线对端的 P 帧参考链），
            // 同时立即向编码器请求最新 IDR。
            self?.sendCachedKeyframe(to: peerID)
        }
        transport.onPeersChanged = { [weak self] count, allBridge, preset in
            self?.onPeers?(count)
            self?.handlePeerCountChanged(count, allPeersUseBridge: allBridge, linkPreset: preset)
        }
        transport.onAllClientsPausedChanged = { [weak self] allPaused in
            self?.handleAllClientsPausedChanged(allPaused)
        }
        transport.onAudioPeersChanged = { [weak self] hasRemoteAudioPeer in
            self?.handleAudioPeersChanged(hasRemoteAudioPeer)
        }
        transport.onAllControlsDropped = { [weak self] in
            self?.injector.releaseAll()
        }
        transport.onError = { [weak self] message in
            self?.onError?(message)
        }
        transport.onPairingApprovalRequest = { [weak self] request in
            self?.onPairingApprovalRequest?(request)
        }
        transport.onPairingApprovalCancelled = { [weak self] id in
            self?.onPairingApprovalCancelled?(id)
        }
        transport.onTrustedPeersChanged = { [weak self] in
            self?.onTrustedPeersChanged?()
        }
        transport.onReady = { [weak self] name, _ in
            guard let self else { return }
            self.transportReady = true
            if self.encoder.running {
                self.publishRunningStatus()
            } else {
                self.publishStandbyStatus()
            }
            _ = name
        }
        transport.fileDropPointMapper = { [weak self] nx, ny in
            self?.injector.mapNormalizedPoint(x: nx, y: ny) ?? .zero
        }

        encoder.onFrame = { [weak self] frame in
            self?.dispatch(frame)
        }
        encoder.onAudioChunk = { [weak self] chunk in
            self?.transport.sendAudioChunk(chunk)
        }
        encoder.onError = { [weak self] message in
            self?.onError?(message)
        }
        encoder.onStreamInterrupted = { [weak self] message, recoverable in
            guard let self else { return }
            self.captureStateQueue.async {
                self.handleStreamInterruptedOnStateQueue(message: message, recoverable: recoverable)
            }
        }

        do {
            try transport.start()
            MRDLog.log("host: transport started (standby)")
        } catch {
            MRDLog.log("host: transport.start failed \(error)")
            throw error
        }

        DispatchQueue.main.async { [weak self] in
            self?.injector.requestAccessibility()
        }

        publishStandbyStatus()
    }

    private func handlePeerCountChanged(_ count: Int, allPeersUseBridge: Bool, linkPreset newPreset: LinkPreset) {
        captureStateQueue.async { [weak self] in
            guard let self else { return }
            self.lastPeerCount = count
            self.lastAllPeersUseBridge = allPeersUseBridge
            let oldPreset = self.linkPreset
            let resolvedPreset: LinkPreset = count > 0 ? newPreset : .local
            let presetChanged = resolvedPreset != oldPreset
            self.linkPreset = resolvedPreset
            if presetChanged {
                MRDLog.log("host: 链路预设 \(oldPreset.title) → \(resolvedPreset.title) (peers=\(count))")
            }
            let hostHasBridge = NetworkInterfaces.availableIPv4().contains(where: { $0.isBridge })
            let bridgeReady = count > 0 ? allPeersUseBridge : hostHasBridge
            self.onBridgeRouteReadyChanged?(bridgeReady)

            let nextEffective = Self.resolvedCodec(
                preferred: self.preferredCodec,
                hasActivePeers: count > 0,
                allPeersUseBridge: allPeersUseBridge,
                hostHasBridgeInterface: hostHasBridge
            )
            let codecChanged = nextEffective != self.effectiveCodec
            if codecChanged {
                self.effectiveCodec = nextEffective
                MRDLog.log("host: 链路变化，生效编码调整为 \(nextEffective.title)（偏好 \(self.preferredCodec.title), peers=\(count), allBridge=\(allPeersUseBridge)）")
            }

            if count > 0 {
                self.idleStopWorkItem?.cancel()
                self.idleStopWorkItem = nil
                self.encoderDesired = true
                self.clipboard.start()
                self.cursorShape.start()
                self.startHostStatsTimerOnStateQueue()
                if codecChanged && (self.encoder.running || self.encoderTask != nil) {
                    let prefix = nextEffective == self.preferredCodec
                        ? "已恢复 \(nextEffective.title)"
                        : "非网桥已自动保护切换 \(nextEffective.title)"
                    self.scheduleEncoderReloadOnStateQueue(statusPrefix: prefix, delayNs: 0)
                } else if presetChanged && (self.encoder.running || self.encoderTask != nil) {
                    if oldPreset.maxFPS != resolvedPreset.maxFPS {
                        // 帧率上限变了（如 local↔wifi、wifi↔wan）：走热重建，build 时会读新 preset
                        self.reconfigureOrReloadOnStateQueue(statusPrefix: "链路切换 → \(resolvedPreset.title)",
                                                             fallbackDelayNs: 50_000_000)
                    } else if self.encoder.running && self.encoderTask == nil {
                        // 仅码率/GOP/突发变化（如 thunderbolt↔local）：现有会话上运行期应用，不重建
                        if self.encoder.applyLinkPreset(resolvedPreset) {
                            self.publishRunningStatus()
                            MRDLog.log("host: 链路切换 → \(resolvedPreset.title)（运行期应用码率 \(self.encoder.bitrate / 1_000_000)Mbps）")
                        }
                    } else if self.encoder.running {
                        // 正在热重建中：那次重建快照的是旧 preset，重排一次让新 preset 生效
                        self.reconfigureOrReloadOnStateQueue(statusPrefix: "链路切换 → \(resolvedPreset.title)",
                                                             fallbackDelayNs: 50_000_000)
                    }
                    // 还在启动中（encoderTask != nil 且 running == false）：start 路径快照会读到新值
                } else {
                    self.startCaptureIfNeededOnStateQueue()
                }
            } else {
                self.encoderDesired = false
                self.allClientsPaused = false
                self.stopHostStatsTimerOnStateQueue()
                self.idleStopWorkItem?.cancel()
                // 留 1.5s 宽限，避免主控端快速重连或探测切换时频繁重建 SCStream
                let item = DispatchWorkItem { [weak self] in
                    guard let self, !self.encoderDesired else { return }
                    self.clipboard.stop()
                    self.cursorShape.stop()
                    self.stopCaptureNowOnStateQueue()
                }
                self.idleStopWorkItem = item
                self.captureStateQueue.asyncAfter(deadline: .now() + 1.5, execute: item)
            }
        }
    }

    private func handleAllClientsPausedChanged(_ paused: Bool) {
        captureStateQueue.async { [weak self] in
            guard let self, self.allClientsPaused != paused else { return }
            self.allClientsPaused = paused
            if paused {
                MRDLog.log("host: 所有主控端窗口已隐藏/最小化，暂停采集编码以省电")
                self.pauseCaptureForBackgroundClientsOnStateQueue()
            } else {
                MRDLog.log("host: 主控端窗口恢复可见，立即恢复采集编码")
                self.startCaptureIfNeededOnStateQueue()
                self.encoder.requestKeyframe()
            }
        }
    }

    private func startCaptureIfNeededOnStateQueue() {
        guard Self.shouldRunCapture(encoderDesired: encoderDesired, allClientsPaused: allClientsPaused),
              !encoder.running,
              encoderTask == nil else { return }
        scheduleEncoderReloadOnStateQueue(statusPrefix: nil, delayNs: 0)
    }

    private func pauseCaptureForBackgroundClientsOnStateQueue() {
        encoderGeneration &+= 1
        encoderTask?.cancel()
        encoderTask = nil
        streamRecoveryAttempt = 0
        stopHostStatsTimerOnStateQueue()
        if encoder.running {
            encoder.stop()
            proResFrameCounter = 0
        }
        publishPausedStatus()
    }

    private func stopCaptureNowOnStateQueue() {
        guard !encoderDesired else { return }
        encoderGeneration &+= 1
        encoderTask?.cancel()
        encoderTask = nil
        streamRecoveryAttempt = 0
        stopHostStatsTimerOnStateQueue()
        if encoder.running {
            encoder.stop()
            proResFrameCounter = 0
            MRDLog.log("host: encoder stopped (idle, 0 peers)")
        }
        usingPersistentDisplay = false
        virtualDisplay.teardown()
        injector.setTargetDisplayID(0)
        hostAudioMuter.releaseMute()
        publishStandbyStatus()
    }

    private func scheduleEncoderReloadOnStateQueue(statusPrefix: String?, delayNs: UInt64) {
        encoderGeneration &+= 1
        let gen = encoderGeneration
        encoderTask?.cancel()
        encoderTask = nil

        if encoder.running {
            encoder.stop()
            proResFrameCounter = 0
        }

        guard Self.reloadAction(encoderDesired: encoderDesired) == .reload else {
            usingPersistentDisplay = false
            virtualDisplay.teardown()
            injector.setTargetDisplayID(0)
            publishStandbyStatus()
            return
        }
        guard Self.shouldRunCapture(encoderDesired: encoderDesired, allClientsPaused: allClientsPaused) else {
            publishPausedStatus()
            return
        }

        let currentProfile = profile
        let currentCodec = effectiveCodec

        encoderTask = Task { [weak self] in
            guard let self else { return }
            do {
                if delayNs > 0 {
                    try await Task.sleep(nanoseconds: delayNs)
                }
                try Task.checkCancellation()
                try await self.startEncoderWithVirtualFallback(profile: currentProfile,
                                                               codec: currentCodec,
                                                               generation: gen)
                try Task.checkCancellation()

                self.captureStateQueue.async {
                    guard self.encoderGeneration == gen, self.encoderDesired else {
                        if self.encoderGeneration != gen && self.encoder.running {
                            self.encoder.stop()
                        } else if !self.encoderDesired {
                            self.encoderTask = nil
                            self.stopCaptureNowOnStateQueue()
                        }
                        return
                    }
                    self.encoderTask = nil
                    self.streamRecoveryAttempt = 0
                    self.injector.setTargetDisplayID(self.encoder.activeDisplayID)
                    if let pending = self.pendingClientInfo {
                        self.applyClientInfoIfNeeded(pending)
                    }
                    self.publishRunningStatus()
                    self.startHostStatsTimerOnStateQueue()
                    self.encoder.requestKeyframe()
                    if let statusPrefix {
                        MRDLog.log("host: \(statusPrefix) -> \(self.encoder.captureDescription) [\(currentCodec.title)]")
                    } else {
                        MRDLog.log("host: encoder started on demand \(self.encoder.captureDescription)")
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                MRDLog.log("host: encoder reload failed \(error)")
                self.captureStateQueue.async {
                    guard self.encoderGeneration == gen else { return }
                    self.encoderTask = nil
                    self.usingPersistentDisplay = false
                    self.virtualDisplay.teardown()
                    self.injector.setTargetDisplayID(0)
                    guard self.encoderDesired else { return }
                    let baseMessage = statusPrefix.map { "\($0)失败：\(error.localizedDescription)" }
                        ?? error.localizedDescription
                    if CaptureEncoder.isRecoverableStreamError(error) {
                        self.attemptStreamRecoveryOnStateQueue(failureMessage: baseMessage)
                    } else {
                        self.resetCaptureStateAfterFatalErrorOnStateQueue()
                        self.onError?(baseMessage)
                    }
                }
            }
        }
    }

    private func handleStreamInterruptedOnStateQueue(message: String, recoverable: Bool) {
        guard encoderDesired else {
            MRDLog.log("host: 忽略空闲状态下的采集中断：\(message)")
            return
        }
        guard recoverable else {
            MRDLog.log("host: 遇到不可恢复的采集中断，停止采集：\(message)")
            resetCaptureStateAfterFatalErrorOnStateQueue()
            onError?(message)
            return
        }
        attemptStreamRecoveryOnStateQueue(failureMessage: message)
    }

    private func attemptStreamRecoveryOnStateQueue(failureMessage: String) {
        streamRecoveryAttempt += 1
        if let delayNs = Self.streamRecoveryDelayNanoseconds(attempt: streamRecoveryAttempt) {
            let attempt = streamRecoveryAttempt
            let maxAttempts = Self.maxStreamRecoveryAttempts
            MRDLog.log("host: \(failureMessage)，将在 \(delayNs / 1_000_000)ms 后自动恢复（第 \(attempt)/\(maxAttempts) 次）")
            onStatus?("采集中断，正在自动恢复（第 \(attempt)/\(maxAttempts) 次）…")
            scheduleEncoderReloadOnStateQueue(statusPrefix: "自动恢复采集", delayNs: delayNs)
        } else {
            MRDLog.log("host: \(failureMessage)（自动恢复已重试 \(Self.maxStreamRecoveryAttempts) 次仍失败）")
            resetCaptureStateAfterFatalErrorOnStateQueue()
            onError?("\(failureMessage)（自动恢复已重试 \(Self.maxStreamRecoveryAttempts) 次仍失败）")
        }
    }

    private func resetCaptureStateAfterFatalErrorOnStateQueue() {
        encoderGeneration &+= 1
        encoderTask?.cancel()
        encoderTask = nil
        streamRecoveryAttempt = 0
        stopHostStatsTimerOnStateQueue()
        if encoder.running {
            encoder.stop()
        }
        proResFrameCounter = 0
        usingPersistentDisplay = false
        virtualDisplay.teardown()
        injector.setTargetDisplayID(0)
        hostAudioMuter.releaseMute()
    }

    private func startEncoderWithVirtualFallback(
        profile: CaptureProfile,
        codec: CodecPreset,
        generation: UInt64
    ) async throws {
        var fpsOverride: Int?
        var wideGamutSnapshot = false
        var linkPresetSnapshot: LinkPreset = .local
        let initialPlan: (
            displayID: CGDirectDisplayID?,
            targetFPS: Double?,
            persistent: Bool,
            constantFPS: Bool
        )? = captureStateQueue.sync {
            guard encoderGeneration == generation, encoderDesired else {
                return nil
            }
            // 目标帧率覆盖和 displayID 一样只在 stateQueue 上读，避免跨线程裸读
            fpsOverride = targetFPSOverride
            linkPresetSnapshot = linkPreset
            // P3 只对 4:4:4 档生效（见 CodecPreset.supportsWideGamut）
            wideGamutSnapshot = wideGamut && codec.supportsWideGamut
            if let persistent = persistentDisplayProvider?(), persistent.displayID != 0 {
                usingPersistentDisplay = true
                virtualDisplay.teardown()
                return (persistent.displayID, persistent.refreshRate, true, constantFPS)
            }
            usingPersistentDisplay = false
            return (virtualDisplay.isActive ? virtualDisplay.displayID : nil, nil, false, constantFPS)
        }

        guard let initialPlan else {
            throw CancellationError()
        }
        try Task.checkCancellation()

        do {
            try await encoder.start(profile: profile,
                                    codec: codec,
                                    preferredDisplayID: initialPlan.displayID,
                                    targetFPS: fpsOverride.map(Double.init) ?? initialPlan.targetFPS,
                                    constantFPS: initialPlan.constantFPS,
                                    wideGamut: wideGamutSnapshot,
                                    linkPreset: linkPresetSnapshot)
        } catch RDError.noDisplay where !initialPlan.persistent {
            try Task.checkCancellation()
            MRDLog.log("host: 未检测到物理/外部虚拟显示器，启用内置 CGVirtualDisplay 兜底")
            let fallbackID: CGDirectDisplayID? = captureStateQueue.sync {
                guard encoderGeneration == generation, encoderDesired else { return nil }
                return virtualDisplay.ensureDisplay(width: 3840, height: 2160, refreshRate: 60, hiDPI: true)
            }
            guard let id = fallbackID else {
                throw RDError.noDisplay
            }
            try await Task.sleep(nanoseconds: 250_000_000)
            try Task.checkCancellation()
            try await encoder.start(profile: profile,
                                    codec: codec,
                                    preferredDisplayID: id,
                                    constantFPS: initialPlan.constantFPS,
                                    wideGamut: wideGamutSnapshot,
                                    linkPreset: linkPresetSnapshot)
        }
    }

    private func publishStandbyStatus() {
        let prefix = transportReady ? "待机中（0 台连接 · 空闲零采集）" : "正在启动监听…"
        let codecDesc = effectiveCodec != preferredCodec
            ? "\(effectiveCodec.title)（无网桥，已保护暂停 \(preferredCodec.title)）"
            : effectiveCodec.title
        onStatus?("\(prefix) · \(profile.title) · \(codecDesc)\n\(transport.endpointSummary())")
    }

    private func publishPausedStatus() {
        onStatus?("已暂停推流（主控端窗口在后台 · 零采集）\n\(transport.endpointSummary())")
    }

    private func publishRunningStatus() {
        let vtag = usingPersistentDisplay ? " · 常驻虚拟屏" : (virtualDisplay.isActive ? " · 内置虚拟屏" : "")
        let rateText = effectiveCodec.isProRes ? "帧内" : "\(encoder.bitrate / 1_000_000)Mbps"
        let fpsText = Int(encoder.effectiveFPS.rounded())
        let codecDesc = effectiveCodec != preferredCodec
            ? "\(effectiveCodec.title)（非网桥已自动保护）"
            : effectiveCodec.title
        // 广色域是「档位」的一部分，直接写进状态行让用户一眼看到当前推的是 P3 还是 709
        let gamutText: String
        if wideGamut && effectiveCodec.supportsWideGamut {
            gamutText = " · P3"
        } else if wideGamut {
            gamutText = " · P3 已开启但当前档位不生效（仅 4:4:4 / ProRes 4444）"
        } else {
            gamutText = ""
        }
        let linkText = linkPreset != .local ? " · \(linkPreset.title)档" : ""
        onStatus?("推流中 \(encoder.captureDescription) @ \(fpsText)fps · "
                  + "\(codecDesc)\(gamutText) · \(rateText)\(vtag)\(linkText)\n\(transport.endpointSummary())")
    }

    private func handleClientInfo(_ message: ControlMessage) {
        captureStateQueue.async { [weak self] in
            guard let self else { return }
            self.pendingClientInfo = message
            let tuningChanged = self.applyStreamTuningOnStateQueue(constantFPS: message.constantFPS)
            if !tuningChanged {
                self.applyClientInfoIfNeeded(message)
            }
            self.cursorShape.emitCurrentSnapshot()
        }
    }

    func setConstantFPS(_ enabled: Bool) {
        handleStreamTuning(constantFPS: enabled)
    }

    func setMuteHostAudio(_ enabled: Bool) {
        captureStateQueue.async { [weak self] in
            guard let self, self.muteHostAudio != enabled else { return }
            self.muteHostAudio = enabled
            self.syncHostAudioMuteOnStateQueue()
        }
    }

    private func handleAudioPeersChanged(_ hasRemote: Bool) {
        encoder.setAudioExtractionEnabled(hasRemote)
        captureStateQueue.async { [weak self] in
            guard let self, self.hasRemoteAudioPeer != hasRemote else { return }
            self.hasRemoteAudioPeer = hasRemote
            self.syncHostAudioMuteOnStateQueue()
        }
    }

    private func syncHostAudioMuteOnStateQueue() {
        if muteHostAudio && hasRemoteAudioPeer {
            hostAudioMuter.acquireMute()
        } else {
            hostAudioMuter.releaseMute()
        }
    }

    /// 广色域（Display P3）开关：只热重启采集/编码，网络不动。
    /// 编码器会同时改 SCK 输出缓冲色彩空间、VT 标签与 config 包上的 `wideGamutFlag`；
    /// 主控端收到新 config 包后重建格式描述，所以两端必须一起切换。
    func setWideGamut(_ enabled: Bool) {
        captureStateQueue.async { [weak self] in
            guard let self, self.wideGamut != enabled else { return }
            self.wideGamut = enabled
            guard Self.reloadAction(encoderDesired: self.encoderDesired) == .reload else { return }
            self.reconfigureOrReloadOnStateQueue(
                statusPrefix: enabled ? "已切换到广色域 (P3)" : "已切回 sRGB",
                fallbackDelayNs: 50_000_000
            )
        }
    }

    /// 目标帧率覆盖：nil = 自动跟随屏幕刷新率。热更新采集/编码，网络不动。
    func setTargetFPSOverride(_ fps: Int?) {
        captureStateQueue.async { [weak self] in
            guard let self, self.targetFPSOverride != fps else { return }
            self.targetFPSOverride = fps
            guard Self.reloadAction(encoderDesired: self.encoderDesired) == .reload else { return }
            let label = fps.map { "目标帧率 → \($0)Hz" } ?? "目标帧率 → 跟随屏幕"
            self.reconfigureOrReloadOnStateQueue(statusPrefix: label, fallbackDelayNs: 50_000_000)
        }
    }

    // MARK: - 采集/编码遥测上报

    /// 采集 FPS = 两个采样点之间编码回调的增量 / 实际耗时。
    /// 用差分而不是「窗口内计数 / 固定 0.5s」是因为定时器本身会被主线程/编码重载推迟。
    static func captureFPS(previousEncodedTotal: UInt64,
                           currentEncodedTotal: UInt64,
                           elapsedSeconds: Double) -> Double {
        guard elapsedSeconds > 0, currentEncodedTotal >= previousEncodedTotal else { return 0 }
        return Double(currentEncodedTotal - previousEncodedTotal) / elapsedSeconds
    }

    /// 只有当「需要编码 + 未全员暂停 + 至少一个对端」时才跑遥测定时器
    private func startHostStatsTimerOnStateQueue() {
        guard Self.shouldRunCapture(encoderDesired: encoderDesired, allClientsPaused: allClientsPaused),
              lastPeerCount > 0 else {
            stopHostStatsTimerOnStateQueue()
            return
        }
        guard hostStatsTimer == nil else { return }
        lastHostStatsSample = nil
        let timer = DispatchSource.makeTimerSource(queue: captureStateQueue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            self?.emitHostStatsOnStateQueue()
        }
        timer.resume()
        hostStatsTimer = timer
    }

    private func stopHostStatsTimerOnStateQueue() {
        hostStatsTimer?.cancel()
        hostStatsTimer = nil
        lastHostStatsSample = nil
        resourceSampler.reset()
    }

    private func emitHostStatsOnStateQueue() {
        guard encoderDesired, lastPeerCount > 0, encoder.running else {
            stopHostStatsTimerOnStateQueue()
            return
        }
        let telemetry = encoder.telemetry()
        let nowNanos = DispatchTime.now().uptimeNanoseconds
        var measuredFPS: Double = 0
        if let previous = lastHostStatsSample {
            measuredFPS = Self.captureFPS(previousEncodedTotal: previous.encodedTotal,
                                          currentEncodedTotal: telemetry.encodedTotal,
                                          elapsedSeconds: Double(nowNanos - previous.atNanos) / 1_000_000_000)
        }
        lastHostStatsSample = (telemetry.encodedTotal, nowNanos)

        let resources = resourceSampler.sample()
        var message = ControlMessage(type: Msg.hostStats)
        message.pendingFrames = telemetry.pending
        message.inFlightFrames = telemetry.inFlight
        message.backpressureDrops = Int64(min(telemetry.droppedTotal, UInt64(Int64.max)))
        message.captureFPS = measuredFPS
        message.hostCPUPercent = resources.cpuPercent
        message.hostMemoryMB = resources.memoryMB
        // 一条广播即可：broadcastControl 会按每条 link 的会话密钥分别加密
        transport.broadcastControl(message)
    }

    private func handleStreamTuning(constantFPS: Bool?) {
        captureStateQueue.async { [weak self] in
            _ = self?.applyStreamTuningOnStateQueue(constantFPS: constantFPS)
        }
    }

    @discardableResult
    private func applyStreamTuningOnStateQueue(constantFPS: Bool?) -> Bool {
        guard Self.hasTuningChanged(
            currentConstantFPS: self.constantFPS,
            incomingConstantFPS: constantFPS
        ), let constantFPS else {
            return false
        }
        self.constantFPS = constantFPS
        MRDLog.log("host: stream tuning -> constantFPS=\(self.constantFPS)")
        if Self.shouldRunCapture(encoderDesired: encoderDesired, allClientsPaused: allClientsPaused) {
            reconfigureOrReloadOnStateQueue(statusPrefix: "已切换推流帧率模式", fallbackDelayNs: 50_000_000)
        }
        return true
    }

    /// 优先用 `SCStream.updateConfiguration` 无黑屏热更新采集/编码配置；
    /// 仅当编码器尚未就绪或热更新失败时才回退到整条采集流重建。
    private func reconfigureOrReloadOnStateQueue(statusPrefix: String, fallbackDelayNs: UInt64) {
        let persistent = persistentDisplayProvider?()
        let expectedDisplayID: CGDirectDisplayID
        let targetFPS: Double?
        if let persistent, persistent.displayID != 0 {
            expectedDisplayID = persistent.displayID
            targetFPS = targetFPSOverride.map(Double.init) ?? persistent.refreshRate
        } else if virtualDisplay.isActive {
            expectedDisplayID = virtualDisplay.displayID
            targetFPS = targetFPSOverride.map(Double.init)
        } else {
            expectedDisplayID = encoder.activeDisplayID
            targetFPS = targetFPSOverride.map(Double.init)
        }

        guard encoderTask == nil,
              Self.shouldRunCapture(encoderDesired: encoderDesired, allClientsPaused: allClientsPaused),
              expectedDisplayID != 0,
              encoder.canHotReconfigure(displayID: expectedDisplayID) else {
            scheduleEncoderReloadOnStateQueue(statusPrefix: statusPrefix, delayNs: fallbackDelayNs)
            return
        }

        encoderGeneration &+= 1
        let gen = encoderGeneration
        let currentProfile = profile
        let currentCodec = effectiveCodec
        let currentConstantFPS = constantFPS
        let currentWideGamut = wideGamut && currentCodec.supportsWideGamut
        let currentLinkPreset = linkPreset

        encoderTask = Task { [weak self] in
            guard let self else { return }
            do {
                let reconfigured = try await self.encoder.reconfigure(
                    profile: currentProfile,
                    codec: currentCodec,
                    targetFPS: targetFPS,
                    constantFPS: currentConstantFPS,
                    wideGamut: currentWideGamut,
                    linkPreset: currentLinkPreset
                )
                try Task.checkCancellation()
                self.captureStateQueue.async {
                    guard self.encoderGeneration == gen else { return }
                    self.encoderTask = nil
                    guard self.encoderDesired else {
                        self.stopCaptureNowOnStateQueue()
                        return
                    }
                    guard !self.allClientsPaused else {
                        self.pauseCaptureForBackgroundClientsOnStateQueue()
                        return
                    }
                    if reconfigured {
                        self.streamRecoveryAttempt = 0
                        self.proResFrameCounter = 0
                        self.publishRunningStatus()
                        self.startHostStatsTimerOnStateQueue()
                        self.encoder.requestKeyframe()
                        MRDLog.log("host: \(statusPrefix) (无黑屏热更新) -> \(self.encoder.captureDescription) [\(currentCodec.title)]")
                    } else {
                        self.scheduleEncoderReloadOnStateQueue(statusPrefix: statusPrefix, delayNs: fallbackDelayNs)
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                MRDLog.log("host: hot reconfigure failed (\(error.localizedDescription)), falling back to full reload")
                self.captureStateQueue.async {
                    guard self.encoderGeneration == gen else { return }
                    self.encoderTask = nil
                    guard self.encoderDesired else { return }
                    self.scheduleEncoderReloadOnStateQueue(statusPrefix: statusPrefix, delayNs: fallbackDelayNs)
                }
            }
        }
    }

    private func applyClientInfoIfNeeded(_ message: ControlMessage) {
        guard encoder.running,
              Self.shouldResizeFallbackDisplay(usingPersistentDisplay: usingPersistentDisplay,
                                               fallbackActive: virtualDisplay.isActive),
              let w = message.pixelWidth, let h = message.pixelHeight,
              w >= 1280, h >= 720 else { return }
        let hiDPI = (message.scale ?? 2.0) >= 1.5
        guard virtualDisplay.updateMode(width: w, height: h, refreshRate: 60, hiDPI: hiDPI) else { return }
        scheduleEncoderReloadOnStateQueue(statusPrefix: "已按主控端匹配虚拟屏", delayNs: 150_000_000)
    }

    /// 常驻虚拟屏分辨率/刷新率或开关在菜单切换后，热重启当前采集管线
    func refreshCaptureForDisplayChange() {
        captureStateQueue.async { [weak self] in
            guard let self, Self.reloadAction(encoderDesired: self.encoderDesired) == .reload else { return }
            self.scheduleEncoderReloadOnStateQueue(statusPrefix: "已同步虚拟屏配置", delayNs: 150_000_000)
        }
    }

    /// 切换分辨率档位：优先无黑屏热更新采集流，网络保持不动
    func switchProfile(_ newProfile: CaptureProfile) {
        captureStateQueue.async { [weak self] in
            guard let self, self.profile != newProfile else { return }
            self.profile = newProfile
            if Self.shouldRunCapture(encoderDesired: self.encoderDesired, allClientsPaused: self.allClientsPaused) {
                self.reconfigureOrReloadOnStateQueue(statusPrefix: "已切换到 \(newProfile.title)", fallbackDelayNs: 150_000_000)
            } else if !self.encoderDesired {
                self.publishStandbyStatus()
            }
        }
    }

    /// 切换编码画质模式：优先热更新编码器，必要时重启采集流，网络保持不动，主控端收到新配置后自动切换解码器
    func switchCodec(_ newCodec: CodecPreset) {
        captureStateQueue.async { [weak self] in
            guard let self, self.preferredCodec != newCodec else { return }
            self.preferredCodec = newCodec
            let hostHasBridge = NetworkInterfaces.availableIPv4().contains(where: { $0.isBridge })
            let nextEffective = Self.resolvedCodec(
                preferred: newCodec,
                hasActivePeers: self.lastPeerCount > 0,
                allPeersUseBridge: self.lastAllPeersUseBridge,
                hostHasBridgeInterface: hostHasBridge
            )
            self.effectiveCodec = nextEffective
            if Self.shouldRunCapture(encoderDesired: self.encoderDesired, allClientsPaused: self.allClientsPaused) {
                self.reconfigureOrReloadOnStateQueue(statusPrefix: "已切换到 \(nextEffective.title)", fallbackDelayNs: 150_000_000)
            } else if !self.encoderDesired {
                self.publishStandbyStatus()
            }
        }
    }

    func stop() {
        captureStateQueue.sync {
            idleStopWorkItem?.cancel()
            idleStopWorkItem = nil
            encoderDesired = false
            allClientsPaused = false
            encoderGeneration &+= 1
            encoderTask?.cancel()
            encoderTask = nil
            streamRecoveryAttempt = 0
            usingPersistentDisplay = false
            hasRemoteAudioPeer = false
            stopHostStatsTimerOnStateQueue()
        }
        hostAudioMuter.releaseMute()
        clipboard.stop()
        cursorShape.stop()
        transport.stop()
        encoder.stop()
        encoder.setAudioExtractionEnabled(false)
        encoder.onFrame = nil
        encoder.onStreamInterrupted = nil
        virtualDisplay.teardown()
        injector.setTargetDisplayID(0)
    }

    /// 屏幕内容是静态时 ScreenCaptureKit 不会产生新帧，
    /// 此时新接入的主控端只能等到「下一次画面变化」才能出图。
    /// 所以缓存最近一个 IDR，仅向新接入的 peerID 补发（同时要求编码器出一个新的最新 IDR）。
    private func sendCachedKeyframe(to peerID: UUID) {
        if let cached = encoder.cachedKeyframe {
            let now = DispatchTime.now().uptimeNanoseconds / 1000
            let refreshed = EncodedFrame(blockBuffer: cached.blockBuffer,
                                         byteLength: cached.byteLength,
                                         isKeyframe: true,
                                         isProRes: cached.isProRes,
                                         codecFourCC: cached.codecFourCC,
                                         width: cached.width,
                                         height: cached.height,
                                         parameterSets: cached.parameterSets,
                                         timestampMicros: now,
                                         encodeMicros: cached.encodeMicros)
            sendEncodedFrame(refreshed, includeProResConfig: cached.isProRes, targetPeerID: peerID)
        }
        encoder.requestKeyframe()
    }

    private func dispatch(_ frame: EncodedFrame) {
        var includeProRes = false
        if frame.isProRes {
            let n = proResFrameCounter
            proResFrameCounter = n + 1
            includeProRes = (n % 60 == 0)
        }
        sendEncodedFrame(frame, includeProResConfig: includeProRes, targetPeerID: nil)
    }

    private func sendEncodedFrame(_ frame: EncodedFrame, includeProResConfig: Bool, targetPeerID: UUID?) {
        var configPayload: Data?
        var configFlags: UInt8 = 0
        if frame.isProRes, includeProResConfig {
            configPayload = VideoPacketizer.proResConfigPayload(
                width: frame.width,
                height: frame.height,
                codecType: frame.codecFourCC
            )
            configFlags = 0b0000_0010
        } else if !frame.isProRes, let sets = frame.parameterSets {
            configPayload = VideoPacketizer.configPayload(parameterSets: sets)
        }
        // 色彩只随 config 包下发（HEVC 参数集包 / ProRes 配置包）：主控端据此构造带色彩标签的格式描述。
        // 关闭时保持 flags 原样（709 是默认语义），老主控端不认识该位也照旧工作。
        if configPayload != nil, wideGamut, effectiveCodec.supportsWideGamut {
            configFlags |= PacketHeader.wideGamutFlag
        }
        transport.sendVideoFrame(frame,
                                 configPayload: configPayload,
                                 configFlags: configFlags,
                                 targetPeerID: targetPeerID) { [weak self] in
            self?.encoder.requestKeyframe()
        }
    }
}

// MARK: - 被控端网络层

final class HostTransport: @unchecked Sendable {

    var onControl: ((ControlMessage) -> Void)?
    var onNeedKeyframe: ((UUID) -> Void)?
    var onPeersChanged: ((Int, Bool, LinkPreset) -> Void)?
    var onAllClientsPausedChanged: ((Bool) -> Void)?
    var onAudioPeersChanged: ((Bool) -> Void)?
    var onAllControlsDropped: (() -> Void)?
    var onError: ((String) -> Void)?
    var onReady: ((String, String) -> Void)?
    var onPairingApprovalRequest: ((PairingApprovalRequest) -> Void)?
    var onPairingApprovalCancelled: ((UUID) -> Void)?
    var onTrustedPeersChanged: (() -> Void)?
    var fileDropPointMapper: ((Double, Double) -> CGPoint)?

    let hostName = Host.current().localizedName ?? "Mac"
    private(set) var localIPv4 = HostTransport.primaryIPv4() ?? "127.0.0.1"
    private let identityStore: DeviceIdentityStoring
    private let trustedPeerStore: TrustedPeerStoring
    private let pairingCodeStore: PairingCodeStoring
    private let encryptTransportProvider: @Sendable () -> Bool

    init(
        identityStore: DeviceIdentityStoring = FileDeviceIdentityStore(),
        trustedPeerStore: TrustedPeerStoring = FileTrustedPeerStore(),
        pairingCodeStore: PairingCodeStoring = FilePairingCodeStore(),
        encryptTransportProvider: @escaping @Sendable () -> Bool = { false }
    ) {
        self.identityStore = identityStore
        self.trustedPeerStore = trustedPeerStore
        self.pairingCodeStore = pairingCodeStore
        self.encryptTransportProvider = encryptTransportProvider
    }

    static func isBridgeConnection(localIP: String?, interfaceName: String?, bridgeIPs: Set<String>) -> Bool {
        if let interfaceName, interfaceName.hasPrefix("bridge") {
            return true
        }
        if let localIP, !localIP.isEmpty, bridgeIPs.contains(localIP) {
            return true
        }
        return false
    }

    struct VideoPeerDispatchState: Equatable {
        var frameID: UInt32 = 0
        var inflightFrames: Int = 0
        var awaitingKeyframe: Bool = false
    }

    enum VideoPeerDecision: Equatable {
        case send(frameID: UInt32)
        case dropAndRequestKeyframe
        case skip
    }

    static func evaluateVideoDispatch(
        state: inout VideoPeerDispatchState,
        isKeyframe: Bool,
        isTargetedCachedKeyframe: Bool
    ) -> VideoPeerDecision {
        if isTargetedCachedKeyframe {
            state.frameID &+= 1
            state.inflightFrames += 1
            // 保持 awaitingKeyframe = true，直到刚请求的最新实时 IDR 抵达，避免夹在中间的旧 GOP P 帧错配
            state.awaitingKeyframe = true
            return .send(frameID: state.frameID)
        }
        if !isKeyframe && (state.awaitingKeyframe || state.inflightFrames >= 2) {
            let needRequest = !state.awaitingKeyframe || state.inflightFrames >= 2
            state.awaitingKeyframe = true
            return needRequest ? .dropAndRequestKeyframe : .skip
        }
        if isKeyframe {
            state.awaitingKeyframe = false
        }
        state.frameID &+= 1
        state.inflightFrames += 1
        return .send(frameID: state.frameID)
    }

    private struct PendingAuth {
        let clientPubKey: Data
        let clientPeerID: String
        let clientName: String
        let clientNonce: Data
        let hostNonce: Data
        let clientEphemeralPubKey: Data
        let hostEphemeralPubKey: Data
        let sharedSecret: SharedSecret
        let sessionKey: Data
        let sasCode: String
        let isTrusted: Bool
        let isBridge: Bool
        let useEncryption: Bool
    }

    private enum LinkAuthState {
        case awaitingInit
        case awaitingProof(PendingAuth)
        case awaitingApproval(PendingAuth)
        case authenticated(AuthorizedStreamSession)
    }

    private final class ControlLink: @unchecked Sendable {
        let id: UUID
        let connection: NWConnection
        let framer = MessageFramer()
        let remoteKey: String
        var authState: LinkAuthState = .awaitingInit
        var sendCipher: SessionAESGCMCipher?
        var recvCipher: SessionAESGCMCipher?
        var authTimer: DispatchSourceTimer?
        var approvalTimer: DispatchSourceTimer?
        var streamPaused = false

        var isAuthenticated: Bool {
            if case .authenticated = authState { return true }
            return false
        }

        init(id: UUID, connection: NWConnection, remoteKey: String) {
            self.id = id
            self.connection = connection
            self.remoteKey = remoteKey
        }
    }

    private final class PendingStreamPeer: @unchecked Sendable {
        let connection: NWConnection
        var authBuffer = Data()
        var authTimer: DispatchSourceTimer?

        init(_ connection: NWConnection) {
            self.connection = connection
        }
    }

    private final class VideoPeer: @unchecked Sendable {
        let connection: NWConnection
        let controlID: UUID
        let peerID: String
        let isBridge: Bool
        var linkPreset: LinkPreset
        let cipher: SessionAESGCMCipher?
        var dispatch = VideoPeerDispatchState()

        init(_ connection: NWConnection, controlID: UUID, peerID: String, isBridge: Bool, linkPreset: LinkPreset, cipher: SessionAESGCMCipher?) {
            self.connection = connection
            self.controlID = controlID
            self.peerID = peerID
            self.isBridge = isBridge
            self.linkPreset = linkPreset
            self.cipher = cipher
        }
    }

    private final class AudioPeer: @unchecked Sendable {
        let connection: NWConnection
        let controlID: UUID
        let peerID: String
        let isLoopback: Bool
        let cipher: SessionAESGCMCipher?
        var lastSentFormat: AudioFormatSpec?
        var nextFrameID: UInt32 = 1
        var inflightPackets: Int = 0

        init(_ connection: NWConnection, controlID: UUID, peerID: String, isLoopback: Bool, cipher: SessionAESGCMCipher?) {
            self.connection = connection
            self.controlID = controlID
            self.peerID = peerID
            self.isLoopback = isLoopback
            self.cipher = cipher
        }
    }

    private final class AuthorizedSessionRegistry: @unchecked Sendable {
        private let lock = NSLock()
        private var sessionsByToken: [Data: AuthorizedStreamSession] = [:]

        func register(_ session: AuthorizedStreamSession) {
            lock.lock()
            sessionsByToken[session.token] = session
            lock.unlock()
        }

        func lookup(token: Data) -> AuthorizedStreamSession? {
            lock.lock()
            defer { lock.unlock() }
            return sessionsByToken[token]
        }

        func removeAll(forControlID controlID: UUID) {
            lock.lock()
            sessionsByToken = sessionsByToken.filter { $0.value.controlID != controlID }
            lock.unlock()
        }

        func removeAll(forPeerID peerID: String) {
            lock.lock()
            sessionsByToken = sessionsByToken.filter { $0.value.peerID != peerID }
            lock.unlock()
        }

        func removeAll() {
            lock.lock()
            sessionsByToken.removeAll()
            lock.unlock()
        }
    }

    /// 控制（TCP 键鼠/心跳）与视频（专用 TCP TSO 流）拆成两条独立串行队列，
    /// 防止大帧发包循环阻塞鼠标事件注入。
    private let controlQueue = DispatchQueue(label: "macrd.host.control", qos: .userInteractive)
    private let videoQueue = DispatchQueue(label: "macrd.host.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "macrd.host.audio", qos: .userInteractive)
    private let fileQueue = DispatchQueue(label: "macrd.host.file", qos: .utility)
    private let controlEncoder = JSONEncoder()
    private let controlDecoder = JSONDecoder()
    private var controlListener: NWListener?
    private var videoListener: NWListener?
    private var audioListener: NWListener?
    private var fileListener: NWListener?
    private var controls: [UUID: ControlLink] = [:]
    private var pendingVideos: [UUID: PendingStreamPeer] = [:]
    private var videos: [UUID: VideoPeer] = [:]
    private var pendingAudios: [UUID: PendingStreamPeer] = [:]
    private var audios: [UUID: AudioPeer] = [:]
    private var fileSessions: [UUID: HostFileReceiveSession] = [:]
    private let sessionRegistry = AuthorizedSessionRegistry()
    private var rateLimiter = PairingRateLimiter()
    private let stateLock = NSLock()
    private var activeControlPort: UInt16 = Config.controlPort
    private var activeVideoPort: UInt16 = Config.videoPort
    private var activeAudioPort: UInt16 = Config.audioPort
    private var activeFilePort: UInt16 = Config.filePort
    private var _stopped = false

    private var stopped: Bool {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _stopped
        }
        set {
            stateLock.lock()
            _stopped = newValue
            stateLock.unlock()
        }
    }

    var currentControlPort: UInt16 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return activeControlPort
    }

    // MARK: 启动

    private enum ListenerKind {
        case control, video, audio, file

        var label: String {
            switch self {
            case .control: return "控制"
            case .video: return "视频"
            case .audio: return "音频"
            case .file: return "文件"
            }
        }

        var noDelay: Bool { self != .file }
    }

    func start() throws {
        guard let controlPort = NWEndpoint.Port(rawValue: Config.controlPort),
              let videoPort = NWEndpoint.Port(rawValue: Config.videoPort),
              let audioPort = NWEndpoint.Port(rawValue: Config.audioPort),
              let filePort = NWEndpoint.Port(rawValue: Config.filePort) else {
            throw RDError.portBusy(Config.controlPort)
        }
        stopped = false
        try startListener(.video, port: videoPort, fallbackPorts: [Config.videoPort + 10, 0])
        try startListener(.audio, port: audioPort, fallbackPorts: [Config.audioPort + 10, 0])
        try startListener(.file, port: filePort, fallbackPorts: [Config.filePort + 10, 0])
        try startListener(.control, port: controlPort, fallbackPorts: [Config.controlPort + 10, 0])
    }

    private func startListener(_ kind: ListenerKind, port: NWEndpoint.Port, fallbackPorts: [UInt16]) throws {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = kind.noDelay
        tcpOptions.enableKeepalive = true
        tcpOptions.connectionTimeout = 5
        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        parameters.allowLocalEndpointReuse = true

        let listener = try NWListener(using: parameters, on: port)
        let queue: DispatchQueue
        switch kind {
        case .control:
            listener.service = NWListener.Service(name: hostName, type: Config.serviceType)
            listener.newConnectionHandler = { [weak self] in self?.acceptControl($0) }
            controlListener = listener
            queue = controlQueue
        case .video:
            listener.newConnectionHandler = { [weak self] in self?.acceptVideo($0) }
            videoListener = listener
            queue = videoQueue
        case .audio:
            listener.newConnectionHandler = { [weak self] in self?.acceptAudio($0) }
            audioListener = listener
            queue = audioQueue
        case .file:
            listener.newConnectionHandler = { [weak self] in self?.acceptFile($0) }
            fileListener = listener
            queue = fileQueue
        }

        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, !self.stopped else { return }
            let isCurrent: Bool
            switch kind {
            case .control: isCurrent = self.controlListener === listener
            case .video: isCurrent = self.videoListener === listener
            case .audio: isCurrent = self.audioListener === listener
            case .file: isCurrent = self.fileListener === listener
            }
            guard isCurrent else { return }

            switch state {
            case .ready:
                let bound = listener.port?.rawValue ?? port.rawValue
                self.stateLock.lock()
                switch kind {
                case .control: self.activeControlPort = bound
                case .video: self.activeVideoPort = bound
                case .audio: self.activeAudioPort = bound
                case .file: self.activeFilePort = bound
                }
                self.stateLock.unlock()
                MRDLog.log("host: \(kind.label) TCP listener ready on \(bound)")
                if kind == .control {
                    self.onReady?(self.hostName, self.localIPv4)
                }
            case .failed(let error):
                if !fallbackPorts.isEmpty && error.isAddressInUse {
                    let nextRaw = fallbackPorts[0]
                    let nextPort: NWEndpoint.Port = nextRaw == 0 ? .any : (NWEndpoint.Port(rawValue: nextRaw) ?? .any)
                    MRDLog.log("host: \(kind.label) port \(port) in use, trying \(nextRaw == 0 ? "ephemeral" : "\(nextRaw)")")
                    listener.cancel()
                    try? self.startListener(kind, port: nextPort, fallbackPorts: Array(fallbackPorts.dropFirst()))
                    return
                }
                MRDLog.log("host: \(kind.label) listener failed \(error)")
                if kind == .control || kind == .video {
                    self.onError?("\(kind.label)端口监听失败：\(error.localizedDescription)")
                }
            case .waiting(let error):
                if !fallbackPorts.isEmpty && error.isAddressInUse {
                    let nextRaw = fallbackPorts[0]
                    let nextPort: NWEndpoint.Port = nextRaw == 0 ? .any : (NWEndpoint.Port(rawValue: nextRaw) ?? .any)
                    MRDLog.log("host: \(kind.label) port \(port) waiting (in use), trying \(nextRaw == 0 ? "ephemeral" : "\(nextRaw)")")
                    listener.cancel()
                    try? self.startListener(kind, port: nextPort, fallbackPorts: Array(fallbackPorts.dropFirst()))
                    return
                }
                MRDLog.log("host: \(kind.label) listener waiting \(error)")
                if kind == .control {
                    self.onError?("控制端口无法绑定：\(error.localizedDescription)\n\n如果是「Operation not permitted」，请到 系统设置 → 隐私与安全性 → 本地网络 中允许本 App。")
                }
            default:
                break
            }
        }
        listener.start(queue: queue)
    }

    private func acceptFile(_ connection: NWConnection) {
        let id = UUID()
        let mapper = fileDropPointMapper ?? { _, _ in .zero }
        let registry = sessionRegistry
        let session = HostFileReceiveSession(
            connection: connection,
            queue: fileQueue,
            pointMapper: mapper,
            tokenValidator: { token in registry.lookup(token: token) }
        ) { [weak self] in
            self?.fileSessions.removeValue(forKey: id)
        }
        fileSessions[id] = session
        session.start()
    }

    func revokePeer(peerID: String) {
        sessionRegistry.removeAll(forPeerID: peerID)
        controlQueue.async { [weak self] in
            guard let self else { return }
            let matching = self.controls.filter { _, link in
                if case .authenticated(let session) = link.authState {
                    return session.peerID == peerID
                }
                return false
            }
            for (id, link) in matching {
                self.dropControl(id)
                link.connection.cancel()
            }
        }
        videoQueue.async { [weak self] in
            guard let self else { return }
            let matching = self.videos.filter { $0.value.peerID == peerID }
            for (id, peer) in matching {
                self.videos.removeValue(forKey: id)
                peer.connection.cancel()
            }
            if !matching.isEmpty {
                self.notifyPeers()
            }
        }
        audioQueue.async { [weak self] in
            guard let self else { return }
            let matching = self.audios.filter { $0.value.peerID == peerID }
            for (id, peer) in matching {
                self.audios.removeValue(forKey: id)
                peer.connection.cancel()
            }
            if !matching.isEmpty {
                self.notifyAudioPeers()
            }
        }
    }

    /// 单条连接的路径变化监听：挂在连接自身的 `pathUpdateHandler` 上，不新起全局 NWPathMonitor
    /// （全局 monitor 反映默认路由网卡，连接走雷雳网桥/有线时会被误判成 Wi-Fi → WAN 档）。
    private func observePathChanges(for peer: VideoPeer) {
        peer.connection.pathUpdateHandler = { [weak self, weak peer] _ in
            guard let self, let peer else { return }
            self.videoQueue.async {
                self.refreshLinkPresetOnVideoQueue(for: peer)
            }
        }
    }

    private func refreshLinkPresetOnVideoQueue(for peer: VideoPeer) {
        let updated = detectLinkPreset(for: peer.connection)
        guard updated != peer.linkPreset else { return }
        peer.linkPreset = updated
        MRDLog.log("host: 路径变化，视频对端链路预设 → \(updated.title)")
        notifyPeers()
    }

    func stop() {
        stopped = true
        sessionRegistry.removeAll()
        controlQueue.async {
            self.controlListener?.cancel()
            self.controlListener = nil
            for link in self.controls.values {
                link.authTimer?.cancel()
                link.approvalTimer?.cancel()
                link.connection.cancel()
            }
            self.controls.removeAll()
            self.lastReportedAllClientsPaused = false
        }
        videoQueue.async {
            self.videoListener?.cancel()
            self.videoListener = nil
            for pending in self.pendingVideos.values {
                pending.authTimer?.cancel()
                pending.connection.cancel()
            }
            self.pendingVideos.removeAll()
            self.videos.values.forEach { $0.connection.cancel() }
            self.videos.removeAll()
            self.notifyPeers()
        }
        audioQueue.async {
            self.audioListener?.cancel()
            self.audioListener = nil
            for pending in self.pendingAudios.values {
                pending.authTimer?.cancel()
                pending.connection.cancel()
            }
            self.pendingAudios.removeAll()
            self.audios.values.forEach { $0.connection.cancel() }
            self.audios.removeAll()
            self.notifyAudioPeers()
        }
        fileQueue.async {
            self.fileListener?.cancel()
            self.fileListener = nil
            let sessions = Array(self.fileSessions.values)
            self.fileSessions.removeAll()
            sessions.forEach { $0.cancel() }
        }
    }

    // MARK: 控制通道（TCP + 认证握手）

    private static func remoteAddressKey(from connection: NWConnection) -> String {
        switch connection.endpoint {
        case .hostPort(let host, _):
            return "\(host)"
        default:
            return "unknown"
        }
    }

    static func isLoopbackHost(_ host: String) -> Bool {
        let cleaned = host.split(separator: "%").first.map(String.init) ?? host
        return cleaned == "127.0.0.1" || cleaned == "::1" || cleaned == "localhost"
    }

    private func isConnectionLoopback(_ connection: NWConnection) -> Bool {
        if connection.currentPath?.availableInterfaces.first?.type == .loopback {
            return true
        }
        if case let .hostPort(host, _) = connection.currentPath?.remoteEndpoint,
           Self.isLoopbackHost("\(host)") {
            return true
        }
        if case let .hostPort(host, _) = connection.endpoint,
           Self.isLoopbackHost("\(host)") {
            return true
        }
        return false
    }

    private func isConnectionOverBridge(_ connection: NWConnection) -> Bool {
        let interfaces = NetworkInterfaces.availableIPv4()
        let bridgeIPs = Set(interfaces.filter(\.isBridge).map(\.ip))
        var localIP: String?
        var ifaceName: String?
        if let endpoint = connection.currentPath?.localEndpoint,
           case let .hostPort(host, _) = endpoint {
            switch host {
            case .ipv4(let ipv4):
                localIP = "\(ipv4)"
            case .ipv6(let ipv6):
                ifaceName = ipv6.interface?.name
            default:
                break
            }
        }
        if ifaceName == nil {
            ifaceName = connection.currentPath?.availableInterfaces.first?.name
        }
        return Self.isBridgeConnection(localIP: localIP, interfaceName: ifaceName, bridgeIPs: bridgeIPs)
    }

    /// 连接的本地接口名：优先按 localEndpoint 的 IPv4 在可用网卡表中反查，其次 IPv6 scope / NWPath 接口名。
    private func connectionInterfaceName(_ connection: NWConnection) -> String? {
        if let endpoint = connection.currentPath?.localEndpoint,
           case let .hostPort(host, _) = endpoint {
            switch host {
            case .ipv4(let ipv4):
                let ip = "\(ipv4)"
                if let matched = NetworkInterfaces.availableIPv4().first(where: { $0.ip == ip }) {
                    return matched.iface
                }
            case .ipv6(let ipv6):
                if let name = ipv6.interface?.name {
                    return name
                }
            default:
                break
            }
        }
        return connection.currentPath?.availableInterfaces.first?.name
    }

    /// 被控端本地链路判定：loopback → 本地；bridge* → 雷雳；Wi-Fi 接口 → Wi-Fi；其余有线 → 本地。
    private func detectLinkPreset(for connection: NWConnection) -> LinkPreset {
        let isLoopback = isConnectionLoopback(connection)
        let isBridge = isConnectionOverBridge(connection)
        let ifaceName = connectionInterfaceName(connection)
        let isWifi = connection.currentPath?.availableInterfaces.first?.type == .wifi
            || (ifaceName.map { LinkPreset.wifiInterfaceNames().contains($0) } ?? false)
        return LinkPreset.detect(
            isLoopback: isLoopback,
            isBridge: isBridge,
            interfaceName: ifaceName,
            isWifiInterface: isWifi
        )
    }

    private func acceptControl(_ connection: NWConnection) {
        let id = UUID()
        let link = ControlLink(id: id, connection: connection, remoteKey: Self.remoteAddressKey(from: connection))
        controls[id] = link

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.startControlAuthTimeout(for: id, seconds: 10.0)
                self.receiveControl(id)
                MRDLog.log("host: 控制通道建立，等待设备认证 (\(link.remoteKey))")
            case .failed(let error):
                if link.isAuthenticated {
                    self.onError?("主控端连接异常：\(error.localizedDescription)")
                }
                self.dropControl(id)
            case .cancelled:
                self.dropControl(id)
            default:
                break
            }
        }
        connection.start(queue: controlQueue)
    }

    private func startControlAuthTimeout(for id: UUID, seconds: TimeInterval) {
        guard let link = controls[id] else { return }
        link.authTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: controlQueue)
        timer.schedule(deadline: .now() + seconds)
        timer.setEventHandler { [weak self, weak link] in
            guard let self, let link, self.controls[id] === link, !link.isAuthenticated else { return }
            MRDLog.log("host: 控制连接认证超时，断开 (\(link.remoteKey))")
            self.sendAuthReject(on: link, reason: "认证超时", fatal: true)
        }
        timer.resume()
        link.authTimer = timer
    }

    private var lastReportedAllClientsPaused = false

    static func areAllClientsPaused(_ pausedFlags: [Bool]) -> Bool {
        !pausedFlags.isEmpty && pausedFlags.allSatisfy { $0 }
    }

    private func notifyStreamPauseIfChanged() {
        let flags = controls.values.compactMap { link -> Bool? in
            link.isAuthenticated ? link.streamPaused : nil
        }
        let allPaused = Self.areAllClientsPaused(flags)
        guard allPaused != lastReportedAllClientsPaused else { return }
        lastReportedAllClientsPaused = allPaused
        onAllClientsPausedChanged?(allPaused)
    }

    private func dropControl(_ id: UUID) {
        if let link = controls.removeValue(forKey: id) {
            if case .awaitingApproval = link.authState {
                DispatchQueue.main.async { [weak self] in
                    self?.onPairingApprovalCancelled?(id)
                }
            }
            link.authTimer?.cancel()
            link.authTimer = nil
            link.approvalTimer?.cancel()
            link.approvalTimer = nil
        }
        notifyStreamPauseIfChanged()
        sessionRegistry.removeAll(forControlID: id)
        videoQueue.async { [weak self] in
            guard let self else { return }
            let matching = self.videos.filter { $0.value.controlID == id }
            for (vid, peer) in matching {
                self.videos.removeValue(forKey: vid)
                peer.connection.cancel()
            }
            if !matching.isEmpty {
                self.notifyPeers()
            }
        }
        audioQueue.async { [weak self] in
            guard let self else { return }
            let matching = self.audios.filter { $0.value.controlID == id }
            for (aid, peer) in matching {
                self.audios.removeValue(forKey: aid)
                peer.connection.cancel()
            }
            if !matching.isEmpty {
                self.notifyAudioPeers()
            }
        }
        if controls.isEmpty {
            onAllControlsDropped?()
        }
    }

    private static func resolveReplyHost(
        for connection: NWConnection,
        interfaces: [(iface: String, ip: String, isBridge: Bool)],
        fallback: String
    ) -> String {
        let ifaceMap = Dictionary(uniqueKeysWithValues: interfaces.map { ($0.iface, $0.ip) })
        if let endpoint = connection.currentPath?.localEndpoint,
           case let .hostPort(host, _) = endpoint {
            if case .ipv4(let ipv4) = host {
                return "\(ipv4)"
            }
            if case .ipv6(let ipv6) = host,
               let ifaceName = ipv6.interface?.name,
               let matched = ifaceMap[ifaceName] {
                return matched
            }
        }
        if let ifaceName = connection.currentPath?.availableInterfaces.first?.name,
           let matched = ifaceMap[ifaceName] {
            return matched
        }
        if let preferred = interfaces.first?.ip {
            return preferred
        }
        if let endpoint = connection.currentPath?.localEndpoint,
           case let .hostPort(host, _) = endpoint {
            return "\(host)"
        }
        return fallback
    }

    private func sendHello(
        _ link: ControlLink,
        host: String,
        interfaces: [(iface: String, ip: String, isBridge: Bool)]
    ) {
        stateLock.lock()
        let udpPort = activeVideoPort
        let ctrlPort = activeControlPort
        let filePort = activeFilePort
        let audioPort = activeAudioPort
        stateLock.unlock()

        var message = ControlMessage(type: Msg.hello)
        message.name = hostName
        message.host = host
        message.udpPort = udpPort
        message.controlPort = ctrlPort
        message.filePort = filePort
        message.audioPort = audioPort
        message.candidates = interfaces.map {
            NetworkCandidate(kind: $0.isBridge ? "thunderbolt" : "lan", iface: $0.iface, host: $0.ip)
        }
        send(message, on: link)
    }

    private func send(_ message: ControlMessage, on link: ControlLink) {
        guard let framed = ControlMessageCodec.frameEncrypted(message, cipher: link.sendCipher, using: controlEncoder) else { return }
        link.connection.send(content: framed, completion: .idempotent)
    }

    func broadcastControl(_ message: ControlMessage) {
        controlQueue.async { [weak self] in
            guard let self, !self.controls.isEmpty else { return }
            var plainPayload: Data?
            for link in self.controls.values where link.isAuthenticated {
                if let cipher = link.sendCipher {
                    if let framed = ControlMessageCodec.frameEncrypted(message, cipher: cipher, using: self.controlEncoder) {
                        link.connection.send(content: framed, completion: .idempotent)
                    }
                } else {
                    let payload = plainPayload ?? ControlMessageCodec.frame(message, using: self.controlEncoder)
                    plainPayload = payload
                    if let payload {
                        link.connection.send(content: payload, completion: .idempotent)
                    }
                }
            }
        }
    }

    private func receiveControl(_ id: UUID) {
        guard let link = controls[id] else { return }
        link.connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, complete, error in
            guard let self else { return }

            if let data, !data.isEmpty {
                for frame in link.framer.append(data) {
                    guard let plaintext = ControlMessageCodec.openPayload(frame, cipher: link.recvCipher),
                          let message = try? self.controlDecoder.decode(ControlMessage.self, from: plaintext) else {
                        if link.recvCipher != nil {
                            MRDLog.log("host: 控制消息解密校验失败，断开 (\(link.remoteKey))")
                            self.dropControl(id)
                            link.connection.cancel()
                            return
                        }
                        continue
                    }
                    self.handleControlMessage(message, on: link)
                }
            }

            if complete || error != nil || link.framer.hasProtocolError {
                self.dropControl(id)
                link.connection.cancel()
                return
            }
            self.receiveControl(id)
        }
    }

    private func handleControlMessage(_ message: ControlMessage, on link: ControlLink) {
        switch link.authState {
        case .awaitingInit:
            guard message.type == Msg.authInit else {
                sendAuthReject(on: link, reason: "需要设备认证握手", fatal: true)
                return
            }
            handleAuthInit(message, on: link)

        case .awaitingProof(let pending):
            guard message.type == Msg.authProof else {
                sendAuthReject(on: link, reason: "认证流程顺序错误", fatal: true)
                return
            }
            handleAuthProof(message, pending: pending, on: link)

        case .awaitingApproval(let pending):
            if message.type == Msg.authPinSubmit {
                handlePinSubmit(message.pairingCode, pending: pending, on: link)
            }

        case .authenticated:
            if message.type == Msg.ping {
                var pong = ControlMessage(type: Msg.pong)
                pong.t = message.t
                pong.h = DispatchTime.now().uptimeNanoseconds / 1000
                send(pong, on: link)
            } else {
                if (message.type == Msg.streamTuning || message.type == Msg.clientInfo), let paused = message.streamPaused {
                    link.streamPaused = paused
                    notifyStreamPauseIfChanged()
                }
                onControl?(message)
            }
        }
    }

    private func handleAuthInit(_ message: ControlMessage, on link: ControlLink) {
        if let lockedSeconds = rateLimiter.remainingLockoutSeconds(for: link.remoteKey) {
            sendAuthReject(on: link, reason: "认证失败次数过多，请 \(Int(ceil(lockedSeconds))) 秒后再试", fatal: true)
            return
        }
        guard let clientPub = message.clientPubKey, clientPub.count == 32,
              let clientNonce = message.clientNonce, clientNonce.count >= 16,
              let clientEph = message.clientEphemeralPubKey, clientEph.count == 32 else {
            sendAuthReject(on: link, reason: "无效的设备认证参数", fatal: true)
            return
        }

        let hostPriv = identityStore.loadOrCreatePrivateKey()
        let hostPub = hostPriv.publicKey.rawRepresentation
        let hostNonce = AuthCrypto.randomBytes(16)
        let hostEphPriv = Curve25519.KeyAgreement.PrivateKey()
        let hostEphPub = hostEphPriv.publicKey.rawRepresentation

        guard let sharedSecret = AuthCrypto.computeSharedSecret(privateKey: hostEphPriv, peerEphemeralPublicKeyData: clientEph) else {
            sendAuthReject(on: link, reason: "密钥协商失败", fatal: true)
            return
        }

        let transcript = AuthCrypto.hostChallengeTranscript(
            clientNonce: clientNonce,
            hostNonce: hostNonce,
            clientEphemeralPubKey: clientEph,
            hostEphemeralPubKey: hostEphPub,
            clientIdentityPubKey: clientPub
        )
        guard let signature = AuthCrypto.sign(privateKey: hostPriv, message: transcript) else {
            sendAuthReject(on: link, reason: "主机签名失败", fatal: true)
            return
        }

        let isTrusted = trustedPeerStore.isTrusted(publicKeyData: clientPub, role: .client)
        let isBridge = isConnectionOverBridge(link.connection)
        let useEncryption = encryptTransportProvider() || (message.wantEncryption ?? false)
        let sasCode = AuthCrypto.computeSASCode(sharedSecret: sharedSecret, clientNonce: clientNonce, hostNonce: hostNonce)
        let sessionKey = AuthCrypto.deriveSessionKey(sharedSecret: sharedSecret, clientNonce: clientNonce, hostNonce: hostNonce)

        let pending = PendingAuth(
            clientPubKey: clientPub,
            clientPeerID: AuthCrypto.peerID(for: clientPub),
            clientName: (message.clientName ?? "").isEmpty ? AuthCrypto.fingerprint(for: clientPub) : (message.clientName ?? ""),
            clientNonce: clientNonce,
            hostNonce: hostNonce,
            clientEphemeralPubKey: clientEph,
            hostEphemeralPubKey: hostEphPub,
            sharedSecret: sharedSecret,
            sessionKey: sessionKey,
            sasCode: sasCode,
            isTrusted: isTrusted,
            isBridge: isBridge,
            useEncryption: useEncryption
        )
        link.authState = .awaitingProof(pending)

        var challenge = ControlMessage(type: Msg.authChallenge)
        challenge.hostPubKey = hostPub
        challenge.name = hostName
        challenge.hostNonce = hostNonce
        challenge.hostEphemeralPubKey = hostEphPub
        challenge.hostSignature = signature
        challenge.authStatus = isTrusted ? "trusted" : (isBridge ? "bridgeAutoTrust" : "pendingPairing")
        if !isTrusted && !isBridge,
           let bridgeIP = NetworkInterfaces.availableIPv4().first(where: { $0.isBridge })?.ip {
            challenge.bridgeHost = bridgeIP
            challenge.controlPort = currentControlPort
        }
        challenge.pinAvailable = (!isTrusted && !isBridge) ? pairingCodeStore.hasActiveCode() : false
        challenge.useEncryption = useEncryption
        send(challenge, on: link)
    }

    private func handleAuthProof(_ message: ControlMessage, pending: PendingAuth, on link: ControlLink) {
        guard let sig = message.clientSignature else {
            sendAuthReject(on: link, reason: "缺少客户端签名", fatal: true)
            return
        }
        let hostPub = identityStore.publicKeyData()
        let transcript = AuthCrypto.clientProofTranscript(
            clientNonce: pending.clientNonce,
            hostNonce: pending.hostNonce,
            clientEphemeralPubKey: pending.clientEphemeralPubKey,
            hostEphemeralPubKey: pending.hostEphemeralPubKey,
            hostIdentityPubKey: hostPub
        )
        guard AuthCrypto.verify(publicKeyData: pending.clientPubKey, signature: sig, message: transcript) else {
            _ = rateLimiter.recordFailure(for: link.remoteKey)
            sendAuthReject(on: link, reason: "设备签名验证失败", fatal: true)
            return
        }

        if pending.isTrusted {
            trustedPeerStore.touchPeer(publicKeyData: pending.clientPubKey, role: .client, deviceName: pending.clientName)
            rateLimiter.recordSuccess(for: link.remoteKey)
            completeControlAuthentication(pending: pending, on: link)
            return
        }

        if pending.isBridge {
            trustedPeerStore.upsertPeer(
                publicKeyData: pending.clientPubKey,
                deviceName: pending.clientName,
                role: .client,
                source: .bridge
            )
            rateLimiter.recordSuccess(for: link.remoteKey)
            MRDLog.log("host: 雷雳网桥物理直连，自动互信设备 \(pending.clientName) (\(AuthCrypto.fingerprint(for: pending.clientPubKey)))")
            DispatchQueue.main.async { [weak self] in self?.onTrustedPeersChanged?() }
            completeControlAuthentication(pending: pending, on: link)
            return
        }

        if let submittedPIN = message.pairingCode, !submittedPIN.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            handlePinSubmit(submittedPIN, pending: pending, on: link)
            return
        }

        requestHostPairingApproval(pending: pending, on: link)
    }

    private func handlePinSubmit(_ rawCode: String?, pending: PendingAuth, on link: ControlLink) {
        if let locked = rateLimiter.remainingLockoutSeconds(for: link.remoteKey) {
            sendAuthReject(on: link, reason: "配对码尝试过多，请 \(Int(ceil(locked))) 秒后再试", fatal: true)
            return
        }
        let code = rawCode?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !code.isEmpty, pairingCodeStore.consumeIfValid(code: code) else {
            let lockedNow = rateLimiter.recordFailure(for: link.remoteKey)
            let msg = lockedNow
                ? "配对码错误次数过多，已暂时锁定 60 秒"
                : "临时配对码无效或已过期"
            sendAuthReject(on: link, reason: msg, fatal: lockedNow)
            return
        }

        rateLimiter.recordSuccess(for: link.remoteKey)
        trustedPeerStore.upsertPeer(
            publicKeyData: pending.clientPubKey,
            deviceName: pending.clientName,
            role: .client,
            source: .pairingCode
        )
        MRDLog.log("host: 临时配对码验证通过，已信任设备 \(pending.clientName)")
        DispatchQueue.main.async { [weak self] in self?.onTrustedPeersChanged?() }
        completeControlAuthentication(pending: pending, on: link)
    }

    private func requestHostPairingApproval(pending: PendingAuth, on link: ControlLink) {
        link.authState = .awaitingApproval(pending)
        link.authTimer?.cancel()
        link.authTimer = nil

        let timer = DispatchSource.makeTimerSource(queue: controlQueue)
        timer.schedule(deadline: .now() + 35.0)
        timer.setEventHandler { [weak self, weak link] in
            guard let self, let link, self.controls[link.id] === link else { return }
            if case .awaitingApproval = link.authState {
                MRDLog.log("host: 首次配对确认超时 (\(pending.clientName))")
                self.sendAuthReject(on: link, reason: "被控端超时未确认配对请求", fatal: true)
            }
        }
        timer.resume()
        link.approvalTimer = timer

        let linkID = link.id
        let request = PairingApprovalRequest(
            id: linkID,
            peerID: pending.clientPeerID,
            deviceName: pending.clientName,
            fingerprint: AuthCrypto.fingerprint(for: pending.clientPubKey),
            sasCode: pending.sasCode,
            remoteAddress: link.remoteKey
        ) { [weak self] approved in
            self?.controlQueue.async {
                guard let self, let currentLink = self.controls[linkID],
                      case .awaitingApproval(let activePending) = currentLink.authState else {
                    return
                }
                if approved {
                    self.rateLimiter.recordSuccess(for: currentLink.remoteKey)
                    self.trustedPeerStore.upsertPeer(
                        publicKeyData: activePending.clientPubKey,
                        deviceName: activePending.clientName,
                        role: .client,
                        source: .approval
                    )
                    MRDLog.log("host: 用户确认信任设备 \(activePending.clientName) (\(AuthCrypto.fingerprint(for: activePending.clientPubKey)))")
                    DispatchQueue.main.async { [weak self] in self?.onTrustedPeersChanged?() }
                    self.completeControlAuthentication(pending: activePending, on: currentLink)
                } else {
                    self.sendAuthReject(on: currentLink, reason: "被控端拒绝了本次连接请求", fatal: true)
                }
            }
        }
        DispatchQueue.main.async { [weak self] in
            self?.onPairingApprovalRequest?(request)
        }
    }

    private func completeControlAuthentication(pending: PendingAuth, on link: ControlLink) {
        link.authTimer?.cancel()
        link.authTimer = nil
        link.approvalTimer?.cancel()
        link.approvalTimer = nil

        let token = AuthCrypto.randomBytes(StreamAuthPreamble.tokenLength)
        let session = AuthorizedStreamSession(
            token: token,
            sessionKey: pending.sessionKey,
            useEncryption: pending.useEncryption,
            controlID: link.id,
            peerID: pending.clientPeerID,
            deviceName: pending.clientName
        )
        link.authState = .authenticated(session)
        sessionRegistry.register(session)
        notifyStreamPauseIfChanged()
        DispatchQueue.main.async { [weak self] in
            self?.onPairingApprovalCancelled?(link.id)
        }

        var result = ControlMessage(type: Msg.authResult)
        result.authAccepted = true
        result.authFatal = false
        result.useEncryption = pending.useEncryption
        result.sessionToken = token
        // authResult 必须在切换密文前以握手最后一帧明文发出
        if let framed = ControlMessageCodec.frame(result, using: controlEncoder) {
            link.connection.send(content: framed, completion: .idempotent)
        }

        if pending.useEncryption {
            link.sendCipher = SessionAESGCMCipher(sessionKey: pending.sessionKey, channel: "CTRL", isHost: true)
            link.recvCipher = SessionAESGCMCipher(sessionKey: pending.sessionKey, channel: "CTRL", isHost: true)
        }

        let available = NetworkInterfaces.availableIPv4()
        let replyHost = Self.resolveReplyHost(for: link.connection, interfaces: available, fallback: localIPv4)
        sendHello(link, host: replyHost, interfaces: available)
        MRDLog.log("host: 主控端认证成功 \(pending.clientName) (via \(replyHost), encrypted=\(pending.useEncryption))")
    }

    private func sendAuthReject(on link: ControlLink, reason: String, fatal: Bool) {
        var result = ControlMessage(type: Msg.authResult)
        result.authAccepted = false
        result.authFatal = fatal
        result.authError = reason
        if let framed = ControlMessageCodec.frame(result, using: controlEncoder) {
            link.connection.send(content: framed, completion: .contentProcessed { [weak self, weak link] _ in
                guard fatal, let self, let link else { return }
                self.dropControl(link.id)
                link.connection.cancel()
            })
        } else if fatal {
            dropControl(link.id)
            link.connection.cancel()
        }
    }

    // MARK: 视频通道（专用 TCP + 首包 Token 校验）

    private func acceptVideo(_ connection: NWConnection) {
        let id = UUID()
        let pending = PendingStreamPeer(connection)
        pendingVideos[id] = pending

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.startVideoAuthTimeout(for: id)
                self.receivePendingVideoAuth(id)
            case .failed, .cancelled:
                self.dropPendingVideo(id)
                if self.videos.removeValue(forKey: id) != nil {
                    self.notifyPeers()
                }
            default:
                break
            }
        }
        connection.start(queue: videoQueue)
    }

    private func startVideoAuthTimeout(for id: UUID) {
        guard let pending = pendingVideos[id] else { return }
        pending.authTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: videoQueue)
        timer.schedule(deadline: .now() + 3.0)
        timer.setEventHandler { [weak self] in
            guard let self, let current = self.pendingVideos.removeValue(forKey: id) else { return }
            MRDLog.log("host: 视频连接未在 3s 内完成鉴权，断开")
            current.connection.cancel()
        }
        timer.resume()
        pending.authTimer = timer
    }

    private func dropPendingVideo(_ id: UUID) {
        if let pending = pendingVideos.removeValue(forKey: id) {
            pending.authTimer?.cancel()
            pending.authTimer = nil
        }
    }

    private func receivePendingVideoAuth(_ id: UUID) {
        guard let pending = pendingVideos[id] else { return }
        let needed = max(StreamAuthPreamble.size - pending.authBuffer.count, 1)
        pending.connection.receive(minimumIncompleteLength: 1, maximumLength: needed) { [weak self] data, _, isComplete, error in
            guard let self, let current = self.pendingVideos[id] else { return }
            if let data, !data.isEmpty {
                current.authBuffer.append(data)
            }
            if current.authBuffer.count >= StreamAuthPreamble.size {
                self.dropPendingVideo(id)
                guard let token = StreamAuthPreamble.decode(current.authBuffer),
                      let session = self.sessionRegistry.lookup(token: token) else {
                    MRDLog.log("host: 拒绝未授权的视频连接")
                    current.connection.cancel()
                    return
                }
                let isBridge = self.isConnectionOverBridge(current.connection)
                let preset = self.detectLinkPreset(for: current.connection)
                let cipher = session.useEncryption
                    ? SessionAESGCMCipher(sessionKey: session.sessionKey, channel: "VIDEO", isHost: true)
                    : nil
                let peer = VideoPeer(current.connection, controlID: session.controlID, peerID: session.peerID, isBridge: isBridge, linkPreset: preset, cipher: cipher)
                self.videos[id] = peer
                self.observePathChanges(for: peer)
                self.receiveVideo(id)
                self.notifyPeers()
                // 新观众入场，立刻仅向该对端补发缓存 IDR，并向编码器请求最新 IDR
                self.onNeedKeyframe?(id)
                MRDLog.log("host: 视频对端鉴权通过 (TCP, bridge=\(isBridge), link=\(preset.title), encrypted=\(session.useEncryption))")
                return
            }
            if isComplete || error != nil {
                self.dropPendingVideo(id)
                current.connection.cancel()
                return
            }
            self.receivePendingVideoAuth(id)
        }
    }

    private func receiveVideo(_ id: UUID) {
        guard let peer = videos[id] else { return }
        peer.connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] _, _, isComplete, error in
            guard let self else { return }
            if isComplete || error != nil {
                if let error {
                    NSLog("[MRD] host video TCP peer closed: %@", error.localizedDescription)
                }
                self.videos.removeValue(forKey: id)
                peer.connection.cancel()
                self.notifyPeers()
                return
            }
            self.receiveVideo(id)
        }
    }

    private func notifyPeers() {
        let count = videos.count
        let allBridge = count > 0 && videos.values.allSatisfy(\.isBridge)
        let aggregated = LinkPreset.aggregate(peerPresets: videos.values.map(\.linkPreset))
        onPeersChanged?(count, allBridge, aggregated)
    }

    private func notifyAudioPeers() {
        let hasRemote = audios.values.contains { !$0.isLoopback }
        onAudioPeersChanged?(hasRemote)
    }

    // MARK: 音频通道（独立 TCP + 首包 Token 校验）

    private func acceptAudio(_ connection: NWConnection) {
        let id = UUID()
        let pending = PendingStreamPeer(connection)
        pendingAudios[id] = pending

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.startAudioAuthTimeout(for: id)
                self.receivePendingAudioAuth(id)
            case .failed, .cancelled:
                self.dropPendingAudio(id)
                if self.audios.removeValue(forKey: id) != nil {
                    self.notifyAudioPeers()
                }
            default:
                break
            }
        }
        connection.start(queue: audioQueue)
    }

    private func startAudioAuthTimeout(for id: UUID) {
        guard let pending = pendingAudios[id] else { return }
        pending.authTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: audioQueue)
        timer.schedule(deadline: .now() + 3.0)
        timer.setEventHandler { [weak self] in
            guard let self, let current = self.pendingAudios.removeValue(forKey: id) else { return }
            MRDLog.log("host: 音频连接未在 3s 内完成鉴权，断开")
            current.connection.cancel()
        }
        timer.resume()
        pending.authTimer = timer
    }

    private func dropPendingAudio(_ id: UUID) {
        if let pending = pendingAudios.removeValue(forKey: id) {
            pending.authTimer?.cancel()
            pending.authTimer = nil
        }
    }

    private func receivePendingAudioAuth(_ id: UUID) {
        guard let pending = pendingAudios[id] else { return }
        let needed = max(StreamAuthPreamble.size - pending.authBuffer.count, 1)
        pending.connection.receive(minimumIncompleteLength: 1, maximumLength: needed) { [weak self] data, _, isComplete, error in
            guard let self, let current = self.pendingAudios[id] else { return }
            if let data, !data.isEmpty {
                current.authBuffer.append(data)
            }
            if current.authBuffer.count >= StreamAuthPreamble.size {
                self.dropPendingAudio(id)
                guard let token = StreamAuthPreamble.decode(current.authBuffer),
                      let session = self.sessionRegistry.lookup(token: token) else {
                    MRDLog.log("host: 拒绝未授权的音频连接")
                    current.connection.cancel()
                    return
                }
                let isLoopback = self.isConnectionLoopback(current.connection)
                let cipher = session.useEncryption
                    ? SessionAESGCMCipher(sessionKey: session.sessionKey, channel: "AUDIO", isHost: true)
                    : nil
                let peer = AudioPeer(current.connection, controlID: session.controlID, peerID: session.peerID, isLoopback: isLoopback, cipher: cipher)
                self.audios[id] = peer
                self.receiveAudio(id)
                self.notifyAudioPeers()
                MRDLog.log("host: 音频对端鉴权通过 (TCP, loopback=\(isLoopback), encrypted=\(session.useEncryption))")
                return
            }
            if isComplete || error != nil {
                self.dropPendingAudio(id)
                current.connection.cancel()
                return
            }
            self.receivePendingAudioAuth(id)
        }
    }

    private func receiveAudio(_ id: UUID) {
        guard let peer = audios[id] else { return }
        peer.connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] _, _, isComplete, error in
            guard let self else { return }
            if isComplete || error != nil {
                self.audios.removeValue(forKey: id)
                peer.connection.cancel()
                self.notifyAudioPeers()
                return
            }
            self.receiveAudio(id)
        }
    }

    func sendAudioChunk(_ chunk: CapturedAudioChunk) {
        audioQueue.async { [weak self] in
            guard let self, !self.audios.isEmpty else { return }
            let rawConfig = chunk.format.encoded()
            for (id, peer) in self.audios {
                // 背压保护：发送队列积压过多音频包时直接丢弃新包，避免 TCP 堆积放大延迟
                if peer.inflightPackets >= 8 {
                    continue
                }
                let frameID = peer.nextFrameID
                peer.nextFrameID &+= 1

                var packetsToSend: [(Data, Data)] = []
                if peer.lastSentFormat != chunk.format {
                    if let cipher = peer.cipher {
                        let hdr = AudioPacketHeader(
                            type: AudioPacketType.config.rawValue,
                            flags: AudioPacketHeader.encryptedFlag,
                            frameID: frameID,
                            timestamp: chunk.timestampMicros,
                            totalLength: UInt32(rawConfig.count + 24),
                            sampleCount: 0
                        ).encoded()
                        if let sealed = cipher.seal(rawConfig, authenticating: hdr) {
                            packetsToSend.append((hdr, sealed))
                            peer.lastSentFormat = chunk.format
                        } else {
                            continue
                        }
                    } else {
                        let hdr = AudioPacketHeader(
                            type: AudioPacketType.config.rawValue,
                            flags: 0,
                            frameID: frameID,
                            timestamp: chunk.timestampMicros,
                            totalLength: UInt32(rawConfig.count),
                            sampleCount: 0
                        ).encoded()
                        packetsToSend.append((hdr, rawConfig))
                        peer.lastSentFormat = chunk.format
                    }
                }

                let audioHeader: Data
                let audioPayload: Data
                if let cipher = peer.cipher {
                    let hdr = AudioPacketHeader(
                        type: AudioPacketType.audio.rawValue,
                        flags: AudioPacketHeader.encryptedFlag,
                        frameID: frameID,
                        timestamp: chunk.timestampMicros,
                        totalLength: UInt32(chunk.pcmData.count + 24),
                        sampleCount: UInt32(chunk.sampleCount)
                    ).encoded()
                    guard let sealed = cipher.seal(chunk.pcmData, authenticating: hdr) else { continue }
                    audioHeader = hdr
                    audioPayload = sealed
                } else {
                    audioHeader = AudioPacketHeader(
                        type: AudioPacketType.audio.rawValue,
                        flags: 0,
                        frameID: frameID,
                        timestamp: chunk.timestampMicros,
                        totalLength: UInt32(chunk.pcmData.count),
                        sampleCount: UInt32(chunk.sampleCount)
                    ).encoded()
                    audioPayload = chunk.pcmData
                }

                peer.inflightPackets += 1
                peer.connection.batch {
                    for (cfgHdr, cfgBody) in packetsToSend {
                        peer.connection.send(content: cfgHdr, completion: .idempotent)
                        peer.connection.send(content: cfgBody, completion: .idempotent)
                    }
                    peer.connection.send(content: audioHeader, completion: .idempotent)
                    peer.connection.send(content: audioPayload, completion: .contentProcessed { [weak self] error in
                        self?.audioQueue.async {
                            guard let current = self?.audios[id] else { return }
                            current.inflightPackets = max(current.inflightPackets - 1, 0)
                            if let error {
                                MRDLog.log("host: audio TCP send error: \(error.localizedDescription)")
                                self?.audios.removeValue(forKey: id)
                                current.connection.cancel()
                                self?.notifyAudioPeers()
                            }
                        }
                    })
                }
            }
        }
    }

    // MARK: 发送视频

    /// 在 videoQueue 上串行发送整帧：[28B Header + Zero-Copy CMBlockBuffer]（加密开关开启时替换为 AES-GCM 密文载荷）。
    /// 每个对端维护独立 frameID 与背压状态：单端积压 >= 2 帧仅影响该对端，新接入对端补发缓存 IDR 不污染其他在线对端。
    func sendVideoFrame(_ frame: EncodedFrame,
                        configPayload: Data?,
                        configFlags: UInt8,
                        targetPeerID: UUID? = nil,
                        onDropNeedKeyframe: @escaping @Sendable () -> Void) {
        let hold = BlockBufferHold(frame.blockBuffer)
        let byteLength = frame.byteLength
        let isKeyframe = frame.isKeyframe
        let isProRes = frame.isProRes
        let timestamp = frame.timestampMicros
        let encodeMicros = frame.encodeMicros

        var rawPtr: UnsafeMutablePointer<Int8>?
        var available = 0
        guard byteLength > 0,
              CMBlockBufferGetDataPointer(frame.blockBuffer,
                                          atOffset: 0,
                                          lengthAtOffsetOut: nil,
                                          totalLengthOut: &available,
                                          dataPointerOut: &rawPtr) == kCMBlockBufferNoErr,
              let rawPtr, available >= byteLength else {
            return
        }

        let unsafeAddr = UInt(bitPattern: rawPtr)
        videoQueue.async { [weak self] in
            guard let self, !self.videos.isEmpty else { return }

            let targets: [(UUID, VideoPeer)]
            if let targetPeerID {
                guard let target = self.videos[targetPeerID] else { return }
                targets = [(targetPeerID, target)]
            } else {
                targets = Array(self.videos)
            }

            var requestedKeyframe = false
            for (id, peer) in targets {
                switch Self.evaluateVideoDispatch(
                    state: &peer.dispatch,
                    isKeyframe: isKeyframe,
                    isTargetedCachedKeyframe: targetPeerID != nil
                ) {
                case .dropAndRequestKeyframe:
                    if !requestedKeyframe {
                        requestedKeyframe = true
                        onDropNeedKeyframe()
                    }
                    continue
                case .skip:
                    continue
                case .send(let currentID):
                    let baseFlags: UInt8 = (isKeyframe ? PacketHeader.keyframeFlag : 0) | (isProRes ? PacketHeader.proResFlag : 0)

                    let ptr = UnsafeMutableRawPointer(bitPattern: unsafeAddr)!
                    let videoHeader: Data
                    let videoPayload: Data
                    var configHeader: Data?
                    var configWirePayload: Data?

                    if let cipher = peer.cipher {
                        let encryptedLen = byteLength + 24
                        let hdr = PacketHeader(type: PacketType.video.rawValue,
                                               flags: baseFlags | PacketHeader.encryptedFlag,
                                               fragIndex: 0,
                                               fragCount: 1,
                                               frameID: currentID,
                                               timestamp: timestamp,
                                               totalLength: UInt32(encryptedLen),
                                               encodeMicros: encodeMicros).encoded()
                        let rawFrame = UnsafeRawBufferPointer(start: ptr, count: byteLength)
                        guard let sealed = cipher.seal(rawFrame, authenticating: hdr) else { continue }
                        videoHeader = hdr
                        videoPayload = sealed

                        if let cfg = configPayload, !cfg.isEmpty {
                            let cfgHdr = PacketHeader(type: PacketType.config.rawValue,
                                                      flags: configFlags | PacketHeader.encryptedFlag,
                                                      fragIndex: 0,
                                                      fragCount: 1,
                                                      frameID: currentID,
                                                      timestamp: timestamp,
                                                      totalLength: UInt32(cfg.count + 24),
                                                      encodeMicros: 0).encoded()
                            if let sealedCfg = cipher.seal(cfg, authenticating: cfgHdr) {
                                configHeader = cfgHdr
                                configWirePayload = sealedCfg
                            }
                        }
                    } else {
                        videoHeader = PacketHeader(type: PacketType.video.rawValue,
                                                   flags: baseFlags,
                                                   fragIndex: 0,
                                                   fragCount: 1,
                                                   frameID: currentID,
                                                   timestamp: timestamp,
                                                   totalLength: UInt32(byteLength),
                                                   encodeMicros: encodeMicros).encoded()
                        // 每个对端通过 BlockBufferHold 延长生命周期，发送完毕零拷贝释放
                        let peerHold = BlockBufferHold(hold.buffer)
                        videoPayload = Data(bytesNoCopy: ptr, count: byteLength, deallocator: .custom { _, _ in
                            _ = peerHold
                        })
                        if let cfg = configPayload, !cfg.isEmpty {
                            configHeader = PacketHeader(type: PacketType.config.rawValue,
                                                        flags: configFlags,
                                                        fragIndex: 0,
                                                        fragCount: 1,
                                                        frameID: currentID,
                                                        timestamp: timestamp,
                                                        totalLength: UInt32(cfg.count),
                                                        encodeMicros: 0).encoded()
                            configWirePayload = cfg
                        }
                    }

                    peer.connection.batch {
                        if let cfgHdr = configHeader, let cfg = configWirePayload {
                            peer.connection.send(content: cfgHdr, completion: .idempotent)
                            peer.connection.send(content: cfg, completion: .idempotent)
                        }
                        peer.connection.send(content: videoHeader, completion: .idempotent)
                        peer.connection.send(content: videoPayload, completion: .contentProcessed { [weak self] error in
                            self?.videoQueue.async {
                                guard let current = self?.videos[id] else { return }
                                current.dispatch.inflightFrames = max(current.dispatch.inflightFrames - 1, 0)
                                if let error {
                                    NSLog("[MRD] host video TCP send error: %@", error.localizedDescription)
                                    self?.videos.removeValue(forKey: id)
                                    current.connection.cancel()
                                    self?.notifyPeers()
                                }
                            }
                        })
                    }
                }
            }
        }
    }

    // MARK: 本机 IPv4

    func endpointSummary() -> String {
        let port = currentControlPort
        let interfaces = NetworkInterfaces.availableIPv4Map()
        var parts: [String] = []
        if let bridge = interfaces["bridge0"] {
            parts.append("雷雳 \(bridge):\(port)")
        }
        if let lan = interfaces["en0"] ?? interfaces.first(where: { $0.key.hasPrefix("en") })?.value {
            parts.append("局域网 \(lan):\(port)")
        }
        if parts.isEmpty {
            return "\(localIPv4):\(port)"
        }
        return parts.joined(separator: "  ·  ")
    }

    static func primaryIPv4() -> String? {
        NetworkInterfaces.availableIPv4().first?.ip
    }
}

// MARK: - CGEvent 注入

/// 主控端发来的是 0...1 的归一化坐标，
/// 这里按被控端「主显示器」的实际尺寸还原成全局坐标再注入，
/// 所以两边分辨率 / 缩放 / 甚至 Retina 与否都不影响点击位置。
final class InputInjector {

    private let source = CGEventSource(stateID: .hidSystemState)
    private let displayLock = NSLock()
    private var targetDisplayID: CGDirectDisplayID = 0
    private var cachedDisplayBounds = CGDisplayBounds(CGMainDisplayID())
    private var lastBoundsRefreshNanos: UInt64 = 0
    private var screenFrame = CGDisplayBounds(CGMainDisplayID())
    private var leftDown = false
    private var rightDown = false
    private var otherDown = false
    private var lastPoint: CGPoint?
    private var flags: CGEventFlags = []

    func setTargetDisplayID(_ id: CGDirectDisplayID) {
        displayLock.lock()
        targetDisplayID = id
        lastBoundsRefreshNanos = 0
        displayLock.unlock()
    }

    private func activeDisplayBounds() -> CGRect {
        let now = DispatchTime.now().uptimeNanoseconds
        displayLock.lock()
        let id = targetDisplayID
        let cached = cachedDisplayBounds
        let lastRefresh = lastBoundsRefreshNanos
        displayLock.unlock()

        // 高频鼠标移动（125–1000Hz）缓存显示器矩形 500ms，避免每次事件都做 WindowServer IPC
        if lastRefresh != 0 && now >= lastRefresh && (now - lastRefresh) < 500_000_000 {
            return cached
        }

        let resolved: CGRect
        if id != 0 {
            let bounds = CGDisplayBounds(id)
            resolved = bounds.isEmpty ? CGDisplayBounds(CGMainDisplayID()) : bounds
        } else {
            resolved = CGDisplayBounds(CGMainDisplayID())
        }

        displayLock.lock()
        if targetDisplayID == id {
            cachedDisplayBounds = resolved
            lastBoundsRefreshNanos = now
        }
        displayLock.unlock()
        return resolved
    }

    static func mappedPoint(normalizedX: Double?, normalizedY: Double?, screenFrame: CGRect) -> CGPoint {
        let rawX = normalizedX ?? 0
        let rawY = normalizedY ?? 0
        let nx = rawX.isNaN ? 0 : min(max(rawX, 0), 1)
        let ny = rawY.isNaN ? 0 : min(max(rawY, 0), 1)
        return CGPoint(x: screenFrame.minX + nx * screenFrame.width,
                       y: screenFrame.minY + ny * screenFrame.height)
    }

    func mapNormalizedPoint(x: Double, y: Double) -> CGPoint {
        Self.mappedPoint(normalizedX: x, normalizedY: y, screenFrame: activeDisplayBounds())
    }

    func requestAccessibility() {
        // 注意：Swift 6 下 kAXTrustedCheckOptionPrompt 是全局 var，直接用它的字符串值更安全
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    func releaseAll() {
        let point = lastPoint ?? CGPoint(x: screenFrame.midX, y: screenFrame.midY)
        if leftDown {
            leftDown = false
            CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)?
                .post(tap: .cghidEventTap)
        }
        if rightDown {
            rightDown = false
            CGEvent(mouseEventSource: source, mouseType: .rightMouseUp, mouseCursorPosition: point, mouseButton: .right)?
                .post(tap: .cghidEventTap)
        }
        if otherDown {
            otherDown = false
            CGEvent(mouseEventSource: source, mouseType: .otherMouseUp, mouseCursorPosition: point, mouseButton: .center)?
                .post(tap: .cghidEventTap)
        }
        flags = []
        lastPoint = nil
    }

    func handle(_ message: ControlMessage) {
        screenFrame = activeDisplayBounds()
        switch message.type {
        case Msg.mouse:
            move(message)
        case Msg.button:
            button(message)
        case Msg.scroll:
            scroll(message)
        case Msg.key:
            key(message)
        default:
            break
        }
    }

    // MARK: 坐标还原

    private func location(_ message: ControlMessage) -> CGPoint {
        Self.mappedPoint(normalizedX: message.x, normalizedY: message.y, screenFrame: screenFrame)
    }

    // MARK: 鼠标

    private func move(_ message: ControlMessage) {
        let point = location(message)
        let dx = lastPoint.map { Int64((point.x - $0.x).rounded()) } ?? 0
        let dy = lastPoint.map { Int64((point.y - $0.y).rounded()) } ?? 0
        lastPoint = point

        let type: CGEventType
        let button: CGMouseButton
        if leftDown {
            type = .leftMouseDragged
            button = .left
        } else if rightDown {
            type = .rightMouseDragged
            button = .right
        } else if otherDown {
            type = .otherMouseDragged
            button = .center
        } else {
            type = .mouseMoved
            button = .left
        }
        guard let event = CGEvent(mouseEventSource: source,
                                  mouseType: type,
                                  mouseCursorPosition: point,
                                  mouseButton: button) else { return }
        event.setIntegerValueField(.mouseEventDeltaX, value: dx)
        event.setIntegerValueField(.mouseEventDeltaY, value: dy)
        event.flags = flags
        event.post(tap: .cghidEventTap)
    }

    private func button(_ message: ControlMessage) {
        let point = location(message)
        lastPoint = point
        let index = message.button ?? 0
        let down = message.down ?? false
        let clicks = Int64(max(message.count ?? 1, 1))

        let type: CGEventType
        let button: CGMouseButton
        switch index {
        case 0:
            type = down ? .leftMouseDown : .leftMouseUp
            button = .left
            leftDown = down
        case 1:
            type = down ? .rightMouseDown : .rightMouseUp
            button = .right
            rightDown = down
        default:
            type = down ? .otherMouseDown : .otherMouseUp
            button = .center
            otherDown = down
        }

        guard let event = CGEvent(mouseEventSource: source,
                                  mouseType: type,
                                  mouseCursorPosition: point,
                                  mouseButton: button) else { return }
        event.setIntegerValueField(.mouseEventClickState, value: clicks)
        event.flags = flags
        event.post(tap: .cghidEventTap)
    }

    private func scroll(_ message: ControlMessage) {
        let dx = Int32((message.dx ?? 0).rounded())
        let dy = Int32((message.dy ?? 0).rounded())
        guard dx != 0 || dy != 0 else { return }
        // 若方向相反，把 dy/dx 取负即可（不同系统的自然滚动方向差异）
        CGEvent(scrollWheelEvent2Source: source,
                units: .pixel,
                wheelCount: 2,
                wheel1: dy,
                wheel2: dx,
                wheel3: 0)?
            .post(tap: .cghidEventTap)
    }

    // MARK: 键盘

    var onCopyShortcut: (() -> Void)?

    private static let modifierKeyCodes: Set<UInt16> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]

    static func eventTypeForKey(keyCode: UInt16, down: Bool) -> CGEventType {
        if modifierKeyCodes.contains(keyCode) {
            return .flagsChanged
        }
        return down ? .keyDown : .keyUp
    }

    private func key(_ message: ControlMessage) {
        guard let keyCode = message.keyCode else { return }
        if let raw = message.flags {
            flags = Self.cgFlags(from: raw)
        }
        let down = message.down ?? false
        guard let event = CGEvent(keyboardEventSource: source,
                                 virtualKey: CGKeyCode(keyCode),
                                 keyDown: down) else { return }
        event.type = Self.eventTypeForKey(keyCode: keyCode, down: down)
        event.flags = flags
        event.post(tap: .cghidEventTap)

        // 被控端刚按完 Cmd+C (8) 或 Cmd+X (7) 时提前触发一次剪贴板检查，回切主控端即刻可贴
        if flags.contains(.maskCommand), (keyCode == 8 || keyCode == 7) {
            onCopyShortcut?()
        }
    }

    static let deviceDependentModifierMask: UInt64 = 0x0000_207F

    static func cgFlags(from raw: UInt64) -> CGEventFlags {
        let flags = NSEvent.ModifierFlags(rawValue: UInt(raw))
        var result: CGEventFlags = []
        if flags.contains(.shift) { result.insert(.maskShift) }
        if flags.contains(.control) { result.insert(.maskControl) }
        if flags.contains(.option) { result.insert(.maskAlternate) }
        if flags.contains(.command) { result.insert(.maskCommand) }
        if flags.contains(.capsLock) { result.insert(.maskAlphaShift) }
        if flags.contains(.function) { result.insert(.maskSecondaryFn) }
        let deviceBits = raw & deviceDependentModifierMask
        if deviceBits != 0 {
            result = CGEventFlags(rawValue: result.rawValue | deviceBits)
        }
        return result
    }
}
