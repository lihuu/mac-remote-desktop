# 控制通道

传输：TCP，`[4B 大端长度][JSON UTF-8]`，可选 AES-GCM。长度上限 16 MiB。

- 明文：`[len][JSON]`
- 密文：`[len][8B counter][ciphertext][16B tag]`，AAD 为空
- 认证完成前为明文；`authResult` 是最后一帧明文，之后按 `useEncryption` 切换。

## 1. 消息方向

| type | 方向 | 用途 |
|---|---|---|
| `authInit` | C → H | 客户端身份 + 临时公钥 |
| `authChallenge` | H → C | 主机身份 + 签名 + 配对状态 |
| `authProof` | C → H | 客户端签名 |
| `authPinSubmit` | C → H | 提交 6 位配对码 |
| `authResult` | H → C | 认证结果 + sessionToken |
| `hello` | H → C | 视频/文件/音频端口、主机名、候选 IP |
| `clientInfo` | C → H | 客户端屏幕像素尺寸、scale、刷新率（可选）、暂停状态 |
| `ping` | C → H | 心跳，每 0.5s |
| `pong` | H → C | 回显 `t`，附 `h` |
| `mouse` | C → H | 归一化坐标移动 |
| `button` | C → H | 鼠标按下/抬起 |
| `scroll` | C → H | 滚动增量 |
| `key` | C → H | 键盘按下/抬起 |
| `keyframe` | C → H | 请求 IDR |
| `streamTuning` | C → H | 运行期体验开关 |
| `clipboard` | 双向 | 文本 / PNG |
| `cursorShape` | H → C | 远端光标形状 |
| `hostStats` | H → C | 采集/编码遥测，每 0.5s |

## 2. 字段表

`ControlMessage` 是扁平结构，所有字段除 `type` 外都是可选的。`Data` 类型在 JSON 中是**标准 base64 字符串**。

### 2.1 版本与能力（v2 新增，旧端不发）

| 字段 | 类型 | 说明 |
|---|---|---|
| `protocolVersion` | u32 | 当前建议 2 |
| `platform` | string | `"macos"` / `"windows"` |
| `caps` | [string] | 例：`["hevc","h264","audio_pcm_f32","file","clipboard","cursor"]` |

接收方必须忽略未知字段/未知 type；旧客户端会忽略这些字段。

### 2.2 指针

| 字段 | 类型 | 说明 |
|---|---|---|
| `x` / `y` | f64 | 0…1，左上角原点 |
| `button` | int | 0 左 / 1 右 / 2 中 |
| `down` | bool | 按下/抬起 |
| `count` | int | 点击次数（双击时 event.clickCount） |
| `dx` / `dy` | f64 | 滚动增量（像素；非精确滚动已 ×10） |

### 2.3 键盘

| 字段 | 类型 | 说明 |
|---|---|---|
| `keyCode` | u16 | macOS 虚拟键码（旧字段） |
| `flags` | u64 | `NSEvent.ModifierFlags.rawValue`（旧字段） |
| `hidUsage` | u16 | v2：USB HID Usage ID（Keyboard/Keypad page 0x07） |
| `modifiers` | u32 | v2：shift=1, ctrl=2, alt=4, meta=8, caps=16, fn=32 |

Windows Host 应优先用 `hidUsage`/`modifiers`；缺失时用 `keyCode`/`flags` 映射。`flags` 的已知位：

| 位 | 值 | 含义 |
|---|---:|---|
| 16 | 0x10000 | caps lock |
| 17 | 0x20000 | shift |
| 18 | 0x40000 | control |
| 19 | 0x80000 | option |
| 20 | 0x100000 | command |
| 21 | 0x200000 | numeric pad |
| 23 | 0x800000 | function |

### 2.4 时间

| 字段 | 类型 | 说明 |
|---|---|---|
| `t` | u64 | 客户端时间（微秒） |
| `h` | u64 | 主机时间（微秒） |

`pong` 必须回显 `t`，并填 `h = 主机单调时钟微秒`。主控端用对称 RTT 估算 `clockOffset`，再算端到端延迟。主机必须使用与视频帧时间戳**同一个单调时钟**。

### 2.5 发现 / 会话

