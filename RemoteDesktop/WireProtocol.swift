//
//  WireProtocol.swift
//  MacRemoteDesktop
//
//  两端共用的线协议：
//  · 控制通道：TCP + 4 字节大端长度前缀 + JSON（可靠、保序、低延迟 Nagle 已关闭）
//  · 视频通道：TCP + 28 字节 PacketHeader + 整帧裸 HEVC / ProRes（TSO 硬件分段，无 UDP 丢包）
//

import Foundation
import CoreMedia
import Network
import Darwin

// MARK: - 控制消息

enum Msg {
    static let authInit = "authInit"          // 主控端 → 被控端：身份公钥 + 临时密钥 + nonce
    static let authChallenge = "authChallenge" // 被控端 → 主控端：主机公钥 + 签名 + 配对状态
    static let authProof = "authProof"        // 主控端 → 被控端：客户端签名（+ 可选配对码）
    static let authPinSubmit = "authPinSubmit" // 主控端 → 被控端：配对等待期间补交 6 位临时配对码
    static let authResult = "authResult"      // 被控端 → 主控端：认证结果 + 会话令牌
    static let hello = "hello"                // 被控端 → 主控端：告知视频/文件端口和本机地址
    static let clientInfo = "clientInfo"      // 主控端 → 被控端：告知主控端目标显示器像素尺寸
    static let ping = "ping"                  // 主控端 → 被控端：带客户端时间戳
    static let pong = "pong"                  // 被控端 → 主控端：回显 t，并附带 h（被控端时间戳）
    static let mouse = "mouse"                // 归一化坐标移动
    static let button = "button"              // 鼠标按下/抬起
    static let scroll = "scroll"              // 滚轮
    static let key = "key"                    // 键盘按下/抬起（含修饰键）
    static let keyframe = "keyframe"          // 请求一个 IDR
    static let streamTuning = "streamTuning"  // 运行期切换强制满帧等体验开关
    static let clipboard = "clipboard"        // 双向共享剪贴板（文本 / PNG 图片）
    static let login = "login"                // 主控端 → 被控端：登录界面提交账号密码
    static let loginResult = "loginResult"    // 被控端 → 主控端：登录结果
    static let cursorShape = "cursorShape"    // 被控端 → 主控端：同步远端系统光标形状（PNG + 逻辑尺寸 + 热点）
    static let hostStats = "hostStats"        // 被控端 → 主控端：采集/编码积压遥测（每 0.5s 一条，广播）
}

struct NetworkCandidate: Codable, Equatable {
    var kind: String   // "thunderbolt" | "lan"
    var iface: String  // "bridge0", "en0", ...
    var host: String
}

