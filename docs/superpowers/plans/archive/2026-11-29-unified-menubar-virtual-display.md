# Unified MacRemoteDesktop Menu Bar & Virtual Display Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Merge the standalone `VirtualDisplayBar` menu-bar utility into `MacRemoteDesktop.app` so `MacRemoteDesktop` launches silently in the menu bar (`LSUIElement = YES`), manages a single persistent virtual display + startup automation config, and removes the separate `VirtualDisplayBar` target.

**Architecture:** Move `DisplayConfig` (`VirtualDisplayConfig.swift`) and `VirtualDisplayController` into `RemoteDesktop/` with per-machine startup toggles (`autoStartVirtualDisplay`, `autoStartHost`, both default `false`) and `SMAppService.mainApp` launch-at-login. Wire `AppState` as the single owner of `VirtualDisplayController` and `HostSession` (keeping Host and Client mutually exclusive), update `HostSession` and `CaptureEncoder` to prefer the persistent virtual display without tearing it down on disconnect while preserving `CaptureProfile` independence and `targetFPS` propagation, add `MenuBarExtra` + lazy `MainWindowController` in `App.swift`, and replace `VirtualDisplayBar`/`VirtualDisplayBarTests` with `MacRemoteDesktopTests`.

**Tech Stack:** Swift 5, SwiftUI (`MenuBarExtra`), AppKit (`NSWindow`, `NSAlert`, `NSApplicationDelegate`), CoreGraphics (`CGVirtualDisplay*`), `ScreenCaptureKit`, `VideoToolbox`, `ServiceManagement` (`SMAppService`), XCTest, XcodeGen, `xcodebuild`.

**Spec:** [2026-11-29-unified-menubar-virtual-display-design.md](../../specs/archive/2026-11-29-unified-menubar-virtual-display-design.md)

## Global Constraints

- Minimum deployment target: `macOS 14.0` (`LSMinimumSystemVersion: "14.0"`).
- `ENABLE_APP_SANDBOX: NO`, `ENABLE_HARDENED_RUNTIME: NO`, `SWIFT_VERSION: "5.0"`.
- Single `.app` bundle only: `MacRemoteDesktop.app` (`com.macrd.remotedesktop`), with `LSUIElement: true`.
- Single virtual display only; no multi-display, 8K, rotation, arbitrary custom dimensions, or physical monitor DDC/EDID.
- Virtual display resolution (`ResolutionPreset`) and stream capture cap (`CaptureProfile`) remain independent.
- Host mode and Client mode (`AppState.Mode`) remain mutually exclusive.
- Startup automation toggles (`autoStartVirtualDisplay`, `autoStartHost`) default to `false` on a fresh machine.
- Preset resolutions: `4K HiDPI (1080p)` (`3840×2160`, `hiDPI: true`, default), `2K (2560×1440)` (`hiDPI: false`), `1080p (1920×1080)` (`hiDPI: false`).
- Preset refresh rates: `60 Hz` (default), `90 Hz`, `120 Hz`, plus custom refresh rate (`24...240 Hz`).
- Unit-test host (`XCTestConfigurationFilePath != nil`) must not create live `CGVirtualDisplay`, bind network ports, or mutate `.standard` `UserDefaults`.

## Review Focus

- Fresh install defaults: `autoStartVirtualDisplay` and `autoStartHost` must default to `false`, and `VirtualDisplayController` must NOT activate a `CGVirtualDisplay` on init unless enabled explicitly or via startup preference.
- Mode mutual exclusivity: calling `beginHost()` while `.client` is active (or `beginClient()` while `.host` is active) must be a safe no-op without tearing down or corrupting the active session.
- Persistent virtual display isolation: when persistent virtual display is active, `HostSession` client disconnect and `clientInfo` must NOT tear down or resize the persistent virtual display.
- `CaptureEncoder.resolvedTargetFPS`: must apply custom/high refresh rates (`24...240 Hz`) when `targetFPS` is passed, fall back to `Config.targetFPS` (`60`) when `nil`, and preserve independent `CaptureProfile.maxWidth` scaling.
- Mode-switch failure rollback, `SMAppService.Status.requiresApproval` handling, and `VirtualDisplayManager.commitInitialDisplay` cleanup must remain tested and green under `MacRemoteDesktopTests`.

