//
//  App.swift
//  MacRemoteDesktop
//
//  应用入口（菜单栏常驻 + 按需主窗口）+ 全局配置 + 应用状态 + Bonjour 发现。
//  被控端/主控端的所有网络与采集细节分别放在 HostSession / ClientSession 中。
//

import SwiftUI
import AppKit
import Network
import CoreGraphics
import CoreMedia
import os

// MARK: - 测试宿主隔离桩

private final class NoOpVirtualDisplayManager: VirtualDisplayManaging {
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

private struct NoOpLaunchAtLoginManager: LaunchAtLoginManaging {
    var status: LaunchAtLoginStatus = .disabled
    func setEnabled(_ enabled: Bool) throws {}
}

// MARK: - 主窗口控制器（按需创建，关闭即退回纯菜单栏驻留）

@MainActor
final class MainWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private weak var appState: AppState?

    static func makeWindow(contentViewController: NSViewController, delegate: NSWindowDelegate?) -> NSWindow {
        let newWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        newWindow.title = "Hatch"
        newWindow.minSize = NSSize(width: 1000, height: 680)
        // 手动创建的 NSWindow 默认不含 .fullScreenPrimary，会导致左上角绿灯显示为「+」缩放而不是原生全屏
        newWindow.collectionBehavior.insert(.fullScreenPrimary)
        newWindow.isReleasedWhenClosed = false
        newWindow.contentViewController = contentViewController
        newWindow.delegate = delegate
        newWindow.center()
        return newWindow
    }

    func show(appState: AppState) {
        self.appState = appState
        NSApp.setActivationPolicy(.regular)
        // LSUIElement 应用动态切到 .regular 时，部分系统版本不会自动拉取新图标，显式同步到 DockTile
        if let appIcon = Bundle.main.image(forResource: "AppIcon") {
            NSApp.applicationIconImage = appIcon
            NSApp.dockTile.display()
        }
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }

        let hosting = NSHostingController(rootView: ContentView().environmentObject(appState))
        let newWindow = Self.makeWindow(contentViewController: hosting, delegate: self)
        newWindow.makeKeyAndOrderFront(nil)
        self.window = newWindow
        NSApp.activate()
    }

    func windowWillClose(_ notification: Notification) {
        appState?.handleMainWindowClosed()
        NSApp.setActivationPolicy(.accessory)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    lazy var appState: AppState = AppState.makeRuntimeDefault()
    private lazy var windowController = MainWindowController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            return
        }
        appState.performStartupActionsIfNeeded { [weak self] in
            self?.openMainWindow()
        }
    }

    func openMainWindow() {
        windowController.show(appState: appState)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            openMainWindow()
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        if appState.mode == .host {
            appState.endHost()
        }
    }
}

// MARK: - CLI 临时配对码入口（供 SSH 无屏场景调用）

enum PairingCLI {
    @discardableResult
    static func handle(
        arguments: [String],
        store: PairingCodeStoring = FilePairingCodeStore(),
        output: (String) -> Void = { print($0) }
    ) -> Bool {
        guard arguments.contains("--pairing-code") || arguments.contains("-pairing-code") else {
            return false
        }
        let generated = store.generateCode(ttlSeconds: 120)
        let formatted = AuthCrypto.formattedSASCode(generated.code)
        output("临时配对码：\(generated.code)（显示：\(formatted)）")
        output("有效期：120 秒（单次使用或过期后自动失效）")
        return true
    }
}

// MARK: - 首次配对弹窗 & 已信任设备独立面板

@MainActor
private final class PairingApprovalWindowController: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private var activeRequestID: UUID?
    private weak var appState: AppState?

    func show(request: PairingApprovalRequest, appState: AppState) {
        closeIfNeeded(matchingID: nil)
        self.appState = appState
        self.activeRequestID = request.id

        let view = PairingApprovalModalView(request: request) { [weak self] approved in
            self?.appState?.respondToPairingApproval(approved: approved)
        }
        let hosting = NSHostingController(rootView: view)
        let newPanel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 260),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        newPanel.title = "安全连接确认"
        newPanel.level = .floating
        newPanel.isFloatingPanel = true
        newPanel.isReleasedWhenClosed = false
        newPanel.contentViewController = hosting
        newPanel.delegate = self
        newPanel.center()
        newPanel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.panel = newPanel
    }

    func closeIfNeeded(matchingID: UUID?) {
        if let matchingID, matchingID != activeRequestID {
            return
        }
        activeRequestID = nil
        panel?.delegate = nil
        panel?.close()
        panel = nil
    }

    func windowWillClose(_ notification: Notification) {
        if activeRequestID != nil {
            activeRequestID = nil
            appState?.respondToPairingApproval(approved: false)
        }
        panel = nil
    }
}

@MainActor
private final class TrustedPeersWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?

    func show(appState: AppState) {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let hosting = NSHostingController(rootView: TrustedPeersManageView(app: appState))
        let newWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 460),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        newWindow.title = "安全与已信任设备"
        newWindow.minSize = NSSize(width: 500, height: 380)
        newWindow.isReleasedWhenClosed = false
        newWindow.contentViewController = hosting
        newWindow.delegate = self
        newWindow.center()
        newWindow.makeKeyAndOrderFront(nil)
        self.window = newWindow
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
    }
}

// MARK: - 应用入口

@main
enum AppEntry {
    static func main() {
        if PairingCLI.handle(arguments: CommandLine.arguments) {
            Foundation.exit(0)
        }
        RemoteDesktopApp.main()
    }
}

struct RemoteDesktopApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            MRDLog.log("app init, MRD_MODE=\(ProcessInfo.processInfo.environment["MRD_MODE"] ?? "nil")")
        }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarContentView(
                app: appDelegate.appState,
                virtualDisplay: appDelegate.appState.virtualDisplay,
                onOpenMainWindow: { appDelegate.openMainWindow() }
            )
        } label: {
            MenuBarLabelView(
                app: appDelegate.appState,
                virtualDisplay: appDelegate.appState.virtualDisplay
            )
        }
        .menuBarExtraStyle(.menu)
    }
}

private struct MenuBarLabelView: View {
    @ObservedObject var app: AppState
    @ObservedObject var virtualDisplay: VirtualDisplayController

    var body: some View {
        let hasError = app.errorText != nil || virtualDisplay.lastError != nil || app.waitingForPermission
        Image(systemName: hasError ? "display.trianglebadge.exclamationmark" : "display")
    }
}

private struct MenuBarContentView: View {
    @ObservedObject var app: AppState
    @ObservedObject var virtualDisplay: VirtualDisplayController
    let onOpenMainWindow: () -> Void

