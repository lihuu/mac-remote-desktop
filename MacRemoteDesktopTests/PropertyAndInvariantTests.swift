import XCTest
import AppKit
import CoreGraphics
@testable import MacRemoteDesktop

/// 确定性 SplitMix64 伪随机数生成器：保证所有 Property Test 100% 可复现。
private struct SeededRNG: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextDouble(in range: ClosedRange<Double>) -> Double {
        let unit = Double(next() >> 11) / Double(1 << 53)
        return range.lowerBound + unit * (range.upperBound - range.lowerBound)
    }

    mutating func nextBool() -> Bool {
        (next() & 1) == 1
    }
}

private final class PropertyMockVirtualDisplayManager: VirtualDisplayManaging {
    var isActive: Bool = false
    var displayID: CGDirectDisplayID = 0
    var currentWidth: Int = 0
    var currentHeight: Int = 0
    var currentRefreshRate: Double = 0
    var currentHiDPI: Bool = true
    var shouldFailEnsure = false
    var shouldFailUpdate = false

    func ensureDisplay(width: Int, height: Int, refreshRate: Double, hiDPI: Bool) -> CGDirectDisplayID? {
        guard !shouldFailEnsure else { return nil }
        isActive = true
        displayID = 777
        currentWidth = width
        currentHeight = height
        currentRefreshRate = refreshRate
        currentHiDPI = hiDPI
        return displayID
    }

    func updateMode(width: Int, height: Int, refreshRate: Double, hiDPI: Bool) -> Bool {
        guard isActive, !shouldFailUpdate else { return false }
        currentWidth = width
        currentHeight = height
        currentRefreshRate = refreshRate
        currentHiDPI = hiDPI
        return true
    }

    func teardown() {
        isActive = false
        displayID = 0
        currentWidth = 0
        currentHeight = 0
        currentRefreshRate = 0
    }
}

private final class PropertyMockLaunchManager: LaunchAtLoginManaging {
    var status: LaunchAtLoginStatus = .disabled
    func setEnabled(_ enabled: Bool) throws {
        status = enabled ? .enabled : .disabled
    }
}

final class PropertyAndInvariantTests: XCTestCase {

    // MARK: - 1. Framing (c55883c / 7f2bb9e / 5626559 + O(N^2)->O(N) + zero-length guard)

    func testProperty_MessageFramerAndFilePacketFramer_ArbitrarySplitAndCoalesce() {
        var rng = SeededRNG(seed: 0xDEAD_BEEF_0001)

        for _ in 0..<200 {
            let count = Int.random(in: 1...40, using: &rng)
            var expectedControl: [Data] = []
            var controlStream = Data()
            var expectedFile: [(UInt8, Data)] = []
            var fileStream = Data()

            for _ in 0..<count {
                let len = Int.random(in: 1...512, using: &rng)
                var payload = Data(count: len)
                for i in 0..<len {
                    payload[i] = UInt8.random(in: 0...255, using: &rng)
                }
                expectedControl.append(payload)
                controlStream.appendU32BE(UInt32(len))
                controlStream.append(payload)

                let typeRaw = UInt8.random(in: 1...11, using: &rng)
                let fileLen = rng.nextBool() ? 0 : len
                let filePayload = fileLen == 0 ? Data() : payload
                expectedFile.append((typeRaw, filePayload))
                fileStream.appendU8(typeRaw)
                fileStream.appendU32BE(UInt32(fileLen))
                fileStream.append(filePayload)
            }

            let msgFramer = MessageFramer()
            var actualControl: [Data] = []
            var offset = 0
            while offset < controlStream.count {
                let step = Int.random(in: 1...max(1, controlStream.count - offset), using: &rng)
                actualControl.append(contentsOf: msgFramer.append(controlStream.subdata(in: offset..<(offset + step))))
                offset += step
            }
            XCTAssertEqual(actualControl, expectedControl)
            XCTAssertFalse(msgFramer.hasProtocolError)

            let fileFramer = FilePacketFramer()
            var actualFile: [(UInt8, Data)] = []
            offset = 0
            while offset < fileStream.count {
                let step = Int.random(in: 1...max(1, fileStream.count - offset), using: &rng)
                actualFile.append(contentsOf: fileFramer.append(fileStream.subdata(in: offset..<(offset + step))))
                offset += step
            }
            XCTAssertEqual(actualFile.count, expectedFile.count)
            for (lhs, rhs) in zip(actualFile, expectedFile) {
                XCTAssertEqual(lhs.0, rhs.0)
                XCTAssertEqual(lhs.1, rhs.1)
            }
            XCTAssertFalse(fileFramer.hasProtocolError)
        }

        // 零长度与超限包均应置 hasProtocolError 并拒绝后续脏数据
        var zeroLen = Data()
        zeroLen.appendU32BE(0)
        let badMsgFramer = MessageFramer()
        XCTAssertTrue(badMsgFramer.append(zeroLen).isEmpty)
        XCTAssertTrue(badMsgFramer.hasProtocolError)
        XCTAssertTrue(badMsgFramer.append(Data([0, 0, 0, 1, 0x41])).isEmpty)
    }

