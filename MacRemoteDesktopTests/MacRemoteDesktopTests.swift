import XCTest
import CoreGraphics
import CoreMedia
import AudioToolbox
import CoreAudio
import AVFoundation
import ScreenCaptureKit
import CryptoKit
@testable import Hatch

private final class MockVirtualDisplayManager: VirtualDisplayManaging {
    struct ModeCall: Equatable {
        let width: Int
        let height: Int
        let refreshRate: Double
        let hiDPI: Bool
    }

    var isActive: Bool = false
    var displayID: CGDirectDisplayID = 0
    var currentWidth: Int = 0
    var currentHeight: Int = 0
    var currentRefreshRate: Double = 0
    var currentHiDPI: Bool = true

    var shouldFailEnsure = false
    var shouldFailUpdate = false
    var ensureCalls: [ModeCall] = []
    var updateCalls: [ModeCall] = []
    var teardownCount = 0

    func ensureDisplay(width: Int, height: Int, refreshRate: Double, hiDPI: Bool) -> CGDirectDisplayID? {
        ensureCalls.append(ModeCall(width: width, height: height, refreshRate: refreshRate, hiDPI: hiDPI))
        if shouldFailEnsure {
            return nil
        }
        isActive = true
        displayID = 999
        currentWidth = width
        currentHeight = height
        currentRefreshRate = refreshRate
        currentHiDPI = hiDPI
        return displayID
    }

    func updateMode(width: Int, height: Int, refreshRate: Double, hiDPI: Bool) -> Bool {
        updateCalls.append(ModeCall(width: width, height: height, refreshRate: refreshRate, hiDPI: hiDPI))
        guard isActive, !shouldFailUpdate else { return false }
        guard VirtualDisplayManager.shouldApplyMode(
            currentWidth: currentWidth,
            currentHeight: currentHeight,
            currentRefreshRate: currentRefreshRate,
            currentHiDPI: currentHiDPI,
            targetWidth: width,
            targetHeight: height,
            targetRefreshRate: refreshRate,
            targetHiDPI: hiDPI
        ) else {
            return false
        }
        currentWidth = width
        currentHeight = height
        currentRefreshRate = refreshRate
        currentHiDPI = hiDPI
        return true
    }

    func teardown() {
        teardownCount += 1
        isActive = false
        displayID = 0
        currentWidth = 0
        currentHeight = 0
        currentRefreshRate = 0
    }
}

private final class MockLaunchAtLoginManager: LaunchAtLoginManaging {
    var status: LaunchAtLoginStatus = .disabled
    var errorToThrow: Error?
    var setEnabledCalls: [Bool] = []
    var nextStatusOnEnable: LaunchAtLoginStatus = .enabled

    func setEnabled(_ enabled: Bool) throws {
        setEnabledCalls.append(enabled)
        if let errorToThrow {
            throw errorToThrow
        }
        status = enabled ? nextStatusOnEnable : .disabled
    }
}

final class MacRemoteDesktopTests: XCTestCase {

    private func makeIsolatedStore() -> (DisplayPreferencesStore, String) {
        let suiteName = "com.macrd.remotedesktop.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (DisplayPreferencesStore(defaults: defaults), suiteName)
    }

    func testShouldApplyModeDetectsRefreshRateChange() {
        XCTAssertFalse(
            VirtualDisplayManager.shouldApplyMode(
                currentWidth: 3840,
                currentHeight: 2160,
                currentRefreshRate: 60.0,
                currentHiDPI: true,
                targetWidth: 3840,
                targetHeight: 2160,
                targetRefreshRate: 60.0,
                targetHiDPI: true
            )
        )

        XCTAssertTrue(
            VirtualDisplayManager.shouldApplyMode(
                currentWidth: 3840,
                currentHeight: 2160,
                currentRefreshRate: 60.0,
                currentHiDPI: true,
                targetWidth: 3840,
                targetHeight: 2160,
                targetRefreshRate: 120.0,
                targetHiDPI: true
            )
        )

        XCTAssertTrue(
            VirtualDisplayManager.shouldApplyMode(
                currentWidth: 3840,
                currentHeight: 2160,
                currentRefreshRate: 120.0,
                currentHiDPI: true,
                targetWidth: 3840,
                targetHeight: 2160,
                targetRefreshRate: 90.0,
                targetHiDPI: true
            )
        )
    }

    func testResolutionPresetsMatchSpec() {
        XCTAssertEqual(ResolutionPreset.uhd4kHiDPI.width, 3840)
        XCTAssertEqual(ResolutionPreset.uhd4kHiDPI.height, 2160)
        XCTAssertTrue(ResolutionPreset.uhd4kHiDPI.hiDPI)

        XCTAssertEqual(ResolutionPreset.qhd2k.width, 2560)
        XCTAssertEqual(ResolutionPreset.qhd2k.height, 1440)
        XCTAssertFalse(ResolutionPreset.qhd2k.hiDPI)

        XCTAssertEqual(ResolutionPreset.fhd1080p.width, 1920)
        XCTAssertEqual(ResolutionPreset.fhd1080p.height, 1080)
        XCTAssertFalse(ResolutionPreset.fhd1080p.hiDPI)
    }

    func testRefreshRateValidatorParsesAndRejectsInvalidInputs() {
        XCTAssertEqual(RefreshRateValidator.parse("60"), 60.0)
        XCTAssertEqual(RefreshRateValidator.parse(" 144 "), 144.0)
        XCTAssertEqual(RefreshRateValidator.parse("119.98"), 119.98)
        XCTAssertEqual(RefreshRateValidator.parse("24"), 24.0)
        XCTAssertEqual(RefreshRateValidator.parse("240"), 240.0)

        XCTAssertNil(RefreshRateValidator.parse(""))
        XCTAssertNil(RefreshRateValidator.parse("abc"))
        XCTAssertNil(RefreshRateValidator.parse("0"))
        XCTAssertNil(RefreshRateValidator.parse("-60"))
        XCTAssertNil(RefreshRateValidator.parse("23.9"))
        XCTAssertNil(RefreshRateValidator.parse("241"))
        XCTAssertNil(RefreshRateValidator.parse("NaN"))
    }

    func testDisplayPreferencesStoreDefaultsAndCorruptedFallback() {
        let (freshStore, suiteName) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(freshStore.resolutionPreset, .uhd4kHiDPI)
        XCTAssertEqual(freshStore.refreshRate, 60.0)
        XCTAssertFalse(freshStore.autoStartVirtualDisplay)
        XCTAssertFalse(freshStore.autoStartHost)

        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set("invalid_preset", forKey: DisplayPreferencesStore.Keys.resolutionPreset)
        defaults.set(999.0, forKey: DisplayPreferencesStore.Keys.refreshRate)
        defaults.set("yes", forKey: DisplayPreferencesStore.Keys.autoStartVirtualDisplay)
        defaults.set("true", forKey: DisplayPreferencesStore.Keys.autoStartHost)

        let recoveredStore = DisplayPreferencesStore(defaults: defaults)
        XCTAssertEqual(recoveredStore.resolutionPreset, .uhd4kHiDPI)
        XCTAssertEqual(recoveredStore.refreshRate, 60.0)
        XCTAssertFalse(recoveredStore.autoStartVirtualDisplay)
        XCTAssertFalse(recoveredStore.autoStartHost)
    }

    @MainActor
    func testControllerDoesNotAutoActivateDisplayWhenStartupPreferenceIsFalse() {
        let (store, suiteName) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let display = MockVirtualDisplayManager()
        let launch = MockLaunchAtLoginManager()

        let controller = VirtualDisplayController(store: store, displayManager: display, launchManager: launch)

        XCTAssertFalse(controller.isEnabled)
        XCTAssertFalse(controller.isDisplayActive)
        XCTAssertFalse(controller.autoStartVirtualDisplay)
        XCTAssertFalse(controller.autoStartHost)
        XCTAssertTrue(display.ensureCalls.isEmpty)
        XCTAssertNil(controller.activeDisplaySnapshot)
    }

    @MainActor
    func testControllerAutoStartsDisplayWhenStartupPreferenceIsTrue() {
        let (store, suiteName) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        store.autoStartVirtualDisplay = true
        store.resolutionPreset = .qhd2k
        store.refreshRate = 120

        let display = MockVirtualDisplayManager()
        let launch = MockLaunchAtLoginManager()

        let controller = VirtualDisplayController(store: store, displayManager: display, launchManager: launch)

        XCTAssertTrue(controller.isEnabled)
        XCTAssertTrue(controller.isDisplayActive)
        XCTAssertEqual(display.ensureCalls, [
            MockVirtualDisplayManager.ModeCall(width: 2560, height: 1440, refreshRate: 120, hiDPI: false)
        ])
        XCTAssertEqual(controller.activeDisplaySnapshot?.displayID, 999)
        XCTAssertEqual(controller.activeDisplaySnapshot?.refreshRate, 120)
    }

    @MainActor
    func testControllerSwitchingRefreshRateAndResolutionUpdatesActiveDisplayAndNotifies() {
        let (store, suiteName) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let display = MockVirtualDisplayManager()
        let launch = MockLaunchAtLoginManager()
        let controller = VirtualDisplayController(store: store, displayManager: display, launchManager: launch)

        var notifiedCount = 0
        controller.onDisplayModeUpdated = { notifiedCount += 1 }

        controller.setEnabled(true)
        controller.selectRefreshRate(120)
        controller.selectResolution(.qhd2k)

        XCTAssertEqual(display.ensureCalls, [
            MockVirtualDisplayManager.ModeCall(width: 3840, height: 2160, refreshRate: 60, hiDPI: true)
        ])
        XCTAssertEqual(display.updateCalls, [
            MockVirtualDisplayManager.ModeCall(width: 3840, height: 2160, refreshRate: 120, hiDPI: true),
            MockVirtualDisplayManager.ModeCall(width: 2560, height: 1440, refreshRate: 120, hiDPI: false)
        ])
        XCTAssertEqual(notifiedCount, 2)
        XCTAssertEqual(store.refreshRate, 120)
        XCTAssertEqual(store.resolutionPreset, .qhd2k)
    }

    @MainActor
    func testControllerRollsBackModeWhenUpdateModeFails() {
        let (store, suiteName) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let display = MockVirtualDisplayManager()
        let launch = MockLaunchAtLoginManager()
        let controller = VirtualDisplayController(store: store, displayManager: display, launchManager: launch)
        controller.setEnabled(true)

        display.shouldFailUpdate = true
        controller.selectRefreshRate(120)

        XCTAssertEqual(controller.refreshRate, 60)
        XCTAssertEqual(store.refreshRate, 60)
        XCTAssertNotNil(controller.lastError)

        controller.selectResolution(.qhd2k)

        XCTAssertEqual(controller.resolutionPreset, .uhd4kHiDPI)
        XCTAssertEqual(store.resolutionPreset, .uhd4kHiDPI)
        XCTAssertNotNil(controller.lastError)
    }

    @MainActor
    func testControllerRejectsInvalidDoubleRefreshRates() {
        let (store, suiteName) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let display = MockVirtualDisplayManager()
        let launch = MockLaunchAtLoginManager()
        let controller = VirtualDisplayController(store: store, displayManager: display, launchManager: launch)
        controller.setEnabled(true)

        for invalid in [0.0, -60.0, 300.0, Double.nan] {
            controller.selectRefreshRate(invalid)
            XCTAssertEqual(controller.refreshRate, 60)
            XCTAssertEqual(store.refreshRate, 60)
            XCTAssertNotNil(controller.lastError)
        }
        XCTAssertTrue(display.updateCalls.isEmpty)
    }

    @MainActor
    func testControllerUpdatesSavedModeWhileDisabledWithoutActivatingDisplay() {
        let (store, suiteName) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let display = MockVirtualDisplayManager()
        let launch = MockLaunchAtLoginManager()
        let controller = VirtualDisplayController(store: store, displayManager: display, launchManager: launch)

        controller.selectRefreshRate(90)
        controller.selectResolution(.fhd1080p)

        XCTAssertFalse(controller.isDisplayActive)
        XCTAssertTrue(display.ensureCalls.isEmpty)
        XCTAssertTrue(display.updateCalls.isEmpty)
        XCTAssertEqual(store.refreshRate, 90)
        XCTAssertEqual(store.resolutionPreset, .fhd1080p)

        controller.setEnabled(true)
        XCTAssertTrue(controller.isDisplayActive)
        XCTAssertEqual(display.ensureCalls.last,
                       MockVirtualDisplayManager.ModeCall(width: 1920, height: 1080, refreshRate: 90, hiDPI: false))

        controller.setEnabled(false)
        XCTAssertFalse(controller.isDisplayActive)
        XCTAssertEqual(display.teardownCount, 1)
    }

    @MainActor
    func testControllerSurfacesDisplayCreationFailure() {
        let (store, suiteName) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let display = MockVirtualDisplayManager()
        display.shouldFailEnsure = true
        let launch = MockLaunchAtLoginManager()

        let controller = VirtualDisplayController(store: store, displayManager: display, launchManager: launch)
        controller.setEnabled(true)

        XCTAssertFalse(controller.isDisplayActive)
        XCTAssertNotNil(controller.lastError)
    }

    @MainActor
    func testControllerLaunchAtLoginAndStartupFlagsPersistAndHandleApproval() {
        let (store, suiteName) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let display = MockVirtualDisplayManager()
        let launch = MockLaunchAtLoginManager()
        let controller = VirtualDisplayController(store: store, displayManager: display, launchManager: launch)

        controller.setAutoStartVirtualDisplay(true)
        controller.setAutoStartHost(true)
        XCTAssertTrue(store.autoStartVirtualDisplay)
        XCTAssertTrue(store.autoStartHost)

        controller.setLaunchAtLogin(true)
        XCTAssertTrue(controller.launchAtLogin)
        XCTAssertEqual(launch.status, .enabled)
        XCTAssertNil(controller.lastError)

        launch.nextStatusOnEnable = .requiresApproval
        controller.setLaunchAtLogin(false)
        controller.setLaunchAtLogin(true)
        XCTAssertFalse(controller.launchAtLogin)
        XCTAssertTrue(controller.lastError?.contains("登录项") == true)
    }

    func testVirtualDisplayManagerClearsDisplayIfInitialModeApplyFails() {
        let manager = VirtualDisplayManager(displayName: "Test", serialNum: 99) { _ in }
        let id = manager.commitInitialDisplay(
            NSObject(),
            displayID: 42,
            width: 3840,
            height: 2160,
            refreshRate: 60,
            hiDPI: true,
            applySucceeded: false
        )

        XCTAssertNil(id)
        XCTAssertFalse(manager.isActive)
        XCTAssertEqual(manager.displayID, 0)
        XCTAssertEqual(manager.currentWidth, 0)
        XCTAssertEqual(manager.currentHeight, 0)
        XCTAssertEqual(manager.currentRefreshRate, 0)
    }

    func testCaptureEncoderResolvedTargetFPSRespectsOverrideAndDefault() {
        XCTAssertEqual(CaptureEncoder.resolvedTargetFPS(displayRefreshRate: 120, preferredMaxFPS: nil), 120)
        XCTAssertEqual(CaptureEncoder.resolvedTargetFPS(displayRefreshRate: 100, preferredMaxFPS: nil), 100)
        XCTAssertEqual(CaptureEncoder.resolvedTargetFPS(displayRefreshRate: 0, preferredMaxFPS: nil), Double(Config.targetFPS))
        XCTAssertEqual(CaptureEncoder.resolvedTargetFPS(displayRefreshRate: 120, preferredMaxFPS: 60), 60)
        XCTAssertEqual(CaptureEncoder.resolvedTargetFPS(displayRefreshRate: 120, preferredMaxFPS: 120), 120)
        XCTAssertEqual(CaptureEncoder.resolvedTargetFPS(displayRefreshRate: 90, preferredMaxFPS: 90), 90)
        XCTAssertEqual(CaptureEncoder.resolvedTargetFPS(displayRefreshRate: 48, preferredMaxFPS: 48), 48)
        XCTAssertEqual(CaptureEncoder.resolvedTargetFPS(displayRefreshRate: 0, preferredMaxFPS: 120), 120)
    }

    func testShouldResizeFallbackDisplayNeverTouchesPersistentDisplay() {
        XCTAssertFalse(HostSession.shouldResizeFallbackDisplay(usingPersistentDisplay: true, fallbackActive: true))
        XCTAssertFalse(HostSession.shouldResizeFallbackDisplay(usingPersistentDisplay: true, fallbackActive: false))
        XCTAssertTrue(HostSession.shouldResizeFallbackDisplay(usingPersistentDisplay: false, fallbackActive: true))
        XCTAssertFalse(HostSession.shouldResizeFallbackDisplay(usingPersistentDisplay: false, fallbackActive: false))
    }

    @MainActor
    func testAppStateMaintainsHostClientMutualExclusivity() {
        let (store, suiteName) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let controller = VirtualDisplayController(
            store: store,
            displayManager: MockVirtualDisplayManager(),
            launchManager: MockLaunchAtLoginManager(),
            autoActivateIfConfigured: false
        )
        let app = AppState(virtualDisplay: controller, enableSideEffects: false)

        app.beginClient()
        XCTAssertEqual(app.mode, .client)

        app.beginHost()
        XCTAssertEqual(app.mode, .client)

        app.endClient()
        XCTAssertEqual(app.mode, .idle)

        app.beginHost()
        XCTAssertEqual(app.mode, .host)

        app.beginClient()
        XCTAssertEqual(app.mode, .host)

        app.endHost()
        XCTAssertEqual(app.mode, .idle)
    }

    func testAppStateStartupAutomationRespectsPerMachineFlags() {
        let defaultPlan = AppState.startupActionPlan(env: [:], autoStartVirtualDisplay: false, autoStartHost: false)
        XCTAssertEqual(
            defaultPlan,
            AppState.StartupActionPlan(
                openWindow: false,
                startVirtualDisplay: false,
                startHost: false,
                startClient: false,
                manualClientHost: nil
            )
        )

        let miniPlan = AppState.startupActionPlan(env: [:], autoStartVirtualDisplay: true, autoStartHost: true)
        XCTAssertEqual(
            miniPlan,
            AppState.StartupActionPlan(
                openWindow: false,
                startVirtualDisplay: true,
                startHost: true,
                startClient: false,
                manualClientHost: nil
            )
        )

        let clientEnvPlan = AppState.startupActionPlan(
            env: ["MRD_MODE": "client", "MRD_HOST": "192.168.1.10"],
            autoStartVirtualDisplay: true,
            autoStartHost: true
        )
        XCTAssertEqual(
            clientEnvPlan,
            AppState.StartupActionPlan(
                openWindow: true,
                startVirtualDisplay: false,
                startHost: false,
                startClient: true,
                manualClientHost: "192.168.1.10"
            )
        )
    }

