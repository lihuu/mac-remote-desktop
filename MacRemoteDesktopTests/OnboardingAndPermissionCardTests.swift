import XCTest
import CoreGraphics
@testable import Hatch

private final class StubPermissionChecker: PermissionChecking {
    var screen = false
    var ax = false
    var screenRequestCalls = 0
    var accessibilityRequestCalls = 0
    var accessibilityRequestResult = false
    var openedPanes: [PermissionSettingsPane] = []

    func screenRecordingGranted() -> Bool { screen }
    func accessibilityTrusted() -> Bool { ax }
    func requestScreenRecording() { screenRequestCalls += 1 }
    @discardableResult
    func requestAccessibility() -> Bool {
        accessibilityRequestCalls += 1
        return accessibilityRequestResult
    }
    func openSettings(_ pane: PermissionSettingsPane) { openedPanes.append(pane) }
}

private final class StubDisplayManager: VirtualDisplayManaging {
    var isActive: Bool = false
    var displayID: CGDirectDisplayID = 0
    var currentWidth: Int = 0
    var currentHeight: Int = 0
    var currentRefreshRate: Double = 0
    var currentHiDPI: Bool = true
    func ensureDisplay(width: Int, height: Int, refreshRate: Double, hiDPI: Bool) -> CGDirectDisplayID? { nil }
    func updateMode(width: Int, height: Int, refreshRate: Double, hiDPI: Bool) -> Bool { false }
    func teardown() {}
}

private final class StubLaunchManager: LaunchAtLoginManaging {
    var status: LaunchAtLoginStatus = .disabled
    func setEnabled(_ enabled: Bool) throws { status = enabled ? .enabled : .disabled }
}

final class OnboardingAndPermissionCardTests: XCTestCase {
    private func makeSuite() -> (UserDefaults, String) {
        let suiteName = "com.macrd.remotedesktop.tests.onboarding.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (defaults, suiteName)
    }

    @MainActor
    private func makeApp(
        defaults: UserDefaults,
        checker: PermissionChecking,
        store: OnboardingStateStore? = nil
    ) -> AppState {
        let controller = VirtualDisplayController(
            store: DisplayPreferencesStore(defaults: defaults),
            displayManager: StubDisplayManager(),
            launchManager: StubLaunchManager(),
            autoActivateIfConfigured: false
        )
        return AppState(
            virtualDisplay: controller,
            tuningStore: StreamTuningStore(defaults: defaults),
            onboardingStore: store ?? OnboardingStateStore(defaults: defaults),
            permissionChecker: checker,
            enableSideEffects: false
        )
    }

    // MARK: M1-b 权限卡片新增的持久化字段

    func testOnboardingExplicitCollapsedAndPromptFlag() {
        let (defaults, suite) = makeSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = OnboardingStateStore(defaults: defaults)

        // 未写入时没有「显式选择」，AppState 才能据此在两项都授权时自动折叠一次
        XCTAssertNil(store.permissionCardCollapsedExplicit)
        XCTAssertFalse(store.screenRecordingPromptRequested)

        store.permissionCardCollapsed = false
        store.screenRecordingPromptRequested = true
        let reloaded = OnboardingStateStore(defaults: defaults)
        XCTAssertEqual(reloaded.permissionCardCollapsedExplicit, false)
        XCTAssertTrue(reloaded.screenRecordingPromptRequested)
    }

    func testOnboardingForceInMemoryDoesNotTouchDefaults() {
        let (defaults, suite) = makeSuite()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = OnboardingStateStore(forceInMemory: true)
        store.permissionCardCollapsed = true
        store.screenRecordingPromptRequested = true

        XCTAssertEqual(store.permissionCardCollapsedExplicit, true)
        XCTAssertTrue(store.screenRecordingPromptRequested)
        XCTAssertNil(defaults.object(forKey: OnboardingStateStore.Keys.permissionCardCollapsed))
        XCTAssertNil(defaults.object(forKey: OnboardingStateStore.Keys.screenRecordingPromptRequested))
    }

    // MARK: M1-a 权限卡片

    func testPermissionCardLayoutResolve() {
        XCTAssertEqual(PermissionCardLayout.resolve(isReady: false, userCollapsed: false), .expanded)
        XCTAssertEqual(PermissionCardLayout.resolve(isReady: false, userCollapsed: true), .expanded)
        XCTAssertEqual(PermissionCardLayout.resolve(isReady: true, userCollapsed: false), .expanded)
        XCTAssertEqual(PermissionCardLayout.resolve(isReady: true, userCollapsed: true), .collapsed)
    }

    @MainActor
    func testPermissionCardStateComesFromInjectedCheckerNotClientAccessibilityFlag() {
        let (defaults, suite) = makeSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let checker = StubPermissionChecker()
        let app = makeApp(defaults: defaults, checker: checker)

        // clientAccessibilityTrusted 初值是 true，卡片不能复用这个值
        XCTAssertTrue(app.clientAccessibilityTrusted)
        XCTAssertFalse(app.accessibilityGranted)
        XCTAssertFalse(app.screenRecordingGranted)
        XCTAssertFalse(app.permissionsReady)
        XCTAssertEqual(app.permissionCardLayout, .expanded)
    }

