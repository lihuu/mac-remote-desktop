import Foundation
import CoreGraphics
import ServiceManagement

enum LaunchAtLoginStatus: Equatable {
    case enabled
    case disabled
    case requiresApproval
}

protocol LaunchAtLoginManaging {
    var status: LaunchAtLoginStatus { get }
    func setEnabled(_ enabled: Bool) throws
}

struct SystemLaunchAtLoginManager: LaunchAtLoginManaging {
    var status: LaunchAtLoginStatus {
        switch SMAppService.mainApp.status {
        case .enabled:
            return .enabled
        case .requiresApproval:
            return .requiresApproval
        default:
            return .disabled
        }
    }

    func setEnabled(_ enabled: Bool) throws {
        let current = SMAppService.mainApp.status
        if enabled {
            if current != .enabled {
                try SMAppService.mainApp.register()
            }
        } else {
            if current == .enabled || current == .requiresApproval {
                try SMAppService.mainApp.unregister()
            }
        }
    }
}

@MainActor
final class VirtualDisplayController: ObservableObject {

    @Published private(set) var isEnabled: Bool
    @Published private(set) var resolutionPreset: ResolutionPreset
    @Published private(set) var refreshRate: Double
    @Published private(set) var isDisplayActive: Bool = false
    @Published private(set) var launchAtLogin: Bool
    @Published private(set) var autoStartVirtualDisplay: Bool
    @Published private(set) var autoStartHost: Bool
    @Published private(set) var lastError: String?

    var onDisplayModeUpdated: (() -> Void)?
    var onDisplayAvailabilityChanged: (() -> Void)?

    private let store: DisplayPreferencesStore
    private let displayManager: VirtualDisplayManaging
    private let launchManager: LaunchAtLoginManaging

    var activeDisplaySnapshot: (displayID: CGDirectDisplayID, refreshRate: Double)? {
        guard isDisplayActive, displayManager.isActive, displayManager.displayID != 0 else {
            return nil
        }
        return (displayManager.displayID, refreshRate)
    }

    var statusSummary: String {
        let rateText = "\(RefreshRateValidator.format(refreshRate)) Hz"
        if isDisplayActive {
            return "虚拟屏运行中 · \(resolutionPreset.title) · \(rateText)"
        }
        if isEnabled {
            return "虚拟屏未激活 · \(resolutionPreset.title) · \(rateText)"
        }
        return "虚拟屏未开启（预设：\(resolutionPreset.title) · \(rateText)）"
    }

    init(
        store: DisplayPreferencesStore = DisplayPreferencesStore(),
        displayManager: VirtualDisplayManaging = VirtualDisplayManager(
            displayName: "Mac mini Virtual Display",
            serialNum: 2
        ) { MRDLog.log($0) },
        launchManager: LaunchAtLoginManaging = SystemLaunchAtLoginManager(),
        autoActivateIfConfigured: Bool = true
    ) {
        self.store = store
        self.displayManager = displayManager
        self.launchManager = launchManager
        self.resolutionPreset = store.resolutionPreset
        self.refreshRate = store.refreshRate
        self.autoStartVirtualDisplay = store.autoStartVirtualDisplay
        self.autoStartHost = store.autoStartHost
        self.isEnabled = autoActivateIfConfigured && store.autoStartVirtualDisplay
        self.launchAtLogin = launchManager.status == .enabled

        if isEnabled {
            _ = applyModeToDisplay(preset: resolutionPreset, rate: refreshRate)
        }
    }

    func setEnabled(_ enabled: Bool) {
        let wasEnabled = isEnabled
        let wasActive = isDisplayActive
        isEnabled = enabled
        if enabled {
            if !isDisplayActive {
                _ = applyModeToDisplay(preset: resolutionPreset, rate: refreshRate)
            }
        } else {
            displayManager.teardown()
            isDisplayActive = false
            lastError = nil
        }
        if isEnabled != wasEnabled || isDisplayActive != wasActive {
            onDisplayAvailabilityChanged?()
        }
    }