| 字段 | 类型 | 说明 |
|---|---|---|
| `name` | string | 主机名 |
| `host` | string | 主机 IP（客户端用它建视频连接） |
| `udpPort` | u16 | **视频 TCP 端口**（历史命名） |
| `controlPort` | u16 | 控制端口（雷雳升级用） |
| `filePort` | u16 | 文件端口 |
| `audioPort` | u16 | 音频端口 |
| `candidates` | array | `{kind:"thunderbolt"|"lan", iface, host}` |

`hello` 示例：

```json
{
  "type": "hello",
  "name": "Mac mini",
  "host": "192.168.1.2",
  "udpPort": 59101,
  "controlPort": 59100,
  "filePort": 59102,
  "audioPort": 59103,
  "candidates": [
    {"kind": "thunderbolt", "iface": "bridge0", "host": "169.254.10.2"},
    {"kind": "lan", "iface": "en0", "host": "192.168.1.2"}
  ]
}
```

### 2.6 显示 / 流控

| 字段 | 类型 | 说明 |
|---|---|---|
| `pixelWidth` / `pixelHeight` | int | 客户端**整块屏幕**的像素尺寸（不是窗口） |
| `scale` | f64 | 客户端 backingScaleFactor（如 2.0） |
| `displayID` | string | v2 可选，多屏目标显示器 |
| `constantFPS` | bool | 静止时保持推流（主机实现为 1Hz keepalive，不是目标帧率） |
| `streamPaused` | bool | 客户端窗口不可见/最小化，暂停采集编码 |

`clientInfo` 示例：

```json
{"type":"clientInfo","pixelWidth":3024,"pixelHeight":1964,"scale":2.0,"refreshHz":120,"constantFPS":false}
```

`refreshHz` 是可选字段（旧客户端不发）：Windows 被控端用它决定虚拟显示器的刷新率；
缺省时按 `host.json` 的 `vdd.refresh_hz`，再缺省 60。

### 2.7 剪贴板 / 光标

| 字段 | 类型 | 说明 |
|---|---|---|
| `clipboardText` | string | 文本，≤1 MiB |
| `clipboardPNGData` | base64 | PNG，≤2.5 MiB |
| `cursorPNG` | base64 | 光标 PNG，≤256 KiB |
| `cursorWidth` / `cursorHeight` | f64 | 逻辑尺寸（pt） |
| `hotSpotX` / `hotSpotY` | f64 | 热点（pt） |

`clipboard` 双向：发送方把本地剪贴板变化发给对方；接收方应用时要做指纹/序列号防回环，避免 A→B→A 抖动。

`cursorShape` 只在形状变化时发；客户端用本地光标渲染，保证 0ms 跟手，视频里不画光标（`showsCursor=false`）。

### 2.8 遥测（hostStats）

| 字段 | 类型 | 说明 |
|---|---|---|
| `pendingFrames` | int | VT 内部排队帧数 |
| `inFlightFrames` | int | 已提交未回调帧数 |
| `backpressureDrops` | int64 | 提交侧累计丢帧 |
| `captureFPS` | f64 | 实际出帧率 |
| `hostCPUPercent` | f64 | 进程 CPU%（单核 100%） |
| `hostMemoryMB` | f64 | 物理内存足迹 MiB |

旧客户端缺字段时保留上次值；Windows Host v1 可以完全不发。

## 3. 心跳与超时

- 主控端每 `0.5s` 发 `ping {t}`。
- 被控端回 `pong {t, h}`。
- 主控端 6s 无任何控制消息则判定断线。
- Host 不需要主动 ping，但应尽快回 pong；回包延迟会影响时钟偏移估计。

## 4. JSON 兼容规则

- Swift `JSONEncoder` 对 `Data` 默认 base64；Rust 侧必须用同样的标准 base64（带 padding）。
- 可选字段为 nil 时 Swift 省略该键；Rust 的 `skip_serializing_none` 等价。接收方必须同时接受“缺失”和 `null`。
- JSON 对象键顺序无意义。
- u64 时间戳以 JSON number 传输；微秒级 uptime 远小于 2^53，安全。
- 未知字段忽略，未知 type 忽略。
