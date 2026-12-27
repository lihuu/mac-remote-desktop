# Windows Host（被控端）

Windows 10/11 x64 的被控端实现。只做 Host（被控端），不做 Client（主控端）。
Mac 端 App 继续作为 Client，用来联调。

## 当前状态

- ✅ `crates/mrd-proto`：协议、认证、分帧、媒体包头、文件包、音频格式，带 29 个测试。
- ✅ 跨语言向量：`docs/protocol/vectors/auth_vectors.json` 由 Swift/CryptoKit 生成，Rust 逐字节验证。
- ✅ `crates/mrd-host` 控制通道：
  - TCP 监听 / JSON 分帧 / 可选 AES-GCM
  - 完整认证状态机：Ed25519 签名、X25519、SAS、`--trust-all` 与 6 位 PIN 两种模式
  - `authResult` → `hello` → `ping/pong` → `clientInfo`
  - 视频通道首包 36B token 鉴权
- ✅ 视频链路（真机联调通过）：
  - WGC 采集主显示器（光标不画进画面，关边框，按目标帧率限流）
  - Media Foundation HEVC 硬件编码（NVENC / QSV / AMF），CBR、无 B 帧、GOP 3s
  - BGRA → NV12（BT.709 有限范围，逐行并行），Annex B → 4 字节长度前缀
  - 参数集随关键帧下发；桌面静止时也能用上一帧补发 IDR
  - 首个视频对端接入才启动采集，全部断开 1.5s 后停止（待机零采集/零编码）
- ✅ 输入注入：`SendInput` 绝对坐标 + PC 扫描码；Cmd→Ctrl、Option→Alt，修饰键按位置图实时同步；
  断开时自动释放按键/鼠标键
- ✅ 已用真实 Mac 客户端联调：1080p 动态画面约 30fps、编码 ~4ms、端到端 p50 ~5ms（千兆局域网），
  鼠标移动/点击、键盘输入、Cmd+Z 撤销、滚轮均验证通过
- ⚠️ 虚拟屏是一个三态开关 `vdd.policy`：`auto`（默认，有物理屏就关、无头才开）/ `on`（总是开）/ `off`（总是关）。
  命令行 `--vdd-policy auto|on|off` 指定策略，`--vdd on|off|status` 立即生效并查看拓扑；
  启用后 Windows 设置里会多一块显示器（驱动本身的行为）。
  镜像（克隆）在本机不可用：IddCx 虚拟屏和 NVIDIA 输出跨显卡克隆时 `SetDisplayConfig` 返回 87，
  因此虚拟屏只能以"扩展桌面 + 设为主屏"方式工作（`vdd.mode=extend`），这也是默认关闭它的原因。
- VDD 虚拟显示器（`vdd.mode=extend` 时可用，真机验证）：
  - 主控端 `clientInfo` 上报像素尺寸 + `backingScaleFactor` 后，被控端把 VDD 调成同一像素尺寸、
    DPI 缩放 = `scale × 100%`、并设为**主屏**，物理显示器分辨率/刷新率完全不动（只挪位置）
  - VDD 缺该分辨率时自动写 `C:\VirtualDisplayDriver\vdd_settings.xml` 并
    `pnputil /restart-device`；仍不生效则摘掉监视器 devnode 重新扫描（Windows 按实例缓存 EDID）
  - 主屏切换用 **SetDisplayConfig** 提交整份拓扑：Win11 上 `CDS_SET_PRIMARY` 会返回成功却不变
  - 采集随主屏切换重启（等旧 WGC 会话真正停掉再起），编码器按新尺寸重建 + 补 IDR
  - 最后一个连接断开 / 被控端异常重启时，主屏自动还给物理显示器
- ✅ 剪贴板双向同步（真机验证）：文本 ≤1 MiB、图片 PNG ≤2.5 MiB；
  Windows 侧 CF_DIB ↔ PNG 互转（`png` crate，不依赖 WIC），`GetClipboardSequenceNumber` 250ms 轮询，
  指纹防回环，只在有会话时读剪贴板（待机零开销）
- ✅ 虚拟屏刷新率/DPI 可在 `host.json` 或命令行写死，也支持跟随主控端上报（`clientInfo.refreshHz`），
  采集帧率自动跟虚拟屏刷新率
- ✅ 音频（WASAPI loopback，真机验证）：不需要虚拟声卡，直接在渲染端点用 `AUDCLNT_STREAMFLAGS_LOOPBACK`
  抓系统播放混音，统一 48kHz/2ch/float32 **平面**格式（`AUTOCONVERTPCM` 让系统重采样）；
  独立 TCP 59103，首包 28B `MRA1` 头 + 36B ASBD；第一个音频对端接入才启动采集，最后一个断开 1.5s 后停止
