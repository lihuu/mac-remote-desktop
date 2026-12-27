//
//  ClientSession.swift
//  MacRemoteDesktop
//
//  主控端编排：
//    · TCP 控制连接（键鼠 + 心跳，Nagle 关闭）
//    · TCP 视频连接（零拷贝直读 CMBlockBuffer → CMSampleBuffer → AVSampleBufferDisplayLayer 硬解上屏）
//    · 统计真实 FPS / 端到端延迟 / 码率
//

import Foundation
import AppKit
import Network
import CryptoKit
@preconcurrency import AVFoundation
import CoreMedia

private struct SendableBox<T>: @unchecked Sendable {
    let value: T
}

/// 定长环形采样窗口：O(capacity) 内存，只在取百分位时排序一次（1 秒一次、256 个样本足够快）。
struct RollingPercentiles {
    private let capacity: Int
    private var samples: [Double] = []
    private var writeIndex = 0

    init(capacity: Int = 256) {
        self.capacity = max(capacity, 1)
        samples.reserveCapacity(self.capacity)
    }

    var count: Int { samples.count }

    mutating func add(_ value: Double) {
        // 非有限值（nan/inf）会污染排序结果，直接丢弃
        guard value.isFinite else { return }
        if samples.count < capacity {
            samples.append(value)
        } else {
            samples[writeIndex] = value
            writeIndex = (writeIndex + 1) % capacity
        }
    }

    mutating func reset() {
        samples.removeAll(keepingCapacity: true)
        writeIndex = 0
    }

    /// p ∈ 0...1；空窗口返回 0。用线性插值，样本数 = 1 时直接返回该样本。
    func percentile(_ p: Double) -> Double {
        guard !samples.isEmpty else { return 0 }
        guard samples.count > 1 else { return samples[0] }
        let clamped = min(max(p.isFinite ? p : 0, 0), 1)
        let sorted = samples.sorted()
        let position = clamped * Double(sorted.count - 1)
        let lower = Int(position)
        let upper = min(lower + 1, sorted.count - 1)
        let weight = position - Double(lower)
        return sorted[lower] + (sorted[upper] - sorted[lower]) * weight
    }
}

/// 高频鼠标移动合批器（只在 `ClientSession.queue` 上使用）：
/// 将 250–1000Hz 鼠标移动事件按最小发送间隔（默认 4ms = 250Hz）合并为最新坐标；
/// 点击/滚轮/按键到来前立即刷出待发移动，保证事件顺序绝对准确且零点击延迟。
struct MouseMoveCoalescer {
    enum EnqueueAction: Equatable {
        case sendNow
        case scheduleFlush(afterNanos: UInt64)
        case coalesced
    }

    static let defaultMinIntervalNanos: UInt64 = 4_000_000

    private(set) var pendingMove: ControlMessage?
    private(set) var lastSentNanos: UInt64 = 0
    private(set) var timerScheduled = false

    mutating func enqueueMove(
        _ message: ControlMessage,
        nowNanos: UInt64,
        minIntervalNanos: UInt64 = defaultMinIntervalNanos
    ) -> EnqueueAction {
        if !timerScheduled && (lastSentNanos == 0 || (nowNanos >= lastSentNanos && nowNanos - lastSentNanos >= minIntervalNanos)) {
            pendingMove = nil
            lastSentNanos = nowNanos
            return .sendNow
        }
        pendingMove = message
        if !timerScheduled {
            timerScheduled = true
            let elapsed = nowNanos >= lastSentNanos ? (nowNanos - lastSentNanos) : 0
            let delay = elapsed < minIntervalNanos ? (minIntervalNanos - elapsed) : minIntervalNanos
            return .scheduleFlush(afterNanos: delay)
        }
        return .coalesced
    }

    mutating func takeScheduledFlush(nowNanos: UInt64) -> ControlMessage? {
        timerScheduled = false
        guard let move = pendingMove else { return nil }
        pendingMove = nil
        lastSentNanos = nowNanos
        return move
    }

    mutating func takePendingBeforeNonMove(nowNanos: UInt64) -> ControlMessage? {
        guard let move = pendingMove else { return nil }
        pendingMove = nil
        timerScheduled = false
        lastSentNanos = nowNanos
        return move
    }

    mutating func reset() {
        pendingMove = nil
        lastSentNanos = 0
        timerScheduled = false
    }
}

final class ClientSession: @unchecked Sendable {

    var onStats: ((StreamStats) -> Void)?
    var onConnected: ((String) -> Void)?
    var onAuthenticatedPeer: ((String) -> Void)?
    var onDisconnected: ((String?) -> Void)?
    var onReconnecting: ((String) -> Void)?
    var onCursorShape: ((NSCursor?) -> Void)?
    /// 被控端把光标烧进视频时回调 true：主控端要隐藏本地光标，避免出现两个指针。
    var onCursorInVideo: ((Bool) -> Void)?
    /// 被控端停在登录界面时回调 true；登录结果回调 (成功, 错误信息)。
    var onSecureDesktop: ((Bool) -> Void)?
    var onLoginResult: ((Bool, String?) -> Void)?
    private(set) var remoteCursorInVideo = false
    var onFileTransferState: ((FileTransferState) -> Void)?
    var onPairingPrompt: ((ClientPairingPrompt?) -> Void)?
    var onPairingError: ((String?) -> Void)?
    var onTrustedPeersChanged: (() -> Void)?

    private let identityStore: DeviceIdentityStoring
    private let trustedPeerStore: TrustedPeerStoring
    private let encryptTransportProvider: @Sendable () -> Bool

    private enum AuthPhase {
        case idle
        case awaitingChallenge(
            clientNonce: Data,
            clientEphemeralPriv: Curve25519.KeyAgreement.PrivateKey,
            wantEncryption: Bool
        )
        case awaitingResult(
            hostPubKey: Data,
            hostName: String,
            hostFingerprint: String,
            sasCode: String,
            sessionKey: Data,
            useEncryption: Bool,
            isBridge: Bool,
            usedPin: Bool,
            pinAvailable: Bool
        )
        case authenticated
    }

    init(
        identityStore: DeviceIdentityStoring = FileDeviceIdentityStore(),
        trustedPeerStore: TrustedPeerStoring = FileTrustedPeerStore(),
        encryptTransportProvider: @escaping @Sendable () -> Bool = { false }
    ) {
        self.identityStore = identityStore
        self.trustedPeerStore = trustedPeerStore
        self.encryptTransportProvider = encryptTransportProvider
    }

    private let queue = DispatchQueue(label: "macrd.client.net", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "macrd.client.audio", qos: .userInteractive)
    private let clipboard = ClipboardMonitor()
    private let audioPlayer = AudioOutputPlayer()
    private let controlEncoder = JSONEncoder()
    private let controlDecoder = JSONDecoder()

    private var control: NWConnection?
    private var video: NWConnection?
    private var audioConnection: NWConnection?
    private var controlFramer = MessageFramer()
    private var format: CMVideoFormatDescription?
    private var authPhase: AuthPhase = .idle
    private var controlSendCipher: SessionAESGCMCipher?
    private var controlRecvCipher: SessionAESGCMCipher?
    private var videoCipher: SessionAESGCMCipher?
    private var audioCipher: SessionAESGCMCipher?
    private var activeSessionToken: Data?
    private var activeSessionKey: Data?
    private var activeUseEncryption = false

    private var statsTimer: DispatchSourceTimer?
    private var pingTimer: DispatchSourceTimer?
    private var wakeTimer: DispatchSourceTimer?
    private var connectTimer: DispatchSourceTimer?
    private var videoConnectTimer: DispatchSourceTimer?
    private var audioConnectTimer: DispatchSourceTimer?
    private var bridgeProbe: NWConnection?
    private var bridgeProbeTimer: DispatchSourceTimer?
    private var hasProbedBridge = false

    // 统计（仅在 queue 上读写）
    private var routeLabel = ""
    private var clockOffset: Double = 0          // 被控端时间 ≈ 本机时间 + offset
    /// 心跳至少成功对齐过一次时钟才敢算延迟：offset 本身可能合法地接近 0
    private var clockSynced = false
    private var frameCount = 0
    private var byteCount = 0
    /// 日志节流：每 5 个统计窗口（≈5s）落一条 stats 日志
    private var statsLogTick = 0
    // 被控端上报的采集/编码积压遥测（只在 queue 上读写）
    private var hostPendingFrames = 0
    private var hostInFlightFrames = 0
    private var hostBackpressureDrops = 0
    private var hostCaptureFPS: Double = 0
    private var hostCPUPercent: Double = 0
    private var hostMemoryMB: Double = 0
    private let resourceSampler = ProcessResourceSampler()

    /// 上屏/丢弃计数与延迟窗口：
    /// 计数在主线程写（CALayer 入队 / 渲染层拒收），延迟窗口在接收队列写，统一用 metricsLock 保护。
    private struct RenderMetrics {
        var endToEnd = RollingPercentiles(capacity: 256)
        var encode = RollingPercentiles(capacity: 256)
        var network = RollingPercentiles(capacity: 256)
        /// 真正入队上屏的帧数
        var rendered = 0
        /// 参考链不连续（含解码器 flush / 背压丢帧）被丢弃
        var droppedChain = 0
        /// 渲染层拒收（requiresFlush / 不再 ready）被动丢帧
        var droppedRenderer = 0
        /// 显示层还没挂上（窗口重建中）导致无处上屏
        var droppedNoLayer = 0
        /// CADisplayLink 的 vsync 次数：用来算真实刷新率
        var displayTicks = 0
    }

    private let metricsLock = NSLock()
    private var metrics = RenderMetrics()
    private var windowStart = Date()
    private var cachedConfigSignature: Data?
    private var remoteWidth = 0
    private var remoteHeight = 0
    private var clientScreenInfo: (width: Int, height: Int, scale: Double, refreshHz: Int)?
    private var constantFPS = false
    private var viewportPaused = false
    private var cachedDisplayHz: Double = 0
    private var mouseCoalescer = MouseMoveCoalescer()
    private var mouseFlushTimer: DispatchSourceTimer?
    private var lastFrameID: UInt32 = 0
    private var lastRenderedFrameID: UInt32?
    private var lastRenderPTSMicros: UInt64 = 0
    private var awaitingKeyframe = true
    private var lastKeyframeRequest = Date.distantPast
    private enum ReconnectTarget {
        case endpoint(NWEndpoint, label: String)
        case hostPort(host: String, port: UInt16, fallbackPorts: [UInt16])
    }

    static let maxReconnectAttempts = 3
    static let postLoginMaxReconnectAttempts = 8

    static func reconnectDelaySeconds(
        attempt: Int,
        maxAttempts: Int = maxReconnectAttempts,
        postLoginHandoff: Bool = false
    ) -> TimeInterval? {
        guard maxAttempts > 0, attempt >= 1, attempt <= maxAttempts else { return nil }
        let delay = pow(2.0, Double(attempt - 1))
        return postLoginHandoff ? min(2.0, delay) : delay
    }