/// 扁平结构体比带关联值的 enum 更好跨版本编解码，也更容易排查问题。
struct ControlMessage: Codable {
    var type: String
    var x: Double?          // 0...1
    var y: Double?          // 0...1（左上角为原点）
    var button: Int?        // 0 左 / 1 右 / 2 中
    var down: Bool?
    var count: Int?         // 点击次数，用于双击
    var dx: Double?
    var dy: Double?
    var keyCode: UInt16?
    var flags: UInt64?      // NSEvent.ModifierFlags.rawValue
    var t: UInt64?          // 客户端上报时间（微秒）
    var h: UInt64?          // 被控端时间（微秒）
    var name: String?
    var host: String?
    var udpPort: UInt16?
    var controlPort: UInt16?
    var filePort: UInt16?
    var audioPort: UInt16?
    var candidates: [NetworkCandidate]?
    var pixelWidth: Int?    // 主控端显示器目标像素宽
    var pixelHeight: Int?   // 主控端显示器目标像素高
    var scale: Double?      // 主控端 backingScaleFactor（如 2.0）
    var refreshHz: Int?     // 主控端画布所在屏的刷新率（Hz），被控端据此设虚拟屏刷新率
    var cursorInVideo: Bool? // true = 被控端把光标烧进了视频（主控端应隐藏本地光标）
    // 登录界面阶段：主控端提交账号密码，被控端用 LogonUser 完成登录（不注入安全桌面）
    var secureDesktop: Bool?
    var loginUser: String?
    var loginPassword: String?
    var loginDomain: String?
    var loginOk: Bool?
    var loginError: String?
    var constantFPS: Bool?  // true = 画面静止时也按目标刷新率补发重复帧
    var streamPaused: Bool? // true = 主控端窗口不可见/最小化，暂停采集编码省电
    var clipboardText: String?
    var clipboardPNGData: Data?
    var cursorPNG: Data?    // 远端系统光标图像 PNG（2x HiDPI）
    var cursorWidth: Double?  // 光标逻辑点宽（pt）
    var cursorHeight: Double? // 光标逻辑点高（pt）
    var hotSpotX: Double?     // 光标热点 X（pt）
    var hotSpotY: Double?     // 光标热点 Y（pt）
    // 被控端采集/编码积压遥测（hostStats，全部可选以兼容旧版本）
    var pendingFrames: Int?        // VideoToolbox 内部排队等待编码的帧数
    var inFlightFrames: Int?       // 已提交、还没等到编码回调的帧数
    var backpressureDrops: Int64?  // 因提交侧积压被丢掉的采集帧累计数
    var captureFPS: Double?        // 被控端实际编码出帧率（按差分算出）
    var hostCPUPercent: Double?    // 被控端进程 CPU 占比（单核 100%，多核可超过 100%）
    var hostMemoryMB: Double?      // 被控端进程物理内存足迹（task_vm_info.phys_footprint，MiB）
    // 认证与会话握手字段
    var clientPubKey: Data?
    var clientName: String?
    var clientNonce: Data?
    var clientEphemeralPubKey: Data?
    var wantEncryption: Bool?
    var hostPubKey: Data?
    var hostNonce: Data?
    var hostEphemeralPubKey: Data?
    var hostSignature: Data?
    var authStatus: String?     // "trusted" | "bridgeAutoTrust" | "pendingPairing"
    var bridgeHost: String?     // 被控端雷雳网桥 IP（仅在检测到本机 bridge* 存在时附带给未知连接探测）
    var pinAvailable: Bool?
    var useEncryption: Bool?
    var clientSignature: Data?
    var pairingCode: String?
    var authAccepted: Bool?
    var authFatal: Bool?
    var authError: String?
    var sessionToken: Data?

    init(type: String) {
        self.type = type
    }
}

// MARK: - 控制消息编解码与 Network 辅助

enum ControlMessageCodec {
    static func frame(_ message: ControlMessage, using encoder: JSONEncoder = JSONEncoder()) -> Data? {
        guard let json = try? encoder.encode(message) else { return nil }
        return wrapLengthPrefixed(json)
    }

    static func frameEncrypted(
        _ message: ControlMessage,
        cipher: SessionAESGCMCipher?,
        using encoder: JSONEncoder = JSONEncoder()
    ) -> Data? {
        guard let json = try? encoder.encode(message) else { return nil }
        guard let cipher else {
            return wrapLengthPrefixed(json)
        }
        guard let sealed = cipher.seal(json) else { return nil }
        return wrapLengthPrefixed(sealed)
    }

    static func openPayload(_ payload: Data, cipher: SessionAESGCMCipher?) -> Data? {
        guard let cipher else { return payload }
        return cipher.open(payload)
    }

    static func wrapLengthPrefixed(_ payload: Data) -> Data {
        var framed = Data(capacity: payload.count + 4)
        framed.appendU32BE(UInt32(payload.count))
        framed.append(payload)
        return framed
    }
}

// MARK: - 视频/文件通道首包鉴权头（36 字节：[4B "MRDA"][32B sessionToken]）

enum StreamAuthPreamble {
    static let magic: UInt32 = 0x4D52_4441
    static let tokenLength = 32
    static let size = 4 + tokenLength

    static func encode(token: Data) -> Data? {
        guard token.count == tokenLength else { return nil }
        var data = Data(capacity: size)
        data.appendU32BE(magic)
        data.append(token)
        return data
    }

    static func decode(_ data: Data) -> Data? {
        guard data.count >= size, data.readU32BE(0) == magic else { return nil }
        let start = data.startIndex + 4
        return Data(data[start..<(start + tokenLength)])
    }
}

extension NWError {
    var isAddressInUse: Bool {
        if case let .posix(code) = self, code == .EADDRINUSE {
            return true
        }
        return false
    }

    var isConnectionRefused: Bool {
        if case let .posix(code) = self, code == .ECONNREFUSED {
            return true
        }
        return false
    }

    var isTerminalWaitError: Bool {
        if case let .posix(code) = self {
            switch code {
            case .ECONNREFUSED, .ETIMEDOUT, .EHOSTDOWN, .EHOSTUNREACH, .ENETUNREACH, .ENETDOWN:
                return true
            default:
                return false
            }
        }
        return false
    }
}