    var body: some View {
        Text(app.hostMenuStatusSummary)
        Text(virtualDisplay.statusSummary)

        if let error = app.errorText ?? virtualDisplay.lastError {
            Text("提示：\(error)")
        }

        Divider()

        Toggle(
            "开启被控端共享",
            isOn: Binding(
                get: { app.mode == .host },
                set: { enabled in
                    if enabled {
                        app.beginHost()
                    } else {
                        app.endHost()
                    }
                }
            )
        )
        .disabled(app.mode == .client)

        if app.waitingForPermission {
            Button("打开屏幕录制设置…") {
                app.openScreenRecordingSettings()
            }
        }

        if app.mode == .client {
            Button("断开当前远程连接") {
                app.activeClient?.disconnect()
            }
            if app.captureSystemHotkeys && !app.clientAccessibilityTrusted {
                Button("授权「辅助功能」以接管系统快捷键…") {
                    app.requestClientAccessibilityForHotkeys()
                }
            }
        }

        Divider()

        let hostOnlyDisabled = !AppState.canEditHostOnlyMenuSettings(mode: app.mode)
        let clientOnlyDisabled = !AppState.canEditClientOnlyMenuSettings(mode: app.mode)

        if hostOnlyDisabled {
            Text("虚拟桌面（仅被控端本机生效）")
        }

        Toggle(
            "启用虚拟桌面",
            isOn: Binding(
                get: { virtualDisplay.isEnabled },
                set: { virtualDisplay.setEnabled($0) }
            )
        )
        .disabled(hostOnlyDisabled)

        Text("虚拟桌面分辨率")
        ForEach(ResolutionPreset.allCases) { preset in
            Toggle(
                preset.title,
                isOn: Binding(
                    get: { virtualDisplay.isEnabled && virtualDisplay.resolutionPreset == preset },
                    set: { _ in virtualDisplay.selectResolution(preset, activateIfDisabled: true) }
                )
            )
            .disabled(hostOnlyDisabled)
        }

        Text("虚拟桌面刷新率")
        ForEach(RefreshRateValidator.presets, id: \.self) { hz in
            Toggle(
                "\(RefreshRateValidator.format(hz)) Hz",
                isOn: Binding(
                    get: { virtualDisplay.isEnabled && abs(virtualDisplay.refreshRate - hz) < 0.01 },
                    set: { _ in virtualDisplay.selectRefreshRate(hz, activateIfDisabled: true) }
                )
            )
            .disabled(hostOnlyDisabled)
        }

        if virtualDisplay.isEnabled && !RefreshRateValidator.isPreset(virtualDisplay.refreshRate) {
            Toggle(
                "自定义：\(RefreshRateValidator.format(virtualDisplay.refreshRate)) Hz",
                isOn: .constant(true)
            )
            .disabled(hostOnlyDisabled)
        }

        Button("自定义刷新率…") {
            promptCustomRefreshRate()
        }
        .disabled(hostOnlyDisabled)

        Divider()

        Menu("体验开关") {
            Text(clientOnlyDisabled ? "主控端选项（当前为被控端，由主控端决定）" : "主控端选项")
            Toggle(
                "高频鼠标（关闭合并）",
                isOn: Binding(
                    get: { app.uncoalescedMouse },
                    set: { app.setUncoalescedMouse($0) }
                )
            )
            .disabled(clientOnlyDisabled)
            Toggle(
                "静止时保持推流（1Hz）",
                isOn: Binding(
                    get: { app.constantFPS },
                    set: { app.setConstantFPS($0) }
                )
            )
            .disabled(clientOnlyDisabled)
            .help("静止画面每秒补发一帧，只为保留延迟采样；重复帧不会让画面更流畅，按刷新率补帧反而会挤掉真实画面变化")
            Toggle(
                "接管系统快捷键（⌘Space / ⌘Tab）",
                isOn: Binding(
                    get: { app.captureSystemHotkeys },
                    set: { app.setCaptureSystemHotkeys($0) }
                )
            )
            .disabled(clientOnlyDisabled)
            Toggle(
                "显示实时监控浮窗",
                isOn: Binding(
                    get: { app.showStatsOverlay },
                    set: { app.setShowStatsOverlay($0) }
                )
            )
            .disabled(clientOnlyDisabled)
            Toggle(
                "播放远程声音",
                isOn: Binding(
                    get: { !app.audioMuted },
                    set: { app.setAudioMuted(!$0) }
                )
            )
            .disabled(clientOnlyDisabled)
            Toggle(
                "显示画面悬浮控制栏",
                isOn: Binding(
                    get: { app.showStreamToolbar },
                    set: { app.setShowStreamToolbar($0) }
                )
            )
            .disabled(clientOnlyDisabled)

            Divider()

            Text(hostOnlyDisabled ? "被控端选项（当前为主控端，仅被控端生效）" : "被控端选项")
            Toggle(
                "推流时静音被控端扬声器",
                isOn: Binding(
                    get: { app.muteHostAudio },
                    set: { app.setMuteHostAudio($0) }
                )
            )
            .disabled(hostOnlyDisabled)
        }

        Menu("安全配置") {
            Text("本机指纹：\(app.localFingerprint)")
            Toggle(
                "加密传输（AES-GCM · 任一端开启即生效）",
                isOn: Binding(
                    get: { app.encryptTransport },
                    set: { app.setEncryptTransport($0) }
                )
            )
            Button("生成 6 位临时配对码…") {
                let result = app.generateTemporaryPairingCode()
                NSApp.activate()
                let alert = NSAlert()
                alert.messageText = "临时配对码（2 分钟内单次有效）"
                alert.informativeText = "在主控端输入以下 6 位数字即可完成首次授权：\n\n\(AuthCrypto.formattedSASCode(result.code))"
                alert.alertStyle = .informational
                alert.addButton(withTitle: "好")
                alert.runModal()
            }
            .disabled(hostOnlyDisabled)
            Button("管理已信任设备（\(app.trustedPeers.count)）…") {
                app.openTrustedPeersManager()
            }
        }

        Menu("启动配置") {
            Toggle(
                "登录时自动启动",
                isOn: Binding(
                    get: { virtualDisplay.launchAtLogin },
                    set: { virtualDisplay.setLaunchAtLogin($0) }
                )
            )
            Toggle(
                "启动时自动开启虚拟桌面",
                isOn: Binding(
                    get: { virtualDisplay.autoStartVirtualDisplay },
                    set: { virtualDisplay.setAutoStartVirtualDisplay($0) }
                )
            )
            Toggle(
                "启动时自动开启被控端共享",
                isOn: Binding(
                    get: { virtualDisplay.autoStartHost },
                    set: { virtualDisplay.setAutoStartHost($0) }
                )
            )
        }

        Divider()

        Button("打开主界面…") {
            onOpenMainWindow()
        }

        Button("退出 Hatch") {
            NSApplication.shared.terminate(nil)
        }
        .keyboardShortcut("q")
    }

    private func promptCustomRefreshRate() {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "自定义刷新率"
        alert.informativeText = "请输入刷新率（\(Int(RefreshRateValidator.validRange.lowerBound))–\(Int(RefreshRateValidator.validRange.upperBound)) Hz），例如 75、144 或 119.98："
        alert.alertStyle = .informational
        alert.addButton(withTitle: "应用")
        alert.addButton(withTitle: "取消")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.stringValue = RefreshRateValidator.format(virtualDisplay.refreshRate)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard let parsed = RefreshRateValidator.parse(field.stringValue) else {
            let invalid = NSAlert()
            invalid.messageText = "刷新率无效"
            invalid.informativeText = "请输入 \(Int(RefreshRateValidator.validRange.lowerBound)) 到 \(Int(RefreshRateValidator.validRange.upperBound)) 之间的数字。"
            invalid.alertStyle = .warning
            invalid.addButton(withTitle: "好")
            invalid.runModal()
            return
        }
        virtualDisplay.selectRefreshRate(parsed, activateIfDisabled: true)
    }
}

// MARK: - 全局可调参数
//
// 这里集中了所有需要微调的常量：码率、帧率、分片大小、关键帧间隔。
// 想改画质/延迟，优先动这里。
enum Config {
    static var appVersionLabel: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "v\(short) (\(build))"
    }

    /// Bonjour 服务类型（Info.plist 的 NSBonjourServices 必须包含 "_macrd._tcp"）
    static let serviceType = "_macrd._tcp"
    /// 控制通道 TCP 端口（键鼠事件、心跳）
    static let controlPort: UInt16 = 59100
    /// 视频通道 TCP 端口（HEVC / ProRes 流）
    static let videoPort: UInt16 = 59101
    /// 文件传输 TCP 端口（拖放文件/文件夹流式传输）
    static let filePort: UInt16 = 59102
    /// 音频通道 TCP 端口（48kHz 裸 PCM 独立流，避免被视频大帧队头阻塞）
    static let audioPort: UInt16 = 59103

    /// 视频包魔数 "MRD1"，用来快速丢弃非法/串线数据报
    static let magic: UInt32 = 0x4D52_4431
    /// 自定义包头长度（字节）
    static let headerSize = 28

    /// 默认目标帧率上限（无法读取屏幕刷新率时的回退值）
    static let targetFPS: Int32 = 60
    /// 码率上下限（bps）：提高上限到 320Mbps 以免 4K120 / 5K60 / 6K60 HEVC 被静默降码率
    static let minBitrate = 25_000_000
    static let maxBitrate = 320_000_000
    /// 心跳间隔（秒），用于估算两端时钟偏移和 RTT
    static let pingInterval: TimeInterval = 0.5
}

