//
//  LinkPreset.swift
//  Hatch
//
//  链路预设：被控端根据「到主控端的实际连接」选择码率阶梯 / 帧率上限 / 突发系数 / GOP。
//  完全不涉及线协议字段；只影响被控端编码参数。
//
//  · local / thunderbolt：保持既有 LAN 行为（pixelRate × codec.bitsPerPixel，突发 4×，
//    GOP 沿用 CodecPreset 默认，不限制帧率），避免雷雳 4K120 回归退化。
//  · wifi / wan：走码率阶梯（【待实测】可调），限制帧率、降低突发系数、放宽 GOP。
//

import Foundation
import SystemConfiguration

enum LinkPreset: String, CaseIterable, Identifiable, Equatable, Sendable {
    case local
    case thunderbolt
    case wifi
    case wan

    var id: String { rawValue }

    var title: String {
        switch self {
        case .local: return "本地"
        case .thunderbolt: return "雷雳"
        case .wifi: return "Wi-Fi"
        case .wan: return "广域"
        }
    }

    /// 码率阶梯（Mbps）。local/thunderbolt 不走阶梯，返回空数组。
    /// wifi/wan 档位值为【待实测】初版。
    var ladderMbps: [Int] {
        switch self {
        case .local, .thunderbolt: return []
        case .wifi, .wan: return [4, 8, 12, 16]
        }
    }

    /// 帧率上限：local/thunderbolt 不限制（nil，保持跟随屏幕刷新率 / 用户覆盖）。
    var maxFPS: Double? {
        switch self {
        case .local, .thunderbolt: return nil
        case .wifi: return 60
        case .wan: return 30
        }
    }

    /// `kVTCompressionPropertyKey_DataRateLimits` 的突发系数：local/thunderbolt 保持现状 4×。
    var burstMultiplier: Double {
        switch self {
        case .local, .thunderbolt: return 4.0
        case .wifi: return 2.0
        case .wan: return 1.5
        }
    }

    /// GOP 秒数覆盖：nil 表示沿用 CodecPreset 默认（HEVC 3s / ProRes 1s）。
    var keyFrameIntervalSeconds: Int? {
        switch self {
        case .local, .thunderbolt: return nil
        case .wifi, .wan: return 2
        }
    }

    /// 码率下限：local/thunderbolt 沿用 Config.minBitrate；wifi/wan 取阶梯首档。
    var minBitrateBps: Int {
        switch self {
        case .local, .thunderbolt:
            return Config.minBitrate
        case .wifi, .wan:
            return (ladderMbps.first ?? 4) * 1_000_000
        }
    }

    func resolvedKeyFrameIntervalSeconds(codec: CodecPreset) -> Int {
        keyFrameIntervalSeconds ?? (codec.isProRes ? 1 : 3)
    }

    /// 解析后的目标码率（bps）。
    /// - local/thunderbolt：与原公式一致（pixelRate × codec.bitsPerPixel，夹在 [minBitrateBps, Config.maxBitrate]）。
    /// - wifi/wan：按码率阶梯查表（见 `ladderBitrate`）。
    static func resolvedBitrate(
        preset: LinkPreset,
        width: Int,
        height: Int,
        fps: Double,
        codec: CodecPreset,
        capMbps: Int? = nil
    ) -> Int {
        switch preset {
        case .local, .thunderbolt:
            let safeFPS = (fps.isFinite && fps > 0) ? fps : 1
            let pixelRate = Double(width * height) * safeFPS
            let computed = min(
                max(pixelRate * codec.bitsPerPixel, Double(preset.minBitrateBps)),
                Double(Config.maxBitrate)
            )
            return Int(computed)
        case .wifi, .wan:
            return preset.ladderBitrate(width: width, height: height, fps: fps, capMbps: capMbps)
        }
    }

    /// 运行期切档（已有编码会话、不改帧率）用的码率：先按预设的 `maxFPS` 夹住当前帧率，再解析码率。
    /// 不夹帧率的话，从高刷屏（如 120fps）直接切到 wan 会按 120fps 查表，算出高一档的码率。
    static func runtimeBitrate(
        preset: LinkPreset,
        width: Int,
        height: Int,
        effectiveFPS: Double,
        codec: CodecPreset,
        capMbps: Int? = nil
    ) -> Int {
        let capped = cappedPreferredFPS(preferredMaxFPS: effectiveFPS, presetMaxFPS: preset.maxFPS) ?? effectiveFPS
        return resolvedBitrate(preset: preset, width: width, height: height, fps: capped, codec: codec, capMbps: capMbps)
    }