---

### Task 1: Project Restructure, `VirtualDisplayConfig`, & `VirtualDisplayController` Migration

**Files:**
- Create: `RemoteDesktop/VirtualDisplayConfig.swift`
- Create: `RemoteDesktop/VirtualDisplayController.swift`
- Create: `MacRemoteDesktopTests/MacRemoteDesktopTests.swift`
- Modify: `project.yml`
- Modify: `RemoteDesktop/Info.plist`
- Trash (via `/usr/bin/trash`): `VirtualDisplayBar/`, `VirtualDisplayBarTests/`

**Interfaces:**
- Produces in `RemoteDesktop/VirtualDisplayConfig.swift`:
  - `enum ResolutionPreset: String, CaseIterable, Identifiable` (`.uhd4kHiDPI`, `.qhd2k`, `.fhd1080p`)
  - `enum RefreshRateValidator` (`presets: [60, 90, 120]`, `defaultRate: 60`, `validRange: 24...240`, `parse(_:)`, `format(_:)`, `isPreset(_:)`)
  - `final class DisplayPreferencesStore` with `init(defaults: UserDefaults = .standard)`, `resolutionPreset: ResolutionPreset`, `refreshRate: Double`, `autoStartVirtualDisplay: Bool` (default `false`), `autoStartHost: Bool` (default `false`)
- Produces in `RemoteDesktop/VirtualDisplayController.swift`:
  - `enum LaunchAtLoginStatus: Equatable` (`.enabled`, `.disabled`, `.requiresApproval`)
  - `protocol LaunchAtLoginManaging`
  - `struct SystemLaunchAtLoginManager: LaunchAtLoginManaging`
  - `@MainActor final class VirtualDisplayController: ObservableObject` with:
    - `@Published private(set) var isEnabled: Bool`
    - `@Published private(set) var resolutionPreset: ResolutionPreset`
    - `@Published private(set) var refreshRate: Double`
    - `@Published private(set) var isDisplayActive: Bool`
    - `@Published private(set) var launchAtLogin: Bool`
    - `@Published private(set) var autoStartVirtualDisplay: Bool`
    - `@Published private(set) var autoStartHost: Bool`
    - `@Published private(set) var lastError: String?`
    - `var onDisplayModeUpdated: (() -> Void)?`
    - `var activeDisplaySnapshot: (displayID: CGDirectDisplayID, refreshRate: Double)?`
    - `init(store: DisplayPreferencesStore = DisplayPreferencesStore(), displayManager: VirtualDisplayManaging = VirtualDisplayManager(displayName: "Mac mini Virtual Display", serialNum: 2) { MRDLog.log($0) }, launchManager: LaunchAtLoginManaging = SystemLaunchAtLoginManager(), autoActivateIfConfigured: Bool = true)`
    - `func setEnabled(_ enabled: Bool)`
    - `func selectResolution(_ preset: ResolutionPreset)`
    - `func selectRefreshRate(_ hz: Double)`
    - `func setLaunchAtLogin(_ enabled: Bool)`
    - `func setAutoStartVirtualDisplay(_ enabled: Bool)`
    - `func setAutoStartHost(_ enabled: Bool)`

- [ ] **Step 1: Write `MacRemoteDesktopTests/MacRemoteDesktopTests.swift` covering migrated `VirtualDisplayConfig`/`Controller` tests plus new startup-default (`false`) and `activeDisplaySnapshot`/`onDisplayModeUpdated` tests**

Migrate all 14 existing tests (adapting imports to `@testable import MacRemoteDesktop` and updating `testControllerInitializesEnabledDisplayWithSavedPreferences` to verify `autoStartVirtualDisplay == false` by default does NOT create a display on init, plus `testControllerAutoStartsDisplayWhenStartupPreferenceIsTrue`, `testControllerFiresOnDisplayModeUpdatedOnActiveSwitch`, and `testDisplayPreferencesStoreStartupFlagsDefaultFalse`).

