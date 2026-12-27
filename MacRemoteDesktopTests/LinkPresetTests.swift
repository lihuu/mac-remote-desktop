import XCTest
@testable import Hatch

final class LinkPresetTests: XCTestCase {

    // MARK: - 预设参数表

    func testLinkPresetParameterTable() {
        XCTAssertEqual(LinkPreset.allCases, [.local, .thunderbolt, .wifi, .wan])

        for preset in [LinkPreset.local, .thunderbolt] {
            XCTAssertTrue(preset.ladderMbps.isEmpty, "\(preset) 不走码率阶梯")
            XCTAssertNil(preset.maxFPS, "\(preset) 不限制帧率")
            XCTAssertEqual(preset.burstMultiplier, 4.0)
            XCTAssertNil(preset.keyFrameIntervalSeconds, "\(preset) GOP 沿用 CodecPreset 默认")
            XCTAssertEqual(preset.minBitrateBps, Config.minBitrate)
            XCTAssertEqual(preset.minBitrateBps, 25_000_000)
        }
        XCTAssertFalse(LinkPreset.local.title.isEmpty)
        XCTAssertNotEqual(LinkPreset.local.title, LinkPreset.thunderbolt.title)

        for preset in [LinkPreset.wifi, .wan] {
            XCTAssertEqual(preset.ladderMbps, [4, 8, 12, 16])
            XCTAssertEqual(preset.keyFrameIntervalSeconds, 2)
            XCTAssertEqual(preset.minBitrateBps, 4_000_000)
        }
        XCTAssertEqual(LinkPreset.wifi.maxFPS, 60)
        XCTAssertEqual(LinkPreset.wan.maxFPS, 30)
        XCTAssertEqual(LinkPreset.wifi.burstMultiplier, 2.0)
        XCTAssertEqual(LinkPreset.wan.burstMultiplier, 1.5)
    }

    func testResolvedKeyFrameIntervalSeconds() {
        // local/thunderbolt 沿用 CodecPreset 默认：HEVC 3s / ProRes 1s
        for preset in [LinkPreset.local, .thunderbolt] {
            XCTAssertEqual(preset.resolvedKeyFrameIntervalSeconds(codec: .hevcHigh), 3)
            XCTAssertEqual(preset.resolvedKeyFrameIntervalSeconds(codec: .hevc444), 3)
            XCTAssertEqual(preset.resolvedKeyFrameIntervalSeconds(codec: .proResProxy), 1)
            XCTAssertEqual(preset.resolvedKeyFrameIntervalSeconds(codec: .proRes4444), 1)
        }
        // wifi/wan 统一覆盖为 2s（【待实测】可调）
        for preset in [LinkPreset.wifi, .wan] {
            for codec in CodecPreset.allCases {
                XCTAssertEqual(preset.resolvedKeyFrameIntervalSeconds(codec: codec), 2)
            }
        }
    }

    // MARK: - 码率查表

    func testLocalAndThunderboltResolvedBitrateMatchesLegacyFormula() {
        for preset in [LinkPreset.local, .thunderbolt] {
            // 4K60 hevc444: 3840*2160*60*0.22 = 109.486Mbps（在 [25M, 320M] 内）
            let uhd60 = LinkPreset.resolvedBitrate(
                preset: preset, width: 3840, height: 2160, fps: 60, codec: .hevc444
            )
            XCTAssertEqual(uhd60, Int(3840.0 * 2160.0 * 60.0 * 0.22))
            XCTAssertEqual(uhd60, 109_486_080)

            // 1080p30 hevcHigh: 12.44Mbps < 25M 下限 → 地板抬高到 Config.minBitrate
            let fhd30 = LinkPreset.resolvedBitrate(
                preset: preset, width: 1920, height: 1080, fps: 30, codec: .hevcHigh
            )
            XCTAssertEqual(fhd30, Config.minBitrate)

            // 4K60 proRes4444: ~1095Mbps > 320M 上限 → 封顶 Config.maxBitrate
            let proRes = LinkPreset.resolvedBitrate(
                preset: preset, width: 3840, height: 2160, fps: 60, codec: .proRes4444
            )
            XCTAssertEqual(proRes, Config.maxBitrate)
        }
    }