    // MARK: - 2. PacketHeader Round-Trip (7f2bb9e / fed9692)

    func testProperty_PacketHeader_RoundTripAndInvalidMagicRejection() {
        var rng = SeededRNG(seed: 0xDEAD_BEEF_0002)

        for _ in 0..<500 {
            let header = PacketHeader(
                type: UInt8.random(in: 0...255, using: &rng),
                flags: UInt8.random(in: 0...255, using: &rng),
                fragIndex: UInt16.random(in: 0...UInt16.max, using: &rng),
                fragCount: UInt16.random(in: 0...UInt16.max, using: &rng),
                frameID: UInt32.random(in: 0...UInt32.max, using: &rng),
                timestamp: UInt64.random(in: 0...UInt64.max, using: &rng),
                totalLength: UInt32.random(in: 0...UInt32.max, using: &rng),
                encodeMicros: UInt16.random(in: 0...UInt16.max, using: &rng)
            )
            let encoded = header.encoded()
            XCTAssertEqual(encoded.count, PacketHeader.size)
            let decoded = PacketHeader.decode(encoded)
            XCTAssertNotNil(decoded)
            XCTAssertEqual(decoded?.type, header.type)
            XCTAssertEqual(decoded?.flags, header.flags)
            XCTAssertEqual(decoded?.fragIndex, header.fragIndex)
            XCTAssertEqual(decoded?.fragCount, header.fragCount)
            XCTAssertEqual(decoded?.frameID, header.frameID)
            XCTAssertEqual(decoded?.timestamp, header.timestamp)
            XCTAssertEqual(decoded?.totalLength, header.totalLength)
            XCTAssertEqual(decoded?.encodeMicros, header.encodeMicros)

            // 损坏 magic 必须被拒绝
            var corrupted = encoded
            corrupted[0] ^= 0xFF
            XCTAssertNil(PacketHeader.decode(corrupted))
            // 截断包头必须被拒绝
            XCTAssertNil(PacketHeader.decode(encoded.prefix(PacketHeader.size - 1)))
        }
    }

    // MARK: - 3. Render PTS Monotonicity (b5e7c44)

    func testProperty_ClientRenderPTS_StrictMonotonicityAcrossClockSkews() {
        var rng = SeededRNG(seed: 0xDEAD_BEEF_0003)
        var lastPTS: UInt64 = 0

        for _ in 0..<500 {
            let hostMicros = rng.nextBool()
                ? UInt64.random(in: 0...1_000_000, using: &rng)
                : UInt64.random(in: 0...(UInt64.max / 2), using: &rng)
            let nextPTS = ClientSession.nextRenderPTSMicros(hostMicros: hostMicros, lastRenderPTSMicros: lastPTS)
            XCTAssertGreaterThan(nextPTS, lastPTS)
            XCTAssertGreaterThanOrEqual(nextPTS, max(hostMicros, 1))
            lastPTS = nextPTS
        }
    }

    // MARK: - 4. Client Decoder Continuity & Main-Thread Drop Race Fix (fed9692 / Counterexample #2)

    func testProperty_ClientDecoder_ContinuityAndMainBackpressureRaceFix() {
        var rng = SeededRNG(seed: 0xDEAD_BEEF_0004)

        for _ in 0..<300 {
            var awaitingKeyframe = true
            var lastRenderedID: UInt32?
            var currentID = UInt32.max - 3 // 覆盖 UInt32 回绕边界

            for _ in 0..<30 {
                let isKey = Int.random(in: 0...7, using: &rng) == 0
                let hadDrop = Int.random(in: 0...9, using: &rng) == 0
                let gap = Int.random(in: 0...4, using: &rng) == 0 ? UInt32.random(in: 1...3, using: &rng) : 0
                currentID &+= (1 + gap)

                let accepted = ClientSession.shouldAcceptDecodedFrame(
                    isKeyframe: isKey,
                    awaitingKeyframe: awaitingKeyframe,
                    hadDropBefore: hadDrop,
                    frameID: currentID,
                    lastRenderedFrameID: lastRenderedID
                )

                if isKey {
                    XCTAssertTrue(accepted, "IDR 必须无条件接受以恢复参考链")
                } else {
                    let expectedContiguous = lastRenderedID.map { currentID == $0 &+ 1 } ?? false
                    XCTAssertEqual(accepted, !awaitingKeyframe && !hadDrop && expectedContiguous)
                }

                if accepted {
                    awaitingKeyframe = false
                    lastRenderedID = currentID
                } else {
                    awaitingKeyframe = true
                }
            }
        }

        // 反例回归：主线程在 frame N 因 !isReadyForMoreMediaData 丢弃后，
        // 紧随其后已入主队列的 frame N+1（P 帧）绝对不能在无新 IDR 前上屏
        for _ in 0..<200 {
            var mainAwaiting = false
            let dropN = ClientSession.evaluateMainRendererStep(
                isKeyframe: false,
                mainAwaitingKeyframe: &mainAwaiting,
                rendererNeedsFlush: rng.nextBool(),
                rendererReadyForMore: false
            )
            XCTAssertFalse(dropN.enqueue)
            XCTAssertTrue(dropN.requestKeyframe)
            XCTAssertTrue(mainAwaiting)

            // N+1 到达时，即使此时 rendererReadyForMore 已恢复 true，也必须丢弃等待 IDR
            let stepNPlus1 = ClientSession.evaluateMainRendererStep(
                isKeyframe: false,
                mainAwaitingKeyframe: &mainAwaiting,
                rendererNeedsFlush: false,
                rendererReadyForMore: true
            )
            XCTAssertFalse(stepNPlus1.enqueue)
            XCTAssertTrue(mainAwaiting)

            // 只有新 IDR 到来才会解除 mainAwaiting
            let stepIDR = ClientSession.evaluateMainRendererStep(
                isKeyframe: true,
                mainAwaitingKeyframe: &mainAwaiting,
                rendererNeedsFlush: rng.nextBool(),
                rendererReadyForMore: false
            )
            XCTAssertTrue(stepIDR.enqueue)
            XCTAssertFalse(mainAwaiting)
        }
    }

