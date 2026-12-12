# VirtualDisplayBar Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build a minimal, login-launched macOS menu-bar app (`VirtualDisplayBar.app`) in the `MacRemoteDesktop` XcodeGen project to completely replace BetterDisplay for single-virtual-display resolution and custom refresh-rate control.

**Architecture:** Extract logging dependency and fix refresh-rate tracking in the shared `RemoteDesktop/VirtualDisplay.swift` core, then add a standalone `VirtualDisplayBar` macOS target (`LSUIElement = YES`) plus `VirtualDisplayBarTests` unit-test target in `project.yml`. `VirtualDisplayBar` persists one display's enabled state, resolution preset, and custom refresh rate in `UserDefaults`, manages `SMAppService.mainApp` for launch-at-login, and exposes everything through a native `MenuBarExtra` `.menu` interface.

**Tech Stack:** Swift 5, SwiftUI (`MenuBarExtra`), AppKit (`NSAlert`), CoreGraphics (`CGVirtualDisplay*` via ObjC runtime), `ServiceManagement` (`SMAppService`), XCTest, XcodeGen, `xcodebuild`.

**Spec:** [2026-11-28-virtual-display-menubar-design.md](../../specs/archive/2026-11-28-virtual-display-menubar-design.md)

## Global Constraints

- Minimum deployment target: `macOS 14.0` (`LSMinimumSystemVersion: "14.0"`).
- `ENABLE_APP_SANDBOX: NO`, `ENABLE_HARDENED_RUNTIME: NO`, `SWIFT_VERSION: "5.0"`.
- Only **one** virtual display is managed; no multi-display, 8K, rotation, arbitrary custom dimensions, or physical monitor DDC/EDID features.
- Default configuration on fresh install: `4K HiDPI (1080p)` (`3840×2160`, `hiDPI = true`) at `60 Hz`, enabled on launch.
- Preset resolutions: `4K HiDPI (1080p)` (`3840×2160`, `hiDPI: true`), `2K (2560×1440)` (`2560×1440`, `hiDPI: false`), `1080p (1920×1080)` (`1920×1080`, `hiDPI: false`).
- Preset refresh rates: `60 Hz`, `90 Hz`, `120 Hz`, plus custom refresh rate input (`24...240 Hz`).
- `MacRemoteDesktop`'s streaming `Config.targetFPS` stays untouched in this change.

## Review Focus

- Same resolution and `hiDPI` with a different refresh rate (`60 Hz` → `120 Hz` → `90 Hz`) must NOT be skipped by `VirtualDisplayManager.updateMode` and must update `currentRefreshRate`.
- Invalid custom refresh rate inputs (`""`, `"abc"`, `"0"`, `"-60"`, `"300"`, `" 144 "`) must be validated (`24...240 Hz`), rejecting invalid strings without altering saved state.
- Missing or corrupted `UserDefaults` entries on startup must fall back cleanly to `4K HiDPI (1080p) @ 60 Hz` with `isEnabled = true`.
- Changing resolution or refresh rate while the virtual display is turned off must persist the choice without unexpectedly recreating/activating the virtual display until re-enabled.
- Failed virtual display creation (`ensureDisplay` returning `nil`) must surface a clear `lastError` and leave `isDisplayActive = false`.

---

### Task 1: Shared VirtualDisplay Core & XcodeGen Test Scaffold

**Files:**
- Modify: `RemoteDesktop/VirtualDisplay.swift`
- Modify: `RemoteDesktop/HostSession.swift:33`
- Modify: `project.yml`
- Create: `VirtualDisplayBar/DisplayConfig.swift`
- Create: `VirtualDisplayBar/VirtualDisplayController.swift`
- Create: `VirtualDisplayBar/VirtualDisplayBarApp.swift`
- Create: `VirtualDisplayBar/Info.plist`
- Create: `VirtualDisplayBarTests/VirtualDisplayBarTests.swift`

**Interfaces:**
- Produces in `RemoteDesktop/VirtualDisplay.swift`:
  - `protocol VirtualDisplayManaging: AnyObject` with `var isActive: Bool`, `var displayID: CGDirectDisplayID`, `var currentWidth: Int`, `var currentHeight: Int`, `var currentRefreshRate: Double`, `var currentHiDPI: Bool`, `func ensureDisplay(width:height:refreshRate:hiDPI:) -> CGDirectDisplayID?`, `func updateMode(width:height:refreshRate:hiDPI:) -> Bool`, `func teardown()`
  - `VirtualDisplayManager.init(displayName: String = "MacRD Virtual Display", serialNum: UInt32 = 1, logHandler: @escaping (String) -> Void = { NSLog("%@", $0) })`
  - `static func shouldApplyMode(currentWidth: Int, currentHeight: Int, currentRefreshRate: Double, currentHiDPI: Bool, targetWidth: Int, targetHeight: Int, targetRefreshRate: Double, targetHiDPI: Bool) -> Bool`