    func testWANDefaultCapTable() {
        XCTAssertEqual(LinkPreset.defaultCapMbps(width: 1920, height: 1080, fps: 30), 8)
        XCTAssertEqual(LinkPreset.defaultCapMbps(width: 1920, height: 1080, fps: 60), 12)
        XCTAssertEqual(LinkPreset.defaultCapMbps(width: 2560, height: 1440, fps: 30), 12)
        XCTAssertEqual(LinkPreset.defaultCapMbps(width: 2560, height: 1440, fps: 60), 16)
        XCTAssertEqual(LinkPreset.defaultCapMbps(width: 3840, height: 2160, fps: 60), 16)
        XCTAssertEqual(LinkPreset.defaultCapMbps(width: 3840, height: 2160, fps: 30), 16)
        // fps = 45 不算 > 45（低帧率档）
        XCTAssertEqual(LinkPreset.defaultCapMbps(width: 1920, height: 1080, fps: 45), 8)
        XCTAssertEqual(LinkPreset.defaultCapMbps(width: 1920, height: 1080, fps: 45.1), 12)
        // 竖屏按长边判定
        XCTAssertEqual(LinkPreset.defaultCapMbps(width: 1080, height: 1920, fps: 60), 12)
    }

    func testWANResolvedBitrateLadderTable() {
        let cases: [(w: Int, h: Int, fps: Double, mbps: Int)] = [
            (1920, 1080, 30, 8),
            (1920, 1080, 60, 12),
            (2560, 1440, 30, 12),
            (2560, 1440, 60, 16),
            (3840, 2160, 60, 16)
        ]
        for item in cases {
            for preset in [LinkPreset.wan, .wifi] {
                let bps = LinkPreset.resolvedBitrate(
                    preset: preset,
                    width: item.w,
                    height: item.h,
                    fps: item.fps,
                    codec: .hevcHigh
                )
                XCTAssertEqual(
                    bps,
                    item.mbps * 1_000_000,
                    "\(item.w)x\(item.h)@\(item.fps) (\(preset)) 应为 \(item.mbps)Mbps"
                )
            }
        }
    }

    func testLadderBitrateRespectsExplicitCapAndFloor() {
        // 1080p60 阶梯值 16M，但显式 cap 8M → 8M
        XCTAssertEqual(
            LinkPreset.resolvedBitrate(preset: .wan, width: 1920, height: 1080, fps: 60, codec: .hevcHigh, capMbps: 8),
            8_000_000
        )
        // cap 低于首档 4M → 下限不低于 ladder.first
        XCTAssertEqual(
            LinkPreset.resolvedBitrate(preset: .wan, width: 1920, height: 1080, fps: 30, codec: .hevcHigh, capMbps: 2),
            4_000_000
        )
        // 目标低于首档 → 取首档
        XCTAssertEqual(
            LinkPreset.resolvedBitrate(preset: .wifi, width: 640, height: 360, fps: 30, codec: .hevcHigh),
            4_000_000
        )
    }

    func testDefaultBitrateSelectsFirstLadderEntryAtLeastTarget() {
        // 空阶梯
        XCTAssertEqual(LinkPreset.defaultBitrate(ladder: [], width: 1920, height: 1080, fps: 30, capMbps: 8), 0)
        // 1920*1080*30*0.10/1e6 = 6.22 Mbps → 8
        XCTAssertEqual(LinkPreset.defaultBitrate(ladder: [4, 8, 12, 16], width: 1920, height: 1080, fps: 30, capMbps: 16), 8_000_000)
        // 1920*1080*60*0.10/1e6 = 12.44 Mbps → 16，但 cap 12 → 12
        XCTAssertEqual(LinkPreset.defaultBitrate(ladder: [4, 8, 12, 16], width: 1920, height: 1080, fps: 60, capMbps: 12), 12_000_000)
        // 超过末档 → 取 ladder.last，再受 cap 约束
        XCTAssertEqual(LinkPreset.defaultBitrate(ladder: [4, 8, 12, 16], width: 3840, height: 2160, fps: 60, capMbps: 50), 16_000_000)
        XCTAssertEqual(LinkPreset.defaultBitrate(ladder: [4, 8, 12, 16], width: 3840, height: 2160, fps: 60, capMbps: 12), 12_000_000)
        // fps <= 0 按 1 处理，不崩溃
        XCTAssertEqual(LinkPreset.defaultBitrate(ladder: [4, 8, 12, 16], width: 1920, height: 1080, fps: 0, capMbps: 16), 4_000_000)
    }

