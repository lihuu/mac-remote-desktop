# 跨网（WAN / Tailscale）推流：现状盘点、TailRemote 对照与分阶段方案

- 日期：2026-12-24
- 范围：本文只做分析与方案设计，不改代码。基线为仓库 `main` 分支 `ea47923`（工作区另有未跟踪的 `windows-host/`、`docs/protocol/`、`.gitleaks.toml`，与本文无关）。
- 证据标记：
  - **【代码事实】** 直接读自本仓库源码，附 `文件:行号`。
  - **【设计参考】** 读自 TailRemote 克隆（`github.com/LewisOrton/tailremote`，commit `f35f252`，2026-12-24 `--depth 1` 克隆到 `/tmp` 只读），行号对应此 commit。
  - **【推断】** 由代码机制和数值计算推出，尚未在目标网络实测。
  - **【待实测】** 必须用实机/网络模拟验证后才能定参数或写进验收标准。
- 许可与边界：本仓库是 MIT；TailRemote 是 **AGPL-3.0**。本文只把它当**设计参考**，描述的是公开的 WebRTC/QUIC/GCC 类机制，**不复制其任何 C/Swift 代码**，后续实现也不要逐行翻译它的源码。下面的 TailRemote 内容均为行为与参数描述，不含代码摘录。

---

## 0. 结论摘要（先结论）

1. **现在这套不能在跨网稳定工作的根因不是“少了 FEC”，而是四件事叠加**：
   - **传输层**：视频、音频走整帧 TCP，丢了任意一个字节都要等 TCP 重传 + 队头阻塞；`noDelay` 只关 Nagle，不解决发送缓冲和瓶颈排队。见 `RemoteDesktop/HostSession.swift:2331-2470`、`RemoteDesktop/ClientSession.swift:1539-1666`。
   - **速率层**：码率在建编码器时按「像素率 × bpp」一次性算死并夹在 `25–320 Mbps`，运行期没有任何反馈回路，码率不会降、帧率不会降。默认档位（native + hevc444）4K60 约 **109.5 Mbps**。见 `RemoteDesktop/CaptureEncoder.swift:710-717`、`RemoteDesktop/App.swift:547-564,633-735`。
   - **背压层**：现有的 `maxInFlightFrames = 2`（`CaptureEncoder.swift:212-221,904-944`）和每对端 `inflightFrames >= 2`（`HostSession.swift:1035-1070`）依赖的是**本机发送完成回调**（`TCP .contentProcessed`），不是对端 ACK，更不是 WAN 队列深度。跨网瓶颈在中间，回调照样很快完成，丢帧保护不会触发，延迟会在内核/网络队列里越积越大。
   - **恢复与丢弃层**：没有丢包反馈（TWCC/NACK）、没有重传/FEC、没有基于帧年龄的整帧丢弃、没有 pacer；一旦断链就等 3 秒 GOP 的下一个 IDR 或客户端发 `keyframe` 请求（限频 0.2s）。HEVC 参考链断了以后迟到帧只能全部丢弃。见 `RemoteDesktop/CaptureEncoder.swift:756-780`、`RemoteDesktop/ClientSession.swift:809-820,1829-1872`。
2. **默认配置跨网不可用的直接原因**：默认分辨率 `native`（4K）+ 默认编码 `hevc444`（`App.swift:891-892`、`CodecPreset.saved` 在 `App.swift:728-730`），算出来约 109.5 Mbps；而且 `Config.minBitrate = 25_000_000` 是硬地板，连 1080p30/1440p30 这种按公式只需 12.4/22.1 Mbps 的档位都会被顶到 25 Mbps。4:4:4 和 ProRes 更不能跨网（见 §3 表格）。
3. **推荐的落地路线**：
   - **保留 Tailscale/WireGuard 做 NAT 穿透与链路加密**，不抄 TailRemote 的 ICE/STUN/DTLS/SRTP 整套（TailRemote 面向浏览器接收端，需要 SDP/DTLS/SRTP；我们两端都是自己的 Swift App，可以大幅简化）。
   - **先做 Phase 0–1（不换传输也能拿到的收益）**：补齐观测指标 + WAN 档位（1080p/1440p、4:2:0 HEVC、码率改为显式覆盖、最小值按模式区分）+ 运行期直接改 `AverageBitRate` / `DataRateLimits` / `ExpectedFrameRate` + 客户端粗粒度反馈驱动降码率 + 识别 Tailscale 网卡地址。
   - **再做 Phase 2–3（自研 UDP 视频通道 + 反馈闭环）**：UDP 分片重装 + pacer + 帧截止期（deadline）整帧丢弃 + 接收端反馈（ack/丢包/OWD）+ 发送端带宽估计 → 驱动 VideoToolbox 码率/帧率 + NACK/RTX + 关键帧请求；AES-GCM 改为**按包**加密（现有 `SessionAESGCMCipher` 是严格递增 nonce、严格顺序 `open`，不能直接用于会乱序/丢包的 UDP，见 `RemoteDesktop/SecurityAuth.swift:149-247`）。
   - **QUIC 不作为首选**：`Network.framework` 的 QUIC 拿不到可驱动 VideoToolbox 的带宽估计、逐包反馈与 pacer 控制，流内丢包仍是队头阻塞，QUIC datagram 也不提供帧级 deadline 丢弃；自研 UDP 在两端自有的前提下代码量可控、控制力完整（§4.8 有取舍表）。
   - **FEC 放 Phase 4**：有 NACK/RTX 后，FEC 只用于高丢包/高 RTT 组合；一上来就做 FEC 收益不如先做反馈与 pacing。
4. **WAN 档位建议（建议值，全部【待实测】校准）**：HEVC Main 4:2:0，1080p/1440p，30/60fps，码率阶梯 **4 / 8 / 12 / 16 Mbps**，起始 4 Mbps 起跳、上限用户可选（默认 1080p30=8、1080p60=12、1440p60=16 Mbps）；编码侧 `DataRateLimits` 突发系数从现在的 4× 降到 1.5–2×；GOP 从 3s 放宽到 2–5s（先用 2–3s，长 GOP 待实测）。详见 §4.9。
5. **验收数字现在不能拍脑袋**：TailRemote README 里的 1440p120 p99 11.7ms / 4K60 p99 23.9ms / 3% 丢包 38–41fps 是**项目自述的厂商自测**，环境不同不可直接引用。我们能直接复用的是现有统计（`ClientSession.swift:2218-2325` 已有端到端 p50/p95/p99、编码、网络、Mbps、主机队列遥测），再补 RTT、丢包、目标码率、队列年龄、IDR 计数，然后按 §4.10 的损伤矩阵实测后定稿。

---

## 1. 现状盘点（代码事实）

### 1.1 采集与 HEVC 编码（`RemoteDesktop/CaptureEncoder.swift`）

**采集侧（SCStream）** `CaptureEncoder.swift:526-553`：

- 按 `filter.pointPixelScale` 把点换算为像素，再按 `CaptureProfile.maxWidth` 等比裁宽、宽高取偶（`CaptureEncoder.swift:161-180` 附近的解析逻辑；`App.swift:633-664`）。
- `minimumFrameInterval = 100 / (fps * 100)`，即**恰好 1/fps**，没有留采集余量（`CaptureEncoder.swift:535`）。
- `queueDepth = 4`（`CaptureEncoder.swift:536`）。
- `showsCursor = false`，光标形状单独同步（`CaptureEncoder.swift:526-553` 内）。
- 像素格式：`hevcHigh` 用 `420f` FullRange；`hevc444` / ProRes 用 `BGRA`（`CaptureEncoder.swift:526-553` 内分支）。
- `constantFPS`（“静止时保持推流”）用 keepalive 定时器每 `950ms` 补发一帧（`CaptureEncoder.swift:282,555-590`）。这是刻意不按目标刷新率补，避免白烧编码预算。

**VideoToolbox 会话构造** `CaptureEncoder.swift:673-792`：

| 参数 | 现值 | 位置 |
|---|---|---|
| 编码器选择 | 仅 `kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder` | `CaptureEncoder.swift:681-683` |
| `kVTCompressionPropertyKey_RealTime` | `true` | `CaptureEncoder.swift:756-780` |
| `AllowFrameReordering` | `false` | 同上 |
| `ExpectedFrameRate` | `resolvedTargetFPS` | 同上 |
| 色彩标签 | `require`（`ColorPrimaries`/`TransferFunction`/`YCbCrMatrix`） | 同上 |
| `ProfileLevel` | HEVC `HEVC_Main_AutoLevel` / `HEVC_Main444_AutoLevel` | 同上 |
| `MaxKeyFrameInterval` | `fps * keyInterval`（HEVC 3s、ProRes 1s） | 同上；`App.swift:721-726` |
| `MaxKeyFrameIntervalDuration` | `keyInterval`（秒） | 同上 |
| `AverageBitRate` | 见下公式 | 同上 |
| `DataRateLimits` | `[bytes, 0.5s]`，其中 `bytes = 4 × bitrateBytesPerSec`（即 **4× 短时突发**） | `CaptureEncoder.swift:196-221,756-780` |
| `PrioritizeEncodingSpeedOverQuality` | `true` | `CaptureEncoder.swift:756-780` |
| `EnableLowLatencyRateControl` | **刻意不设** | 见下 |
| `MaxFrameDelayCount` | **未设置** | 全文件无此 key |
| 运行期改码率 | **无**；改档位/参数只能重建会话（`reconfigure`） | `CaptureEncoder.swift:441-524` |

**刻意不设 `EnableLowLatencyRateControl` 的原因**（`CaptureEncoder.swift:679-680` 注释，属代码内记录的实测）：设了之后 VideoToolbox 会把编码器路由到更慢的 `hevc.rtvc`，4K 约 18.5ms/帧，而当前走的 `ave.hevc` 约 14.5ms/帧。注意这是**代码注释里的本机测量记录**，不是本轮重新测的；Phase 4 可以在 WAN 低码率下重新对照一次（TailRemote 也只对 H.264 开低延迟码率控制，HEVC 回退普通硬编，见 §2）。