- Produces in `VirtualDisplayBar/DisplayConfig.swift`:
  - `enum ResolutionPreset: String, CaseIterable, Identifiable` (`.uhd4kHiDPI`, `.qhd2k`, `.fhd1080p`) with `width: Int`, `height: Int`, `hiDPI: Bool`, `title: String`
  - `enum RefreshRateValidator` with `static let presets: [Double] = [60, 90, 120]`, `static let validRange: ClosedRange<Double> = 24...240`, `static func parse(_ raw: String) -> Double?`, `static func format(_ hz: Double) -> String`
  - `final class DisplayPreferencesStore` with `init(defaults: UserDefaults = .standard)` and persisted `isEnabled: Bool`, `resolutionPreset: ResolutionPreset`, `refreshRate: Double`

- [ ] **Step 1: Add unit tests for `shouldApplyMode`, `ResolutionPreset`, `RefreshRateValidator`, and `DisplayPreferencesStore`**

Create `VirtualDisplayBarTests/VirtualDisplayBarTests.swift` with tests:
- `testShouldApplyModeDetectsRefreshRateChange`: returns `false` when `(3840, 2160, 60.0, true)` matches target `(3840, 2160, 60.0, true)`, and returns `true` when target refresh rate changes to `120.0` or `90.0`.
- `testResolutionPresetsMatchSpec`: verifies `.uhd4kHiDPI` (`3840×2160`, `hiDPI: true`), `.qhd2k` (`2560×1440`, `hiDPI: false`), `.fhd1080p` (`1920×1080`, `hiDPI: false`).
- `testRefreshRateValidatorParsesAndRejectsInvalidInputs`: accepts `"60"`, `" 144 "`, `"119.98"`, `"24"`, `"240"`; rejects `""`, `"abc"`, `"0"`, `"-60"`, `"23.9"`, `"241"`, `"NaN"`.
- `testDisplayPreferencesStoreDefaultsAndCorruptedFallback`: fresh isolated `UserDefaults` defaults to `isEnabled == true`, `.uhd4kHiDPI`, `60.0`; corrupted preset string or out-of-range refresh rate (`999`) falls back to `.uhd4kHiDPI` and `60.0`.

- [ ] **Step 2: Create minimal `VirtualDisplayBar` target shell & update `project.yml` so `xcodegen generate` + `xcodebuild test` runs and fails as expected**

Add `VirtualDisplayBar` target (`LSUIElement = YES`, `VirtualDisplayBar/` + `RemoteDesktop/VirtualDisplay.swift`) and `VirtualDisplayBarTests` target (`type: bundle.unit-test`) in `project.yml`, generate `MacRemoteDesktop.xcodeproj` with `xcodegen generate`, and run:
`xcodebuild test -project MacRemoteDesktop.xcodeproj -scheme VirtualDisplayBarTests -destination 'platform=macOS'`
Expected: FAIL because `DisplayConfig.swift` and `shouldApplyMode` are not yet implemented.

- [ ] **Step 3: Refactor `RemoteDesktop/VirtualDisplay.swift` & wire `HostSession.swift`**

In `RemoteDesktop/VirtualDisplay.swift`:
- Remove direct `MRDLog.log` references; inject `logHandler: (String) -> Void` via `init(displayName:serialNum:logHandler:)`.
- Add `private(set) var currentRefreshRate: Double = 0`, reset it in `teardown()`, and assign it in `ensureDisplay` and `updateMode`.
- Implement `static func shouldApplyMode(...) -> Bool` checking width, height, `hiDPI`, and `abs(currentRefreshRate - targetRefreshRate) >= 0.01`, and conform `VirtualDisplayManager` to `VirtualDisplayManaging`.
- In `RemoteDesktop/HostSession.swift:33`, initialize `VirtualDisplayManager(displayName: "MacRD Virtual Display", serialNum: 1) { MRDLog.log($0) }`.

- [ ] **Step 4: Implement `VirtualDisplayBar/DisplayConfig.swift`**

Implement `ResolutionPreset`, `RefreshRateValidator`, and `DisplayPreferencesStore` matching the exact signatures above.

- [ ] **Step 5: Run tests and verify Task 1 passes**

Run: `xcodegen generate && xcodebuild test -project MacRemoteDesktop.xcodeproj -scheme VirtualDisplayBarTests -destination 'platform=macOS'`
Expected: PASS for all Task 1 tests, and `MacRemoteDesktop` target still builds cleanly.