    func testRuntimeBitrateCapsFPSBeforeLadder() {
        // 高刷屏（120fps）+ wan 上限 30：先夹到 30 再查表 → 1080p30 = 8Mbps
        XCTAssertEqual(
            LinkPreset.runtimeBitrate(preset: .wan, width: 1920, height: 1080, effectiveFPS: 120, codec: .hevcHigh),
            8_000_000
        )
        // 未夹帧率直接查表会落在 12Mbps，证明帧率上限确实参与了计算
        XCTAssertEqual(
            LinkPreset.resolvedBitrate(preset: .wan, width: 1920, height: 1080, fps: 120, codec: .hevcHigh),
            12_000_000
        )
        // 60fps + wan 上限 30：夹到 30 → 同样 8Mbps（与 60fps 的 12Mbps 不同）
        XCTAssertEqual(
            LinkPreset.runtimeBitrate(preset: .wan, width: 1920, height: 1080, effectiveFPS: 60, codec: .hevcHigh),
            8_000_000
        )
        // 已经在上限内 / 无上限的档位不受影响
        XCTAssertEqual(
            LinkPreset.runtimeBitrate(preset: .wifi, width: 1920, height: 1080, effectiveFPS: 60, codec: .hevcHigh),
            12_000_000
        )
        XCTAssertEqual(
            LinkPreset.runtimeBitrate(preset: .local, width: 1920, height: 1080, effectiveFPS: 30, codec: .hevcHigh),
            Config.minBitrate
        )
        XCTAssertEqual(
            LinkPreset.runtimeBitrate(preset: .thunderbolt, width: 3840, height: 2160, effectiveFPS: 120, codec: .hevcHigh),
            Int(3840.0 * 2160.0 * 120.0 * CodecPreset.hevcHigh.bitsPerPixel)
        )
    }

    // MARK: - 帧率上限组合

    func testCappedPreferredFPS() {
        XCTAssertNil(LinkPreset.cappedPreferredFPS(preferredMaxFPS: nil, presetMaxFPS: nil))
        XCTAssertEqual(LinkPreset.cappedPreferredFPS(preferredMaxFPS: 120, presetMaxFPS: nil), 120)
        XCTAssertEqual(LinkPreset.cappedPreferredFPS(preferredMaxFPS: nil, presetMaxFPS: 30), 30)
        XCTAssertEqual(LinkPreset.cappedPreferredFPS(preferredMaxFPS: nil, presetMaxFPS: 60), 60)
        XCTAssertEqual(LinkPreset.cappedPreferredFPS(preferredMaxFPS: 120, presetMaxFPS: 30), 30)
        XCTAssertEqual(LinkPreset.cappedPreferredFPS(preferredMaxFPS: 24, presetMaxFPS: 60), 24)
    }

    func testCappedPreferredFPSComposesWithResolvedTargetFPS() {
        func resolve(refresh: Double, preferred: Double?, preset: LinkPreset) -> Double {
            let capped = LinkPreset.cappedPreferredFPS(preferredMaxFPS: preferred, presetMaxFPS: preset.maxFPS)
            return CaptureEncoder.resolvedTargetFPS(displayRefreshRate: refresh, preferredMaxFPS: capped)
        }
        // 120Hz 屏 + WAN 30fps 上限 → 30
        XCTAssertEqual(resolve(refresh: 120, preferred: nil, preset: .wan), 30)
        // 120Hz 屏 + Wi-Fi 60fps 上限 → 60
        XCTAssertEqual(resolve(refresh: 120, preferred: nil, preset: .wifi), 60)
        // 120Hz 屏 + local 不限制 → 保持 120（雷雳 4K120 不退化）
        XCTAssertEqual(resolve(refresh: 120, preferred: nil, preset: .local), 120)
        XCTAssertEqual(resolve(refresh: 120, preferred: nil, preset: .thunderbolt), 120)
        // 用户覆盖 90 + WAN 30 → 30；用户覆盖 24 + Wi-Fi 60 → 24
        XCTAssertEqual(resolve(refresh: 120, preferred: 90, preset: .wan), 30)
        XCTAssertEqual(resolve(refresh: 120, preferred: 24, preset: .wifi), 24)
        // 90Hz 屏 + Wi-Fi 60 → 60
        XCTAssertEqual(resolve(refresh: 90, preferred: nil, preset: .wifi), 60)
    }