**码率公式**（`CaptureEncoder.swift:710-717`）：

```
targetBitrate = clamp(pixelRate × codec.bitsPerPixel, Config.minBitrate, Config.maxBitrate)
pixelRate     = width × height × fps
Config.minBitrate = 25_000_000（25 Mbps）
Config.maxBitrate = 320_000_000（320 Mbps）
```

各档位按公式算出的码率（**【推断】纯计算，未实测实际编码输出；输入为 `CodecPreset.bitsPerPixel`：hevcHigh=0.20、hevc444=0.22、proResProxy=0.60、proRes4444=2.20，`App.swift:712-719`**）：

| 档位 | 分辨率@fps | 编码 | 公式原值 | 夹紧后目标码率 |
|---|---|---:|---:|---:|
| 4K60 | 3840×2160@60 | hevcHigh | 99.5 Mbps | 99.5 Mbps |
| 4K60 | 3840×2160@60 | hevc444 | 109.5 Mbps | **109.5 Mbps**（默认组合） |
| 5K60 | 5120×2880@60 | hevc444 | 194.6 Mbps | 194.6 Mbps |
| 1440p60 | 2560×1440@60 | hevcHigh | 44.2 Mbps | 44.2 Mbps |
| 1440p60 | 2560×1440@60 | hevc444 | 48.7 Mbps | 48.7 Mbps |
| 1080p60 | 1920×1080@60 | hevcHigh | 24.9 Mbps | **25.0 Mbps**（地板抬高） |
| 1080p60 | 1920×1080@60 | hevc444 | 27.4 Mbps | 27.4 Mbps |
| 1440p30 | 2560×1440@30 | hevcHigh | 22.1 Mbps | **25.0 Mbps**（地板抬高） |
| 1080p30 | 1920×1080@30 | hevcHigh | 12.4 Mbps | **25.0 Mbps**（地板抬高） |
| 4K60 | 3840×2160@60 | proResProxy | 298.6 Mbps | 298.6 Mbps |
| 1080p60 | 1920×1080@60 | proResProxy | 74.6 Mbps | 74.6 Mbps |
| 4K60 | 3840×2160@60 | proRes4444 | 1094.9 Mbps | 320 Mbps（封顶）+ 强制雷雳网桥 |

结论：**固定码率、无自适应**。运行期没有任何路径改 `AverageBitRate`、`DataRateLimits`、`ExpectedFrameRate` 或 `MaxKeyFrameInterval`；切换档位只能整条管线重启（`CaptureEncoder.swift:441-524`，`HostSession.switchCodec/switchProfile`）。

**提交侧背压丢帧**（`CaptureEncoder.swift:212-221,904-981`）：

- `maxInFlightFrames = 2`，`tryAcquireEncodeSlot()` 在提交 VideoToolbox 前检查；已有 2 帧在编码中时**直接丢弃刚采集到的帧**，不提交 VT。
- 因为是丢在编码前，HEVC 参考链仍然连续，**不需要请求 IDR**（`CaptureEncoder.swift:904-944`）。
- 另有一个 1 秒看门狗处理“编码回调一直不来”的卡死场景（`CaptureEncoder.swift:904-981` 内）。
- 遥测：`pendingFrames` / `inFlightFrames` / `backpressureDrops` / `captureFPS` 经 0.5s 一次的 `hostStats` 发给主控端（`HostSession.swift:700-749`，`App.swift:739-777`）。

**关键帧行为**：

- 编码器默认 3s 一个 IDR（`MaxKeyFrameInterval = fps*3`、`Duration = 3s`）。
- `requestKeyframe()` 只置一个标志，下一帧采集时用 `ForceKeyFrame` 生效（`CaptureEncoder.swift:642-647,946-981`）——静态画面要靠下一帧或 keepalive 才出 IDR。
- 每个 IDR 都带 VPS/SPS/PPS 参数集（`CaptureEncoder.swift:1040-1046,1060-1064`），并缓存最近一个 IDR（`lastKeyframe`）；新主控端接入时由 `sendCachedKeyframe` 定向补发，同时请求新 IDR（`HostSession.swift:934-985`）。

### 1.2 TCP 传输（`HostSession.swift` / `ClientSession.swift` / `WireProtocol.swift`）

**四条独立 TCP 连接 + Bonjour**（`App.swift:547-553`、`HostSession.swift:1248-1282`、`HostSession.swift:1649-1671`）：

- 控制 `59100`、视频 `59101`、文件 `59102`、音频 `59103`；占用时先 `+10` 再临时端口。Bonjour `_macrd._tcp` 只广播控制端口，其余端口在 `hello` 里告知。
- `noDelay = true` 用于控制、视频、音频；文件通道 `noDelay = false`（`HostSession.swift:1248-1282`）。
- `enableKeepalive = true`，`connectionTimeout = 5s`（`HostSession.swift:1248-1282`）；主控端视频连接 5.5s 超时（`ClientSession.swift:1127-1192`）。
- 视频通道在 `hello` 之后按需建连，并用 36 字节 `StreamAuthPreamble`（`"MRDA"` + 32B token）鉴权（`WireProtocol.swift:155-175`、`HostSession.swift:2030-2110`）。
- `candidates` 只枚举 `bridge*` / `en*` 的 IPv4（`WireProtocol.swift:207-252`），**不含 Tailscale 的 `utun*` 地址**，跨网只能靠手动填 `100.x.y.z` 直连。
- `ControlMessage.udpPort` 是历史命名，实际装的是 TCP 视频端口（`WireProtocol.swift:62`、`HostSession.swift:1649-1671`），不要被名字误导。

**视频帧格式**（`WireProtocol.swift:302-374`、`HostSession.swift:2331-2470`）：

```
[28B PacketHeader][整帧 HEVC/ProRes payload]
```

`PacketHeader` 字段（`WireProtocol.swift:302-374`）：

| 偏移 | 大小 | 含义 |
|---:|---:|---|
| 0 | 4B | magic `"MRD1"` |
| 4 | 1B | type：0=config（参数集）/ 1=video |
| 5 | 1B | flags：bit0 关键帧 / bit1 ProRes / bit2 加密 / bit3 广色域 |
| 6 | 2B | fragIndex（TCP 路径下无分片语义，恒 0） |
| 8 | 2B | fragCount（同上，恒 1） |
| 10 | 4B | frameID |
| 14 | 8B | timestamp（被控端 host uptime，微秒） |
| 22 | 4B | totalLength（payload 字节数） |
| 26 | 2B | encodeMicros（编码耗时） |

- 发送在专用 `videoQueue` 串行；每帧一次 `batch` 把 config/video 头部+payload 交给 TCP（`HostSession.swift:2331-2470`）。
- 每对端维护 `frameID` / `inflightFrames` / `awaitingKeyframe`：`inflightFrames >= 2` 时丢弃新的已编码 P 帧并 `dropAndRequestKeyframe`；`inflightFrames` 在发送完成回调（`.contentProcessed`）里减（`HostSession.swift:1035-1070,2449-2466`）。**`.contentProcessed` 只表示本机 TCP 栈接收了这批数据**，不代表对端收到，也不代表瓶颈链路没有积压。
- 大帧/积压：视频 TCP 连接没设显式的 `SO_SNDBUF` 控制，内核发送缓冲 + TCP 拥塞窗口 + 对端接收窗口共同决定排队；应用层只看到“发送完成”。

**音频**（`AudioStream.swift:5-12`、`HostSession.swift:2236-2326`）：

- SCK 采集到的**裸 PCM**（48kHz 立体声，位深由 SCK ASBD 决定）走独立 TCP，28 字节 `"MRA1"` 包头；`inflightPackets >= 8` 时丢新包。
- 独立连接意味着音频不会和视频互相队头阻塞，但 PCM 本身占带宽（**【待实测】** 实测 ASBD 位深后确认，若为 32-bit float 约 3.07 Mbps，16-bit 约 1.54 Mbps）——在 4–8 Mbps 的 WAN 档位里这不是小数。

**AES-GCM 传输加密（可选，默认关）**（`SecurityAuth.swift:123-247,756-780`、`HostSession.swift:2393-2421`、`ClientSession.swift:1590-1624`）：

- 默认 `encryptTransport = false`（`SecurityAuth.swift:756-780`）；UI 开关“任一端开启即生效”（`App.swift:443-451`）。
- 从会话密钥 HKDF 派生**每通道独立密钥**（`deriveChannelKey`，`SecurityAuth.swift:138-146`）。
- 帧级加密：`[8B counter 大端][ciphertext][16B tag]`，AAD 为头部；`open` 要求 `counter >= expectedRecvCounter`，成功后才把 `expectedRecvCounter = counter + 1`（`SecurityAuth.swift:149-247`）。
- **这套是严格按序的**：重复、乱序、丢包后的下一个包都会被拒。TCP 满足按序，UDP 不满足——UDP 方案不能直接复用它，见 §4.7。

### 1.3 客户端解码与渲染（`ClientSession.swift` / `VideoRenderer.swift`）

