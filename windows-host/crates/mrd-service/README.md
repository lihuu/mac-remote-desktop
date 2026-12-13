# mrd-service

Mac Remote Desktop 的 Windows **服务端骨架**，负责「登录前 / 锁屏」这一段的安全桌面通道
（方案 B 的第一步）。用户登录且未锁屏时，画面仍然由用户会话里的 `mrd-host` 用 WGC 采集，
两者按会话状态交接，不重叠。

> 现状：**骨架 + 可编译**。会话状态、命名管道 IPC、Winlogon 桌面 BitBlt/PNG 采帧、
> 安全桌面 SendInput 都已实现；尚未接入 mrd-proto 推流，也没有 IPC 注入命令。

## 架构

```
                     Windows 11（LocalSystem 服务，session 0）
┌──────────────────────────────────────────────────────────────────────┐
│  mrd-service                                                         │
│  ┌──────────────────┐   WTS 通知（隐藏消息窗口）                       │
│  │ session.rs       │◄──── WM_WTSSESSION_CHANGE / WTS_*  ────────┐    │
│  │ SessionSnapshot  │  loggedOn / locked / sessionId            │    │
│  └────────┬─────────┘                                            │    │
│           │ Arc<Mutex<...>>                                      │    │
│  ┌────────▼─────────┐        ┌──────────────────────────────┐    │    │
│  │ ipc.rs           │        │ logon_desktop.rs             │    │    │
│  │ \\.\pipe\mrd-service ────►│ OpenInputDesktop + BitBlt    │    │    │
│  │ Status / SetVDD  │        │ → PNG（150ms / 帧）          │    │    │
│  └────────┬─────────┘        └──────────────────────────────┘    │    │
│           │                       ▲ 仅未登录/锁屏时                │    │
│           │                  desktop_input.rs                    │    │
│           │                  SetThreadDesktop + SendInput        │    │
└───────────┼──────────────────────────────────────────────────────┘
            │ 行分隔 JSON
     ┌──────▼──────┐        登录后 / 解锁后
     │ CLI / 主控端 │        ┌──────────────────────────────┐
     │ mrd-host     │───────►│ 用户会话：mrd-host（WGC 采集） │
     └─────────────┘        └──────────────────────────────┘
```

- 服务只做「机器级」的事：会话/锁屏状态、VDD 设备启停、安全桌面抓屏与注入。
- **窗口站顺序很重要**：`SetProcessWindowStation(WinSta0)` 必须在进程第一次调用
  USER32/GDI32 或创建任何窗口**之前**完成；`Workers::start()` 里第一个动作就是切窗口站。
- 锁屏状态只能靠 WTS LOCK/UNLOCK 维护；服务在「已经锁屏」的机器上启动时，采集循环会
  每秒探测一次输入桌面名，看到 `Winlogon` 就补上 `locked=true`（见 `logon_desktop.rs`）。
- 视频编码/推流仍是 `mrd-host` 的职责；服务的 PNG 帧后续会通过 mrd-proto 接入，
  或者由控制端在登录前阶段直接消费（尚未定）。
- 端口/协议完全复用现有控制端设计，本 crate 不新增网络监听。

## 目录

| 文件 | 作用 |
| --- | --- |
| `src/main.rs` | 入口；`--install` / `--uninstall` / `--run`；手写 SCM 集成（`StartServiceCtrlDispatcherW`、`RegisterServiceCtrlHandlerExW`、`SetServiceStatus`） |
| `src/session.rs` | 隐藏消息窗口 + `WTSRegisterSessionNotificationEx(NOTIFY_FOR_ALL_SESSIONS)`；维护登录/锁屏状态机 |
| `src/ipc.rs` | 命名管道 `\\.\pipe\mrd-service`，行分隔 JSON；`Status`、`SetVirtualDisplay` |
| `src/logon_desktop.rs` | 安全桌面采集骨架：`OpenInputDesktop` → `SetThreadDesktop` → GDI `BitBlt` → PNG |
| `src/desktop_input.rs` | 安全桌面注入骨架：`SendInput`（绝对坐标 + 扫描码） |

## 服务参数

- 服务名：`MRDService`
- 显示名：`Mac Remote Desktop Service`
- 账户：`LocalSystem`（服务默认账户，安装时不传账号密码）
- 启动类型：自动

SCM 集成是手写的，没有引入 `windows-service` crate：这样可以完全控制
`SERVICE_ACCEPT_SESSIONCHANGE` 的注册与处理器线程，也避免服务二进制多一个依赖。
所有 Win32 调用都来自 `windows = "0.62.2"`。

## IPC 协议

管道名：`\\.\pipe\mrd-service`。**每条消息一行 JSON，以 `\n` 结尾**；请求/应答一一对应。

ACL（`ConvertStringSecurityDescriptorToSecurityDescriptorW` 构造）：

```
D:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;GA;;;IU)
```

即 LocalSystem、Builtin Administrators、交互式登录用户可读写；同时管道以
`PIPE_REJECT_REMOTE_CLIENTS` 创建，拒绝远程连接。

### `Status`

请求：

```json
{"cmd":"Status"}
```

应答：

```json
{
  "ok": true,
  "status": {
    "loggedOn": false,
    "locked": false,
    "sessionId": 0,
    "consoleSessionId": 1,
    "virtualDisplay": true,
    "secureDesktopExpected": true
  }
}
```

