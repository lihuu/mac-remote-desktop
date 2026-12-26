# AGENTS.md

This file provides guidance to coding agents working in this repository. It is the single source of project instructions (Claude Code loads it directly when there is no project `CLAUDE.md`; other agents that follow the AGENTS.md convention read it too).

## 项目是什么

**Hatch**（原名 *Mac Remote Desktop*）：纯原生编写的跨平台局域网远程桌面（macOS 端在本分支，Swift 原生；Windows 被控端在 `windows-host` 分支，Rust）。macOS 端同一个 App 既做被控端（Host）也做主控端（Client），无第三方运行时依赖，核心框架为 ScreenCaptureKit / VideoToolbox / Network.framework / AVSampleBufferDisplayLayer / CGEvent，虚拟屏用私有 CGVirtualDisplay。底层保留 `com.macrd.remotedesktop` Bundle ID、`_macrd._tcp` Bonjour 与既有线协议，以确保 TCC 权限与 Windows 端无痛兼容。

- 菜单栏常驻（`LSUIElement = true`），主窗口按需用 `NSWindow` + `NSHostingController` 创建，关闭后退回纯菜单栏。
- macOS 14+；`SWIFT_VERSION 5.0`、`SWIFT_STRICT_CONCURRENCY minimal`；App Sandbox 与 Hardened Runtime 均关闭（全局 `CGEvent` 注入、监听端口、私有 `CGVirtualDisplay` 都依赖这一点）。
- 版本号在 `project.yml`（当前 0.9 / build 18），`RemoteDesktop/Info.plist` 也由 XcodeGen 生成。
- 源码只有 `RemoteDesktop/` 下 13 个 Swift 文件：`App`/`ContentView`（UI 与状态）、`HostSession`/`ClientSession`（两端编排）、`CaptureEncoder`、`VideoRenderer`、`WireProtocol`、`FileTransfer`、`ClipboardSync`、`CursorShapeSync`、`VirtualDisplay`/`VirtualDisplayConfig`/`VirtualDisplayController`。

## 常用命令

```bash
# 打开工程
open Hatch.xcodeproj

# 改动 project.yml 或增删源文件后，重新生成工程与 Info.plist
xcodegen generate

# 构建 + 固定证书签名 + 安装到 /Applications（仅本机）
./build.sh

# 构建并部署到本机 + 远端 Mac（默认 macmini），部署后自动重启双方 App 以便直接测试
./deploy.sh

# 仅构建
xcodebuild -project Hatch.xcodeproj -scheme Hatch \
  -configuration Debug -destination 'platform=macOS' build

# 全部单元测试（约 1 秒）
xcodebuild test -project Hatch.xcodeproj -scheme Hatch \
  -destination 'platform=macOS'

# 单个测试
xcodebuild test -project Hatch.xcodeproj -scheme Hatch \
  -destination 'platform=macOS' \
  -only-testing:HatchTests/MacRemoteDesktopTests/testShouldApplyModeDetectsRefreshRateChange
```

- `./build.sh` 默认自动选用本机第一张有效的 `Apple Development` / `Developer ID Application` 证书（也可用 `MRD_SIGN_IDENTITY` 或 `.build.local` 固定指定），然后把旧 app 移进废纸篓并 `ditto` 到 `/Applications`。**不要在日常开发时改成 ad-hoc 签名**：TCC（屏幕录制/辅助功能）和 SMAppService 登录项按签名识别，重新 ad-hoc 签名会让既有授权失效。
- `./deploy.sh` 会在每次功能/修复完成后把同一个固定签名包安装到本机 `/Applications/Hatch.app` 并通过 `ssh macmini` 同步替换远端被控机 `/Applications/Hatch.app`，同时维护远端 `~/Library/LaunchAgents/com.macrd.remotedesktop.plist`（Aqua 会话开机自启 + `KeepAlive` 崩溃自动拉起保活），避免协议或功能改动后双端版本不一致。
- **开发交付标准流程**：改完代码后依次执行 `xcodegen generate`（若改了 `project.yml` 或增删文件）→ `xcodebuild test` → `git commit` & `git push` → `./deploy.sh`，部署完成后再提醒用户可直接实机测试。
- 测试挂在自动生成的 `Hatch` scheme 的 test action 下；仓库没有共享 `.xcscheme`，`-scheme HatchTests` 并不存在（归档计划里出现过，别照抄）。