- **没有显式 `VTDecompressionSession`**：backing layer 直接是 `AVSampleBufferDisplayLayer`（`VideoRenderer.swift:489-505`），由 `AVSampleBufferDisplayLayer`/FigImageQueue 硬解上屏。
- 参数集签名变化时才重建 `CMVideoFormatDescription`（`VideoRenderer.swift:19-65`、`ClientSession.swift:1786-1827`）；参数集变化会 flush 并置 `awaitingKeyframe`。
- `VideoSampleFactory.makeSampleBuffer` 给每帧挂 `kCMSampleAttachmentKey_DisplayImmediately = true`（忽略 PTS 等时钟），非关键帧标 `NotSync`（`VideoRenderer.swift:90-131`）。
- **PTS 用主控端本地 host clock**（`CMClockGetHostTimeClock()`），单调递增，不能用被控端 uptime（`ClientSession.swift:1874-1928`）。这是刻意保留的设计。
- **帧连续性**：关键帧总收；非关键帧必须 `!awaitingKeyframe && !hadDropBefore && frameID == last + 1`，否则丢帧并置 `awaitingKeyframe`（`ClientSession.swift:1829-1872`）。断链、解码器 flush、渲染层拒收（`needsFlush`/非 ready）、主线程 attach 后，都会通过 `requestKeyframeOnQueue` 请求 IDR，普通请求限频 0.2s，force 例外（`ClientSession.swift:809-820,1841-1872,1874-1968`）。
- **延迟指标**：端到端 = `本机时间 + clockOffset - 帧时间戳`，再拆成编码耗时（包头 `encodeMicros`）与网络耗时（`ClientSession.swift:1899-1910,226-245`）；1 秒窗口用 256 样本 `RollingPercentiles` 算 p50/p95/p99，每 5 秒写日志（`ClientSession.swift:22-63,2218-2325`）。
- `clockOffset` 来自控制通道 0.5s 一次的 ping/pong（`ClientSession.swift:902-909,2204-2325`）；RTT 目前只用于算 offset，**没有进入统计与拥塞控制**。
- **没有帧年龄超时丢弃**：只要帧最终到达且 `frameID` 连续，即使已经晚了 1 秒，也会被 `DisplayImmediately` 直接上屏（增加延迟但画面不黑）。发送端的“丢帧”只看编码 `inFlight` 和 TCP 完成回调，不看帧在队列里等了多久。

### 1.4 现状能力一览

| 能力 | 现状 | 证据 |
|---|---|---|
| 编码器实时模式 / 无 B 帧 | 有 | `CaptureEncoder.swift:756-780` |
| 提交侧背压丢帧（2 帧在途） | 有（只看本地编码在途） | `CaptureEncoder.swift:212-221,904-944` |
| 发送侧按对端在途丢 P 帧 | 有（只看本机 TCP 完成回调） | `HostSession.swift:1035-1070,2449-2466` |
| 运行期调码率 / 帧率 | **无** | `CaptureEncoder.swift:441-524`（只能重建） |
| 带宽估计 / 拥塞控制反馈 | **无** | 全仓无 TWCC/GCC 类实现；ping/pong 只算 offset（`ClientSession.swift:902-909`） |
| NACK / FEC / 重传 | **无**（TCP 重传但有队头阻塞） | `HostSession.swift:2331-2470` |
| pacer | **无**（靠内核 TCP 排队） | 同上 |
| 基于帧年龄的整帧丢弃 | **无** | `ClientSession.swift:1829-1872,1874-1968` |
| 关键帧请求 | 有（控制通道 JSON，限频 0.2s） | `ClientSession.swift:809-820`、`HostSession.swift:188-217` |
| 观测：e2e/编码/网络 p50/p95/p99、Mbps、主机队列 | 有（1s 窗口 / 5s 日志） | `ClientSession.swift:2218-2325` |
| 观测：RTT、丢包率、目标码率、队列年龄、IDR 次数 | **无** | — |
| Tailscale 网卡地址识别 | **无**（只枚举 `bridge*`/`en*`） | `WireProtocol.swift:207-252` |
| 传输加密 | 可选 AES-GCM，默认关；严格按序，不能直接用于 UDP | `SecurityAuth.swift:149-247,756-780` |

仓库的规划文档已经记过这项方向：跨网 UDP + FEC/NACK + 低码率档位与 ABR（`docs/roadmap.md`）。

---

## 2. TailRemote 做了什么（设计对照）

> 来源：`/tmp/tailremote-read/tailremote`（commit `f35f252`，AGPL-3.0，只读参考）。TailRemote 的形态是 **macOS 端用纯 C 的 TailRTC 作为发送端 + 浏览器作为接收端**；反馈（TWCC/NACK/PLI）由浏览器里的 WebRTC 栈产生，TailRTC 负责解析并响应。我们两端都是自己写的 Swift，所以**接收端反馈需要我们自己实现**，这是对照时最容易低估的差异。

### 2.1 逐项对照表

| # | 项 | TailRemote 做了什么（【设计参考】） | 我们有没有（【代码事实】） | 要不要抄 / 怎么用 |
|---|---|---|---|---|
| 1 | UDP + ICE/STUN + DTLS/SRTP | 双栈非阻塞 UDP，`SO_SNDBUF/RCVBUF = 1MB`，默认 `mtu = 1200`（`tailrtc/src/tailrtc.c:221-229,265-315`）；STUN Binding + MESSAGE-INTEGRITY + FINGERPRINT（`tailrtc/src/ice_stun.c`）；DTLS 1.2 + SRTP/SRTCP（`tailrtc/src/tailrtc_transport.c`）；可限制只接受 Tailscale 地址（`100.64.0.0/10`、`::ffff:100.64.0.0/106`、`fd7a:115c:a1e0::/48`，`tailrtc/src/tailrtc_transport.c:14-45`） | 无 UDP；无 NAT 穿透；候选接口不含 `utun`（`WireProtocol.swift:207-252`）；加密可选且严格按序 | **只抄 UDP socket 与 MTU 思路**；ICE/STUN/DTLS/SRTP **不抄**——Tailscale/WireGuard 已提供穿透、加密与中继。可借鉴“只允许 Tailscale 网段”的地址校验选项（如果将来做 WAN 直连白名单） |
| 2 | 媒体分片 | RTP 12B 头 + RFC 8285 扩展（TWCC、playout-delay）；HEVC 用 RFC 7798 的 AP(Type=48)/FU(Type=49)，H.264 用 STAP-A（`tailrtc/src/rtp_rtcp.c:55-157,236-470`）；默认最大负载 1180B（`tailrtc.c:553-557`）；发送缓冲是预分配的 slab 环（2048 槽 × 1500B，`tailrtc/src/tailrtc_internal.h:41-43`）；整帧放不下就丢帧并置关键帧请求（`tailrtc/src/tailrtc_send.c:139-228`） | 整帧 TCP，`[28B 头][payload]`，无 MTU 分片（`HostSession.swift:2331-2470`） | **要抄思想，不抄位级实现**：自研包格式按 ≤1200B 负载切帧、预分配缓冲、超大帧降码率。因为两端都是自己实现，可以**把整帧当不透明字节切片**，不必实现 RTP FU/AP；只有当未来要接浏览器接收端时才需要 RFC 7798 |
| 3 | TWCC 反馈 + GCC 带宽估计 | 发送包带 TWCC 扩展和 seq；解析 RTCP transport-cc（`tailrtc/src/rtp_rtcp.c:623-721`、`tailrtc/src/bwe.c:689-910`）；trendline 线性拟合 + 自适应阈值（`bwe.c:235-341`）；OWD 排队延迟（`bwe.c:343-458`）；AIMD（overuse 时约 ×0.8，无排队时缓慢增长，`bwe.c:460-629`）；丢包控制器（持续 >10% 时按比例降、夹 0.72×；<2% 恢复，`bwe.c:631-687`）；目标码率变化 ≥5% 或满 200ms 才通知上层（`bwe.c:689-910`） | **完全没有**；没有丢包统计、没有带宽估计、没有码率反馈 | **必须做，但要按自己的实现**：Phase 1 先做“延迟上升 + 客户端渲染/收帧统计”的粗反馈（走现有控制通道）；Phase 3 做基于每包 seq + 接收时间戳的反馈与简化双控制器（延迟 + 丢包）。参数（阈值、窗口、乘性因子）自定并实测 |
| 4 | token-bucket pacer | 按目标码率 × pacing 系数发包：overuse 1.4×、正常 1.75×、clean LAN 2.5×；按 5ms burst / 10–40ms burst 调参（`tailrtc/src/tailrtc_media.c:131-202`）；发送循环 10ms 片一次，音频优先环绕过 pacer（`tailrtc_media.c:394-471,487-751`） | 无 pacer，靠 TCP 内核调度 | **要抄**：UDP 发送必须有应用层 pacer，帧内分包均匀发，避免 IDR 突发把瓶颈队列瞬时打满。Phase 2 就要有，否则 UDP 也会制造 bufferbloat |
| 5 | NACK / RTX | 发送历史里保留最近的包（未加密包历史用于重传，`tailrtc/src/rtp_rtcp.c:553-575`）；收到 NACK 后重传，冷却时间 `0.65 × RTT` 夹在 10–60ms，有最大重传包数与预算（`tailrtc/src/tailrtc_media.c:204-323`）；历史里找不到（太旧）就请求关键帧 | 无（TCP 重传） | **要抄**：UDP 下丢了就丢，NACK/RTX 是低丢包场景恢复 HEVC 参考链最划算的手段。历史缓冲按“时间（约 0.5–1s × 码率）+ 包数”双上限。FEC 放 Phase 4，不与它抢首期复杂度 |
| 6 | PLI / FIR 关键帧请求 | 解析 RTCP PSFB PLI/FIR（`tailrtc/src/rtp_rtcp.c:695-717`），回调 `on_request_keyframe`；上层收到后置 `pendingKeyFrame`，下一帧 `ForceKeyFrame`（`macos/Sources/TailRemote/Media/TailRTCBackend+Video.swift:272-281,316-330`），回调限频为 `max(150ms, min(400ms, 1.5×RTT))` | 有：控制通道 `keyframe` 消息 → `encoder.requestKeyframe()`（`HostSession.swift:188-217`），客户端请求限频 0.2s（`ClientSession.swift:809-820`） | **已有，扩展用途即可**：UDP 的缺包超时、帧截止丢弃、渲染层异常都复用这条路径；服务端限频从固定 200ms 改成随 RTT 调整 |
| 7 | 积压/迟到整帧丢弃 | 发送循环在**帧边界**检查欠账：overuse 时排队年龄 >180ms、正常 >250ms 就丢整帧并清掉其后续，pacer token 复位并置关键帧请求（`tailrtc/src/tailrtc_media.c:543-581`）；socket 阻塞/EAGAIN 超过 150ms 丢旧帧并请求关键帧（`tailrtc_media.c:639-675`）；slab 过大时目标码率 ×3/4（`tailrtc_media.c:715-737`） | 无年龄概念；只有编码在途 2 帧和 TCP 完成回调（`CaptureEncoder.swift:212-221`、`HostSession.swift:1035-1070`） | **要抄**：这是 WAN 上“延迟不累积”的关键。整帧丢弃只在**还没开始发第一片**或**帧边界**执行；一旦发了一半再丢，接收端必然缺包，要直接触发关键帧请求。Phase 2 实现 |
| 8 | 运行期改码率到 VideoToolbox | `on_target_bitrate` → `enqueueTargetBitrate`（`macos/Sources/TailRemote/Media/TailRTCBackend.swift:154-188`）；下一帧前应用：`AverageBitRate`（非 settle 时 ×0.80，有分辨率地板），`DataRateLimits` 用 0.5s 窗口、突发 1.5×（settle 2.0×）（`TailRTCBackend+Video.swift:105-165,439-455`）；初始目标 4 Mbps，min 300 kbps，cap 默认 25 Mbps、可设 1–50 Mbps（`TailRTCBackend.swift:468-490,586-612`） | **没有**；改码率=重建会话（`CaptureEncoder.swift:441-524`） | **要抄**：在现有 `VTCompressionSession` 上运行期 `VTSessionSetProperty` 更新 `AverageBitRate` / `DataRateLimits` / `ExpectedFrameRate`，不必重建；具体 burst 系数和 settle 策略按我们实测定，不照搬 |
| 9 | 低码率降帧率（settle） | settle 模式下按码率降低 `ExpectedFrameRate`（4K：<1.5 Mbps→4fps、<3→5fps、<6→6fps；非 4K 对应 3/5/6fps）（`TailRTCBackend+Video.swift:345-455`）；采集侧在丢帧/关键帧后重试并有 post-stop settle（`macos/Sources/TailRemote/Media/MediaCapture.swift:164-215`） | 帧率固定来自屏幕刷新率或用户档位（`CaptureEncoder.swift:161-180`），无自动降帧 | **部分要抄**：WAN 上先做 60↔30 两档自动降帧（改 `ExpectedFrameRate` + 采集侧跳过/重配），不要一上来搞 4/5/6fps 多级 |
| 10 | VideoToolbox 低延迟/队列参数 | `MaxFrameDelayCount = (HEVC && 4K) ? 1 : 0`（`TailRTCBackend+Video.swift:279-288`）；`MaxAllowedFrameQP = 51`（同上附近）；`EnableLowLatencyRateControl` **仅 H.264 启用**，HEVC 走普通硬编（`TailRTCBackend+Video.swift:187,206-235`）；`ProfileLevel` 带 `RequireHardwareAcceleratedVideoEncoder` | 未设 `MaxFrameDelayCount`、未设 `MaxAllowedFrameQP`；HEVC/ProRes 都没设低延迟码率控制（`CaptureEncoder.swift:673-792`）；硬编要求已设（`CaptureEncoder.swift:681-683`） | **Phase 4 实验**：`MaxFrameDelayCount=1` 对 4K HEVC 是否降低出帧延迟、是否掉帧，待实测；HEVC 不开低延迟码率控制与 TailRemote 一致，保持现状；`MaxAllowedFrameQP` 只在码率被压得很低时才有意义，别在 LAN 档位动 |
| 11 | 采集帧率余量与格式 | `minimumFrameInterval = CMTime(value: 85, timescale: fps*100)`，即 **0.85/fps**（约等于目标帧率的 117.6%），给编码/调度留余量（`macos/Sources/TailRemote/Media/MediaCapture.swift:374-377`）；`queueDepth = 6`；`420f` VideoRange（`MediaCapture.swift:288-316`） | 恰好 `1/fps`，`queueDepth = 4`，`420f` **FullRange**（`CaptureEncoder.swift:526-553`） | **要抄余量思路**：0.85/fps 能减少 SCK 在帧间隔边缘掐帧；`queueDepth` 与 `maxInFlightFrames` 要联动调。FullRange→VideoRange 是否影响观感/兼容性【待实测】，不要顺手改 |
| 12 | 接收端 | 浏览器 WebRTC 自带 jitter buffer、TWCC、NACK、PLI | 自研 `AVSampleBufferDisplayLayer` 直接硬解，无 jitter buffer、无反馈（`ClientSession.swift:1539-1666,1829-1968`） | **必须自己补**：接收端要做“重组 → 完整性判定 → 反馈生成（ack/丢失/接收时间）→ 缺帧触发关键帧”；`AVSampleBufferDisplayLayer` 仍可沿用 |
| 13 | Tailscale 限定 | 可选 `tailscale_only`，非 Tailscale 地址拒收（`tailrtc/src/tailrtc_transport.c:17-40,105,141,346-401`） | 无 | **Phase 1 先做识别与提示**（枚举 `utun*` 上的 Tailscale 地址，显示给用户复制/自动填入），WAN 模式下提供“仅 Tailscale 地址”开关 |
| 14 | 音频 | host 端用 Opus 编码（约 128 kbps 级），UDP 优先于视频发包（`tailrtc_media.c:394-471`） | 裸 PCM 独立 TCP（`AudioStream.swift:5-12`、`HostSession.swift:2236-2326`） | **Phase 4**：先实测 PCM 实际带宽，再决定是否改 Opus；若改，音频走 UDP 优先队列或保留独立小流，避免 HOL |

