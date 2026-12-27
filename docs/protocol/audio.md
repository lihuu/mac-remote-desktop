# 音频通道

传输：TCP，独立端口（默认 59103），避免被视频大帧队头阻塞。

```
TCP connect
  -> [36B "MRDA" + 32B sessionToken]
  -> 重复：
       [28B AudioPacketHeader][payload]
```

## 1. 28 字节包头（"MRA1"）

| 偏移 | 长度 | 字段 | 说明 |
|---:|---:|---|---|
| 0 | 4 | `magic` | `0x4D524131` = `"MRA1"` |
| 4 | 1 | `type` | 0 = config，1 = audio |
| 5 | 1 | `flags` | bit2 = AES-GCM 加密 |
| 6 | 2 | `reserved` | 0 |
| 8 | 4 | `frameID` | 递增 |
| 12 | 8 | `timestamp` | 主机单调时钟微秒 |
| 20 | 4 | `totalLength` | payload 字节数；加密时含 24B |
| 24 | 4 | `sampleCount` | 本包音频帧数；config 为 0 |

全部大端。加密时 payload = `[8B counter][ciphertext][16B tag]`，AAD = 28 字节包头。

## 2. config：36 字节 AudioFormatSpec

直接沿用 CoreAudio ASBD 的数值：

| 偏移 | 长度 | 字段 | 类型 |
|---:|---:|---|---|
| 0 | 8 | sampleRate | f64 的 BE bit pattern |
| 8 | 4 | formatID | u32 BE |
| 12 | 4 | formatFlags | u32 BE |
| 16 | 4 | bytesPerPacket | u32 BE |
| 20 | 4 | framesPerPacket | u32 BE |
| 24 | 4 | bytesPerFrame | u32 BE |
| 28 | 4 | channelsPerFrame | u32 BE |
| 32 | 4 | bitsPerChannel | u32 BE |

线性 PCM 常量：

- `formatID = 0x6C70636D`（`'lpcm'`）
- flags：
  - float：`1<<0`
  - big endian：`1<<1`
  - signed integer：`1<<2`
  - packed：`1<<3`
  - aligned high：`1<<4`
  - non-interleaved：`1<<5`

### 推荐格式（Windows WASAPI loopback）

48 kHz / 2ch / float32 / interleaved / little-endian：

| 字段 | 值 |
|---|---|
| sampleRate | 48000.0 |
| formatID | `0x6C70636D` |
| formatFlags | `0x9`（float \| packed） |
| bytesPerPacket | 8 |
| framesPerPacket | 1 |
| bytesPerFrame | 8 |
| channelsPerFrame | 2 |
| bitsPerChannel | 32 |

主控端校验：`formatID == 'lpcm'`、8k ≤ rate ≤ 384k、1…16 声道、`framesPerPacket == 1`、`bytesPerPacket == bytesPerFrame`、bits 1…64。

## 3. audio 包

- `type=1`，payload = 原始 PCM 平面字节。
- 交错格式：1 个平面；非交错：每声道 1 个平面，按声道顺序拼接。
- `sampleCount` = 本包帧数；`totalLength` 应等于：
  `sampleCount × bytesPerFrame × planeCount`。
- 建议 20ms 一包（48kHz → 960 帧）。
- `frameID` 每包递增；`timestamp` 与视频共用主机单调时钟。

## 4. 接收端抖动缓冲（主控端）

- 起始/欠载后攒满 **20ms** 再播放。
- 积压超过 **60ms** 时跳过最旧帧，把水位拉回 20ms，防止晶振频偏/突发拥塞导致越积越多。
- 主控端用 `AVAudioEngine` + `AVAudioSourceNode` 实时拉流；音频与视频不共享队列。

## 5. 发送端要求（Windows Host）

1. 第一包 audio 之前先发 config。
2. 用 WASAPI loopback 抓默认渲染设备，重采样到 48kHz/2ch/f32。
3. 按 20ms 节奏发送；设备切换/静音时重建或发静音，不要停住连接。
4. 编码/加密都在音频线程；不要和视频共用发送队列。
5. `totalLength` 是负载长度；加密后加 24B，包头 `flags` 置 bit2。

## 6. 兼容性

- 当前 Swift 客户端只接受 `'lpcm'`；不要发 AAC/Opus。
- 音频通道可选：`hello.audioPort` 缺失时主控端不建连。
- 视频/音频/文件都用同一个 sessionToken，但通道密钥 label 不同（`AUDIO`）。
