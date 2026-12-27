//
//  ContentView.swift
//  MacRemoteDesktop
//
//  SwiftUI 界面：模式选择 / 被控端状态面板 / 主控端发现列表 + 全窗口画面。
//

import SwiftUI
import AppKit

struct ContentView: View {
    @EnvironmentObject private var app: AppState

    var body: some View {
        Group {
            switch app.mode {
            case .idle:
                HomeView()
            case .host:
                HostPanel(virtualDisplay: app.virtualDisplay)
            case .client:
                ClientPanel()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .alert("提示",
               isPresented: Binding(get: { app.errorText != nil },
                                    set: { if !$0 { app.errorText = nil } })) {
            Button("好", role: .cancel) { app.errorText = nil }
        } message: {
            Text(app.errorText ?? "")
        }
    }
}

// MARK: - 首页

private struct HomeView: View {
    @EnvironmentObject private var app: AppState

    var body: some View {
        VStack(spacing: 36) {
            VStack(spacing: 10) {
                Text("Hatch")
                    .font(.system(size: 38, weight: .bold, design: .rounded))
                Text("局域网 · HEVC 硬编硬解 · 端到端低延迟 · \(Config.appVersionLabel)")
                    .font(.headline)
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 20) {
                HStack(spacing: 24) {
                    ModeCard(title: "被控端",
                             subtitle: "共享本机的屏幕与键鼠",
                             icon: "display",
                             tint: .blue) {
                        app.beginHost()
                    }

                    ModeCard(title: "主控端",
                             subtitle: "搜索并控制局域网内的 Mac / Windows",
                             icon: "rectangle.on.rectangle",
                             tint: .green) {
                        app.beginClient()
                    }
                }

                // 权限引导卡片：常驻在模式卡片下方，实时状态 + 一键跳转系统设置
                PermissionCardView()
            }

            Label("建议两台机器处于同一 5GHz/6GHz Wi-Fi 或有线局域网",
                  systemImage: "wifi.router")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(48)
        .onAppear { app.markFirstRunCompleted() }
    }
}

// MARK: - 权限引导卡片（M1-a）

private struct PermissionCardView: View {
    @EnvironmentObject private var app: AppState

    var body: some View {
        Group {
            if app.permissionCardLayout == .collapsed {
                Button {
                    app.setPermissionCardCollapsed(false)
                } label: {
                    Text("权限已就绪 ✓")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("点击展开权限状态")
            } else {
                expandedCard
            }
        }
        .frame(width: 544)
    }

    private var expandedCard: some View {
        VStack(spacing: 0) {
            PermissionCardRow(
                granted: app.screenRecordingGranted,
                title: "让另一台电脑看到这块屏幕",
                subtitle: "屏幕录制"
            ) {
                app.requestScreenRecordingPermission()
            }
            Divider().opacity(0.5)
            PermissionCardRow(
                granted: app.accessibilityGranted,
                title: "让另一台电脑能点你的鼠标、打你的键盘",
                subtitle: "辅助功能"
            ) {
                app.requestAccessibilityPermission()
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                )
        )
    }
}

private struct PermissionCardRow: View {
    let granted: Bool
    let title: String
    let subtitle: String
    let action: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 16))
                .foregroundStyle(granted ? Color.green : Color.orange)
                .frame(width: 16)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityValue(granted ? "已授权" : "未授权")

            Spacer(minLength: 8)

            if !granted {
                Button("去授权") { action() }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .accessibilityLabel("去授权\(subtitle)")
            }
        }
        .frame(height: 44)
    }
}

private struct ModeCard: View {
    let title: String
    let subtitle: String
    let icon: String
    let tint: Color
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 14) {
                Image(systemName: icon)
                    .font(.system(size: 44, weight: .light))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.system(size: 22, weight: .semibold))
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(width: 260, height: 200)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(tint.opacity(hovering ? 0.9 : 0.25), lineWidth: 1.5)
                    )
                    .shadow(color: .black.opacity(hovering ? 0.18 : 0.08),
                            radius: hovering ? 14 : 6, y: hovering ? 6 : 3)
            )
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

// MARK: - 被控端面板

private struct HostPanel: View {
    @EnvironmentObject private var app: AppState
    @ObservedObject var virtualDisplay: VirtualDisplayController

