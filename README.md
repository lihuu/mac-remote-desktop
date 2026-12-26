# Hatch

原名 *Mac Remote Desktop*。纯原生编写的跨平台局域网 / 雷雳直连超低延迟远程桌面：macOS 端（本分支，Swift 原生）同一个 App 同时包含**被控端**（Host）与**主控端**（Client），零第三方运行时依赖；Windows 被控端（Rust）位于 `windows-host` 分支。

核心技术栈：`ScreenCaptureKit` + `VideoToolbox`（HEVC / Apple ProRes）+ `Metal` + `Network.framework` + `AVSampleBufferDisplayLayer` + `AVAudioEngine` + `CryptoKit` + `CGEvent` + `CGVirtualDisplay`。

---

## 一、核心能力

- **超低延迟视频推流**
  - 四档编码：`HEVC 4:2:0`（省流）、`HEVC 4:4:4`（Metal Compute 零内核卡死转换，文字锐利）、`ProRes 422 Proxy`（帧内极速）、`ProRes 4444`（雷雳网桥专享，非网桥自动降级保护）。
  - 支持最高 `7680` 宽原生分辨率（4K / 5K / 6K / 8K）、高刷屏默认跟随真实刷新率（支持 `60 / 90 / 120 / 144 Hz` 覆盖）、可选 `Display P3` 广色域（4:4:4 / ProRes 4444）。
  - 通过 `SCStream.updateConfiguration` 无黑屏热切分辨率/编码/帧率/色域；采集→编码提交侧内置积压保护（`maxInFlightFrames = 2`），防止 VideoToolbox 排队放大延迟。
  - **按需零采集待机**：无主控端连接时不建 `SCStream`；断开留 1.5s 宽限后停止采集。
- **独立低延迟音频通道**
  - `ScreenCaptureKit` 48kHz 立体声 PCM 裸传（独立 TCP 端口 `59103`，不与大帧视频争抢队头），客户端 `AVAudioEngine + AVAudioSourceNode` 配合 **20ms 抖动缓冲**（积压 > 60ms 自动丢旧帧）。
  - 连接期间默认自动静音被控端本机扬声器，断开/退出自动恢复原有静音与音量状态。
- **近本地体验的交互与协同**
  - **光标分离 + 形状同步**：被控端不把光标画入视频流，主控端本地渲染实现 0ms 跟手，同步远端 `NSCursor` 形状与热点。
  - **系统快捷键接管**：通过 `CGEventTap` 将 `⌘Space`、`⌘Tab`、`⌃方向键` 等透传远端，`⌃⌥Esc` 随时切回本机。
  - **双向剪贴板 & 文件拖放**：支持文本/PNG 图片双向同步，以及直接把本机文件/文件夹拖入远程访达窗口或桌面。
  - **内置常驻 P3 虚拟屏**：基于 `CGVirtualDisplay` 创建 HiDPI Display P3 虚拟显示器（无头 Mac mini 无需插 HDMI 欺骗器），支持菜单栏一键启停与登录项自启。
- **点对点安全认证与断流自愈**
  - Ed25519 设备身份 + Curve25519 密钥协商，支持首次弹窗审批 / 6 位临时配对码 / 雷雳网桥自动信任，以及可选 `AES-GCM` 全通道加密。
  - 局域网建连后若双方存在 `bridge*` 雷雳网桥，350ms 内自动探测并无感切换全链路至雷雳桥。
  - 被控端 `SCStream` 异常中断自动指数退避恢复（最多 5 次）；主控端非主动断线自动按 `1s / 2s / 4s` 退避重连（最多 3 次）。

---

## 二、实测性能（Mac mini M6 → MBP M4 Pro，雷雳网桥）

| 配置 | 请求帧率 | 实际上屏 | 端到端 p50 / p95 / p99 | 编码耗时（含排队） | 码率 |
|---|---|---|---|---|---|
| 4K HEVC 444 | 60 | 56–57 fps | 22.5 / 30.6 / 33 ms | 21.9 ms | 7–14 Mbps |
| **4K ProRes 422 Proxy** | **120** | **120–127 fps** | **7.2 / 9.8 / 10.5 ms** | 6.3 ms | ~575 Mbps |
| 4K ProRes 4444 | 90 | 84 fps | 9.3 / 11.0 / 14.7 ms | 7.5 ms | ~2078 Mbps |

> 结论：4K120 瓶颈在编码算法而非雷雳带宽（网络仅 ~1ms）；`HEVC` 在 4K 的硬编上限约为 `60–65 fps`，需要 4K120 需使用帧内 `ProRes`。