    @MainActor
    func testPermissionCardRefreshesOnActivationAndCollapsesWhenBothGranted() {
        let (defaults, suite) = makeSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let checker = StubPermissionChecker()
        let app = makeApp(defaults: defaults, checker: checker)

        checker.screen = true
        app.refreshPermissions()
        XCTAssertTrue(app.screenRecordingGranted)
        XCTAssertFalse(app.accessibilityGranted)
        XCTAssertEqual(app.permissionCardLayout, .expanded)

        checker.ax = true
        app.refreshPermissions()
        XCTAssertTrue(app.permissionsReady)
        XCTAssertTrue(app.permissionCardCollapsed)
        XCTAssertEqual(app.permissionCardLayout, .collapsed)
        XCTAssertEqual(OnboardingStateStore(defaults: defaults).permissionCardCollapsedExplicit, true)
    }

    @MainActor
    func testAlreadyAuthorizedLaunchStartsCollapsedAndPersists() {
        let (defaults, suite) = makeSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let checker = StubPermissionChecker()
        checker.screen = true
        checker.ax = true

        let app = makeApp(defaults: defaults, checker: checker)
        XCTAssertEqual(app.permissionCardLayout, .collapsed)
        XCTAssertEqual(OnboardingStateStore(defaults: defaults).permissionCardCollapsedExplicit, true)
    }

    @MainActor
    func testUserExpandIsHonoredAcrossLaunches() {
        let (defaults, suite) = makeSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let checker = StubPermissionChecker()
        checker.screen = true
        checker.ax = true

        let first = makeApp(defaults: defaults, checker: checker)
        XCTAssertEqual(first.permissionCardLayout, .collapsed)
        first.setPermissionCardCollapsed(false)
        XCTAssertEqual(first.permissionCardLayout, .expanded)
        XCTAssertEqual(OnboardingStateStore(defaults: defaults).permissionCardCollapsedExplicit, false)

        // 下次启动：用户明确展开过 → 保持展开
        let second = makeApp(defaults: defaults, checker: checker)
        XCTAssertEqual(second.permissionCardLayout, .expanded)
    }

    @MainActor
    func testRevokedPermissionReopensCardUntilRegranted() {
        let (defaults, suite) = makeSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let checker = StubPermissionChecker()
        checker.screen = true
        checker.ax = true
        let app = makeApp(defaults: defaults, checker: checker)
        XCTAssertEqual(app.permissionCardLayout, .collapsed)

        checker.ax = false
        app.refreshPermissions()
        XCTAssertFalse(app.accessibilityGranted)
        XCTAssertEqual(app.permissionCardLayout, .expanded)

        checker.ax = true
        app.refreshPermissions()
        XCTAssertEqual(app.permissionCardLayout, .collapsed)
    }

    @MainActor
    func testRequestScreenRecordingPromptsOnceThenOpensSettings() {
        let (defaults, suite) = makeSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let checker = StubPermissionChecker()
        let app = makeApp(defaults: defaults, checker: checker)

        app.requestScreenRecordingPermission()
        XCTAssertEqual(checker.screenRequestCalls, 1)
        XCTAssertTrue(checker.openedPanes.isEmpty)
        XCTAssertTrue(OnboardingStateStore(defaults: defaults).screenRecordingPromptRequested)

        app.requestScreenRecordingPermission()
        XCTAssertEqual(checker.screenRequestCalls, 1)
        XCTAssertEqual(checker.openedPanes, [.screenRecording])
    }

    @MainActor
    func testRequestAccessibilityCallsPromptAndOpensSettingsWhenNotGranted() {
        let (defaults, suite) = makeSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let checker = StubPermissionChecker()
        let app = makeApp(defaults: defaults, checker: checker)

        app.requestAccessibilityPermission()
        XCTAssertEqual(checker.accessibilityRequestCalls, 1)
        XCTAssertEqual(checker.openedPanes, [.accessibility])
        XCTAssertFalse(app.accessibilityGranted)
    }

    @MainActor
    func testRequestAccessibilitySkipsSettingsWhenAlreadyGranted() {
        let (defaults, suite) = makeSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let checker = StubPermissionChecker()
        checker.accessibilityRequestResult = true
        let app = makeApp(defaults: defaults, checker: checker)

        app.requestAccessibilityPermission()
        XCTAssertTrue(checker.openedPanes.isEmpty)
        XCTAssertFalse(app.accessibilityGranted, "仍以查询结果为准，不信任请求返回值")
    }

    func testNoOpPermissionCheckerTouchesNothing() {
        let checker = NoOpPermissionChecker()
        XCTAssertFalse(checker.screenRecordingGranted())
        XCTAssertFalse(checker.accessibilityTrusted())
        checker.requestScreenRecording()
        XCTAssertFalse(checker.requestAccessibility())
        checker.openSettings(.screenRecording)
        checker.openSettings(.accessibility)
    }
}
