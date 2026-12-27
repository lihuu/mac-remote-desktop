//
//  OnboardingState.swift
//  Hatch
//
//  M1-b 首次运行标记：记录首次引导是否完成以及权限引导卡片的折叠状态。
//  测试宿主（XCTestConfigurationFilePath 存在）下保持惰性：不读不写标准 UserDefaults，
//  改用进程内内存存储，避免污染宿主环境与后续单测。
//

import Foundation

final class OnboardingStateStore {
    enum Keys {
        /// 首次引导是否已完成（布尔；未写入视为 false）
        static let hasCompletedFirstRun = "MRDOnboarding.hasCompletedFirstRun"
        /// 权限引导卡片是否已折叠成一行「权限已就绪 ✓」（布尔；未写入视为 false）
        static let permissionCardCollapsed = "MRDOnboarding.permissionCardCollapsed"
        /// 是否已经弹过系统「屏幕录制」授权请求（布尔；未写入视为 false）
        static let screenRecordingPromptRequested = "MRDOnboarding.screenRecordingPromptRequested"
    }

    /// 默认是否允许落盘到 UserDefaults.standard 的纯函数判定。
    /// 测试宿主必须返回 false，确保 App 在测试里保持惰性。
    static func shouldPersistDefaults(env: [String: String]) -> Bool {
        env["XCTestConfigurationFilePath"] == nil
    }

    private let defaults: UserDefaults?
    private var memory: [String: Bool] = [:]

    /// - Parameters:
    ///   - defaults: 显式注入的 UserDefaults（测试用独立 suite）。
    ///   - forceInMemory: 强制纯内存存储（如测试注入/关闭副作用的 AppState）。
    ///   仅当 `defaults` 为 nil 且未强制内存时，才按环境决定：
    ///   正常运行用 `.standard`，测试宿主退化为纯内存。
    init(defaults: UserDefaults? = nil, forceInMemory: Bool = false) {
        if let defaults {
            self.defaults = defaults
        } else if !forceInMemory && Self.shouldPersistDefaults(env: ProcessInfo.processInfo.environment) {
            self.defaults = .standard
        } else {
            self.defaults = nil
        }
    }

    private func readBool(_ key: String, fallback: Bool) -> Bool {
        if let defaults {
            return defaults.object(forKey: key) as? Bool ?? fallback
        }
        return memory[key] ?? fallback
    }

    private func writeBool(_ value: Bool, key: String) {
        if let defaults {
            defaults.set(value, forKey: key)
        } else {
            memory[key] = value
        }
    }

    /// 首次引导是否尚未完成。
    var isFirstRun: Bool {
        get { !hasCompletedFirstRun }
        set { hasCompletedFirstRun = !newValue }
    }

    /// 首次引导是否已完成；默认 false（全新安装首次运行）。
    var hasCompletedFirstRun: Bool {
        get { readBool(Keys.hasCompletedFirstRun, fallback: false) }
        set { writeBool(newValue, key: Keys.hasCompletedFirstRun) }
    }

    /// 权限引导卡片是否折叠；默认 false（首次运行展开显示）。
    var permissionCardCollapsed: Bool {
        get { readBool(Keys.permissionCardCollapsed, fallback: false) }
        set { writeBool(newValue, key: Keys.permissionCardCollapsed) }
    }

    /// 折叠状态的「显式选择」：nil = 还没有任何一方写过（首次两项都授权时由 AppState 自动折叠一次）。
    var permissionCardCollapsedExplicit: Bool? {
        if let defaults {
            return defaults.object(forKey: Keys.permissionCardCollapsed) as? Bool
        }
        return memory[Keys.permissionCardCollapsed]
    }

    /// 是否已经弹过系统屏幕录制授权请求；弹过之后系统不会再弹，按钮只能跳设置深链。
    var screenRecordingPromptRequested: Bool {
        get { readBool(Keys.screenRecordingPromptRequested, fallback: false) }
        set { writeBool(newValue, key: Keys.screenRecordingPromptRequested) }
    }

    func markFirstRunCompleted() {
        hasCompletedFirstRun = true
    }
}