## 运行与调试

- `MRD_MODE=host|client`：启动即进入对应模式并打开主窗口；`MRD_HOST=ip[:port]` 让 client 模式启动后自动直连；`MRD_AUTOCONNECT=1` 让 client 自动连接 Bonjour 发现的第一个主机。
- 日志同时进 `os.Logger`、stdout 和 `~/Library/Logs/MacRemoteDesktop.log`（`MRDLog`）。排查权限、端口、连接问题先 tail 这个文件。
- 单机自测：`open -n /Applications/Hatch.app` 开两个实例，一个选被控端、一个选主控端；网络走回环，延迟数据仅供参考。

## 架构

### 入口与状态
- `App.swift`：`@main` 菜单栏 App（`MenuBarExtra`）+ `AppDelegate` + `MainWindowController`；`Config` 集中所有调参常量（端口、码率上下限、分片大小、心跳间隔）；`CaptureProfile`（4K/2K/1080p）与 `CodecPreset`（4:2:0 / 4:4:4 / ProRes）持久化在 UserDefaults。
- `AppState` 是唯一 UI 数据源（`@MainActor`），所有网络/采集细节委托给 `HostSession` / `ClientSession`；`mode` 在 idle/host/client 之间互斥。它同时持有 `VirtualDisplayController`（虚拟屏开关、分辨率、刷新率、登录项）。
- `ContentView.swift`：三套界面——首页、被控端面板（状态/档位/权限）、主控端发现列表 + 全屏画布 + 右上角统计浮窗与体验开关。

### 网络：三条独立 TCP 连接 + Bonjour
```
被控端                                                 主控端
TCP 59100 控制通道（JSON，4B 大端长度前缀，noDelay）←→ 键鼠 / 心跳 / 剪贴板 / 光标形状
TCP 59101 视频通道（[PacketHeader][裸 HEVC/ProRes]）  ← 单向推流
TCP 59102 文件通道（[1B type][4B len][分块流]）       ← 拖放文件/文件夹入访达（按次建连）
Bonjour _macrd._tcp 只广播控制端口；hello 消息再告知视频端口、文件端口与候选 IP
```
- 端口占用自动顺延：控制/视频/文件先试 `+10`（59110/59111/59112），再退到临时端口；主控端手动直连 59100 被拒时回退 59110。Bonjour 被「本地网络」权限拦时用「直连 IP」兜底。
- **视频通道已经是 TCP（注释称 TSO/硬件分段卸载），不是 UDP**：`WireProtocol.swift`、`ClientSession`、`HostSession` 里的 "UDP"、`udpPort`、26 字节包头、1200 字节分片等注释/命名是历史遗留。实际发送是「一帧一条 `[28B PacketHeader][整帧 payload]`」，`fragCount` 恒为 1；`FrameAssembler` / `VideoPacketizer.videoPackets` 仅剩单测和遗留路径使用。不要照注释去实现 UDP 逻辑。
- 视频发送串行在专用 `videoQueue`；某对端积压 ≥2 帧时丢弃后续 P 帧并请求 IDR（`HostTransport.sendVideoFrame`），避免队头堆积。控制与视频分队列，防止大帧发送阻塞鼠标注入。
- `hello` 携带 `candidates`（bridge*/en* 的 IPv4）。主控端若当前不在雷雳网桥且双方都有 `bridge*` IP，会用 350ms 探测把控制+视频升级到雷雳网桥（`probeAndPromoteThunderbolt`）。
- 心跳 0.5s ping/pong，按往返对称估算 `clockOffset`；端到端延迟 = `本机时间 + offset - 帧时间戳`，再用包头 `encodeMicros` 拆成编码与网络两段。
- 改协议时四处同步：`Msg` 常量、`ControlMessage` 可选字段、两端 `switch message.type`、协议单测。`ControlMessage` 刻意用扁平可选字段而非带关联值的 enum，以兼容跨版本编解码。