- [ ] **Step 2: Update `project.yml` (remove `VirtualDisplayBar` & `VirtualDisplayBarTests`, add `MacRemoteDesktopTests` + `LSUIElement: true` on `MacRemoteDesktop`) and `RemoteDesktop/Info.plist`, trash `VirtualDisplayBar/` & `VirtualDisplayBarTests/`, regenerate Xcode project, and run RED test**

Run: `xcodegen generate && xcodebuild test -project MacRemoteDesktop.xcodeproj -scheme MacRemoteDesktopTests -destination 'platform=macOS'`
Expected: FAIL because `VirtualDisplayConfig.swift` and `VirtualDisplayController.swift` are not yet in `RemoteDesktop/`.

- [ ] **Step 3: Implement `RemoteDesktop/VirtualDisplayConfig.swift` and `RemoteDesktop/VirtualDisplayController.swift`**

Implement the config, startup flags (default `false`), controller, `onDisplayModeUpdated` callback, and `activeDisplaySnapshot`.

- [ ] **Step 4: Run tests to verify Task 1 passes**

Run: `xcodebuild test -project MacRemoteDesktop.xcodeproj -scheme MacRemoteDesktopTests -destination 'platform=macOS'`
Expected: All tests in `MacRemoteDesktopTests` PASS.

- [ ] **Step 5: Commit Task 1**

```bash
git add project.yml MacRemoteDesktop.xcodeproj RemoteDesktop/Info.plist RemoteDesktop/VirtualDisplayConfig.swift RemoteDesktop/VirtualDisplayController.swift MacRemoteDesktopTests/
git add -u VirtualDisplayBar VirtualDisplayBarTests
git commit -m "refactor: move virtual display config/controller into MacRemoteDesktop and add startup prefs"
```

---

### Task 2: `CaptureEncoder` FPS Adaptation & `HostSession` Persistent Display Integration

**Files:**
- Modify: `RemoteDesktop/CaptureEncoder.swift`
- Modify: `RemoteDesktop/HostSession.swift`
- Modify: `MacRemoteDesktopTests/MacRemoteDesktopTests.swift`

**Interfaces:**
- Produces in `RemoteDesktop/CaptureEncoder.swift`:
  - `private(set) var effectiveFPS: Double`
  - `static func resolvedTargetFPS(displayRefreshRate: Double, preferredMaxFPS: Double?) -> Double`
  - `func start(profile: CaptureProfile, codec: CodecPreset = .hevc444, preferredDisplayID: CGDirectDisplayID? = nil, targetFPS: Double? = nil) async throws`
- Produces in `RemoteDesktop/HostSession.swift`:
  - `typealias PersistentDisplaySnapshot = (displayID: CGDirectDisplayID, refreshRate: Double)`
  - `init(persistentDisplayProvider: (() -> PersistentDisplaySnapshot?)? = nil)`
  - `func refreshCaptureForDisplayChange()`
  - `static func shouldResizeFallbackDisplay(usingPersistentDisplay: Bool, fallbackActive: Bool) -> Bool`

- [ ] **Step 1: Write failing unit tests in `MacRemoteDesktopTests/MacRemoteDesktopTests.swift`**

Add tests:
- `testCaptureEncoderResolvedTargetFPSRespectsOverrideAndDefault`:
  - `resolvedTargetFPS(displayRefreshRate: 120, preferredMaxFPS: nil) == 60` (preserves `Config.targetFPS` default cap when no virtual override)
  - `resolvedTargetFPS(displayRefreshRate: 120, preferredMaxFPS: 120) == 120`
  - `resolvedTargetFPS(displayRefreshRate: 90, preferredMaxFPS: 90) == 90`
  - `resolvedTargetFPS(displayRefreshRate: 48, preferredMaxFPS: 48) == 48`
  - `resolvedTargetFPS(displayRefreshRate: 0, preferredMaxFPS: 120) == 120` (virtual/unknown reported refresh rate uses `preferredMaxFPS` clamped to `24...240`)