    var body: some View {
        VStack(spacing: 22) {
            Image(systemName: app.waitingForPermission ? "exclamationmark.triangle.fill" : "dot.radiowaves.left.and.right")
                .font(.system(size: 52, weight: .light))
                .foregroundStyle(app.waitingForPermission ? .orange : .blue)
                .symbolEffect(.variableColor.iterative, isActive: !app.waitingForPermission)

            Text(app.waitingForPermission ? "被控端未启动" : "被控端已启动")
                .font(.system(size: 28, weight: .bold))

            Text(Config.appVersionLabel)
                .font(.caption.monospaced())
                .foregroundStyle(.tertiary)

            Text(app.statusLine.isEmpty ? "准备中…" : app.statusLine)
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)

            if app.waitingForPermission {
                VStack(alignment: .leading, spacing: 10) {
                    Label("macOS 要求「屏幕录制」权限才能真正采集画面", systemImage: "lock.shield")
                        .font(.callout.weight(.medium))
                    Text("点下面第一个按钮会打开设置页；把 Hatch 的开关打开即可（这一步需要 Touch ID 或密码，系统限制）。回到这里点「重试」就自动开始推流。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 10) {
                        Button {
                            app.openScreenRecordingSettings()
                        } label: {
                            Label("打开屏幕录制设置", systemImage: "gear")
                        }
                        .buttonStyle(.borderedProminent)
                        Button {
                            app.retryHost()
                        } label: {
                            Label("重试", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(.top, 4)
                }
                .padding(16)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.orange.opacity(0.12)))
                .frame(maxWidth: 560)
            }

            HStack(spacing: 40) {
                InfoTile(title: "已连接主控端", value: "\(app.hostPeers)", unit: "台")
                InfoTile(title: "服务类型", value: "Bonjour", unit: "_macrd._tcp")
            }

            VStack(spacing: 8) {
                Text("分辨率档位")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("", selection: Binding(get: { app.captureProfile },
                                              set: { app.setProfile($0) })) {
                    ForEach(CaptureProfile.allCases) { profile in
                        Text(profile.title).tag(profile)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 340)

                Text("编码画质")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
                Picker("", selection: Binding(get: { app.codecPreset },
                                              set: { app.setCodecPreset($0) })) {
                    ForEach(CodecPreset.allCases) { preset in
                        Text(preset.title).tag(preset)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 440)

                Text("目标帧率")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
                Picker("", selection: Binding(get: { app.targetFPSOverride },
                                              set: { app.setTargetFPSOverride($0) })) {
                    ForEach(StreamTuningStore.allowedTargetFPSOverrides, id: \.self) { value in
                        Text(value == 0 ? "跟随屏幕" : "\(value)").tag(value)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 340)
                .help("仅在雷电/有线 + ProRes 下才可能达到 90 以上；HEVC 4K 实测上限约 60–63fps")

                Toggle("广色域 (P3)", isOn: Binding(get: { app.wideGamut },
                                                   set: { app.setWideGamut($0) }))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .padding(.top, 6)
                    .help("按 Display P3 采集与标记。需要两端都在 P3 显示器上才看得出差别；sRGB 显示器会自动转换回 sRGB，不会变色。默认关。")

                Toggle("连接时静音本机扬声器", isOn: Binding(get: { app.muteHostAudio },
                                                             set: { app.setMuteHostAudio($0) }))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .help("有主控端连接接收音频时自动静音被控端本机扬声器（不影响采集推流），断开后自动恢复。默认开。")

                Text(app.hostBridgeReady
                     ? "雷雳网桥就绪：ProRes 4444 可用（~2Gbps 真 4:4:4）；非网桥重连时自动保护降级为 4:4:4 锐利"
                     : "未检测到雷雳网桥直连：ProRes 4444 已锁定不可切换（仅雷雳网桥可用，防 Wi-Fi 堵死断连）")
                    .font(.caption2)
                    .foregroundStyle(app.hostBridgeReady ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.orange))
            }

            if virtualDisplay.isDisplayActive {
                Text("当前常驻虚拟屏：\(virtualDisplay.resolutionPreset.title) @ \(RefreshRateValidator.format(virtualDisplay.refreshRate)) Hz")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 8) {
                HStack(spacing: 10) {
                    Label("本机指纹：\(app.localFingerprint)", systemImage: "key.fill")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Text("·")
                        .foregroundStyle(.tertiary)
                    Text(app.encryptTransport ? "加密传输：开" : "加密传输：关")
                        .font(.caption)
                        .foregroundStyle(app.encryptTransport ? .green : .secondary)
                }

                HStack(spacing: 10) {
                    Button {
                        app.generateTemporaryPairingCode()
                    } label: {
                        Label("生成 6 位临时配对码", systemImage: "number.square")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        app.openTrustedPeersManager()
                    } label: {
                        Label("已信任设备（\(app.trustedPeers.count)）", systemImage: "checkmark.shield")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if let activeCode = app.activePairingCode {
                    HStack(spacing: 8) {
                        Text("临时配对码：")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(AuthCrypto.formattedSASCode(activeCode.code))
                            .font(.system(.title3, design: .monospaced).weight(.bold))
                            .textSelection(.enabled)
                        Text("（2 分钟内单次有效）")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.10)))
                }
            }
            .padding(.top, 2)

            Button(role: .destructive) {
                app.endHost()
            } label: {
                Label("停止共享", systemImage: "stop.circle")
                    .frame(width: 160)
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .padding(.top, 4)
        }
        .padding(40)
    }
}

private struct InfoTile: View {
    let title: String
    let value: String
    let unit: String

    var body: some View {
        VStack(spacing: 6) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value)
                    .font(.system(size: 22, weight: .semibold, design: .rounded))
                Text(unit)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(minWidth: 130)
        .padding(.vertical, 14)
        .padding(.horizontal, 10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
    }
}

// MARK: - 主控端面板

private struct ClientPanel: View {
    @EnvironmentObject private var app: AppState

    var body: some View {
        if app.connectedTo == nil {
            DiscoveryView()
        } else {
            StreamingView()
        }
    }
}

private struct DiscoveryView: View {
    @EnvironmentObject private var app: AppState
    @State private var manualIP = ""
    @State private var pairingPinInput = ""
    @State private var showManualPinEntry = false

    var body: some View {
        VStack(spacing: 22) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("发现设备")
                        .font(.system(size: 26, weight: .bold))
                    Text("正在通过 Bonjour 搜索局域网内的被控端…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    app.openTrustedPeersManager()
                } label: {
                    Label("安全与设备（\(app.trustedPeers.count)）", systemImage: "lock.shield")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                ProgressView()
                    .controlSize(.small)
                Button("返回") { app.endClient() }
            }
            .padding(.horizontal, 32)
            .padding(.top, 26)
            .onAppear { if manualIP.isEmpty { manualIP = app.lastIP } }

            if let issue = app.browseIssue {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(issue)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.12)))
                .padding(.horizontal, 32)
            }

            HStack(spacing: 8) {
                Image(systemName: "network")
                    .foregroundStyle(.secondary)
                TextField("被控端 IP 或 IP:端口，例如 192.168.1.10", text: $manualIP)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 260)
                    .onSubmit { app.connectManually(ip: manualIP) }
                Button("直连") { app.connectManually(ip: manualIP) }
                    .buttonStyle(.borderedProminent)
                    .disabled(app.connectingTo != nil || manualIP.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(.horizontal, 32)

            if let prompt = app.clientPairingPrompt {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label("首次连接认证：\(prompt.hostName)", systemImage: "lock.shield.fill")
                            .font(.headline)
                        Spacer()
                        Text("指纹 \(prompt.hostFingerprint)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: 14) {
                        Text("核对码")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Text(AuthCrypto.formattedSASCode(prompt.sasCode))
                            .font(.system(size: 28, weight: .bold, design: .monospaced))
                            .textSelection(.enabled)
                        Text("无需输密码：请在被控端弹窗核对一致后点击「允许并记住」")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if prompt.pinAvailable || showManualPinEntry {
                        HStack(spacing: 8) {
                            TextField("输入被控端 SSH/面板生成的 6 位临时配对码", text: $pairingPinInput)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 280)
                                .onSubmit {
                                    app.submitClientPairingCode(pairingPinInput)
                                }

                            Button("使用配对码") {
                                app.submitClientPairingCode(pairingPinInput)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(pairingPinInput.trimmingCharacters(in: .whitespacesAndNewlines).count != 6)

                            Spacer()

                            Button("取消连接") {
                                pairingPinInput = ""
                                showManualPinEntry = false
                                app.activeClient?.disconnect()
                            }
                            .buttonStyle(.bordered)
                        }
                    } else {
                        HStack {
                            Button("改用 SSH 临时配对码…") {
                                showManualPinEntry = true
                            }
                            .buttonStyle(.link)
                            .font(.caption)

                            Spacer()

                            Button("取消连接") {
                                pairingPinInput = ""
                                showManualPinEntry = false
                                app.activeClient?.disconnect()
                            }
                            .buttonStyle(.bordered)
                        }
                    }

                    if let pairingError = app.clientPairingError {
                        Text(pairingError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.accentColor.opacity(0.10)))
                .padding(.horizontal, 32)
            } else if let target = app.connectingTo {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text(target.hasPrefix("连接已断开") ? target : "正在连接 \(target)…")
                        .font(.callout)
                    Spacer()
                    Button("取消") { app.activeClient?.disconnect() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.12)))
                .padding(.horizontal, 32)
            }

            if app.discovered.isEmpty {
                Spacer()
                VStack(spacing: 12) {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.system(size: 44, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("还没有发现设备")
                        .font(.title3.weight(.medium))
                    Text("请确认对方的 App 已切到「被控端」模式，并处于同一局域网。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            } else {
                ScrollView {
                    VStack(spacing: 10) {
                        ForEach(app.discovered) { host in
                            Button {
                                app.connect(to: host)
                            } label: {
                                HStack(spacing: 14) {
                                    Image(systemName: "desktopcomputer")
                                        .font(.system(size: 26))
                                        .foregroundStyle(.green)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(host.name)
                                            .font(.system(size: 17, weight: .semibold))
                                        Text("点击连接")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 18)
                                .padding(.vertical, 14)
                                .background(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(Color(nsColor: .controlBackgroundColor))
                                )
                            }
                            .buttonStyle(.plain)
                            .disabled(app.connectingTo != nil)
                        }
                    }
                    .padding(.horizontal, 32)
                }
            }
        }
    }
}

private struct StreamingView: View {
    @EnvironmentObject private var app: AppState
    @State private var loginUser = ""
    @State private var loginPassword = ""
    @State private var loginDomain = ""
    @State private var rememberLogin = true
    @State private var autoLoginWindows = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            if let session = app.activeClient {
                CanvasView(
                    session: session,
                    uncoalescedMouse: app.uncoalescedMouse,
                    captureSystemHotkeys: app.captureSystemHotkeys,
                    onEscapeHotkeyToggle: {
                        app.setCaptureSystemHotkeys(!app.captureSystemHotkeys)
                    },
                    onHotkeyTapStatusChanged: { active, trusted in
                        app.handleHotkeyTapStatusChanged(active: active, trusted: trusted)
                    }
                )
                .background(Color.black)
                .zIndex(0)
            }

            // 被控端停在 Windows 登录/锁屏界面：支持钥匙串保存凭据与一键/自动登录
            if app.clientLoginRequired {
                VStack(spacing: 12) {
                    Text(app.clientLoginInFlight ? "正在登录 Windows…" : "登录 Windows")
                        .font(.headline)
                    Text("凭据仅经加密控制通道发送至 Windows 官方登录组件")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    TextField("账号（本机用户名或邮箱）", text: $loginUser)
                        .textFieldStyle(.roundedBorder)
                    SecureField("密码", text: $loginPassword)
                        .textFieldStyle(.roundedBorder)
                    TextField("域（本机账号留空）", text: $loginDomain)
                        .textFieldStyle(.roundedBorder)

                    VStack(alignment: .leading, spacing: 6) {
                        Toggle("记住账号密码（存于 macOS 钥匙串）", isOn: $rememberLogin)
                            .onChange(of: rememberLogin) { _, newValue in
                                if !newValue { autoLoginWindows = false }
                            }
                        Toggle("下次遇到登录界面自动登录", isOn: $autoLoginWindows)
                            .disabled(!rememberLogin)
                    }
                    .font(.caption)
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if let error = app.clientLoginError {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    HStack(spacing: 10) {
                        if app.clientSavedLogin != nil {
                            Button("清除已存凭据") {
                                app.clearSavedClientLogin()
                                loginPassword = ""
                                autoLoginWindows = false
                            }
                            .buttonStyle(.bordered)
                            .disabled(app.clientLoginInFlight)
                        }

                        Button {
                            app.submitClientLogin(
                                user: loginUser,
                                password: loginPassword,
                                domain: loginDomain,
                                remember: rememberLogin,
                                autoLogin: rememberLogin && autoLoginWindows
                            )
                        } label: {
                            if app.clientLoginInFlight {
                                ProgressView().controlSize(.small)
                            } else {
                                Text(app.clientSavedLogin != nil ? "一键登录" : "登录")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(app.clientLoginInFlight || loginUser.isEmpty || loginPassword.isEmpty)
                    }
                }
                .padding(20)
                .frame(width: 340)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .shadow(radius: 24)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                .zIndex(20)
                .onAppear { syncLoginFieldsFromSaved() }
                .onChange(of: app.clientSavedLogin) { _, _ in syncLoginFieldsFromSaved() }
            }

            if app.fileTransfer.isDraggingOver {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.9), style: StrokeStyle(lineWidth: 3, dash: [10, 6]))
                    .padding(6)
                    .allowsHitTesting(false)
                    .zIndex(5)
            }

            VStack(alignment: .trailing, spacing: 8) {
                if app.showStatsOverlay {
                    StatsOverlayBadge(statsModel: app.statsModel, host: app.connectedTo ?? "")
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
                if app.showStreamToolbar {
                    HStack(spacing: 8) {
                        Button {
                            app.setAudioMuted(!app.audioMuted)
                        } label: {
                            if app.audioMuted {
                                Label("声音：静音", systemImage: "speaker.slash.fill")
                                    .foregroundStyle(.secondary)
                            } else {
                                Label("声音：开", systemImage: "speaker.wave.2.fill")
                                    .foregroundStyle(.green)
                            }
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                        .help(app.audioMuted ? "取消静音，恢复远程声音输出" : "静音远程声音输出")

                        Button {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                app.setShowStatsOverlay(!app.showStatsOverlay)
                            }
                        } label: {
                            if app.showStatsOverlay {
                                Label("监控：开", systemImage: "chart.bar.fill")
                                    .foregroundStyle(.green)
                            } else {
                                Label("监控：关", systemImage: "chart.bar")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                        .help(app.showStatsOverlay ? "关闭右上角实时监控浮窗" : "打开右上角实时监控浮窗")

                        Button {
                            if app.captureSystemHotkeys && !app.clientAccessibilityTrusted {
                                app.requestClientAccessibilityForHotkeys()
                            } else {
                                app.setCaptureSystemHotkeys(!app.captureSystemHotkeys)
                            }
                        } label: {
                            if app.captureSystemHotkeys && !app.clientAccessibilityTrusted {
                                Label("需「辅助功能」接管 ⌘Space（点击授权）", systemImage: "keyboard.badge.exclamationmark")
                                    .foregroundStyle(.orange)
                            } else if app.captureSystemHotkeys && app.hotkeyTapActive {
                                Label("系统热键 → 远端 (⌃⌥Esc切回)", systemImage: "keyboard.fill")
                                    .foregroundStyle(.green)
                            } else {
                                Label("系统热键 → 本机", systemImage: "keyboard")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())

                        Button {
                            app.activeClient?.disconnect()
                        } label: {
                            Label("断开", systemImage: "xmark.circle.fill")
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(.ultraThinMaterial, in: Capsule())
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            // 留出远端 macOS 顶部菜单栏高度，避免浮窗或可选工具栏遮挡远端时钟/状态图标
            .padding(.top, 52)
            .padding(.trailing, 16)
            .zIndex(10)

            FileTransferOverlay(
                state: app.fileTransfer,
                onCancel: { app.cancelFileTransfer() },
                onDismiss: { app.dismissFileTransferResult() }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .padding(.bottom, 20)
            .allowsHitTesting(app.fileTransfer.isTransferring || app.fileTransfer.resultMessage != nil)
            .zIndex(20)
        }
    }

    private func syncLoginFieldsFromSaved() {
        guard let saved = app.clientSavedLogin else { return }
        loginUser = saved.user
        loginPassword = saved.password
        loginDomain = saved.domain
        rememberLogin = true
        autoLoginWindows = saved.autoLogin
    }
}

private struct FileTransferOverlay: View {
    let state: FileTransferState
    let onCancel: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        Group {
            if state.isDraggingOver {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.doc.fill")
                        .foregroundStyle(Color.accentColor)
                    Text("松开即可发送到远程访达 / 桌面（\(state.dragItemCount) 个项目）")
                        .font(.system(size: 12, weight: .medium))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(.ultraThinMaterial, in: Capsule())
                .allowsHitTesting(false)
            } else if state.isTransferring {
                HStack(spacing: 12) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(state.currentFileName.isEmpty
                                 ? "正在发送 \(state.totalItems) 个项目…"
                                 : "正在发送 \(state.currentFileName)")
                                .font(.system(size: 12, weight: .medium))
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            Text(progressLabel)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        ProgressView(value: state.progress)
                            .progressViewStyle(.linear)
                            .frame(width: 240)
                    }
                    Button("取消", action: onCancel)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if let message = state.resultMessage {
                HStack(spacing: 8) {
                    Image(systemName: state.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(state.isError ? .orange : .green)
                    Text(message)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(2)
                    Button {
                        onDismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(.ultraThinMaterial, in: Capsule())
            }
        }
        .animation(.easeInOut(duration: 0.16), value: state)
    }

    private var progressLabel: String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        let sentText = formatter.string(fromByteCount: Int64(min(state.bytesSent, UInt64(Int64.max))))
        let totalText = formatter.string(fromByteCount: Int64(min(state.totalBytes, UInt64(Int64.max))))
        let pct = Int((state.progress * 100).rounded())
        return "\(pct)% · \(sentText) / \(totalText)"
    }
}

private struct StatsOverlayBadge: View {
    @ObservedObject var statsModel: StreamStatsModel
    let host: String

    var body: some View {
        StatsBadge(stats: statsModel.stats, host: host)
    }
}

private struct StatsBadge: View {
    let stats: StreamStats
    let host: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle()
                    .fill(stats.fps > 1 ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)
                Text(host)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                if !stats.route.isEmpty {
                    Text("/ \(stats.route)")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(stats.route.hasPrefix("雷雳") ? Color.green : Color.secondary)
                        .lineLimit(1)
                }
            }
            Text(fpsLine)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
            Text(latencyLine)
                .font(.system(size: 10, design: .monospaced))
            Text(queueLine)
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.secondary)
            if let resourceLine {
                Text(resourceLine)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Text(detailLine)
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    /// 上屏 FPS 与「收 / 丢」对比；主机侧 FPS 有值时才显示，方便一眼看出瓶颈在哪一端
    private var fpsLine: String {
        var text: String
        if stats.displayHz > 0 {
            text = String(format: "FPS %.0f（屏 %.0fHz）· 入队 %.0f · 收 %.0f · 丢 %d",
                          stats.fps, stats.displayHz, stats.fpsEnqueued, stats.fpsReceived, stats.droppedFrames)
        } else {
            text = String(format: "FPS %.0f · 收 %.0f · 丢 %d", stats.fps, stats.fpsReceived, stats.droppedFrames)
        }
        if stats.hostFPS > 0 {
            text += String(format: " · 主机 %.0f", stats.hostFPS)
        }
        return text
    }

    private var latencyLine: String {
        String(format: "端到端 %.1f（p95 %.1f · p99 %.1f）ms", stats.latencyMs, stats.latencyP95, stats.latencyP99)
    }

    /// P/I/D = 主机队列 pending / inFlight / 累计背压丢帧
    private var queueLine: String {
        String(format: "└ 编码 %.1f · 网络 %.1f · 主机队列 %d/%d/%d",
               stats.encodeMs, stats.netMs, stats.hostPending, stats.hostInFlight, stats.hostDropped)
    }

    private var resourceLine: String? {
        var parts: [String] = []
        if stats.clientMemoryMB > 0 {
            parts.append(String(format: "本机 %.0f%% %.0fMB", stats.clientCPUPercent, stats.clientMemoryMB))
        }
        if stats.hostMemoryMB > 0 {
            parts.append(String(format: "主机 %.0f%% %.0fMB", stats.hostCPUPercent, stats.hostMemoryMB))
        }
        guard !parts.isEmpty else { return nil }
        return "└ 资源 " + parts.joined(separator: " · ")
    }

    private var detailLine: String {
        var parts: [String] = []
        if stats.width > 0 {
            parts.append("\(stats.width)×\(stats.height)")
        }
        parts.append(String(format: "%.1fMbps", stats.mbps))
        parts.append(Config.appVersionLabel)
        return parts.joined(separator: " · ")
    }
}

// MARK: - 首次配对弹窗 & 已信任设备管理

struct PairingApprovalModalView: View {
    let request: PairingApprovalRequest
    let onRespond: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text("设备请求控制本机")
                        .font(.headline)
                    Text("\(request.deviceName)（\(request.remoteAddress)）")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("请确认主控端屏幕显示相同的 6 位核对码：")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Text(AuthCrypto.formattedSASCode(request.sasCode))
                        .font(.system(size: 32, weight: .bold, design: .monospaced))
                        .textSelection(.enabled)
                    Spacer()
                }
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))

                Text("设备公钥指纹：\(request.fingerprint)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
            }

            HStack {
                Spacer()
                Button("拒绝", role: .cancel) {
                    onRespond(false)
                }
                .keyboardShortcut(.cancelAction)

                Button("允许并记住") {
                    onRespond(true)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 400)
    }
}

struct TrustedPeersManageView: View {
    @ObservedObject var app: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("安全与已信任设备")
                        .font(.title2.weight(.bold))
                    Text("本机公钥指纹：\(app.localFingerprint)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Spacer()
                Button {
                    app.generateTemporaryPairingCode()
                } label: {
                    Label("生成临时配对码", systemImage: "number.square")
                }
                .buttonStyle(.bordered)
            }

            if let active = app.activePairingCode {
                HStack(spacing: 10) {
                    Text("6 位临时配对码：")
                        .font(.callout)
                    Text(AuthCrypto.formattedSASCode(active.code))
                        .font(.system(.title3, design: .monospaced).weight(.bold))
                        .textSelection(.enabled)
                    Text("（2 分钟内单次有效，可用于 SSH/无屏设备配对）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.10)))
            }

            Toggle(
                "启用全通道加密传输（AES-GCM，默认关闭）",
                isOn: Binding(
                    get: { app.encryptTransport },
                    set: { app.setEncryptTransport($0) }
                )
            )
            Text("开启后，控制、视频和文件通道将使用协商会话密钥做端到端 AES-GCM 加密；公共 Wi-Fi 下建议开启，家庭内网可按需关闭。不管是否开启加密，每次连接都会强制执行公钥签名认证与三通道 Token 校验。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            let clientPeers = app.trustedPeers.filter { $0.role == .client }
            let hostPeers = app.trustedPeers.filter { $0.role == .host }

            if app.trustedPeers.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Text("暂无已信任设备")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text("通过雷雳网桥首次直连、弹窗核对码确认或输入临时配对码后，设备会保存在这里。")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if !clientPeers.isEmpty {
                            peerSection(title: "已授权控制本机的主控端", peers: clientPeers)
                        }
                        if !hostPeers.isEmpty {
                            peerSection(title: "本机已记住的被控端主机", peers: hostPeers)
                        }
                    }
                }
            }
        }
        .padding(22)
        .frame(minWidth: 540, minHeight: 420)
    }

    @ViewBuilder
    private func peerSection(title: String, peers: [TrustedPeerRecord]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(peers) { peer in
                HStack(spacing: 12) {
                    Image(systemName: peer.role == .client ? "laptopcomputer" : "desktopcomputer")
                        .font(.title3)
                        .foregroundStyle(peer.role == .client ? .blue : .green)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            Text(peer.deviceName)
                                .font(.callout.weight(.medium))
                            Text(peer.trustSource.title)
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.secondary.opacity(0.15)))
                        }
                        Text("指纹：\(peer.fingerprint)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    Spacer()
                    Button("移除", role: .destructive) {
                        app.removeTrustedPeer(id: peer.id)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
            }
        }
    }
}

#Preview {
    ContentView().environmentObject(AppState.makeRuntimeDefault())
}