---

## 三、目录结构

```text
mac-remote-desktop/
├── project.yml                      # XcodeGen 工程描述（增删文件或改配置后执行 xcodegen generate）
├── Hatch.xcodeproj/                 # 已生成的 Xcode 工程
├── build.sh                         # Release 构建 + 固定开发证书签名 + 安装到 /Applications
├── deploy.sh                        # 构建并同步部署到本机与远端 macmini（含 LaunchAgent 保活）
├── docs/                            # 架构审计与交接文档
├── MacRemoteDesktopTests/           # 单元测试与不变量属性测试（113 个用例）
└── RemoteDesktop/                   # 15 个 Swift 源文件 + Info.plist
    ├── App.swift                    # @main 菜单栏常驻 / 主窗口 / 全局 Config / AppState / Bonjour
    ├── ContentView.swift            # SwiftUI 界面（首页 / 被控端 / 发现列表 / 流画布与监控浮窗）
    ├── HostSession.swift            # 被控端会话编排、四通道监听、CGEvent 键鼠注入
    ├── ClientSession.swift          # 主控端会话编排、时钟偏移估算、P50/95/99 统计、自动重连
    ├── CaptureEncoder.swift         # SCStream 采集、Metal 4:4:4 转换、VT 编码、提交侧积压保护、热切换
    ├── VideoRenderer.swift          # AVSampleBufferDisplayLayer 硬解渲染、CADisplayLink、快捷键接管
    ├── AudioStream.swift            # 48kHz PCM 提取、20ms/60ms 抖动缓冲、AVAudioEngine、被控端静音看护
    ├── WireProtocol.swift           # 控制消息 JSON 编解码、28B 视频包头、StreamAuthPreamble、MessageFramer
    ├── SecurityAuth.swift           # Ed25519 / Curve25519 握手、AES-GCM、已信任设备与临时配对码
    ├── FileTransfer.swift           # 独立文件传输通道（TCP 59102）与远程访达落点探测
    ├── ClipboardSync.swift          # 双向剪贴板同步（防回环指纹校验）
    ├── CursorShapeSync.swift        # 远端系统光标图像与热点同步
    ├── VirtualDisplay.swift         # CGVirtualDisplay 私有 API 封装（HiDPI + Display P3 原色）
    ├── VirtualDisplayConfig.swift   # 虚拟屏预设、刷新率校验、体验开关持久化
    └── VirtualDisplayController.swift # 虚拟屏开关控制与 SMAppService 登录项管理
```

---

## 四、网络通道与协议

| 通道 | 默认端口（占用顺延 `+10`） | 传输与作用 |
|---|---|---|
| 控制通道 | TCP `59100`（`noDelay`） | 4B 长度前缀 JSON：配对鉴权、键鼠、心跳、剪贴板、光标形状、主机遥测 |
| 视频通道 | TCP `59101`（`noDelay`） | 36B `StreamAuthPreamble` + 28B `PacketHeader`（`"MRD1"`）+ 裸 HEVC/ProRes 帧 |
| 文件通道 | TCP `59102` | 36B `StreamAuthPreamble` + 分块文件/文件夹流（按次建连） |
| 音频通道 | TCP `59103`（`noDelay`） | 36B `StreamAuthPreamble` + 28B `AudioPacketHeader`（`"MRA1"`）+ ASBD / 裸 PCM |

Bonjour 广播服务类型为 `_macrd._tcp`（只广播控制端口，其余端口与候选网卡由 `hello` 消息下发）。

---

## 五、构建、签名与部署说明

### ⚠️ 分发与公证说明
- 本项目目前**未做 Apple 公证（Notarization），也未上架 App Store**，定位为源码自编译 / 个人双机使用。
- **不要直接拷贝未签名或 ad-hoc 签名的构建分发给别人**：未公证的 `.app` 在其他 Mac 上直接下载运行会被 Gatekeeper 拦截，且每次 ad-hoc 重编都会改变 CDHash，导致「屏幕录制 / 辅助功能 / 登录项」权限失效。
- **推荐用法**：用 Xcode 或 `./build.sh` 配合你自己的 **Apple Development 证书**在本地源码编译并签名（`build.sh` 会自动选用本机有效的开发证书，或通过 `MRD_SIGN_IDENTITY` / `.build.local` 指定；无证书时回退 ad-hoc 签名 `-`）。
- 若直接运行未公证的手动构建包，首次打开前可在终端执行 `xattr -cr /Applications/Hatch.app` 清除隔离属性。

### 常用命令

