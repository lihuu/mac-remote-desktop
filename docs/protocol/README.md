# Mac Remote Desktop 线协议

这份目录是协议的**规范 + 可执行测试向量**。目标不是把 Swift 代码翻译成文档，而是让第三方（当前是 `windows-host/`）不读 Swift 源码也能实现一个兼容端。

- Swift 参考实现：`RemoteDesktop/WireProtocol.swift`、`SecurityAuth.swift`、`FileTransfer.swift`、`AudioStream.swift`
- Rust 实现：`windows-host/crates/mrd-proto`
- 跨语言向量：`docs/protocol/vectors/auth_vectors.json`（由 Swift/CryptoKit 生成）

## 1. 通道

| 通道 | 默认端口 | 传输 | 用途 |
|---|---:|---|---|
| 控制 | 59100 | TCP | JSON 消息：认证、键鼠、心跳、剪贴板、光标形状、遥测 |
| 视频 | 59101 | TCP | 28B 包头 + 整帧 HEVC / ProRes |
| 文件 | 59102 | TCP | 5B 包头 + JSON/分块 |
| 音频 | 59103 | TCP | 28B 包头 + 裸 PCM |

- Bonjour 服务类型：`_macrd._tcp`，只广播控制端口。
- `hello` 消息再告知视频/文件/音频端口。字段名 `udpPort` 是历史遗留，**实际是视频 TCP 端口**。
- 端口占用时先试 `+10`（59110/59111/59112/59113），再退到临时端口。

## 2. 连接生命周期

```
Client                                   Host
  | -- TCP connect :59100 ---------------> |
  | -- authInit --------------------------->|   明文
  | <------------------------- authChallenge|   明文
  | -- authProof -------------------------->|   明文
  |    (可选) -- authPinSubmit ------------>|
  | <--------------------------- authResult|   明文，含 32B sessionToken
  | == 切换控制通道 AES-GCM ==>
  | <------------------------------ hello  |   密文
  | -- clientInfo / ping ------------------>|
  | -- TCP connect :video, 36B preamble -->|
  | <----------- PacketHeader + HEVC frames|
  | -- TCP connect :audio, 36B preamble -->|   可选
  | -- TCP connect :file,  36B preamble -->|   可选（按次建连）
```

- 控制通道认证完成后，视频/音频/文件连接都必须先发 **36 字节 `MRDA` + 32 字节 sessionToken**。
- 主控端每 0.5s 发 `ping`；被控端回 `pong`（`t` 原样回显，`h` 为被控端微秒时间）。6s 无响应主控端断开。
- 主控端收到 `hello` 后才建视频连接；`hello` 缺失 `host`/`udpPort` 时不会建连。

## 3. 分帧与加密

### 控制通道

```
[4B 大端长度][payload]
```

- 明文 payload = JSON UTF-8。
- 加密 payload = `[8B 大端 counter][ciphertext][16B tag]`，AAD 为空。
- 长度上限 16 MiB；长度 0 视为协议错误。

### 视频/音频

```
[28B PacketHeader][payload]
```

- 加密 payload = `[8B 大端 counter][ciphertext][16B tag]`。
- AAD = 28 字节包头本身（加密后的 `totalLength` 包含 24 字节开销）。
- 包头 `type` 区分 config / media。

### 文件

```
[1B type][4B 大端长度][payload]
```

- 加密 payload = `[8B counter][ciphertext][16B tag]`。
- AAD = 1 字节 `type`（不是 5 字节头）。
- 长度上限 16 MiB；分块建议 1 MiB。

## 4. 版本与兼容

- 当前 Swift 客户端是**隐式 v1**：没有版本字段，但 `ControlMessage` 是扁平可选字段，未知字段由 `JSONDecoder` 忽略。
- v2 新增的可选字段（旧端不发送、新端可选读取）：
  - `protocolVersion: u32`
  - `platform: "macos" | "windows"`
  - `caps: [String]`
  - `hidUsage: u16`（USB HID Keyboard/Keypad page 0x07）
  - `modifiers: u32`（shift=1, ctrl=2, alt=4, meta=8, caps=16, fn=32）
  - `displayID: String`
- **实现要求**：
  - 接收方必须忽略未知字段、未知消息类型。
  - 新增字段必须是可选的；不要改已有字段的类型/含义。
  - 删除/重命名字段属于破坏性变更，必须提升 `protocolVersion` 并双写过渡。

## 5. 测试向量

`vectors/auth_vectors.json` 由 Swift/CryptoKit 参考实现生成，覆盖：

- Ed25519 身份公钥/签名
- X25519 共享密钥
- 认证 transcript 的精确字节
- SAS、session key、各通道 HKDF 密钥
- AES-GCM 的 counter/nonce/AAD/密文
- 28 字节视频包头

重新生成（macOS，仓库根目录）：

```bash
swift docs/protocol/vectors/generate_vectors.swift > docs/protocol/vectors/auth_vectors.json
```

Rust 验证：

```bash
cd windows-host
cargo test -p mrd-proto
```

`tests/swift_vectors.rs` 会逐字节比对上述向量；任何一边改了密码学细节都会立刻失败。

## 6. 目录

| 文件 | 内容 |
|---|---|
| `auth.md` | 认证握手、密码学原语、SAS、通道密钥 |
| `control.md` | 控制消息字段表、方向、心跳 |
| `video.md` | 视频包头、HEVC/ProRes 配置、frameID/IDR 规则 |
| `audio.md` | 音频包头、PCM 格式、抖动缓冲 |
| `file.md` | 文件包类型、JSON 头、路径安全 |
| `vectors/` | Swift 生成的固定向量与生成脚本 |