### 2.2 TailRemote README 里的性能数字（不可直接当我们的验收基线）

TailRemote 的 `README.md` 自述有 1440p120 HEVC p99 11.7ms、4K60 p99 23.9ms、3% 丢包 + 80ms RTT 下 38–41fps 等数据。这是**项目自测/厂商 benchmark**，测试机、编码器、分辨率、网络模拟方式都和我们不同，且它的接收端是浏览器。本文不把这些数字当作已验证事实；我们只借用它证明“这些机制方向在工程上可行”，验收数字用我们自己按 §4.10 测出来的。

---

## 3. 差距分析：为什么现在跨网不行

用机制 + 数字说清，按影响从大到小排。

### 3.1 TCP 队头阻塞 + 整帧语义放大代价

- **【代码事实】** 视频是单条 TCP 上的整帧字节流（`HostSession.swift:2331-2470`）；接收端逐块读 `PacketHeader` 和 payload（`ClientSession.swift:1539-1666`）。一个 1080p/60 P 帧几十到几百 KB，IDR 常见 0.5–2 MB（【待实测】实际大小与画面复杂度相关）。
- **【推断】** TCP 上丢任意一个 segment，后面所有字节（包括下一帧、config、IDR）都要等重传；至少多等 1 个 RTT，在 RTT 80–200ms 的跨网链路上就是 80–200ms 的停顿，而且丢包和排队会叠加。HEVC P 帧强依赖前序参考帧，被卡住的不是“一帧”，而是整条参考链。
- 对比数字【推断】：1 MB 的帧在瓶颈带宽下**仅串行化时间**就约：4 Mbps→2000ms、8 Mbps→1000ms、12 Mbps→667ms、16 Mbps→500ms、25 Mbps→320ms（不含协议开销、排队和重传）。

### 3.2 没有拥塞控制，码率是开环固定的

- **【代码事实】** 码率 = 像素率 × bpp，夹在 25–320 Mbps，只在建编码器时算一次（`CaptureEncoder.swift:710-717`）；运行期无任何 `VTSessionSetProperty` 调码率路径。
- **【推断】** 当目标码率 > 实际可用上行时：
  - 编码器按 109.5 Mbps（默认 4K60 hevc444）产出，瓶颈是 20 Mbps 时，每秒多出约 `(109.5-20)/8 ≈ 11.2 MB` 的积压进入内核缓冲/网络队列，排队延迟线性增长，直到 TCP 丢包/接收窗口关闭才勉强稳住；
  - 默认 25 Mbps 地板下，1080p30 也被编到 25 Mbps（公式原值 12.4 Mbps），在 8–12 Mbps 的宽带上行就超额 2–3 倍；
  - 编码器不知道链路变差，画面越复杂帧越大，积压越重，形成“越卡越积、越积越卡”。

### 3.3 `inFlight` 保护在 WAN 上基本失效

- **【代码事实】** `inflightFrames` 在 `.contentProcessed` 回调里减（`HostSession.swift:2449-2466`）。这个回调只说明数据交给了本机 TCP 栈。
- **【推断】** 内核发送缓冲区通常有几百 KB 到几 MB，加上对端接收窗口，`.contentProcessed` 会在本地很快返回；`inflightFrames` 很难达到 2，于是丢 P 帧保护不触发。真正的排队发生在内核发送缓冲、Wi-Fi 队列、运营商/家庭网关、Tailscale 路径上，应用层完全看不见。结果不是丢帧，而是**延迟无上限累积**；客户端又把迟到帧 `DisplayImmediately` 上屏（`VideoRenderer.swift:117-121`），操作延迟越来越大。

### 3.4 没有丢包恢复与 deadline 丢弃

- **【代码事实】** 无 NACK/FEC/RTX；无帧年龄超时；断链后只能等下一个 3s IDR 或发 `keyframe` 请求（限频 0.2s，`ClientSession.swift:809-820`）。
- **【推断】** WAN 1% 丢包 + 100ms RTT 时，TCP 每次丢包都要重传，IDR 若在重传队尾，整个卡顿会被放大；反过来如果为低延迟主动丢帧，又没有 NACK，只能整段等 IDR。没有 pacer 时，IDR 的突发也会瞬间填满瓶颈队列，导致后续 P 帧排队。