    static func shouldAutoReconnect(
        userInitiatedDisconnect: Bool,
        fatalAuthFailure: Bool,
        hasReconnectTarget: Bool,
        attempt: Int,
        maxAttempts: Int = maxReconnectAttempts
    ) -> Bool {
        !userInitiatedDisconnect && !fatalAuthFailure && hasReconnectTarget && attempt >= 0 && attempt < maxAttempts
    }

    private var reconnectTarget: ReconnectTarget?
    private var reconnectAttempts = 0
    private var postLoginHandoffPending = false
    private var userInitiatedDisconnect = false
    private var fatalAuthFailure = false
    private var receivedFirstFrame = false
    private var controlConnected = false
    private var activeTargetLabel = ""
    private var pendingHostFallback: (host: String, ports: [UInt16])?
    private let fileEndpointLock = NSLock()
    private var activeFileEndpoint: (host: String, port: UInt16)?
    private var fileTransferState = FileTransferState()
    private var activeFileJob: ClientFileTransferJob?
    private var pendingFileDrops: [(urls: [URL], dropX: Double, dropY: Double)] = []
    private var fileResultDismissTimer: DispatchSourceTimer?

    var canSendFiles: Bool {
        fileEndpointLock.lock()
        defer { fileEndpointLock.unlock() }
        return activeFileEndpoint != nil
    }

    /// 只在主线程读写
    private var displayLayer: AVSampleBufferDisplayLayer?
    private var mainAwaitingKeyframe = true

    /// 远端画面尺寸（只读，主线程更新）：用于鼠标坐标扣掉 letterbox 黑边
    private(set) var remoteSize: CGSize = .zero
    /// 远端系统光标（只读，主线程更新）：用于同步宿主端的文本 I-beam / 手型 / 缩放等光标
    private(set) var currentRemoteCursor: NSCursor?

    private var sentCounts: [String: Int] = [:]