- ✅ 文件拖放（Mac → Windows）：文件通道 59102，`batchStart` 带拖放坐标；
  落点规则与 Mac 一致——桌面 → 桌面，资源管理器窗口 → 该窗口当前文件夹（`IShellWindows` + `IPersistFolder2`），
  其它 → 下载目录；先写临时目录再整体原子移入，同名自动加 ` (1)`，中断清理临时目录
- ✅ 光标模式可配置：`capture.cursor = hidden`（默认，主控端本地绘制、0 延迟）或 `embedded`
  （Windows 光标烧进视频帧，`hello.cursorInVideo` 通知主控端隐藏本地光标）
- ⏳ 下一步：档位预设与 4:4:4 HEVC、Windows 客户端（`mrd-client`）

## 配置

优先级：**默认值 < 配置文件 < 命令行参数**。配置文件默认读
`%LOCALAPPDATA%\MacRemoteDesktop\host.json`（不存在就当全默认），也可以用
`--config <路径>` 指定，格式见 `crates/mrd-host/assets/host.example.json`：

```json
{
  "fps": 0,
  "bitrate_mbps": 0,
  "vdd": {
    "enabled": true,
    "resolution": "auto",
    "refresh_hz": 120,
    "scale_percent": 0
  }
}
```

- `vdd.resolution`：`"auto"` = 跟随主控端上报的像素尺寸（Mac Retina 的物理像素），也可以写死 `"3840x2160"`。
- `vdd.refresh_hz`：`0` = 跟随主控端（还没上报刷新率时 60）；可写 60/90/120/144/160/240。
  选中的刷新率会被写进 VDD 配置的 `<g_refresh_rate>`，模式表里才会有这一档。
- `vdd.scale_percent`：`0` = 跟随主控端 `backingScaleFactor`（Retina → 200%）；也可以写死 125/150/200。
- `fps`：`0` = 跟虚拟屏刷新率，否则按指定值采集/编码。
- `bitrate_mbps`：`0` = 按「像素率 × 0.20」自动算，夹在 25–160Mbps。

对应命令行参数：`--vdd-resolution 3840x2160`、`--vdd-hz 120`、`--vdd-scale 200`、`--fps`、
`--bitrate-mbps`、`--virtual-display`、`--config`。

> 注意：Windows 上换主屏/改分辨率需要提升权限，被控端用计划任务
> `MRDHost`（AtLogOn + HighestAvailable）**直接启动 `mrd-host.exe`**（不经过 cmd / 批处理）。
> `mrd-host.exe` 是 GUI 子系统，启动不弹控制台窗口；运行日志在
> `%LOCALAPPDATA%\MacRemoteDesktop\host.log`（`MRD_HOST_LOG` 可覆盖）。
> - 别再用 `.cmd` 包一层去启动常驻进程：cmd.exe 自己就带一个控制台窗口。
> - 在终端里跑诊断子命令（`--list-monitors` 等）照常打印：exe 启动时会把自己接回父进程的控制台；
>   父进程没有控制台（计划任务、服务）时输出指向 NUL，日志只进文件。
> - 本进程没有控制台可继承，拉起控制台子进程（`pnputil` 等）必须带 `CREATE_NO_WINDOW`，
>   否则每次调用都会闪一个黑框（`display.rs` 的 `run_pnputil`）。

## 无人值守与远程登录（开机/锁屏也能直接登）

现在支持**两种**无人值守方式：

### 方式一：Credential Provider 远程一键登录（推荐，支持开机锁屏输入密码/保存凭据）

`crates/mrd-credprov` 是一个纯用户态 Windows Credential Provider V2 COM DLL（**不需要微软内核驱动签名**）：
- 平时未触发远程登录时不在锁屏上显示任何多余瓷贴；
- Mac 端连接处于登录/锁屏状态的 Windows 后，可在登录卡片里输入并**保存账号密码到 macOS 钥匙串**，支持下次**一键登录**或**自动登录**；
- `mrd-host` / `mrd-service` 通过 SYSTEM 专用命名管道 `\\.\pipe\hatch-credprov` 把凭据交给 `LogonUI.exe` 里的 `mrd_credprov.dll`，由 Windows 官方 LSA 流程完成开机登录或锁屏解锁。

在 Windows 上安装步骤（管理员 PowerShell）：