### 3.5 默认档位 / 编码档位不适合 WAN

- **【代码事实】** 默认 `CaptureProfile.saved = native`（4K）、`CodecPreset.saved = hevc444`（`App.swift:728-730,891-892`）；`CodecPreset.requiresThunderboltBridge` 只对 ProRes4444 强制（`App.swift:721-726`），4:4:4 在任何连接下都可选。
- **【推断】**：
  - 4:4:4 Main444：码率比 4:2:0 高约 10%（0.22 vs 0.20），且是 4:4:4 档位，**WAN 带宽下毫无必要**；跨版本/跨平台解码兼容性也窄（我们只有 macOS 客户端所以暂时不是问题，但对带宽是纯负担）。
  - ProRes：帧内编码，公式码率 74.6 Mbps（1080p60 Proxy）到 320 Mbps（4K60 4444 封顶），每帧都是 IDR 大小，WAN 不可用。应只在雷雳/局域网允许。
  - 关键帧间隔 3s：在 8 Mbps 下 1MB IDR 要 1s 才能送完，若 3s 一次，约 1/3 时间在传 IDR；丢包触发 IDR 更频繁时更糟。WAN 应先用 2–5s + 请求式关键帧，**不要直接抄 TailRemote 的 240s 长 GOP**（它靠 NACK/RTX + 浏览器 jitter buffer，我们还没有）。

### 3.6 加密与发现是次要但真实的坑

- **【代码事实】** AES-GCM 默认关、严格按序（`SecurityAuth.swift:149-247,756-780`）；候选地址不含 `utun*`（`WireProtocol.swift:207-252`）；PCM 音频走 TCP（`HostSession.swift:2236-2326`）。
- **【推断】** 走 Tailscale 时 WireGuard 已经加密和认证，问题不大；但若将来支持公网直连 UDP，现有 `SessionAESGCMCipher` 不能直接套用；PCM 音频在 4 Mbps 档位可能占掉大半带宽；Bonjour 不跨网，跨网必须手动直连 IP（`App.swift:1606-1659` 已支持 `IP:端口` 和 IPv6）。

---

## 4. 设计方案（Swift 落地）

### 4.1 目标与非目标

- **目标**：在 Tailscale/WireGuard 通路（典型 RTT 20–150ms、上行 8–50 Mbps、偶发 0–5% 丢包）下，1080p/1440p、HEVC 4:2:0、30/60fps 稳定可用；延迟有上界、不随排队无限增长；丢包/带宽下降时自适应，恢复后不长时间卡死。
- **非目标（首期）**：公网无 Tailscale 的 NAT 穿透（ICE/STUN/TURN）、浏览器接收端互操作、ProRes/4:4:4 跨网、SVC/分层编码、HDR。

### 4.2 总体结构

```
控制通道 TCP 59100（保留）：鉴权、hello、键鼠、剪贴板、hostStats、粗反馈/兜底
视频通道：
  - 旧：TCP 59101（保留给 LAN/旧对端/兜底）
  - 新：UDP 59104（新增，+10 回退），分片视频包 + 反馈包（同一 socket 或独立反馈端口）
音频：首期保留 TCP 59103；Phase 4 评估 Opus/UDP 优先队列
文件：TCP 59102 不动
```

- **协商**：`ControlMessage` 新增能力字段（例如 `videoUDPPort`、`transportModes`、`wanMode`），在 `hello` / `clientInfo` 中交换；双方都支持且用户选 WAN 时客户端优先连 UDP，UDP 握手成功即用；失败或超时回退 TCP。旧对端不认识新字段时忽略即可（现有 `ControlMessage` 是扁平可选字段，兼容跨版本，`WireProtocol.swift:47-119`）。
- **鉴权**：复用现有控制通道会话与 32B token。客户端在控制通道鉴权后，向被控端 UDP 端口发 `UDP_HELLO(token, connectionID)`；被控端记下对端地址（源地址即目的地址，Tailscale 下 NAT 映射稳定），回 `UDP_HELLO_ACK(connectionID, pktSeqBase)`。未携带有效 token 的包直接丢。被控端发送目的地址取自该握手，不信任包内地址。
- **为什么不新开控制通道**：控制/键鼠/剪贴板/鉴权/断线重连逻辑已经很稳（`ClientSession.swift:418-527`），复用成本最低；UDP 只替换视频数据面与反馈。

### 4.3 UDP 包格式与分片（新增 `VideoDatagram.swift`）

**设计原则**：我们两端都是自己实现，视频帧可以当**不透明字节流**按 MTU 切片，接收端按 `frameID + pktIndex` 重组，不必实现 RTP FU/AP。只有未来要接浏览器时才需 RFC 7798 打包。

建议包头（固定 32 字节，小端，全部字段明确；数值为初版设计，【待实测】后可能微调）：

| 字段 | 大小 | 说明 |
|---|---:|---|
| magic | 4B | `"MRD2"`，与 TCP `"MRD1"` 区分 |
| version/flags | 1B | 版本 + 关键帧/ProRes/加密/重传标记 |
| type | 1B | 0=config 参数集，1=video，2=feedback，3=nack，4=keyframeRequest |
| frameID | 4B | 与现有 `PacketHeader.frameID` 同语义 |
| pktIndex | 2B | 本帧内序号，从 0 开始 |
| pktCount | 2B | 本帧总包数（0 表示尚未切片完/保留） |
| frameLength | 4B | 整帧字节数（接收端预分配重组缓冲用） |
| timestampMicros | 8B | 采集时刻（与原 `PacketHeader.timestamp` 一致，被控端 uptime 微秒） |
| seq | 4B | 连接内单调递增的包序号（丢失检测、NACK、nonce 用） |
| sendTimeMicros | 4B | 发送时刻相对连接起点的微秒（低 32 位，用于 OWD/RTT；注意回绕） |
| encodeMicros | 2B | 编码耗时（沿用） |

- **负载上限**：UDP payload = `min(1200, PMTU估计) - 32`。IPv6 下 1200 总包长是安全值（Tailscale 本身是 WireGuard over UDP，常见路径 MTU 1280+）。**不要超过 1200 字节**，避免 IP 分片。
- **config（参数集）**：单独作为 `type=config` 的一帧发送（或作为 `frameID=0` 的特殊帧），带 `pktCount` 分片，可靠重传直到收到反馈确认；每个 IDR 也可顺带重发 config 直到至少确认一次。接收端在参数集未就绪前丢弃视频帧并请求关键帧（现有 `awaitingKeyframe` 逻辑）。
- **HEVC 参考链与缺帧**：一帧的任意一片在 deadline 内没收齐，就丢弃该帧，并把状态置为 `awaitingKeyframe`，后续 P 帧到达后直接丢，同时发 `keyframeRequest`。这与 TCP 路径的 `shouldAcceptDecodedFrame` 语义一致（`ClientSession.swift:1829-1872`）。
- **接收端缓冲**：每个 `frameID` 一个预分配缓冲（按 `frameLength`，上限比如 8 MB 防 DoS），收齐后交给现有 `VideoSampleFactory.makeSampleBuffer` 上屏；未收齐的帧按 deadline 清理，防止内存堆积。
- **发送端队列**：编码回调把完整帧放进 `VideoSendQueue`，每帧记录 `enqueueTimeNs` + `timestampMicros` + 大小；**不在编码回调里直接发 socket**。

### 4.4 反馈通道（新增 `VideoFeedback.swift`）

两种落地顺序：

- **Phase 1（先跑起来，走现有控制 TCP）**：客户端每 100–200ms 通过控制通道发一条紧凑 JSON `streamReport`（或新 `ControlMessage` 字段）：`receivedFrames`、`droppedFrames`、`awaitingKeyframe`、`e2eP95Ms`、`networkP95Ms`、`rendererBacklogMs`（如有）、`requestedKeyframe`。被控端用它做粗粒度降码率/降帧率。控制通道流量极小，`noDelay` 下反馈时延通常可接受，但**受 TCP 重传影响**——只适合 Phase 1。
- **Phase 3（UDP 反馈包）**：独立 `type=feedback` 包，每 20–50ms 或每收到 N 个视频包发一次，不重传、丢了就等下一份。内容（TWCC 风格的自研简化版）：
  - `reportSeq`：反馈包序号；
  - `baseSeq` + `count`：从 `baseSeq` 起连续 `count` 个视频包的接收状态位图（每个 bit：收到/未收到），后面再跟若干 `(seq, recvDeltaMicros)` 或按固定步长编码的接收时间，供发送端算 RTT 变化和 OWD 趋势；
  - `highestFrameID`：当前已完整重组到的帧号；
  - `flags`：`needKeyframe`（原因：缺包超时/重组失败/渲染层异常/初始）；
  - `lossCount`（可选，冗余但便于排错）。
- **NACK 包**：`type=nack`，列出缺失的 `seq` 列表（上限 32 个/包，避免反馈风暴），由接收端在检测到空洞后立即发一次，过约 1 个 RTT 未补齐可再发一次（最多 2 次）；超过帧 deadline 不再请求，改发 `keyframeRequest`。
- **反馈包安全**：反馈来自客户端，被控端需校验来源地址与连接 ID（Token 认证）；可选加密按 §4.7 同样处理或依赖 Tailscale。

**发送端带宽估计（新增 `BandwidthEstimator.swift`）**：

- 输入：每包反馈的 `seq`/到达时间/发送时间。算三个量：
  1. **丢包率** `loss`：滑动窗口（300–500ms）内 `未收到 / 应收到`；
  2. **RTT 变化 / OWD 趋势**：`recvTime - sendTime` 减去窗口内最小值作为排队延迟 `qdelay`（相对时钟，不需要精确时钟同步）；对最近约 20 个样本做最小二乘斜率（trendline），或更简单地看 `qdelay` 是否持续超过阈值；
  3. **吞吐**：窗口内被确认字节数 / 时间，用于 app-limited（没发满）判断，避免低产出时误判链路差。
