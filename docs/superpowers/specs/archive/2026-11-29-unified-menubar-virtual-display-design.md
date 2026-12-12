# MacRemoteDesktop 一体化菜单栏与常驻虚拟屏设计说明

> 基线说明：本任务在 `.worktrees/feat-unified-menubar`（分支 `feat/unified-menubar`）基于 `main`（`9be1b17`）开展。

## 1. 意图与背景

此前独立构建的 `VirtualDisplayBar` 与 `MacRemoteDesktop` 分属两个独立 App。实际上两者都在 Mac mini 上长期驻留使用，合并进同一个 `MacRemoteDesktop` 后：
- 平时开机静默缩在顶部菜单栏运行，无需同时开两个软件；
- 在一个菜单里即可分别控制**被控端远程服务**与**常驻虚拟显示器**（含自定义刷新率、分辨率切换），需要当主控端或看面板时再按需打开主窗口；
- 同时让 `MacRemoteDesktop` 这同一个安装包在 Mac mini（无人值守被控端）和笔记本（主控端）上互不干扰。

## 2. 规模评估

**小项目 / 聚焦整合（Compact Project）**：合并并删除独立 `VirtualDisplayBar` target，改造 `MacRemoteDesktop` 为菜单栏优先入口（`LSUIElement = YES`），将虚拟屏控制器接入 `AppState`、`HostSession` 与 `CaptureEncoder`，并同步重构测试与构建脚本。

## 3. 目标、非目标与反目标

- **目标**：
  - **单 App 一体化**：移除独立 `VirtualDisplayBar` target 及其源码目录，只保留 `MacRemoteDesktop.app` 与单元测试 target（`MacRemoteDesktopTests`）。
  - **菜单栏优先体验**：正常启动 / 登录自启时仅显示顶部菜单栏图标，**不自动弹出主窗口**，无 Dock 图标；打开主窗口后才临时显示 Dock 图标，关闭主窗口后退回菜单栏纯驻留状态。
  - **双机独立启动配置（`UserDefaults` 本机持久化，默认均为关闭 `false`）**：
    - `登录时自动启动`（`SMAppService.mainApp`）
    - `启动时自动开启虚拟桌面`
    - `启动时自动开启被控端共享`
  - **菜单栏实时控制**：
    - 一键开启/关闭 **被控端共享（Server）**；
    - 一键开启/关闭 **虚拟桌面**（单块虚拟屏，断连不销毁）；
    - 虚拟桌面分辨率：`4K HiDPI (1080p)`（`3840×2160`, `hiDPI = true`，默认）、`2K (2560×1440)`（无 HiDPI）、`1080p (1920×1080)`（无 HiDPI）；
    - 虚拟桌面刷新率：`60 Hz`（默认）、`90 Hz`、`120 Hz` 及「自定义刷新率…」（合法范围 `24–240 Hz`）；
    - 一键「打开主界面…」。
  - **虚拟屏与推流关系的边界（已拍板）**：
    - **虚拟屏分辨率与推流分辨率档位各自独立**：菜单栏控制 macOS 虚拟显示器本身的渲染分辨率（4K HiDPI / 2K / 1080p），原有 `HostPanel` 中的 `CaptureProfile`（`4K 原生 / 2K 省流 / 1080p`）保持原样作为推流采集宽度上限，两者互不覆盖（例如可桌面开 4K HiDPI 保证清晰度，推流选 2K 省流跑高帧率）。
    - **被控端与主控端保持互斥**：延续 `AppState.Mode`（`.idle / .host / .client`）单模式互斥。处于 `.host` 时，点「打开主界面…」直接打开 `HostPanel`；处于 `.client` 时，菜单栏禁用「开启被控端共享」直到退出主控端模式（`endClient()`）。
    - **常驻虚拟屏的采集与生命周期**：当菜单栏常驻虚拟屏已开启时，`HostSession` 优先采集该虚拟屏，断连时不销毁它，也不因 `clientInfo` 覆盖用户在菜单里选定的虚拟屏分辨率；推流期间用户在菜单切换虚拟屏分辨率或刷新率时，`HostSession` 热重启采集管线同步切换。
    - **推流帧率适配**：`CaptureEncoder` 采集帧率上限支持传入虚拟屏当前刷新率（如 `90 / 120 Hz`）以放开原来 `Config.targetFPS = 60` 的硬限制（未激活常驻虚拟屏时维持 `Config.targetFPS`）。
  - **保留兜底与调试能力**：
    - 当用户**未开启**菜单栏常驻虚拟屏且无任何物理显示器时，`HostSession` 仍保留原有的无屏临时兜底虚拟屏逻辑；
    - `MRD_MODE=host` / `MRD_MODE=client` 环境变量仍按原样自动打开主窗口并进入对应模式，方便联调。
- **非目标**：
  - 不做多块虚拟屏、8K、屏幕旋转、任意自定义宽高、EDID/DDC/物理屏控制。
  - 不改动主控端渲染器架构或网络传输协议。
- **反目标**：
  - 不在主控端电脑（笔记本）首次安装打开时默认拉起虚拟屏或被控端监听；
  - 不把状态拆分回两个 `.app`。

## 4. 约束