    func selectResolution(_ preset: ResolutionPreset, activateIfDisabled: Bool = false) {
        if !isEnabled {
            resolutionPreset = preset
            store.resolutionPreset = preset
            if activateIfDisabled {
                setEnabled(true)
            }
            return
        }
        if isDisplayActive && preset == resolutionPreset {
            return
        }
        let wasActive = isDisplayActive
        if applyModeToDisplay(preset: preset, rate: refreshRate) {
            resolutionPreset = preset
            store.resolutionPreset = preset
            if !wasActive && isDisplayActive {
                onDisplayAvailabilityChanged?()
            } else if wasActive {
                onDisplayModeUpdated?()
            }
        }
    }

    func selectRefreshRate(_ hz: Double, activateIfDisabled: Bool = false) {
        guard hz.isFinite, RefreshRateValidator.validRange.contains(hz) else {
            lastError = "刷新率需在 \(Int(RefreshRateValidator.validRange.lowerBound))–\(Int(RefreshRateValidator.validRange.upperBound)) Hz 之间"
            return
        }
        if !isEnabled {
            refreshRate = hz
            store.refreshRate = hz
            if activateIfDisabled {
                setEnabled(true)
            }
            return
        }
        if isDisplayActive && abs(hz - refreshRate) < 0.01 {
            return
        }
        let wasActive = isDisplayActive
        if applyModeToDisplay(preset: resolutionPreset, rate: hz) {
            refreshRate = hz
            store.refreshRate = hz
            if !wasActive && isDisplayActive {
                onDisplayAvailabilityChanged?()
            } else if wasActive {
                onDisplayModeUpdated?()
            }
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try launchManager.setEnabled(enabled)
            let currentStatus = launchManager.status
            launchAtLogin = currentStatus == .enabled
            if enabled && currentStatus == .requiresApproval {
                lastError = "请在「系统设置 → 通用 → 登录项」中允许 Mac Remote Desktop 开机自启"
            } else {
                lastError = nil
            }
        } catch {
            launchAtLogin = launchManager.status == .enabled
            lastError = "登录时自动启动设置失败：\(error.localizedDescription)"
        }
    }

    func setAutoStartVirtualDisplay(_ enabled: Bool) {
        autoStartVirtualDisplay = enabled
        store.autoStartVirtualDisplay = enabled
    }

    func setAutoStartHost(_ enabled: Bool) {
        autoStartHost = enabled
        store.autoStartHost = enabled
    }

    private func applyModeToDisplay(preset: ResolutionPreset, rate: Double) -> Bool {
        if displayManager.isActive {
            let needsChange = VirtualDisplayManager.shouldApplyMode(
                currentWidth: displayManager.currentWidth,
                currentHeight: displayManager.currentHeight,
                currentRefreshRate: displayManager.currentRefreshRate,
                currentHiDPI: displayManager.currentHiDPI,
                targetWidth: preset.width,
                targetHeight: preset.height,
                targetRefreshRate: rate,
                targetHiDPI: preset.hiDPI
            )
            if needsChange {
                let ok = displayManager.updateMode(
                    width: preset.width,
                    height: preset.height,
                    refreshRate: rate,
                    hiDPI: preset.hiDPI
                )
                isDisplayActive = displayManager.isActive
                lastError = ok ? nil : "切换显示模式失败（\(preset.title) @ \(RefreshRateValidator.format(rate)) Hz）"
                return ok
            }
            isDisplayActive = displayManager.isActive
            lastError = nil
            return true
        } else {
            let id = displayManager.ensureDisplay(
                width: preset.width,
                height: preset.height,
                refreshRate: rate,
                hiDPI: preset.hiDPI
            )
            isDisplayActive = (id != nil) && displayManager.isActive
            lastError = isDisplayActive ? nil : "创建虚拟显示器失败，请检查图形会话是否就绪"
            return isDisplayActive
        }
    }
}