- [ ] **Step 6: Commit Task 1**

```bash
git add project.yml MacRemoteDesktop.xcodeproj RemoteDesktop/VirtualDisplay.swift RemoteDesktop/HostSession.swift VirtualDisplayBar/ VirtualDisplayBarTests/
git commit -m "feat: decouple VirtualDisplayManager, fix refresh rate updates, and add DisplayConfig"
```

---

### Task 2: VirtualDisplayController & Launch-at-Login State Management

**Files:**
- Modify: `VirtualDisplayBar/VirtualDisplayController.swift`
- Modify: `VirtualDisplayBarTests/VirtualDisplayBarTests.swift`

**Interfaces:**
- Consumes: `VirtualDisplayManaging`, `ResolutionPreset`, `RefreshRateValidator`, `DisplayPreferencesStore`
- Produces in `VirtualDisplayBar/VirtualDisplayController.swift`:
  - `protocol LaunchAtLoginManaging { var isEnabled: Bool { get }; func setEnabled(_ enabled: Bool) throws }`
  - `struct SystemLaunchAtLoginManager: LaunchAtLoginManaging` (wrapping `SMAppService.mainApp`)
  - `@MainActor final class VirtualDisplayController: ObservableObject` with:
    - `@Published private(set) var isEnabled: Bool`
    - `@Published private(set) var resolutionPreset: ResolutionPreset`
    - `@Published private(set) var refreshRate: Double`
    - `@Published private(set) var isDisplayActive: Bool`
    - `@Published private(set) var launchAtLogin: Bool`
    - `@Published private(set) var lastError: String?`
    - `init(store: DisplayPreferencesStore = DisplayPreferencesStore(), displayManager: VirtualDisplayManaging = VirtualDisplayManager(displayName: "Mac mini Virtual Display", serialNum: 2), launchManager: LaunchAtLoginManaging = SystemLaunchAtLoginManager())`
    - `func setEnabled(_ enabled: Bool)`
    - `func selectResolution(_ preset: ResolutionPreset)`
    - `func selectRefreshRate(_ hz: Double)`
    - `func setLaunchAtLogin(_ enabled: Bool)`
    - `var statusSummary: String`

- [ ] **Step 1: Write failing unit tests for `VirtualDisplayController` using mock `VirtualDisplayManaging` & mock `LaunchAtLoginManaging`**

Add tests to `VirtualDisplayBarTests/VirtualDisplayBarTests.swift`:
- `testControllerInitializesEnabledDisplayWithSavedPreferences`: init with `isEnabled = true` calls `ensureDisplay(width: 3840, height: 2160, refreshRate: 60, hiDPI: true)` and sets `isDisplayActive == true`.
- `testControllerSwitchingRefreshRateAndResolutionUpdatesActiveDisplay`: calling `selectRefreshRate(120)` then `selectResolution(.qhd2k)` calls `updateMode` with `(3840, 2160, 120, true)` and `(2560, 1440, 120, false)` and persists to store.
- `testControllerUpdatesSavedModeWhileDisabledWithoutActivatingDisplay`: calling `setEnabled(false)` calls `teardown()` and sets `isDisplayActive == false`; subsequent `selectRefreshRate(90)` and `selectResolution(.fhd1080p)` persist preferences without calling `ensureDisplay`/`updateMode`; calling `setEnabled(true)` creates the display at `(1920, 1080, 90, false)`.
- `testControllerSurfacesDisplayCreationFailure`: when mock `ensureDisplay` returns `nil`, `isDisplayActive == false` and `lastError != nil`.
- `testControllerLaunchAtLoginPropagatesAndHandlesErrors`: toggling `setLaunchAtLogin(true)` updates `launchAtLogin`, and thrown error sets `lastError` without corrupting state.

- [ ] **Step 2: Run tests to verify failure**

Run: `xcodebuild test -project MacRemoteDesktop.xcodeproj -scheme VirtualDisplayBarTests -destination 'platform=macOS'`
Expected: FAIL because `VirtualDisplayController` methods/properties are missing.

- [ ] **Step 3: Implement `VirtualDisplayController` & `SystemLaunchAtLoginManager` in `VirtualDisplayBar/VirtualDisplayController.swift`**

Implement the controller logic cleanly using `ServiceManagement` (`SMAppService.mainApp`), keeping `isDisplayActive` synchronized with `displayManager.isActive`, clamping/validating `refreshRate` via `RefreshRateValidator`, and setting clear Chinese user-facing error messages on failure.