// MARK: - 轻量异步文件日志
//
// 系统统一日志在部分环境下抓不到 NSLog，这里同时写一份到
// ~/Library/Logs/MacRemoteDesktop.log，排查权限/网络问题时可直接 tail。
// 写入与格式化全部分发到后台 utility 队列并复用文件句柄，避免阻塞键鼠热路径与 CGEventTap 回调。
enum MRDLog {
    private static let ioQueue = DispatchQueue(label: "com.macrd.log.io", qos: .utility)
    private static let logger = Logger(subsystem: "com.macrd.remotedesktop", category: "app")
    private static var fileHandle: FileHandle?
    private static let fileURL: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("MacRemoteDesktop.log")
    }()

    static func formatTimestamp(seconds: time_t, micros: Int32) -> String {
        var secs = seconds
        var tmValue = tm()
        localtime_r(&secs, &tmValue)
        return String(
            format: "%04d-%02d-%02d %02d:%02d:%02d.%03d",
            tmValue.tm_year + 1900,
            tmValue.tm_mon + 1,
            tmValue.tm_mday,
            tmValue.tm_hour,
            tmValue.tm_min,
            tmValue.tm_sec,
            micros / 1000
        )
    }

    static func log(_ message: @autoclosure () -> String) {
        let text = message()
        var tv = timeval()
        gettimeofday(&tv, nil)
        ioQueue.async {
            let line = "[\(formatTimestamp(seconds: tv.tv_sec, micros: tv.tv_usec))] \(text)\n"
            logger.notice("\(text, privacy: .public)")
            if let data = line.data(using: .utf8) {
                if fileHandle == nil {
                    if !FileManager.default.fileExists(atPath: fileURL.path) {
                        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
                    }
                    fileHandle = try? FileHandle(forWritingTo: fileURL)
                    _ = try? fileHandle?.seekToEnd()
                }
                if let handle = fileHandle {
                    do {
                        try handle.write(contentsOf: data)
                    } catch {
                        try? handle.close()
                        fileHandle = nil
                    }
                }
            }
            fputs(line, stdout)
        }
    }
}

// MARK: - 画质档位

/// 采集分辨率档位。切换支持热更新采集流（不中断音频与网络），主控端会自动收到新的参数集。
enum CaptureProfile: String, CaseIterable, Identifiable {
    case native   // 面板原生像素（4K/5K/6K/8K 原生，最高 7680 宽）
    case qhd      // 2560 宽（省像素，延迟更低）
    case fullHD   // 1920 宽（最低延迟/最低带宽）

    var id: String { rawValue }

    var maxWidth: Int {
        switch self {
        case .native: return 7680
        case .qhd: return 2560
        case .fullHD: return 1920
        }
    }

    var title: String {
        switch self {
        case .native: return "原生"
        case .qhd: return "2K 省流"
        case .fullHD: return "1080p"
        }
    }

    /// 读取上次选择（默认 4K 原生）
    static var saved: CaptureProfile {
        CaptureProfile(rawValue: UserDefaults.standard.string(forKey: "MRDCaptureProfile") ?? "") ?? .native
    }

    static func save(_ profile: CaptureProfile) {
        UserDefaults.standard.set(profile.rawValue, forKey: "MRDCaptureProfile")
    }
}

/// 编码画质模式：对比 4:2:0 FullRange 高码、4:4:4 全色度、ProRes 422 Proxy 与雷雳专享 ProRes 4444。
enum CodecPreset: String, CaseIterable, Identifiable {
    case hevcHigh      // HEVC 4:2:0 FullRange (~100Mbps@4K60)
    case hevc444       // HEVC Main 4:4:4 FullRange (~110Mbps@4K60，消除彩色文字发虚)
    case proResProxy   // Apple ProRes 422 Proxy (~4.5ms 极速帧内硬编)
    case proRes4444    // Apple ProRes 4444 (~6.5ms 真 4:4:4 无色度损失，适合雷雳网桥)

    var id: String { rawValue }

    var isProRes: Bool {
        self == .proResProxy || self == .proRes4444
    }

    /// 广色域（P3）只在「我们完全掌控 RGB→YCbCr 转换」或「帧内、无色度抽样」的档位上开放：
    /// `hevc444` 的 4:4:4 转换由我们自己的 Metal kernel 完成，标签与像素同源；
    /// `proRes4444` 是帧内 4:4:4，VT 直接编码 BGRA 且不引入运动补偿。
    /// `hevcHigh`(420f) 与 `proResProxy`(422) 的 RGB→YUV 由 SCK/VT 内部完成，
    /// 无法保证它们真的按 P3 转换，开启后可能「像素 709、标签 P3」→ 明显过饱和，所以强制不生效。
    var supportsWideGamut: Bool {
        switch self {
        case .hevc444, .proRes4444: return true
        case .hevcHigh, .proResProxy: return false
        }
    }

    var requiresThunderboltBridge: Bool {
        self == .proRes4444
    }

    var cmCodecType: CMVideoCodecType {
        switch self {
        case .hevcHigh, .hevc444: return kCMVideoCodecType_HEVC
        case .proResProxy: return kCMVideoCodecType_AppleProRes422Proxy
        case .proRes4444: return kCMVideoCodecType_AppleProRes4444
        }
    }

    var title: String {
        switch self {
        case .hevcHigh: return "4:2:0 高码"
        case .hevc444: return "4:4:4 锐利"
        case .proResProxy: return "ProRes 极速"
        case .proRes4444: return "ProRes 4444"
        }
    }

    var bitsPerPixel: Double {
        switch self {
        case .hevcHigh: return 0.20
        case .hevc444: return 0.22
        case .proResProxy: return 0.60
        case .proRes4444: return 2.20
        }
    }

    var keyFrameIntervalSeconds: Int {
        switch self {
        case .hevcHigh, .hevc444: return 3
        case .proResProxy, .proRes4444: return 1
        }
    }

    static var saved: CodecPreset {
        CodecPreset(rawValue: UserDefaults.standard.string(forKey: "MRDCodecPreset") ?? "") ?? .hevc444
    }

    static func save(_ preset: CodecPreset) {
        UserDefaults.standard.set(preset.rawValue, forKey: "MRDCodecPreset")
    }
}

// MARK: - 基础模型

struct StreamStats: Equatable {
    /// 真实呈现帧率的上界 = min(入队帧率, 屏幕刷新率)。每个刷新周期最多呈现一帧。
    var fps: Double = 0
    /// 塞进显示层的帧率（入队成功数）：可能高于刷新率，高出的部分不会上屏
    var fpsEnqueued: Double = 0
    /// 屏幕真实刷新率（CADisplayLink 的 vsync 频率）
    var displayHz: Double = 0
    /// 组帧成功帧率（旧口径，留作对比：与 fps 差得多说明卡在渲染/解码侧）
    var fpsReceived: Double = 0
    /// 本统计窗口丢掉的帧：链不连续 + 渲染层拒收 + 无 layer
    var droppedFrames: Int = 0
    /// 端到端：采集 → 主控端收到（窗口内 p50）
    var latencyMs: Double = 0
    var latencyP95: Double = 0
    var latencyP99: Double = 0
    /// 其中：被控端编码耗时（窗口内 p50）
    var encodeMs: Double = 0
    /// 其中：编码完成 → 主控端收到（网络 + 排队，窗口内 p50）
    var netMs: Double = 0
    var mbps: Double = 0
    var width: Int = 0
    var height: Int = 0
    var route: String = ""
    // 被控端上报的采集/编码积压遥测（hostStats）
    /// VideoToolbox 内部排队等待编码的帧数
    var hostPending: Int = 0
    /// 已提交、还没等到编码回调的帧数
    var hostInFlight: Int = 0
    /// 被控端因提交侧积压丢掉采集帧的累计数
    var hostDropped: Int = 0
    /// 被控端实际编码出帧率
    var hostFPS: Double = 0
    /// 被控端进程 CPU 占比与物理内存足迹（MiB）
    var hostCPUPercent: Double = 0
    var hostMemoryMB: Double = 0
    /// 主控端进程 CPU 占比与物理内存足迹（MiB）
    var clientCPUPercent: Double = 0
    var clientMemoryMB: Double = 0
}

