# VirtualDisplayBar 设计说明

> 基线说明：本任务在 `.worktrees/feat-virtual-display-menubar`（分支 `feat/virtual-display-menubar`）基于本地 `main`（`7bf2ee3`，包含 `VirtualDisplay.swift` 与 `build.sh`，领先 `origin/main` 11 个提交）开展。

## 1. 意图与背景

用户当前在无头 Mac mini 上依赖 BetterDisplay 维持一块虚拟桌面（4K HiDPI 缩放到等效 1080p），但 BetterDisplay 的自定义刷新率功能需要 Pro 授权，且包含大量无需使用的功能（多屏、8K、旋转、自定义分辨率、显示器限制等）。

本设计定义一个极简、专注、可开机自启的菜单栏小工具 **VirtualDisplayBar**，用来完全替代 BetterDisplay 的虚拟屏功能。

## 2. 规模评估

**小改动（Small change）**：在现有 XcodeGen 工程中新增一个独立菜单栏 App target，复用并小幅增强现有的 `VirtualDisplay.swift`，新增约 2–3 个轻量源文件及 `Info.plist`，同步更新 `project.yml` 与 `build.sh`。

## 3. 目标、非目标与反目标

- **目标**：
  - 仅管理**单块**虚拟显示器，开机自动运行并常驻菜单栏（无 Dock 图标）。
  - 分辨率菜单预设（三选一）：
    - `4K HiDPI (1080p)`：`3840×2160` 物理像素 + `hiDPI = true`（等效 `1920×1080` 逻辑点，**默认**）
    - `2K (1440p)`：`2560×1440`，`hiDPI = false`
    - `1080p`：`1920×1080`，`hiDPI = false`
  - 刷新率菜单：预设 `60 Hz`（**默认**）、`90 Hz`、`120 Hz`，以及「自定义刷新率…」弹窗输入任意合法帧率。
  - 菜单内支持一键开启/关闭虚拟屏、开启/关闭「登录时打开」，并自动持久化上次的分辨率、刷新率与开关状态。
- **非目标**：
  - 不支持多块虚拟屏、8K、屏幕旋转、自定义任意宽高、EDID/DDC/物理屏控制。
  - 本次不修改 `MacRemoteDesktop` 的采集帧率上限（`Config.targetFPS = 60`）；后续如需让远程推流也突破 60fps，另行放开。
- **反目标**：
  - 不依赖内核扩展、DriverKit 或关闭 SIP；不引入多窗口/复杂设置页；不手写 `LaunchAgents` plist 脚本。

## 4. 约束

- 底层使用 CoreGraphics 私有类 `CGVirtualDisplayDescriptor` / `CGVirtualDisplay` / `CGVirtualDisplayMode` / `CGVirtualDisplaySettings`（非沙盒、`ENABLE_APP_SANDBOX = NO`），不能上架 Mac App Store，适合本地签名自用。
- 虚拟屏生命周期绑定在 App 进程内存中，退出 App 虚拟屏即销毁，因此需保持常驻菜单栏（`LSUIElement = true`）。
- 现有 `RemoteDesktop/VirtualDisplay.swift` 的 `updateMode` 目前未对比 `refreshRate`（仅检查宽高和 `hiDPI`），必须补上 `currentRefreshRate` 跟踪，否则同分辨率下切换 60/90/120/自定义 Hz 会被直接跳过。
- 现有 `VirtualDisplay.swift` 依赖 `RemoteDesktop/App.swift` 里的 `MRDLog`，需解耦或抽离轻量日志回调，使两个 target 共享同一份 `VirtualDisplayManager` 而无重复代码。

## 5. 备选方案与选型

1. **方案一（已选）：在当前 `mac-remote-desktop` 工程中新增第二个独立 App target**
   - 做法：在 `project.yml` 新增 `VirtualDisplayBar` target，复用 `VirtualDisplay.swift`，复用 `build.sh` 的固定 Apple Development 证书签名并安装到 `/Applications/VirtualDisplayBar.app`。
   - 权衡：直接复用既有签名、构建链路与虚拟屏实现，产出的 `.app` 与 `MacRemoteDesktop.app` 完全独立运行、互不捆绑；代价仅是源码同在一个仓库。
2. **方案二（未选）：在工作区外新建独立仓库/工程**
   - 权衡：仓库级彻底隔离，但需重复维护 `VirtualDisplay.swift` 与签名构建脚本。
3. **方案三（未选）：无 UI 后台 LaunchAgent CLI**
   - 权衡：无法用菜单快速切换分辨率和输入自定义刷新率，且不如 `SMAppService.mainApp` 贴合 macOS 登录项管理。

## 6. 交由实现阶段敲定的默认细节（供确认）

- **App 标识与命名**：App 名称 `VirtualDisplayBar`（Bundle ID `com.macrd.virtualdisplaybar`），状态栏图标使用 SF Symbol `display`，不显示 Dock 图标（`LSUIElement = YES`）。
- **自定义刷新率交互**：保持原生 `.menu` 样式菜单栏，点击「自定义刷新率…」时弹出轻量 `NSAlert` 输入框（带当前刷新率预填与合法范围校验，如 `24...240` Hz，允许小数或整数）。
- **开机自启**：使用 macOS 13+ 原生 `SMAppService.mainApp` 切换「登录时打开」，并在菜单展示当前注册状态及失败提示。
- **构建脚本**：扩展 `build.sh` 同时构建、用固定证书签名并安装 `VirtualDisplayBar.app` 到 `/Applications/`（保留原有 `MacRemoteDesktop.app` 构建逻辑不变，也可按参数或全部构建）。