    // MARK: - 5. Host Multi-Peer Video Dispatch & Cached IDR Isolation (Counterexample #1)

    func testProperty_HostTransport_MultiPeerIsolationAndContiguity() {
        var rng = SeededRNG(seed: 0xDEAD_BEEF_0005)

        for _ in 0..<300 {
            var peerA = HostTransport.VideoPeerDispatchState()
            var peerB: HostTransport.VideoPeerDispatchState?

            // 先发首帧 IDR 给 A
            let d0 = HostTransport.evaluateVideoDispatch(state: &peerA, isKeyframe: true, isTargetedCachedKeyframe: false)
            XCTAssertEqual(d0, .send(frameID: 1))
            XCTAssertFalse(peerA.awaitingKeyframe)

            var lastAID: UInt32 = 1
            var lastBID: UInt32 = 0

            for step in 0..<40 {
                if step == 5 {
                    let prevAAwaiting = peerA.awaitingKeyframe
                    // Peer B 中途加入，仅向 B 补发缓存 IDR
                    var b = HostTransport.VideoPeerDispatchState()
                    let cachedDecision = HostTransport.evaluateVideoDispatch(state: &b, isKeyframe: true, isTargetedCachedKeyframe: true)
                    XCTAssertEqual(cachedDecision, .send(frameID: 1))
                    XCTAssertTrue(b.awaitingKeyframe, "B 收到历史缓存 IDR 后仍须等下一个实时 IDR，避免与旧 GOP P 帧错配")
                    peerB = b
                    lastBID = 1
                    // Peer A 的 frameID 与状态完全不受影响
                    XCTAssertEqual(peerA.frameID, lastAID)
                    XCTAssertEqual(peerA.awaitingKeyframe, prevAAwaiting)
                }

                // 随机模拟网络完成 ACK 回收 inflightFrames
                if rng.nextBool(), peerA.inflightFrames > 0 { peerA.inflightFrames -= 1 }
                if rng.nextBool(), let b = peerB, b.inflightFrames > 0 { peerB?.inflightFrames -= 1 }

                let isKey = Int.random(in: 0...6, using: &rng) == 0
                let prevAInflight = peerA.inflightFrames
                let decA = HostTransport.evaluateVideoDispatch(state: &peerA, isKeyframe: isKey, isTargetedCachedKeyframe: false)
                if case .send(let id) = decA {
                    XCTAssertEqual(id, lastAID &+ 1, "同一对端实际发出的 frameID 必须严格连续")
                    lastAID = id
                } else {
                    XCTAssertFalse(isKey)
                    XCTAssertTrue(prevAInflight >= 2 || peerA.awaitingKeyframe)
                }

                if var b = peerB {
                    let decB = HostTransport.evaluateVideoDispatch(state: &b, isKeyframe: isKey, isTargetedCachedKeyframe: false)
                    if case .send(let id) = decB {
                        XCTAssertEqual(id, lastBID &+ 1)
                        lastBID = id
                    }
                    peerB = b
                }
            }
        }
    }

    // MARK: - 6. parseHostAndPort Invariants (48eb551 / be02ad3 / decdd91 / Counterexample #4)