// MARK: - 网卡枚举共享辅助

enum NetworkInterfaces {
    static func availableIPv4() -> [(iface: String, ip: String, isBridge: Bool)] {
        var addressList: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addressList) == 0, let first = addressList else { return [] }
        defer { freeifaddrs(addressList) }

        var byIface: [String: (ip: String, isBridge: Bool)] = [:]
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            let interface = current.pointee
            let flags = Int32(interface.ifa_flags)
            let upAndRunning = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0
            if upAndRunning, let address = interface.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: interface.ifa_name)
                let isBridge = name.hasPrefix("bridge")
                let isEn = name.hasPrefix("en")
                if isBridge || isEn {
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(address,
                                   socklen_t(address.pointee.sa_len),
                                   &host,
                                   socklen_t(host.count),
                                   nil,
                                   0,
                                   NI_NUMERICHOST) == 0 {
                        let bytes = host.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
                        let text = String(decoding: bytes, as: UTF8.self)
                        // bridge* 允许 169.254（雷雳网桥默认直连网段），普通 en* 忽略链路本地地址以免误选未配网口
                        if !text.isEmpty, (isBridge || !text.hasPrefix("169.254")) {
                            byIface[name] = (text, isBridge)
                        }
                    }
                }
            }
            pointer = interface.ifa_next
        }

        return byIface
            .map { (iface: $0.key, ip: $0.value.ip, isBridge: $0.value.isBridge) }
            .sorted { lhs, rhs in
                if lhs.isBridge != rhs.isBridge { return lhs.isBridge }
                if lhs.iface == "en0" && rhs.iface != "en0" { return true }
                if rhs.iface == "en0" && lhs.iface != "en0" { return false }
                return lhs.iface < rhs.iface
            }
    }

    static func availableIPv4Map() -> [String: String] {
        var result: [String: String] = [:]
        for item in availableIPv4() {
            result[item.iface] = item.ip
        }
        return result
    }
}

// MARK: - Data 大端读写

extension Data {
    mutating func appendU8(_ value: UInt8) {
        append(value)
    }

    mutating func appendU32BE(_ value: UInt32) {
        var be = value.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }

    func readU8(_ offset: Int) -> UInt8 {
        guard offset >= 0, offset < count else { return 0 }
        return self[startIndex + offset]
    }

    func readU16BE(_ offset: Int) -> UInt16 {
        guard offset >= 0, offset + 2 <= count else { return 0 }
        return withUnsafeBytes { raw in
            UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
        }
    }

    func readU32BE(_ offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= count else { return 0 }
        return withUnsafeBytes { raw in
            UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
        }
    }

    func readU64BE(_ offset: Int) -> UInt64 {
        guard offset >= 0, offset + 8 <= count else { return 0 }
        return withUnsafeBytes { raw in
            UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
        }
    }
}

// MARK: - 视频包头（28 字节）
//
// 0  .. 3   magic "MRD1"
// 4         type   (0=config, 1=video)
// 5         flags  (bit0 = 关键帧, bit1 = ProRes422Proxy, bit2 = AES-GCM 加密载荷, bit3 = 广色域 P3)
// 6  .. 7   fragIndex（保留兼容字段，TCP 路径恒为 0）
// 8  .. 9   fragCount（保留兼容字段，TCP 路径恒为 1）
// 10 .. 13  frameID
// 14 .. 21  timestamp (被控端 uptime 微秒，用于算端到端延迟)
// 22 .. 25  totalLength (整帧字节数)
// 26 .. 27  encodeMicros (被控端编码耗时，微秒)

enum PacketType: UInt8 {
    case config = 0
    case video = 1
}

struct PacketHeader {
    static let keyframeFlag: UInt8 = 1
    static let proResFlag: UInt8 = 2
    static let encryptedFlag: UInt8 = 4
    /// 广色域标记（bit3），**只在 config 包上有意义**：
    /// 被控端发 HEVC 参数集 / ProRes 配置时带上，告诉主控端「这路流的色彩是 Display P3」
    /// （P3-D65 原色 + sRGB 传递函数 + BT.709 矩阵）。不带该位一律按 BT.709/sRGB 处理。
    /// 单帧 video 包不必重复携带：色彩只随参数集/配置变化，且包头长度不变，保持向后兼容。
    static let wideGamutFlag: UInt8 = 8
    var type: UInt8 = 0
    var flags: UInt8 = 0
    var fragIndex: UInt16 = 0
    var fragCount: UInt16 = 1
    var frameID: UInt32 = 0
    var timestamp: UInt64 = 0
    var totalLength: UInt32 = 0
    /// 被控端编码耗时（微秒），用于主控端把「端到端」拆成 编码 + 网络
    var encodeMicros: UInt16 = 0