    // MARK: - 三处 preset 驱动（burst / GOP / bitrate）

    func testPresetDrivesBitrateBurstAndGOP() {
        let width = 1920, height = 1080
        let fps = 60.0
        let codec = CodecPreset.hevcHigh

        // local：legacy 公式 + 4× burst + GOP 3s
        let localBps = LinkPreset.resolvedBitrate(preset: .local, width: width, height: height, fps: fps, codec: codec)
        // 1080p60 × 0.20bpp ≈ 24.9Mbps，低于 Config.minBitrate 时按 25Mbps 夹取（与旧行为一致）
        XCTAssertEqual(localBps, max(Int(1920.0 * 1080.0 * 60.0 * 0.20), Config.minBitrate))
        XCTAssertEqual(
            CaptureEncoder.dataRateLimitBytes(bitrateBps: localBps, burstMultiplier: LinkPreset.local.burstMultiplier, windowSeconds: 0.5),
            Int((Double(localBps) * 4.0 / 8.0 * 0.5).rounded())
        )
        XCTAssertEqual(LinkPreset.local.resolvedKeyFrameIntervalSeconds(codec: codec), 3)

        // wifi：阶梯 12M + 2× burst + GOP 2s
        let wifiBps = LinkPreset.resolvedBitrate(preset: .wifi, width: width, height: height, fps: fps, codec: codec)
        XCTAssertEqual(wifiBps, 12_000_000)
        XCTAssertEqual(
            CaptureEncoder.dataRateLimitBytes(bitrateBps: wifiBps, burstMultiplier: LinkPreset.wifi.burstMultiplier, windowSeconds: 0.5),
            1_500_000
        )
        XCTAssertEqual(LinkPreset.wifi.resolvedKeyFrameIntervalSeconds(codec: codec), 2)

        // wan：阶梯 12M + 1.5× burst + GOP 2s
        let wanBps = LinkPreset.resolvedBitrate(preset: .wan, width: width, height: height, fps: fps, codec: codec, capMbps: 12)
        XCTAssertEqual(wanBps, 12_000_000)
        XCTAssertEqual(
            CaptureEncoder.dataRateLimitBytes(bitrateBps: wanBps, burstMultiplier: LinkPreset.wan.burstMultiplier, windowSeconds: 0.5),
            1_125_000
        )
        XCTAssertEqual(LinkPreset.wan.resolvedKeyFrameIntervalSeconds(codec: codec), 2)
    }

    func testBitrateUpdatePlanForRuntimeApply() {
        let update = CaptureEncoder.bitrateUpdate(
            bps: 8_000_000,
            burstMultiplier: LinkPreset.wan.burstMultiplier,
            keyFrameIntervalSeconds: 2,
            fps: 30
        )
        XCTAssertEqual(
            update,
            CaptureEncoder.BitrateUpdate(
                averageBitRateBps: 8_000_000,
                dataRateLimitBytes: 750_000,
                dataRateLimitWindowSeconds: 0.5,
                maxKeyFrameIntervalFrames: 60,
                maxKeyFrameIntervalDurationSeconds: 2
            )
        )

        // 120fps 屏幕但 preset 已把 resolvedFPS 压到 30：帧间隔按实际 fps 算
        let localUpdate = CaptureEncoder.bitrateUpdate(
            bps: 100_000_000,
            burstMultiplier: LinkPreset.local.burstMultiplier,
            keyFrameIntervalSeconds: 3,
            fps: 120
        )
        XCTAssertEqual(localUpdate?.maxKeyFrameIntervalFrames, 360)
        XCTAssertEqual(localUpdate?.dataRateLimitBytes, 25_000_000)

        // 非法参数返回 nil
        XCTAssertNil(CaptureEncoder.bitrateUpdate(bps: 0, burstMultiplier: 1.5, keyFrameIntervalSeconds: 2, fps: 30))
        XCTAssertNil(CaptureEncoder.bitrateUpdate(bps: 8_000_000, burstMultiplier: 1.5, keyFrameIntervalSeconds: 0, fps: 30))
        XCTAssertNil(CaptureEncoder.bitrateUpdate(bps: 8_000_000, burstMultiplier: -1, keyFrameIntervalSeconds: 2, fps: 30))
        XCTAssertNil(CaptureEncoder.bitrateUpdate(bps: 8_000_000, burstMultiplier: .nan, keyFrameIntervalSeconds: 2, fps: 30))
    }