    func testProperty_ParseHostAndPort_Invariants() {
        var rng = SeededRNG(seed: 0xDEAD_BEEF_0006)
        let hosts = ["192.168.1.10", "169.254.12.34", "macmini.local", "fe80::1"]

        for _ in 0..<400 {
            let baseHost = hosts.randomElement(using: &rng)!
            let padL = rng.nextBool() ? "  " : ""
            let padR = rng.nextBool() ? "\n" : ""
            let validPort = UInt16.random(in: 1...65535, using: &rng)

            if baseHost.contains(":") {
                let withBrackets = "\(padL)[\(baseHost)]:\(validPort)\(padR)"
                let parsed = AppState.parseHostAndPort(withBrackets)
                XCTAssertEqual(parsed.0, baseHost)
                XCTAssertEqual(parsed.1, validPort)
                XCTAssertTrue(parsed.2)

                // 端口 0 与后缀垃圾必须被拒绝（不得返回 port == 0）
                let zeroPort = AppState.parseHostAndPort("[\(baseHost)]:0")
                XCTAssertTrue(zeroPort.0.isEmpty)
                XCTAssertGreaterThan(zeroPort.1, 0)
                let trailingJunk = AppState.parseHostAndPort("[\(baseHost)]:\(validPort):extra")
                XCTAssertTrue(trailingJunk.0.isEmpty)
            } else {
                let withPort = "\(padL)\(baseHost):\(validPort)\(padR)"
                let p1 = AppState.parseHostAndPort(withPort)
                XCTAssertEqual(p1.0, baseHost)
                XCTAssertEqual(p1.1, validPort)
                XCTAssertTrue(p1.2)

                let noPort = AppState.parseHostAndPort("\(padL)\(baseHost)\(padR)")
                XCTAssertEqual(noPort.0, baseHost)
                XCTAssertEqual(noPort.1, Config.controlPort)
                XCTAssertFalse(noPort.2)
            }
        }

        XCTAssertTrue(AppState.parseHostAndPort(":59100").0.isEmpty)
        XCTAssertTrue(AppState.parseHostAndPort("   ").0.isEmpty)
        XCTAssertTrue(AppState.parseHostAndPort("192.168.1.1:0").0.isEmpty)
        XCTAssertTrue(AppState.parseHostAndPort("192.168.1.1:99999").0.isEmpty)
    }

    // MARK: - 7. VirtualDisplayController & VirtualDisplayManager State Machine (3f1ff77 / 442b36d / dc1c504)

    @MainActor
    func testProperty_VirtualDisplayController_RollbackAndSyncInvariants() {
        var rng = SeededRNG(seed: 0xDEAD_BEEF_0007)
        let presets = ResolutionPreset.allCases
        let rates: [Double] = [24, 60, 90, 120, 144, 240, 0, -30, 500, .nan]

        for _ in 0..<100 {
            let suite = "com.macrd.prop.vdisp.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }

            let store = DisplayPreferencesStore(defaults: defaults)
            let display = PropertyMockVirtualDisplayManager()
            let launch = PropertyMockLaunchManager()
            let controller = VirtualDisplayController(
                store: store,
                displayManager: display,
                launchManager: launch,
                autoActivateIfConfigured: false
            )

            for _ in 0..<25 {
                display.shouldFailEnsure = rng.nextBool()
                display.shouldFailUpdate = rng.nextBool()

                let prevPreset = controller.resolutionPreset
                let prevRate = controller.refreshRate
                let wasActive = controller.isDisplayActive

                switch Int.random(in: 0...2, using: &rng) {
                case 0:
                    controller.setEnabled(rng.nextBool())
                case 1:
                    let preset = presets.randomElement(using: &rng)!
                    let activate = rng.nextBool()
                    controller.selectResolution(preset, activateIfDisabled: activate)
                    if wasActive && display.shouldFailUpdate && preset != prevPreset {
                        XCTAssertEqual(controller.resolutionPreset, prevPreset)
                        XCTAssertEqual(store.resolutionPreset, prevPreset)
                    }
                default:
                    let hz = rates.randomElement(using: &rng)!
                    let activate = rng.nextBool()
                    controller.selectRefreshRate(hz, activateIfDisabled: activate)
                    let valid = hz.isFinite && RefreshRateValidator.validRange.contains(hz)
                    if !valid || (wasActive && display.shouldFailUpdate && abs(hz - prevRate) >= 0.01) {
                        XCTAssertEqual(controller.refreshRate, prevRate)
                        XCTAssertEqual(store.refreshRate, prevRate)
                    }
                }

                // 全局核心不变式
                XCTAssertEqual(controller.isDisplayActive, display.isActive)
                if controller.isDisplayActive {
                    XCTAssertNotNil(controller.activeDisplaySnapshot)
                    XCTAssertTrue(controller.isEnabled)
                    XCTAssertTrue(RefreshRateValidator.validRange.contains(controller.refreshRate))
                } else {
                    XCTAssertNil(controller.activeDisplaySnapshot)
                }

                // shouldApplyMode 自反性与对称性
                XCTAssertFalse(VirtualDisplayManager.shouldApplyMode(
                    currentWidth: controller.resolutionPreset.width,
                    currentHeight: controller.resolutionPreset.height,
                    currentRefreshRate: controller.refreshRate,
                    currentHiDPI: controller.resolutionPreset.hiDPI,
                    targetWidth: controller.resolutionPreset.width,
                    targetHeight: controller.resolutionPreset.height,
                    targetRefreshRate: controller.refreshRate,
                    targetHiDPI: controller.resolutionPreset.hiDPI
                ))
            }
        }
    }