```powershell
cd windows-host
cargo build --release --workspace

# 建议将 mrd-service.exe、mrd-host.exe、mrd_credprov.dll 放到同一个 SYSTEM 可读目录，例如：
# C:\Program Files\Hatch\
.\mrd-service.exe --install
.\mrd-service.exe --install-credprov
sc start MRDService
```

卸载/排查：
- 注销凭据提供程序：`.\mrd-service.exe --uninstall-credprov`（或 `regsvr32 /u mrd_credprov.dll`）
- 诊断日志：`%ProgramData%\MacRemoteDesktop\credprov.log`（记录 `LogonUI` 加载与 `ReportResult` 状态码，不记录密码）
- 锁屏状态下可在 SYSTEM 权限下执行 `.\mrd-service.exe --test-credprov` 验证管道连通。

> 注意：Credential Provider 走 Windows 账号密码认证（本地账户或微软账户邮箱+密码），不支持直接触发 Windows Hello PIN / 人脸。

### 方式二：自动登录 + 关闭锁屏（极简备选）

如果不想装 `mrd_credprov.dll`：

1. **自动登录**：用 Sysinternals
   [Autologon](https://learn.microsoft.com/sysinternals/downloads/autologon)（管理员运行一次；密码存成 LSA
   秘密，不写注册表明文）。注意 Windows 要求账户有密码。
2. **登录自启**：计划任务 `MRDHost`（`AtLogOn` + 最高权限）已经建好，登录后自动启动 `mrd-host.exe`（无窗口）。
3. **别锁屏**：WGC 采集的是用户桌面，锁屏后是安全桌面，采到的会是黑屏/静止画面。
   设置 → 账户 → 登录选项：把"需要登录"的定时要求关掉；屏幕保护程序不要勾"恢复时显示登录屏幕"。
4. **显示器**：关掉显示器不影响（屏还连着 = 系统里仍有一块活动输出）。
   拔线或无显示器时会自动启用虚拟屏作为唯一屏幕（`--vdd` 相关逻辑），此时不存在"多一块桌面"的问题。

首次搭建如果不想去机器前，也可以用 RDP 登录一次，再在控制台执行
`tscon <会话ID> /dest:console` 把会话接到物理屏。

## 目录

```
windows-host/
  crates/mrd-proto/     # 平台无关协议实现（macOS 可跑测试）
    src/control.rs      # ControlMessage / JSON / 控制帧
    src/crypto.rs       # AES-256-GCM 会话通道
    src/auth.rs         # Ed25519/X25519/HKDF/SAS
    src/media.rs        # 28B 视频包头 / MRDA / HEVC 配置
    src/audio.rs        # 28B 音频包头 / AudioFormatSpec
    src/file.rs         # 文件包 / framer / 路径安全
  crates/mrd-host/      # Windows Host（后续接 WGC/MF/FFmpeg/SendInput/VDD）
```

## 命令

```bash
cd windows-host

# 协议单测 + 跨语言向量
cargo test -p mrd-proto

# 整个 workspace 检查
cargo check --workspace

# 交叉检查 Windows x64（当前机器已装 target）
cargo check --workspace --target x86_64-pc-windows-msvc

# 骨架运行
cargo run -p mrd-host -- --help
```

## 协议规范

- `docs/protocol/README.md`：总览、通道、版本、向量
- `docs/protocol/auth.md`：认证与加密
- `docs/protocol/control.md`：控制消息字段
- `docs/protocol/video.md`：视频包头与 HEVC 规则
- `docs/protocol/audio.md`：音频
- `docs/protocol/file.md`：文件

## Windows 侧固定选择

- 虚拟显示器：**Virtual-Display-Driver**（MIT，SignPath 签名），Host 检测/控制，不自研 IddCx。
- 采集：Windows.Graphics.Capture（WGC），DXGI 仅兜底。
- 编码：Media Foundation 系统/显卡驱动自带的 HEVC 硬件 MFT（NVIDIA NVENC / Intel QSV / AMD AMF），
  不引入 FFmpeg 运行时依赖；4:4:4 按 MFT 能力探测，AMD 回退 4:2:0。
- 输入：`SendInput` + 扫描码。
- 音频：WASAPI loopback，48kHz/2ch/f32。
- 进程：当前用户会话的托盘 App + 任务计划程序登录自启，不做 Windows 服务。
- RDP：不引入。

## 交叉编译备注

`x86_64-pc-windows-msvc` 的 `cargo check` 只需要标准库 target；真正链接需要 Windows SDK/MSVC 或在 Windows 上构建。
`mrd-proto` 不依赖任何 Windows crate，所以在 macOS 上可以完整跑测试。