```bash
# 1. 打开工程开发调试
open Hatch.xcodeproj

# 2. 修改 project.yml 或增删 Swift 文件后重建工程
xcodegen generate

# 3. 运行全部单元测试（113 个）
xcodebuild test -project Hatch.xcodeproj -scheme Hatch -destination 'platform=macOS'

# 4. 本机 Release 构建 + 固定证书签名 + 安装到 /Applications
./build.sh

# 5. 双机构建并部署到本机与远端 Mac（默认 ssh macmini，含 LaunchAgent 开机自启与 KeepAlive）
./deploy.sh
```

### 运行权限与开关约束

| 权限 / 能力 | 用途 |
|---|---|
| 屏幕与系统音频录制 | 被控端采集画面与系统声音 |
| 辅助功能 | 被控端注入全局键鼠事件；主控端（可选）`CGEventTap` 接管系统快捷键 |
| 本地网络 | Bonjour `_macrd._tcp` 发现与直连（若被拦截，可在界面直接输入 IP 连接） |
| App Sandbox / Hardened Runtime | **均保持关闭**（全局 `CGEvent` 注入、端口监听及私有 `CGVirtualDisplay` 依赖该配置） |

### 调试环境变量与日志
- `MRD_MODE=host|client`：启动即进入对应模式并自动打开主窗口。
- `MRD_HOST=ip[:port]`：`client` 模式下自动直连指定主机；`MRD_AUTOCONNECT=1` 自动连接 Bonjour 发现的首台主机。
- 运行日志同时输出到统一日志与 `~/Library/Logs/MacRemoteDesktop.log`（含每 5 秒一条的 `stats:` 帧率/分位延迟/音频水位摘要）。
- 单机自测：`open -n /Applications/Hatch.app` 开两个实例即可通过回环自连测试（本机回环不会触发被控端自动静音）。

---

## 六、已知边界

- **单显示器采集**：当前一次推流仅采集单个目标显示器（优先常驻虚拟屏 → 内置虚拟屏 → 主显示器），暂不支持多显示器同屏或跨屏拖拽。
- **仅面向局域网 / 雷雳直连**：全部通道走明文 TCP（可选应用层 `AES-GCM`），未做公网穿透、丢包重传 FEC 或多码率自适应（ABR）。
- **私有 API 依赖**：虚拟显示器通过 ObjC runtime 调用 `CGVirtualDisplay`，未来 macOS 大版本更新存在接口变动风险（已做失败回滚）。

---

## 七、开源协议

本项目基于 [MIT License](./LICENSE) 开源。

---

## Windows 被控端（Rust）——在 `windows-host` 分支

本仓库有两个长期分支，按语言/平台分开维护：

| 分支 | 内容 | 语言 |
|---|---|---|
| `main` | macOS 客户端 + 被控端（本目录） | Swift（原生框架） |
| `windows-host` | Windows 被控端 + `docs/protocol/` 协议规范 | Rust |

Windows 端刻意不合并进 `main`：两套系统底层完全不同（ScreenCaptureKit vs WGC、
VideoToolbox vs Media Foundation、CGEvent vs SendInput），共用的只有协议。

### 拿到 Windows 端代码

```bash
# 方式一：单独克隆那个分支
git clone -b windows-host https://github.com/lihuu/mac-remote-desktop.git mrd-windows

# 方式二：在当前仓库旁边挂一个 worktree（推荐，两边可以同时改）
git worktree add ../mrd-windows windows-host
```

切过去之后，`windows-host/README.md` 里有完整的构建、运行、配置说明，要点：

```bash
cd windows-host
cargo test --workspace            # 协议单测（macOS 上也能跑）
cargo build --release             # Windows 上构建被控端
./build.sh / ./deploy.sh          # 本机/远端部署（见 windows-host/README.md）
```

被控端启动示例（Windows）：

```
mrd-host.exe --trust-all --fps 60            # 直接采集物理屏
mrd-host.exe --vdd-policy auto|on|off        # 虚拟屏三态开关
mrd-service.exe --install                    # 可选：系统服务（登录界面采集）
```

配置在 `%LOCALAPPDATA%\MacRemoteDesktop\host.json`，字段见
`windows-host/crates/mrd-host/assets/host.example.json`。

### 已知限制

- Windows 的**登录界面只能看、不能操作**：安全桌面禁止 `SendInput`，需要签名的凭据提供程序
  （TeamViewer 路线）或 UIAccess 才能突破，暂未实现。日常用法是到机器前登录一次、并关闭自动锁屏。
- 详细记录见 `windows-host/README.md` 的"无人值守"一节。