    // MARK: - 8. CaptureEncoder Display Selection, FPS, Keepalive (f61c700 / a4b2aff / 78629a6)

    func testProperty_CaptureEncoder_SelectionFPSAndKeepalive() {
        var rng = SeededRNG(seed: 0xDEAD_BEEF_0008)

        for _ in 0..<300 {
            let count = Int.random(in: 0...5, using: &rng)
            let ids = (0..<count).map { CGDirectDisplayID($0 + 10) }
            let mainID = ids.randomElement(using: &rng) ?? 99
            let preferred: CGDirectDisplayID? = rng.nextBool() ? CGDirectDisplayID.random(in: 1...20, using: &rng) : nil

            let selected = CaptureEncoder.selectDisplay(
                from: ids,
                idOf: { $0 },
                preferredDisplayID: preferred,
                mainDisplayID: mainID
            )
            if let preferred {
                if ids.contains(preferred) {
                    XCTAssertEqual(selected, preferred)
                } else {
                    XCTAssertNil(selected, "指定 preferredDisplayID 不存在时严禁静默回退主屏")
                }
            } else {
                XCTAssertEqual(selected, ids.contains(mainID) ? mainID : ids.first)
            }

            let refresh = rng.nextDouble(in: 0...300)
            let prefFPS: Double? = rng.nextBool() ? rng.nextDouble(in: -50...400) : nil
            let resolved = CaptureEncoder.resolvedTargetFPS(displayRefreshRate: refresh, preferredMaxFPS: prefFPS)
            XCTAssertTrue(resolved.isFinite)
            XCTAssertTrue(RefreshRateValidator.validRange.contains(resolved))
            if prefFPS == nil {
                let expected = refresh > 0
                    ? min(max(refresh, RefreshRateValidator.validRange.lowerBound), RefreshRateValidator.validRange.upperBound)
                    : Double(Config.targetFPS)
                XCTAssertEqual(resolved, expected, accuracy: 0.0001)
            }

            // shouldEmitKeepaliveFrame 单调性（静止补帧固定 1Hz，与目标刷新率无关）
            let base: UInt64 = 10_000_000_000
            let dt1 = UInt64.random(in: 0...2_000_000_000, using: &rng)
            let dt2 = dt1 + UInt64.random(in: 0...2_000_000_000, using: &rng)
            if CaptureEncoder.shouldEmitKeepaliveFrame(nowNanos: base + dt1, lastCaptureNanos: base) {
                XCTAssertTrue(CaptureEncoder.shouldEmitKeepaliveFrame(nowNanos: base + dt2, lastCaptureNanos: base))
            }
            _ = resolved
        }
    }

    // MARK: - 9. Coordinate Mapping & Letterbox Round-Trip (f61c700 / VideoRenderer)

    func testProperty_CoordinateMappingAndLetterboxRoundTrip() {
        var rng = SeededRNG(seed: 0xDEAD_BEEF_0009)

        for _ in 0..<400 {
            let bounds = CGRect(
                x: 0,
                y: 0,
                width: rng.nextDouble(in: 200...4000),
                height: rng.nextDouble(in: 200...2500)
            )
            let remote = CGSize(
                width: rng.nextDouble(in: 640...5120),
                height: rng.nextDouble(in: 480...3200)
            )
            let rect = RemoteCanvasView.videoRect(in: bounds, remoteSize: remote)
            XCTAssertGreaterThanOrEqual(rect.minX, -0.001)
            XCTAssertGreaterThanOrEqual(rect.minY, -0.001)
            XCTAssertLessThanOrEqual(rect.maxX, bounds.width + 0.001)
            XCTAssertLessThanOrEqual(rect.maxY, bounds.height + 0.001)

            // 在 videoRect 内取任意一点，归一化再反算到目标显示器矩形，必须保持严格比例与边界
            let px = rng.nextDouble(in: Double(rect.minX)...Double(rect.maxX))
            let py = rng.nextDouble(in: Double(rect.minY)...Double(rect.maxY))
            let (nx, ny) = RemoteCanvasView.normalizedPoint(CGPoint(x: px, y: py), in: bounds, remoteSize: remote)
            XCTAssertGreaterThanOrEqual(nx, 0)
            XCTAssertLessThanOrEqual(nx, 1)
            XCTAssertGreaterThanOrEqual(ny, 0)
            XCTAssertLessThanOrEqual(ny, 1)

            let screenFrame = CGRect(
                x: rng.nextDouble(in: -3840...3840),
                y: rng.nextDouble(in: -2160...2160),
                width: rng.nextDouble(in: 800...3840),
                height: rng.nextDouble(in: 600...2160)
            )
            let mapped = InputInjector.mappedPoint(normalizedX: nx, normalizedY: ny, screenFrame: screenFrame)
            XCTAssertGreaterThanOrEqual(mapped.x, screenFrame.minX - 0.001)
            XCTAssertLessThanOrEqual(mapped.x, screenFrame.maxX + 0.001)
            XCTAssertGreaterThanOrEqual(mapped.y, screenFrame.minY - 0.001)
            XCTAssertLessThanOrEqual(mapped.y, screenFrame.maxY + 0.001)

            // 异常输入（NaN / 越界 / 零画布）绝不产生 NaN
            let nanMapped = InputInjector.mappedPoint(normalizedX: .nan, normalizedY: .infinity, screenFrame: screenFrame)
            XCTAssertFalse(nanMapped.x.isNaN)
            XCTAssertFalse(nanMapped.y.isNaN)
            let zeroNorm = RemoteCanvasView.normalizedPoint(CGPoint(x: 10, y: 10), in: .zero, remoteSize: remote)
            XCTAssertEqual(zeroNorm.0, 0.5)
            XCTAssertEqual(zeroNorm.1, 0.5)
        }
    }