- `loggedOn`：枚举到 `WTSActive` / `WTSDisconnected` 会话即为 true。
- `locked`：由 `WTS_SESSION_LOCK/UNLOCK` 事件维护（枚举 API 查不到锁屏状态）。
- `sessionId`：最近一次 WTS 事件所属会话。
- `consoleSessionId`：`WTSGetActiveConsoleSessionId()`，`4294967295` 表示没有控制台会话。
- `virtualDisplay`：当前能否枚举到 VDD 设备（`ROOT\DISPLAY\*`，且未被
  `CONFIGFLAG_DISABLED` 标记为禁用）。
- `secureDesktopExpected`：`!loggedOn || locked`，服务应该接管画面的阶段。

### `SetVirtualDisplay`

```json
{"cmd":"SetVirtualDisplay","enabled":true}
```

应答：

```json
{"ok":true,"status":{...},"detail":"已启用虚拟屏 ROOT\\DISPLAY\\0000"}
```

失败时：

```json
{"ok":false,"error":"pnputil /enable-device ... 失败：..."}
```

**为什么走 pnputil 而不是复用 `mrd-host::display`：**

1. 服务在 session 0，`ChangeDisplaySettingsEx` 只影响调用进程所在会话的显示拓扑，
   服务改不到用户会话里的桌面布局；
2. 把 `mrd-host` 作为依赖会拖进 WGC / Media Foundation，而 session 0 没有可采集的
   交互桌面，这些代码在服务里没有意义；
3. 启/禁用 VDD 是机器级设备操作，`pnputil /enable-device|/disable-device` 与
   `mrd-host --vdd on|off` 走的是同一条底层路径。

设备实例 ID 的判定与 `mrd-host::display::virtual_adapter_instance()` 一致：
枚举 `GUID_DEVCLASS_DISPLAY` 的在位设备，取 `ROOT\DISPLAY\*`。TODO：按 HardwareID
（`ROOT\MTTVDD`）更严格过滤。

### 手工测试（管理员 PowerShell）

```powershell
$pipe = New-Object System.IO.Pipes.NamedPipeClientStream(".", "mrd-service", [System.IO.Pipes.PipeDirection]::InOut)
$pipe.Connect(2000)
$writer = New-Object System.IO.StreamWriter($pipe)
$reader = New-Object System.IO.StreamReader($pipe)
$writer.WriteLine('{"cmd":"Status"}'); $writer.Flush()
$reader.ReadLine()
```

## 安装 / 卸载 / 调试

需要**管理员**权限（安装服务、写 `C:\ProgramData` 日志、启停 VDD）。

```powershell
# 安装（自动启动，LocalSystem）
mrd-service.exe --install

# 启动 / 停止
sc start MRDService
sc stop  MRDService

# 前台调试：不注册服务，直接跑工作线程，按回车退出
mrd-service.exe --run

# 卸载（先尝试停止，再删除）
mrd-service.exe --uninstall
```

日志：`%ProgramData%\MacRemoteDesktop\mrd-service.log`
（可用 `MRD_SERVICE_LOG` 覆盖路径；`RUST_LOG=debug` 调整级别）。
前台模式同时输出到 stderr。

`--run` 和真实服务共用同一套工作线程，区别只有退出条件（回车 vs. SCM STOP）。
直接双击或不带参数在控制台运行会提示「必须由 SCM 启动」，这是预期行为。

## 已知未实现 / 需要验证

1. **session 0 隔离**（最重要）：控制台的登录界面运行在控制台会话（通常是 session 1），
   而服务在 session 0。`OpenInputDesktop` 在 session 0 只能拿到 session 0 自己的输入桌面，
   抓不到控制台登录界面。下一步需要在控制台会话里跑 helper（复制该会话
   `winlogon.exe` 的 SYSTEM token → `CreateProcessAsUser`），helper 复用本 crate 的
   `SecureDesktopCapturer` / `SecureDesktopInput`。
2. **BitBlt 是否能抓到安全桌面**未实测：部分 Windows 版本/策略会把 Winlogon 桌面的
   `BitBlt` 返回成全黑。需要在目标机器上跑 `--run` 并观察日志里的 PNG 字节数与画面。
3. **多显示器 / 分辨率变化**：当前按主屏 `SM_CXSCREEN/SM_CYSCREEN` 抓，登录界面只在
   主屏时可接受；多屏/缩放变化需要扩展。
4. **没有接协议**：PNG 帧只打 debug 日志，没有进 mrd-proto；IPC 也没有注入命令。
   `desktop_input.rs` 目前是独立骨架，等 `Input` 命令设计好再接。
5. **IPC 权限细节**：DACL 只按 SID 放行，未校验调用者会话（同一台机器上任何交互用户
   都能连）。如果需要「只允许当前登录用户」，得在连接后用
   `GetNamedPipeClientProcessId` + token 校验。
6. **客户端线程回收**：每个 IPC 连接一个线程；服务停止时已连接但空闲的客户端线程
   会阻塞在 `ReadFile`，靠进程退出回收（未做 overlapped + CancelIo）。
7. **VDD 启用失败恢复**：`pnputil /enable-device` 失败时只返回错误，没有
   `/scan-devices` 重试或回滚。
8. **服务依赖**：未声明对 VDD 驱动/`mrd-host` 的服务依赖；启动顺序由部署脚本保证。
9. **PNG 编码开销**：每帧同步做 BGRA→RGBA + PNG，4K 下 CPU 占用不低（150ms 一帧）。
   后续应换 JPEG/HEVC 或降低帧率；当前只用于验证抓屏链路。