### 采集与编码（`CaptureEncoder.swift`）
- `SCStream` 采集主显示器；用 `filter.pointPixelScale` 把点换算为像素，再按 `CaptureProfile.maxWidth` 等比裁宽、宽高取偶；`queueDepth = 4`。
- `showsCursor = false`：光标不画进视频，主控端保留本地光标获得 0ms 跟手，光标形状由 `CursorShapeMonitor` 单独同步。
- 编码器：`VTCompressionSession`，`RealTime=true`、`AllowFrameReordering=false`；**故意不设** `EnableLowLatencyRateControl`（会把编码器路由到更慢的 `hevc.rtvc`，当前走 `ave.hevc`）。码率 = 像素率 × `CodecPreset.bitsPerPixel`，夹在 25–160Mbps；关键帧间隔 3s（ProRes 1s）。
- 4:4:4 模式用 `Metal444Converter`（Metal compute kernel）把 BGRA 转 4:4:4，规避 `VTPixelTransferSession` 在 Apple Silicon 上的内核卡死。
- 缓存最后一个 IDR：新主控端接入时立即补发，避免静止画面等不到下一帧；`constantFPS`（UI 上叫"静止时保持推流"）打开时用 keepalive 定时器**每秒补发一帧**（`keepaliveIntervalNanos = 950ms`）——**故意不按目标刷新率补**：重复帧不会让画面更流畅，按 120fps 补会白烧编码预算并挤占 VT 的在途名额，让真实画面变化被提交侧丢帧保护丢掉。
- 实测瓶颈是 VideoToolbox 编码（4K ≈ 15ms/帧，2K ≈ 9ms，网络 < 1ms）。调延迟先动编码参数/分辨率，不要先怀疑网络。

### 被控端（`HostSession.swift`）
- 按需采集：0 个视频对端时完全不建 SCStream（待机零资源），首个对端连接才启动编码；全部断开后留 1.5s 宽限再停。采集/编码的启停全部串行在 `captureStateQueue`，并用 `encoderGeneration` 丢弃过期异步任务——改这块必须维持「串行 + 代际」模型。
- 显示器选择优先级：`AppState` 公布的常驻虚拟屏快照 → `HostSession` 自己的内置虚拟屏 → `SCShareableContent` 主显示器；都没有时用 `CGVirtualDisplay` 兜底创建 3840×2160@60 HiDPI。主控端通过 `clientInfo` 上报像素尺寸，只用于调整**兜底**虚拟屏（常驻虚拟屏不参与，见 `shouldResizeFallbackDisplay`）。
- `InputInjector`：0…1 归一化坐标 × 目标显示器 `CGDisplayBounds` → `CGEvent.post(tap: .cghidEventTap)`；修饰键用 `.flagsChanged`；控制连接全断时 `releaseAll()` 释放按住的键。需要「辅助功能」权限。
- `ClipboardMonitor`（0.25s 轮询 `changeCount` + 指纹防回环；文本 ≤1MB、PNG ≤2.5MB）与 `CursorShapeMonitor`（1/30s 轮询 `CGSCurrentCursorSeed()`，变化时抓 `NSCursor.currentSystem` 压 PNG；≤256KB）只在有对端时运行。