- 决策（初版建议，全部【待实测】调参）：
  - `qdelay > 50–100ms` 持续约 50–100ms：目标码率 ×0.8–0.9；
  - `loss` 持续 >5–10%：目标码率 ×0.7–0.85；`loss < 2%` 且 `qdelay < 20–30ms`：每 200ms 增 5–10% 或按 RTT 慢启动恢复；
  - 目标码率夹在 `[floor, userCap]`，量化到码率阶梯 `4 / 8 / 12 / 16 Mbps`（允许连续目标值，编码器侧量化或直接用连续值，看实测）；
  - 变化 ≥5% 或每 200ms 才下发一次编码器，避免抖动（TailRemote 也是类似节流策略，`tailrtc/src/bwe.c:689-910`）。
- **保守起步**：初始目标 4 Mbps（对未知上行安全），干净链路时平滑爬升至用户上限；上限由用户选择，默认 1080p30→8、1080p60→12、1440p60→16 Mbps。

### 4.5 ABR：驱动 VideoToolbox（改 `CaptureEncoder.swift`）

- **运行期更新，不重建会话**：在编码队列串行执行，每帧提交前检查 `pendingBitrate` / `pendingFPS`（与 TailRemote 的 `pendingBitrate` 思路相同，见 §2 第 8 项），用 `VTSessionSetProperty`：
  - `kVTCompressionPropertyKey_AverageBitRate`：新目标码率（bps）；
  - `kVTCompressionPropertyKey_DataRateLimits`：WAN 档位用 `[bytes, 0.5s]`，突发系数 **1.5–2.0×**（当前是 4×，`CaptureEncoder.swift:196-221`）；IDR 突发可短时到 2.0×；
  - `kVTCompressionPropertyKey_ExpectedFrameRate`：目标帧率变化时同步；
  - `kVTCompressionPropertyKey_MaxKeyFrameInterval` / `MaxKeyFrameIntervalDuration`：仅在用户改 GOP 时更新。
- **API 风险【待实测】**：运行期改 `AverageBitRate`/`DataRateLimits` 在 `ave.hevc` 上是否平滑生效、是否触发编码器内部重置或短暂出帧延迟，必须实测；若某属性更新导致异常，退回“暂停提交→更新→继续”或仅在关键帧边界应用。
- **帧率降档**：WAN 自动降帧只做 60↔30 两档（或用户选 30/60）：改 `ExpectedFrameRate`，采集侧同步把 SCK `minimumFrameInterval` 调到 `1/30` 或 `0.85/60`。SCK 的 `minimumFrameInterval` 运行期能否改**不一定**（`SCStream` 配置通常需要重建，现有 `reconfigure` 会重建并触发 IDR，`CaptureEncoder.swift:441-524`）；另一条更轻的路是保持采集 60 但编码侧以 `ExpectedFrameRate=30` + 跳帧（丢弃隔帧）实现，两者都要实测，优先不重建。
- **码率地板**：`Config.minBitrate = 25_000_000` 不能全局改小（LAN 4K 仍需要）；改成按模式：`lanMinBitrate = 25 Mbps`、`wanMinBitrate` 初版建议 2 Mbps（**待实测**低码率画质后定，可能 1.5–2 Mbps；不要照搬 TailRemote 的 300 kbps，它面向浏览器小窗场景）。
- **分辨率**：ABR 不自动改分辨率；分辨率切换 = 重建采集管线 + 关键帧（现有 `switchProfile` 流程，`App.swift:1252-1261`），只在用户手动切或极端降级（如码率低于 2 Mbps 持续很久）时用，避免频繁黑帧。
- **GOP**：WAN 档位初始保持 2–3s；在 NACK/RTX + 关键帧反馈稳定后再实测 5–10s 是否降低 IDR 开销而不增加卡顿。**不直接上 240s**。

### 4.6 Pacer 与发送队列（新增 `VideoPacer.swift`、`VideoSendQueue.swift`）

- **数据结构**：`VideoSendQueue` 存已编码待发包（每项：完整帧数据或已切好的包数组、`enqueueNs`、`captureTimestampMicros`、`isKeyframe`、`frameID`）；`VideoPacer` 用 token bucket：
  - 补充速率 `pacingRate = targetBitrate × 1.2–1.5`（WAN 初版 1.3–1.5；overuse 时可以降到 1.1–1.2；LAN/clean 可到 1.75–2.5，参考 TailRemote `tailrtc_media.c:131-202`）；
  - 桶容量 = `pacingRate × 10–20ms`（不是越大越好，桶越大突发越猛）；
  - 10ms 级 timer（`DispatchSourceTimer`，在专用串行队列）检查 token，按包发 `sendto`；一帧发完才发下一帧，保持帧顺序；
  - 音频首期仍在 TCP 不受影响；未来音频若走 UDP，用高优先级小队列绕过视频 pacer。
- **socket**：Darwin UDP socket（`SOCK_DGRAM`、非阻塞、`DispatchSourceRead` 收包），`SO_SNDBUF` 设小（如 256KB–1MB，实测调；太大等于把队列从应用挪进内核）。发送遇到 `EAGAIN`/`ENOBUFS`：不要忙等，等下一次 timer；若持续阻塞超过 150ms（TailRemote 的阈值），丢弃最旧的未发完帧并请求关键帧（`tailrtc_media.c:639-675`）。
- **帧边界整帧丢弃（核心）**：
  - pacer 在**准备开始发一帧的第一片之前**检查：`now - frame.enqueueNs > maxFrameAgeNs`（WAN 初值 200–250ms，可按 RTT 动态：约 `max(150ms, 2×RTT + 50ms)`，【待实测】）且队列不是空/或该帧不是当前唯一帧 → **整帧不发送**、丢弃该帧，并置“后续 P 帧需等待关键帧”状态（发送端可直接丢弃后续已入队 P 帧，向编码器请求 IDR）；
  - 一旦该帧已经开始发第一片，就不中途丢，除非 socket 长时间阻塞（那时接收端本来就会缺包，直接请求关键帧）；
  - 丢弃的是**已编码帧**，和提交侧 `maxInFlightFrames` 丢采集帧不同——已编码帧丢弃会断接收端参考链，必须请求 IDR。
- **队列上限**：按字节/时间双上限，例如最多缓存 `targetBitrate × 150ms` 的待发数据；超限时丢最旧帧并置关键帧请求。

### 4.7 加密复用与 AES-GCM 改造（改 `SecurityAuth.swift`，新增 `DatagramCipher.swift`）

- **现状不可直接用**：`SessionAESGCMCipher` 用 `expectedRecvCounter` 严格按序（`SecurityAuth.swift:205-229`），UDP 乱序/丢包会直接拒绝；而且它是整帧一次 seal，UDP 必须先分片才能发，帧级 tag 无法在分片时生成。
- **方案（可选开关，与现有“任一端开启即生效”一致）**：
  - 复用会话密钥 + HKDF 派生 `"UDP-VIDEO"` 通道密钥（现有 `deriveChannelKey` 机制，`SecurityAuth.swift:138-146`）；
  - **每包 AEAD**：AES-GCM，12B nonce = 4B 方向/通道前缀（如 `"H2C!"`/`"C2H!"`，沿用 `SecurityAuth.swift:149-247` 的风格）+ 4B 连接随机 salt（握手时协商）+ 4B 包 `seq`（或 8B 扩展计数器）；AAD = 包头（除 tag 外）+ 连接 ID；
  - 密文 = `[包头（明文，被 AAD 保护）][ciphertext][16B tag]`，`pktIndex/pktCount/frameID/seq/timestamp` 都受完整性保护；
  - 重放窗口：接收端按 `seq` 维护 64/256 位滑动窗口，接受 `seq > highest - window` 且未重复的包，拒绝过旧/重复包；**不改用严格递增**；
  - 重传：发送历史里保存**已加密的完整包**，RTX 直接重发同一密文（nonce 相同、内容相同，不算重放；接收端重放窗口需要允许同一 `seq` 的 RTX 副本，或 RTX 包在 flags 标记并允许同 seq 覆盖/忽略重复交付）；或者更简单：RTX 用新 `seq` 重加密并在负载头里带原 `(frameID, pktIndex)`——接收端重组按 `(frameID, pktIndex)`，CC 按新 `seq` 统计。**推荐后者**，nonce 永不复用、重放窗口逻辑简单。
- **与 Tailscale/WireGuard 的关系**：
  - 走 Tailscale（`100.64.0.0/10` 或 `fd7a:115c:a1e0::/48`）时，WireGuard 已在两端之间提供认证加密，**应用层加密可以保持默认关**（省 CPU、少 16B/包开销）；
  - 若用户打开加密开关（或未来支持非 Tailscale 直连 UDP），就启用上面的每包 AEAD；
  - 不要因为“有 WireGuard”就删掉现有 TCP 加密路径：它服务于直接局域网/非 Tailscale 场景，且默认关闭的行为不变（`SecurityAuth.swift:756-780`）。

### 4.8 QUIC vs 自研 UDP 取舍

| 维度 | `Network.framework` QUIC | 自研 UDP（本文推荐） | 说明 |
|---|---|---|---|
| NAT 穿透 | 仍需 Tailscale/STUN，QUIC 本身不穿透 | 同左 | 走 Tailscale 时两者无差别 |
| 加密 | TLS 1.3 内置 | 依赖 Tailscale 或自研每包 AEAD | 我们已有会话密钥体系，复用成本低 |
| 丢包恢复 | QUIC 按 stream 重传；一个 stream 内丢包仍队头阻塞 | 自选：帧级整帧丢弃 + NACK/RTX | 实时视频要的是“过期不补”，QUIC 重传迟到包反而占带宽 |
| 带宽估计 | 有（RFC 9002 NewReno/CUBIC），但 `Network.framework` 不暴露目标码率/排队延迟给你驱动编码器 | 完全自主，直接产出 targetBitrate 给 VideoToolbox | 这是决定性差异 |
| 不可靠 datagram | RFC 9221 datagram，但无逐包反馈/帧 deadline，拥塞控制仍按 QUIC 自身状态 | 自定包格式、deadline、优先级 | 都需要自己写反馈 |
| 多路复用 | 原生 stream，但视频需要帧级丢弃，流语义不匹配 | 单视频流 + 反馈包 | 控制仍走 TCP，不依赖 QUIC stream |
| 代码量与风险 | 调用系统 API 少，但受平台 API 限制、无法调 pacer、难调参 | 约 2–4k 行 Swift（含测试） | 自研可控可测；QUIC 若只是要“快”，反馈环仍缺一块 |