struct DiscoveredHost: Identifiable {
    let id: String
    let name: String
    let endpoint: NWEndpoint
}

enum RDError: LocalizedError {
    case noDisplay
    case screenPermission
    case encoderCreate(OSStatus)
    case portBusy(UInt16)

    var errorDescription: String? {
        switch self {
        case .noDisplay:
            return "没有找到可捕获的显示器。"
        case .screenPermission:
            return "屏幕录制权限被拒绝。\n请到 系统设置 → 隐私与安全性 → 屏幕录制 中勾选本 App，然后完全退出并重新打开。"
        case .encoderCreate(let status):
            return "创建 HEVC 硬件编码器失败（\(status)）。请确认本机支持 HEVC 硬编（Apple Silicon / T2 机型均可）。"
        case .portBusy(let port):
            return "端口 \(port) 已被占用，请先关闭占用该端口的程序。"
        }
    }
}

// MARK: - 跨队列安全读取常驻虚拟屏快照

private final class PersistentDisplaySnapshotBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: HostSession.PersistentDisplaySnapshot?

    func set(_ newValue: HostSession.PersistentDisplaySnapshot?) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> HostSession.PersistentDisplaySnapshot? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class BoolStateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool

    init(_ initial: Bool) {
        self.value = initial
    }

    func set(_ newValue: Bool) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// 独立承载高频（1Hz）刷新的监控统计，避免每秒触发 `AppState.objectWillChange`
/// 导致菜单栏 `MenuBarExtra` 子菜单频繁重建抖动以及画布视图每秒无意义重绘。
@MainActor
final class StreamStatsModel: ObservableObject {
    @Published var stats = StreamStats()
}

// MARK: - 应用状态

/// 单一数据源：SwiftUI 只观察它。
/// 所有 @Published 的写入都保证在主线程。
@MainActor
final class AppState: ObservableObject, @unchecked Sendable {

    enum Mode: Equatable { case idle, host, client }

    nonisolated static func canEditHostOnlyMenuSettings(mode: Mode) -> Bool {
        mode != .client
    }

    nonisolated static func canEditClientOnlyMenuSettings(mode: Mode) -> Bool {
        mode != .host
    }

    struct StartupActionPlan: Equatable {
        let openWindow: Bool
        let startVirtualDisplay: Bool
        let startHost: Bool
        let startClient: Bool
        let manualClientHost: String?
    }

    @Published var mode: Mode = .idle
    @Published var statusLine = ""
    @Published var errorText: String?
    @Published var discovered: [DiscoveredHost] = []
    @Published var connectingTo: String?
    @Published var connectedTo: String?
    let statsModel = StreamStatsModel()
    var stats: StreamStats {
        get { statsModel.stats }
        set { statsModel.stats = newValue }
    }
    @Published var hostPeers = 0
    @Published var hostBridgeReady = false
    @Published var browseIssue: String?
    @Published var captureProfile: CaptureProfile = CaptureProfile.saved
    @Published var codecPreset: CodecPreset = CodecPreset.saved
    @Published var waitingForPermission = false
    @Published var uncoalescedMouse: Bool
    /// 被控端停在 Windows 登录界面：需要用户在客户端里填账号密码。
    @Published var clientLoginRequired = false
    @Published var clientLoginError: String?
    @Published var clientLoginInFlight = false
    @Published var clientSavedLogin: SavedWindowsCredential?
    @Published var clientLoginPeerKey: String?

    @Published var constantFPS: Bool
    @Published var captureSystemHotkeys: Bool
    @Published var showStatsOverlay: Bool
    /// 被控端目标帧率覆盖：0 = 默认（沿用 ≤60 的原有行为），仅 0/90/120/144 合法
    @Published var targetFPSOverride: Int
    /// 被控端广色域（Display P3）开关：默认关 = BT.709，与历史行为一致
    @Published var wideGamut: Bool
    /// 主控端远程音频静音开关
    @Published var audioMuted: Bool
    /// 主控端右上角悬浮控制栏开关（默认关，避免遮挡远端菜单栏）
    @Published var showStreamToolbar: Bool
    /// 被控端有远程音频连接时自动静音被控端本机扬声器（默认开）
    @Published var muteHostAudio: Bool
    @Published var hotkeyTapActive: Bool = false
    @Published var clientAccessibilityTrusted: Bool = true
    /// M1-b：是否为首次运行（首次引导尚未完成）。由 `OnboardingStateStore` 持久化。
    @Published private(set) var isFirstRun: Bool
    /// M1-b：权限引导卡片折叠状态；写入时同步持久化，供 M1-a 首页卡片使用。
    @Published var permissionCardCollapsed: Bool {
        didSet {
            guard permissionCardCollapsed != oldValue else { return }
            onboardingStore.permissionCardCollapsed = permissionCardCollapsed
        }
    }
    /// M1-a：权限引导卡片的实时数据源。初值取自注入的 PermissionChecking，
    /// 每次 App 激活 / 授权弹窗返回都重新查询。不复用 clientAccessibilityTrusted（它初值是 true）。
    @Published private(set) var screenRecordingGranted: Bool
    @Published private(set) var accessibilityGranted: Bool
    @Published var fileTransfer = FileTransferState()
    @Published var encryptTransport: Bool
    @Published var trustedPeers: [TrustedPeerRecord] = []
    @Published var localFingerprint: String = ""
    @Published var activePairingCode: (code: String, expiresAt: Date)?
    @Published var pendingHostApproval: PairingApprovalRequest?
    @Published var clientPairingPrompt: ClientPairingPrompt?
    @Published var clientPairingError: String?

    let virtualDisplay: VirtualDisplayController
    private let tuningStore: StreamTuningStore
    private let onboardingStore: OnboardingStateStore
    private let permissionChecker: PermissionChecking
    private let activationToken = NotificationTokenBox()
    private let identityStore: DeviceIdentityStoring
    private let trustedPeerStore: TrustedPeerStoring
    private let pairingCodeStore: PairingCodeStoring
    private let windowsCredentialStore: WindowsCredentialStoring
    private var securityPreferences: SecurityPreferencesStore
    private let encryptTransportBox: BoolStateBox
    private var clientLoginAutoTriggered = false
    private var pendingLoginSave: (peerKey: String, credential: SavedWindowsCredential?)?
    private lazy var approvalWindowController = PairingApprovalWindowController()
    private lazy var trustedPeersWindowController = TrustedPeersWindowController()
    private var pairingCodeClearTimer: Timer?

    private(set) var activeClient: ClientSession?
    private var hostSession: HostSession?
    private var browser: HostBrowser?
    private var autoConnectAttempted = false
    private var permissionTimer: Timer?
    private var browserRetryTimer: Timer?
    private var startupExecuted = false
    private let enableSideEffects: Bool
    private let snapshotBox = PersistentDisplaySnapshotBox()

    var hostMenuStatusSummary: String {
        switch mode {
        case .host:
            if waitingForPermission {
                return "被控端：缺少屏幕录制权限"
            }
            return hostPeers > 0
                ? "被控端：推流中（\(hostPeers) 台连接）"
                : "被控端：待机中（0 台连接）"
        case .client:
            return "主控端：\(connectedTo ?? "搜索/连接中")"
        case .idle:
            return "被控端：未开启"
        }
    }