    // MARK: - 10. SystemHotkeyCapture Guard & Balanced KeyUp on Stop (df0a928 / Counterexample #5)

    func testProperty_SystemHotkeyCapture_ForegroundGuardAndBalancedKeyUpOnStop() {
        var rng = SeededRNG(seed: 0xDEAD_BEEF_000A)
        let sampleKeys: [UInt16] = [49, 48, 4, 46, 3, 123, 126, 20, 21, 53, 8, 9, 0]
        let sampleFlags: [NSEvent.ModifierFlags] = [
            [], .command, .control, .option, [.command, .shift], [.command, .control], [.control, .option]
        ]

        for _ in 0..<200 {
            let capture = SystemHotkeyCapture()
            var emitted: [ControlMessage] = []
            capture.onHotkeyEvent = { emitted.append($0) }

            var foreground = rng.nextBool()
            capture.shouldInterceptNow = { foreground }

            for _ in 0..<20 {
                if Int.random(in: 0...4, using: &rng) == 0 {
                    foreground.toggle()
                }
                let code = sampleKeys.randomElement(using: &rng)!
                let mods = sampleFlags.randomElement(using: &rng)!
                let isDown = rng.nextBool()
                let pid = Int.random(in: 0...4, using: &rng) == 0 ? Int64(getpid()) : Int64(99999)

                let beforeCount = emitted.count
                let swallowed = capture.processKeyEvent(
                    type: isDown ? .keyDown : .keyUp,
                    keyCode: code,
                    flags: mods,
                    sourcePID: pid,
                    ignoreActiveFlag: true
                )

                if !foreground || pid == Int64(getpid()) {
                    XCTAssertFalse(swallowed)
                    XCTAssertEqual(emitted.count, beforeCount)
                }
            }

            // stop() 后，所有发送过 keyDown 的键最终状态都必须已抬起（down == false），且绝不出现未配对的幽灵 keyUp
            capture.stop()
            var isPressed: [UInt16: Bool] = [:]
            for msg in emitted {
                guard let key = msg.keyCode, let down = msg.down else { continue }
                if down {
                    isPressed[key] = true
                } else {
                    XCTAssertEqual(isPressed[key], true, "不得发送未先 keyDown 的幽灵 keyUp (keyCode=\(key))")
                    isPressed[key] = false
                }
            }
            for (key, pressed) in isPressed {
                XCTAssertFalse(pressed, "失焦或停止拦截后不能遗留未抬起的按键 (keyCode=\(key))")
            }
        }
    }

    // MARK: - 11. ClipboardCodec Bounds & Round-Trip (fbc191f)

    func testProperty_ClipboardCodec_RoundTripAndBounds() throws {
        var rng = SeededRNG(seed: 0xDEAD_BEEF_000B)

        for _ in 0..<100 {
            let isPNG = rng.nextBool()
            if isPNG {
                let len = Int.random(in: 1...4096, using: &rng)
                var data = Data(count: len)
                for i in 0..<len { data[i] = UInt8.random(in: 0...255, using: &rng) }
                let msg = ClipboardSyncCodec.makeMessage(from: .png(data))
                let encoded = try JSONEncoder().encode(msg)
                let decoded = try JSONDecoder().decode(ControlMessage.self, from: encoded)
                XCTAssertEqual(ClipboardSyncCodec.payload(from: decoded), .png(data))
            } else {
                let len = Int.random(in: 1...512, using: &rng)
                let text = String((0..<len).map { _ in Character(UnicodeScalar(UInt8.random(in: 65...90, using: &rng))) })
                let msg = ClipboardSyncCodec.makeMessage(from: .text(text))
                let encoded = try JSONEncoder().encode(msg)
                let decoded = try JSONDecoder().decode(ControlMessage.self, from: encoded)
                XCTAssertEqual(ClipboardSyncCodec.payload(from: decoded), .text(text))
            }
        }

        // 超限与空负载拒绝
        var overText = ControlMessage(type: Msg.clipboard)
        overText.clipboardText = String(repeating: "a", count: ClipboardSyncCodec.maxTextUTF8Bytes + 1)
        XCTAssertNil(ClipboardSyncCodec.payload(from: overText))

        var overPNG = ControlMessage(type: Msg.clipboard)
        overPNG.clipboardPNGData = Data(count: ClipboardSyncCodec.maxPNGBytes + 1)
        XCTAssertNil(ClipboardSyncCodec.payload(from: overPNG))
    }