    static var size: Int { Config.headerSize }

    func encoded() -> Data {
        var data = Data(count: PacketHeader.size)
        data.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress {
                encode(into: base)
            }
        }
        return data
    }

    func encode(into ptr: UnsafeMutableRawPointer) {
        ptr.storeBytes(of: Config.magic.bigEndian, toByteOffset: 0, as: UInt32.self)
        ptr.storeBytes(of: type, toByteOffset: 4, as: UInt8.self)
        ptr.storeBytes(of: flags, toByteOffset: 5, as: UInt8.self)
        ptr.storeBytes(of: fragIndex.bigEndian, toByteOffset: 6, as: UInt16.self)
        ptr.storeBytes(of: fragCount.bigEndian, toByteOffset: 8, as: UInt16.self)
        ptr.storeBytes(of: frameID.bigEndian, toByteOffset: 10, as: UInt32.self)
        ptr.storeBytes(of: timestamp.bigEndian, toByteOffset: 14, as: UInt64.self)
        ptr.storeBytes(of: totalLength.bigEndian, toByteOffset: 22, as: UInt32.self)
        ptr.storeBytes(of: encodeMicros.bigEndian, toByteOffset: 26, as: UInt16.self)
    }

    static func decode(_ data: Data) -> PacketHeader? {
        guard data.count >= PacketHeader.size, data.readU32BE(0) == Config.magic else { return nil }
        var header = PacketHeader()
        header.type = data.readU8(4)
        header.flags = data.readU8(5)
        header.fragIndex = data.readU16BE(6)
        header.fragCount = data.readU16BE(8)
        header.frameID = data.readU32BE(10)
        header.timestamp = data.readU64BE(14)
        header.totalLength = data.readU32BE(22)
        header.encodeMicros = data.readU16BE(26)
        return header
    }
}

// MARK: - 参数集打包/解包

enum VideoPacketizer {

    static func configPayload(parameterSets: [[UInt8]]) -> Data {
        var payload = Data()
        for set in parameterSets {
            payload.appendU32BE(UInt32(set.count))
            payload.append(contentsOf: set)
        }
        return payload
    }

    static func proResConfigPayload(
        width: Int,
        height: Int,
        codecType: CMVideoCodecType = kCMVideoCodecType_AppleProRes422Proxy
    ) -> Data {
        var payload = Data(capacity: 12)
        payload.appendU32BE(UInt32(max(width, 0)))
        payload.appendU32BE(UInt32(max(height, 0)))
        payload.appendU32BE(UInt32(codecType))
        return payload
    }

    static func proResConfigSpec(from payload: Data) -> (width: Int32, height: Int32, codecType: CMVideoCodecType)? {
        guard payload.count == 8 || payload.count == 12 else { return nil }
        let w = Int32(payload.readU32BE(0))
        let h = Int32(payload.readU32BE(4))
        guard w > 0, h > 0 else { return nil }
        let codecType: CMVideoCodecType = payload.count == 12
            ? CMVideoCodecType(payload.readU32BE(8))
            : kCMVideoCodecType_AppleProRes422Proxy
        return (w, h, codecType)
    }

    static func proResConfigDimensions(from payload: Data) -> (Int32, Int32)? {
        guard let spec = proResConfigSpec(from: payload) else { return nil }
        return (spec.width, spec.height)
    }

    static func configParameterSets(from payload: Data) -> [[UInt8]]? {
        var sets: [[UInt8]] = []
        var offset = 0
        while offset + 4 <= payload.count {
            let length = Int(payload.readU32BE(offset))
            offset += 4
            guard length > 0, offset + length <= payload.count else { return nil }
            sets.append([UInt8](payload.subdata(in: offset..<(offset + length))))
            offset += length
        }
        return (offset == payload.count && !sets.isEmpty) ? sets : nil
    }
}

// MARK: - TCP 长度前缀分帧（均摊 O(1) 游标，避免 removeSubrange O(N^2) 搬移）