    /// 阶梯查表：按 0.10 bits/pixel 估算目标 Mbps（WAN HEVC 4:2:0 起点，【待实测】），
    /// 取阶梯中第一个 >= 目标的值，都不够就取末档；结果再与上限取 min（上限不低于首档）。
    func ladderBitrate(width: Int, height: Int, fps: Double, capMbps: Int? = nil) -> Int {
        let ladder = ladderMbps.isEmpty ? [4] : ladderMbps
        let cap = capMbps ?? Self.defaultCapMbps(width: width, height: height, fps: fps)
        return Self.defaultBitrate(ladder: ladder, width: width, height: height, fps: fps, capMbps: cap)
    }

    static func defaultBitrate(ladder: [Int], width: Int, height: Int, fps: Double, capMbps: Int) -> Int {
        guard let first = ladder.first else { return 0 }
        let safeFPS = (fps.isFinite && fps > 0) ? fps : 1
        let targetMbps = Double(width) * Double(height) * safeFPS * 0.10 / 1_000_000
        let chosen = ladder.first(where: { Double($0) >= targetMbps }) ?? ladder[ladder.count - 1]
        let effectiveCap = max(capMbps, first)
        let mbps = min(chosen, effectiveCap)
        return mbps * 1_000_000
    }

    /// 默认码率上限表（来自 docs/wan-transport-analysis-2026-12-24.md §4.9，【待实测】可调）。
    static func defaultCapMbps(width: Int, height: Int, fps: Double) -> Int {
        let longEdge = max(width, height)
        let highFPS = fps.isFinite && fps > 45
        if longEdge <= 1920 {
            return highFPS ? 12 : 8
        }
        if longEdge <= 2560 {
            return highFPS ? 16 : 12
        }
        return 16
    }

    /// 合并「用户/屏幕目标的帧率上限」与「链路预设的帧率上限」。
    static func cappedPreferredFPS(preferredMaxFPS: Double?, presetMaxFPS: Double?) -> Double? {
        switch (preferredMaxFPS, presetMaxFPS) {
        case let (preferred?, preset?):
            return min(preferred, preset)
        case let (nil, preset?):
            return preset
        case let (preferred?, nil):
            return preferred
        case (nil, nil):
            return nil
        }
    }

    // MARK: - 被控端本地链路判定（纯函数）

    static let loopbackInterfaceNames: Set<String> = ["lo0"]

    /// 通过 SystemConfiguration 读取当前 Wi-Fi（IEEE 802.11）BSD 接口名（如 en0/en1）。
    static func wifiInterfaceNames() -> Set<String> {
        guard let interfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else { return [] }
        let wifiType = kSCNetworkInterfaceTypeIEEE80211 as String
        var names = Set<String>()
        for interface in interfaces {
            guard let type = SCNetworkInterfaceGetInterfaceType(interface) as String?,
                  type == wifiType,
                  let bsdName = SCNetworkInterfaceGetBSDName(interface) as String? else { continue }
            names.insert(bsdName)
        }
        return names
    }

    /// 单条连接的链路判定：bridge* → 雷雳；loopback/lo0 → 本地；Wi-Fi → Wi-Fi；其余 → 本地。
    static func detect(
        isLoopback: Bool,
        isBridge: Bool,
        interfaceName: String?,
        isWifiInterface: Bool
    ) -> LinkPreset {
        if isBridge { return .thunderbolt }
        if let name = interfaceName, name.hasPrefix("bridge") { return .thunderbolt }
        if isLoopback { return .local }
        if let name = interfaceName, loopbackInterfaceNames.contains(name) { return .local }
        if isWifiInterface { return .wifi }
        if let name = interfaceName, wifiInterfaceNames().contains(name) { return .wifi }
        return .local
    }

    /// 多对端聚合：空 → 本地；含广域 → 广域；含 Wi-Fi → Wi-Fi；全雷雳 → 雷雳；其余 → 本地。
    static func aggregate(peerPresets: [LinkPreset]) -> LinkPreset {
        guard !peerPresets.isEmpty else { return .local }
        if peerPresets.contains(.wan) { return .wan }
        if peerPresets.contains(.wifi) { return .wifi }
        if peerPresets.allSatisfy({ $0 == .thunderbolt }) { return .thunderbolt }
        return .local
    }
}