- `testShouldResizeFallbackDisplayNeverTouchesPersistentDisplay`:
  - `shouldResizeFallbackDisplay(usingPersistentDisplay: true, fallbackActive: true) == false`
  - `shouldResizeFallbackDisplay(usingPersistentDisplay: true, fallbackActive: false) == false`
  - `shouldResizeFallbackDisplay(usingPersistentDisplay: false, fallbackActive: true) == true`

- [ ] **Step 2: Run tests to verify failure**

Run: `xcodebuild test -project MacRemoteDesktop.xcodeproj -scheme MacRemoteDesktopTests -destination 'platform=macOS'`
Expected: FAIL because `resolvedTargetFPS` and `shouldResizeFallbackDisplay` do not exist yet.

- [ ] **Step 3: Update `RemoteDesktop/CaptureEncoder.swift` and `RemoteDesktop/HostSession.swift`**

In `CaptureEncoder.swift`:
- Add `effectiveFPS`, `resolvedTargetFPS(displayRefreshRate:preferredMaxFPS:)`, and `targetFPS: Double? = nil` parameter on `start(...)` and `makeCompressionSession(...)`.
- Set `configuration.minimumFrameInterval = CMTime(value: 100, timescale: CMTimeScale((resolved * 100).rounded()))`.
In `HostSession.swift`:
- Add `persistentDisplayProvider` initializer parameter and track `usingPersistentDisplay` state.
- In `startEncoderWithVirtualFallback()`, prefer `persistentDisplayProvider?()` (passing `preferredDisplayID` and `targetFPS`), only falling back to `virtualDisplay.ensureDisplay(...)` on `RDError.noDisplay` when no persistent display is provided.
- In `stopCaptureNowOnStateQueue()`, keep persistent virtual display untouched (only tear down fallback `virtualDisplay`).
- In `applyClientInfoIfNeeded(_:)`, gate fallback resizing on `Self.shouldResizeFallbackDisplay(usingPersistentDisplay:usingPersistentDisplay, fallbackActive: virtualDisplay.isActive)`.
- Add `refreshCaptureForDisplayChange()` and update `publishRunningStatus()` to show `Int(encoder.effectiveFPS.rounded())` fps.

- [ ] **Step 4: Run tests and verify pass**

Run: `xcodebuild test -project MacRemoteDesktop.xcodeproj -scheme MacRemoteDesktopTests -destination 'platform=macOS'`
Expected: All tests PASS.

- [ ] **Step 5: Commit Task 2**

```bash
git add RemoteDesktop/CaptureEncoder.swift RemoteDesktop/HostSession.swift MacRemoteDesktopTests/MacRemoteDesktopTests.swift
git commit -m "feat: support persistent virtual display and dynamic targetFPS in HostSession and CaptureEncoder"
```

---

### Task 3: MenuBarExtra Entry, `MainWindowController`, Mode Mutual Exclusivity, & `build.sh` Cleanup

**Files:**
- Modify: `RemoteDesktop/App.swift`
- Modify: `RemoteDesktop/ContentView.swift`
- Modify: `build.sh`
- Modify: `MacRemoteDesktopTests/MacRemoteDesktopTests.swift`

**Interfaces:**
- Consumes: `VirtualDisplayController`, `DisplayPreferencesStore`, `ResolutionPreset`, `RefreshRateValidator`, `HostSession.refreshCaptureForDisplayChange()`
- Produces in `RemoteDesktop/App.swift`:
  - `MainWindowController` (lazy `NSWindow` wrapping `ContentView().environmentObject(app)`, toggling `NSApp.setActivationPolicy(.regular)` on show and `.accessory` on close)
  - `AppDelegate` (`NSApplicationDelegateAdaptor`) running `performStartupActionsIfNeeded()` once on launch without popping main window unless `MRD_MODE` is set
  - `MenuBarExtra` inside `RemoteDesktopApp` with status lines, `开启被控端共享`, `虚拟桌面` controls + custom Hz alert, `启动配置` submenu, `打开主界面…`, and `退出`
  - `AppState` owning `virtualDisplayController` and preserving `.idle / .host / .client` mutual exclusivity