结论：**首期自研 UDP；QUIC 只在未来需要“浏览器/跨平台接收端 + 标准传输”时再评估**。

### 4.9 WAN 档位建议（【建议】，参数【待实测】）

在现有 `CaptureProfile`（分辨率上限）和 `CodecPreset`（编码档位）之外，新增“连接模式 / 码率策略”概念（例如 `StreamMode.lan / .wan` 或新的 `WANPreset`，存在 `StreamTuningStore` / UserDefaults），`WAN` 模式强制 HEVC 4:2:0，禁用 4:4:4 / ProRes / ProRes4444 并给出 UI 原因（类似现有 ProRes4444 的雷雳网桥限制，`App.swift:1264-1280`）。

| WAN 档位 | 分辨率 | 编码 | 帧率 | 起始码率 | 默认上限（用户可调） | 码率阶梯 |
|---|---|---|---|---:|---:|---|
| WAN-1080p30 | 1920×1080 | HEVC Main 4:2:0（420f） | 30（可 60） | 4 Mbps | 8 Mbps | 4 / 8 |
| WAN-1080p60 | 1920×1080 | HEVC Main 4:2:0 | 60（可 30） | 6–8 Mbps | 12 Mbps | 4 / 8 / 12 |
| WAN-1440p30 | 2560×1440 | HEVC Main 4:2:0 | 30（可 60） | 4–6 Mbps | 12 Mbps | 4 / 8 / 12 |
| WAN-1440p60 | 2560×1440 | HEVC Main 4:2:0 | 60（可 30） | 6–8 Mbps | 16 Mbps | 4 / 8 / 12 / 16 |

配套参数建议：

- 码率阶梯 **4 / 8 / 12 / 16 Mbps**；floor 初版 2 Mbps（可选，待实测）；用户可设上限（4–50 Mbps 可配，默认按上表）。
- 起始 4 Mbps 起步，干净链路逐级升到上限（TailRemote 也是 4 Mbps 起步，`macos/Sources/TailRemote/Media/TailRTCBackend.swift:468-490`）。
- `DataRateLimits` 突发 1.5–2.0× / 0.5s 窗口（现 4×）。
- 自动降帧 60↔30；分辨率不自动降（手动切）。
- GOP 初始 2–3s，稳定后再测 5–10s。
- 颜色：暂保持 420f FullRange（改 VideoRange 需实测兼容性与观感，不顺手改）。
- 采集 `minimumFrameInterval`：WAN 下可试 `0.85/fps`（TailRemote 用 `85/(fps*100)`，`MediaCapture.swift:374-377`），减少 SCK 掐帧；`queueDepth` 6 待测。

### 4.10 测试与观测方案

**现有可复用指标**（`ClientSession.swift:2218-2325`、`HostSession.swift:700-749`）：

- 端到端延迟 p50/p95/p99（1s 窗口、256 样本），拆分为编码耗时（`encodeMicros`）与网络耗时；
- 接收/入队/呈现帧率，`droppedChain`/`droppedRenderer`/`droppedNoLayer`；
- 发送 Mbps、主机 `pending/inFlight/backpressureDrops/captureFPS/CPU/Mem`；
- 每 5s 写 `~/Library/Logs/MacRemoteDesktop.log`。

**需要新增的观测**（Phase 0）：

- 发送端：RTT、丢包率（窗口）、估算目标码率、实际发送码率、pacer 队列年龄 p50/p95/max、IDR 次数与大小、NACK 发送/重传次数、关键帧请求次数；
- 接收端：丢包率、乱序率、NACK 次数、重组超时次数、`awaitingKeyframe` 次数、每帧到达时刻/大小/`frameID`；
- 建议把每帧/每秒指标同时写一份结构化日志（如 CSV/JSONL 到 `~/Library/Logs/`）方便离线统计 p99.9 和画图；日志中不要写 token 等敏感值。

**测试方法**：

1. **基线**：本机回环 + 局域网（现有场景），确认新代码不回归（现有 113 个单测 + 手工自测）。
2. **真实 Tailscale**：两台机器各在不同网络（如家庭宽带 ↔ 手机热点/异地），记录真实 RTT/上行的分布；用 `tailscale ping`/`tailscale status` 辅助记录路径（direct/relay）。**UDP 经 Tailscale 是否受限、端口是否可达【待实测】**。
3. **网络损伤模拟**（可控条件，建议做一个小工具或脚本，放在仓库外或 `tools/`，不复制 TailRemote 代码）：
   - macOS 可用 `dnctl` + `pfctl` 的 dummynet 规则，或 Network Link Conditioner；
   - 或在两台机器间跑一个**有损 UDP/TCP 转发代理**（Linux `tc netem` 或自写 Swift/Python relay）：可配 RTT、丢包、乱序、重复、带宽上限、突发丢包；
   - 损伤矩阵（初版，【待实测】校准）：
     - RTT：20 / 40 / 80 / 150 ms；
     - 丢包：0 / 1 / 3 / 5%（再加一组突发丢包，如每 2s 丢 200ms）；
     - 带宽上限：4 / 8 / 12 / 16 / 25 Mbps 与用户上限一致；
     - 乱序：0 / 1%，重复：0 / 0.5%；
     - 带宽阶跃：30 Mbps → 8 Mbps → 30 Mbps，看收敛时间与恢复是否卡住。
4. **验收指标（建议初版，等实测后定稿）**：
   - 干净 8 Mbps/40ms：1080p60 稳定，p95 端到端延迟不超过局域网基线 + RTT + 编码时间的合理范围（具体数值实测后填），无持续增长趋势；
   - 1% 丢包/80ms：不黑屏；丢包恢复靠 NACK/RTX 在 deadline 内完成；超时能快速请求 IDR，恢复后画面继续；
   - 带宽阶跃下降：2s 内目标码率落到瓶颈以下、pacer 队列年龄不持续超过 deadline；回升后不长时间锁死在低谷；
   - 与 TCP 兜底互不影响：UDP 不可用时能自动退出并回落到 TCP。

---

## 5. 分阶段实施计划

> 每阶段结束按仓库流程 `xcodegen generate`（如新增文件/改 `project.yml`）→ `xcodebuild test` → `git commit` & `git push` → `./deploy.sh`。以下改动涉及文件以现有 13 个 Swift 文件为基础；新增文件建议放 `RemoteDesktop/` 下并在 `project.yml` 注册。

### Phase 0：观测与基线（不改协议行为）

- **目标**：先有可比较的数字，再动传输。
- **改哪些文件**：
  - `RemoteDesktop/ClientSession.swift`：扩展 `RenderMetrics`/统计快照，加入丢包/乱序/awaiting 次数、`rttMs`（目前 `pong` 算了 RTT 没入统计，`ClientSession.swift:902-909`）、每帧/每秒结构化日志（可选开关）；
  - `RemoteDesktop/HostSession.swift`：`hostStats` 增加实际目标码率、IDR 次数、pacer 队列年龄（先为 0/占位或 TCP 路径估算）、发送字节数；
  - `RemoteDesktop/App.swift`：`StreamStats` 增加字段（`App.swift:739-777`）；`ContentView.swift` 统计浮窗显示 RTT/目标码率/丢包（`ContentView.swift:850-911`）；
  - `RemoteDesktopTests/`：新增纯函数测试（统计窗口、百分位、RTT 计算）；
  - 视需要新增 `tools/lossy-relay`（可选，Python/Swift 独立工具，不入 App）。
- **验收**：本机双实例 + 局域网 + Tailscale 各跑 5 分钟，日志里能看到上述指标；现有 113 个测试全绿；不改现有行为。
- **风险**：低；注意日志量不要过大，结构化日志默认关闭或轮转。

### Phase 1：WAN 档位 + 运行期码率/帧率 + 粗反馈（仍走 TCP）

- **目标**：不换传输就能在跨网跑起来（延迟有改善但仍受 TCP HOL 限制），同时为 Phase 2/3 铺好编码器与 UI 基础。
- **改哪些文件**：
  - `RemoteDesktop/App.swift`：新增 WAN 模式/档位定义与持久化（`StreamTuningStore` 或新 store）；`Config` 拆分 LAN/WAN 最小码率、WAN 默认上限；`CodecPreset` WAN 禁用 4:4:4/ProRes/ProRes4444 判断（复用 `canSelectCodec` 风格）；
  - `RemoteDesktop/CaptureEncoder.swift`：WAN 码率改为显式目标而不是公式；`DataRateLimits` WAN 突发 1.5–2.0×；`reconfigure` 支持 WAN 参数；运行期 `applyBitrate/FPS`（`VTSessionSetProperty` 更新 `AverageBitRate`/`DataRateLimits`/`ExpectedFrameRate`，串行在编码队列），先用固定/手动，再由反馈驱动；采集 `minimumFrameInterval` WAN 可试 0.85/fps；`maxInFlightFrames` 保持 2 但 WAN 可调并记录；
  - `RemoteDesktop/WireProtocol.swift`：`ControlMessage` 新增可选字段（如 `streamMode`、`videoUDPPort`、`wanBitrateCap`、`streamReport` 相关字段）；新增 `streamReport` 消息类型；
  - `RemoteDesktop/HostSession.swift`：`hello` 上报 WAN/端口能力；接收 `streamReport`，转给 encoder 调码率；WAN 下强制 `hevcHigh`；`sendCachedKeyframe` 与 `evaluateVideoDispatch` 的 WAN 行为核对（`inflightFrames` 阈值、关键帧补发）；
  - `RemoteDesktop/ClientSession.swift`：每 100–200ms 发 `streamReport`；WAN 模式下若 `awaitingKeyframe` 或网络延迟持续升高则上报；手动直连默认填 Tailscale IP 的辅助展示；
  - `RemoteDesktop/App.swift` / `ContentView.swift`：WAN 开关、档位/码率上限 UI、Tailscale 地址显示（枚举 `utun*` 上的 `100.64/10` 或 `fd7a:…` 地址，仅用于显示/填入直连）；
  - `RemoteDesktop/WireProtocol.swift` 的 `NetworkInterfaces`：识别 Tailscale 地址（或新增单独 helper）；
  - 测试：WAN 档位映射、码率 clamp、禁用规则、`streamReport` 编解码。