    // MARK: - 12. CursorShapeBuilder Clamping & Validation (129436f)

    func testProperty_CursorShapeBuilder_BoundsAndClamping() throws {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 32,
            pixelsHigh: 32,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        var rng = SeededRNG(seed: 0xDEAD_BEEF_000C)

        for _ in 0..<200 {
            let w = rng.nextBool() ? rng.nextDouble(in: 1...512) : [-10.0, 0.0, 513.0, .nan, .infinity].randomElement(using: &rng)!
            let h = rng.nextBool() ? rng.nextDouble(in: 1...512) : [-5.0, 0.0, 600.0, .nan].randomElement(using: &rng)!
            let hx = rng.nextBool() ? rng.nextDouble(in: -100...700) : Double.nan
            let hy = rng.nextBool() ? rng.nextDouble(in: -100...700) : Double.infinity

            let cursor = CursorShapeBuilder.makeCursor(pngData: png, width: w, height: h, hotSpotX: hx, hotSpotY: hy)
            let validDims = w.isFinite && h.isFinite && w > 0 && h > 0 && w <= 512 && h <= 512
            if validDims {
                let c = try XCTUnwrap(cursor)
                XCTAssertGreaterThanOrEqual(c.hotSpot.x, 0)
                XCTAssertLessThanOrEqual(c.hotSpot.x, w + 0.001)
                XCTAssertGreaterThanOrEqual(c.hotSpot.y, 0)
                XCTAssertLessThanOrEqual(c.hotSpot.y, h + 0.001)
            } else {
                XCTAssertNil(cursor)
            }
        }
    }

    // MARK: - 13. FileTransfer Path Security, Name Disambiguation, Drop Window (5626559 / Counterexample #3)

    func testProperty_FileTransfer_PathSecurityDisambiguationAndDropPriority() {
        var rng = SeededRNG(seed: 0xDEAD_BEEF_000D)
        let root = URL(fileURLWithPath: "/tmp/mrd-prop-root", isDirectory: true)
        let segments = ["alpha", "beta.txt", "v1.0", ".hidden", "sub dir", "中文名"]

        for _ in 0..<300 {
            let depth = Int.random(in: 1...4, using: &rng)
            let validRel = (0..<depth).map { _ in segments.randomElement(using: &rng)! }.joined(separator: "/")
            let sanitized = FileTransferPathHelper.sanitizeRelativePath(validRel)
            XCTAssertEqual(sanitized, validRel)
            let resolved = FileTransferPathHelper.resolvedSafeURL(root: root, relativePath: validRel)
            XCTAssertNotNil(resolved)
            XCTAssertTrue(resolved?.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path + "/") == true)

            // 注入任意穿越/非法字符必须被严格拒绝
            let badSamples = [
                "/\(validRel)",
                "../\(validRel)",
                "\(validRel)/../escape",
                "./\(validRel)",
                "\(validRel)//dup",
                "\(validRel)\\win",
                "\(validRel)\0nul"
            ]
            for bad in badSamples {
                XCTAssertNil(FileTransferPathHelper.sanitizeRelativePath(bad))
                XCTAssertNil(FileTransferPathHelper.resolvedSafeURL(root: root, relativePath: bad))
            }
        }

        // 重名避让（含带点文件夹 "v1.0" 与 ".gitignore" 反例回归）
        let names = ["photo.png", ".gitignore", "v1.0", "archive.tar.gz", "README"]
        for _ in 0..<200 {
            var used = Set<String>()
            for _ in 0..<8 {
                let raw = names.randomElement(using: &rng)!
                let isDir = (raw == "v1.0") ? true : rng.nextBool()
                let chosen = FileTransferPathHelper.disambiguateName(raw, isDirectory: isDir) { used.contains($0) }
                XCTAssertFalse(used.contains(chosen), "避让后文件名绝不能与已有集合冲突")
                if isDir && raw == "v1.0" {
                    XCTAssertTrue(chosen.hasPrefix("v1.0"), "带点目录名不应被按扩展名拆开: \(chosen)")
                }
                used.insert(chosen)
            }
        }