    static func makeRuntimeDefault() -> AppState {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            let suiteName = "com.macrd.remotedesktop.testhost"
            let defaults = UserDefaults(suiteName: suiteName) ?? .standard
            defaults.removePersistentDomain(forName: suiteName)
            let controller = VirtualDisplayController(
                store: DisplayPreferencesStore(defaults: defaults),
                displayManager: NoOpVirtualDisplayManager(),
                launchManager: NoOpLaunchAtLoginManager(),
                autoActivateIfConfigured: false
            )
            return AppState(
                virtualDisplay: controller,
                tuningStore: StreamTuningStore(defaults: defaults),
                identityStore: InMemoryDeviceIdentityStore(),
                trustedPeerStore: InMemoryTrustedPeerStore(),
                pairingCodeStore: InMemoryPairingCodeStore(),
                windowsCredentialStore: InMemoryWindowsCredentialStore(),
                securityPreferences: SecurityPreferencesStore(defaults: defaults),
                enableSideEffects: false
            )
        }
        let controller = VirtualDisplayController(autoActivateIfConfigured: false)
        return AppState(virtualDisplay: controller, enableSideEffects: true)
    }

    init(
        virtualDisplay: VirtualDisplayController,
        tuningStore: StreamTuningStore = StreamTuningStore(),
        identityStore: DeviceIdentityStoring? = nil,
        trustedPeerStore: TrustedPeerStoring? = nil,
        pairingCodeStore: PairingCodeStoring? = nil,
        windowsCredentialStore: WindowsCredentialStoring? = nil,
        securityPreferences: SecurityPreferencesStore? = nil,
        onboardingStore: OnboardingStateStore? = nil,
        permissionChecker: PermissionChecking? = nil,
        enableSideEffects: Bool = true
    ) {
        let useInMemorySecurity = !enableSideEffects || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let resolvedOnboarding = onboardingStore ?? OnboardingStateStore(forceInMemory: !enableSideEffects)
        // 测试宿主 / 无副作用环境用 NoOp：不查真实 TCC、不弹权限框
        let resolvedPermissions = permissionChecker ?? (useInMemorySecurity ? NoOpPermissionChecker() : SystemPermissionChecker())
        let resolvedIdentity = identityStore ?? (useInMemorySecurity ? InMemoryDeviceIdentityStore() : FileDeviceIdentityStore())
        let resolvedTrustedPeers = trustedPeerStore ?? (useInMemorySecurity ? InMemoryTrustedPeerStore() : FileTrustedPeerStore())
        let resolvedPairingCodes = pairingCodeStore ?? (useInMemorySecurity ? InMemoryPairingCodeStore() : FilePairingCodeStore())
        let resolvedWinCreds = windowsCredentialStore ?? (useInMemorySecurity ? InMemoryWindowsCredentialStore() : KeychainWindowsCredentialStore())
        let resolvedSecurityPrefs = securityPreferences ?? SecurityPreferencesStore()

        self.virtualDisplay = virtualDisplay
        self.tuningStore = tuningStore
        self.onboardingStore = resolvedOnboarding
        self.permissionChecker = resolvedPermissions
        self.identityStore = resolvedIdentity
        self.trustedPeerStore = resolvedTrustedPeers
        self.pairingCodeStore = resolvedPairingCodes
        self.windowsCredentialStore = resolvedWinCreds
        self.securityPreferences = resolvedSecurityPrefs
        self.encryptTransport = resolvedSecurityPrefs.encryptTransport
        self.encryptTransportBox = BoolStateBox(resolvedSecurityPrefs.encryptTransport)
        self.uncoalescedMouse = tuningStore.uncoalescedMouse
        self.constantFPS = tuningStore.constantFPS
        self.captureSystemHotkeys = tuningStore.captureSystemHotkeys
        self.showStatsOverlay = tuningStore.showStatsOverlay
        self.targetFPSOverride = tuningStore.targetFPSOverride
        self.wideGamut = tuningStore.wideGamut
        self.audioMuted = tuningStore.audioMuted
        self.showStreamToolbar = tuningStore.showStreamToolbar
        self.muteHostAudio = tuningStore.muteHostAudio
        self.isFirstRun = resolvedOnboarding.isFirstRun
        let screenGranted = resolvedPermissions.screenRecordingGranted()
        let axGranted = resolvedPermissions.accessibilityTrusted()
        self.screenRecordingGranted = screenGranted
        self.accessibilityGranted = axGranted
        let initiallyReady = screenGranted && axGranted
        if let explicit = resolvedOnboarding.permissionCardCollapsedExplicit {
            self.permissionCardCollapsed = explicit
        } else {
            // 首次两项都已授权 → 直接折叠成一行并写回，不留一次多余的展开
            self.permissionCardCollapsed = initiallyReady
            if initiallyReady { resolvedOnboarding.permissionCardCollapsed = true }
        }
        self.enableSideEffects = enableSideEffects
        self.snapshotBox.set(virtualDisplay.activeDisplaySnapshot)
        self.localFingerprint = resolvedIdentity.fingerprint()
        self.trustedPeers = resolvedTrustedPeers.allPeers()

        virtualDisplay.onDisplayModeUpdated = { [weak self] in
            self?.syncPersistentDisplaySnapshot(notifyHost: true)
        }
        virtualDisplay.onDisplayAvailabilityChanged = { [weak self] in
            self?.syncPersistentDisplaySnapshot(notifyHost: true)
        }
        // M1-a：回到 App 时重新查询权限（在系统设置里授权后回到 App 立刻变 ✅，无需重启）
        if enableSideEffects {
            let token = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshPermissions()
                }
            }
            activationToken.store(token)
        }
    }

    /// 标记首次引导已完成，并在本次会话内同步状态。
    func markFirstRunCompleted() {
        onboardingStore.markFirstRunCompleted()
        isFirstRun = false
    }

    // MARK: 权限引导卡片（M1-a）

    var permissionsReady: Bool { screenRecordingGranted && accessibilityGranted }

    /// 两项都授权且折叠过 → 单行「权限已就绪 ✓」；权限被收回时自动回到展开态
    var permissionCardLayout: PermissionCardLayout {
        PermissionCardLayout.resolve(isReady: permissionsReady, userCollapsed: permissionCardCollapsed)
    }

    /// 重新查询两项权限的实时状态（App 激活、授权弹窗返回、被控端轮询到授权时调用）
    func refreshPermissions() {
        let screen = permissionChecker.screenRecordingGranted()
        let ax = permissionChecker.accessibilityTrusted()
        let wasReady = permissionsReady
        if screenRecordingGranted != screen { screenRecordingGranted = screen }
        if accessibilityGranted != ax { accessibilityGranted = ax }
        guard permissionsReady, !wasReady else { return }
        // 两项都通过 → 自动折叠成一行（didSet 会持久化）
        setPermissionCardCollapsed(true)
    }

    func setPermissionCardCollapsed(_ collapsed: Bool) {
        if permissionCardCollapsed != collapsed { permissionCardCollapsed = collapsed }
    }

    /// 卡片「去授权」——屏幕录制：首次弹系统授权框，之后系统不会再弹，改为跳设置深链
    func requestScreenRecordingPermission() {
        if onboardingStore.screenRecordingPromptRequested {
            permissionChecker.openSettings(.screenRecording)
        } else {
            onboardingStore.screenRecordingPromptRequested = true
            permissionChecker.requestScreenRecording()
        }
        refreshPermissions()
    }

    /// 卡片「去授权」——辅助功能：带 prompt 调用系统 API，并把用户送到设置页
    func requestAccessibilityPermission() {
        let granted = permissionChecker.requestAccessibility()
        if !granted {
            permissionChecker.openSettings(.accessibility)
        }
        refreshPermissions()
    }

    private func syncPersistentDisplaySnapshot(notifyHost: Bool) {
        snapshotBox.set(virtualDisplay.activeDisplaySnapshot)
        if notifyHost && mode == .host {
            hostSession?.refreshCaptureForDisplayChange()
        }
    }

    nonisolated static func startupActionPlan(
        env: [String: String],
        autoStartVirtualDisplay: Bool,
        autoStartHost: Bool
    ) -> StartupActionPlan {
        switch env["MRD_MODE"]?.lowercased() {
        case "host":
            return StartupActionPlan(
                openWindow: true,
                startVirtualDisplay: autoStartVirtualDisplay,
                startHost: true,
                startClient: false,
                manualClientHost: nil
            )
        case "client":
            let manualHost = env["MRD_HOST"].flatMap { $0.isEmpty ? nil : $0 }
            return StartupActionPlan(
                openWindow: true,
                startVirtualDisplay: false,
                startHost: false,
                startClient: true,
                manualClientHost: manualHost
            )
        default:
            return StartupActionPlan(
                openWindow: false,
                startVirtualDisplay: autoStartVirtualDisplay,
                startHost: autoStartHost,
                startClient: false,
                manualClientHost: nil
            )
        }
    }

    func performStartupActionsIfNeeded(
        env: [String: String] = ProcessInfo.processInfo.environment,
        openMainWindow: () -> Void
    ) {
        guard !startupExecuted else { return }
        startupExecuted = true

        let plan = Self.startupActionPlan(
            env: env,
            autoStartVirtualDisplay: virtualDisplay.autoStartVirtualDisplay,
            autoStartHost: virtualDisplay.autoStartHost
        )
        MRDLog.log("startup plan: openWindow=\(plan.openWindow) vdisp=\(plan.startVirtualDisplay) host=\(plan.startHost) client=\(plan.startClient)")

        if plan.startVirtualDisplay {
            virtualDisplay.setEnabled(true)
        }
        if plan.startHost {
            beginHost()
        } else if plan.startClient {
            beginClient()
            if let host = plan.manualClientHost {
                connectManually(ip: host)
            }
        }
        if plan.openWindow {
            openMainWindow()
        }
    }

    private func autoConnectIfNeeded() {
        guard ProcessInfo.processInfo.environment["MRD_AUTOCONNECT"] == "1",
              !autoConnectAttempted,
              activeClient != nil,
              connectedTo == nil,
              let first = discovered.first else { return }
        autoConnectAttempted = true
        connect(to: first)
    }

    // MARK: 授权自动恢复

    /// 每秒检查一次屏幕录制权限，一旦授权通过就自动重新启动被控端，不需要手动重启 App
    private func startPermissionWatch() {
        permissionTimer?.invalidate()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            guard CGPreflightScreenCaptureAccess() else { return }
            MRDLog.log("app: 检测到屏幕录制已授权，自动重启被控端")
            timer.invalidate()
            Task { @MainActor [weak self] in
                self?.permissionTimer = nil
                self?.refreshPermissions()
                self?.retryHost()
            }
        }
    }

    private func stopTimers() {
        permissionTimer?.invalidate()
        permissionTimer = nil
        browserRetryTimer?.invalidate()
        browserRetryTimer = nil
        waitingForPermission = false
    }

    /// 本地网络权限被拒时，系统不会再次弹窗，但只要用户在设置里打开，
    /// 这里每 2 秒重建一次浏览器就能自动恢复，不用重开 App
    private func scheduleBrowserRetry() {
        guard browserRetryTimer == nil else { return }
        browserRetryTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.browseIssue != nil, self.mode == .client else { return }
                MRDLog.log("app: 重试 Bonjour 发现")
                self.startDiscovery()
            }
        }
    }

    // MARK: 被控端

    func beginHost() {
        guard mode == .idle else { return }
        errorText = nil
        hostPeers = 0
        waitingForPermission = false
        hostBridgeReady = enableSideEffects
            ? NetworkInterfaces.availableIPv4().contains(where: { $0.isBridge })
            : false
        statusLine = "正在准备被控端…"
        mode = .host

        guard enableSideEffects else { return }

        let box = snapshotBox
        let encBox = encryptTransportBox
        let session = HostSession(
            initialConstantFPS: constantFPS,
            initialMuteHostAudio: muteHostAudio,
            audioMuter: enableSideEffects ? CoreAudioSystemMuter() : NoOpSystemAudioMuter(),
            identityStore: identityStore,
            trustedPeerStore: trustedPeerStore,
            pairingCodeStore: pairingCodeStore,
            encryptTransportProvider: { encBox.get() }
        ) { box.get() }
        session.onStatus = { [weak self] text in
            Task { @MainActor [weak self] in self?.statusLine = text }
        }
        session.onPeers = { [weak self] count in
            Task { @MainActor [weak self] in self?.hostPeers = count }
        }
        session.onBridgeRouteReadyChanged = { [weak self] ready in
            Task { @MainActor [weak self] in self?.hostBridgeReady = ready }
        }
        session.onError = { [weak self] message in
            Task { @MainActor [weak self] in self?.errorText = message }
        }
        session.onPairingApprovalRequest = { [weak self] request in
            Task { @MainActor [weak self] in
                self?.presentHostPairingApproval(request)
            }
        }
        session.onPairingApprovalCancelled = { [weak self] id in
            Task { @MainActor [weak self] in
                self?.dismissHostPairingApproval(matchingID: id)
            }
        }
        session.onTrustedPeersChanged = { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshTrustedPeers()
            }
        }
        hostSession = session
        // 目标帧率覆盖要在采集启动前送达（和 setConstantFPS 一样：只改采集/编码参数，网络不动）
        session.setTargetFPSOverride(targetFPSOverride == 0 ? nil : targetFPSOverride)
        // 广色域同上：在启动采集前送到 HostSession（同一个串行队列，先写后读）
        session.setWideGamut(wideGamut)
        startHostEngine()
    }

    /// 启动（或重试）采集。失败时**不退出被控端页面**，
    /// 否则用户看到的就是「点了没反应」——这是之前最大的体验问题。
    private func startHostEngine() {
        guard let session = hostSession else { return }
        Task {
            do {
                try await session.start()
                MRDLog.log("app: host session started")
                await MainActor.run {
                    self.waitingForPermission = false
                    if self.statusLine.isEmpty || self.statusLine == "正在准备被控端…" || self.statusLine == "正在重新启动采集…" {
                        self.statusLine = "待机中（0 台连接 · 空闲零采集）"
                    }
                }
            } catch {
                MRDLog.log("app: host session error \(error)")
                await MainActor.run {
                    if case RDError.screenPermission = error {
                        self.waitingForPermission = true
                        self.statusLine = "缺少「屏幕录制」权限，采集未启动"
                        self.startPermissionWatch()
                        // 阻塞式 API，必须放后台线程，否则主线程被卡住、界面假死
                        DispatchQueue.global(qos: .userInitiated).async {
                            _ = CGRequestScreenCaptureAccess()
                        }
                    } else {
                        self.errorText = (error as? RDError)?.errorDescription ?? error.localizedDescription
                        self.endHost()
                    }
                }
            }
        }
    }

    /// 用户手动点「重试」
    func retryHost() {
        waitingForPermission = false
        statusLine = "正在重新启动采集…"
        startHostEngine()
    }

    /// 切换分辨率档位：保存选择并让被控端热重启采集管线（网络不断，主控端自动切到新分辨率）
    func setProfile(_ profile: CaptureProfile) {
        guard profile != captureProfile else { return }
        captureProfile = profile
        CaptureProfile.save(profile)
        if mode == .host {
            statusLine = "正在切换到 \(profile.title)…"
            hostSession?.switchProfile(profile)
        }
    }

    /// 切换编码画质模式：4:2:0 高码 / 4:4:4 锐利 / ProRes 极速 / ProRes 4444（仅雷雳网桥）
    func setCodecPreset(_ preset: CodecPreset) {
        guard preset != codecPreset else { return }
        if enableSideEffects && !HostSession.canSelectCodec(
            preset,
            mode: mode,
            hasActivePeers: hostPeers > 0,
            allPeersUseBridge: hostBridgeReady,
            hostHasBridgeInterface: hostBridgeReady
        ) {
            errorText = hostPeers > 0
                ? "当前主控端未走雷雳网桥直连，已禁止切换到 ProRes 4444（避免 ~2Gbps 高码率堵死网络并导致断连）。"
                : "未检测到雷雳网桥连接：仅支持在雷雳网桥直连时切换到 ProRes 4444。"
            return
        }
        codecPreset = preset
        CodecPreset.save(preset)
        if mode == .host {
            statusLine = "正在切换到 \(preset.title)…"
            hostSession?.switchCodec(preset)
        }
    }

    func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    func endHost() {
        stopTimers()
        dismissHostPairingApproval(matchingID: nil)
        hostSession?.stop()
        hostSession = nil
        hostPeers = 0
        hostBridgeReady = false
        statusLine = ""
        mode = .idle
    }

    // MARK: 安全与配对管理

    func setEncryptTransport(_ enabled: Bool) {
        encryptTransport = enabled
        securityPreferences.encryptTransport = enabled
        encryptTransportBox.set(enabled)
    }

    @discardableResult
    func generateTemporaryPairingCode() -> (code: String, expiresAt: Date) {
        let generated = pairingCodeStore.generateCode(ttlSeconds: 120)
        activePairingCode = generated
        pairingCodeClearTimer?.invalidate()
        pairingCodeClearTimer = Timer.scheduledTimer(withTimeInterval: 120, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.activePairingCode = nil
            }
        }
        return generated
    }

    func refreshTrustedPeers() {
        trustedPeers = trustedPeerStore.allPeers()
    }

    func removeTrustedPeer(id: String) {
        let target = trustedPeers.first { $0.id == id }
        trustedPeerStore.removePeer(id: id)
        refreshTrustedPeers()
        if let target, target.role == .client {
            hostSession?.revokePeer(peerID: target.peerID)
        }
    }

    func openTrustedPeersManager() {
        refreshTrustedPeers()
        guard enableSideEffects else { return }
        trustedPeersWindowController.show(appState: self)
    }

    func submitClientPairingCode(_ code: String) {
        clientPairingError = nil
        activeClient?.submitPairingCode(code)
    }

    func respondToPairingApproval(approved: Bool) {
        guard let request = pendingHostApproval else { return }
        pendingHostApproval = nil
        if enableSideEffects {
            approvalWindowController.closeIfNeeded(matchingID: request.id)
        }
        request.respond(approved)
    }

    private func presentHostPairingApproval(_ request: PairingApprovalRequest) {
        if let existing = pendingHostApproval, existing.id != request.id {
            existing.respond(false)
        }
        pendingHostApproval = request
        guard enableSideEffects else { return }
        approvalWindowController.show(request: request, appState: self)
    }

    private func dismissHostPairingApproval(matchingID: UUID?) {
        if let matchingID, pendingHostApproval?.id != matchingID {
            return
        }
        pendingHostApproval = nil
        if enableSideEffects {
            approvalWindowController.closeIfNeeded(matchingID: matchingID)
        }
    }

    // MARK: 主控端

    func beginClient() {
        guard mode == .idle else { return }
        errorText = nil
        connectingTo = nil
        connectedTo = nil
        clientPairingPrompt = nil
        clientPairingError = nil
        discovered = []
        stats = StreamStats()
        fileTransfer = FileTransferState()
        autoConnectAttempted = false
        mode = .client

        guard enableSideEffects else { return }

        let encBox = encryptTransportBox
        let session = ClientSession(
            identityStore: identityStore,
            trustedPeerStore: trustedPeerStore,
            encryptTransportProvider: { encBox.get() }
        )
        session.updateStreamTuning(constantFPS: constantFPS)
        session.setAudioMuted(audioMuted)
        session.onStats = { [weak self] value in
            Task { @MainActor [weak self] in self?.stats = value }
        }
        session.onFileTransferState = { [weak self] state in
            Task { @MainActor [weak self] in self?.fileTransfer = state }
        }
        session.onConnected = { [weak self] name in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.errorText = nil
                self.connectingTo = nil
                self.connectedTo = name
                self.clientPairingPrompt = nil
                self.clientPairingError = nil
                self.browser?.stop()
                self.browser = nil
            }
        }
        session.onReconnecting = { [weak self] statusText in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.connectingTo = statusText
                self.connectedTo = nil
                self.clientPairingPrompt = nil
                self.clientPairingError = nil
                self.fileTransfer = FileTransferState()
                if self.mode == .client, self.activeClient != nil, self.browser == nil {
                    self.startDiscovery()
                }
            }
        }
        session.onDisconnected = { [weak self] message in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.connectingTo = nil
                self.connectedTo = nil
                self.clientPairingPrompt = nil
                self.clientPairingError = nil
                self.fileTransfer = FileTransferState()
                self.clientLoginRequired = false
                self.clientLoginError = nil
                self.clientLoginInFlight = false
                self.clientSavedLogin = nil
                self.clientLoginPeerKey = nil
                self.clientLoginAutoTriggered = false
                self.pendingLoginSave = nil
                if let message { self.errorText = message }
                if self.mode == .client, self.activeClient != nil, self.browser == nil {
                    self.startDiscovery()
                }
            }
        }
        session.onPairingPrompt = { [weak self] prompt in
            Task { @MainActor [weak self] in
                self?.clientPairingPrompt = prompt
                if prompt == nil {
                    self?.clientPairingError = nil
                }
            }
        }
        session.onPairingError = { [weak self] errorMsg in
            Task { @MainActor [weak self] in
                self?.clientPairingError = errorMsg
            }
        }
        session.onAuthenticatedPeer = { [weak self] peerID in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.clientLoginPeerKey = peerID
                self.clientSavedLogin = self.windowsCredentialStore.load(for: peerID)
            }
        }
        session.onSecureDesktop = { [weak self] needed in
            Task { @MainActor [weak self] in
                self?.handleSecureDesktopState(needed)
            }
        }
        session.onLoginResult = { [weak self] ok, error in
            Task { @MainActor [weak self] in
                self?.handleClientLoginResult(ok: ok, error: error)
            }
        }
        session.onTrustedPeersChanged = { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshTrustedPeers()
            }
        }
        activeClient = session
        startDiscovery()
    }

    private var resolvedLoginPeerKey: String? {
        if let key = clientLoginPeerKey, !key.isEmpty { return key }
        if let host = connectedTo, !host.isEmpty { return host }
        if let host = connectingTo, !host.isEmpty { return host }
        return nil
    }

    func handleSecureDesktopState(_ needed: Bool, peerKey: String? = nil) {
        if let peerKey, !peerKey.isEmpty {
            clientLoginPeerKey = peerKey
        }
        clientLoginRequired = needed
        if !needed {
            clientLoginInFlight = false
            clientLoginError = nil
            clientLoginAutoTriggered = false
            return
        }
        clientLoginError = nil
        guard let key = resolvedLoginPeerKey else {
            clientSavedLogin = nil
            return
        }
        let saved = windowsCredentialStore.load(for: key)
        clientSavedLogin = saved
        if let saved, saved.autoLogin, !clientLoginAutoTriggered {
            clientLoginAutoTriggered = true
            submitClientLogin(
                user: saved.user,
                password: saved.password,
                domain: saved.domain,
                remember: true,
                autoLogin: true
            )
        }
    }

    func handleClientLoginResult(ok: Bool, error: String?) {
        clientLoginInFlight = false
        let saveIntent = pendingLoginSave
        pendingLoginSave = nil
        if ok {
            if let saveIntent {
                if let credential = saveIntent.credential {
                    windowsCredentialStore.save(credential, for: saveIntent.peerKey)
                    clientSavedLogin = credential
                } else {
                    windowsCredentialStore.delete(for: saveIntent.peerKey)
                    clientSavedLogin = nil
                }
            }
            clientLoginRequired = false
            clientLoginError = nil
        } else {
            clientLoginError = error ?? "登录失败"
        }
    }

    /// 登录界面：把账号密码交给被控端由 Credential Provider 完成官方交互式登录。
    func submitClientLogin(
        user: String,
        password: String,
        domain: String,
        remember: Bool = true,
        autoLogin: Bool = false
    ) {
        if let key = resolvedLoginPeerKey {
            if remember {
                pendingLoginSave = (
                    peerKey: key,
                    credential: SavedWindowsCredential(
                        user: user,
                        password: password,
                        domain: domain,
                        autoLogin: autoLogin
                    )
                )
            } else {
                windowsCredentialStore.delete(for: key)
                clientSavedLogin = nil
                pendingLoginSave = (peerKey: key, credential: nil)
            }
        }
        clientLoginInFlight = true
        clientLoginError = nil
        activeClient?.submitLogin(user: user, password: password, domain: domain)
    }

    func clearSavedClientLogin() {
        guard let key = resolvedLoginPeerKey else { return }
        windowsCredentialStore.delete(for: key)
        clientSavedLogin = nil
        pendingLoginSave = nil
    }

    func setUncoalescedMouse(_ enabled: Bool) {
        uncoalescedMouse = enabled
        tuningStore.uncoalescedMouse = enabled
    }

    func setConstantFPS(_ enabled: Bool) {
        constantFPS = enabled
        tuningStore.constantFPS = enabled
        activeClient?.updateStreamTuning(constantFPS: enabled)
        hostSession?.setConstantFPS(enabled)
    }

    func setCaptureSystemHotkeys(_ enabled: Bool) {
        captureSystemHotkeys = enabled
        tuningStore.captureSystemHotkeys = enabled
    }

    /// 目标帧率覆盖：0 = 默认（≤60）。只写偏好 + 热重启采集，网络/对端不受影响。
    func setTargetFPSOverride(_ value: Int) {
        let normalized = StreamTuningStore.normalizedTargetFPSOverride(value)
        guard normalized != targetFPSOverride else { return }
        targetFPSOverride = normalized
        tuningStore.targetFPSOverride = normalized
        if mode == .host {
            hostSession?.setTargetFPSOverride(normalized == 0 ? nil : normalized)
        }
    }

    /// 广色域（Display P3）：写偏好，运行中的被控端热重启采集/编码（网络不动）。
    func setWideGamut(_ enabled: Bool) {
        wideGamut = enabled
        tuningStore.wideGamut = enabled
        if mode == .host {
            hostSession?.setWideGamut(enabled)
        }
    }

    func setShowStatsOverlay(_ enabled: Bool) {
        showStatsOverlay = enabled
        tuningStore.showStatsOverlay = enabled
    }

    func setAudioMuted(_ muted: Bool) {
        audioMuted = muted
        tuningStore.audioMuted = muted
        activeClient?.setAudioMuted(muted)
    }

    func setShowStreamToolbar(_ enabled: Bool) {
        showStreamToolbar = enabled
        tuningStore.showStreamToolbar = enabled
    }

    func setMuteHostAudio(_ enabled: Bool) {
        muteHostAudio = enabled
        tuningStore.muteHostAudio = enabled
        hostSession?.setMuteHostAudio(enabled)
    }

    func requestClientAccessibilityForHotkeys() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        let axTrusted = AXIsProcessTrustedWithOptions(options)
        clientAccessibilityTrusted = axTrusted
        MRDLog.log("hotkey: user requested accessibility axTrusted=\(axTrusted) listenAccess=\(CGPreflightListenEventAccess())")
        if axTrusted {
            setCaptureSystemHotkeys(true)
        } else if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func handleHotkeyTapStatusChanged(active: Bool, trusted: Bool) {
        guard hotkeyTapActive != active || clientAccessibilityTrusted != trusted else {
            return
        }
        MRDLog.log("hotkey: tap status -> active=\(active) trusted=\(trusted)")
        hotkeyTapActive = active
        clientAccessibilityTrusted = trusted
    }

    func cancelFileTransfer() {
        activeClient?.cancelFileTransfer()
    }

    func dismissFileTransferResult() {
        activeClient?.dismissFileTransferResult()
    }

    func endClient() {
        stopTimers()
        browser?.stop()
        browser = nil
        activeClient?.disconnect()
        activeClient = nil
        connectingTo = nil
        connectedTo = nil
        clientPairingPrompt = nil
        clientPairingError = nil
        discovered = []
        stats = StreamStats()
        fileTransfer = FileTransferState()
        mode = .idle
    }

    func handleMainWindowClosed() {
        if mode == .client {
            endClient()
        }
    }

    /// 手动 IP 直连（Bonjour 被系统策略拦住时的兜底，支持 IP 或 IP:端口）
    func connectManually(ip raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let session = activeClient else { return }
        let (host, port, explicitPort) = Self.parseHostAndPort(trimmed)
        guard !host.isEmpty else { return }
        UserDefaults.standard.set(trimmed, forKey: "MRDLastIP")
        errorText = nil
        connectedTo = nil
        browseIssue = nil
        connectingTo = "\(host):\(port)"
        let fallbackPorts: [UInt16]
        if !explicitPort {
            fallbackPorts = [Config.controlPort + 10]
        } else if port == Config.controlPort + 10 {
            fallbackPorts = [Config.controlPort]
        } else {
            fallbackPorts = []
        }
        session.connect(host: host, port: port, fallbackPorts: fallbackPorts)
    }

    nonisolated static func parseHostAndPort(_ input: String) -> (String, UInt16, Bool) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", Config.controlPort, false) }

        if trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]") {
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            guard !host.isEmpty else { return ("", Config.controlPort, false) }
            let rest = trimmed[trimmed.index(after: close)...]
            if rest.isEmpty {
                return (host, Config.controlPort, false)
            }
            if rest.hasPrefix(":"), let port = UInt16(rest.dropFirst()), port > 0 {
                return (host, port, true)
            }
            return ("", Config.controlPort, false)
        }

        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 2 {
            let host = String(parts[0])
            guard !host.isEmpty else { return ("", Config.controlPort, false) }
            if let port = UInt16(parts[1]), port > 0 {
                return (host, port, true)
            }
            return ("", Config.controlPort, false)
        }
        if parts.count > 2 {
            // 裸 IPv6 地址（未加方括号）
            return (trimmed, Config.controlPort, false)
        }
        return (trimmed, Config.controlPort, false)
    }

    var lastIP: String {
        UserDefaults.standard.string(forKey: "MRDLastIP") ?? ""
    }

    func connect(to host: DiscoveredHost) {
        guard let session = activeClient else { return }
        errorText = nil
        connectedTo = nil
        connectingTo = host.name
        session.connect(to: host.endpoint)
    }

    private func startDiscovery() {
        browser?.stop()
        let b = HostBrowser()
        b.onUpdate = { [weak self] hosts in
            Task { @MainActor [weak self] in
                self?.discovered = hosts
                self?.autoConnectIfNeeded()
            }
        }
        b.onIssue = { [weak self] issue in
            Task { @MainActor [weak self] in
                self?.browseIssue = issue
                if issue != nil { self?.scheduleBrowserRetry() } else {
                    self?.browserRetryTimer?.invalidate()
                    self?.browserRetryTimer = nil
                }
            }
        }
        browser = b
        b.start()
    }
}