### 主控端（`ClientSession.swift` + `VideoRenderer.swift`）
- 控制连接有 6s 看门狗、端口回退；收到 `hello` 后建视频连接，并上报主控端屏幕像素尺寸与 scale。
- 视频接收按 `PacketHeader.totalLength` 分块读入预分配的 `CMBlockBuffer`，零拷贝包装为 `CMSampleBuffer`；仅 CALayer 入队切回主线程。
- **PTS 必须用主控端本地 host clock**（`CMClockGetHostTimeClock()`），不能用被控端 uptime：主控端 uptime 较小时 FigImageQueue 会把帧当成未来时间无限积压导致黑屏。这是刻意保留的设计，不要"简化"。
- 非关键帧必须连续（`frameID == last + 1`）；任何断链、解码器 flush、背压丢帧都要置 `awaitingKeyframe` 并立即请求 IDR，否则 HEVC 参考链错配。
- 参数集只在签名变化时重建 `CMVideoFormatDescription`，否则显示层会误判分辨率切换而闪一下。
- **三个 FPS 不是一回事，改指标时别混**：`fpsEnqueued` = 塞进显示层的帧（上界，可能高于刷新率）；`displayHz` = `CADisplayLink` 数出的真实刷新率；`fps` = `min(入队, 刷新率)`，因为 `AVSampleBufferDisplayLayer` 每个刷新周期最多呈现一帧。`fpsReceived` = 组帧成功。`hostFPS` = 被控端 VT 编码出帧率。
- `RemoteCanvasView` 的 backing layer 就是 `AVSampleBufferDisplayLayer`；鼠标坐标按 `.resizeAspect` 后的 `videoRect()` 归一化（扣掉黑边），y 轴翻成左上原点；它同时负责本地键鼠事件、鼠标合并开关和远端光标 cursorRects。
- `SystemHotkeyCapture`：`CGEventTap` 拦截被 macOS 提前吃掉的系统快捷键（⌘Space/⌘Tab/⌘H/⌘M/⌃方向/⌘⇧3-5 等）并转发远端，⌃⌥Esc 切回本地。**每个事件都实时复核**窗口是否为前台 key window、同一 Space、无 sheet；不满足就透传并摘掉 tap——不要退化成只在获得焦点时检查一次。

### 虚拟显示器
- `VirtualDisplayManager` 通过 ObjC runtime 调用私有 `CGVirtualDisplay` / `CGVirtualDisplayDescriptor` 创建 HiDPI 虚拟屏，支持运行时改模式（`VirtualDisplay.swift`）。
- `VirtualDisplayController` 负责菜单栏开关键、模式持久化、登录项（SMAppService）、失败回滚，并把 `activeDisplaySnapshot` 通过加锁的 `PersistentDisplaySnapshotBox` 跨队列交给 `HostSession`。
- `VirtualDisplayManaging` / `LaunchAtLoginManaging` 两个协议是测试注入点。

## 测试约定（`MacRemoteDesktopTests`）
- 只测纯逻辑与状态机：协议编解码、坐标映射、刷新率校验、偏好持久化（每个测试用独立 UserDefaults suite）、热键分类/前台守卫、光标去重、剪贴板防回环、AppState 互斥与启动计划。没有网络/采集/TCC 集成测试。
- App 在测试宿主里必须保持惰性：`AppState.makeRuntimeDefault()` 检测 `XCTestConfigurationFilePath`，改用 `NoOpVirtualDisplayManager` / `NoOpLaunchAtLoginManager` 并关闭副作用。新增依赖真实显示器、权限或全局 UserDefaults 的代码前，先加协议或注入点，否则会污染宿主环境。
- 尽量把可测逻辑做成 `static func` 纯函数（如 `shouldApplyMode`、`reloadAction`、`selectDisplay`、`shouldInterceptSystemHotkey`），这是现有测试的主要抓手。

## 常见坑
- README 有过时内容（"7 个 Swift 文件"、UDP 推流、剪贴板/光标同步 TODO 均已完成）。以代码为准；README 中的实测数据（4K 编码 15.9ms、2K 9.3ms、`ave.hevc` vs `rtvc`）仍然有效。
- `PacketHeader` 实为 **28 字节**（`Config.headerSize`），文件头注释写 26 是遗留；`fragIndex/fragCount` 在 TCP 路径下不再承载分片语义。
- 重新编译后 TCC 权限「失效」是签名变化，不是代码 bug。
- 菜单栏/体验开关改动通常涉及三处：`MenuBarContentView`（或 `StreamingView` 按钮）、`AppState` setter、`StreamTuningStore`；setter 要同时写 store 并通知运行中的 session。
- 版本号分散在 `project.yml` 的 `CFBundleShortVersionString`/`CFBundleVersion` 与 `CURRENT_PROJECT_VERSION`（当前 15 vs 13 已不一致）；改版本时一起改并 `xcodegen generate`。