    func testCaptureEncoderSelectDisplayDoesNotSilentlyFallbackWhenPreferredMissing() {
        let missing = CaptureEncoder.selectDisplay(
            from: [10, 20],
            idOf: { $0 },
            preferredDisplayID: 99,
            mainDisplayID: 10
        )
        XCTAssertNil(missing)

        let matched = CaptureEncoder.selectDisplay(
            from: [10, 20],
            idOf: { $0 },
            preferredDisplayID: 20,
            mainDisplayID: 10
        )
        XCTAssertEqual(matched, 20)

        let mainFallback = CaptureEncoder.selectDisplay(
            from: [10, 20],
            idOf: { $0 },
            preferredDisplayID: nil,
            mainDisplayID: 20
        )
        XCTAssertEqual(mainFallback, 20)
    }

    func testInputInjectorMapsCoordinatesIntoNonOriginDisplayBounds() {
        let secondaryBounds = CGRect(x: 1920, y: 0, width: 1920, height: 1080)
        let center = InputInjector.mappedPoint(normalizedX: 0.5, normalizedY: 0.5, screenFrame: secondaryBounds)
        XCTAssertEqual(center.x, 2880, accuracy: 0.001)
        XCTAssertEqual(center.y, 540, accuracy: 0.001)

        let clamped = InputInjector.mappedPoint(normalizedX: 1.5, normalizedY: -0.2, screenFrame: secondaryBounds)
        XCTAssertEqual(clamped.x, 3840, accuracy: 0.001)
        XCTAssertEqual(clamped.y, 0, accuracy: 0.001)
    }

    func testHostSessionReloadDecisionHandlesMidRestartState() {
        XCTAssertEqual(HostSession.reloadAction(encoderDesired: false), .stop)
        XCTAssertEqual(HostSession.reloadAction(encoderDesired: true), .reload)
    }

    @MainActor
    func testControllerRecoveryNotificationAndNoOpSuppression() {
        let (store, suiteName) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let display = MockVirtualDisplayManager()
        display.shouldFailEnsure = true
        let launch = MockLaunchAtLoginManager()
        let controller = VirtualDisplayController(
            store: store,
            displayManager: display,
            launchManager: launch,
            autoActivateIfConfigured: false
        )

        var availabilityCount = 0
        var modeUpdatedCount = 0
        controller.onDisplayAvailabilityChanged = { availabilityCount += 1 }
        controller.onDisplayModeUpdated = { modeUpdatedCount += 1 }

        controller.setEnabled(true)
        XCTAssertFalse(controller.isDisplayActive)
        XCTAssertEqual(availabilityCount, 1)

        // Recovery: now allow ensureDisplay to succeed via selectResolution
        display.shouldFailEnsure = false
        controller.selectResolution(.qhd2k)
        XCTAssertTrue(controller.isDisplayActive)
        XCTAssertEqual(availabilityCount, 2)
        XCTAssertEqual(modeUpdatedCount, 0)

        // No-op selections while already active must not trigger spurious notifications
        controller.selectResolution(.qhd2k)
        controller.selectRefreshRate(60)
        controller.setEnabled(true)
        XCTAssertEqual(availabilityCount, 2)
        XCTAssertEqual(modeUpdatedCount, 0)

        // Idempotent disable must not fire twice
        controller.setEnabled(false)
        controller.setEnabled(false)
        XCTAssertEqual(availabilityCount, 3)
    }

    @MainActor
    func testAppStateMainWindowClosedStopsClientButPreservesHost() {
        let (store, suiteName) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let controller = VirtualDisplayController(
            store: store,
            displayManager: MockVirtualDisplayManager(),
            launchManager: MockLaunchAtLoginManager(),
            autoActivateIfConfigured: false
        )
        let app = AppState(virtualDisplay: controller, enableSideEffects: false)

        app.beginClient()
        XCTAssertEqual(app.mode, .client)
        app.handleMainWindowClosed()
        XCTAssertEqual(app.mode, .idle)

        app.beginHost()
        XCTAssertEqual(app.mode, .host)
        app.handleMainWindowClosed()
        XCTAssertEqual(app.mode, .host)
    }

    @MainActor
    func testControllerSelectingModeWithActivateIfDisabledCreatesDisplayInChosenMode() {
        let (store, suiteName) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let display = MockVirtualDisplayManager()
        let launch = MockLaunchAtLoginManager()
        let controller = VirtualDisplayController(
            store: store,
            displayManager: display,
            launchManager: launch,
            autoActivateIfConfigured: false
        )

        XCTAssertFalse(controller.isEnabled)
        controller.selectRefreshRate(90, activateIfDisabled: true)

        XCTAssertTrue(controller.isEnabled)
        XCTAssertTrue(controller.isDisplayActive)
        XCTAssertEqual(controller.refreshRate, 90)
        XCTAssertEqual(display.ensureCalls, [
            MockVirtualDisplayManager.ModeCall(width: 3840, height: 2160, refreshRate: 90, hiDPI: true)
        ])
        XCTAssertTrue(display.updateCalls.isEmpty)
    }

    func testControlMessageEncodesAndDecodesStreamTuning() throws {
        var msg = ControlMessage(type: Msg.streamTuning)
        msg.constantFPS = true

        let data = try JSONEncoder().encode(msg)
        let decoded = try JSONDecoder().decode(ControlMessage.self, from: data)

        XCTAssertEqual(decoded.type, Msg.streamTuning)
        XCTAssertEqual(decoded.constantFPS, true)
    }

    func testPresentedFPSIsCappedByRefreshRate() {
        // 入队 120、屏 100 → 真呈现最多 100（今天实测就是这个组合）
        XCTAssertEqual(ClientSession.presentedFPS(enqueued: 120, displayHz: 100), 100, accuracy: 0.0001)
        // 入队低于刷新率 → 就是入队值
        XCTAssertEqual(ClientSession.presentedFPS(enqueued: 58, displayHz: 120), 58, accuracy: 0.0001)
        // 还没有 display link（0）时退化为入队值，不做静默归零
        XCTAssertEqual(ClientSession.presentedFPS(enqueued: 58, displayHz: 0), 58, accuracy: 0.0001)
        XCTAssertEqual(ClientSession.presentedFPS(enqueued: 0, displayHz: 120), 0, accuracy: 0.0001)
    }

    func testCaptureEncoderShouldEmitKeepaliveFrame() {
        let base: UInt64 = 1_000_000_000
        // 静止补帧固定 1Hz（950ms 门限）：与目标刷新率无关，避免用重复帧烧编码预算
        XCTAssertFalse(CaptureEncoder.shouldEmitKeepaliveFrame(
            nowNanos: base + 500_000_000,
            lastCaptureNanos: base
        ))
        XCTAssertTrue(CaptureEncoder.shouldEmitKeepaliveFrame(
            nowNanos: base + 960_000_000,
            lastCaptureNanos: base
        ))
        // 自定义门限
        XCTAssertFalse(CaptureEncoder.shouldEmitKeepaliveFrame(
            nowNanos: base + 10_000_000,
            lastCaptureNanos: base,
            intervalNanos: 33_000_000
        ))
        XCTAssertTrue(CaptureEncoder.shouldEmitKeepaliveFrame(
            nowNanos: base + 34_000_000,
            lastCaptureNanos: base,
            intervalNanos: 33_000_000
        ))
        // 时间回退 / 未采集过时不得补帧
        XCTAssertFalse(CaptureEncoder.shouldEmitKeepaliveFrame(
            nowNanos: base - 1,
            lastCaptureNanos: base
        ))
        XCTAssertFalse(CaptureEncoder.shouldEmitKeepaliveFrame(
            nowNanos: base,
            lastCaptureNanos: 0
        ))
    }

    func testStreamTuningStoreDefaultsFalseAndPersists() {
        let suiteName = "com.macrd.tuning.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let fresh = StreamTuningStore(defaults: defaults)
        XCTAssertFalse(fresh.uncoalescedMouse)
        XCTAssertFalse(fresh.constantFPS)

        fresh.uncoalescedMouse = true
        fresh.constantFPS = true

        let reloaded = StreamTuningStore(defaults: defaults)
        XCTAssertTrue(reloaded.uncoalescedMouse)
        XCTAssertTrue(reloaded.constantFPS)
    }

    func testHostSessionTuningChangeDetection() {
        XCTAssertFalse(HostSession.hasTuningChanged(
            currentConstantFPS: false,
            incomingConstantFPS: nil
        ))
        XCTAssertFalse(HostSession.hasTuningChanged(
            currentConstantFPS: false,
            incomingConstantFPS: false
        ))
        XCTAssertTrue(HostSession.hasTuningChanged(
            currentConstantFPS: false,
            incomingConstantFPS: true
        ))
        XCTAssertTrue(HostSession.hasTuningChanged(
            currentConstantFPS: true,
            incomingConstantFPS: false
        ))
    }