    static func nowMicros() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds / 1000
    }

    // MARK: - 连接 / 断开

    func connect(to endpoint: NWEndpoint) {
        queue.async { [weak self] in
            guard let self else { return }
            let label = Self.describeEndpoint(endpoint)
            self.reconnectTarget = .endpoint(endpoint, label: label)
            self.userInitiatedDisconnect = false
            self.fatalAuthFailure = false
            self.reconnectAttempts = 0
            self.wakeTimer?.cancel()
            self.wakeTimer = nil
            self.pendingHostFallback = nil
            self.startControlConnection(to: endpoint, label: label)
        }
    }

    /// 不走 Bonjour，直接按 IP 连接（本地网络权限只拦了 mDNS 广播时的兜底方案）
    func connect(host: String, port: UInt16, fallbackPorts: [UInt16] = []) {
        queue.async { [weak self] in
            guard let self, let nwPort = NWEndpoint.Port(rawValue: port) else { return }
            self.reconnectTarget = .hostPort(host: host, port: port, fallbackPorts: fallbackPorts)
            self.userInitiatedDisconnect = false
            self.fatalAuthFailure = false
            self.reconnectAttempts = 0
            self.wakeTimer?.cancel()
            self.wakeTimer = nil
            self.pendingHostFallback = fallbackPorts.isEmpty ? nil : (host, fallbackPorts)
            self.startControlConnection(to: .hostPort(host: NWEndpoint.Host(host), port: nwPort),
                                        label: "\(host):\(port)")
        }
    }

    private func startControlConnection(to endpoint: NWEndpoint, label: String) {
        wakeTimer?.cancel()
        wakeTimer = nil
        teardown()
        activeTargetLabel = label
        controlConnected = false
        hasProbedBridge = false

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true               // 关键：不要让小包被攒起来
        tcpOptions.enableKeepalive = true
        tcpOptions.connectionTimeout = 5
        let parameters = NWParameters(tls: nil, tcp: tcpOptions)

        let connection = NWConnection(to: endpoint, using: parameters)
        control = connection
        startConnectWatchdog(label: label)
        attachControlHandlers(connection, label: label)
        connection.start(queue: queue)

        windowStart = Date()
        startStatsTimer()
    }

    private func attachControlHandlers(_ connection: NWConnection, label: String) {
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.control === connection else { return }
            switch state {
            case .ready:
                self.connectTimer?.cancel()
                self.connectTimer = nil
                self.controlConnected = true
                self.pendingHostFallback = nil
                self.receiveControl(connection)
                self.beginAuthHandshake(on: connection)
            case .failed(let error):
                if self.tryNextFallbackPortIfRefused(error) { return }
                self.finish("连接被控端失败（\(label)）：\(error.localizedDescription)")
            case .waiting(let error):
                MRDLog.log("client: control waiting (\(label)): \(error.localizedDescription)")
                if self.tryNextFallbackPortIfRefused(error) { return }
                if !self.controlConnected && error.isTerminalWaitError {
                    self.finish("无法连接到 \(label)：\(error.localizedDescription)\n请确认对端已开启「被控端」模式，且 IP / 端口正确。")
                }
            default:
                break
            }
        }
    }

    private func tryNextFallbackPortIfRefused(_ error: NWError) -> Bool {
        guard !controlConnected,
              error.isConnectionRefused,
              var fallback = pendingHostFallback,
              !fallback.ports.isEmpty else { return false }
        let nextPort = fallback.ports.removeFirst()
        pendingHostFallback = fallback.ports.isEmpty ? nil : fallback
        guard let nwPort = NWEndpoint.Port(rawValue: nextPort) else { return false }
        MRDLog.log("client: port refused, trying fallback \(fallback.host):\(nextPort)")
        let remaining = pendingHostFallback
        startControlConnection(to: .hostPort(host: NWEndpoint.Host(fallback.host), port: nwPort),
                               label: "\(fallback.host):\(nextPort)")
        pendingHostFallback = remaining
        return true
    }

    private func startConnectWatchdog(label: String) {
        connectTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 6.0)
        timer.setEventHandler { [weak self] in
            guard let self, !self.controlConnected, self.control != nil else { return }
            self.finish("连接超时（\(label)），请检查对端是否在线以及雷雳/局域网 IP 是否变化。")
        }
        timer.resume()
        connectTimer = timer
    }

    private static func describeEndpoint(_ endpoint: NWEndpoint) -> String {
        switch endpoint {
        case .hostPort(let host, let port):
            return "\(host):\(port.rawValue)"
        case .service(let name, _, _, _):
            return name
        default:
            return "\(endpoint)"
        }
    }

    func disconnect() {
        queue.async {
            self.userInitiatedDisconnect = true
            self.reconnectTarget = nil
            self.reconnectAttempts = 0
            self.postLoginHandoffPending = false
            self.wakeTimer?.cancel()
            self.wakeTimer = nil
            self.pendingHostFallback = nil
            self.finish(nil)
        }
    }

    private func finish(_ message: String?) {
        pendingHostFallback = nil
        let isPostLogin = postLoginHandoffPending
        let maxAttempts = isPostLogin ? Self.postLoginMaxReconnectAttempts : Self.maxReconnectAttempts
        if let message,
           Self.shouldAutoReconnect(
               userInitiatedDisconnect: userInitiatedDisconnect,
               fatalAuthFailure: fatalAuthFailure,
               hasReconnectTarget: reconnectTarget != nil,
               attempt: reconnectAttempts,
               maxAttempts: maxAttempts
           ),
           reconnectTarget != nil {
            reconnectAttempts += 1
            let attempt = reconnectAttempts
            if let delay = Self.reconnectDelaySeconds(
                attempt: attempt,
                maxAttempts: maxAttempts,
                postLoginHandoff: isPostLogin
            ) {
                teardown()
                MRDLog.log("client: unexpected disconnect (\(message)), scheduling reconnect \(attempt)/\(maxAttempts) in \(Int(delay))s (postLogin=\(isPostLogin))")
                let statusText = isPostLogin
                    ? "Windows 正在进入桌面，\(Int(delay)) 秒后自动重连（\(attempt)/\(maxAttempts)）…"
                    : "连接已断开，\(Int(delay)) 秒后自动重连（\(attempt)/\(maxAttempts)）…"
                DispatchQueue.main.async {
                    self.mainAwaitingKeyframe = true
                    self.displayLayer?.sampleBufferRenderer.flush()
                    self.currentRemoteCursor = nil
                    self.onCursorShape?(nil)
                    // 断线后先恢复本地光标；重连成功会由新的 hello 再决定是否隐藏。
                    if self.remoteCursorInVideo {
                        self.remoteCursorInVideo = false
                        self.onCursorInVideo?(false)
                    }
                    self.onReconnecting?(statusText)
                }

                wakeTimer?.cancel()
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + delay)
                timer.setEventHandler { [weak self] in
                    guard let self else { return }
                    self.wakeTimer = nil
                    guard !self.userInitiatedDisconnect,
                          !self.fatalAuthFailure,
                          let target = self.reconnectTarget else { return }
                    switch target {
                    case .endpoint(let endpoint, let label):
                        self.pendingHostFallback = nil
                        self.startControlConnection(to: endpoint, label: label)
                    case .hostPort(let host, let port, let fallbackPorts):
                        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                            self.reconnectTarget = nil
                            self.finish("重连失败：无效端口 \(port)")
                            return
                        }
                        self.pendingHostFallback = fallbackPorts.isEmpty ? nil : (host, fallbackPorts)
                        self.startControlConnection(to: .hostPort(host: NWEndpoint.Host(host), port: nwPort),
                                                    label: "\(host):\(port)")
                    }
                }
                timer.resume()
                wakeTimer = timer
                return
            }
        }

        reconnectTarget = nil
        wakeTimer?.cancel()
        wakeTimer = nil
        teardown()
        DispatchQueue.main.async {
            self.mainAwaitingKeyframe = true
            self.displayLayer?.sampleBufferRenderer.flush()
            self.currentRemoteCursor = nil
            self.onCursorShape?(nil)
            if self.remoteCursorInVideo {
                self.remoteCursorInVideo = false
                self.onCursorInVideo?(false)
            }
            self.onDisconnected?(message)
        }
    }

    private func teardown() {
        control?.stateUpdateHandler = nil
        control?.cancel()
        control = nil
        video?.stateUpdateHandler = nil
        video?.cancel()
        video = nil
        audioPlayer.stop()
        audioQueue.async { [weak self] in
            self?.stopAudioOnAudioQueue()
        }
        bridgeProbe?.stateUpdateHandler = nil
        bridgeProbe?.cancel()
        bridgeProbe = nil

        statsTimer?.cancel()
        statsTimer = nil
        pingTimer?.cancel()
        pingTimer = nil
        mouseFlushTimer?.cancel()
        mouseFlushTimer = nil
        mouseCoalescer.reset()
        connectTimer?.cancel()
        connectTimer = nil
        videoConnectTimer?.cancel()
        videoConnectTimer = nil
        bridgeProbeTimer?.cancel()
        bridgeProbeTimer = nil
        clipboard.stop()
        clipboard.onLocalChange = nil
        fileEndpointLock.lock()
        activeFileEndpoint = nil
        fileEndpointLock.unlock()
        activeFileJob?.cancel()
        activeFileJob = nil
        pendingFileDrops.removeAll()
        fileResultDismissTimer?.cancel()
        fileResultDismissTimer = nil
        fileTransferState = FileTransferState()
        DispatchQueue.main.async { [weak self] in
            self?.onFileTransferState?(FileTransferState())
        }

        controlFramer.reset()
        authPhase = .idle
        controlSendCipher = nil
        controlRecvCipher = nil
        videoCipher = nil
        activeSessionToken = nil
        activeSessionKey = nil
        activeUseEncryption = false
        DispatchQueue.main.async {
            self.onPairingPrompt?(nil)
            self.onPairingError?(nil)
        }
        format = nil
        cachedConfigSignature = nil
        clockOffset = 0
        clockSynced = false
        routeLabel = ""
        frameCount = 0
        byteCount = 0
        hostPendingFrames = 0
        hostInFlightFrames = 0
        hostBackpressureDrops = 0
        hostCaptureFPS = 0
        hostCPUPercent = 0
        hostMemoryMB = 0
        resourceSampler.reset()
        metricsLock.lock()
        metrics = RenderMetrics()
        metricsLock.unlock()
        cachedDisplayHz = 0
        viewportPaused = false
        remoteWidth = 0
        remoteHeight = 0
        DispatchQueue.main.async { self.remoteSize = .zero }
        lastFrameID = 0
        lastRenderedFrameID = nil
        lastRenderPTSMicros = 0
        awaitingKeyframe = true
        receivedFirstFrame = false
        controlConnected = false
        windowStart = Date()
    }

    // MARK: - 渲染层挂载

    func attach(layer: AVSampleBufferDisplayLayer) {
        let box = SendableBox(value: layer)
        DispatchQueue.main.async {
            self.mainAwaitingKeyframe = true
            self.displayLayer = box.value
            box.value.sampleBufferRenderer.flush()
            self.queue.async {
                self.awaitingKeyframe = true
                self.lastRenderPTSMicros = 0
                self.requestKeyframeOnQueue(force: true)
            }
        }
    }

    /// 登录界面阶段：把账号密码发过去，由被控端调用 LogonUser 完成会话登录。
    func submitLogin(user: String, password: String, domain: String) {
        var message = ControlMessage(type: Msg.login)
        message.loginUser = user
        message.loginPassword = password
        message.loginDomain = domain.isEmpty ? nil : domain
        send(message)
    }

    func updateClientScreen(width: Int, height: Int, scale: Double, refreshHz: Int) {
        guard width > 0, height > 0 else { return }
        queue.async {
            self.clientScreenInfo = (width, height, scale, refreshHz)
            if self.control != nil {
                self.sendClientInfoOnQueue()
            }
        }
    }

    func invalidateDisplayHz() {
        queue.async {
            self.cachedDisplayHz = 0
        }
    }

    func setViewportPaused(_ paused: Bool) {
        queue.async { [weak self] in
            guard let self, self.viewportPaused != paused else { return }
            self.viewportPaused = paused
            if paused {
                self.awaitingKeyframe = true
                DispatchQueue.main.async {
                    self.mainAwaitingKeyframe = true
                }
            }
            guard self.control != nil else { return }
            var msg = ControlMessage(type: Msg.streamTuning)
            msg.streamPaused = paused
            self.sendOnQueue(msg)
            if !paused {
                self.requestKeyframeOnQueue(force: true)
            }
        }
    }

    func updateStreamTuning(constantFPS: Bool) {
        queue.async {
            self.constantFPS = constantFPS
            guard self.control != nil else { return }
            var msg = ControlMessage(type: Msg.streamTuning)
            msg.constantFPS = constantFPS
            self.sendOnQueue(msg)
        }
    }

    private func sendClientInfoOnQueue() {
        guard let info = clientScreenInfo else { return }
        var msg = ControlMessage(type: Msg.clientInfo)
        msg.pixelWidth = info.width
        msg.pixelHeight = info.height
        msg.scale = info.scale
        msg.refreshHz = info.refreshHz
        msg.constantFPS = constantFPS
        if viewportPaused {
            msg.streamPaused = true
        }
        sendOnQueue(msg)
    }

    func detach() {
        DispatchQueue.main.async {
            self.displayLayer?.sampleBufferRenderer.flush()
            self.displayLayer = nil
            self.currentRemoteCursor = nil
            self.onCursorShape?(nil)
            self.onCursorShape = nil
        }
    }

    // MARK: - 发送控制消息

    func send(_ message: ControlMessage) {
        queue.async {
            let nowNanos = DispatchTime.now().uptimeNanoseconds
            if message.type == Msg.mouse {
                switch self.mouseCoalescer.enqueueMove(message, nowNanos: nowNanos) {
                case .sendNow:
                    self.sendOnQueue(message)
                case .scheduleFlush(let afterNanos):
                    self.scheduleMouseFlushOnQueue(afterNanos: afterNanos)
                case .coalesced:
                    break
                }
                return
            }
            if let pendingMove = self.mouseCoalescer.takePendingBeforeNonMove(nowNanos: nowNanos) {
                self.mouseFlushTimer?.cancel()
                self.mouseFlushTimer = nil
                self.sendOnQueue(pendingMove)
            }
            self.sendOnQueue(message)
        }
    }

    private func scheduleMouseFlushOnQueue(afterNanos: UInt64) {
        mouseFlushTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .nanoseconds(Int(min(afterNanos, UInt64(Int.max)))))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.mouseFlushTimer = nil
            let nowNanos = DispatchTime.now().uptimeNanoseconds
            if let move = self.mouseCoalescer.takeScheduledFlush(nowNanos: nowNanos) {
                self.sendOnQueue(move)
            }
        }
        timer.resume()
        mouseFlushTimer = timer
    }

    func submitPairingCode(_ rawCode: String) {
        let code = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return }
        queue.async { [weak self] in
            guard let self else { return }
            if case .awaitingResult(let hostPub, let hostName, let hostFP, let sas, let key, let enc, let bridge, _, let pinAvail) = self.authPhase {
                self.authPhase = .awaitingResult(
                    hostPubKey: hostPub,
                    hostName: hostName,
                    hostFingerprint: hostFP,
                    sasCode: sas,
                    sessionKey: key,
                    useEncryption: enc,
                    isBridge: bridge,
                    usedPin: true,
                    pinAvailable: pinAvail
                )
            }
            DispatchQueue.main.async { self.onPairingError?(nil) }
            var msg = ControlMessage(type: Msg.authPinSubmit)
            msg.pairingCode = code
            self.sendOnQueue(msg)
        }
    }

    private func sendOnQueue(_ message: ControlMessage) {
        guard let payload = ControlMessageCodec.frameEncrypted(
            message,
            cipher: controlSendCipher,
            using: controlEncoder
        ) else { return }
        let n = (sentCounts[message.type] ?? 0) + 1
        sentCounts[message.type] = n
        if n <= 3 { MRDLog.log("client: send \(message.type) #\(n)") }
        control?.send(content: payload, completion: .idempotent)
    }

    private func beginAuthHandshake(on connection: NWConnection) {
        let priv = identityStore.loadOrCreatePrivateKey()
        let pub = priv.publicKey.rawRepresentation
        let nonce = AuthCrypto.randomBytes(16)
        let ephPriv = Curve25519.KeyAgreement.PrivateKey()
        let wantEncryption = encryptTransportProvider()
        authPhase = .awaitingChallenge(
            clientNonce: nonce,
            clientEphemeralPriv: ephPriv,
            wantEncryption: wantEncryption
        )

        var msg = ControlMessage(type: Msg.authInit)
        msg.clientPubKey = pub
        msg.clientName = Host.current().localizedName ?? "Mac"
        msg.clientNonce = nonce
        msg.clientEphemeralPubKey = ephPriv.publicKey.rawRepresentation
        msg.wantEncryption = wantEncryption
        sendOnQueue(msg)
    }

    private func requestKeyframe() {
        queue.async {
            self.requestKeyframeOnQueue()
        }
    }

    private func requestKeyframeOnQueue(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastKeyframeRequest) > 0.2 else { return }
        lastKeyframeRequest = now
        send(ControlMessage(type: Msg.keyframe))
    }

    // MARK: - 控制通道

    private func receiveControl(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self, weak connection] data, _, complete, error in
            guard let self, let connection, self.control === connection else { return }

            if let data, !data.isEmpty {
                for frame in self.controlFramer.append(data) {
                    guard let plaintext = ControlMessageCodec.openPayload(frame, cipher: self.controlRecvCipher) else {
                        self.finish("控制通道解密校验失败，已断开连接。")
                        return
                    }
                    self.handle(plaintext)
                }
            }
            if complete || error != nil || self.controlFramer.hasProtocolError {
                self.finish(error.map { "控制通道断开：\($0.localizedDescription)" })
                return
            }
            self.receiveControl(connection)
        }
    }

    private func handle(_ data: Data) {
        guard let message = try? controlDecoder.decode(ControlMessage.self, from: data) else { return }

        switch message.type {
        case Msg.authChallenge:
            handleAuthChallenge(message)
            return

        case Msg.authResult:
            handleAuthResult(message)
            return

        default:
            break
        }

        guard case .authenticated = authPhase else { return }

        switch message.type {
        case Msg.hello:
            // remoteCursorInVideo 在 main 线程读写：makeNSView 会在主线程读它补初值，
            // 这里统一切主线程赋值 + 回调，避免视图挂载时读到半更新的状态。
            if let secure = message.secureDesktop {
                MRDLog.log("client: hello secureDesktop=\(secure)")
                if !secure {
                    postLoginHandoffPending = false
                }
                DispatchQueue.main.async { [weak self] in
                    self?.onSecureDesktop?(secure)
                }
            } else {
                postLoginHandoffPending = false
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, let embedded = message.cursorInVideo,
                      self.remoteCursorInVideo != embedded else { return }
                self.remoteCursorInVideo = embedded
                MRDLog.log("client: hello cursorInVideo=\(embedded)，本地光标\(embedded ? "隐藏（用视频内光标）" : "显示")")
                self.onCursorInVideo?(embedded)
            }
            guard let host = message.host, let port = message.udpPort else { return }
            let name = message.name ?? host
            let filePort = message.filePort
            let audioPort = message.audioPort
            // 若当前控制通道不是雷雳网桥 (bridge*)，但双方都有可用雷雳网桥 IP，尝试 350ms 内无感升级控制+视频全链路到雷雳网桥
            if let currentControl = control,
               !Self.isConnectionUsingBridge(currentControl),
               !hasProbedBridge,
               let bridgeIP = message.candidates?.first(where: { $0.kind == "thunderbolt" })?.host,
               NetworkInterfaces.availableIPv4().contains(where: { $0.isBridge }) {
                hasProbedBridge = true
                probeAndPromoteThunderbolt(bridgeHost: bridgeIP,
                                           controlPort: message.controlPort ?? Config.controlPort,
                                           fallbackVideoHost: host,
                                           fallbackVideoPort: port,
                                           fallbackFilePort: filePort,
                                           fallbackAudioPort: audioPort,
                                           displayName: name)
                return
            }
            completeHelloAndStartVideo(host: host, port: port, filePort: filePort, audioPort: audioPort, name: name)

        case Msg.pong:
            guard let sent = message.t, let hostTime = message.h else { return }
            let now = Self.nowMicros()
            guard now >= sent else { return }
            let rtt = Double(now - sent)
            // 假设往返对称：被控端时钟 ≈ 本机时钟 + offset
            clockOffset = Double(hostTime) + rtt / 2 - Double(now)
            clockSynced = true

        case Msg.loginResult:
            let ok = message.loginOk ?? false
            let error = message.loginError
            if ok {
                postLoginHandoffPending = true
                reconnectAttempts = 0
            }
            MRDLog.log("client: loginResult ok=\(ok) error=\(error ?? "-")")
            DispatchQueue.main.async { [weak self] in
                self?.onLoginResult?(ok, error)
            }

        case Msg.hostStats:
            // 被控端每 0.5s 广播一条积压遥测；缺字段（旧版本）时保留上次已知值
            if let pending = message.pendingFrames { hostPendingFrames = pending }
            if let inFlight = message.inFlightFrames { hostInFlightFrames = inFlight }
            if let dropped = message.backpressureDrops { hostBackpressureDrops = Int(clamping: dropped) }
            if let fps = message.captureFPS { hostCaptureFPS = fps }
            if let cpu = message.hostCPUPercent, cpu.isFinite { hostCPUPercent = max(cpu, 0) }
            if let mem = message.hostMemoryMB, mem.isFinite { hostMemoryMB = max(mem, 0) }

        case Msg.clipboard:
            clipboard.applyRemote(message)

        case Msg.cursorShape:
            let png = message.cursorPNG
            let w = message.cursorWidth
            let h = message.cursorHeight
            let hx = message.hotSpotX
            let hy = message.hotSpotY
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let cursor = CursorShapeBuilder.makeCursor(
                    pngData: png,
                    width: w,
                    height: h,
                    hotSpotX: hx,
                    hotSpotY: hy
                )
                self.currentRemoteCursor = cursor
                self.onCursorShape?(cursor)
            }

        default:
            break
        }
    }

    func setAudioMuted(_ muted: Bool) {
        audioPlayer.setMuted(muted)
    }

    func syncClipboardNow() {
        clipboard.triggerImmediateCheck(afterDelay: 0.02)
    }

    private func completeHelloAndStartVideo(host: String, port: UInt16, filePort: UInt16?, audioPort: UInt16?, name: String) {
        reconnectAttempts = 0
        routeLabel = Self.describeRoute(for: control, remoteHostFallback: host)
        fileEndpointLock.lock()
        activeFileEndpoint = filePort.map { (host, $0) }
        fileEndpointLock.unlock()
        clipboard.onLocalChange = { [weak self] msg in
            self?.send(msg)
        }
        clipboard.start()
        clipboard.triggerImmediateCheck(afterDelay: 0.08)
        sendClientInfoOnQueue()
        startVideo(host: host, port: port)
        if let audioPort, let token = activeSessionToken {
            let key = activeSessionKey
            let encrypted = activeUseEncryption
            audioQueue.async { [weak self] in
                self?.startAudioOnAudioQueue(
                    host: host,
                    port: audioPort,
                    token: token,
                    sessionKey: key,
                    useEncryption: encrypted
                )
            }
        }
        emitStatsSnapshot()
        DispatchQueue.main.async { self.onConnected?(name) }
    }

    static func shouldProbeBridgeBeforePairing(
        authStatus: String?,
        isConnectionOverBridge: Bool,
        hasProbedBridge: Bool,
        bridgeHost: String?,
        localHasBridge: Bool
    ) -> Bool {
        authStatus == "pendingPairing"
            && !isConnectionOverBridge
            && !hasProbedBridge
            && !(bridgeHost ?? "").isEmpty
            && localHasBridge
    }

    private func probeAndPromoteThunderbolt(bridgeHost: String,
                                            controlPort: UInt16,
                                            fallbackVideoHost: String,
                                            fallbackVideoPort: UInt16,
                                            fallbackFilePort: UInt16?,
                                            fallbackAudioPort: UInt16?,
                                            displayName: String) {
        probeBridgeAndSwitch(bridgeHost: bridgeHost, controlPort: controlPort) { [weak self] in
            self?.completeHelloAndStartVideo(
                host: fallbackVideoHost,
                port: fallbackVideoPort,
                filePort: fallbackFilePort,
                audioPort: fallbackAudioPort,
                name: displayName
            )
        }
    }

    private func probeBridgeAndSwitch(
        bridgeHost: String,
        controlPort: UInt16,
        onFallback: @escaping () -> Void
    ) {
        guard let nwPort = NWEndpoint.Port(rawValue: controlPort) else {
            onFallback()
            return
        }
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        tcpOptions.connectionTimeout = 1
        let probe = NWConnection(to: .hostPort(host: NWEndpoint.Host(bridgeHost), port: nwPort),
                                 using: NWParameters(tls: nil, tcp: tcpOptions))
        bridgeProbe = probe

        var finished = false
        let fallback = { [weak self] in
            guard let self, !finished else { return }
            finished = true
            self.bridgeProbeTimer?.cancel()
            self.bridgeProbeTimer = nil
            self.bridgeProbe?.stateUpdateHandler = nil
            self.bridgeProbe?.cancel()
            self.bridgeProbe = nil
            onFallback()
        }

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.35)
        timer.setEventHandler(handler: fallback)
        timer.resume()
        bridgeProbeTimer = timer

        probe.stateUpdateHandler = { [weak self, weak probe] state in
            guard let self, let probe, self.bridgeProbe === probe, !finished else { return }
            switch state {
            case .ready:
                finished = true
                self.bridgeProbeTimer?.cancel()
                self.bridgeProbeTimer = nil
                self.bridgeProbe = nil
                let oldControl = self.control
                self.control = probe
                self.controlFramer.reset()
                self.controlSendCipher = nil
                self.controlRecvCipher = nil
                self.authPhase = .idle
                oldControl?.stateUpdateHandler = nil
                oldControl?.cancel()
                self.attachControlHandlers(probe, label: "\(bridgeHost):\(controlPort)")
                self.receiveControl(probe)
                self.beginAuthHandshake(on: probe)
                MRDLog.log("client: promoted route to Thunderbolt bridge \(bridgeHost):\(controlPort)")
            case .failed, .waiting:
                fallback()
            default:
                break
            }
        }
        probe.start(queue: queue)
    }

    private static func isConnectionUsingBridge(_ connection: NWConnection) -> Bool {
        if let ifaces = connection.currentPath?.availableInterfaces,
           ifaces.contains(where: { $0.name.hasPrefix("bridge") }) {
            return true
        }
        if let endpoint = connection.currentPath?.remoteEndpoint,
           case let .hostPort(host, _) = endpoint,
           "\(host)".hasPrefix("169.254.") {
            return true
        }
        return false
    }

    private static func describeRoute(for connection: NWConnection?, remoteHostFallback: String) -> String {
        guard let connection, let path = connection.currentPath else {
            return remoteHostFallback.hasPrefix("169.254.") ? "雷雳 · \(remoteHostFallback)" : remoteHostFallback
        }
        let iface = path.availableInterfaces.first
        let ifaceName = iface?.name ?? ""
        var remoteHost = remoteHostFallback
        if let endpoint = path.remoteEndpoint, case let .hostPort(host, _) = endpoint {
            let raw = "\(host)"
            if !raw.isEmpty { remoteHost = raw.split(separator: "%").first.map(String.init) ?? raw }
        }
        if ifaceName.hasPrefix("bridge") || remoteHost.hasPrefix("169.254.") {
            return "雷雳 \(ifaceName.isEmpty ? "bridge0" : ifaceName) · \(remoteHost)"
        }
        if iface?.type == .wifi {
            return "Wi-Fi \(ifaceName) · \(remoteHost)"
        }
        if iface?.type == .wiredEthernet {
            return "有线 \(ifaceName) · \(remoteHost)"
        }
        return ifaceName.isEmpty ? remoteHost : "\(ifaceName) · \(remoteHost)"
    }

    // MARK: - 视频通道（专用 TCP 流）

    private func startVideo(host: String, port: UInt16) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }

        video?.stateUpdateHandler = nil
        video?.cancel()
        videoConnectTimer?.cancel()

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        tcpOptions.connectionTimeout = 5
        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        let connection = NWConnection(to: .hostPort(host: NWEndpoint.Host(host), port: nwPort),
                                      using: parameters)
        video = connection
        receivedFirstFrame = false

        let vTimer = DispatchSource.makeTimerSource(queue: queue)
        vTimer.schedule(deadline: .now() + 5.5)
        vTimer.setEventHandler { [weak self, weak connection] in
            guard let self, let connection, self.video === connection else { return }
            self.finish("视频通道连接超时（\(host):\(port)），请检查两台设备的网络连接。")
        }
        vTimer.resume()
        videoConnectTimer = vTimer

        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.video === connection else { return }
            switch state {
            case .ready:
                self.videoConnectTimer?.cancel()
                self.videoConnectTimer = nil
                guard let token = self.activeSessionToken,
                      let preamble = StreamAuthPreamble.encode(token: token) else {
                    self.finish("缺少视频会话鉴权令牌")
                    return
                }
                if self.activeUseEncryption, let key = self.activeSessionKey {
                    self.videoCipher = SessionAESGCMCipher(sessionKey: key, channel: "VIDEO", isHost: false)
                } else {
                    self.videoCipher = nil
                }
                self.routeLabel = Self.describeRoute(for: connection, remoteHostFallback: host)
                self.emitStatsSnapshot()
                MRDLog.log("client: video TCP ready (\(host):\(port)) route=\(self.routeLabel) encrypted=\(self.activeUseEncryption)")
                connection.send(content: preamble, completion: .contentProcessed { [weak self, weak connection] error in
                    guard let self, let connection, self.video === connection else { return }
                    if let error {
                        self.finish("发送视频鉴权头失败：\(error.localizedDescription)")
                        return
                    }
                    self.receiveVideoHeader()
                })
            case .failed(let error):
                self.finish("视频通道失败（\(host):\(port)）：\(error.localizedDescription)")
            case .waiting(let error):
                MRDLog.log("client: video waiting (\(host):\(port)): \(error.localizedDescription)")
                if error.isTerminalWaitError {
                    self.finish("视频通道无法连接（\(host):\(port)）：\(error.localizedDescription)")
                }
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    // MARK: - 音频通道（独立 TCP 流 + 20ms 抖动缓冲）

    private func stopAudioOnAudioQueue() {
        audioConnectTimer?.cancel()
        audioConnectTimer = nil
        audioConnection?.stateUpdateHandler = nil
        audioConnection?.cancel()
        audioConnection = nil
        audioCipher = nil
        audioPlayer.stop()
    }

    private func startAudioOnAudioQueue(
        host: String,
        port: UInt16,
        token: Data,
        sessionKey: Data?,
        useEncryption: Bool
    ) {
        guard let nwPort = NWEndpoint.Port(rawValue: port),
              let preamble = StreamAuthPreamble.encode(token: token) else {
            return
        }

        stopAudioOnAudioQueue()

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        tcpOptions.connectionTimeout = 5
        let connection = NWConnection(
            to: .hostPort(host: NWEndpoint.Host(host), port: nwPort),
            using: NWParameters(tls: nil, tcp: tcpOptions)
        )
        audioConnection = connection

        let timer = DispatchSource.makeTimerSource(queue: audioQueue)
        timer.schedule(deadline: .now() + 5.5)
        timer.setEventHandler { [weak self, weak connection] in
            guard let self, let connection, self.audioConnection === connection else { return }
            MRDLog.log("client: audio channel connect timeout (\(host):\(port))")
            self.stopAudioOnAudioQueue()
        }
        timer.resume()
        audioConnectTimer = timer

        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.audioConnection === connection else { return }
            switch state {
            case .ready:
                self.audioConnectTimer?.cancel()
                self.audioConnectTimer = nil
                if useEncryption, let key = sessionKey {
                    self.audioCipher = SessionAESGCMCipher(sessionKey: key, channel: "AUDIO", isHost: false)
                } else {
                    self.audioCipher = nil
                }
                MRDLog.log("client: audio TCP ready (\(host):\(port)) encrypted=\(useEncryption)")
                connection.send(content: preamble, completion: .contentProcessed { [weak self, weak connection] error in
                    guard let self, let connection, self.audioConnection === connection else { return }
                    if let error {
                        MRDLog.log("client: audio preamble failed: \(error.localizedDescription)")
                        self.stopAudioOnAudioQueue()
                        return
                    }
                    self.receiveAudioHeader(on: connection)
                })
            case .failed(let error):
                MRDLog.log("client: audio channel failed (\(host):\(port)): \(error.localizedDescription)")
                self.stopAudioOnAudioQueue()
            case .waiting(let error):
                if error.isTerminalWaitError {
                    MRDLog.log("client: audio channel unreachable (\(host):\(port)): \(error.localizedDescription)")
                    self.stopAudioOnAudioQueue()
                }
            default:
                break
            }
        }
        connection.start(queue: audioQueue)
    }

    private func receiveAudioHeader(on connection: NWConnection) {
        guard audioConnection === connection else { return }
        connection.receive(minimumIncompleteLength: AudioPacketHeader.size,
                           maximumLength: AudioPacketHeader.size) { [weak self, weak connection] data, _, isComplete, error in
            guard let self, let connection, self.audioConnection === connection else { return }
            if let error {
                MRDLog.log("client: audio channel closed: \(error.localizedDescription)")
                self.stopAudioOnAudioQueue()
                return
            }
            guard let data, data.count == AudioPacketHeader.size, let header = AudioPacketHeader.decode(data) else {
                if isComplete {
                    MRDLog.log("client: audio channel EOF")
                    self.stopAudioOnAudioQueue()
                } else {
                    self.receiveAudioHeader(on: connection)
                }
                return
            }

            let length = Int(header.totalLength)
            guard length > 0, length <= 4 * 1024 * 1024 else {
                MRDLog.log("client: audio packet invalid length \(length)")
                self.stopAudioOnAudioQueue()
                return
            }

            let packetEncrypted = (header.flags & AudioPacketHeader.encryptedFlag) != 0
            if (self.audioCipher != nil) != packetEncrypted {
                MRDLog.log("client: audio encryption state mismatch")
                self.stopAudioOnAudioQueue()
                return
            }

            self.receiveAudioPayload(on: connection,
                                     into: Data(capacity: length),
                                     remaining: length,
                                     header: header,
                                     rawHeader: data)
        }
    }

    private func receiveAudioPayload(on connection: NWConnection,
                                     into buffer: Data,
                                     remaining: Int,
                                     header: AudioPacketHeader,
                                     rawHeader: Data) {
        guard audioConnection === connection else { return }
        var accumulator = buffer
        connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) { [weak self, weak connection] data, _, isComplete, error in
            guard let self, let connection, self.audioConnection === connection else { return }
            if let data, !data.isEmpty {
                accumulator.append(data)
            }
            let left = remaining - (data?.count ?? 0)
            if left == 0 {
                let plain: Data
                if let cipher = self.audioCipher {
                    guard let decrypted = cipher.open(accumulator, authenticating: rawHeader) else {
                        MRDLog.log("client: audio packet decryption failed")
                        self.stopAudioOnAudioQueue()
                        return
                    }
                    plain = decrypted
                } else {
                    plain = accumulator
                }

                switch header.type {
                case AudioPacketType.config.rawValue:
                    if let spec = AudioFormatSpec.decode(plain) {
                        self.audioPlayer.configure(format: spec)
                    }
                case AudioPacketType.audio.rawValue:
                    self.audioPlayer.enqueue(pcmData: plain, sampleCount: Int(header.sampleCount))
                default:
                    break
                }
                self.receiveAudioHeader(on: connection)
                return
            }
            if isComplete || error != nil {
                self.stopAudioOnAudioQueue()
                return
            }
            self.receiveAudioPayload(on: connection,
                                     into: accumulator,
                                     remaining: left,
                                     header: header,
                                     rawHeader: rawHeader)
        }
    }

    private func handleAuthChallenge(_ message: ControlMessage) {
        guard case .awaitingChallenge(let clientNonce, let clientEphPriv, let wantEncryption) = authPhase else {
            return
        }
        guard let hostPub = message.hostPubKey, hostPub.count == 32,
              let hostNonce = message.hostNonce, hostNonce.count >= 16,
              let hostEphPub = message.hostEphemeralPubKey, hostEphPub.count == 32,
              let hostSig = message.hostSignature else {
            fatalAuthFailure = true
            finish("被控端认证响应格式无效")
            return
        }

        let clientPriv = identityStore.loadOrCreatePrivateKey()
        let clientPub = clientPriv.publicKey.rawRepresentation
        let clientEphPub = clientEphPriv.publicKey.rawRepresentation

        let hostTranscript = AuthCrypto.hostChallengeTranscript(
            clientNonce: clientNonce,
            hostNonce: hostNonce,
            clientEphemeralPubKey: clientEphPub,
            hostEphemeralPubKey: hostEphPub,
            clientIdentityPubKey: clientPub
        )
        guard AuthCrypto.verify(publicKeyData: hostPub, signature: hostSig, message: hostTranscript) else {
            fatalAuthFailure = true
            finish("被控端身份签名验证失败，已中止连接。")
            return
        }

        let hostName = message.name ?? activeTargetLabel
        let hostFP = AuthCrypto.fingerprint(for: hostPub)
        let isBridge = control.map(Self.isConnectionUsingBridge) ?? false
        if !isBridge, case .keyMismatch(let expected, let actualFP) = trustedPeerStore.evaluateHost(publicKeyData: hostPub, hostName: hostName) {
            fatalAuthFailure = true
            finish("⚠️ \(hostName) 的安全公钥指纹已变更（原 \(expected.fingerprint)，现 \(actualFP)）。为防中间人冒充已拦截连接；如确认对方重置过系统，请在「已信任设备」中移除旧记录后重试。")
            return
        }

        guard let sharedSecret = AuthCrypto.computeSharedSecret(privateKey: clientEphPriv, peerEphemeralPublicKeyData: hostEphPub) else {
            fatalAuthFailure = true
            finish("会话密钥协商失败")
            return
        }

        let clientTranscript = AuthCrypto.clientProofTranscript(
            clientNonce: clientNonce,
            hostNonce: hostNonce,
            clientEphemeralPubKey: clientEphPub,
            hostEphemeralPubKey: hostEphPub,
            hostIdentityPubKey: hostPub
        )
        guard let clientSig = AuthCrypto.sign(privateKey: clientPriv, message: clientTranscript) else {
            fatalAuthFailure = true
            finish("客户端签名失败")
            return
        }

        let sasCode = AuthCrypto.computeSASCode(sharedSecret: sharedSecret, clientNonce: clientNonce, hostNonce: hostNonce)
        let sessionKey = AuthCrypto.deriveSessionKey(sharedSecret: sharedSecret, clientNonce: clientNonce, hostNonce: hostNonce)
        let useEncryption = (message.useEncryption ?? false) || wantEncryption
        let pinAvailable = message.pinAvailable ?? false

        let sendProofAndPrompt = { [weak self] in
            guard let self else { return }
            self.authPhase = .awaitingResult(
                hostPubKey: hostPub,
                hostName: hostName,
                hostFingerprint: hostFP,
                sasCode: sasCode,
                sessionKey: sessionKey,
                useEncryption: useEncryption,
                isBridge: isBridge,
                usedPin: false,
                pinAvailable: pinAvailable
            )

            var proof = ControlMessage(type: Msg.authProof)
            proof.clientSignature = clientSig
            self.sendOnQueue(proof)

            if message.authStatus == "pendingPairing" {
                let prompt = ClientPairingPrompt(
                    hostName: hostName,
                    hostFingerprint: hostFP,
                    sasCode: sasCode,
                    pinAvailable: pinAvailable
                )
                DispatchQueue.main.async { [weak self] in
                    self?.onPairingPrompt?(prompt)
                }
            }
        }

        let localHasBridge = NetworkInterfaces.availableIPv4().contains(where: { $0.isBridge })
        if Self.shouldProbeBridgeBeforePairing(
            authStatus: message.authStatus,
            isConnectionOverBridge: isBridge,
            hasProbedBridge: hasProbedBridge,
            bridgeHost: message.bridgeHost,
            localHasBridge: localHasBridge
        ), let bridgeHost = message.bridgeHost {
            hasProbedBridge = true
            probeBridgeAndSwitch(
                bridgeHost: bridgeHost,
                controlPort: message.controlPort ?? Config.controlPort,
                onFallback: sendProofAndPrompt
            )
            return
        }

        sendProofAndPrompt()
    }

    private func handleAuthResult(_ message: ControlMessage) {
        guard case .awaitingResult(
            let hostPub,
            let hostName,
            _,
            _,
            let sessionKey,
            let negotiatedEncryption,
            let isBridge,
            let usedPin,
            _
        ) = authPhase else {
            return
        }

        guard message.authAccepted == true,
              let token = message.sessionToken,
              token.count == StreamAuthPreamble.tokenLength else {
            let errorMsg = message.authError ?? "被控端拒绝了连接"
            if message.authFatal == false {
                DispatchQueue.main.async { [weak self] in
                    self?.onPairingError?(errorMsg)
                }
            } else {
                fatalAuthFailure = true
                finish(errorMsg)
            }
            return
        }

        let source: TrustSource = isBridge ? .bridge : (usedPin ? .pairingCode : .approval)
        if trustedPeerStore.isTrusted(publicKeyData: hostPub, role: .host) {
            trustedPeerStore.touchPeer(publicKeyData: hostPub, role: .host, deviceName: hostName)
        } else {
            trustedPeerStore.upsertPeer(publicKeyData: hostPub, deviceName: hostName, role: .host, source: source)
            DispatchQueue.main.async { [weak self] in self?.onTrustedPeersChanged?() }
        }

        let finalEncryption = message.useEncryption ?? negotiatedEncryption
        let authenticatedPeerID = AuthCrypto.peerID(for: hostPub)
        activeSessionToken = token
        activeSessionKey = sessionKey
        activeUseEncryption = finalEncryption
        authPhase = .authenticated
        DispatchQueue.main.async { [weak self] in
            self?.onAuthenticatedPeer?(authenticatedPeerID)
        }

        if finalEncryption {
            controlSendCipher = SessionAESGCMCipher(sessionKey: sessionKey, channel: "CTRL", isHost: false)
            controlRecvCipher = SessionAESGCMCipher(sessionKey: sessionKey, channel: "CTRL", isHost: false)
        }

        DispatchQueue.main.async { [weak self] in
            self?.onPairingPrompt?(nil)
            self?.onPairingError?(nil)
        }
        startPingTimer()
    }

    private func receiveVideoHeader() {
        guard let connection = video else { return }
        connection.receive(minimumIncompleteLength: PacketHeader.size,
                           maximumLength: PacketHeader.size) { [weak self, weak connection] data, _, isComplete, error in
            guard let self, let connection, self.video === connection else { return }
            if let error {
                self.finish("视频通道断开：\(error.localizedDescription)")
                return
            }
            guard let data, data.count == PacketHeader.size, let header = PacketHeader.decode(data) else {
                if isComplete {
                    self.finish("视频通道已关闭")
                } else {
                    self.receiveVideoHeader()
                }
                return
            }

            let length = Int(header.totalLength)
            guard length > 0, length <= 32 * 1024 * 1024 else {
                self.finish("视频流格式异常（len=\(length)）")
                return
            }

            let packetEncrypted = (header.flags & PacketHeader.encryptedFlag) != 0
            if self.activeUseEncryption != packetEncrypted {
                self.finish("视频流加密状态不匹配")
                return
            }

            if packetEncrypted {
                var encryptedPayload = Data(capacity: length)
                self.receiveEncryptedVideoPayload(into: &encryptedPayload, remaining: length, header: header, rawHeader: data)
                return
            }

            switch header.type {
            case PacketType.config.rawValue:
                var payload = Data(capacity: length)
                self.receiveConfigPayload(into: &payload,
                                          remaining: length,
                                          isProRes: (header.flags & PacketHeader.proResFlag) != 0,
                                          wideGamut: (header.flags & PacketHeader.wideGamutFlag) != 0)
            case PacketType.video.rawValue:
                self.receiveVideoFramePayload(header: header, totalLength: length)
            default:
                self.skipPayload(remaining: length)
            }
        }
    }

    private func receiveEncryptedVideoPayload(into payload: inout Data, remaining: Int, header: PacketHeader, rawHeader: Data) {
        guard let connection = video else { return }
        var buffer = payload
        connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) { [weak self, weak connection] data, _, isComplete, error in
            guard let self, let connection, self.video === connection else { return }
            if let data, !data.isEmpty {
                buffer.append(data)
            }
            let left = remaining - (data?.count ?? 0)
            if left == 0 {
                guard let cipher = self.videoCipher,
                      let plain = cipher.open(buffer, authenticating: rawHeader) else {
                    self.finish("视频帧解密校验失败")
                    return
                }
                switch header.type {
                case PacketType.config.rawValue:
                    self.applyConfigPayload(plain,
                                            isProRes: (header.flags & PacketHeader.proResFlag) != 0,
                                            wideGamut: (header.flags & PacketHeader.wideGamutFlag) != 0)
                case PacketType.video.rawValue:
                    self.enqueuePlainVideoPayload(plain, header: header)
                default:
                    break
                }
                self.receiveVideoHeader()
                return
            }
            if isComplete || error != nil {
                self.finish(error.map { "视频通道断开：\($0.localizedDescription)" })
                return
            }
            self.receiveEncryptedVideoPayload(into: &buffer, remaining: left, header: header, rawHeader: rawHeader)
        }
    }

    private func enqueuePlainVideoPayload(_ plain: Data, header: PacketHeader) {
        let nsData = plain as NSData
        let totalLength = nsData.length
        guard totalLength > 0 else { return }

        let refcon = Unmanaged.passRetained(nsData).toOpaque()
        var blockSource = CMBlockBufferCustomBlockSource(
            version: kCMBlockBufferCustomBlockSourceVersion,
            AllocateBlock: nil,
            FreeBlock: { refcon, _, _ in
                guard let refcon else { return }
                Unmanaged<NSData>.fromOpaque(refcon).release()
            },
            refCon: refcon
        )
        var blockBuffer: CMBlockBuffer?
        let status = CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault,
                                                        memoryBlock: UnsafeMutableRawPointer(mutating: nsData.bytes),
                                                        blockLength: totalLength,
                                                        blockAllocator: nil,
                                                        customBlockSource: &blockSource,
                                                        offsetToData: 0,
                                                        dataLength: totalLength,
                                                        flags: 0,
                                                        blockBufferOut: &blockBuffer)
        guard status == kCMBlockBufferNoErr, let blockBuffer else {
            Unmanaged<NSData>.fromOpaque(refcon).release()
            return
        }
        let isKeyframe = (header.flags & PacketHeader.keyframeFlag) != 0
        let isProRes = (header.flags & PacketHeader.proResFlag) != 0
        let frame = AssembledFrame(blockBuffer: blockBuffer,
                                   byteLength: totalLength,
                                   isKeyframe: isKeyframe,
                                   isProRes: isProRes,
                                   timestamp: header.timestamp,
                                   frameID: header.frameID,
                                   encodeMicros: header.encodeMicros,
                                   hadDropBefore: false)
        render(frame)
    }

    private func receiveConfigPayload(into payload: inout Data, remaining: Int, isProRes: Bool, wideGamut: Bool) {
        guard let connection = video, remaining > 0 else {
            applyConfigPayload(payload, isProRes: isProRes, wideGamut: wideGamut)
            receiveVideoHeader()
            return
        }
        var buffer = payload
        connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) { [weak self, weak connection] data, _, isComplete, error in
            guard let self, let connection, self.video === connection else { return }
            if let data, !data.isEmpty {
                buffer.append(data)
            }
            let left = remaining - (data?.count ?? 0)
            if left == 0 {
                self.applyConfigPayload(buffer, isProRes: isProRes, wideGamut: wideGamut)
                self.receiveVideoHeader()
                return
            }
            if isComplete || error != nil {
                self.finish(error.map { "视频通道断开：\($0.localizedDescription)" })
                return
            }
            self.receiveConfigPayload(into: &buffer, remaining: left, isProRes: isProRes, wideGamut: wideGamut)
        }
    }

    private func receiveVideoFramePayload(header: PacketHeader, totalLength: Int) {
        var blockBuffer: CMBlockBuffer?
        let status = CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault,
                                                        memoryBlock: nil,
                                                        blockLength: totalLength,
                                                        blockAllocator: kCFAllocatorDefault,
                                                        customBlockSource: nil,
                                                        offsetToData: 0,
                                                        dataLength: totalLength,
                                                        flags: kCMBlockBufferAssureMemoryNowFlag,
                                                        blockBufferOut: &blockBuffer)
        var dataPtr: UnsafeMutablePointer<Int8>?
        var available = 0
        guard status == kCMBlockBufferNoErr,
              let blockBuffer,
              CMBlockBufferGetDataPointer(blockBuffer,
                                          atOffset: 0,
                                          lengthAtOffsetOut: nil,
                                          totalLengthOut: &available,
                                          dataPointerOut: &dataPtr) == kCMBlockBufferNoErr,
              let dataPtr, available >= totalLength else {
            skipPayload(remaining: totalLength)
            return
        }

        let ptrBox = SendableBox(value: dataPtr)
        let blockBox = SendableBox(value: blockBuffer)
        receiveVideoBytes(into: blockBox, ptr: ptrBox, offset: 0, totalLength: totalLength, header: header)
    }

    private func receiveVideoBytes(into blockBox: SendableBox<CMBlockBuffer>,
                                   ptr ptrBox: SendableBox<UnsafeMutablePointer<Int8>>,
                                   offset: Int,
                                   totalLength: Int,
                                   header: PacketHeader) {
        guard let connection = video else { return }
        let remaining = totalLength - offset
        connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) { [weak self, weak connection] data, _, isComplete, error in
            guard let self, let connection, self.video === connection else { return }
            var nextOffset = offset
            if let data, !data.isEmpty {
                let copyCount = min(data.count, remaining)
                data.withUnsafeBytes { raw in
                    if let base = raw.baseAddress, copyCount > 0 {
                        memcpy(ptrBox.value.advanced(by: nextOffset), base, copyCount)
                    }
                }
                nextOffset += copyCount
            }

            if nextOffset == totalLength {
                let isKeyframe = (header.flags & 1) == 1
                let isProRes = (header.flags & 2) != 0
                let frame = AssembledFrame(blockBuffer: blockBox.value,
                                           byteLength: totalLength,
                                           isKeyframe: isKeyframe,
                                           isProRes: isProRes,
                                           timestamp: header.timestamp,
                                           frameID: header.frameID,
                                           encodeMicros: header.encodeMicros,
                                           hadDropBefore: false)
                self.render(frame)
                self.receiveVideoHeader()
                return
            }

            if isComplete || error != nil {
                self.finish(error.map { "视频通道断开：\($0.localizedDescription)" })
                return
            }
            self.receiveVideoBytes(into: blockBox, ptr: ptrBox, offset: nextOffset, totalLength: totalLength, header: header)
        }
    }

    private func skipPayload(remaining: Int) {
        guard let connection = video, remaining > 0 else {
            receiveVideoHeader()
            return
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) { [weak self, weak connection] data, _, isComplete, error in
            guard let self, let connection, self.video === connection else { return }
            let left = remaining - (data?.count ?? 0)
            if left == 0 {
                self.receiveVideoHeader()
            } else if isComplete || error != nil {
                self.finish(error.map { "视频通道断开：\($0.localizedDescription)" })
            } else {
                self.skipPayload(remaining: left)
            }
        }
    }

    private func applyConfigPayload(_ payload: Data, isProRes: Bool, wideGamut: Bool) {
        // 签名必须含色彩位：广色域切换时参数集/ProRes 配置字节完全一样，
        // 只有 flags 变了。漏掉它就会继续用旧的 709 格式描述显示 P3 流（偏色且不重建）。
        var signature = Data([isProRes ? 1 : 0, wideGamut ? 1 : 0])
        signature.append(payload)
        // 参数集/编码格式只在重建时才会变；内容相同就不要重建格式描述，
        // 否则显示层会把「看似变化」的格式当成分辨率切换而重新初始化，画面会卡一下
        guard signature != cachedConfigSignature else { return }

        let newFormat: CMVideoFormatDescription?
        var formatLabel = wideGamut ? "HEVC (P3)" : "HEVC"
        if isProRes {
            guard let spec = VideoPacketizer.proResConfigSpec(from: payload) else { return }
            newFormat = VideoFormatBuilder.makeProResFormat(width: spec.width,
                                                            height: spec.height,
                                                            codecType: spec.codecType,
                                                            wideGamut: wideGamut)
            formatLabel = spec.codecType == kCMVideoCodecType_AppleProRes4444 ? "ProRes 4444" : "ProRes 422 Proxy"
            if wideGamut { formatLabel += " (P3)" }
        } else {
            guard let sets = VideoPacketizer.configParameterSets(from: payload) else { return }
            newFormat = VideoFormatBuilder.makeFormat(parameterSets: sets, wideGamut: wideGamut)
        }

        if let newFormat {
            cachedConfigSignature = signature
            format = newFormat
            awaitingKeyframe = true
            lastRenderPTSMicros = 0
            let dimensions = CMVideoFormatDescriptionGetDimensions(newFormat)
            remoteWidth = Int(dimensions.width)
            remoteHeight = Int(dimensions.height)
            let size = CGSize(width: remoteWidth, height: remoteHeight)
            DispatchQueue.main.async {
                self.mainAwaitingKeyframe = true
                self.displayLayer?.sampleBufferRenderer.flush()
                self.remoteSize = size
                self.onCursorShape?(self.currentRemoteCursor)
            }
            MRDLog.log("client: 切换格式 \(formatLabel) \(remoteWidth)x\(remoteHeight)")
        }
    }

    static func shouldAcceptDecodedFrame(
        isKeyframe: Bool,
        awaitingKeyframe: Bool,
        hadDropBefore: Bool,
        frameID: UInt32,
        lastRenderedFrameID: UInt32?
    ) -> Bool {
        if isKeyframe { return true }
        guard !awaitingKeyframe, !hadDropBefore else { return false }
        return lastRenderedFrameID.map { frameID == $0 &+ 1 } ?? false
    }

    static func nextRenderPTSMicros(hostMicros: UInt64, lastRenderPTSMicros: UInt64) -> UInt64 {
        let clampedHost = max(hostMicros, 1)
        let nextMin = lastRenderPTSMicros == .max ? UInt64.max : lastRenderPTSMicros + 1
        return max(clampedHost, nextMin)
    }

    static func evaluateMainRendererStep(
        isKeyframe: Bool,
        mainAwaitingKeyframe: inout Bool,
        rendererNeedsFlush: Bool,
        rendererReadyForMore: Bool
    ) -> (flush: Bool, enqueue: Bool, requestKeyframe: Bool) {
        if rendererNeedsFlush {
            if !isKeyframe {
                mainAwaitingKeyframe = true
                return (flush: true, enqueue: false, requestKeyframe: true)
            }
            mainAwaitingKeyframe = false
            return (flush: true, enqueue: true, requestKeyframe: false)
        }
        if !isKeyframe && mainAwaitingKeyframe {
            return (flush: false, enqueue: false, requestKeyframe: false)
        }
        if rendererReadyForMore || isKeyframe {
            if isKeyframe {
                mainAwaitingKeyframe = false
            }
            return (flush: false, enqueue: true, requestKeyframe: false)
        }
        mainAwaitingKeyframe = true
        return (flush: false, enqueue: false, requestKeyframe: true)
    }

    private func render(_ frame: AssembledFrame) {
        guard let format else {
            awaitingKeyframe = true
            requestKeyframeOnQueue()
            return
        }

        guard Self.shouldAcceptDecodedFrame(
            isKeyframe: frame.isKeyframe,
            awaitingKeyframe: awaitingKeyframe,
            hadDropBefore: frame.hadDropBefore,
            frameID: frame.frameID,
            lastRenderedFrameID: lastRenderedFrameID
        ) else {
            recordDrop(\.droppedChain)
            awaitingKeyframe = true
            requestKeyframeOnQueue()
            return
        }
        awaitingKeyframe = false
        lastRenderedFrameID = frame.frameID

        let wasFirstFrame = !receivedFirstFrame
        receivedFirstFrame = true

        let now = Self.nowMicros()
        if clockSynced {
            let value = (Double(now) + clockOffset - Double(frame.timestamp)) / 1000
            if value >= 0, value < 5000 {
                let encodeValue = Double(frame.encodeMicros) / 1000
                metricsLock.lock()
                metrics.endToEnd.add(value)
                metrics.encode.add(encodeValue)
                metrics.network.add(max(value - encodeValue, 0))
                metricsLock.unlock()
            }
        }
        byteCount += frame.byteLength

        // 必须用主控端本地 CoreMedia 主机时钟打 PTS：
        // 若直接用被控端开机时间作为 PTS，当主控端刚重启、uptime 小于被控端时，
        // FigImageQueue 会把帧当成「未来时间」无限积压 (iq unconsumed > 0, displayed = 0) 导致黑屏。
        let hostClockNow = CMClockGetTime(CMClockGetHostTimeClock())
        let scaled = CMTimeConvertScale(hostClockNow, timescale: 1_000_000, method: .default)
        let renderPTSMicros = Self.nextRenderPTSMicros(
            hostMicros: UInt64(max(scaled.value, 1)),
            lastRenderPTSMicros: lastRenderPTSMicros
        )
        lastRenderPTSMicros = renderPTSMicros

        guard let sample = VideoSampleFactory.makeSampleBuffer(blockBuffer: frame.blockBuffer,
                                                               byteLength: frame.byteLength,
                                                               format: format,
                                                               timestampMicros: renderPTSMicros,
                                                               isKeyframe: frame.isKeyframe) else { return }
        frameCount += 1

        // 零拷贝组帧与 CMSampleBuffer 包装留在接收队列完成，仅把 CALayer 入队切回主线程，
        // 避免 AppKit backing CALayer 在非主线程提交导致 FIQCA displayed=0。
        let sampleBox = SendableBox(value: sample)
        let isKeyframe = frame.isKeyframe
        DispatchQueue.main.async {
            guard let renderer = self.displayLayer?.sampleBufferRenderer else {
                self.recordDrop(\.droppedNoLayer)
                if wasFirstFrame {
                    self.noteDecoderResetAndRequestKeyframe()
                }
                return
            }
            let step = Self.evaluateMainRendererStep(
                isKeyframe: isKeyframe,
                mainAwaitingKeyframe: &self.mainAwaitingKeyframe,
                rendererNeedsFlush: renderer.status == .failed || renderer.requiresFlushToResumeDecoding,
                rendererReadyForMore: renderer.isReadyForMoreMediaData
            )
            if step.flush {
                renderer.flush()
            }
            if step.enqueue {
                renderer.enqueue(sampleBox.value)
                self.recordRendered()
                if wasFirstFrame {
                    NSLog("[MRD] client first frame enqueued pts=%.3f hostClock=%.3f", Double(renderPTSMicros) / 1_000_000.0, CMTimeGetSeconds(hostClockNow))
                }
            }
            if step.requestKeyframe {
                if !step.enqueue {
                    // 渲染层拒收（需要 flush / 不再 ready）：这一帧没上屏，单独计数
                    self.recordDrop(\.droppedRenderer)
                }
                // 丢弃 P 帧会破坏 HEVC 参考链，必须立即补关键帧而不是干等下一个自然 IDR
                self.noteDecoderResetAndRequestKeyframe()
            }
        }
    }

    /// 屏幕刷新节拍（主线程调用）：只累加，统计定时器每秒取一次
    func noteDisplayTick() {
        metricsLock.lock()
        metrics.displayTicks += 1
        metricsLock.unlock()
    }

    /// 真实呈现帧率的上界：入队再多，每个刷新周期也只能呈现一帧
    static func presentedFPS(enqueued: Double, displayHz: Double) -> Double {
        guard displayHz > 0 else { return enqueued }
        return min(enqueued, displayHz)
    }

    private func recordRendered() {
        metricsLock.lock()
        metrics.rendered += 1
        metricsLock.unlock()
    }

    /// 统一走 metricsLock 的丢弃计数（主线程与接收队列都会写）
    private func recordDrop(_ keyPath: WritableKeyPath<RenderMetrics, Int>) {
        metricsLock.lock()
        metrics[keyPath: keyPath] += 1
        metricsLock.unlock()
    }

    private func noteDecoderResetAndRequestKeyframe() {
        queue.async {
            self.awaitingKeyframe = true
            self.requestKeyframeOnQueue()
        }
    }

    // MARK: - 拖放文件传输

    func updateDraggingState(isOver: Bool, itemCount: Int) {
        queue.async { [weak self] in
            guard let self else { return }
            self.fileTransferState.isDraggingOver = isOver
            self.fileTransferState.dragItemCount = isOver ? itemCount : 0
            self.emitFileTransferStateOnQueue()
        }
    }

    func sendDroppedFiles(_ urls: [URL], dropX: Double, dropY: Double) {
        guard !urls.isEmpty else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.fileTransferState.isDraggingOver = false
            self.fileTransferState.dragItemCount = 0
            guard self.controlConnected else { return }
            guard let endpoint = self.currentFileEndpointOnQueue() else {
                self.showFileResultOnQueue(message: "对端版本暂不支持文件拖放，请更新被控端 App", isError: true)
                return
            }
            if self.activeFileJob != nil {
                self.pendingFileDrops.append((urls, dropX, dropY))
                self.emitFileTransferStateOnQueue()
                return
            }
            self.startFileTransferOnQueue(urls: urls, dropX: dropX, dropY: dropY, endpoint: endpoint)
        }
    }

    func cancelFileTransfer() {
        queue.async { [weak self] in
            guard let self else { return }
            self.pendingFileDrops.removeAll()
            self.activeFileJob?.cancel()
        }
    }

    func dismissFileTransferResult() {
        queue.async { [weak self] in
            guard let self else { return }
            self.fileResultDismissTimer?.cancel()
            self.fileResultDismissTimer = nil
            self.fileTransferState.resultMessage = nil
            self.fileTransferState.isError = false
            self.emitFileTransferStateOnQueue()
        }
    }

    private func currentFileEndpointOnQueue() -> (host: String, port: UInt16)? {
        fileEndpointLock.lock()
        defer { fileEndpointLock.unlock() }
        return activeFileEndpoint
    }

    private func startFileTransferOnQueue(urls: [URL], dropX: Double, dropY: Double, endpoint: (host: String, port: UInt16)) {
        fileResultDismissTimer?.cancel()
        fileResultDismissTimer = nil

        fileTransferState.isTransferring = true
        fileTransferState.currentFileName = urls.first?.lastPathComponent ?? ""
        fileTransferState.totalItems = urls.count
        fileTransferState.bytesSent = 0
        fileTransferState.totalBytes = 0
        fileTransferState.resultMessage = nil
        fileTransferState.isError = false
        emitFileTransferStateOnQueue()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let manifest = FileTransferPathHelper.buildManifest(from: urls)
            self?.queue.async { [weak self] in
                guard let self else { return }
                guard !manifest.entries.isEmpty else {
                    self.fileTransferState.isTransferring = false
                    self.showFileResultOnQueue(message: "没有可发送的文件或文件夹", isError: true)
                    self.startNextPendingFileDropIfNeeded()
                    return
                }
                guard self.controlConnected,
                      let sessionToken = self.activeSessionToken,
                      let sessionKey = self.activeSessionKey else {
                    self.fileTransferState.isTransferring = false
                    self.emitFileTransferStateOnQueue()
                    return
                }

                self.fileTransferState.totalItems = manifest.topLevelNames.count
                self.fileTransferState.totalBytes = manifest.totalBytes
                self.fileTransferState.currentFileName = manifest.topLevelNames.first ?? ""
                self.emitFileTransferStateOnQueue()

                let job = ClientFileTransferJob(
                    host: endpoint.host,
                    port: endpoint.port,
                    manifest: manifest,
                    dropX: dropX,
                    dropY: dropY,
                    sessionToken: sessionToken,
                    sessionKey: sessionKey,
                    useEncryption: self.activeUseEncryption
                )
                job.onProgress = { [weak self] fileName, sent, total in
                    self?.queue.async {
                        guard let self, self.activeFileJob === job else { return }
                        if !fileName.isEmpty {
                            self.fileTransferState.currentFileName = fileName
                        }
                        self.fileTransferState.bytesSent = sent
                        self.fileTransferState.totalBytes = total
                        self.emitFileTransferStateOnQueue()
                    }
                }
                job.onFinished = { [weak self] result in
                    self?.queue.async {
                        guard let self, self.activeFileJob === job else { return }
                        self.activeFileJob = nil
                        self.fileTransferState.isTransferring = false
                        self.fileTransferState.bytesSent = self.fileTransferState.totalBytes
                        if result.success {
                            self.showFileResultOnQueue(
                                message: Self.formatFileTransferSuccess(result),
                                isError: false
                            )
                        } else {
                            self.showFileResultOnQueue(
                                message: result.errorMessage ?? "文件发送失败",
                                isError: true
                            )
                        }
                        self.startNextPendingFileDropIfNeeded()
                    }
                }
                self.activeFileJob = job
                job.start()
            }
        }
    }

    private func startNextPendingFileDropIfNeeded() {
        guard activeFileJob == nil,
              controlConnected,
              !pendingFileDrops.isEmpty,
              let endpoint = currentFileEndpointOnQueue() else {
            pendingFileDrops.removeAll()
            return
        }
        let next = pendingFileDrops.removeFirst()
        startFileTransferOnQueue(urls: next.urls, dropX: next.dropX, dropY: next.dropY, endpoint: endpoint)
    }

    private func showFileResultOnQueue(message: String, isError: Bool) {
        fileTransferState.resultMessage = message
        fileTransferState.isError = isError
        emitFileTransferStateOnQueue()

        fileResultDismissTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + (isError ? 5.0 : 3.5))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.fileResultDismissTimer = nil
            if !self.fileTransferState.isTransferring {
                self.fileTransferState.resultMessage = nil
                self.fileTransferState.isError = false
                self.emitFileTransferStateOnQueue()
            }
        }
        timer.resume()
        fileResultDismissTimer = timer
    }

    private func emitFileTransferStateOnQueue() {
        let snapshot = fileTransferState
        DispatchQueue.main.async { [weak self] in
            self?.onFileTransferState?(snapshot)
        }
    }

    static func formatFileTransferSuccess(_ result: FileBatchResult) -> String {
        let count = result.savedNames.count
        let itemDesc: String
        if count == 1, let first = result.savedNames.first {
            itemDesc = first
        } else {
            itemDesc = "\(count) 个项目"
        }

        switch result.destinationKind {
        case .finderWindow:
            let folder = result.destinationPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "访达"
            return "已放入访达「\(folder)」：\(itemDesc)"
        case .desktop:
            return "已放入远程桌面：\(itemDesc)"
        case .downloads, .none:
            return "已保存到远程下载：\(itemDesc)"
        }
    }

    // MARK: - 定时器

    private func startPingTimer() {
        pingTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.1, repeating: Config.pingInterval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            var message = ControlMessage(type: Msg.ping)
            message.t = Self.nowMicros()
            self.send(message)
        }
        timer.resume()
        pingTimer = timer
    }

    private func emitStatsSnapshot() {
        var stats = StreamStats()
        stats.width = remoteWidth
        stats.height = remoteHeight
        stats.route = routeLabel
        DispatchQueue.main.async { self.onStats?(stats) }
    }

    private func startStatsTimer() {
        statsTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = Date()
            let elapsed = max(now.timeIntervalSince(self.windowStart), 0.001)

            // 取快照 + 清零：计数与窗口都走 metricsLock
            self.metricsLock.lock()
            let rendered = self.metrics.rendered
            let displayTicks = self.metrics.displayTicks
            let dropped = self.metrics.droppedChain + self.metrics.droppedRenderer + self.metrics.droppedNoLayer
            let latencyP50 = self.metrics.endToEnd.percentile(0.5)
            let latencyP95 = self.metrics.endToEnd.percentile(0.95)
            let latencyP99 = self.metrics.endToEnd.percentile(0.99)
            let encodeP50 = self.metrics.encode.percentile(0.5)
            let netP50 = self.metrics.network.percentile(0.5)
            self.metrics.rendered = 0
            self.metrics.displayTicks = 0
            self.metrics.droppedChain = 0
            self.metrics.droppedRenderer = 0
            self.metrics.droppedNoLayer = 0
            self.metrics.endToEnd.reset()
            self.metrics.encode.reset()
            self.metrics.network.reset()
            self.metricsLock.unlock()

            let enqueuedFPS = Double(rendered) / elapsed
            let measuredHz = Double(displayTicks) / elapsed
            if displayTicks > 0, measuredHz.isFinite, measuredHz > 0 {
                self.cachedDisplayHz = measuredHz
            }
            let displayHz = self.cachedDisplayHz
            var stats = StreamStats()
            stats.fps = Self.presentedFPS(enqueued: enqueuedFPS, displayHz: displayHz)
            stats.fpsEnqueued = enqueuedFPS
            stats.displayHz = displayHz
            stats.fpsReceived = Double(self.frameCount) / elapsed
            stats.droppedFrames = dropped
            stats.latencyMs = latencyP50
            stats.latencyP95 = latencyP95
            stats.latencyP99 = latencyP99
            stats.encodeMs = encodeP50
            stats.netMs = netP50
            stats.mbps = Double(self.byteCount) * 8 / elapsed / 1_000_000
            stats.width = self.remoteWidth
            stats.height = self.remoteHeight
            stats.route = self.routeLabel
            let localResources = self.resourceSampler.sample()
            stats.hostPending = self.hostPendingFrames
            stats.hostInFlight = self.hostInFlightFrames
            stats.hostDropped = self.hostBackpressureDrops
            stats.hostFPS = self.hostCaptureFPS
            stats.hostCPUPercent = self.hostCPUPercent
            stats.hostMemoryMB = self.hostMemoryMB
            stats.clientCPUPercent = localResources.cpuPercent
            stats.clientMemoryMB = localResources.memoryMB

            self.frameCount = 0
            self.byteCount = 0
            self.windowStart = now

            // 每 5 秒把统计落一次日志：调参时不用盯着浮窗，事后也能回溯（用户看不到帧率，只能靠数据）
            self.statsLogTick &+= 1
            if self.statsLogTick % 5 == 0, stats.fpsReceived > 0 || stats.hostFPS > 0 {
                let audioSummary: String
                if let audio = self.audioPlayer.stats() {
                    audioSummary = String(format: " · 音频 buf %.1fms 丢 %llu 欠 %llu",
                                          audio.bufferedMs, audio.droppedOldFrames, audio.underrunCount)
                } else {
                    audioSummary = ""
                }
                let thermalTag: String
                switch ProcessInfo.processInfo.thermalState {
                case .serious:
                    thermalTag = " · 热压力高"
                case .critical:
                    thermalTag = " · 热压力严重"
                case .nominal, .fair:
                    thermalTag = ""
                @unknown default:
                    thermalTag = ""
                }
                MRDLog.log(String(format: "stats: 呈现 %.0f / 入队 %.0f / 屏 %.0fHz / 收 %.0f fps · 丢 %d · e2e p50 %.1f p95 %.1f p99 %.1f ms · 编码 %.1f · 网络 %.1f · %.0f Mbps · 本机 %.0f%% %.0fMB · 主机 [P %d / I %d / 丢 %d / %.0f fps / %.0f%% %.0fMB] · %dx%d%@%@",
                                   stats.fps, stats.fpsEnqueued, stats.displayHz, stats.fpsReceived, stats.droppedFrames,
                                   stats.latencyMs, stats.latencyP95, stats.latencyP99,
                                   stats.encodeMs, stats.netMs, stats.mbps,
                                   stats.clientCPUPercent, stats.clientMemoryMB,
                                   stats.hostPending, stats.hostInFlight, stats.hostDropped, stats.hostFPS,
                                   stats.hostCPUPercent, stats.hostMemoryMB,
                                   stats.width, stats.height, audioSummary, thermalTag))
            }

            DispatchQueue.main.async { self.onStats?(stats) }
        }
        timer.resume()
        statsTimer = timer
    }
}