        // 窗口遮挡判定优先级：忽略 layer != 0 / alpha <= 0.01 / !isOnScreen / !contains
        for _ in 0..<200 {
            let point = CGPoint(x: 500, y: 500)
            var windows: [FileDropTargetResolver.WindowCandidate] = []
            var expected: FileDropTargetResolver.DropWindowDecision = .desktop
            let selfPID: Int32 = 999

            for _ in 0..<10 {
                let pid = [Int32(100), Int32(200), selfPID].randomElement(using: &rng)!
                let bundle = pid == 100 ? FileDropTargetResolver.finderBundleID : "com.example.App"
                let layer = [0, 0, 0, 25, -100].randomElement(using: &rng)!
                let alpha = [1.0, 0.8, 0.0, 0.01].randomElement(using: &rng)!
                let onScreen = rng.nextBool()
                let contains = rng.nextBool()
                let bounds = contains
                    ? CGRect(x: 400, y: 400, width: 200, height: 200)
                    : CGRect(x: 0, y: 0, width: 100, height: 100)
                let w = FileDropTargetResolver.WindowCandidate(
                    ownerPID: pid,
                    bundleIdentifier: bundle,
                    layer: layer,
                    bounds: bounds,
                    alpha: alpha,
                    isOnScreen: onScreen
                )
                windows.append(w)

                if expected == .desktop, onScreen, alpha > 0.01, layer == 0, contains {
                    if pid == selfPID {
                        expected = .otherApp
                    } else if bundle == FileDropTargetResolver.finderBundleID {
                        expected = .finderWindow(ownerPID: pid)
                    } else {
                        expected = .otherApp
                    }
                }
            }

            XCTAssertEqual(FileDropTargetResolver.decideDropWindow(at: point, windows: windows, selfPID: selfPID), expected)
        }
    }

    // MARK: - 14. AppState Mode Mutual Exclusivity & Status Guard (300ec5b / Counterexample #7)

    @MainActor
    func testProperty_AppState_ModeExclusivityAndStatusGuard() {
        var rng = SeededRNG(seed: 0xDEAD_BEEF_000E)
        let suite = "com.macrd.prop.app.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let controller = VirtualDisplayController(
            store: DisplayPreferencesStore(defaults: defaults),
            displayManager: PropertyMockVirtualDisplayManager(),
            launchManager: PropertyMockLaunchManager(),
            autoActivateIfConfigured: false
        )
        let app = AppState(virtualDisplay: controller, tuningStore: StreamTuningStore(defaults: defaults), enableSideEffects: false)

        for _ in 0..<200 {
            let prevMode = app.mode
            switch Int.random(in: 0...6, using: &rng) {
            case 0:
                app.beginHost()
                XCTAssertEqual(app.mode, prevMode == .idle ? .host : prevMode)
            case 1:
                app.endHost()
                if prevMode == .host { XCTAssertEqual(app.mode, .idle) }
            case 2:
                app.beginClient()
                XCTAssertEqual(app.mode, prevMode == .idle ? .client : prevMode)
            case 3:
                app.endClient()
                if prevMode == .client { XCTAssertEqual(app.mode, .idle) }
            case 4:
                app.handleMainWindowClosed()
                if prevMode == .client { XCTAssertEqual(app.mode, .idle) }
                if prevMode == .host { XCTAssertEqual(app.mode, .host) }
            case 5:
                let prevStatus = app.statusLine
                app.setProfile(CaptureProfile.allCases.randomElement(using: &rng)!)
                if app.mode != .host {
                    XCTAssertEqual(app.statusLine, prevStatus, "非被控端模式下切换档位不得篡改 statusLine")
                }
            default:
                let prevStatus = app.statusLine
                app.setCodecPreset(CodecPreset.allCases.randomElement(using: &rng)!)
                if app.mode != .host {
                    XCTAssertEqual(app.statusLine, prevStatus, "非被控端模式下切换编码不得篡改 statusLine")
                }
            }
        }
    }

    // MARK: - 15. Performance Benchmarks (O(N^2)->O(N) Framer & Non-Blocking Logger)

    func testPerf_MessageFramer_LinearScalingOnBurst() {
        func runFramerBurst(count: Int) -> Double {
            var batch = Data(capacity: count * 68)
            let payload = Data(repeating: 0x5A, count: 64)
            for _ in 0..<count {
                batch.appendU32BE(64)
                batch.append(payload)
            }
            let framer = MessageFramer()
            let clock = ContinuousClock()
            let elapsed = clock.measure {
                let out = framer.append(batch)
                XCTAssertEqual(out.count, count)
            }
            let comps = elapsed.components
            return Double(comps.seconds) * 1000.0 + Double(comps.attoseconds) / 1e15
        }

        let smallMs = runFramerBurst(count: 1000)
        let largeMs = runFramerBurst(count: 10000)
        print(String(format: "[BENCH] MessageFramer 1k=%.3fms, 10k=%.3fms", smallMs, largeMs))
        // 线性复杂度下 10k 帧不会出现二次方爆炸
        XCTAssertLessThan(largeMs, 500.0)
    }

    func testPerf_MRDLog_NonBlockingCallerThread() {
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            for i in 0..<200 {
                MRDLog.log("perf probe #\(i)")
            }
        }
        let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
        print(String(format: "[BENCH] MRDLog 200 calls caller-thread=%.3fms (%.2fus/call)", ms, ms * 1000.0 / 200.0))
        XCTAssertLessThan(ms, 200.0)
    }
}