    func testClipboardSyncCodecAndAntiEchoLoop() throws {
        let pbName = NSPasteboard.Name("com.macrd.tests.pb.\(UUID().uuidString)")
        let pb = NSPasteboard(name: pbName)
        defer { pb.clearContents() }

        let monitor = ClipboardMonitor(pasteboard: pb, pollInterval: 10)
        // 初始状态未改写前不触发
        XCTAssertNil(monitor.pollAndBuildMessageIfChanged())

        // 本地复制文本 -> 产出 clipboard 控制消息
        pb.clearContents()
        XCTAssertTrue(pb.setString("hello remote mac", forType: .string))
        let emitted = try XCTUnwrap(monitor.pollAndBuildMessageIfChanged())
        XCTAssertEqual(emitted.type, Msg.clipboard)
        XCTAssertEqual(emitted.clipboardText, "hello remote mac")
        // 同一次 changeCount 不会重复产出
        XCTAssertNil(monitor.pollAndBuildMessageIfChanged())

        // 远端发来新内容 -> 写入本地粘贴板后不得反向回声触发
        var remoteMsg = ControlMessage(type: Msg.clipboard)
        remoteMsg.clipboardText = "from mac mini"
        monitor.applyPayloadOnMain(.text("from mac mini"))
        XCTAssertEqual(pb.string(forType: .string), "from mac mini")
        XCTAssertNil(monitor.pollAndBuildMessageIfChanged())

        // 编解码 PNG 图片消息验证（<= 2.5MB）
        let samplePNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3])
        var imgMsg = ControlMessage(type: Msg.clipboard)
        imgMsg.clipboardPNGData = samplePNG
        let jsonData = try JSONEncoder().encode(imgMsg)
        let decoded = try JSONDecoder().decode(ControlMessage.self, from: jsonData)
        XCTAssertEqual(ClipboardSyncCodec.payload(from: decoded), .png(samplePNG))
    }

    func testSystemHotkeyCaptureClassification() {
        // 系统拦截热键应被接管
        XCTAssertTrue(SystemHotkeyCapture.shouldInterceptSystemHotkey(keyCode: 49, flags: .command)) // Cmd+Space
        XCTAssertTrue(SystemHotkeyCapture.shouldInterceptSystemHotkey(keyCode: 49, flags: .option))  // Option+Space
        XCTAssertTrue(SystemHotkeyCapture.shouldInterceptSystemHotkey(keyCode: 49, flags: .control)) // Ctrl+Space
        XCTAssertTrue(SystemHotkeyCapture.shouldInterceptSystemHotkey(keyCode: 48, flags: .command)) // Cmd+Tab
        XCTAssertTrue(SystemHotkeyCapture.shouldInterceptSystemHotkey(keyCode: 48, flags: [.command, .shift])) // Cmd+Shift+Tab
        XCTAssertTrue(SystemHotkeyCapture.shouldInterceptSystemHotkey(keyCode: 4, flags: .command))  // Cmd+H
        XCTAssertTrue(SystemHotkeyCapture.shouldInterceptSystemHotkey(keyCode: 46, flags: .command)) // Cmd+M
        XCTAssertTrue(SystemHotkeyCapture.shouldInterceptSystemHotkey(keyCode: 126, flags: .control)) // Ctrl+Up
        XCTAssertTrue(SystemHotkeyCapture.shouldInterceptSystemHotkey(keyCode: 21, flags: [.command, .shift])) // Cmd+Shift+4
        XCTAssertTrue(SystemHotkeyCapture.shouldInterceptSystemHotkey(keyCode: 2, flags: [.command, .option])) // Cmd+Opt+D
        XCTAssertTrue(SystemHotkeyCapture.shouldInterceptSystemHotkey(keyCode: 53, flags: [.command, .option])) // Cmd+Opt+Esc

        // 普通按键与常规 App 快捷键仍交由 RemoteCanvasView 正常处理
        XCTAssertFalse(SystemHotkeyCapture.shouldInterceptSystemHotkey(keyCode: 49, flags: []))
        XCTAssertFalse(SystemHotkeyCapture.shouldInterceptSystemHotkey(keyCode: 8, flags: .command))  // Cmd+C
        XCTAssertFalse(SystemHotkeyCapture.shouldInterceptSystemHotkey(keyCode: 9, flags: .command))  // Cmd+V
        XCTAssertFalse(SystemHotkeyCapture.shouldInterceptSystemHotkey(keyCode: 0, flags: []))        // A

        // Ctrl+Option+Esc 作为本地逃生切回快捷键
        XCTAssertTrue(SystemHotkeyCapture.isLocalEscapeToggle(keyCode: 53, flags: [.control, .option]))
        XCTAssertFalse(SystemHotkeyCapture.isLocalEscapeToggle(keyCode: 53, flags: [.command, .option]))
    }

    func testInputInjectorModifierKeyUsesFlagsChangedEventType() {
        XCTAssertEqual(InputInjector.eventTypeForKey(keyCode: 55, down: true), .flagsChanged)
        XCTAssertEqual(InputInjector.eventTypeForKey(keyCode: 55, down: false), .flagsChanged)
        XCTAssertEqual(InputInjector.eventTypeForKey(keyCode: 58, down: true), .flagsChanged)
        XCTAssertEqual(InputInjector.eventTypeForKey(keyCode: 49, down: true), .keyDown)
        XCTAssertEqual(InputInjector.eventTypeForKey(keyCode: 49, down: false), .keyUp)
    }

    func testStreamTuningStoreCaptureHotkeysDefaultsTrueAndPersists() {
        let suiteName = "com.macrd.hotkeys.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = StreamTuningStore(defaults: defaults)
        XCTAssertTrue(store.captureSystemHotkeys)
        store.captureSystemHotkeys = false
        XCTAssertFalse(StreamTuningStore(defaults: defaults).captureSystemHotkeys)
    }

    func testSystemHotkeyCaptureForegroundGuardAndBlur() {
        let capture = SystemHotkeyCapture()
        var sent: [ControlMessage] = []
        capture.onHotkeyEvent = { sent.append($0) }

        var isForeground = false
        capture.shouldInterceptNow = { isForeground }

        // 非前台（切到别的窗口或应用）时，即便是 Cmd+Space 也必须透传给本机、不得吞键或发送远端
        XCTAssertFalse(capture.processKeyEvent(
            type: .keyDown,
            keyCode: 49,
            flags: .command,
            sourcePID: 123,
            ignoreActiveFlag: true
        ))
        XCTAssertTrue(sent.isEmpty)

        // 切回前台且获焦后才拦截并透传成对的 down/up
        isForeground = true
        XCTAssertTrue(capture.processKeyEvent(
            type: .keyDown,
            keyCode: 49,
            flags: .command,
            sourcePID: 123,
            ignoreActiveFlag: true
        ))
        XCTAssertTrue(capture.processKeyEvent(
            type: .keyUp,
            keyCode: 49,
            flags: [],
            sourcePID: 123,
            ignoreActiveFlag: true
        ))
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent.map(\.down), [true, false])
    }

    func testSystemHotkeyCaptureInterceptsRightCommandAndPreservesDeviceBits() {
        XCTAssertTrue(SystemHotkeyCapture.shouldInterceptSpecialModifierKey(keyCode: 54))
        XCTAssertTrue(SystemHotkeyCapture.shouldInterceptSpecialModifierKey(keyCode: 61))
        XCTAssertFalse(SystemHotkeyCapture.shouldInterceptSpecialModifierKey(keyCode: 55))
        XCTAssertFalse(SystemHotkeyCapture.shouldInterceptSpecialModifierKey(keyCode: 56))
        XCTAssertFalse(SystemHotkeyCapture.shouldInterceptSpecialModifierKey(keyCode: 58))
        XCTAssertFalse(SystemHotkeyCapture.shouldInterceptSpecialModifierKey(keyCode: 59))

        let rightCmdCG = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | SystemHotkeyCapture.rightCommandDeviceMask)
        let rightCmdNS = SystemHotkeyCapture.modifierFlags(from: rightCmdCG)
        XCTAssertTrue(rightCmdNS.contains(.command))
        XCTAssertEqual(UInt64(rightCmdNS.rawValue) & SystemHotkeyCapture.rightCommandDeviceMask, SystemHotkeyCapture.rightCommandDeviceMask)

        let injectedRightCmd = InputInjector.cgFlags(from: UInt64(rightCmdNS.rawValue))
        XCTAssertTrue(injectedRightCmd.contains(.maskCommand))
        XCTAssertEqual(injectedRightCmd.rawValue & SystemHotkeyCapture.rightCommandDeviceMask, SystemHotkeyCapture.rightCommandDeviceMask)

        let leftCmdCG = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | SystemHotkeyCapture.leftCommandDeviceMask)
        let leftCmdNS = SystemHotkeyCapture.modifierFlags(from: leftCmdCG)
        let bothCmdNS = NSEvent.ModifierFlags(rawValue: leftCmdNS.rawValue | UInt(SystemHotkeyCapture.rightCommandDeviceMask))
        XCTAssertTrue(SystemHotkeyCapture.modifierDownState(keyCode: 54, flags: bothCmdNS))
        XCTAssertFalse(SystemHotkeyCapture.modifierDownState(keyCode: 54, flags: leftCmdNS))

        let capture = SystemHotkeyCapture()
        var sent: [ControlMessage] = []
        capture.onHotkeyEvent = { sent.append($0) }
        capture.shouldInterceptNow = { true }

        // 左 Command 单独按不截（走常规 RemoteCanvasView 流程）
        XCTAssertFalse(capture.processKeyEvent(
            type: .flagsChanged,
            keyCode: 55,
            flags: leftCmdNS,
            sourcePID: 123,
            ignoreActiveFlag: true
        ))
        XCTAssertTrue(sent.isEmpty)

        // 右 Command 按下 -> 拦截并透传 0x10 位
        XCTAssertTrue(capture.processKeyEvent(
            type: .flagsChanged,
            keyCode: 54,
            flags: rightCmdNS,
            sourcePID: 123,
            ignoreActiveFlag: true
        ))
        // 按住右 Command 再按 C（即使 WindowServer 未附带 .command 也补回 .command | 0x10）
        XCTAssertTrue(capture.processKeyEvent(
            type: .keyDown,
            keyCode: 8,
            flags: [],
            sourcePID: 123,
            ignoreActiveFlag: true
        ))
        XCTAssertTrue(capture.processKeyEvent(
            type: .keyUp,
            keyCode: 8,
            flags: [],
            sourcePID: 123,
            ignoreActiveFlag: true
        ))
        // 松开右 Command（即便左 Command 仍按住也能准确判为松开）
        XCTAssertTrue(capture.processKeyEvent(
            type: .flagsChanged,
            keyCode: 54,
            flags: leftCmdNS,
            sourcePID: 123,
            ignoreActiveFlag: true
        ))

        XCTAssertEqual(sent.count, 4)
        XCTAssertEqual(sent.map(\.keyCode), [54, 8, 8, 54])
        XCTAssertEqual(sent.map(\.down), [true, true, false, false])
        XCTAssertEqual((sent[0].flags ?? 0) & SystemHotkeyCapture.rightCommandDeviceMask, SystemHotkeyCapture.rightCommandDeviceMask)
        XCTAssertTrue(NSEvent.ModifierFlags(rawValue: UInt(sent[1].flags ?? 0)).contains(.command))
        XCTAssertEqual((sent[1].flags ?? 0) & SystemHotkeyCapture.rightCommandDeviceMask, SystemHotkeyCapture.rightCommandDeviceMask)
        XCTAssertEqual((sent[3].flags ?? 0) & SystemHotkeyCapture.rightCommandDeviceMask, 0)
        XCTAssertEqual((sent[3].flags ?? 0) & SystemHotkeyCapture.leftCommandDeviceMask, SystemHotkeyCapture.leftCommandDeviceMask)

        // stop() 时若右 Command 仍按住，必须补发松键防止远端卡键
        sent.removeAll()
        XCTAssertTrue(capture.processKeyEvent(
            type: .flagsChanged,
            keyCode: 54,
            flags: rightCmdNS,
            sourcePID: 123,
            ignoreActiveFlag: true
        ))
        capture.stop()
        XCTAssertEqual(sent.map(\.keyCode), [54, 54])
        XCTAssertEqual(sent.map(\.down), [true, false])
    }

    func testSystemHotkeyCaptureInterceptsRightOptionAndPreservesDeviceBits() {
        let rightOptCG = CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | SystemHotkeyCapture.rightOptionDeviceMask)
        let rightOptNS = SystemHotkeyCapture.modifierFlags(from: rightOptCG)
        XCTAssertTrue(rightOptNS.contains(.option))
        XCTAssertEqual(UInt64(rightOptNS.rawValue) & SystemHotkeyCapture.rightOptionDeviceMask, SystemHotkeyCapture.rightOptionDeviceMask)

        let injectedRightOpt = InputInjector.cgFlags(from: UInt64(rightOptNS.rawValue))
        XCTAssertTrue(injectedRightOpt.contains(.maskAlternate))
        XCTAssertEqual(injectedRightOpt.rawValue & SystemHotkeyCapture.rightOptionDeviceMask, SystemHotkeyCapture.rightOptionDeviceMask)

        let leftOptCG = CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | SystemHotkeyCapture.leftOptionDeviceMask)
        let leftOptNS = SystemHotkeyCapture.modifierFlags(from: leftOptCG)
        let bothOptNS = NSEvent.ModifierFlags(rawValue: leftOptNS.rawValue | UInt(SystemHotkeyCapture.rightOptionDeviceMask))
        XCTAssertTrue(SystemHotkeyCapture.modifierDownState(keyCode: 61, flags: bothOptNS))
        XCTAssertFalse(SystemHotkeyCapture.modifierDownState(keyCode: 61, flags: leftOptNS))

        let capture = SystemHotkeyCapture()
        var sent: [ControlMessage] = []
        capture.onHotkeyEvent = { sent.append($0) }
        capture.shouldInterceptNow = { true }

        // 左 Option 单独按不拦
        XCTAssertFalse(capture.processKeyEvent(
            type: .flagsChanged,
            keyCode: 58,
            flags: leftOptNS,
            sourcePID: 123,
            ignoreActiveFlag: true
        ))
        XCTAssertTrue(sent.isEmpty)

        // 右 Option 按下 -> 拦截并透传 0x40 位
        XCTAssertTrue(capture.processKeyEvent(
            type: .flagsChanged,
            keyCode: 61,
            flags: rightOptNS,
            sourcePID: 123,
            ignoreActiveFlag: true
        ))
        // 按住右 Option 再按 Space (49) -> 自动补回 .option | 0x40
        XCTAssertTrue(capture.processKeyEvent(
            type: .keyDown,
            keyCode: 49,
            flags: [],
            sourcePID: 123,
            ignoreActiveFlag: true
        ))
        XCTAssertTrue(capture.processKeyEvent(
            type: .keyUp,
            keyCode: 49,
            flags: [],
            sourcePID: 123,
            ignoreActiveFlag: true
        ))
        // 松开右 Option（即使左 Option 仍按住也能准确判为松开）
        XCTAssertTrue(capture.processKeyEvent(
            type: .flagsChanged,
            keyCode: 61,
            flags: leftOptNS,
            sourcePID: 123,
            ignoreActiveFlag: true
        ))

        XCTAssertEqual(sent.count, 4)
        XCTAssertEqual(sent.map(\.keyCode), [61, 49, 49, 61])
        XCTAssertEqual(sent.map(\.down), [true, true, false, false])
        XCTAssertEqual((sent[0].flags ?? 0) & SystemHotkeyCapture.rightOptionDeviceMask, SystemHotkeyCapture.rightOptionDeviceMask)
        XCTAssertTrue(NSEvent.ModifierFlags(rawValue: UInt(sent[1].flags ?? 0)).contains(.option))
        XCTAssertEqual((sent[1].flags ?? 0) & SystemHotkeyCapture.rightOptionDeviceMask, SystemHotkeyCapture.rightOptionDeviceMask)
        XCTAssertEqual((sent[3].flags ?? 0) & SystemHotkeyCapture.rightOptionDeviceMask, 0)
        XCTAssertEqual((sent[3].flags ?? 0) & SystemHotkeyCapture.leftOptionDeviceMask, SystemHotkeyCapture.leftOptionDeviceMask)

        // stop() 时若右 Option 仍按住，必须补发松键
        sent.removeAll()
        XCTAssertTrue(capture.processKeyEvent(
            type: .flagsChanged,
            keyCode: 61,
            flags: rightOptNS,
            sourcePID: 123,
            ignoreActiveFlag: true
        ))
        capture.stop()
        XCTAssertEqual(sent.map(\.keyCode), [61, 61])
        XCTAssertEqual(sent.map(\.down), [true, false])
    }

    func testCursorShapeControlMessageRoundTrip() throws {
        let samplePNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4])
        let snapshot = CursorShapeSnapshot(
            pngData: samplePNG,
            width: 28,
            height: 40,
            hotSpotX: 5,
            hotSpotY: 7
        )
        let encoded = try JSONEncoder().encode(snapshot.makeMessage())
        let decoded = try JSONDecoder().decode(ControlMessage.self, from: encoded)
        XCTAssertEqual(decoded.type, Msg.cursorShape)
        XCTAssertEqual(decoded.cursorPNG, samplePNG)
        XCTAssertEqual(decoded.cursorWidth, 28)
        XCTAssertEqual(decoded.cursorHeight, 40)
        XCTAssertEqual(decoded.hotSpotX, 5)
        XCTAssertEqual(decoded.hotSpotY, 7)
    }

    func testCursorShapeMonitorDeduplication() {
        let base = CursorShapeSnapshot(
            pngData: Data([1, 2, 3]),
            width: 24,
            height: 24,
            hotSpotX: 12,
            hotSpotY: 12
        )
        let identical = CursorShapeSnapshot(
            pngData: Data([1, 2, 3]),
            width: 24,
            height: 24,
            hotSpotX: 12,
            hotSpotY: 12
        )
        let changedPNG = CursorShapeSnapshot(
            pngData: Data([1, 2, 4]),
            width: 24,
            height: 24,
            hotSpotX: 12,
            hotSpotY: 12
        )
        let changedHotSpot = CursorShapeSnapshot(
            pngData: Data([1, 2, 3]),
            width: 24,
            height: 24,
            hotSpotX: 10,
            hotSpotY: 12
        )
        let changedSize = CursorShapeSnapshot(
            pngData: Data([1, 2, 3]),
            width: 32,
            height: 24,
            hotSpotX: 12,
            hotSpotY: 12
        )

        XCTAssertTrue(CursorShapeMonitor.shouldSendShape(previous: nil, next: base))
        XCTAssertFalse(CursorShapeMonitor.shouldSendShape(previous: base, next: identical))
        XCTAssertTrue(CursorShapeMonitor.shouldSendShape(previous: base, next: changedPNG))
        XCTAssertTrue(CursorShapeMonitor.shouldSendShape(previous: base, next: changedHotSpot))
        XCTAssertTrue(CursorShapeMonitor.shouldSendShape(previous: base, next: changedSize))
    }

    func testCursorShapeBuilderCreatesScaledCursorAndRejectsInvalidInput() throws {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 56,
            pixelsHigh: 80,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))

        let cursor = try XCTUnwrap(CursorShapeBuilder.makeCursor(
            pngData: png,
            width: 28,
            height: 40,
            hotSpotX: 5,
            hotSpotY: 10
        ))
        XCTAssertEqual(cursor.image.size.width, 28, accuracy: 0.01)
        XCTAssertEqual(cursor.image.size.height, 40, accuracy: 0.01)
        XCTAssertEqual(cursor.hotSpot.x, 5, accuracy: 0.01)
        XCTAssertEqual(cursor.hotSpot.y, 10, accuracy: 0.01)

        // 越界热点应安全夹紧到逻辑点尺寸内
        let clamped = try XCTUnwrap(CursorShapeBuilder.makeCursor(
            pngData: png,
            width: 28,
            height: 40,
            hotSpotX: 99,
            hotSpotY: -5
        ))
        XCTAssertEqual(clamped.hotSpot.x, 28, accuracy: 0.01)
        XCTAssertEqual(clamped.hotSpot.y, 0, accuracy: 0.01)

        // 空数据、损坏 PNG、非法尺寸应被安全拒绝
        XCTAssertNil(CursorShapeBuilder.makeCursor(pngData: Data(), width: 28, height: 40, hotSpotX: 0, hotSpotY: 0))
        XCTAssertNil(CursorShapeBuilder.makeCursor(pngData: Data([0x00, 0x01]), width: 28, height: 40, hotSpotX: 0, hotSpotY: 0))
        XCTAssertNil(CursorShapeBuilder.makeCursor(pngData: png, width: 0, height: 40, hotSpotX: 0, hotSpotY: 0))
        XCTAssertNil(CursorShapeBuilder.makeCursor(pngData: png, width: 28, height: -1, hotSpotX: 0, hotSpotY: 0))
        XCTAssertNil(CursorShapeBuilder.makeCursor(pngData: png, width: 600, height: 40, hotSpotX: 0, hotSpotY: 0))
    }

    func testRemoteCanvasViewUpdatesAndClearsRemoteCursor() {
        let view = RemoteCanvasView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        XCTAssertNil(view.remoteCursor)
        view.updateRemoteCursor(.iBeam)
        XCTAssertTrue(view.remoteCursor === NSCursor.iBeam)
        view.updateRemoteCursor(nil)
        XCTAssertNil(view.remoteCursor)
    }

    /// embedded 模式隐藏本地光标依赖一张"可栅格化"的透明位图。
    /// 裸 `NSImage(size:)` 没有 representation、tiffRepresentation 为 nil，AppKit 会回落成箭头，
    /// 于是本地光标和视频里烧进去的光标同时可见（两个鼠标）。
    func testInvisibleCursorIsValidTransparentBitmap() throws {
        let cursor = RemoteCanvasView.makeInvisibleCursor()
        XCTAssertEqual(cursor.hotSpot, .zero)
        XCTAssertEqual(cursor.image.size, NSSize(width: 32, height: 32))

        let rep = try XCTUnwrap(
            cursor.image.representations.compactMap { $0 as? NSBitmapImageRep }.first
        )
        XCTAssertEqual(rep.pixelsWide, 32)
        XCTAssertEqual(rep.pixelsHigh, 32)
        XCTAssertTrue(rep.hasAlpha)

        let bitmap = try XCTUnwrap(rep.bitmapData)
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                let alpha = bitmap[y * rep.bytesPerRow + x * 4 + 3]
                XCTAssertEqual(alpha, 0, "alpha 必须为 0（\(x),\(y)）")
            }
        }

        // 位图有效，光标才不会被 AppKit 静默替换成系统箭头。
        XCTAssertNotNil(cursor.image.tiffRepresentation)
    }

    func testHelloCursorInVideoDecodingAndLegacyAbsence() throws {
        // 与 Rust 被控端 `hello.cursorInVideo` 的序列化字段名保持一致（camelCase）。
        let embedded = #"{"type":"hello","host":"10.0.0.2","udpPort":59101,"cursorInVideo":true}"#
            .data(using: .utf8)!
        let decoded = try JSONDecoder().decode(ControlMessage.self, from: embedded)
        XCTAssertEqual(decoded.cursorInVideo, true)

        let localCursor = #"{"type":"hello","host":"10.0.0.2","udpPort":59101,"cursorInVideo":false}"#
            .data(using: .utf8)!
        XCTAssertEqual(try JSONDecoder().decode(ControlMessage.self, from: localCursor).cursorInVideo, false)

        // 旧版被控端不带该字段：保持 nil，客户端不能凭猜测隐藏光标。
        let legacy = #"{"type":"hello","host":"192.168.1.2","udpPort":59101}"#.data(using: .utf8)!
        XCTAssertNil(try JSONDecoder().decode(ControlMessage.self, from: legacy).cursorInVideo)
    }

    func testStreamTuningStoreShowStatsOverlayDefaultsTrueAndPersists() {
        let suiteName = "com.macrd.stats.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = StreamTuningStore(defaults: defaults)
        XCTAssertTrue(store.showStatsOverlay)
        store.showStatsOverlay = false
        XCTAssertFalse(StreamTuningStore(defaults: defaults).showStatsOverlay)
        store.showStatsOverlay = true
        XCTAssertTrue(StreamTuningStore(defaults: defaults).showStatsOverlay)
    }

    @MainActor
    func testAppStateShowStatsOverlaySyncsWithStore() {
        let suiteName = "com.macrd.appstate.stats.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let displayController = VirtualDisplayController(
            store: DisplayPreferencesStore(defaults: defaults),
            displayManager: MockVirtualDisplayManager(),
            launchManager: MockLaunchAtLoginManager(),
            autoActivateIfConfigured: false
        )
        let tuningStore = StreamTuningStore(defaults: defaults)
        let app = AppState(
            virtualDisplay: displayController,
            tuningStore: tuningStore,
            enableSideEffects: false
        )

        XCTAssertTrue(app.showStatsOverlay)
        app.setShowStatsOverlay(false)
        XCTAssertFalse(app.showStatsOverlay)
        XCTAssertFalse(tuningStore.showStatsOverlay)

        let reloadedApp = AppState(
            virtualDisplay: displayController,
            tuningStore: StreamTuningStore(defaults: defaults),
            enableSideEffects: false
        )
        XCTAssertFalse(reloadedApp.showStatsOverlay)

        reloadedApp.setShowStatsOverlay(true)
        XCTAssertTrue(reloadedApp.showStatsOverlay)
        XCTAssertTrue(StreamTuningStore(defaults: defaults).showStatsOverlay)
    }

    @MainActor
    func testMainWindowEnablesNativeFullScreen() {
        let window = MainWindowController.makeWindow(
            contentViewController: NSViewController(),
            delegate: nil
        )
        XCTAssertTrue(window.styleMask.contains(.resizable))
        XCTAssertTrue(window.collectionBehavior.contains(.fullScreenPrimary))
    }

    func testFilePacketFramerHandlesSplitAndCombinedPackets() throws {
        let header = FileBatchHeader(batchID: "b1", dropX: 0.25, dropY: 0.75, totalBytes: 1024, itemCount: 2)
        let p1 = try XCTUnwrap(FilePacketCodec.encodeJSON(type: .batchStart, value: header))
        let chunk = Data([1, 2, 3, 4, 5])
        let p2 = FilePacketCodec.encode(type: .fileChunk, payload: chunk)
        let p3 = FilePacketCodec.encode(type: .batchEnd)

        var combined = Data()
        combined.append(p1)
        combined.append(p2)
        combined.append(p3)

        let framer = FilePacketFramer()
        let cut1 = 7
        let cut2 = p1.count + 3
        let out1 = framer.append(combined.subdata(in: 0..<cut1))
        XCTAssertTrue(out1.isEmpty)
        let out2 = framer.append(combined.subdata(in: cut1..<cut2))
        XCTAssertEqual(out2.count, 1)
        XCTAssertEqual(out2[0].type, FilePacketType.batchStart.rawValue)
        let decodedHeader = try JSONDecoder().decode(FileBatchHeader.self, from: out2[0].payload)
        XCTAssertEqual(decodedHeader, header)

        let out3 = framer.append(combined.subdata(in: cut2..<combined.count))
        XCTAssertEqual(out3.count, 2)
        XCTAssertEqual(out3[0].type, FilePacketType.fileChunk.rawValue)
        XCTAssertEqual(out3[0].payload, chunk)
        XCTAssertEqual(out3[1].type, FilePacketType.batchEnd.rawValue)
        XCTAssertTrue(out3[1].payload.isEmpty)
        XCTAssertFalse(framer.hasProtocolError)
    }

    func testFilePacketFramerFlagsOversizedPacket() {
        var bad = Data()
        bad.appendU8(FilePacketType.fileChunk.rawValue)
        bad.appendU32BE(UInt32(FilePacketCodec.maxPacketLength + 1))
        let framer = FilePacketFramer()
        let packets = framer.append(bad)
        XCTAssertTrue(packets.isEmpty)
        XCTAssertTrue(framer.hasProtocolError)
    }

    func testSanitizeRelativePathRejectsTraversalAndAllowsNested() {
        XCTAssertEqual(FileTransferPathHelper.sanitizeRelativePath("report.pdf"), "report.pdf")
        XCTAssertEqual(FileTransferPathHelper.sanitizeRelativePath("Folder/sub/file.txt"), "Folder/sub/file.txt")
        XCTAssertNil(FileTransferPathHelper.sanitizeRelativePath(""))
        XCTAssertNil(FileTransferPathHelper.sanitizeRelativePath("/etc/passwd"))
        XCTAssertNil(FileTransferPathHelper.sanitizeRelativePath("../secret"))
        XCTAssertNil(FileTransferPathHelper.sanitizeRelativePath("a/../b"))
        XCTAssertNil(FileTransferPathHelper.sanitizeRelativePath("./file"))
        XCTAssertNil(FileTransferPathHelper.sanitizeRelativePath("a//b"))
        XCTAssertNil(FileTransferPathHelper.sanitizeRelativePath("a\\b"))
        XCTAssertNil(FileTransferPathHelper.sanitizeRelativePath("bad\0name"))

        let root = URL(fileURLWithPath: "/tmp/mrd-staging", isDirectory: true)
        let safe = FileTransferPathHelper.resolvedSafeURL(root: root, relativePath: "Folder/note.md")
        XCTAssertEqual(safe?.standardizedFileURL.path, "/tmp/mrd-staging/Folder/note.md")
        XCTAssertNil(FileTransferPathHelper.resolvedSafeURL(root: root, relativePath: "../escape"))
    }

    func testUniqueDestinationURLAvoidsCollisions() {
        let dir = URL(fileURLWithPath: "/tmp/drop-dest", isDirectory: true)
        var existing = Set<String>([
            "/tmp/drop-dest/photo.png",
            "/tmp/drop-dest/photo 2.png",
            "/tmp/drop-dest/.gitignore",
            "/tmp/drop-dest/v1.0"
        ])

        let nextPhoto = FileTransferPathHelper.uniqueDestinationURL(
            in: dir,
            preferredName: "photo.png",
            isDirectory: false,
            fileExists: { existing.contains($0.path) }
        )
        XCTAssertEqual(nextPhoto.lastPathComponent, "photo 3.png")

        let nextDotfile = FileTransferPathHelper.uniqueDestinationURL(
            in: dir,
            preferredName: ".gitignore",
            isDirectory: false,
            fileExists: { existing.contains($0.path) }
        )
        XCTAssertEqual(nextDotfile.lastPathComponent, ".gitignore 2")

        let nextDir = FileTransferPathHelper.uniqueDestinationURL(
            in: dir,
            preferredName: "v1.0",
            isDirectory: true,
            fileExists: { existing.contains($0.path) }
        )
        XCTAssertEqual(nextDir.lastPathComponent, "v1.0 2")

        existing.removeAll()
        let fresh = FileTransferPathHelper.uniqueDestinationURL(
            in: dir,
            preferredName: "photo.png",
            isDirectory: false,
            fileExists: { existing.contains($0.path) }
        )
        XCTAssertEqual(fresh.lastPathComponent, "photo.png")
    }

    func testBuildManifestCapturesNestedAndEmptyDirectoriesAndDisambiguatesDuplicates() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("mrd-manifest-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let dirA = tempRoot.appendingPathComponent("a", isDirectory: true)
        let dirB = tempRoot.appendingPathComponent("b", isDirectory: true)
        let folder = tempRoot.appendingPathComponent("Project", isDirectory: true)
        let emptySub = folder.appendingPathComponent("EmptySub", isDirectory: true)
        try fm.createDirectory(at: dirA, withIntermediateDirectories: true)
        try fm.createDirectory(at: dirB, withIntermediateDirectories: true)
        try fm.createDirectory(at: emptySub, withIntermediateDirectories: true)

        let dup1 = dirA.appendingPathComponent("readme.txt")
        let dup2 = dirB.appendingPathComponent("readme.txt")
        let innerFile = folder.appendingPathComponent("main.swift")
        try Data("hello".utf8).write(to: dup1)
        try Data("world!".utf8).write(to: dup2)
        try Data("print(1)".utf8).write(to: innerFile)

        let manifest = FileTransferPathHelper.buildManifest(from: [dup1, dup2, folder])
        XCTAssertEqual(manifest.topLevelNames, ["readme.txt", "readme 2.txt", "Project"])
        XCTAssertEqual(manifest.totalBytes, UInt64("hello".utf8.count + "world!".utf8.count + "print(1)".utf8.count))

        let relPaths = Set(manifest.entries.map(\.relativePath))
        XCTAssertTrue(relPaths.contains("readme.txt"))
        XCTAssertTrue(relPaths.contains("readme 2.txt"))
        XCTAssertTrue(relPaths.contains("Project"))
        XCTAssertTrue(relPaths.contains("Project/EmptySub"))
        XCTAssertTrue(relPaths.contains("Project/main.swift"))
    }

    func testDecideDropWindowUsesTopmostLayerZeroWindow() {
        let point = CGPoint(x: 300, y: 300)
        let overlay = FileDropTargetResolver.WindowCandidate(
            ownerPID: 10, bundleIdentifier: "com.apple.Spotlight", layer: 25,
            bounds: CGRect(x: 0, y: 0, width: 800, height: 800), alpha: 1, isOnScreen: true
        )
        let hidden = FileDropTargetResolver.WindowCandidate(
            ownerPID: 11, bundleIdentifier: "com.apple.Terminal", layer: 0,
            bounds: CGRect(x: 0, y: 0, width: 800, height: 800), alpha: 0, isOnScreen: true
        )
        let finder = FileDropTargetResolver.WindowCandidate(
            ownerPID: 100, bundleIdentifier: FileDropTargetResolver.finderBundleID, layer: 0,
            bounds: CGRect(x: 100, y: 100, width: 500, height: 500), alpha: 1, isOnScreen: true
        )
        let safari = FileDropTargetResolver.WindowCandidate(
            ownerPID: 200, bundleIdentifier: "com.apple.Safari", layer: 0,
            bounds: CGRect(x: 200, y: 200, width: 400, height: 400), alpha: 1, isOnScreen: true
        )
        let desktop = FileDropTargetResolver.WindowCandidate(
            ownerPID: 100, bundleIdentifier: FileDropTargetResolver.finderBundleID, layer: -2147483623,
            bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080), alpha: 1, isOnScreen: true
        )

        XCTAssertEqual(
            FileDropTargetResolver.decideDropWindow(at: point, windows: [overlay, hidden, finder, desktop], selfPID: 999),
            .finderWindow(ownerPID: 100)
        )
        XCTAssertEqual(
            FileDropTargetResolver.decideDropWindow(at: point, windows: [safari, finder, desktop], selfPID: 999),
            .otherApp
        )
        XCTAssertEqual(
            FileDropTargetResolver.decideDropWindow(at: CGPoint(x: 50, y: 50), windows: [finder, desktop], selfPID: 999),
            .desktop
        )
    }

    func testControlMessageEncodesAndDecodesFilePort() throws {
        var msg = ControlMessage(type: Msg.hello)
        msg.host = "192.168.1.10"
        msg.udpPort = 59101
        msg.filePort = 59102

        let data = try JSONEncoder().encode(msg)
        let decoded = try JSONDecoder().decode(ControlMessage.self, from: data)
        XCTAssertEqual(decoded.filePort, 59102)
    }

    func testRemoteCanvasViewRegistersFileURLDragType() {
        let view = RemoteCanvasView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        XCTAssertTrue(view.registeredDraggedTypes.contains(.fileURL))
    }

    func testFormatFileTransferSuccessDescribesDestination() {
        let finderResult = FileBatchResult(
            success: true,
            destinationPath: "/Users/test/Projects",
            destinationKind: .finderWindow,
            savedNames: ["a.txt", "b.txt"],
            errorMessage: nil
        )
        XCTAssertEqual(ClientSession.formatFileTransferSuccess(finderResult), "已放入访达「Projects」：2 个项目")

        let desktopResult = FileBatchResult(
            success: true,
            destinationPath: "/Users/test/Desktop",
            destinationKind: .desktop,
            savedNames: ["demo.png"],
            errorMessage: nil
        )
        XCTAssertEqual(ClientSession.formatFileTransferSuccess(desktopResult), "已放入远程桌面：demo.png")

        let downloadsResult = FileBatchResult(
            success: true,
            destinationPath: "/Users/test/Downloads",
            destinationKind: .downloads,
            savedNames: ["archive.zip"],
            errorMessage: nil
        )
        XCTAssertEqual(ClientSession.formatFileTransferSuccess(downloadsResult), "已保存到远程下载：archive.zip")
    }

    func testAuthCryptoSignaturesAndSASConsistency() throws {
        let hostIdentity = InMemoryDeviceIdentityStore()
        let clientIdentity = InMemoryDeviceIdentityStore()
        let hostPriv = hostIdentity.loadOrCreatePrivateKey()
        let clientPriv = clientIdentity.loadOrCreatePrivateKey()
        let hostPub = hostPriv.publicKey.rawRepresentation
        let clientPub = clientPriv.publicKey.rawRepresentation

        let hostEph = Curve25519.KeyAgreement.PrivateKey()
        let clientEph = Curve25519.KeyAgreement.PrivateKey()
        let clientNonce = AuthCrypto.randomBytes(16)
        let hostNonce = AuthCrypto.randomBytes(16)

        let hostTranscript = AuthCrypto.hostChallengeTranscript(
            clientNonce: clientNonce,
            hostNonce: hostNonce,
            clientEphemeralPubKey: clientEph.publicKey.rawRepresentation,
            hostEphemeralPubKey: hostEph.publicKey.rawRepresentation,
            clientIdentityPubKey: clientPub
        )
        let hostSig = try XCTUnwrap(AuthCrypto.sign(privateKey: hostPriv, message: hostTranscript))
        XCTAssertTrue(AuthCrypto.verify(publicKeyData: hostPub, signature: hostSig, message: hostTranscript))
        XCTAssertFalse(AuthCrypto.verify(publicKeyData: clientPub, signature: hostSig, message: hostTranscript))

        let clientTranscript = AuthCrypto.clientProofTranscript(
            clientNonce: clientNonce,
            hostNonce: hostNonce,
            clientEphemeralPubKey: clientEph.publicKey.rawRepresentation,
            hostEphemeralPubKey: hostEph.publicKey.rawRepresentation,
            hostIdentityPubKey: hostPub
        )
        let clientSig = try XCTUnwrap(AuthCrypto.sign(privateKey: clientPriv, message: clientTranscript))
        XCTAssertTrue(AuthCrypto.verify(publicKeyData: clientPub, signature: clientSig, message: clientTranscript))

        let hostShared = try XCTUnwrap(AuthCrypto.computeSharedSecret(
            privateKey: hostEph,
            peerEphemeralPublicKeyData: clientEph.publicKey.rawRepresentation
        ))
        let clientShared = try XCTUnwrap(AuthCrypto.computeSharedSecret(
            privateKey: clientEph,
            peerEphemeralPublicKeyData: hostEph.publicKey.rawRepresentation
        ))

        let hostSAS = AuthCrypto.computeSASCode(sharedSecret: hostShared, clientNonce: clientNonce, hostNonce: hostNonce)
        let clientSAS = AuthCrypto.computeSASCode(sharedSecret: clientShared, clientNonce: clientNonce, hostNonce: hostNonce)
        XCTAssertEqual(hostSAS.count, 6)
        XCTAssertEqual(hostSAS, clientSAS)
        XCTAssertEqual(AuthCrypto.formattedSASCode("482915"), "482 915")

        let hostSessionKey = AuthCrypto.deriveSessionKey(sharedSecret: hostShared, clientNonce: clientNonce, hostNonce: hostNonce)
        let clientSessionKey = AuthCrypto.deriveSessionKey(sharedSecret: clientShared, clientNonce: clientNonce, hostNonce: hostNonce)
        XCTAssertEqual(hostSessionKey.count, 32)
        XCTAssertEqual(hostSessionKey, clientSessionKey)
    }

    func testSessionAESGCMCipherRoundTripAADAndReplayProtection() throws {
        let sessionKey = AuthCrypto.randomBytes(32)
        let hostCipher = SessionAESGCMCipher(sessionKey: sessionKey, channel: "VIDEO", isHost: true)
        let clientCipher = SessionAESGCMCipher(sessionKey: sessionKey, channel: "VIDEO", isHost: false)

        let aad = Data("hdr-28-bytes".utf8)
        let plaintext = Data("hevc-idr-frame-payload".utf8)
        let sealed = try XCTUnwrap(hostCipher.seal(plaintext, authenticating: aad))
        XCTAssertEqual(sealed.count, plaintext.count + 24)

        // 错误 AAD 拒绝解密
        XCTAssertNil(clientCipher.open(sealed, authenticating: Data("tampered-hdr".utf8)))

        // 正确 AAD 正常解开
        let opened = try XCTUnwrap(clientCipher.open(sealed, authenticating: aad))
        XCTAssertEqual(opened, plaintext)

        // 重放同一包拒绝解密
        XCTAssertNil(clientCipher.open(sealed, authenticating: aad))
    }

    func testControlMessageCodecAndStreamAuthPreamble() throws {
        let sessionKey = AuthCrypto.randomBytes(32)
        let hostCipher = SessionAESGCMCipher(sessionKey: sessionKey, channel: "CTRL", isHost: true)
        let clientCipher = SessionAESGCMCipher(sessionKey: sessionKey, channel: "CTRL", isHost: false)

        var msg = ControlMessage(type: Msg.hello)
        msg.host = "192.168.1.2"
        msg.udpPort = 59101

        let framed = try XCTUnwrap(ControlMessageCodec.frameEncrypted(msg, cipher: hostCipher))
        let framer = MessageFramer()
        let frames = framer.append(framed)
        XCTAssertEqual(frames.count, 1)

        let plain = try XCTUnwrap(ControlMessageCodec.openPayload(frames[0], cipher: clientCipher))
        let decoded = try JSONDecoder().decode(ControlMessage.self, from: plain)
        XCTAssertEqual(decoded.host, "192.168.1.2")
        XCTAssertEqual(decoded.udpPort, 59101)

        let token = AuthCrypto.randomBytes(StreamAuthPreamble.tokenLength)
        let preamble = try XCTUnwrap(StreamAuthPreamble.encode(token: token))
        XCTAssertEqual(preamble.count, StreamAuthPreamble.size)
        XCTAssertEqual(StreamAuthPreamble.decode(preamble), token)
        XCTAssertNil(StreamAuthPreamble.decode(Data("BAD!01234567890123456789012345678901".utf8)))
        XCTAssertNil(StreamAuthPreamble.encode(token: Data([1, 2, 3])))
    }

    func testFilePacketCodecSealAndOpenPayload() throws {
        let sessionKey = AuthCrypto.randomBytes(32)
        let clientCipher = SessionAESGCMCipher(sessionKey: sessionKey, channel: "FILE", isHost: false)
        let hostCipher = SessionAESGCMCipher(sessionKey: sessionKey, channel: "FILE", isHost: true)

        let raw = FilePacketCodec.encode(type: .fileChunk, payload: Data("abc123".utf8))
        let sealed = try XCTUnwrap(FilePacketCodec.sealPacket(raw, cipher: clientCipher))

        let framer = FilePacketFramer()
        let packets = framer.append(sealed)
        XCTAssertEqual(packets.count, 1)
        XCTAssertEqual(packets[0].type, FilePacketType.fileChunk.rawValue)

        XCTAssertNil(FilePacketCodec.openPayload(packets[0].payload, typeRaw: FilePacketType.entryEnd.rawValue, cipher: hostCipher))
        let plain = try XCTUnwrap(FilePacketCodec.openPayload(packets[0].payload, typeRaw: packets[0].type, cipher: hostCipher))
        XCTAssertEqual(plain, Data("abc123".utf8))
    }

    func testTrustedPeerStoreCrossNetworkAndHostKeyMismatch() {
        let store = InMemoryTrustedPeerStore()
        let mbpKey = InMemoryDeviceIdentityStore().publicKeyData()
        let miniKey = InMemoryDeviceIdentityStore().publicKeyData()
        let attackerKey = InMemoryDeviceIdentityStore().publicKeyData()

        // 雷雳网桥首次自动互信后，不绑定 IP/网卡，换到 Wi-Fi 依然直接识别
        store.upsertPeer(publicKeyData: mbpKey, deviceName: "MacBook Pro", role: .client, source: .bridge)
        XCTAssertTrue(store.isTrusted(publicKeyData: mbpKey, role: .client))
        XCTAssertFalse(store.isTrusted(publicKeyData: mbpKey, role: .host))

        store.upsertPeer(publicKeyData: miniKey, deviceName: "Mac mini", role: .host, source: .bridge)
        if case .trusted(let record) = store.evaluateHost(publicKeyData: miniKey, hostName: "Mac mini") {
            XCTAssertEqual(record.trustSource, .bridge)
        } else {
            XCTFail("Expected trusted host record")
        }

        // 同名主机出现不同公钥，触发防冒充告警
        if case .keyMismatch(let expected, let actualFP) = store.evaluateHost(publicKeyData: attackerKey, hostName: "Mac mini") {
            XCTAssertEqual(expected.fingerprint, AuthCrypto.fingerprint(for: miniKey))
            XCTAssertEqual(actualFP, AuthCrypto.fingerprint(for: attackerKey))
        } else {
            XCTFail("Expected host key mismatch warning")
        }
    }

    func testPairingCodeStoreExpirySingleUseAndCLIHook() {
        let store = InMemoryPairingCodeStore()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        var lines: [String] = []
        XCTAssertFalse(PairingCLI.handle(arguments: ["Hatch"], store: store) { lines.append($0) })
        XCTAssertTrue(PairingCLI.handle(arguments: ["Hatch", "--pairing-code"], store: store) { lines.append($0) })
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[0].contains("临时配对码："))
        XCTAssertTrue(store.hasActiveCode())

        let generated = store.generateCode(ttlSeconds: 120, now: t0)
        XCTAssertTrue(store.hasActiveCode(now: t0.addingTimeInterval(119)))
        XCTAssertFalse(store.consumeIfValid(code: "000000" == generated.code ? "111111" : "000000", now: t0))
        XCTAssertTrue(store.hasActiveCode(now: t0))
        XCTAssertTrue(store.consumeIfValid(code: generated.code, now: t0.addingTimeInterval(30)))
        XCTAssertFalse(store.consumeIfValid(code: generated.code, now: t0.addingTimeInterval(31)))

        let expired = store.generateCode(ttlSeconds: 120, now: t0)
        XCTAssertFalse(store.hasActiveCode(now: t0.addingTimeInterval(121)))
        XCTAssertFalse(store.consumeIfValid(code: expired.code, now: t0.addingTimeInterval(121)))
    }

    func testPairingRateLimiterLocksOutAfterThreshold() {
        var limiter = PairingRateLimiter(maxFailures: 5, lockoutSeconds: 60)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        for i in 0..<4 {
            XCTAssertFalse(limiter.recordFailure(for: "192.168.1.99", now: t0.addingTimeInterval(Double(i))))
            XCTAssertNil(limiter.remainingLockoutSeconds(for: "192.168.1.99", now: t0.addingTimeInterval(Double(i))))
        }
        XCTAssertTrue(limiter.recordFailure(for: "192.168.1.99", now: t0.addingTimeInterval(4)))
        XCTAssertNotNil(limiter.remainingLockoutSeconds(for: "192.168.1.99", now: t0.addingTimeInterval(10)))
        XCTAssertNil(limiter.remainingLockoutSeconds(for: "192.168.1.99", now: t0.addingTimeInterval(65)))

        _ = limiter.recordFailure(for: "192.168.1.99", now: t0.addingTimeInterval(70))
        limiter.recordSuccess(for: "192.168.1.99")
        XCTAssertNil(limiter.remainingLockoutSeconds(for: "192.168.1.99", now: t0.addingTimeInterval(71)))
    }

    @MainActor
    func testSecurityPreferencesDefaultEncryptionOffAndAppStateToggle() {
        let suiteName = "com.macrd.tests.security.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = SecurityPreferencesStore(defaults: defaults)
        XCTAssertFalse(prefs.encryptTransport)

        let vd = VirtualDisplayController(
            store: DisplayPreferencesStore(defaults: defaults),
            displayManager: MockVirtualDisplayManager(),
            launchManager: MockLaunchAtLoginManager(),
            autoActivateIfConfigured: false
        )
        let app = AppState(
            virtualDisplay: vd,
            tuningStore: StreamTuningStore(defaults: defaults),
            identityStore: InMemoryDeviceIdentityStore(),
            trustedPeerStore: InMemoryTrustedPeerStore(),
            pairingCodeStore: InMemoryPairingCodeStore(),
            securityPreferences: prefs,
            enableSideEffects: false
        )
        XCTAssertFalse(app.encryptTransport)
        app.setEncryptTransport(true)
        XCTAssertTrue(app.encryptTransport)
        XCTAssertTrue(SecurityPreferencesStore(defaults: defaults).encryptTransport)

        let codeResult = app.generateTemporaryPairingCode()
        XCTAssertEqual(codeResult.code.count, 6)
        XCTAssertEqual(app.activePairingCode?.code, codeResult.code)
    }

    func testHostTransportBridgeConnectionDetection() {
        let bridgeIPs: Set<String> = ["169.254.10.2"]
        XCTAssertTrue(HostTransport.isBridgeConnection(localIP: "169.254.10.2", interfaceName: "bridge0", bridgeIPs: bridgeIPs))
        XCTAssertTrue(HostTransport.isBridgeConnection(localIP: nil, interfaceName: "bridge0", bridgeIPs: []))
        XCTAssertTrue(HostTransport.isBridgeConnection(localIP: "169.254.10.2", interfaceName: nil, bridgeIPs: bridgeIPs))
        XCTAssertFalse(HostTransport.isBridgeConnection(localIP: "192.168.1.10", interfaceName: "en0", bridgeIPs: bridgeIPs))
        XCTAssertFalse(HostTransport.isBridgeConnection(localIP: nil, interfaceName: nil, bridgeIPs: bridgeIPs))

        XCTAssertTrue(ClientSession.shouldProbeBridgeBeforePairing(
            authStatus: "pendingPairing",
            isConnectionOverBridge: false,
            hasProbedBridge: false,
            bridgeHost: "169.254.10.2",
            localHasBridge: true
        ))
        XCTAssertFalse(ClientSession.shouldProbeBridgeBeforePairing(
            authStatus: "pendingPairing",
            isConnectionOverBridge: true,
            hasProbedBridge: false,
            bridgeHost: "169.254.10.2",
            localHasBridge: true
        ))
        XCTAssertFalse(ClientSession.shouldProbeBridgeBeforePairing(
            authStatus: "pendingPairing",
            isConnectionOverBridge: false,
            hasProbedBridge: false,
            bridgeHost: "169.254.10.2",
            localHasBridge: false
        ))
        XCTAssertFalse(ClientSession.shouldProbeBridgeBeforePairing(
            authStatus: "trusted",
            isConnectionOverBridge: false,
            hasProbedBridge: false,
            bridgeHost: "169.254.10.2",
            localHasBridge: true
        ))
    }

    func testProRes4444ConfigAndFormatDescription() throws {
        XCTAssertTrue(CodecPreset.proRes4444.isProRes)
        XCTAssertEqual(CodecPreset.proRes4444.cmCodecType, kCMVideoCodecType_AppleProRes4444)
        XCTAssertEqual(CodecPreset.proResProxy.cmCodecType, kCMVideoCodecType_AppleProRes422Proxy)

        let payload4444 = VideoPacketizer.proResConfigPayload(
            width: 3840,
            height: 2160,
            codecType: kCMVideoCodecType_AppleProRes4444
        )
        XCTAssertEqual(payload4444.count, 12)
        let spec4444 = try XCTUnwrap(VideoPacketizer.proResConfigSpec(from: payload4444))
        XCTAssertEqual(spec4444.width, 3840)
        XCTAssertEqual(spec4444.height, 2160)
        XCTAssertEqual(spec4444.codecType, kCMVideoCodecType_AppleProRes4444)

        // 8 字节旧版 ProRes 配置包回退为 ProRes 422 Proxy
        var legacy = Data()
        legacy.appendU32BE(1920)
        legacy.appendU32BE(1080)
        let legacySpec = try XCTUnwrap(VideoPacketizer.proResConfigSpec(from: legacy))
        XCTAssertEqual(legacySpec.width, 1920)
        XCTAssertEqual(legacySpec.height, 1080)
        XCTAssertEqual(legacySpec.codecType, kCMVideoCodecType_AppleProRes422Proxy)

        let fmt4444 = try XCTUnwrap(VideoFormatBuilder.makeProResFormat(
            width: 3840,
            height: 2160,
            codecType: kCMVideoCodecType_AppleProRes4444
        ))
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(fmt4444), kCMVideoCodecType_AppleProRes4444)
    }

    func testProRes4444RequiresThunderboltBridgeAndAutoProtectsOverWiFi() {
        XCTAssertTrue(CodecPreset.proRes4444.requiresThunderboltBridge)
        XCTAssertFalse(CodecPreset.hevc444.requiresThunderboltBridge)
        XCTAssertFalse(CodecPreset.proResProxy.requiresThunderboltBridge)

        // 有活跃对端且全部走雷雳网桥 → 允许满血 ProRes 4444
        XCTAssertEqual(
            HostSession.resolvedCodec(
                preferred: .proRes4444,
                hasActivePeers: true,
                allPeersUseBridge: true,
                hostHasBridgeInterface: true
            ),
            .proRes4444
        )
        // 有活跃对端走 Wi-Fi（或混入 Wi-Fi 对端）→ 自动保护降级为 4:4:4 锐利
        XCTAssertEqual(
            HostSession.resolvedCodec(
                preferred: .proRes4444,
                hasActivePeers: true,
                allPeersUseBridge: false,
                hostHasBridgeInterface: true
            ),
            .hevc444
        )
        // 待机无网桥 → 保护降级为 4:4:4 锐利；其他档位不受影响
        XCTAssertEqual(
            HostSession.resolvedCodec(
                preferred: .proRes4444,
                hasActivePeers: false,
                allPeersUseBridge: false,
                hostHasBridgeInterface: false
            ),
            .hevc444
        )
        XCTAssertEqual(
            HostSession.resolvedCodec(
                preferred: .proResProxy,
                hasActivePeers: true,
                allPeersUseBridge: false,
                hostHasBridgeInterface: false
            ),
            .proResProxy
        )

        // 被控端在无雷雳网桥时禁止手动切到 ProRes 4444
        XCTAssertFalse(HostSession.canSelectCodec(
            .proRes4444,
            mode: .host,
            hasActivePeers: true,
            allPeersUseBridge: false,
            hostHasBridgeInterface: true
        ))
        XCTAssertFalse(HostSession.canSelectCodec(
            .proRes4444,
            mode: .host,
            hasActivePeers: false,
            allPeersUseBridge: false,
            hostHasBridgeInterface: false
        ))
        XCTAssertTrue(HostSession.canSelectCodec(
            .proRes4444,
            mode: .host,
            hasActivePeers: true,
            allPeersUseBridge: true,
            hostHasBridgeInterface: true
        ))
        XCTAssertTrue(HostSession.canSelectCodec(
            .hevc444,
            mode: .host,
            hasActivePeers: true,
            allPeersUseBridge: false,
            hostHasBridgeInterface: false
        ))
    }

    // MARK: - 上屏帧率 / 百分位 / 背压

    func testRollingPercentilesKnownSequence() {
        var window = RollingPercentiles(capacity: 100)
        for value in 1...100 {
            window.add(Double(value))
        }
        XCTAssertEqual(window.count, 100)
        XCTAssertEqual(window.percentile(0.50), 50.5, accuracy: 0.0001)
        XCTAssertEqual(window.percentile(0.95), 95.05, accuracy: 0.0001)
        XCTAssertEqual(window.percentile(0.99), 99.01, accuracy: 0.0001)
        XCTAssertEqual(window.percentile(0), 1, accuracy: 0.0001)
        XCTAssertEqual(window.percentile(1), 100, accuracy: 0.0001)
        // 越界 p 值夹紧，不崩不返回 nan
        XCTAssertEqual(window.percentile(-1), 1, accuracy: 0.0001)
        XCTAssertEqual(window.percentile(2), 100, accuracy: 0.0001)
    }

    func testRollingPercentilesEmptyResetAndCapacity() {
        var window = RollingPercentiles(capacity: 4)
        XCTAssertEqual(window.count, 0)
        XCTAssertEqual(window.percentile(0.5), 0)
        XCTAssertEqual(window.percentile(0.95), 0)

        // 溢出后只保留最近 capacity 个（1...6 → 只剩 3,4,5,6）
        for value in 1...6 {
            window.add(Double(value))
        }
        XCTAssertEqual(window.count, 4)
        XCTAssertEqual(window.percentile(0), 3, accuracy: 0.0001)
        XCTAssertEqual(window.percentile(0.5), 4.5, accuracy: 0.0001)
        XCTAssertEqual(window.percentile(1), 6, accuracy: 0.0001)

        window.reset()
        XCTAssertEqual(window.count, 0)
        XCTAssertEqual(window.percentile(0.5), 0)

        // 单个样本 + 非有限值
        window.add(Double.nan)
        XCTAssertEqual(window.count, 0)
        window.add(7)
        XCTAssertEqual(window.count, 1)
        XCTAssertEqual(window.percentile(0.99), 7, accuracy: 0.0001)
    }

    func testCaptureEncoderShouldDropForBackpressure() {
        XCTAssertFalse(CaptureEncoder.shouldDropForBackpressure(inFlight: 0))
        XCTAssertFalse(CaptureEncoder.shouldDropForBackpressure(inFlight: 1))
        XCTAssertTrue(CaptureEncoder.shouldDropForBackpressure(inFlight: CaptureEncoder.maxInFlightFrames))
        XCTAssertTrue(CaptureEncoder.shouldDropForBackpressure(inFlight: CaptureEncoder.maxInFlightFrames + 1))
        // 自定义上限
        XCTAssertFalse(CaptureEncoder.shouldDropForBackpressure(inFlight: 2, maxInFlight: 3))
        XCTAssertTrue(CaptureEncoder.shouldDropForBackpressure(inFlight: 3, maxInFlight: 3))
    }

    func testHostSessionCaptureFPSUsesDeltaAndGuardsStaleSamples() {
        XCTAssertEqual(
            HostSession.captureFPS(previousEncodedTotal: 100, currentEncodedTotal: 160, elapsedSeconds: 1.0),
            60,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            HostSession.captureFPS(previousEncodedTotal: 100, currentEncodedTotal: 130, elapsedSeconds: 0.5),
            60,
            accuracy: 0.0001
        )
        // 编码器重建导致计数回退 / 时间差非法时不得算出负 FPS 或 nan
        XCTAssertEqual(HostSession.captureFPS(previousEncodedTotal: 100, currentEncodedTotal: 10, elapsedSeconds: 1.0), 0)
        XCTAssertEqual(HostSession.captureFPS(previousEncodedTotal: 100, currentEncodedTotal: 160, elapsedSeconds: 0), 0)
    }

    func testControlMessageHostStatsRoundTripThroughFramer() throws {
        var msg = ControlMessage(type: Msg.hostStats)
        msg.pendingFrames = 3
        msg.inFlightFrames = 2
        msg.backpressureDrops = 128
        msg.captureFPS = 58.5

        // ControlMessage → 长度前缀帧 → MessageFramer 拆包 → JSON 解回
        let framed = try XCTUnwrap(ControlMessageCodec.frame(msg))
        let framer = MessageFramer()
        let frames = framer.append(framed)
        XCTAssertEqual(frames.count, 1)
        let decoded = try JSONDecoder().decode(ControlMessage.self, from: try XCTUnwrap(frames.first))

        XCTAssertEqual(decoded.type, Msg.hostStats)
        XCTAssertEqual(decoded.pendingFrames, 3)
        XCTAssertEqual(decoded.inFlightFrames, 2)
        XCTAssertEqual(decoded.backpressureDrops, 128)
        XCTAssertEqual(decoded.captureFPS, 58.5)
    }

    func testControlMessageHostStatsAbsentInLegacyPayload() throws {
        // 旧版本被控端只发 type：解码不得失败，四个遥测字段应为 nil（跨版本兼容）
        let legacy = Data(#"{"type":"hostStats"}"#.utf8)
        let decoded = try JSONDecoder().decode(ControlMessage.self, from: legacy)
        XCTAssertEqual(decoded.type, Msg.hostStats)
        XCTAssertNil(decoded.pendingFrames)
        XCTAssertNil(decoded.inFlightFrames)
        XCTAssertNil(decoded.backpressureDrops)
        XCTAssertNil(decoded.captureFPS)

        // 编码 side 也不应把 nil 字段写进 JSON（保持线格式精简）
        let encoded = try JSONEncoder().encode(ControlMessage(type: Msg.hostStats))
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("pendingFrames"))
    }

    func testStreamStatsDefaultsForTelemetryFields() {
        let stats = StreamStats()
        XCTAssertEqual(stats.fps, 0)
        XCTAssertEqual(stats.fpsReceived, 0)
        XCTAssertEqual(stats.droppedFrames, 0)
        XCTAssertEqual(stats.latencyP95, 0)
        XCTAssertEqual(stats.latencyP99, 0)
        XCTAssertEqual(stats.hostPending, 0)
        XCTAssertEqual(stats.hostInFlight, 0)
        XCTAssertEqual(stats.hostDropped, 0)
        XCTAssertEqual(stats.hostFPS, 0)
        // 等价性只看字段值：把上屏/收帧率区分开后仍是值语义
        var other = StreamStats()
        other.fps = 58
        other.fpsReceived = 60
        XCTAssertNotEqual(stats, other)
    }

    func testStreamTuningStoreTargetFPSOverrideWhitelist() {
        let suiteName = "com.macrd.tuning.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = StreamTuningStore(defaults: defaults)
        XCTAssertEqual(store.targetFPSOverride, 0)

        store.targetFPSOverride = 120
        XCTAssertEqual(StreamTuningStore(defaults: defaults).targetFPSOverride, 120)

        // 非白名单值写进去也会回落 0
        store.targetFPSOverride = 100
        XCTAssertEqual(StreamTuningStore(defaults: defaults).targetFPSOverride, 0)

        // 历史脏数据（直接写进 defaults）读出来同样当 0
        defaults.set(144, forKey: StreamTuningStore.Keys.targetFPSOverride)
        XCTAssertEqual(StreamTuningStore(defaults: defaults).targetFPSOverride, 144)
        defaults.set(30, forKey: StreamTuningStore.Keys.targetFPSOverride)
        XCTAssertEqual(StreamTuningStore(defaults: defaults).targetFPSOverride, 0)
        defaults.set("120", forKey: StreamTuningStore.Keys.targetFPSOverride)
        XCTAssertEqual(StreamTuningStore(defaults: defaults).targetFPSOverride, 0)

        XCTAssertEqual(StreamTuningStore.allowedTargetFPSOverrides, [0, 60, 90, 120, 144])
        XCTAssertEqual(StreamTuningStore.normalizedTargetFPSOverride(60), 60)
        XCTAssertEqual(StreamTuningStore.normalizedTargetFPSOverride(90), 90)
        XCTAssertEqual(StreamTuningStore.normalizedTargetFPSOverride(-90), 0)
    }

    // MARK: - 广色域（Display P3）

    /// 真实 HEVC VPS/SPS/PPS（640×360，由 VideoToolbox 编一帧导出）：
    /// `CMVideoFormatDescriptionCreateFromHEVCParameterSets` 要解析 SPS 才能建出格式描述，
    /// 所以不能拿假字节凑数。
    private static let hevcParameterSetsFixture: [[UInt8]] = [
        [0x40, 0x01, 0x0C, 0x01, 0xFF, 0xFF, 0x01, 0x60, 0x00, 0x00, 0x03, 0x00, 0xB0,
         0x00, 0x00, 0x03, 0x00, 0x00, 0x03, 0x00, 0x3F, 0x15, 0xC0, 0x90],
        [0x42, 0x01, 0x01, 0x01, 0x60, 0x00, 0x00, 0x03, 0x00, 0xB0, 0x00, 0x00, 0x03,
         0x00, 0x00, 0x03, 0x00, 0x3F, 0xA0, 0x05, 0x02, 0x01, 0x71, 0xF2, 0xE2, 0x05,
         0x7B, 0x91, 0x65, 0x53, 0x70, 0x20, 0x20, 0x20, 0x08],
        [0x44, 0x01, 0xC0, 0x2C, 0xBD, 0x14, 0xD9]
    ]

    private func formatExtension(_ format: CMVideoFormatDescription, _ key: CFString) -> CFTypeRef? {
        CMFormatDescriptionGetExtension(format, extensionKey: key)
    }

    func testStreamTuningStoreWideGamutDefaultsFalseAndPersists() {
        let suiteName = "com.macrd.tuning.widegamut.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // 默认关 = 与历史行为（BT.709）一致
        XCTAssertFalse(StreamTuningStore(defaults: defaults).wideGamut)

        StreamTuningStore(defaults: defaults).wideGamut = true
        XCTAssertTrue(StreamTuningStore(defaults: defaults).wideGamut)

        StreamTuningStore(defaults: defaults).wideGamut = false
        XCTAssertFalse(StreamTuningStore(defaults: defaults).wideGamut)

        // 独立 key：打开广色域不能顺带改到别的开关
        StreamTuningStore(defaults: defaults).wideGamut = true
        let reloaded = StreamTuningStore(defaults: defaults)
        XCTAssertTrue(reloaded.wideGamut)
        XCTAssertFalse(reloaded.constantFPS)
        XCTAssertFalse(reloaded.uncoalescedMouse)
    }

    @MainActor
    func testAppStateWideGamutDefaultsFalseAndPersists() {
        let suiteName = "com.macrd.appstate.widegamut.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let displayController = VirtualDisplayController(
            store: DisplayPreferencesStore(defaults: defaults),
            displayManager: MockVirtualDisplayManager(),
            launchManager: MockLaunchAtLoginManager(),
            autoActivateIfConfigured: false
        )
        let app = AppState(
            virtualDisplay: displayController,
            tuningStore: StreamTuningStore(defaults: defaults),
            enableSideEffects: false
        )
        XCTAssertFalse(app.wideGamut)

        app.setWideGamut(true)
        XCTAssertTrue(app.wideGamut)
        XCTAssertTrue(StreamTuningStore(defaults: defaults).wideGamut)
        // 被控端未启动时 setWideGamut 只写偏好，不得触发任何采集/网络副作用
        XCTAssertEqual(app.mode, .idle)
    }

    func testVideoColorTagsMatchWideGamutSwitch() {
        // 关：三件套全是 BT.709，与改造前的硬编码完全一致
        let standard = VideoColorTags.resolved(wideGamut: false)
        XCTAssertTrue(CFEqual(standard.primaries, kCVImageBufferColorPrimaries_ITU_R_709_2))
        XCTAssertTrue(CFEqual(standard.transfer, kCVImageBufferTransferFunction_ITU_R_709_2))
        XCTAssertTrue(CFEqual(standard.matrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2))

        // 开：P3-D65 原色 + sRGB 传递函数 + **BT.709 矩阵**（矩阵与色域无关）
        let wide = VideoColorTags.resolved(wideGamut: true)
        XCTAssertTrue(CFEqual(wide.primaries, kCVImageBufferColorPrimaries_P3_D65))
        XCTAssertTrue(CFEqual(wide.transfer, kCVImageBufferTransferFunction_sRGB))
        XCTAssertTrue(CFEqual(wide.matrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2))
    }

    func testVideoFormatBuilderMakeFormatCarriesColorTags() throws {
        let standard = try XCTUnwrap(VideoFormatBuilder.makeFormat(
            parameterSets: Self.hevcParameterSetsFixture,
            wideGamut: false
        ))
        // 参数集本身合法（SPS 能被解析出 640×360）
        let dims = CMVideoFormatDescriptionGetDimensions(standard)
        XCTAssertEqual(dims.width, 640)
        XCTAssertEqual(dims.height, 360)

        // 默认关：extension 里必须是 BT.709 三件套（改造前这里是 nil，完全没有标签）
        let standardPrimaries = try XCTUnwrap(formatExtension(standard, kCMFormatDescriptionExtension_ColorPrimaries))
        XCTAssertTrue(CFEqual(standardPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2))
        let standardTransfer = try XCTUnwrap(formatExtension(standard, kCMFormatDescriptionExtension_TransferFunction))
        XCTAssertTrue(CFEqual(standardTransfer, kCVImageBufferTransferFunction_ITU_R_709_2))
        let standardMatrix = try XCTUnwrap(formatExtension(standard, kCMFormatDescriptionExtension_YCbCrMatrix))
        XCTAssertTrue(CFEqual(standardMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2))

        let wide = try XCTUnwrap(VideoFormatBuilder.makeFormat(
            parameterSets: Self.hevcParameterSetsFixture,
            wideGamut: true
        ))
        let widePrimaries = try XCTUnwrap(formatExtension(wide, kCMFormatDescriptionExtension_ColorPrimaries))
        XCTAssertTrue(CFEqual(widePrimaries, kCVImageBufferColorPrimaries_P3_D65))
        XCTAssertFalse(CFEqual(widePrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2))
        let wideTransfer = try XCTUnwrap(formatExtension(wide, kCMFormatDescriptionExtension_TransferFunction))
        XCTAssertTrue(CFEqual(wideTransfer, kCVImageBufferTransferFunction_sRGB))
        let wideMatrix = try XCTUnwrap(formatExtension(wide, kCMFormatDescriptionExtension_YCbCrMatrix))
        XCTAssertTrue(CFEqual(wideMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2))

        // 两个格式描述除了色彩标签之外，尺寸/码流类型必须一致（只是标签不同，不是换流）
        XCTAssertEqual(CMVideoFormatDescriptionGetDimensions(wide).width, dims.width)
        XCTAssertEqual(CMVideoFormatDescriptionGetDimensions(wide).height, dims.height)
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(wide), kCMVideoCodecType_HEVC)
    }

    func testVideoFormatBuilderMakeProResFormatCarriesColorTags() throws {
        let standard = try XCTUnwrap(VideoFormatBuilder.makeProResFormat(
            width: 3840,
            height: 2160,
            codecType: kCMVideoCodecType_AppleProRes422Proxy,
            wideGamut: false
        ))
        let standardPrimaries = try XCTUnwrap(formatExtension(standard, kCMFormatDescriptionExtension_ColorPrimaries))
        XCTAssertTrue(CFEqual(standardPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2))
        // 深度 extension 只属于 ProRes 4444，不能因为改色彩标签而串进来
        XCTAssertNil(formatExtension(standard, kCMFormatDescriptionExtension_Depth))

        let wide = try XCTUnwrap(VideoFormatBuilder.makeProResFormat(
            width: 3840,
            height: 2160,
            codecType: kCMVideoCodecType_AppleProRes4444,
            wideGamut: true
        ))
        let widePrimaries = try XCTUnwrap(formatExtension(wide, kCMFormatDescriptionExtension_ColorPrimaries))
        XCTAssertTrue(CFEqual(widePrimaries, kCVImageBufferColorPrimaries_P3_D65))
        let wideTransfer = try XCTUnwrap(formatExtension(wide, kCMFormatDescriptionExtension_TransferFunction))
        XCTAssertTrue(CFEqual(wideTransfer, kCVImageBufferTransferFunction_sRGB))
        let wideDepth = try XCTUnwrap(formatExtension(wide, kCMFormatDescriptionExtension_Depth) as? NSNumber)
        XCTAssertEqual(wideDepth.intValue, 24)
    }

    func testPacketHeaderWideGamutFlagRoundTrip() throws {
        // 包头长度不变：广色域只借用 flags 的 bit3
        XCTAssertEqual(PacketHeader.size, 28)
        XCTAssertEqual(PacketHeader.wideGamutFlag, 8)
        // 与既有 flag 位互不重叠
        XCTAssertEqual(PacketHeader.keyframeFlag & PacketHeader.wideGamutFlag, 0)
        XCTAssertEqual(PacketHeader.proResFlag & PacketHeader.wideGamutFlag, 0)
        XCTAssertEqual(PacketHeader.encryptedFlag & PacketHeader.wideGamutFlag, 0)

        var header = PacketHeader(type: PacketType.config.rawValue,
                                  flags: PacketHeader.proResFlag | PacketHeader.wideGamutFlag,
                                  frameID: 7,
                                  timestamp: 1_234_567,
                                  totalLength: 12)
        let encoded = header.encoded()
        XCTAssertEqual(encoded.count, PacketHeader.size)
        let decoded = try XCTUnwrap(PacketHeader.decode(encoded))
        XCTAssertEqual(decoded.flags, PacketHeader.proResFlag | PacketHeader.wideGamutFlag)
        XCTAssertNotEqual(decoded.flags & PacketHeader.wideGamutFlag, 0)
        XCTAssertNotEqual(decoded.flags & PacketHeader.proResFlag, 0)
        XCTAssertEqual(decoded.flags & PacketHeader.keyframeFlag, 0)
        XCTAssertEqual(decoded.type, PacketType.config.rawValue)
        XCTAssertEqual(decoded.frameID, 7)
        XCTAssertEqual(decoded.totalLength, 12)

        // 清掉 bit3 之后其它位原样（主控端解析 isProRes 时不会因为广色域而误判）
        header.flags &= ~PacketHeader.wideGamutFlag
        let reDecoded = try XCTUnwrap(PacketHeader.decode(header.encoded()))
        XCTAssertEqual(reDecoded.flags, PacketHeader.proResFlag)
        XCTAssertEqual(reDecoded.flags & PacketHeader.wideGamutFlag, 0)
    }

    // MARK: - 音频通道与抖动缓冲

    func testAudioFormatSpecRoundTripAndValidation() throws {
        let nonInterleavedFloat = AudioFormatSpec(
            sampleRate: 48_000,
            formatID: kAudioFormatLinearPCM,
            formatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            bytesPerPacket: 4,
            framesPerPacket: 1,
            bytesPerFrame: 4,
            channelsPerFrame: 2,
            bitsPerChannel: 32
        )
        XCTAssertTrue(nonInterleavedFloat.isValidPCM)
        XCTAssertTrue(nonInterleavedFloat.isNonInterleaved)
        XCTAssertEqual(nonInterleavedFloat.planeCount, 2)
        XCTAssertEqual(nonInterleavedFloat.expectedPayloadSize(sampleCount: 480), 480 * 4 * 2)
        XCTAssertNotNil(nonInterleavedFloat.makeAVAudioFormat())

        let encoded = nonInterleavedFloat.encoded()
        XCTAssertEqual(encoded.count, AudioFormatSpec.encodedSize)
        XCTAssertEqual(AudioFormatSpec.decode(encoded), nonInterleavedFloat)

        let interleavedInt16 = AudioFormatSpec(
            sampleRate: 48_000,
            formatID: kAudioFormatLinearPCM,
            formatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            bytesPerPacket: 4,
            framesPerPacket: 1,
            bytesPerFrame: 4,
            channelsPerFrame: 2,
            bitsPerChannel: 16
        )
        XCTAssertTrue(interleavedInt16.isValidPCM)
        XCTAssertFalse(interleavedInt16.isNonInterleaved)
        XCTAssertEqual(interleavedInt16.planeCount, 1)
        XCTAssertEqual(interleavedInt16.expectedPayloadSize(sampleCount: 480), 480 * 4)
        XCTAssertEqual(AudioFormatSpec.decode(interleavedInt16.encoded()), interleavedInt16)

        // 非 PCM 或非法参数必须被拒绝
        let invalidFormat = AudioFormatSpec(
            sampleRate: 48_000,
            formatID: kAudioFormatMPEG4AAC,
            formatFlags: 0,
            bytesPerPacket: 0,
            framesPerPacket: 1024,
            bytesPerFrame: 0,
            channelsPerFrame: 2,
            bitsPerChannel: 0
        )
        XCTAssertFalse(invalidFormat.isValidPCM)
        XCTAssertNil(AudioFormatSpec.decode(invalidFormat.encoded()))
        XCTAssertNil(AudioFormatSpec.decode(Data([1, 2, 3])))
    }

    func testAudioPacketHeaderAndEncryptedChannelRoundTrip() throws {
        let header = AudioPacketHeader(
            type: AudioPacketType.audio.rawValue,
            flags: AudioPacketHeader.encryptedFlag,
            frameID: 42,
            timestamp: 9_876_543,
            totalLength: 3864,
            sampleCount: 480
        )
        let rawHeader = header.encoded()
        XCTAssertEqual(rawHeader.count, AudioPacketHeader.size)
        XCTAssertEqual(AudioPacketHeader.decode(rawHeader), header)

        var badMagic = rawHeader
        badMagic[0] = 0x00
        XCTAssertNil(AudioPacketHeader.decode(badMagic))

        let sessionKey = Data((0..<32).map(UInt8.init))
        let hostCipher = SessionAESGCMCipher(sessionKey: sessionKey, channel: "AUDIO", isHost: true)
        let clientCipher = SessionAESGCMCipher(sessionKey: sessionKey, channel: "AUDIO", isHost: false)
        let payload = Data((0..<128).map { UInt8($0 & 0xFF) })
        let sealed = try XCTUnwrap(hostCipher.seal(payload, authenticating: rawHeader))
        XCTAssertEqual(clientCipher.open(sealed, authenticating: rawHeader), payload)
        // AAD 篡改必须校验失败
        var tamperedHeader = rawHeader
        tamperedHeader[8] ^= 0x01
        XCTAssertNil(clientCipher.open(sealed, authenticating: tamperedHeader))
    }

    func testControlMessageAudioPortRoundTripAndLegacyAbsence() throws {
        var hello = ControlMessage(type: Msg.hello)
        hello.host = "169.254.10.2"
        hello.udpPort = 59101
        hello.filePort = 59102
        hello.audioPort = Config.audioPort
        let data = try JSONEncoder().encode(hello)
        let decoded = try JSONDecoder().decode(ControlMessage.self, from: data)
        XCTAssertEqual(decoded.audioPort, 59103)

        let legacyJSON = #"{"type":"hello","host":"192.168.1.2","udpPort":59101}"#.data(using: .utf8)!
        let legacyDecoded = try JSONDecoder().decode(ControlMessage.self, from: legacyJSON)
        XCTAssertNil(legacyDecoded.audioPort)
    }

    func testAudioJitterRingBufferPrimingReadWrapAndOverflowDrop() throws {
        let format = AudioFormatSpec(
            sampleRate: 48_000,
            formatID: kAudioFormatLinearPCM,
            formatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            bytesPerPacket: 4,
            framesPerPacket: 1,
            bytesPerFrame: 4,
            channelsPerFrame: 2,
            bitsPerChannel: 32
        )
        let ring = AudioJitterRingBuffer(format: format, targetBufferMs: 20, maxBufferMs: 60)
        XCTAssertEqual(ring.targetFrames, 960)
        XCTAssertEqual(ring.maxFrames, 2880)

        func makeChunk(startSample: Int, count: Int) -> Data {
            var data = Data(capacity: count * 4 * 2)
            for plane in 0..<2 {
                for i in 0..<count {
                    var value = Float(startSample + i) + Float(plane) * 0.5
                    withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
                }
            }
            return data
        }

        func readFrames(_ count: Int) -> (silent: Bool, left: [Float], right: [Float]) {
            var left = [Float](repeating: -1, count: count)
            var right = [Float](repeating: -1, count: count)
            let ablSize = MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.size
            let raw = UnsafeMutableRawPointer.allocate(byteCount: ablSize, alignment: MemoryLayout<AudioBufferList>.alignment)
            defer { raw.deallocate() }
            let ablPtr = raw.assumingMemoryBound(to: AudioBufferList.self)
            ablPtr.pointee.mNumberBuffers = 2
            let silent: Bool = left.withUnsafeMutableBytes { lBuf in
                right.withUnsafeMutableBytes { rBuf in
                    let abl = UnsafeMutableAudioBufferListPointer(ablPtr)
                    abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(count * 4), mData: lBuf.baseAddress)
                    abl[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(count * 4), mData: rBuf.baseAddress)
                    return ring.read(into: ablPtr, frameCount: count)
                }
            }
            return (silent, left, right)
        }

        // 1. 小于 20ms（480 帧 = 10ms）：处于预缓冲，输出全 0 且返回 silent=true
        XCTAssertTrue(ring.enqueue(pcmData: makeChunk(startSample: 1, count: 480), sampleCount: 480))
        XCTAssertTrue(ring.stats().isPriming)
        let firstRead = readFrames(240)
        XCTAssertTrue(firstRead.silent)
        XCTAssertEqual(firstRead.left, [Float](repeating: 0, count: 240))

        // 2. 再入队 480 帧达到 960 帧（20ms）：解除 priming，按顺序读出且不丢失前面样本
        XCTAssertTrue(ring.enqueue(pcmData: makeChunk(startSample: 481, count: 480), sampleCount: 480))
        XCTAssertFalse(ring.stats().isPriming)
        let secondRead = readFrames(512)
        XCTAssertFalse(secondRead.silent)
        XCTAssertEqual(secondRead.left.first, 1.0)
        XCTAssertEqual(secondRead.right.first, 1.5)
        XCTAssertEqual(secondRead.left.last, 512.0)
        XCTAssertEqual(secondRead.right.last, 512.5)

        // 3. 读空余量（448 帧）并触发一次欠载（要 512 帧只剩 448 帧）→ 重新回到 priming
        let partial = readFrames(512)
        XCTAssertFalse(partial.silent)
        XCTAssertEqual(partial.left[0], 513.0)
        XCTAssertEqual(partial.left[447], 960.0)
        XCTAssertEqual(partial.left[448], 0.0)
        XCTAssertTrue(ring.stats().isPriming)
        XCTAssertEqual(ring.stats().underrunCount, 1)

        // 4. 超过 60ms（> 2880 帧）：一次性写入 3360 帧（70ms），应丢掉最旧帧把水位拉回 20ms（960 帧）
        XCTAssertTrue(ring.enqueue(pcmData: makeChunk(startSample: 1000, count: 3360), sampleCount: 3360))
        let statsAfterOverflow = ring.stats()
        XCTAssertEqual(statsAfterOverflow.droppedOldFrames, UInt64(3360 - 960))
        XCTAssertEqual(statsAfterOverflow.bufferedMs, 20.0, accuracy: 0.1)
        XCTAssertFalse(statsAfterOverflow.isPriming)
        let postOverflowRead = readFrames(4)
        XCTAssertFalse(postOverflowRead.silent)
        // 丢掉前 2400 帧，应从 1000 + 2400 = 3400 开始播放
        XCTAssertEqual(postOverflowRead.left, [3400.0, 3401.0, 3402.0, 3403.0])
    }

    func testAudioSampleExtractorHandlesNonInterleavedAndInterleavedCMSampleBuffers() throws {
        // Case A: Non-interleaved Float32 2ch（ScreenCaptureKit 默认输出形态）
        var floatASBD = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var floatFormatDesc: CMAudioFormatDescription?
        XCTAssertEqual(CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &floatASBD,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &floatFormatDesc
        ), noErr)
        let formatDesc = try XCTUnwrap(floatFormatDesc)

        let frameCount = 4
        var rawPlaneBytes = Data()
        for v: Float in [0.1, 0.2, 0.3, 0.4, -0.1, -0.2, -0.3, -0.4] {
            var val = v
            withUnsafeBytes(of: &val) { rawPlaneBytes.append(contentsOf: $0) }
        }
        var blockBuffer: CMBlockBuffer?
        let totalLen = rawPlaneBytes.count
        XCTAssertEqual(CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: totalLen,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: totalLen,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        ), noErr)
        let block = try XCTUnwrap(blockBuffer)
        rawPlaneBytes.withUnsafeBytes { raw in
            _ = CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: totalLen)
        }

        var sampleBuffer: CMSampleBuffer?
        XCTAssertEqual(CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: formatDesc,
            sampleCount: frameCount,
            presentationTimeStamp: CMTime(value: 0, timescale: 48_000),
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        ), noErr)
        let sb = try XCTUnwrap(sampleBuffer)

        let extracted = try XCTUnwrap(AudioSampleExtractor.extract(from: sb, timestampMicros: 555_666))
        XCTAssertEqual(extracted.sampleCount, frameCount)
        XCTAssertEqual(extracted.timestampMicros, 555_666)
        XCTAssertTrue(extracted.format.isNonInterleaved)
        XCTAssertEqual(extracted.format.planeCount, 2)
        XCTAssertEqual(extracted.pcmData, rawPlaneBytes)
    }

    @MainActor
    func testStreamTuningStoreAndAppStateAudioMutedDefaultsFalseAndPersists() {
        let suiteName = "com.macrd.tuning.audiomuted.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertFalse(StreamTuningStore(defaults: defaults).audioMuted)
        let displayController = VirtualDisplayController(
            store: DisplayPreferencesStore(defaults: defaults),
            displayManager: MockVirtualDisplayManager(),
            launchManager: MockLaunchAtLoginManager(),
            autoActivateIfConfigured: false
        )
        let app = AppState(
            virtualDisplay: displayController,
            tuningStore: StreamTuningStore(defaults: defaults),
            enableSideEffects: false
        )
        XCTAssertFalse(app.audioMuted)

        app.setAudioMuted(true)
        XCTAssertTrue(app.audioMuted)
        XCTAssertTrue(StreamTuningStore(defaults: defaults).audioMuted)

        app.setAudioMuted(false)
        XCTAssertFalse(app.audioMuted)
        XCTAssertFalse(StreamTuningStore(defaults: defaults).audioMuted)

        XCTAssertFalse(app.showStreamToolbar)
        XCTAssertFalse(StreamTuningStore(defaults: defaults).showStreamToolbar)
        app.setShowStreamToolbar(true)
        XCTAssertTrue(app.showStreamToolbar)
        XCTAssertTrue(StreamTuningStore(defaults: defaults).showStreamToolbar)
        app.setShowStreamToolbar(false)
        XCTAssertFalse(app.showStreamToolbar)
        XCTAssertFalse(StreamTuningStore(defaults: defaults).showStreamToolbar)

        XCTAssertTrue(app.muteHostAudio)
        XCTAssertTrue(StreamTuningStore(defaults: defaults).muteHostAudio)
        app.setMuteHostAudio(false)
        XCTAssertFalse(app.muteHostAudio)
        XCTAssertFalse(StreamTuningStore(defaults: defaults).muteHostAudio)
        app.setMuteHostAudio(true)
        XCTAssertTrue(app.muteHostAudio)
        XCTAssertTrue(StreamTuningStore(defaults: defaults).muteHostAudio)
    }

    func testHostOutputMuteGuardAcquiresAndRestoresMuteRespectingPreexistingState() {
        final class MockSystemAudioMuter: SystemAudioMuting, @unchecked Sendable {
            var deviceID: AudioObjectID? = 70
            var muteSupported = true
            var currentMuted: Bool = false
            var currentVolume: Float32 = 0.5
            var setMutedCalls: [(Bool, AudioObjectID)] = []
            var setVolumeCalls: [(Float32, AudioObjectID)] = []

            func defaultOutputDeviceID() -> AudioObjectID? { deviceID }
            func isMuted(deviceID: AudioObjectID) -> Bool? { muteSupported ? currentMuted : nil }
            func setMuted(_ muted: Bool, deviceID: AudioObjectID) -> Bool {
                guard muteSupported else { return false }
                currentMuted = muted
                setMutedCalls.append((muted, deviceID))
                return true
            }
            func volume(deviceID: AudioObjectID) -> Float32? { currentVolume }
            func setVolume(_ volume: Float32, deviceID: AudioObjectID) -> Bool {
                currentVolume = volume
                setVolumeCalls.append((volume, deviceID))
                return true
            }
        }

        // 1. 原本未静音 → acquire 静音，重复 acquire 幂等，release 恢复未静音
        let muter = MockSystemAudioMuter()
        let guard1 = HostOutputMuteGuard(muter: muter)
        guard1.acquireMute()
        guard1.acquireMute()
        XCTAssertTrue(muter.currentMuted)
        XCTAssertEqual(muter.setMutedCalls.count, 1)
        guard1.releaseMute()
        guard1.releaseMute()
        XCTAssertFalse(muter.currentMuted)
        XCTAssertEqual(muter.setMutedCalls.count, 2)

        // 2. 原本已静音 → 不接管，断开时也不会误打开声音
        muter.setMutedCalls.removeAll()
        muter.currentMuted = true
        let guard2 = HostOutputMuteGuard(muter: muter)
        guard2.acquireMute()
        XCTAssertTrue(muter.setMutedCalls.isEmpty)
        guard2.releaseMute()
        XCTAssertTrue(muter.currentMuted)
        XCTAssertTrue(muter.setMutedCalls.isEmpty)

        // 3. 设备不支持 mute 属性 → 退回主音量归零并在 release 时恢复原音量
        muter.muteSupported = false
        muter.currentVolume = 0.35
        let guard3 = HostOutputMuteGuard(muter: muter)
        guard3.acquireMute()
        XCTAssertEqual(muter.currentVolume, 0.0, accuracy: 0.0001)
        guard3.releaseMute()
        XCTAssertEqual(muter.currentVolume, 0.35, accuracy: 0.0001)
    }

    func testHostTransportLoopbackDetection() {
        XCTAssertTrue(HostTransport.isLoopbackHost("127.0.0.1"))
        XCTAssertTrue(HostTransport.isLoopbackHost("::1"))
        XCTAssertTrue(HostTransport.isLoopbackHost("::1%lo0"))
        XCTAssertTrue(HostTransport.isLoopbackHost("localhost"))
        XCTAssertFalse(HostTransport.isLoopbackHost("192.168.1.10"))
        XCTAssertFalse(HostTransport.isLoopbackHost("169.254.10.2"))
    }

    // MARK: - P1 虚拟屏 Display P3 原色与 P2 断流自愈

    func testVirtualDisplayDescriptorAppliesDisplayP3Primaries() throws {
        let descClass = try XCTUnwrap(NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type)
        let descriptor = descClass.init()
        VirtualDisplayManager.applyDisplayP3Primaries(to: descriptor)

        let red = try XCTUnwrap(descriptor.value(forKey: "redPrimary") as? NSValue).pointValue
        let green = try XCTUnwrap(descriptor.value(forKey: "greenPrimary") as? NSValue).pointValue
        let blue = try XCTUnwrap(descriptor.value(forKey: "bluePrimary") as? NSValue).pointValue
        let white = try XCTUnwrap(descriptor.value(forKey: "whitePoint") as? NSValue).pointValue

        XCTAssertEqual(red.x, 0.680, accuracy: 0.0001)
        XCTAssertEqual(red.y, 0.320, accuracy: 0.0001)
        XCTAssertEqual(green.x, 0.265, accuracy: 0.0001)
        XCTAssertEqual(green.y, 0.690, accuracy: 0.0001)
        XCTAssertEqual(blue.x, 0.150, accuracy: 0.0001)
        XCTAssertEqual(blue.y, 0.060, accuracy: 0.0001)
        XCTAssertEqual(white.x, 0.3127, accuracy: 0.0001)
        XCTAssertEqual(white.y, 0.3290, accuracy: 0.0001)
    }

    func testCaptureEncoderRecoverableStreamErrorClassification() {
        XCTAssertFalse(CaptureEncoder.isRecoverableStreamError(RDError.screenPermission))
        XCTAssertFalse(CaptureEncoder.isRecoverableStreamError(NSError(domain: SCStreamErrorDomain, code: -3801)))
        XCTAssertTrue(CaptureEncoder.isRecoverableStreamError(NSError(domain: SCStreamErrorDomain, code: -3802)))
        XCTAssertTrue(CaptureEncoder.isRecoverableStreamError(RDError.noDisplay))
        XCTAssertTrue(CaptureEncoder.isRecoverableStreamError(NSError(domain: "test", code: 1)))
    }

    func testHostSessionStreamRecoveryBackoff() {
        XCTAssertEqual(HostSession.maxStreamRecoveryAttempts, 5)
        XCTAssertNil(HostSession.streamRecoveryDelayNanoseconds(attempt: 0))
        XCTAssertNil(HostSession.streamRecoveryDelayNanoseconds(attempt: -1))
        XCTAssertEqual(HostSession.streamRecoveryDelayNanoseconds(attempt: 1), 500_000_000)
        XCTAssertEqual(HostSession.streamRecoveryDelayNanoseconds(attempt: 2), 1_000_000_000)
        XCTAssertEqual(HostSession.streamRecoveryDelayNanoseconds(attempt: 3), 2_000_000_000)
        XCTAssertEqual(HostSession.streamRecoveryDelayNanoseconds(attempt: 4), 4_000_000_000)
        XCTAssertEqual(HostSession.streamRecoveryDelayNanoseconds(attempt: 5), 8_000_000_000)
        XCTAssertNil(HostSession.streamRecoveryDelayNanoseconds(attempt: 6))
        XCTAssertNil(HostSession.streamRecoveryDelayNanoseconds(attempt: 1, maxAttempts: 0))
        XCTAssertEqual(HostSession.streamRecoveryDelayNanoseconds(attempt: 2, maxAttempts: 2), 1_000_000_000)
        XCTAssertNil(HostSession.streamRecoveryDelayNanoseconds(attempt: 3, maxAttempts: 2))
    }

    func testClientSessionReconnectBackoffAndDecision() {
        XCTAssertEqual(ClientSession.maxReconnectAttempts, 3)
        XCTAssertEqual(ClientSession.reconnectDelaySeconds(attempt: 1), 1.0)
        XCTAssertEqual(ClientSession.reconnectDelaySeconds(attempt: 2), 2.0)
        XCTAssertEqual(ClientSession.reconnectDelaySeconds(attempt: 3), 4.0)
        XCTAssertNil(ClientSession.reconnectDelaySeconds(attempt: 0))
        XCTAssertNil(ClientSession.reconnectDelaySeconds(attempt: -1))
        XCTAssertNil(ClientSession.reconnectDelaySeconds(attempt: 4))
        XCTAssertNil(ClientSession.reconnectDelaySeconds(attempt: 1, maxAttempts: 0))

        for attempt in 0..<3 {
            XCTAssertTrue(ClientSession.shouldAutoReconnect(
                userInitiatedDisconnect: false,
                fatalAuthFailure: false,
                hasReconnectTarget: true,
                attempt: attempt
            ))
        }
        XCTAssertFalse(ClientSession.shouldAutoReconnect(
            userInitiatedDisconnect: false,
            fatalAuthFailure: false,
            hasReconnectTarget: true,
            attempt: 3
        ))
        XCTAssertFalse(ClientSession.shouldAutoReconnect(
            userInitiatedDisconnect: false,
            fatalAuthFailure: false,
            hasReconnectTarget: true,
            attempt: -1
        ))
        XCTAssertFalse(ClientSession.shouldAutoReconnect(
            userInitiatedDisconnect: true,
            fatalAuthFailure: false,
            hasReconnectTarget: true,
            attempt: 0
        ))
        XCTAssertFalse(ClientSession.shouldAutoReconnect(
            userInitiatedDisconnect: false,
            fatalAuthFailure: true,
            hasReconnectTarget: true,
            attempt: 0
        ))
        XCTAssertFalse(ClientSession.shouldAutoReconnect(
            userInitiatedDisconnect: false,
            fatalAuthFailure: false,
            hasReconnectTarget: false,
            attempt: 0
        ))
        XCTAssertFalse(ClientSession.shouldAutoReconnect(
            userInitiatedDisconnect: false,
            fatalAuthFailure: false,
            hasReconnectTarget: true,
            attempt: 0,
            maxAttempts: 0
        ))
    }

    // MARK: - P3 码率单位 / 5K-8K 原生尺寸

    func testDataRateLimitBytesConvertsBitsToBytesAccurately() {
        XCTAssertEqual(
            CaptureEncoder.dataRateLimitBytes(bitrateBps: 100_000_000, burstMultiplier: 1.0, windowSeconds: 1.0),
            12_500_000
        )
        XCTAssertEqual(
            CaptureEncoder.dataRateLimitBytes(bitrateBps: 100_000_000, burstMultiplier: 1.0, windowSeconds: 0.5),
            6_250_000
        )
        XCTAssertEqual(
            CaptureEncoder.dataRateLimitBytes(bitrateBps: 100_000_000, burstMultiplier: 4.0, windowSeconds: 0.5),
            25_000_000
        )
        XCTAssertEqual(CaptureEncoder.dataRateLimitBytes(bitrateBps: 0, burstMultiplier: 4.0, windowSeconds: 0.5), 0)
        XCTAssertEqual(CaptureEncoder.dataRateLimitBytes(bitrateBps: 100_000_000, burstMultiplier: -1, windowSeconds: 0.5), 0)
    }

    func testCaptureProfileNativeSupports5K6KAndEvenRounding() {
        XCTAssertEqual(CaptureProfile.native.maxWidth, 7680)
        XCTAssertEqual(Config.maxBitrate, 320_000_000)

        let fiveK = CaptureEncoder.captureDimensions(rawWidth: 5120, rawHeight: 2880, maxWidth: CaptureProfile.native.maxWidth)
        XCTAssertEqual(fiveK.width, 5120)
        XCTAssertEqual(fiveK.height, 2880)

        let sixK = CaptureEncoder.captureDimensions(rawWidth: 6016, rawHeight: 3384, maxWidth: CaptureProfile.native.maxWidth)
        XCTAssertEqual(sixK.width, 6016)
        XCTAssertEqual(sixK.height, 3384)

        let downscaled = CaptureEncoder.captureDimensions(rawWidth: 5120, rawHeight: 2880, maxWidth: CaptureProfile.qhd.maxWidth)
        XCTAssertEqual(downscaled.width, 2560)
        XCTAssertEqual(downscaled.height, 1440)

        let odd = CaptureEncoder.captureDimensions(rawWidth: 1921, rawHeight: 1081, maxWidth: CaptureProfile.native.maxWidth)
        XCTAssertEqual(odd.width, 1920)
        XCTAssertEqual(odd.height, 1080)
    }

    // MARK: - 资源指标采样 / 加密零拷贝 / 池约束

    func testProcessResourceSamplerCalculationsAndGuards() {
        XCTAssertEqual(
            ProcessResourceSampler.cpuPercent(previousCPUTimeSeconds: 1.0, currentCPUTimeSeconds: 2.5, elapsedSeconds: 1.0),
            150.0,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            ProcessResourceSampler.cpuPercent(previousCPUTimeSeconds: 2.0, currentCPUTimeSeconds: 2.0, elapsedSeconds: 0.5),
            0,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            ProcessResourceSampler.cpuPercent(previousCPUTimeSeconds: 2.0, currentCPUTimeSeconds: 1.5, elapsedSeconds: 1.0),
            0
        )
        XCTAssertEqual(
            ProcessResourceSampler.cpuPercent(previousCPUTimeSeconds: 1.0, currentCPUTimeSeconds: 2.0, elapsedSeconds: 0),
            0
        )
        XCTAssertEqual(
            ProcessResourceSampler.cpuPercent(previousCPUTimeSeconds: .nan, currentCPUTimeSeconds: 2.0, elapsedSeconds: 1.0),
            0
        )
        XCTAssertEqual(ProcessResourceSampler.bytesToMiB(128 * 1024 * 1024), 128.0, accuracy: 0.0001)

        let sampler = ProcessResourceSampler()
        let first = sampler.sample()
        XCTAssertEqual(first.cpuPercent, 0)
        XCTAssertGreaterThan(first.memoryMB, 0)
        let second = sampler.sample()
        XCTAssertTrue(second.cpuPercent.isFinite && second.cpuPercent >= 0)
        XCTAssertGreaterThan(second.memoryMB, 0)
    }

    func testHostStatsResourceFieldsRoundTripAndLegacyCompatibility() throws {
        var msg = ControlMessage(type: Msg.hostStats)
        msg.pendingFrames = 1
        msg.inFlightFrames = 2
        msg.backpressureDrops = 5
        msg.captureFPS = 60.0
        msg.hostCPUPercent = 42.5
        msg.hostMemoryMB = 256.75

        let framed = try XCTUnwrap(ControlMessageCodec.frame(msg))
        let framer = MessageFramer()
        let frames = framer.append(framed)
        XCTAssertEqual(frames.count, 1)
        let decoded = try JSONDecoder().decode(ControlMessage.self, from: try XCTUnwrap(frames.first))
        XCTAssertEqual(decoded.hostCPUPercent ?? -1, 42.5, accuracy: 0.0001)
        XCTAssertEqual(decoded.hostMemoryMB ?? -1, 256.75, accuracy: 0.0001)

        let legacy = Data(#"{"type":"hostStats"}"#.utf8)
        let legacyDecoded = try JSONDecoder().decode(ControlMessage.self, from: legacy)
        XCTAssertNil(legacyDecoded.hostCPUPercent)
        XCTAssertNil(legacyDecoded.hostMemoryMB)

        let defaults = StreamStats()
        XCTAssertEqual(defaults.hostCPUPercent, 0)
        XCTAssertEqual(defaults.hostMemoryMB, 0)
        XCTAssertEqual(defaults.clientCPUPercent, 0)
        XCTAssertEqual(defaults.clientMemoryMB, 0)
    }

    func testPixelBufferPoolMinCountMatchesInFlightBudget() {
        XCTAssertGreaterThanOrEqual(CaptureEncoder.pixelBufferPoolMinCount, CaptureEncoder.maxInFlightFrames + 1)
    }

    func testSessionAESGCMCipherSealRawBufferAndOpenSlicedData() throws {
        let sessionKey = AuthCrypto.randomBytes(32)
        let hostCipher = SessionAESGCMCipher(sessionKey: sessionKey, channel: "VIDEO", isHost: true)
        let clientCipher = SessionAESGCMCipher(sessionKey: sessionKey, channel: "VIDEO", isHost: false)

        let aad = Data("hdr-28-bytes-012345678901234".utf8)
        let payloadBytes = Array("raw-buffer-zero-copy-hevc-frame".utf8)
        let sealed = try XCTUnwrap(payloadBytes.withUnsafeBytes { raw in
            hostCipher.seal(raw, authenticating: aad)
        })

        // 构造带非零 startIndex 的 Data 切片，验证 open 的下标切片不越界也不拷贝出错
        var prefixed = Data([0xAA, 0xBB, 0xCC, 0xDD])
        prefixed.append(sealed)
        let sliced = prefixed.dropFirst(4)
        XCTAssertEqual(sliced.startIndex, 4)

        let opened = try XCTUnwrap(clientCipher.open(sliced, authenticating: aad))
        XCTAssertEqual(Array(opened), payloadBytes)
        XCTAssertNil(clientCipher.open(sliced, authenticating: aad))
    }

    @MainActor
    func testStreamStatsUpdatesDoNotTriggerAppStateObjectWillChange() {
        let suiteName = "com.macrd.statsmodel.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let displayController = VirtualDisplayController(
            store: DisplayPreferencesStore(defaults: defaults),
            displayManager: MockVirtualDisplayManager(),
            launchManager: MockLaunchAtLoginManager(),
            autoActivateIfConfigured: false
        )
        let app = AppState(
            virtualDisplay: displayController,
            tuningStore: StreamTuningStore(defaults: defaults),
            enableSideEffects: false
        )

        var appChangedCount = 0
        var statsChangedCount = 0
        let appSub = app.objectWillChange.sink { _ in appChangedCount += 1 }
        let statsSub = app.statsModel.objectWillChange.sink { _ in statsChangedCount += 1 }
        defer {
            appSub.cancel()
            statsSub.cancel()
        }

        var nextStats = StreamStats()
        nextStats.fps = 60
        nextStats.clientCPUPercent = 12
        nextStats.clientMemoryMB = 180
        app.stats = nextStats

        XCTAssertEqual(statsChangedCount, 1)
        XCTAssertEqual(appChangedCount, 0)
        XCTAssertEqual(app.stats.fps, 60)

        // 相同热键状态重复通知不应触发 AppState 重绘
        app.handleHotkeyTapStatusChanged(active: app.hotkeyTapActive, trusted: app.clientAccessibilityTrusted)
        XCTAssertEqual(appChangedCount, 0)
    }

    // MARK: - 角色设置权限 / 后台暂停 / 鼠标合批

    func testMenuSettingAuthorityByRole() {
        XCTAssertTrue(AppState.canEditHostOnlyMenuSettings(mode: .idle))
        XCTAssertTrue(AppState.canEditClientOnlyMenuSettings(mode: .idle))

        // 被控端模式下，主控端控制项置灰，仅被控端项可改
        XCTAssertTrue(AppState.canEditHostOnlyMenuSettings(mode: .host))
        XCTAssertFalse(AppState.canEditClientOnlyMenuSettings(mode: .host))

        // 主控端模式下，被控端本机项（如虚拟屏、被控端静音、配对码）置灰
        XCTAssertFalse(AppState.canEditHostOnlyMenuSettings(mode: .client))
        XCTAssertTrue(AppState.canEditClientOnlyMenuSettings(mode: .client))
    }

    @MainActor
    func testViewportVisibilityAndHostPauseDecisions() {
        XCTAssertTrue(RemoteCanvasView.isViewportVisible(
            hasWindow: true,
            isMiniaturized: false,
            isAppHidden: false,
            isOcclusionVisible: true
        ))
        XCTAssertFalse(RemoteCanvasView.isViewportVisible(
            hasWindow: false,
            isMiniaturized: false,
            isAppHidden: false,
            isOcclusionVisible: true
        ))
        XCTAssertFalse(RemoteCanvasView.isViewportVisible(
            hasWindow: true,
            isMiniaturized: true,
            isAppHidden: false,
            isOcclusionVisible: true
        ))
        XCTAssertFalse(RemoteCanvasView.isViewportVisible(
            hasWindow: true,
            isMiniaturized: false,
            isAppHidden: true,
            isOcclusionVisible: true
        ))
        XCTAssertFalse(RemoteCanvasView.isViewportVisible(
            hasWindow: true,
            isMiniaturized: false,
            isAppHidden: false,
            isOcclusionVisible: false
        ))

        XCTAssertFalse(HostTransport.areAllClientsPaused([]))
        XCTAssertFalse(HostTransport.areAllClientsPaused([false]))
        XCTAssertFalse(HostTransport.areAllClientsPaused([true, false]))
        XCTAssertTrue(HostTransport.areAllClientsPaused([true]))
        XCTAssertTrue(HostTransport.areAllClientsPaused([true, true]))

        XCTAssertFalse(HostSession.shouldRunCapture(encoderDesired: false, allClientsPaused: false))
        XCTAssertFalse(HostSession.shouldRunCapture(encoderDesired: false, allClientsPaused: true))
        XCTAssertFalse(HostSession.shouldRunCapture(encoderDesired: true, allClientsPaused: true))
        XCTAssertTrue(HostSession.shouldRunCapture(encoderDesired: true, allClientsPaused: false))
    }

    func testStreamPausedControlMessageRoundTripAndLegacyCompat() throws {
        var msg = ControlMessage(type: Msg.streamTuning)
        msg.streamPaused = true
        let framed = try XCTUnwrap(ControlMessageCodec.frame(msg))
        let framer = MessageFramer()
        let frames = framer.append(framed)
        let decoded = try JSONDecoder().decode(ControlMessage.self, from: try XCTUnwrap(frames.first))
        XCTAssertEqual(decoded.streamPaused, true)

        let legacy = Data(#"{"type":"streamTuning","constantFPS":true}"#.utf8)
        let legacyDecoded = try JSONDecoder().decode(ControlMessage.self, from: legacy)
        XCTAssertEqual(legacyDecoded.constantFPS, true)
        XCTAssertNil(legacyDecoded.streamPaused)
    }

    func testMouseMoveCoalescerMergesBurstAndFlushesBeforeNonMove() {
        var coalescer = MouseMoveCoalescer()
        let interval: UInt64 = 4_000_000

        var m1 = ControlMessage(type: Msg.mouse)
        m1.x = 0.1
        m1.y = 0.2
        XCTAssertEqual(coalescer.enqueueMove(m1, nowNanos: 1_000_000, minIntervalNanos: interval), .sendNow)

        // 1ms 后再次移动：应合并并安排在 3ms 后刷出
        var m2 = ControlMessage(type: Msg.mouse)
        m2.x = 0.3
        m2.y = 0.4
        XCTAssertEqual(
            coalescer.enqueueMove(m2, nowNanos: 2_000_000, minIntervalNanos: interval),
            .scheduleFlush(afterNanos: 3_000_000)
        )

        // 又过 1ms 移动：覆盖为最新坐标 m3，不重复调度定时器
        var m3 = ControlMessage(type: Msg.mouse)
        m3.x = 0.5
        m3.y = 0.6
        XCTAssertEqual(coalescer.enqueueMove(m3, nowNanos: 3_000_000, minIntervalNanos: interval), .coalesced)

        // 点击到来前必须先把最新坐标 m3 刷出，且清除定时器状态
        let flushedForClick = coalescer.takePendingBeforeNonMove(nowNanos: 3_500_000)
        XCTAssertEqual(flushedForClick?.x, 0.5)
        XCTAssertEqual(flushedForClick?.y, 0.6)
        XCTAssertNil(coalescer.takeScheduledFlush(nowNanos: 5_000_000))

        // 超过间隔后的下一帧直接发送
        var m4 = ControlMessage(type: Msg.mouse)
        m4.x = 0.7
        m4.y = 0.8
        XCTAssertEqual(coalescer.enqueueMove(m4, nowNanos: 8_000_000, minIntervalNanos: interval), .sendNow)
    }

    func testPostLoginReconnectDelaysCapAtTwoSecondsUpToEightAttempts() {
        XCTAssertEqual(
            ClientSession.reconnectDelaySeconds(attempt: 1, maxAttempts: ClientSession.postLoginMaxReconnectAttempts, postLoginHandoff: true),
            1.0
        )
        XCTAssertEqual(
            ClientSession.reconnectDelaySeconds(attempt: 2, maxAttempts: ClientSession.postLoginMaxReconnectAttempts, postLoginHandoff: true),
            2.0
        )
        XCTAssertEqual(
            ClientSession.reconnectDelaySeconds(attempt: 8, maxAttempts: ClientSession.postLoginMaxReconnectAttempts, postLoginHandoff: true),
            2.0
        )
        XCTAssertNil(
            ClientSession.reconnectDelaySeconds(attempt: 9, maxAttempts: ClientSession.postLoginMaxReconnectAttempts, postLoginHandoff: true)
        )
    }

    @MainActor
    func testWindowsCredentialSaveAutoLoginAndClearLifecycle() {
        let suiteName = "com.macrd.wincred.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let credStore = InMemoryWindowsCredentialStore()
        let vdc = VirtualDisplayController(
            store: DisplayPreferencesStore(defaults: defaults),
            displayManager: MockVirtualDisplayManager(),
            launchManager: MockLaunchAtLoginManager(),
            autoActivateIfConfigured: false
        )
        let app = AppState(
            virtualDisplay: vdc,
            tuningStore: StreamTuningStore(defaults: defaults),
            windowsCredentialStore: credStore,
            securityPreferences: SecurityPreferencesStore(defaults: defaults),
            enableSideEffects: false
        )

        // 1. 首次遇到 Windows 登录界面：无已存凭据，不自动触发
        app.handleSecureDesktopState(true, peerKey: "win-peer-1")
        XCTAssertTrue(app.clientLoginRequired)
        XCTAssertNil(app.clientSavedLogin)
        XCTAssertFalse(app.clientLoginInFlight)

        // 2. 提交登录并开启保存 + 自动登录；失败时不覆盖钥匙串
        app.submitClientLogin(user: "lihu", password: "wrong", domain: "", remember: true, autoLogin: true)
        XCTAssertTrue(app.clientLoginInFlight)
        app.handleClientLoginResult(ok: false, error: "密码不正确")
        XCTAssertFalse(app.clientLoginInFlight)
        XCTAssertEqual(app.clientLoginError, "密码不正确")
        XCTAssertNil(credStore.load(for: "win-peer-1"))

        // 3. 正确密码登录成功：凭据落盘保存且关闭登录弹窗
        app.submitClientLogin(user: "lihu", password: "correct", domain: "", remember: true, autoLogin: true)
        app.handleClientLoginResult(ok: true, error: nil)
        XCTAssertFalse(app.clientLoginRequired)
        XCTAssertEqual(
            credStore.load(for: "win-peer-1"),
            SavedWindowsCredential(user: "lihu", password: "correct", domain: "", autoLogin: true)
        )

        // 4. 下次再遇到安全桌面：自动加载并触发一次自动登录
        app.handleSecureDesktopState(false)
        app.handleSecureDesktopState(true, peerKey: "win-peer-1")
        XCTAssertTrue(app.clientLoginInFlight)
        XCTAssertEqual(app.clientSavedLogin?.user, "lihu")

        // 5. 自动登录若失败，不再循环重试；用户可清除已存凭据
        app.handleClientLoginResult(ok: false, error: "密码已修改")
        XCTAssertFalse(app.clientLoginInFlight)
        app.handleSecureDesktopState(true, peerKey: "win-peer-1")
        XCTAssertFalse(app.clientLoginInFlight)

        app.clearSavedClientLogin()
        XCTAssertNil(credStore.load(for: "win-peer-1"))
        XCTAssertNil(app.clientSavedLogin)
    }

    // MARK: - M1-b 首次运行标记（OnboardingStateStore）

    func testOnboardingStateStoreKeysAndPersistence() {
        let suiteName = "com.macrd.onboarding.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(OnboardingStateStore.Keys.hasCompletedFirstRun, "MRDOnboarding.hasCompletedFirstRun")
        XCTAssertEqual(OnboardingStateStore.Keys.permissionCardCollapsed, "MRDOnboarding.permissionCardCollapsed")

        let store = OnboardingStateStore(defaults: defaults)
        XCTAssertTrue(store.isFirstRun)
        XCTAssertFalse(store.hasCompletedFirstRun)
        XCTAssertFalse(store.permissionCardCollapsed)

        store.markFirstRunCompleted()
        store.permissionCardCollapsed = true
        XCTAssertFalse(store.isFirstRun)
        XCTAssertTrue(store.hasCompletedFirstRun)

        // 新实例从同一 UserDefaults 读回持久化状态
        let reloaded = OnboardingStateStore(defaults: defaults)
        XCTAssertFalse(reloaded.isFirstRun)
        XCTAssertTrue(reloaded.hasCompletedFirstRun)
        XCTAssertTrue(reloaded.permissionCardCollapsed)

        // isFirstRun 反向写入同步 hasCompletedFirstRun
        reloaded.isFirstRun = true
        XCTAssertFalse(defaults.bool(forKey: OnboardingStateStore.Keys.hasCompletedFirstRun))
        XCTAssertTrue(OnboardingStateStore(defaults: defaults).isFirstRun)
    }

    func testOnboardingStateStoreShouldPersistDefaultsOnlyOutsideXCTest() {
        XCTAssertFalse(OnboardingStateStore.shouldPersistDefaults(env: ["XCTestConfigurationFilePath": "/tmp/x.xctestconfiguration"]))
        XCTAssertTrue(OnboardingStateStore.shouldPersistDefaults(env: [:]))
        XCTAssertTrue(OnboardingStateStore.shouldPersistDefaults(env: ["MRD_MODE": "host"]))
    }

    func testOnboardingStateStoreIsLazyUnderTestHost() {
        // 测试进程内一定带着 XCTestConfigurationFilePath：默认构造必须退化为内存存储，不碰标准域
        let standard = UserDefaults.standard
        let beforeCompleted = standard.object(forKey: OnboardingStateStore.Keys.hasCompletedFirstRun)
        let beforeCollapsed = standard.object(forKey: OnboardingStateStore.Keys.permissionCardCollapsed)

        let store = OnboardingStateStore()
        store.markFirstRunCompleted()
        store.permissionCardCollapsed = true
        XCTAssertFalse(store.isFirstRun)
        XCTAssertTrue(store.permissionCardCollapsed)

        XCTAssertEqual(standard.object(forKey: OnboardingStateStore.Keys.hasCompletedFirstRun) as? Bool, beforeCompleted as? Bool)
        XCTAssertEqual(standard.object(forKey: OnboardingStateStore.Keys.permissionCardCollapsed) as? Bool, beforeCollapsed as? Bool)

        // 内存存储每次新建都是全新状态
        let another = OnboardingStateStore()
        XCTAssertTrue(another.isFirstRun)
        XCTAssertFalse(another.permissionCardCollapsed)
    }

    @MainActor
    func testAppStateOnboardingStateRoundTripsThroughStore() {
        let suiteName = "com.macrd.onboarding.appstate.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        func makeApp(_ store: OnboardingStateStore) -> AppState {
            let vdc = VirtualDisplayController(
                store: DisplayPreferencesStore(defaults: defaults),
                displayManager: MockVirtualDisplayManager(),
                launchManager: MockLaunchAtLoginManager(),
                autoActivateIfConfigured: false
            )
            return AppState(
                virtualDisplay: vdc,
                tuningStore: StreamTuningStore(defaults: defaults),
                identityStore: InMemoryDeviceIdentityStore(),
                trustedPeerStore: InMemoryTrustedPeerStore(),
                pairingCodeStore: InMemoryPairingCodeStore(),
                windowsCredentialStore: InMemoryWindowsCredentialStore(),
                securityPreferences: SecurityPreferencesStore(defaults: defaults),
                onboardingStore: store,
                enableSideEffects: false
            )
        }

        let app = makeApp(OnboardingStateStore(defaults: defaults))
        XCTAssertTrue(app.isFirstRun)
        XCTAssertFalse(app.permissionCardCollapsed)

        app.permissionCardCollapsed = true
        app.markFirstRunCompleted()
        XCTAssertFalse(app.isFirstRun)
        XCTAssertTrue(defaults.bool(forKey: OnboardingStateStore.Keys.hasCompletedFirstRun))
        XCTAssertTrue(defaults.bool(forKey: OnboardingStateStore.Keys.permissionCardCollapsed))

        // 重启：同一 suite 新 AppState 读回折叠与首次运行状态
        let relaunched = makeApp(OnboardingStateStore(defaults: defaults))
        XCTAssertFalse(relaunched.isFirstRun)
        XCTAssertTrue(relaunched.permissionCardCollapsed)
    }
}