- **验收**（【待实测】定稿）：Tailscale 下手动直连，WAN-1080p60 / 8 Mbps 上限能稳定出画；带宽被压到 4 Mbps 时客户端反馈能触发降码率（看 host 目标码率日志变化）；4:4:4/ProRes 在 WAN 模式不可选；UDP 字段未使用时旧路径不变；全部测试通过。
- **风险**：
  - 运行期改 VT 属性可能引起抖动/掉帧 → 实测，必要时只在关键帧边界应用；
  - TCP 队头阻塞仍在，高丢包下体验仍有限（这是 Phase 2 要解决的，不要对 Phase 1 期望过高）；
  - 粗反馈走控制 TCP 若遇到控制包重传，反馈延迟变大 → 有下限保护，Phase 3 换 UDP 反馈。

### Phase 2：UDP 视频通道 MVP（无带宽估计也先跑通）

- **目标**：视频走 UDP，固定码率（用户选 WAN 档位），带分片重组、pacer、帧 deadline 丢弃、基本关键帧请求、TCP 兜底。
- **改哪些文件（新增/修改）**：
  - 新增 `RemoteDesktop/VideoDatagram.swift`：UDP 包头编解码、分片（不透明字节切片）、重组缓冲、超时清理；
  - 新增 `RemoteDesktop/VideoPacer.swift`：token bucket、10ms timer、帧边界整帧丢弃、socket 写回压处理；
  - 新增 `RemoteDesktop/VideoSendQueue.swift`（或并入 Pacer）：待发帧入队、字节/时间上限、enqueue 时间戳；
  - 新增 `RemoteDesktop/UDPVideoTransport.swift`：socket 生命周期、`UDP_HELLO` 握手、与 `HostSession`/`ClientSession` 对接、连接状态与回退；
  - `RemoteDesktop/App.swift`：`Config` 新增 UDP 端口（如 59104，+10 回退）；WAN 配置；
  - `RemoteDesktop/WireProtocol.swift`：`ControlMessage` 新增 `videoUDPPort`/`transportMode`/`connectionID`；`hello` 携带；
  - `RemoteDesktop/HostSession.swift`：UDP socket 绑定、握手鉴权、把 `sendEncodedFrame` 分发到 UDP 或 TCP；UDP 对端状态机（`awaitingKeyframe`、重传/关键帧请求入口）；端口回退；
  - `RemoteDesktop/ClientSession.swift`：UDP 建连/握手、收包重组、按 `frameID` 连续性送入现有渲染路径、UDP 失败/超时回退 TCP；`keyframe` 请求走控制通道或临时 UDP 反馈包（Phase 2 可先走控制通道）；
  - `RemoteDesktop/VideoRenderer.swift`：基本不用改（继续用 `makeSampleBuffer`/显示层）；只需保证输入 `CMBlockBuffer` 由重组缓冲零拷贝包装；
  - `project.yml`：登记新文件。
- **验收**（【待实测】）：Tailscale 0% 丢包下 1080p60 / 8 Mbps 可稳定播放；人为 1% 丢包时缺帧能丢弃并请求关键帧恢复（可能较慢，Phase 3 改善）；UDP 被屏蔽/握手超时 1–2s 内回退 TCP；LAN 老路径无回归；单测覆盖分片/重组/超时/令牌桶/丢弃规则。
- **风险**：
  - Tailscale 上 UDP 端口是否可达、防火墙是否拦截【待实测】；回退必须可靠；
  - 乱序/重复包处理、重组内存上限、恶意包防护（magic/长度/frameLength 上限）；
  - pacer timer 精度与 CPU 占用；socket 缓冲大小需实测；
  - 代码量上升，需要把纯逻辑拆成 `static func`/独立类型以便单测（沿用现有测试约定）。

### Phase 3：反馈闭环（BWE/ABR + NACK/RTX + 每包加密）

- **目标**：WAN 上真正自适应；丢包快速恢复；加密开关可用于 UDP。
- **改哪些文件**：
  - 新增 `RemoteDesktop/VideoFeedback.swift`：UDP 反馈包、ack 位图/接收时间、NACK 列表、keyframeRequest 编解码；
  - 新增 `RemoteDesktop/BandwidthEstimator.swift`：丢包率、RTT/OWD 趋势、app-limited 判断、目标码率决策（纯逻辑可测）；
  - 新增 `RemoteDesktop/DatagramCipher.swift`：每包 AES-GCM、重放窗口，复用 HKDF 通道密钥；`SecurityAuth.swift` 加派生接口或新通道名；
  - `RemoteDesktop/HostSession.swift`：收反馈包、调用估计器、`retransmit` 队列/历史缓冲、NACK 响应（冷却/预算/超过 deadline 不重传）、关键帧请求限频（随 RTT）；
  - `RemoteDesktop/CaptureEncoder.swift`：把估计器目标码率/帧率应用到 VT（接 Phase 1 的 `applyBitrate/FPS`），WAN 下限/上限；
  - `RemoteDesktop/ClientSession.swift`：生成反馈包、检测空洞发 NACK、重组超时发 keyframeRequest、显示新指标；
  - `RemoteDesktop/VideoPacer.swift`：按目标码率调整 pacing 速率、重传包低优先级/预算；overuse 时降 pacing 系数；
  - 测试：BW 估计器（固定输入序列输出预期目标）、NACK 冷却、重放窗口、反馈包编解码。
- **验收**（按 §4.10 损伤矩阵）：1% 丢包/80ms 下 NACK 恢复在 deadline 内；带宽阶跃下降 2s 内收敛；开启加密开关后行为一致且无明文 payload；长跑 30 分钟无内存增长/队列不泄。
- **风险**：
  - 带宽估计振荡（尤其 Wi-Fi/突发丢包）→ 参数保守、加 hold（降后短时间不升）、按实测调；
  - NACK 风暴/重传放大 → 包数/预算/冷却上限；
  - 加密与 RTX 的 nonce 复用要设计对（推荐 RTX 新 seq 重加密）；
  - 反馈包丢失导致的估计空窗 → 用上次窗口/超时降级。

### Phase 4：FEC、音频与编码器细化实验

- **目标**：补齐高丢包/高 RTT 场景与音视频带宽。
- **内容**：
  - FEC：在 NACK/RTX 之后评估（如每帧/每组 XOR 奇偶包、或 Reed-Solomon）；高丢包（>3–5%）且 RTT 大时优先；低丢包时关闭避免带宽浪费；
  - 音频：实测 PCM 实际码率；若占比高，改 Opus（~64–128 kbps，AudioToolbox 编码）并可走 UDP 高优先级队列，或保留独立 TCP（不 HOL 视频）但降到低码率；
  - 编码器实验：`MaxFrameDelayCount=1`（HEVC 4K）对照、GOP 5–10s、低延迟码率控制对照（HEVC 目前有代码注释说更慢，可复测）、采集余量 0.85/fps、`queueDepth` 6、视频范围/色彩兼容性；每项都按实测数据决定是否保留；
  - 可选：分辨率慢速降级（极低码率）、更细的帧率阶梯。
- **验收**：每个实验有前后对比数据（p50/p95/p99、丢帧、IDR 占比、CPU）；只保留有净收益的。
- **风险**：实验项多，避免同时改多个变量导致无法归因（一次一项）。

### Phase 5（可选）：公网直连

- 如果脱离 Tailscale 也要跨网：需要 ICE/STUN/TURN（或 relay）、强制每包加密与身份校验、NAT 映射保活；可评估 QUIC 或复用 Tailscale 作为推荐通道。首期不做，不在本文展开。

---

## 附：关键数字速查

- 当前码率公式：`pixelRate × bitsPerPixel`，夹在 `25–320 Mbps`（`CaptureEncoder.swift:710-717`，`App.swift:547-564`）。
- 默认档位：`native`（4K）+ `hevc444` → 3840×2160×60×0.22 ≈ **109.5 Mbps**（`App.swift:728-730,891-892`）。
- 提交侧背压：`maxInFlightFrames = 2`（`CaptureEncoder.swift:212-221`）；每对端 `inflightFrames >= 2` 丢 P 帧（`HostSession.swift:1035-1070`）；两者都基于本地完成，不感知 WAN 排队。
- 关键帧：HEVC 3s / ProRes 1s（`App.swift:721-726`、`CaptureEncoder.swift:756-780`）。
- `DataRateLimits`：`[4×码率字节/秒, 0.5s]`（`CaptureEncoder.swift:196-221`）。
- 帧传输串行化时间（1 MB 帧，仅按瓶颈码率算，【推断】）：4 Mbps→2000ms、8→1000ms、12→667ms、16→500ms、25→320ms。
- WAN 档位建议：HEVC Main 4:2:0，1080p30/60、1440p30/60；阶梯 4/8/12/16 Mbps；起始 4 Mbps；默认上限 8/12/12/16 Mbps（全部【待实测】校准）。
