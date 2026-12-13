# 视频通道

传输：TCP（不是 UDP）。`udpPort` 是历史命名，实际就是视频 TCP 端口。

```
TCP connect
  -> [36B StreamAuthPreamble: "MRDA" + 32B sessionToken]
  -> 重复：
       [28B PacketHeader][payload]
```

一帧一条消息，`fragIndex=0`、`fragCount=1`。没有分片/重组逻辑。

## 1. 28 字节包头

| 偏移 | 长度 | 字段 | 说明 |
|---:|---:|---|---|
| 0 | 4 | `magic` | `0x4D524431` = `"MRD1"` |
| 4 | 1 | `type` | 0 = config，1 = video |
| 5 | 1 | `flags` | 见下 |
| 6 | 2 | `fragIndex` | 保留，恒 0 |
| 8 | 2 | `fragCount` | 保留，恒 1 |
| 10 | 4 | `frameID` | 每帧递增（按对端独立计数） |
| 14 | 8 | `timestamp` | 主机单调时钟微秒 |
| 22 | 4 | `totalLength` | payload 字节数；加密时含 24B 开销 |
| 26 | 2 | `encodeMicros` | 编码耗时微秒，饱和到 65535 |

全部大端。

flags：

| bit | 值 | 含义 |
|---|---:|---|
| 0 | 1 | 关键帧（IDR） |
| 1 | 2 | ProRes |
| 2 | 4 | payload 已 AES-GCM 加密 |
| 3 | 8 | 广色域 P3（**只在 config 包有意义**） |

加密时：

```
payload = [8B counter][ciphertext][16B tag]
AAD     = 28 字节包头本身
```

## 2. config 包

### HEVC

`type=0`，payload：

```
[4B 大端 NAL 长度][NAL bytes]...
```

通常依次是 **VPS(32) / SPS(33) / PPS(34)**，必须是**裸 NAL**（不带 `00 00 01` start code，也不带长度前缀）。

主控端用这些参数集调用 `CMVideoFormatDescriptionCreateFromHEVCParameterSets(..., nalUnitHeaderLength: 4)`，因此**视频帧 payload 里的每个 NAL 必须是 4 字节大端长度前缀**，不是 Annex B。

### ProRes

`type=0`，payload 8 或 12 字节：

| 偏移 | 长度 | 字段 |
|---:|---:|---|
| 0 | 4 | width（u32 BE） |
| 4 | 4 | height（u32 BE） |
| 8 | 4 | codec fourCC（可选；缺省 422 Proxy） |

Windows Host v1 不做 ProRes。

## 3. 发送规则（必须遵守）

1. **frameID 单调递增**，按每个视频对端独立计数；不要跳号。
2. config 包与它保护的 IDR **使用同一个 frameID**；一帧只递增一次。
3. 主控端只接受 `frameID == last + 1` 的非关键帧；任何断链、格式重建、背压丢帧后都必须：
   - 置 `awaitingKeyframe`
   - 发 `keyframe` 请求
   - 等到下一个 IDR 才恢复
4. 新主控端接入时，立即补发**缓存的最近 IDR + config**，否则静止画面要等下一次变化。
5. 背压时丢弃后续 P 帧并请求新 IDR；**不要发一个 frameID 有缺口但又不是关键帧的帧**。
6. `timestamp` 使用主机单调时钟微秒；主控端只用它算延迟，**PTS 必须用主控端本地 host clock**，不能用主机 uptime。
7. `encodeMicros` 是编码耗时，主控端用它把端到端拆成编码/网络两段；超出 u16 饱和。
8. 每个 config 包的参数集字节应保持稳定；如果每次 IDR 的 SPS 有细微差异，主控端会误判格式变化并 flush，表现为周期性卡顿。建议缓存首次 VPS/SPS/PPS，后续复用同一份字节。

## 4. 编码要求（Windows Host）

- **HEVC Main 4:2:0 8-bit** 为基线；NVIDIA/Intel 可上 **Main444 4:4:4**（代码/文字档），AMD 回退 4:2:0。
- **禁用 B 帧**，`AllowFrameReordering=false` 的等价设置；解码顺序必须等于显示顺序。
- GOP 建议 3 秒（60fps → 180 帧），收到 `keyframe` 立即强制 IDR。
- 色彩：BT.709、limited range；v1 不开 P3/HDR，`wideGamutFlag` 不置位。
- Media Foundation / NVENC / FFmpeg 输出通常是 **Annex B**（start code）。发送前必须：
  1. 按 start code 切 NAL；
  2. 每个 NAL 改写成 4 字节大端长度；
  3. 抽出 VPS/SPS/PPS 作为 config；
  4. 建议把帧内重复的 VPS/SPS/PPS 剥掉，只靠 config。
- 单帧 payload 上限：主控端按 32 MiB 校验；4K HEVC 正常远小于此。

## 5. 主控端行为（兼容参考）

- 收到 config：按参数集 + `wideGamut` 位重建 `CMVideoFormatDescription`；内容签名相同则跳过，避免误 flush。
- 收到关键帧：无条件接受。
- 收到非关键帧：要求 `frameID == last + 1` 且不在 `awaitingKeyframe`；否则丢弃并请求 IDR。
- PTS：`CMClockGetHostTimeClock()`，不要用包头 `timestamp` 当 PTS。
- 每个刷新周期最多呈现一帧；`fps = min(入队, displayHz)`。

## 6. 示例

```
magic      4d 52 44 31
type       01
flags      01                     // keyframe
fragIndex  00 00
fragCount  00 01
frameID    00 00 00 2a
timestamp  00 00 00 00 49 96 02 d2
length     00 00 10 00
encode     3e 1c
```

对应 `vectors/auth_vectors.json` 的 `packet_header.hex`。