// MARK: - Bonjour 发现

final class HostBrowser: @unchecked Sendable {
    var onUpdate: (([DiscoveredHost]) -> Void)?
    /// 浏览器状态异常（最常见是「本地网络」权限被拒）
    var onIssue: ((String?) -> Void)?

    private let queue = DispatchQueue(label: "macrd.browser")
    private var browser: NWBrowser?

    func start() {
        let params = NWParameters.tcp
        params.includePeerToPeer = true

        let browser = NWBrowser(for: .bonjour(type: Config.serviceType, domain: nil), using: params)
        browser.stateUpdateHandler = { [weak self] state in
            MRDLog.log("browser: state \(state)")
            switch state {
            case .ready:
                self?.onIssue?(nil)
            case .failed(let error):
                self?.onIssue?(Self.describe(error))
            case .waiting(let error):
                self?.onIssue?(Self.describe(error))
            default:
                break
            }
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            var list: [DiscoveredHost] = []
            for result in results {
                if case let .service(name, _, _, _) = result.endpoint {
                    list.append(DiscoveredHost(id: name, name: name, endpoint: result.endpoint))
                }
            }
            list.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            self?.onUpdate?(list)
        }
        browser.start(queue: queue)
        self.browser = browser
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }

    private static func describe(_ error: NWError) -> String {
        if case let .dns(code) = error {
            // -65570 = kDNSServiceErr_PolicyDenied
            if code == -65570 {
                return "系统拒绝了 Bonjour 广播/发现：缺少「本地网络」权限。\n请到 系统设置 → 隐私与安全性 → 本地网络，允许本 App 后重新打开。"
            }
            return "Bonjour 异常（\(code)）：\(error.localizedDescription)"
        }
        return "网络异常：\(error.localizedDescription)"
    }
}