- [ ] **Step 1: Write failing unit tests in `MacRemoteDesktopTests/MacRemoteDesktopTests.swift` for `AppState` mode mutual exclusivity & startup config behavior**

Add tests (using isolated `UserDefaults` and test flag so no real sockets/displays open, or testing `AppState.canBeginHost` / `canBeginClient` / `performStartupActions` with mockable hooks):
- `testAppStateMaintainsHostClientMutualExclusivity`: when `mode == .client`, `beginHost()` does not switch to `.host` or create `hostSession`; when `mode == .host`, `beginClient()` does not switch to `.client`.
- `testAppStateStartupAutomationRespectsPerMachineFlags`: verifies `startupActionPlan(env: [:])` returns `(openWindow: false, startVirtualDisplay: false, startHost: false)` by default, and respects `autoStartVirtualDisplay` / `autoStartHost` flags as well as `MRD_MODE=host` / `MRD_MODE=client`.

- [ ] **Step 2: Run tests to verify failure**

Run: `xcodebuild test -project MacRemoteDesktop.xcodeproj -scheme MacRemoteDesktopTests -destination 'platform=macOS'`
Expected: FAIL because `startupActionPlan` / mutual-exclusivity helpers or updated `AppState` init are not yet implemented.

- [ ] **Step 3: Implement unified `RemoteDesktopApp`, `AppDelegate`, `MainWindowController`, `AppState` updates in `RemoteDesktop/App.swift`, adjust `RemoteDesktop/ContentView.swift`, and clean up `build.sh`**

- In `RemoteDesktop/App.swift`:
  - Guard `AppDelegate.applicationDidFinishLaunching` when `XCTestConfigurationFilePath != nil` so tests stay side-effect-free.
  - Wire `AppState` with `virtualDisplayController` (`onDisplayModeUpdated` triggers `hostSession?.refreshCaptureForDisplayChange()`), `HostSession(persistentDisplayProvider: ...)` reading the persistent display snapshot safely across `@MainActor` (maintain a thread-safe atomic/locked snapshot updated from `VirtualDisplayController` so `captureStateQueue` reads `displayID` and `refreshRate` synchronously with zero actor hops or data races!).
  - Implement `MenuBarExtra` (`.menu` style) + `promptCustomRefreshRate()`.
- In `RemoteDesktop/ContentView.swift`:
  - Remove `autoStartIfNeeded()` from `.task` (startup runs once in `AppDelegate` so manually opening the main window later never retriggers startup env/automation).
  - Add a subtle status hint in `HomeView` / `HostPanel` if virtual display is active, or keep `ContentView` clean.
- In `build.sh`:
  - Restore single-app build/sign/install for `MacRemoteDesktop.app`.

- [ ] **Step 4: Run full verification across tests and Release build**

Run:
1. `xcodegen generate`
2. `xcodebuild test -project MacRemoteDesktop.xcodeproj -scheme MacRemoteDesktopTests -destination 'platform=macOS'`
3. `xcodebuild -project MacRemoteDesktop.xcodeproj -scheme MacRemoteDesktop -configuration Release -derivedDataPath build ARCHS=arm64 ONLY_ACTIVE_ARCH=NO build`
Expected: All tests in `MacRemoteDesktopTests` PASS, `MacRemoteDesktop` Release build SUCCEEDS with 0 errors.

- [ ] **Step 5: Commit Task 3**

```bash
git add RemoteDesktop/App.swift RemoteDesktop/ContentView.swift build.sh MacRemoteDesktopTests/MacRemoteDesktopTests.swift project.yml MacRemoteDesktop.xcodeproj
git commit -m "feat: unify virtual display and menu bar controls into MacRemoteDesktop"
```