final class MessageFramer {
    static let maxMessageLength = 16 * 1024 * 1024

    private var buffer = Data()
    private var readOffset = 0
    private(set) var hasProtocolError = false

    func append(_ data: Data) -> [Data] {
        guard !hasProtocolError, !data.isEmpty else { return [] }
        buffer.append(data)
        var frames: [Data] = []

        while buffer.count - readOffset >= 4 {
            let length = Int(buffer.readU32BE(readOffset))
            guard length > 0, length <= Self.maxMessageLength else {
                hasProtocolError = true
                buffer.removeAll(keepingCapacity: false)
                readOffset = 0
                break
            }
            let total = 4 + length
            guard buffer.count - readOffset >= total else { break }
            let start = buffer.startIndex + readOffset + 4
            let end = start + length
            frames.append(Data(buffer[start..<end]))
            readOffset += total
        }

        compactIfNeeded()
        return frames
    }

    func reset() {
        buffer.removeAll(keepingCapacity: true)
        readOffset = 0
        hasProtocolError = false
    }

    private func compactIfNeeded() {
        if readOffset >= buffer.count {
            buffer.removeAll(keepingCapacity: buffer.count <= 64 * 1024)
            readOffset = 0
        } else if readOffset >= 64 * 1024 && readOffset * 2 >= buffer.count {
            buffer.removeSubrange(0..<readOffset)
            readOffset = 0
        }
    }
}

// MARK: - 接收视频帧元数据

struct AssembledFrame {
    let blockBuffer: CMBlockBuffer
    let byteLength: Int
    let isKeyframe: Bool
    let isProRes: Bool
    let timestamp: UInt64
    let frameID: UInt32
    let encodeMicros: UInt16
    let hadDropBefore: Bool
}

// MARK: - 进程 CPU / 物理内存采样（低频遥测，1 秒/0.5 秒一次）

struct ProcessResourceSample: Equatable {
    let cpuPercent: Double
    let memoryMB: Double
}

/// 采样当前进程的 CPU%（全线程 user+system 时间差分 / 墙钟，单核 100% 口径，与活动监视器一致）
/// 与物理内存足迹（`task_vm_info.phys_footprint`，包含 IOSurface / Metal / VideoToolbox 缓冲）。
final class ProcessResourceSampler {
    private var previousCPUTimeSeconds: Double?
    private var previousSampleNanos: UInt64?

    static func cpuPercent(
        previousCPUTimeSeconds: Double,
        currentCPUTimeSeconds: Double,
        elapsedSeconds: Double
    ) -> Double {
        guard previousCPUTimeSeconds.isFinite,
              currentCPUTimeSeconds.isFinite,
              elapsedSeconds.isFinite,
              elapsedSeconds > 0,
              currentCPUTimeSeconds >= previousCPUTimeSeconds else {
            return 0
        }
        return ((currentCPUTimeSeconds - previousCPUTimeSeconds) / elapsedSeconds) * 100.0
    }

    static func bytesToMiB(_ bytes: UInt64) -> Double {
        Double(bytes) / (1024.0 * 1024.0)
    }

    static func currentCPUTimeSeconds() -> Double? {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return nil }
        let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000.0
        let sys = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000.0
        return user + sys
    }

    static func currentMemoryBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return UInt64(max(info.phys_footprint, 0))
    }

    func reset() {
        previousCPUTimeSeconds = nil
        previousSampleNanos = nil
    }

    func sample() -> ProcessResourceSample {
        let nowNanos = DispatchTime.now().uptimeNanoseconds
        let memoryMB = Self.bytesToMiB(Self.currentMemoryBytes())
        guard let cpuTime = Self.currentCPUTimeSeconds() else {
            return ProcessResourceSample(cpuPercent: 0, memoryMB: memoryMB)
        }
        var cpuPercent = 0.0
        if let prevCPU = previousCPUTimeSeconds,
           let prevNanos = previousSampleNanos,
           nowNanos > prevNanos {
            let elapsed = Double(nowNanos - prevNanos) / 1_000_000_000.0
            cpuPercent = Self.cpuPercent(
                previousCPUTimeSeconds: prevCPU,
                currentCPUTimeSeconds: cpuTime,
                elapsedSeconds: elapsed
            )
        }
        previousCPUTimeSeconds = cpuTime
        previousSampleNanos = nowNanos
        return ProcessResourceSample(cpuPercent: cpuPercent, memoryMB: memoryMB)
    }
}