- [ ] **Step 4: Run tests and verify pass**

Run: `xcodebuild test -project MacRemoteDesktop.xcodeproj -scheme VirtualDisplayBarTests -destination 'platform=macOS'`
Expected: All tests in `VirtualDisplayBarTests` PASS.

- [ ] **Step 5: Commit Task 2**

```bash
git add VirtualDisplayBar/VirtualDisplayController.swift VirtualDisplayBarTests/VirtualDisplayBarTests.swift
git commit -m "feat: implement VirtualDisplayController with persistence and SMAppService launch-at-login"
```

---

### Task 3: MenuBarExtra UI, Custom Hz Input Dialog, & Build Script Integration

**Files:**
- Modify: `VirtualDisplayBar/VirtualDisplayBarApp.swift`
- Modify: `VirtualDisplayBar/Info.plist`
- Modify: `build.sh`

**Interfaces:**
- Consumes: `VirtualDisplayController`, `ResolutionPreset`, `RefreshRateValidator`

- [ ] **Step 1: Implement `VirtualDisplayBar/VirtualDisplayBarApp.swift` and `Info.plist`**

In `VirtualDisplayBar/Info.plist`:
- Ensure `LSUIElement = true`, `LSMinimumSystemVersion = 14.0`, `NSHighResolutionCapable = true`, `CFBundleDisplayName = VirtualDisplayBar`.

In `VirtualDisplayBar/VirtualDisplayBarApp.swift`:
- Use `MenuBarExtra` (`.menuBarExtraStyle(.menu)`) with status icon (`display` when active, `display.trianglebadge.exclamationmark` when inactive/error).
- Render concise native menu sections:
  1. Status summary line + optional error line if `lastError != nil`
  2. Toggle `启用虚拟显示器`
  3. Divider + `分辨率` section: `4K HiDPI (1080p)`, `2K (2560×1440)`, `1080p (1920×1080)` with checkmarks
  4. Divider + `刷新率` section: `60 Hz`, `90 Hz`, `120 Hz`, plus current custom rate item (if not one of the presets) with checkmark, and `自定义刷新率…` button
  5. Divider + `登录时自动启动` toggle
  6. Divider + `退出 VirtualDisplayBar`
- Implement `promptCustomRefreshRate()` using `NSApp.activate(ignoringOtherApps: true)` + `NSAlert` with an `NSTextField` prefilled with `RefreshRateValidator.format(controller.refreshRate)`, validating via `RefreshRateValidator.parse(...)` and showing an inline/follow-up warning alert if invalid.

- [ ] **Step 2: Update `build.sh` to build, codesign, and install `VirtualDisplayBar.app` alongside `MacRemoteDesktop.app`**

Update `build.sh` cleanly so it regenerates/builds both `MacRemoteDesktop` and `VirtualDisplayBar` (or accepts an optional target arg, defaulting to building both), signs both with `$IDENTITY`, and installs `VirtualDisplayBar.app` to `/Applications/VirtualDisplayBar.app` (using `/usr/bin/trash` if replacing an existing bundle, per repo & system safety rules).

- [ ] **Step 3: Full verification across all targets & tests**

Run:
1. `xcodegen generate`
2. `xcodebuild test -project MacRemoteDesktop.xcodeproj -scheme VirtualDisplayBarTests -destination 'platform=macOS'`
3. `xcodebuild -project MacRemoteDesktop.xcodeproj -scheme MacRemoteDesktop -configuration Release -derivedDataPath build ARCHS=arm64 ONLY_ACTIVE_ARCH=NO build`
4. `xcodebuild -project MacRemoteDesktop.xcodeproj -scheme VirtualDisplayBar -configuration Release -derivedDataPath build ARCHS=arm64 ONLY_ACTIVE_ARCH=NO build`
Expected: 0 errors, all unit tests pass, both Release `.app` bundles compile cleanly. (Ask user before overwriting `/Applications/*.app` if running `build.sh` directly affects their live apps, or verify `build.sh` syntax and dry-check; wait—check if running `build.sh` installs to `/Applications/VirtualDisplayBar.app` cleanly—actually installing `VirtualDisplayBar.app` is new, whereas `/Applications/MacRemoteDesktop.app` might already exist and be in use! So verify `xcodebuild` for both schemes first, and only run install if safe / requested.)

- [ ] **Step 4: Commit Task 3**

```bash
git add VirtualDisplayBar/VirtualDisplayBarApp.swift VirtualDisplayBar/Info.plist build.sh project.yml MacRemoteDesktop.xcodeproj
git commit -m "feat: add VirtualDisplayBar menu bar UI and build script target"
```
