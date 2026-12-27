//
//  PermissionCard.swift
//  Hatch
//
//  M1-a 权限引导卡片：权限查询/请求的注入点 + 卡片布局的纯函数判定。
//  测试宿主注入 NoOpPermissionChecker，绝不触碰真实 TCC（否则单测会被权限弹窗污染）。
//

import Foundation
import AppKit
import CoreGraphics
import ApplicationServices

/// 权限引导卡片的两种布局态
enum PermissionCardLayout: Equatable {
    case expanded
    case collapsed

    /// 两项权限都授权且处于折叠态 → 单行「权限已就绪 ✓」；否则始终展开
    static func resolve(isReady: Bool, userCollapsed: Bool) -> PermissionCardLayout {
        (isReady && userCollapsed) ? .collapsed : .expanded
    }
}

/// 系统设置里对应的权限面板
enum PermissionSettingsPane: Equatable {
    case screenRecording
    case accessibility
}

/// 权限查询与请求的注入点
protocol PermissionChecking {
    func screenRecordingGranted() -> Bool
    func accessibilityTrusted() -> Bool
    /// 触发系统「屏幕录制」授权弹窗（阻塞式 API，实现里必须放后台线程）
    func requestScreenRecording()
    /// 带 prompt 触发「辅助功能」授权弹窗，返回调用时的授权状态
    @discardableResult
    func requestAccessibility() -> Bool
    /// 跳转到系统设置对应的权限面板
    func openSettings(_ pane: PermissionSettingsPane)
}

/// 真实系统实现：CGPreflight / AXIsProcessTrusted + 系统授权入口
struct SystemPermissionChecker: PermissionChecking {
    func screenRecordingGranted() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    func accessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    func requestScreenRecording() {
        // 阻塞式 API，必须放后台线程，否则主线程被卡住、界面假死
        DispatchQueue.global(qos: .userInitiated).async {
            _ = CGRequestScreenCaptureAccess()
        }
    }

    @discardableResult
    func requestAccessibility() -> Bool {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    func openSettings(_ pane: PermissionSettingsPane) {
        let urlString: String
        switch pane {
        case .screenRecording:
            urlString = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        case .accessibility:
            urlString = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        }
        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }
}

/// 测试宿主 / 关闭副作用的环境：不查询、不弹窗，恒定为未授权
struct NoOpPermissionChecker: PermissionChecking {
    func screenRecordingGranted() -> Bool { false }
    func accessibilityTrusted() -> Bool { false }
    func requestScreenRecording() {}
    @discardableResult
    func requestAccessibility() -> Bool { false }
    func openSettings(_ pane: PermissionSettingsPane) {}
}

/// NotificationCenter 观察令牌的持有盒：AppState 释放时自动摘掉观察者，
/// 避免在 @MainActor 类的 deinit 里碰隔离状态。
final class NotificationTokenBox: @unchecked Sendable {
    private var token: NSObjectProtocol?

    func store(_ token: NSObjectProtocol) {
        self.token = token
    }

    deinit {
        if let token {
            NotificationCenter.default.removeObserver(token)
        }
    }
}