    func testApplyBitrateAndPresetWithoutSessionReturnFalse() {
        let encoder = CaptureEncoder()
        XCTAssertFalse(encoder.applyBitrate(bps: 8_000_000, burstMultiplier: 1.5, keyFrameIntervalSeconds: 2))
        XCTAssertFalse(encoder.applyBitrate(bps: 0, burstMultiplier: 1.5, keyFrameIntervalSeconds: 2))
        XCTAssertFalse(encoder.applyLinkPreset(.wan))
        XCTAssertFalse(encoder.applyLinkPreset(.local))
        XCTAssertEqual(encoder.bitrate, 0)
        XCTAssertFalse(encoder.running)
    }

    // MARK: - 链路判定纯函数

    func testDetectLinkPreset() {
        // bridge* → 雷雳
        XCTAssertEqual(LinkPreset.detect(isLoopback: false, isBridge: true, interfaceName: "en0", isWifiInterface: false), .thunderbolt)
        XCTAssertEqual(LinkPreset.detect(isLoopback: false, isBridge: false, interfaceName: "bridge0", isWifiInterface: false), .thunderbolt)
        XCTAssertEqual(LinkPreset.detect(isLoopback: false, isBridge: false, interfaceName: "bridge1", isWifiInterface: true), .thunderbolt)
        // loopback / lo0 → 本地
        XCTAssertEqual(LinkPreset.detect(isLoopback: true, isBridge: false, interfaceName: nil, isWifiInterface: false), .local)
        XCTAssertEqual(LinkPreset.detect(isLoopback: false, isBridge: false, interfaceName: "lo0", isWifiInterface: false), .local)
        // Wi-Fi
        XCTAssertEqual(LinkPreset.detect(isLoopback: false, isBridge: false, interfaceName: "en99", isWifiInterface: true), .wifi)
        // 其余有线/未知 → 本地
        XCTAssertEqual(LinkPreset.detect(isLoopback: false, isBridge: false, interfaceName: "en99", isWifiInterface: false), .local)
        XCTAssertEqual(LinkPreset.detect(isLoopback: false, isBridge: false, interfaceName: nil, isWifiInterface: false), .local)
        // 若本机存在真实 Wi-Fi 接口名，按接口名也能判成 .wifi
        if let wifiName = LinkPreset.wifiInterfaceNames().first {
            XCTAssertEqual(
                LinkPreset.detect(isLoopback: false, isBridge: false, interfaceName: wifiName, isWifiInterface: false),
                .wifi
            )
        }
    }

    func testAggregateLinkPresets() {
        XCTAssertEqual(LinkPreset.aggregate(peerPresets: []), .local)
        XCTAssertEqual(LinkPreset.aggregate(peerPresets: [.thunderbolt]), .thunderbolt)
        XCTAssertEqual(LinkPreset.aggregate(peerPresets: [.thunderbolt, .thunderbolt]), .thunderbolt)
        XCTAssertEqual(LinkPreset.aggregate(peerPresets: [.thunderbolt, .local]), .local)
        XCTAssertEqual(LinkPreset.aggregate(peerPresets: [.wifi]), .wifi)
        XCTAssertEqual(LinkPreset.aggregate(peerPresets: [.wifi, .local]), .wifi)
        XCTAssertEqual(LinkPreset.aggregate(peerPresets: [.wifi, .thunderbolt]), .wifi)
        XCTAssertEqual(LinkPreset.aggregate(peerPresets: [.wan]), .wan)
        XCTAssertEqual(LinkPreset.aggregate(peerPresets: [.wan, .wifi]), .wan)
        XCTAssertEqual(LinkPreset.aggregate(peerPresets: [.wan, .thunderbolt]), .wan)
        XCTAssertEqual(LinkPreset.aggregate(peerPresets: [.local]), .local)
    }
}