- 最低系统版本 `macOS 14.0`，`ENABLE_APP_SANDBOX = NO`，`ENABLE_HARDENED_RUNTIME = NO`，使用固定 Apple Development 证书签名以保持 TCC 权限与 `SMAppService` 登录项稳定。
- `CGVirtualDisplay` 生命周期绑定在 `MacRemoteDesktop` 进程内；只要常驻菜单栏不退出，虚拟屏持续在线。
- 单元测试宿主运行（`XCTestConfigurationFilePath != nil`）必须跳过真实 `CGVirtualDisplay` 创建、网络监听和全局 `UserDefaults` 写入，避免测试污染宿主机环境。

## 5. 备选方案与选型

1. **方案一（已选）：统一 `MacRemoteDesktop` 菜单栏优先入口 + 显式「启动配置」子菜单**
   - 做法：使用 `MenuBarExtra` 作为主驻留界面，主窗口通过懒加载控制器按需打开；在菜单内区分「实时开关（被控端 / 虚拟桌面）」与「启动配置（登录自启 / 启动开虚拟屏 / 启动开被控端）」。
   - 权衡：Mac mini 每次开机行为完全确定（不因临时关过服务而失效），笔记本默认全关不误触；代价是菜单中多一个 3 项的「启动配置」子菜单。
2. **方案二（未选）：仅记住上次开关状态，不设启动配置项**
   - 权衡：菜单更短，但临时关停后重启不会自动恢复，且在笔记本试开一次被控端后容易误留开机自启行为。

## 6. 核心模块划分（交由规划与实现）

- `RemoteDesktop/VirtualDisplayConfig.swift`（原 `VirtualDisplayBar/DisplayConfig.swift` 迁入并扩充 `StartupPreferences`：保存 `autoStartVirtualDisplay` 与 `autoStartHost`，默认均为 `false`）。
- `RemoteDesktop/VirtualDisplayController.swift`（原 `VirtualDisplayBar/VirtualDisplayController.swift` 迁入并增加 `onDisplayChanged` 回调以通知正在运行的 `HostSession` 热切采集目标）。
- `RemoteDesktop/VirtualDisplay.swift`（保持单一 `VirtualDisplayManaging` 实现）。
- `RemoteDesktop/HostSession.swift` & `RemoteDesktop/CaptureEncoder.swift`：
  - `HostSession` 注入可选的「常驻虚拟屏信息提供者」（`displayID` + `refreshRate`），优先采集常驻虚拟屏且不对其执行 `teardown`；
  - `CaptureEncoder.start(..., targetFPS: Double?)` 支持按传入目标帧率设置 `SCStreamConfiguration.minimumFrameInterval` 与码率估算（未指定时保留 `Double(Config.targetFPS)`）。
- `RemoteDesktop/App.swift` & `RemoteDesktop/ContentView.swift`：
  - `AppDelegate` + `MainWindowController` 管理主窗口按需显示/关闭与 Dock 图标切换（`.regular` / `.accessory`）；
  - `RemoteDesktopApp` 使用 `MenuBarExtra`（`.menu` 风格）呈现状态、被控端共享开关、虚拟桌面开关/分辨率/刷新率/自定义 Hz、「启动配置」子菜单、「打开主界面…」与退出；
  - `AppState` 整合 `VirtualDisplayController` 与启动自动化执行逻辑，维持 `Mode`（`.idle / .host / .client`）互斥。
- `project.yml` & `build.sh` & `RemoteDesktop/Info.plist` & `MacRemoteDesktopTests/`：
  - 移除 `VirtualDisplayBar` target 和目录，清理 `build.sh` 为只构建安装 `MacRemoteDesktop.app`；
  - `RemoteDesktop/Info.plist` 增加 `LSUIElement = YES`；
  - 将原 `VirtualDisplayBarTests` 迁移整合为 `MacRemoteDesktopTests` 并补充启动配置、模式互斥与帧率适配测试。

## 7. 我代为敲定的实现默认细节（供确认）

1. **菜单结构**：顶部两行状态摘要（被控端状态 + 虚拟屏状态） → `开启被控端共享`（`.client` 模式下置灰禁用） → `虚拟桌面` 区块（开关 + 分辨率 + 刷新率 + 自定义 Hz） → `启动配置` 子菜单（登录时自动启动 / 启动时自动开启虚拟桌面 / 启动时自动开启被控端） → `打开主界面…` → `退出 MacRemoteDesktop`。
2. **菜单栏图标**：虚拟屏或被控端任一开启且正常时显示 `display`；待机全关或报错时分别用默认/提示文案，报错时显示 `display.trianglebadge.exclamationmark`。
3. **HostPanel 推流帧率显示与上限**：[HostSession.swift](../../../RemoteDesktop/HostSession.swift#L204) 的状态行显示实际有效帧率而非写死的 `Config.targetFPS`；自定义高刷沿用 `Config.maxBitrate = 160 Mbps` 保护带宽与硬件编码器。
4. **启动自动开启被控端遇权限缺失时**：在状态栏菜单提示「缺少屏幕录制权限」，并触发权限监听（点击「打开主界面…」可按原有 `HostPanel` 引导打开系统设置）。
