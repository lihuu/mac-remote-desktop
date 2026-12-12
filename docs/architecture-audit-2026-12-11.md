# Mac Remote Desktop 架构与性能审计（只读分析，2026-12-11）

> 审计对象：`~/git/mac-remote-desktop`，`main` @ `aaced4d`（工作区干净，本次**未改动任何代码、未执行任何 git 写操作**）。
> 审计方式：先读 `AGENTS.md` / `README.md` / `docs/superpowers/**` 建立设计意图，再逐文件通读 `RemoteDesktop/` 下 14 个源文件（11,374 行）与 `MacRemoteDesktopTests/` 的 2 个测试文件（2,428 行）。
> 结论全部落在 `文件:行号`、SDK 头文件事实或本机实测数据上；没有把握的一律标 **推断** 或进「需实验验证」。

## 0. 证据等级（下文用这些标记）

| 标记 | 含义 |
|---|---|
| `代码` | 静态阅读代码得出，行号可核对 |
| `API` | macOS SDK 头文件事实（`MacOSX27.0.sdk`，`sw_vers` = macOS 27.3） |
| `实测A` | 本机 **Apple M4 Pro / macOS 27.3 / 2026-12-11** VideoToolbox 独立会话、合成画面（非真实桌面内容） |
| `实测B` | `README.md` 2026-11-27 实机记录：MBP M4 Pro ↔ Mac mini M6，真实桌面、真实链路 |
| `推断` | 由代码/数据推理，未实测 |

### 实测A 数据表（本机 M4 Pro，VideoToolbox 单会话，合成画面）

| 编码 | 分辨率 | 提交节奏 | 回调/提交 | 单帧吞吐上限 | 平均帧大小 |
|---|---|---|---|---|---|
| HEVC Main 8bit | 3840×2160 | 120fps 匀速 3s | 360/360 | **106 fps**（≈9.4ms/帧） | 0.05 MB（合成） |
| HEVC Main444 8bit | 3840×2160 | 尽快 | 120/120 | **105 fps** | 0.12 MB |
| HEVC Main 8bit | 2560×1440 | 尽快 | 120/120 | **211 fps**（≈4.7ms/帧） | 0.02 MB |
| ProRes 422 Proxy | 3840×2160 | 尽可能快 | 120/120 | **311 fps**（≈3.2ms/帧） | 0.61 MB（噪声图，最坏） |
| ProRes 422 Proxy | 3840×2160 | 120fps 匀速 | 240/240 | 120（限速，p50=5.2ms） | — |
| ProRes 4444 | 3840×2160 | 60fps 匀速 | 60/60 | p50=**6.5ms** / p95=8.4ms | 帧内，码率不可控 |
| ProRes 4444 | 3840×2160 | 120fps 匀速 | 120/120 | p50=**6.6ms** / p95=7.6ms（≈131 fps 上限） | — |
| ProRes 4444 | 1920×1080 | 60fps 匀速 | 60/60 | p50=**2.7ms**（≈370 fps） | — |

> ⚠️ 这张表是**编码器单项能力**，不是端到端。合成画面远比真实桌面好压，所以是「上限」；`实测B` 的真实桌面 4K HEVC 是 15.9ms/帧（63 fps），落在 9.4–15.9ms 区间内。

### 实测A 附带确认的三条 API 事实

1. `EnableLowLatencyRateControl` 在 `ave.hevc` 上返回 **-12900**（不支持）；`MaxFrameDelayCount = 1` 同样返回 **-12900** —— 也就是说 README 里那条「试 `ave.hevc` + `MaxFrameDelayCount=1`」的待办，**答案是做不到**，不是没试。
2. `ProRes 4444` 命中硬件编码器 `com.apple.videotoolbox.videoencoder.appleproreshw.4444`（`UsingHardwareAcceleratedVideoEncoder = 1`），BGRA 输入可直接编，不需要预先转 4:4:4。ProRes 会话的 supported properties 里**没有** `AverageBitRate` / `DataRateLimits` —— 帧内编码，码率不可控，这是硬约束。
3. `HEVC_Main444_AutoLevel` 与 `HEVC_Main10_AutoLevel` 都能设成功，且 4K 硬解（`RequireHardwareAcceleratedVideoDecoder = 1`）对 Main / Main444 / Main10 均返回可用 —— **4:4:4 硬解没问题，10bit/HDR 在硬件上是通的**（当前只是没做）。

---

# (a) 数据链路总览：每一跳的线程 / 队列模型

## a.1 被控端（Host）

```
WindowServer / GPU
   │  SCStream（queueDepth=4，事件驱动：只在画面变化时出帧）
   ▼
[队列] macrd.capture.encode   serial, .userInteractive          CaptureEncoder.swift:128
   │  ├─ ① 4:4:4 档：Metal 计算内核 BGRA→444f（**同步 waitUntilCompleted**）  :456-467, :700-701
   │  └─ ② VTCompressionSessionEncodeFrame（异步提交，不等待）      :473, :516-524
   ▼
[线程] VideoToolbox 内部编码线程 / 媒体引擎（非本进程队列）
   │  输出回调 → CaptureEncoder.deliver()  ← 在 VT 的私有回调队列上执行   :530
   ▼
HostSession.dispatch(frame) → HostTransport.sendVideoFrame()      HostSession.swift:590, :1657
   │  * 注意：CMBlockBufferGetDataPointer 在**调用方线程**同步取指针；真正 send 在下面这条队列
   ▼
[队列] macrd.host.video       serial, .userInteractive            HostSession.swift:814
   │  逐个对端：背压判定 → PacketHeader + Data(bytesNoCopy:) → NWConnection.send
   │  每个对端 inflight ≤ 2 帧；超了丢 P 帧并向编码器请求 IDR        :690-694, :1773-1790
   ▼
TCP 59101（noDelay）

并行支路：
[队列] macrd.host.control     serial, .userInteractive            HostSession.swift:813
   │  JSON 解析（MessageFramer）→ ping/pong、clientInfo、keyframe、键鼠 → InputInjector(CGEvent.post)
   ▼
TCP 59100（noDelay）          文件：TCP 59102 + macrd.host.file（utility，按次建连）

[队列] macrd.host.captureState serial                              HostSession.swift:36
   └─ 采集/编码启停全部串行 + encoderGeneration 代际校验（改这块必须保持"串行+代际"）

[主线程] 轮询类旁路（仅在有对端时启动）
   ├─ ClipboardMonitor：0.25s 轮询 NSPasteboard.changeCount      ClipboardSync.swift:121
   └─ CursorShapeMonitor：1/30s 轮询 CGSCurrentCursorSeed()      CursorShapeSync.swift:37
```

## a.2 主控端（Client）

```
TCP 59101
   ▼
[队列] macrd.client.net       serial, .userInteractive            ClientSession.swift:66
   │  * 控制通道 + 视频接收 + 心跳 + 统计 **共用同一条串行队列**
   │  ① receive 28B header (:961)
   │  ② receive payload → memcpy 进 CMBlockBuffer                  :1112-1170, :1156
   │  ③ CMSampleBufferCreateReady + DisplayImmediately 附件        VideoRenderer.swift:90-130
   │  ④ DispatchQueue.main.async { renderer.enqueue }              ClientSession.swift:1343-1365
   ▼
[主线程] AVSampleBufferDisplayLayer（backing layer of RemoteCanvasView）
   │  isReadyForMoreMediaData 不足 → flush + 请求 IDR                 :1348-1370
   ▼
[GPU] VideoToolbox 硬解 → 合成器 → 显示器

[主线程] 输入：NSView 事件 / CGEventTap → ClientSession.send → [queue] → TCP 59100
[queue] 统计 timer 1s → 主线程 StreamStats                          :1599-1626
```

## a.3 关键定性判断

1. **采集与发送解耦得干净**：大帧发送在 `videoQueue`，鼠标注入在 `controlQueue`，不会出现"发 1.4MB ProRes 卡住鼠标"（`代码`）。
2. **编码与采集没有解耦**：`encode()` 只做异步提交，不等待；但 4:4:4 档的 Metal 转换是 `waitUntilCompleted()`，**把 GPU 同步点插回了采集回调**（`代码` + `API`）。
3. **全链路唯一真正的"队列"是 VT 内部队列**，而它**没有任何上界控制、也不会主动丢帧**（`实测A`：4K@120 提交时 `NumberOfPendingFrames` 涨到 6–7，提交→回调 p50 冲到 64.7ms，360 帧全部被编码，只是排着队）。这是本审计最重要的单点发现。
4. **TCP 语义决定了"过期帧"无法丢弃**：主机侧只能决定"这一帧发不发"，一旦进了 `NWConnection`，就只能按序到达。所以延迟保护必须做在**编码之前**，而不是发送侧。

---

# (b) 结论：按六类分开

每条格式：**位置 → 原因 → 影响范围 → 收益 → 实现成本**。

## B-1 已确认问题

### A1. `DataRateLimits` 单位写错，实际硬上限是目标码率的 **4 倍**

- **位置**：`CaptureEncoder.swift:410-412`
  ```swift
  // 放宽 0.5 秒突发上限到 bitrate/4，避免桌面滚屏/IDR 瞬间被过度压糊
  set(kVTCompressionPropertyKey_DataRateLimits,
      [NSNumber(value: bitrate / 4), NSNumber(value: 0.5)] as CFArray)
  ```
- **原因**：`DataRateLimits` 的语义是「**字节数** + **秒数**」，要求「任意长度为该秒数的连续窗口内，压缩数据总量不超过该字节数」（`API`：`VTCompressionProperties.h:216-227`，原文 "a data size in bytes and a duration in seconds … must not exceed the data size"）。
  现在的值 = `bitrate/4` **字节** / 0.5 秒 = `bitrate/2` 字节/秒 = **`bitrate × 4` bit/秒**。
  注释里想要的是「0.5s 内允许 `bitrate/4` **bit** 的突发」，正确写法应是 `[bitrate/16, 0.5]`（= bitrate/8 字节/秒 = 平均码率本身）或 `[bitrate/8, 1.0]`。
- **影响**：4K60 HEVC 444 的 `bitrate` ≈ 109 Mbps，名义硬上限变成 ≈ **437 Mbps**。滚屏/IDR 瞬间可以冲到 4 倍码率；在千兆有线（实测 ~940Mbps 可用）上单流就可能打满，在 2.5GbE 以下共享链路上会造成队列堆积（bufferbloat）与后续帧延迟尖峰。反过来讲，**今天的"硬上限"其实不生效**，这也是"桌面滚屏时不会糊"的直接原因之一 —— 所以修它要连带看画质取舍。
- **收益**：让码率上限真正可控；为后续按链路能力设限（1GbE / Wi-Fi）提供正确旋钮。
- **成本**：1 行。但**必须先决定取舍**：修成真正的平均码率上限，滚屏瞬间会更糊。建议保留 4 倍突发作为「默认」，另加一个按链路能力选的 `strict` 档，而不是直接改死。

### A2. `maxBitrate = 160 Mbps` 的静默截断，让 4K 高刷的画质按 bpp 直线掉

- **位置**：`App.swift:498`（`maxBitrate = 160_000_000`）+ `CaptureEncoder.swift:358-362`（`bitrate = pixels × fps × bpp`，再 clamp 到 `[minBitrate, maxBitrate]`）
- **原因/算术**：
  | 档位 | 期望码率 | 实际 | 实际 bpp |
  |---|---|---|---|
  | 4K60 HEVC 444（0.22bpp） | 109 Mbps | 109 | 0.22 |
  | 4K120 HEVC 444 | **219 Mbps** | **160** | **0.16（−27%）** |
  | 4K144 HEVC 444 | 263 Mbps | 160 | 0.13（−40%） |
  | 4K60 ProRes4444（2.2bpp） | 1094 Mbps | 不设 AverageBitRate（ProRes 分支跳过，`CaptureEncoder.swift:400`） | — |
- **影响**：一旦放开高刷，HEVC/444 档的画质会在用户毫不知情的情况下掉 1/4 到 1/2，而 UI 上仍然显示"4:4:4 锐利"。
- **收益**：让高刷档位的画质可预期；也避免"开了 120Hz 反而更糊"的困惑。
- **成本**：小。要么把 `maxBitrate` 提到 400Mbps（雷电/10GbE 完全吃得下），要么在 clamp 发生时给用户可见提示（现在的 `publishRunningStatus` 已经在显示 Mbps，可以标红）。

### A3. `.native` 档硬编码 3840 宽：5K/6K/8K 全部缩水；虚拟屏也被 clamp 到 5120×3200

- **位置**：`App.swift:574-577`（`.native: return 3840`）、`CaptureEncoder.swift:199-206`（超过 `profile.maxWidth` 等比缩）、`VirtualDisplay.swift:87-88`（`clampEven` 把宽高夹到 1280–5120 / 720–3200）+ `:95`（descriptor 的 `maxPixelsWide = 5120`）
- **原因**：`maxWidth` 是"采集宽度上限"，`.native` 直接写 3840。
- **影响**：
  - 5K 面板（5120×2880）→ 采 3840×2160，**丢 44% 像素**；6K（6016×3384）→ 丢 59%；8K（7680×4320）→ 丢 75%。
  - 虚拟屏最大只能建 5120×3200，6K/8K **连创建都做不到**（`VirtualDisplay.swift:95` 的 `maxPixelsWide` 是 descriptor 的硬上限）。
  - 而 `CodecPreset.bitsPerPixel` 的码率是按**采到的**尺寸算的，所以 5K 屏幕上"4K 原生"其实是"4K 上采样"，与产品名不符。
- **收益**：真 5K/6K 输出对"看代码/看图表"的文字锐度是质的差别（这也是 ProRes 4444 存在的理由）。
- **成本**：小（`.native` 改成 `Int.max` 或按 `NSScreen` 像素宽自适应 + 同步把虚拟屏 descriptor 的上限提到 8192×4320）。但**会连带触发 A2**（像素多了码率更高）与 VT 的尺寸/level 限制，需要一起设计。

### A4. 物理高刷屏默认被钉在 60fps —— 只有"常驻虚拟屏"才能解锁

- **位置**：`CaptureEncoder.swift:75-87`
  ```swift
  return min(Double(Config.targetFPS), max(displayRefreshRate, 30))   // :86
  ```
  `Config.targetFPS = 60`（`App.swift:495`）。`targetFPS` 只在 `HostSession` 采到常驻虚拟屏时才作为 `preferredMaxFPS` 传入（`HostSession.swift:397-404`）。
- **原因**：没有 `preferredMaxFPS` 时走 `min(60, refresh)`，所以 120Hz ProMotion 物理屏也是 60。
- **影响**：**主场景（物理屏直采）永远拿不到高刷**；README 里"BetterDisplay 切 120Hz 验证帧率天花板"的待办其实受这个逻辑限制。用户在物理 120Hz 屏上看到的是 60fps 推流。
- **收益**：物理高刷屏直接可用（前提是编码器跟得上，见 A5 / E5）。
- **成本**：1 行（无 `preferredMaxFPS` 时用 `displayRefreshRate`，再用 `Config.targetFPS` 作下限保护）。但要配合 A5 的积压保护，否则 4K120 屏会直接把排队延迟推到 60ms+。

### A5. 【最重要】采集→编码之间没有积压控制，也没有丢帧：VT 队列会无限排下去

- **位置**：`CaptureEncoder.swift:450-475`（采集回调）→ `:494-528`（`encode`，只提交不等待）→ `:530`（`deliver`）
- **原因**：整条链路里**没有任何"在途帧计数"**。`stream(_:didOutputSampleBuffer:)` 收到就 `VTCompressionSessionEncodeFrame`；VT 在跟不上时会**排队**而不是丢帧。
- **实测证据（实测A，本机 M4 Pro）**：4K HEVC，按 120fps 匀速提交 3 秒：
  - 360 帧提交 / 360 帧回调 —— **一帧都没丢**；
  - `NumberOfPendingFrames` 峰值 **6–7**；
  - 提交→回调 **p50 = 64.7ms**、p95 = 65.3ms；
  - 实际吞吐只有 **106 fps**。
  → 也就是说：**一旦请求帧率超过编码器能力，多出来的不是"掉帧"，而是"延迟 65ms 的画面排队"**。对远程桌面来说这比掉帧更糟：画面看着是连续的，但手已经慢了 65ms。
- **影响范围**：所有"请求帧率 > 编码器能力"的组合（4K120、4K144、高负载时的 4K90、多对端同时推流）。当前默认 60fps 恰好落在能力线以内，所以这个问题**今天还没有暴露**，但它正是 4K120 的第一道墙。
- **收益**：把"延迟爆炸"变成"确定性掉帧"。这是 4K120 任何方案的前置条件，也是弱机（M1/M2）跑 4K60 时的保护。
- **成本**：中。需要在 `CaptureEncoder` 里加一个 `inFlight` 计数（提交 +1、回调 -1），`inFlight >= N`（建议 2）时**直接丢当前采集帧**并 `requestKeyframe()`。注意与现有 `VideoPeerDispatchState.awaitingKeyframe` 的语义配合（丢帧会破坏参考链，必须同时向 VT 要 IDR，这条机制已经有了：`HostSession.swift:690-694`）。

### A6. 4:4:4 档的 Metal 转换是同步的，且每帧清空纹理缓存

- **位置**：`CaptureEncoder.swift:456-467`（在采集回调里调 `convert`）、`:700-702`
  ```swift
  cmd.commit()
  cmd.waitUntilCompleted()          // :701 —— 采集回调阻塞等 GPU
  CVMetalTextureCacheFlush(textureCache, 0)   // :702 —— 每帧清空
  ```
- **原因**：（1）`waitUntilCompleted` 把 GPU 完成点变成采集回调的同步点，采集→转换→编码无法流水线化；（2）`CVMetalTextureCacheFlush(_, 0)` 每帧把缓存条目全清掉，下一帧 `CVMetalTextureCacheCreateTextureFromImage` 又要重做一次 IOSurface→MTLTexture 的映射（这正是纹理缓存存在的意义）。
- **影响**：4K 每帧多 ~0.5–1ms 的**串行**开销（作者自己实测 0.9ms），并且这 1ms 是"堵在采集队列上"的，不是并行的。4K120 的预算是 8.33ms，这一项就吃掉 10%+，还把 SCK 的 4 个 queueDepth 槽位一起拖住。
- **收益**：让转换与编码重叠，4K60 下把 end-to-end 压 0.5–1ms；4K120 下是必需的。
- **成本**：中（三缓冲 + `addCompletedHandler` + 用信号量限流）。或者走 D3：**让 SCK 直接吐 444f，整条 Metal 路径连同 `pixelBufferPool` 一起删掉**（需实验）。

### A7. UI 上的「编码」耗时漏掉了 4:4:4 的 GPU 转换

- **位置**：`CaptureEncoder.swift:503`（`let stamp = ...` 在 `encode()` 内部，而 `encode()` 是在 `:473` 转换**之后**才被调用）+ `:562`（`let elapsed = nowMicros - timestamp`）
- **原因**：时间戳打在 VT 提交那一刻，`convert()` 的耗时（`CaptureEncoder.swift:464`）完全不在区间内。
- **影响**：4:4:4 档显示的「编码 12ms」实际是「转换 0.9ms + 编码 12ms = 12.9ms」。调优时会被误导去动编码参数，而真正的收益在转换路径上。
- **收益**：指标诚实，调优不跑偏。
- **成本**：极小（把 `stamp` 移到 `stream(_:didOutputSampleBuffer:)` 入口，`:450` 之后）。

### A8. 主控端「FPS」统计的是"组帧成功"，不是"上屏"

- **位置**：`ClientSession.swift:1337`（`frameCount += 1`）发生在 `:1343` 的 `DispatchQueue.main.async` **之前**；而丢帧判定在 `:1348-1370`（`evaluateMainRendererStep` → 不 enqueue 只 flush + 请求 IDR）。
- **原因**：计数器加在"组装完成"这一步。
- **影响**：显示层因为主线程忙/解码器 flush 而丢掉的帧**仍然计入 FPS**。用户看到「FPS 60 / 端到端 17ms」，实际屏幕上可能只有 40 帧在滚动 —— 这正是"卡但指标好看"的经典陷阱。
- **收益**：FPS 变成可信指标，才能判断"是编码不够还是渲染不够"。
- **成本**：小（把计数移到 `step.enqueue` 分支里，并单独记一个 `droppedCount`）。

### A9. 延迟只有"最后一帧的瞬时值"，没有 P50/P95/P99；`clockOffset == 0` 被当作"未同步"哨兵

- **位置**：`ClientSession.swift:1310-1318`（`latency = value` 单样本）、`:1605-1626`（每秒把当前值打包上报）、`:1311`（`if clockOffset != 0`）
- **原因**：（1）`latency` 是一个标量，被每一帧覆盖；UI 每秒采样一次，所以看到的是"采样瞬间那一帧"的延迟，抖动完全不可见。（2）偏移量每次 pong 直接覆盖（`ClientSession.swift:548`），没有平滑。（3）`clockOffset` 恰好算成 0 时会被当成"未同步"而跳过延迟计算。
- **影响**：无法回答"这 17ms 是稳定的还是 5–40ms 在跳"。对"低延迟"这个核心卖点来说，这是最该有却没有的指标。
- **收益**：P95/P99 是判断链路是否健康的唯一手段；也让"雷雳 vs Wi-Fi"的对比有数据支撑。
- **成本**：小（每帧往一个 256 槽环形缓冲里塞一个 `Double`，每秒算分位数；偏移量做 8 次滑动中位数）。

### A10. 主控端每帧一次整帧 `malloc` + 一次整帧 `memcpy`

- **位置**：`ClientSession.swift:1112-1140`（`CMBlockBufferCreateWithMemoryBlock(blockLength: totalLength, flags: assureMemoryNow)` → 每帧新分配）→ `:1142-1170`（多次 `receive` 回调逐段 `memcpy`，`:1156`）
- **原因**：`NWConnection.receive` 只能回 `Data`（内核→用户态这一次拷贝不可避免），但代码又把它 `memcpy` 进一块**新分配**的 `CMBlockBuffer`。
- **影响**：
  - 4K HEVC 每帧 0.1–2MB；ProRes 4444 4K 每帧 ~1.4MB；120fps 时 **约 1.6 GB/s 的额外拷贝** + 每秒 120 次 ≥1.4MB 的堆分配/释放。这不是致命伤（内存带宽足够），但会在 120fps 下贡献可观的 CPU 与分配器压力，并且分配抖动会直接影响帧间隔。
  - 注释"零拷贝"（`:1339`）与实际不符，容易在后续优化时误判。
- **收益**：120fps 下省掉分配抖动与 1.6GB/s 拷贝。
- **成本**：小（预分配 3 块 `CMBlockBuffer` 做乒乓/三缓冲，`memcpy` 保留 —— 因为从 `Data` 到自管内存的那次拷贝躲不掉）。**不要**尝试把 `Data` 的内存直接包成 `CMBlockBuffer`：`Data` 的生命周期与 VT 的持有语义容易出 use-after-free。

### A11. 断流不治：SCStream 中断、显示器拔插、网络切换都只报错，不自动重建

- **位置**：`CaptureEncoder.swift:477-480`（`didStopWithError` → `running = false` + `onError`）、`HostSession.swift:219-221`（`encoder.onError` 直接透给 UI）、`App.swift:1265-1275`（`onDisconnected` 只清 UI 状态）
- **原因**：所有异常路径都是"上报"，没有"重建"。`ClientSession` 里 `wakeTimer`/`wakeAttempts`（`:87`、`:113`）只被 cancel/重置，**从未被安排过** —— 是死代码。
- **影响**：
  - 被控端显示器拔掉/分辨率切换/系统睡眠唤醒 → `SCStream` 停 → 主控端永久黑屏，直到人工重连；
  - 主控端 Wi-Fi 换 AP / 雷雳拔插 → 控制连接 `.failed` → `finish()` → 需要用户手点重连；
  - 这对"无头 Mac mini 当被控端、长期挂机"的主力场景是很实际的痛点。
- **收益**：把"偶发断流"从"必须人工介入"变成"2 秒自愈"。
- **成本**：中（被控端：`didStopWithError` 触发一次带退避的 `scheduleEncoderReload`，注意别和 `encoderGeneration` 打架；主控端：`finish()` 后按 1s/2s/4s 退避重连，上限 3 次）。

### A12. 恒定帧率模式用"重复编码同一帧"实现，代价是全码率空转 + 持有采集缓冲

- **位置**：`CaptureEncoder.swift:266-277`（keepalive timer 每 `1/fps` 重复 encode `latestPixelBuffer`）、`:470-472`（`latestPixelBuffer = inputBuffer` 强引用）
- **原因**：SCK 是事件驱动的（画面不变不出帧），要保持恒定帧率只能自己补帧。
- **影响**：
  - 4K60 打开该开关 = 每秒 60 次完整 4K HEVC 编码，**把整个编码器预算花在重复画面上**（`实测A`：4K HEVC 只有 106fps 余量，等于吃掉一半以上）；带宽也按满码率走。
  - `latestPixelBuffer` 强引用一帧 SCK 输出缓冲；`queueDepth = 4`（`:227`）意味着采集池只剩 3 个槽位。极端情况下（4:4:4 档还持有转换后的池缓冲）会让 SCK 供给吃紧。
- **收益**：静止画面时几乎零成本（见 D7）。
- **成本**：小。

### A13. 帧附件只读了 `status`：`dirtyRects` / `displayTime` / `contentScale` 全部丢弃

- **位置**：`CaptureEncoder.swift:483-489`（`isCompleteFrame` 只取 `SCStreamFrameInfo.status`）；全仓库 `grep -i dirtyrect` 无命中。
- **API 事实**：`SCStreamFrameInfoDirtyRects`（`SCStream.h:442-445`，macOS 12.3+）给出「重绘 + 移动区域的并集，单位像素」；`SCStreamFrameInfoDisplayTime` 是 WindowServer 真正上屏的 mach 时间。
- **影响**：
  - 目前**无法区分**"整屏都变了"和"改了一个字符" —— 两者都是一次完整 4K 编码。打字场景下这是纯浪费（也是 4K 下"每敲一个字延迟 15ms"的原因）。
  - 也**无法测采集延迟**（`displayTime` → 编码开始），所以「端到端」里的采集段至今是黑盒。
- **收益**：`displayTime` 能把端到端拆成"采集/编码/网络/解码"四段（测量体系的关键缺口）；`dirtyRects` 是应用层增量更新的前提（但不建议现在做，见 C-否定项）。
- **成本**：`displayTime` 极小（读附件、记一个数）；`dirtyRects` 只统计不实现也很小。

### A14. 全链路固定 BT.709、8bit、无 HDR —— 广色域与 HDR 内容在主控端被压掉

- **位置**：`CaptureEncoder.swift:396-398`（编码器色彩标签硬写 709）、`:630-635`（Metal 转换的输出附件写 709，kernel 内部用 709 系数）、`VideoRenderer.swift:66-71`（ProRes 格式描述也写 709）；全仓库无 `colorSpaceName` / `captureDynamicRange` / 10bit 像素格式。
- **原因**：`SCStreamConfiguration.colorSpaceName` 未设置 → 默认 sRGB；`captureDynamicRange` 未设置 → 默认 SDR（`API`：`SCStream.h:388-398`，macOS 15+ 才有 HDR 选项）。
- **影响**：
  - P3 屏上的广色域内容（照片、渐变、部分 App 的图标）在采集阶段就被裁到 sRGB，主控端看到的是**降饱和**画面；
  - HDR 内容（HDR 视频、HDR 照片）被 tone-map 成 SDR，高光细节丢失；
  - 而 `实测A` 已证明 **Main10 4K 硬编+硬解都可用**，所以这不是硬件不支持，是没做。
- **收益**：对"高画质"定位是实质性提升（尤其 ProRes 4444 档本来就冲着"无色度损失"去）。
- **成本**：中大。要同时改：采集像素格式（10bit 420/444）、Metal kernel（r10/rg10）、VT profile（Main10）、色彩标签与 mastering metadata、`CMVideoFormatDescription` 扩展、显示层 HDR 附件、以及一条"对端不支持就回落 8bit"的协商。**不建议一步到位**，建议先做 P3（sRGB→Display P3 色彩标签 + 显示层 `wantsExtendedDynamicRangeContent=false` 但保留宽色域），HDR 再单独立项。

### A15. 没有客户端能力协商：靠用户手选编码档位 + 一个"是不是雷雳"的开关

- **位置**：`WireProtocol.swift:36-96`（`ControlMessage` 没有任何 caps 字段）、`ClientSession.swift:380-388`（`clientInfo` 只带像素宽高/scale/constantFPS）、`HostSession.swift:76-87`（`resolvedCodec` 只用 `allPeersUseBridge` 判定）
- **影响**：
  - 主控端能不能解 Main444 / Main10 / 能不能吃 4K120，被控端完全不知道；
  - `ProRes 4444` 的保护是"接口名/169.254 前缀"启发式（`HostSession.swift:1052-1067`），USB-C 直连但手工配了 `en*` 地址时会被误判为非雷雳而禁用；1GbE 与 10GbE 也无法区分。
  - 多客户端异构（一台 4K120 + 一台 iOS 1080p）时，只能按**最弱**的那个走（`allPeersUseBridge`）。
- **收益**：iOS 客户端与多客户端场景的前置条件；也避免"用户选了 444，客户端解不动"的黑屏。
- **成本**：中（`hello`/`clientInfo` 加一个 `caps` 位图 + `HostSession.resolvedCodec` 改成"取所有对端能力的交集"）。

### A16. 遗留死代码会误导后续维护

- **位置**：`ClientSession.swift:87, 113`（`wakeTimer`/`wakeAttempts` 只被 cancel/重置，从未被安排 —— 那段「唤醒重试」从没实现过）、`ClientSession.swift:1082, 1172`（`hadDropBefore` 恒为 `false`）、`WireProtocol.swift:282-295`（包头注释写 26 字节，实际 `Config.headerSize = 28`，见 `App.swift:492`）、`WireProtocol.swift:301-306`（`fragIndex`/`fragCount` 在 TCP 路径恒为 0/1，仍占 4 字节）。
- **影响**：`AGENTS.md` 自己警告过一次（「不要照注释去实现 UDP 逻辑」），但它点名的 `FrameAssembler` / `VideoPacketizer.videoPackets` **在当前代码里已经不存在**（全仓库 `grep -rn "FrameAssembler\|videoPackets"` 零命中，连测试里也没有）—— 文档与代码双向漂移，最容易让下一个维护者照着不存在的路径改。
- **收益**：降低后续改动的误改概率（尤其 iOS 复用 `WireProtocol` 时）。
- **成本**：小，但属于纯清理，建议单独一个 commit。

### A17. 切档位/换编码时重建整条 `SCStream`，而不是 `updateConfiguration`

- **位置**：`HostSession.swift:310`（`scheduleEncoderReloadOnStateQueue`：先 `encoder.stop()` 再 `Task { encoder.start(...) }`）、`CaptureEncoder.swift:146-175`（`start` 每次重新 `SCShareableContent` + 新建 `SCStream` + 新建 `VTCompressionSession`）
- **API 事实**：`SCStream.updateConfiguration(_:completionHandler:)` 从 macOS 12.3 就有（`API`：`SCStream.h:526-532`），可以在不重建采集流的情况下改宽高/帧率/像素格式。
- **原因**：`switchProfile` / `switchCodec` / `applyClientInfoIfNeeded` / `refreshCaptureForDisplayChange` 全部走"整条重启"（`HostSession.swift:497` / `:509` / `:517` / `:530`），并且还额外 `sleep 150ms` 等虚拟屏稳定。
- **影响**：4K→2K 切档 = `SCStream` 停 → 重建 → 首帧 = 用户看到约 150–400ms 的黑屏 + 一次强制 IDR；同时 WindowServer 侧的采集管线被完整拆建一次。**这不是延迟问题，是体验问题**，而且"边工作边调档"时反复触发。
- **收益**：分辨率/帧率切换变成"画面连续变化"，无黑屏；编码切换仍需重建 VT（无法避免），但采集流可保留。
- **成本**：中（要处理 `updateConfiguration` 后 `captureWidth/Height`、`pixelBufferPool`、VT 会话尺寸的时序一致性；4:4:4 档还要同步重建池）。

### （附）采集配置体检：哪些是对的

审计里容易只写问题，这里明确列出**已经做对、不要动**的部分：

| 配置 | 位置 | 评价 |
|---|---|---|
| `contentRect × filter.pointPixelScale` 算像素尺寸 | `CaptureEncoder.swift:192-198` | ✅ 正确避开了"按点采集"这个经典坑（4K 缩放显示时最容易踩），是本项目采集锐度的关键 |
| `captureResolution = .best` | `:223` | ✅ 与"要原生像素"的目标一致 |
| `.hevcHigh` 用 `420f` 而不是 BGRA | `:231` | ✅ VT 可直接吃，省掉 2/3 的采集带宽与一次转换 |
| `showsCursor = false` + 客户端本地光标 + 形状同步 | `:237`、`CursorShapeSync.swift` | ✅ 很好的取舍：光标 0ms 跟手，且**光标移动不产生帧**，白赚一大块带宽 |
| `minimumFrameInterval` 按实际刷新率算 | `:225` | ✅ 正确，但注意它是"上限"不是"目标"（SCK 事件驱动，见 E9） |
| `scalesToFit = true` 且宽高已等比 | `:235` | ✅ 无副作用（`preservesAspectRatio` 不设也不影响，因为两维都已按比例算好） |
| `queueDepth = 4` | `:227` | ⚠️ 60fps 合理，120fps 偏深且不可动态调整（B7） |
| 未设 `shouldBeOpaque = true` | — | ⚠️ 小优化：显示捕获恒为不透明，设它可让 WindowServer 少做一次 alpha 合成（`API`：`SCStream.h:355`，macOS 14+） |

## B-2 潜在性能瓶颈

> 这些是"当前不痛、上高刷/弱机/多端就痛"的项。

### B1. 编码器是全局天花板：4K HEVC 63–106 fps

- **位置**：`CaptureEncoder.swift:326-416`（编码器创建与参数）
- **数据**：`实测A` 合成画面 9.4ms/帧（106fps）；`实测B` 真实桌面 15.9ms/帧（63fps）。2K 为 4.7–9.3ms。
- **影响**：4K60 是安全的；4K90 在真实桌面内容下会掉到 63fps 附近（此时若无 A5 的保护，就会变成排队延迟）；4K120 无论怎么调都做不到（见 d 节）。
- **收益**：认清天花板，就不会把时间花在"优化网络去救 4K120"上（网络只占 0.8ms）。
- **成本**：不适用（这是约束，不是缺陷）。

### B2. 每帧一次主线程往返 + `isReadyForMoreMediaData` 查询

- **位置**：`ClientSession.swift:1343-1365`
- **原因**：`DispatchQueue.main.async` 一帧一次，在主线程上做 `renderer.status` / `requiresFlushToResumeDecoding` / `isReadyForMoreMediaData` 判断后 `enqueue`。
- **影响**：60fps 时约 60 次/秒，可忽略；**120fps 时 120 次/秒**，而主线程同时还要跑 SwiftUI 重绘、浮窗（每秒一次）、鼠标事件（1000Hz）。任何一次主线程卡顿 > 8.3ms 就会触发 `evaluateMainRendererStep` 的 `flush + 请求 IDR`（`:1259-1281`），4K 的 IDR 是普通帧的数倍大小 → 雪崩。
- **收益**：高刷下把渲染路径从主线程挪开（或至少减少每帧的判断成本）。
- **成本**：中高（`AVSampleBufferDisplayLayer` 的线程亲和性没有官方承诺，需要一个专用串行队列 + 实测）。**先做 F4 实验再决定**。

### B3. 多对端时串行发送 + 加密路径每对端整帧拷贝

- **位置**：`HostSession.swift:1657-1790`（`videoQueue.async` 内 `for (id, peer) in targets`）、`:1727`（`Data(bytes: ptr, count: byteLength)` 在加密分支）
- **影响**：默认（不加密）是 `Data(bytesNoCopy:)` 零拷贝（`:1757`），成本可忽略；**一旦开启「加密传输」**，每个对端一次全帧拷贝 + AES-GCM，4K120 ProRes4444 就是 ~1.4MB×120×N 的拷贝 + 加密。
- **收益**：加密场景下的 CPU 与延迟。
- **成本**：中（加密可改为"每帧加密一次、多对端共享密文"，但当前 `SessionAESGCMCipher` 的 nonce 是按 channel 递增的，需要改成显式 nonce 才能共享）。

### B4. 控制通道每个鼠标事件一次 JSON 编码

- **位置**：`ClientSession.swift:415-427`（`sendOnQueue` → `ControlMessageCodec.frameEncrypted` → `JSONEncoder().encode`）
- **影响**：`uncoalescedMouse` 打开时是 1000Hz，即每秒 1000 次 JSON 编码 + 1000 次 `NWConnection.send`。单次成本约几十 µs，合计几个 % CPU，且全部在 `macrd.client.net` 队列上 —— **和视频接收共用同一条队列**（`ClientSession.swift:66`），高刷下会与视频组帧互相挤占。
- **收益**：小到中。
- **成本**：小（`Msg.mouse` 走一条 20 字节的定长二进制；或把视频接收拆到独立队列）。

### B5. TCP 队头阻塞 + 「最多 2 帧在途」= 最坏累积延迟可以直接算出来

- **位置**：`HostSession.swift:690-694`（`inflightFrames >= 2` 才丢帧）、`:1773-1790`（`send` 完成回调才 -1）
- **算术**：最坏延迟 ≈ `2 × 帧字节 / 链路带宽`。
  | 场景 | 帧大小 | 2 帧在途 / 1GbE | / 100Mbps |
  |---|---|---|---|
  | 4K60 HEVC 444（109Mbps） | ~230 KB | ~4 ms | ~37 ms |
  | 4K60 ProRes4444（~660Mbps） | ~1.4 MB | ~23 ms | ~230 ms |
  | 4K120 ProRes4444（~1.3Gbps） | ~1.4 MB | 链路已满 → 排队 | 不可用 |
- **影响**：雷雳/10GbE 下完全不是问题（这也是当前设计的正确取舍）；一旦跑到千兆共享链路或 Wi-Fi，2 帧在途本身就构成 20–230ms 的延迟地板。
- **收益**：为"千兆/弱网"档位提供依据。
- **成本**：小（按 `route` 判定链路后把 inflight 上限降到 1；4K120 也必须降到 1）。

### B6. 采集像素格式带来的带宽差：420f 2.0GB/s vs BGRA 4.0GB/s（4K120）

- **位置**：`CaptureEncoder.swift:229-234`
  - `.hevcHigh` → `420f`（每像素 1.5B）
  - `.hevc444` / ProRes → `32BGRA`（每像素 4B）
- **影响**：4K120 时 420f 是 1.99 GB/s，BGRA 是 3.98 GB/s，再叠加 Metal 读 BGRA + 写 444f（≈3 GB/s）。M4 Pro 的 ~273GB/s 吃得下，但这是"白白多花一倍带宽"，而且 IPC/功耗都会上去。
- **收益**：如果 SCK 能直接出 444f（F1），hevc444 档可以整条去掉 BGRA 与 Metal 转换。
- **成本**：取决于 F1 的结论。

### B7. `queueDepth = 4` + 串行回调，在 4:4:4 档会变成 4 帧的隐性缓冲

- **位置**：`CaptureEncoder.swift:227`（`queueDepth = 4`）、`:128`（`queue` 串行）、`:456-467`（回调内同步转换）
- **影响**：SCK 的 4 个槽位是"采集侧缓冲"。60fps 下 4 帧 = 66ms 的潜在积压；只有在消费端阻塞时才会真的堆满 —— 而 A6 的 `waitUntilCompleted` 恰好就是那个阻塞点。**这两条要一起修**。
- **收益**：4:4:4 档的延迟抖动。
- **成本**：小（`queueDepth` 降到 2–3 + 修 A6）。

### B8. 主控端「视频接收 / 控制 / 心跳 / 统计」共用一条串行队列

- **位置**：`ClientSession.swift:66`（`queue`），视频 `receive` 回调、ping timer、stats timer 全在这条队列
- **影响**：大帧接收期间，pong 的发出会被排在若干 `receive` 回调之后（每个回调很短，量级是几十 µs 到几百 µs）。后果是**时钟偏移估计带抖动** → 延迟显示跳动（与 A9 叠加）。
- **收益**：延迟测量稳定性。
- **成本**：小（视频接收拆独立队列），但要小心 `format`/`awaitingKeyframe` 的跨队列状态。

## B-3 未覆盖场景

| 编号 | 场景 | 现状（位置） | 影响 |
|---|---|---|---|
| C1 | **5K / 6K / 8K** | `.native` 上限 3840（`App.swift:576`）；虚拟屏上限 5120×3200（`VirtualDisplay.swift:95`） | 面板像素被丢弃；6K/8K 虚拟屏创建不出来 |
| C2 | **HDR / 10bit / P3 广色域** | 无任何相关代码（A14） | 广色域降饱和、HDR 丢高光 |
| C3 | **多显示器** | 只采 `preferredDisplayID ?? 主屏 ?? 第一个`（`CaptureEncoder.swift:63-77`）；输入按单显示器 `CGDisplayBounds` 映射（`HostSession.swift:1846-1880`） | 双屏用户只能看主屏；不能拖动窗口跨屏看 |
| C4 | **音频** | `capturesAudio = false`（`CaptureEncoder.swift:238`），协议无音频消息 | 远程看视频/开会没声音 |
| C5 | **广域网 / 公网** | `NWParameters(tls: nil, ...)`（`HostSession.swift:885`、`ClientSession.swift:176/740`）；加密是可选的 AES-GCM（默认关，`App.swift` 里的 `encryptTransport`）；无 FEC/NACK/拥塞控制 | 上公网既无 TLS 也无丢包恢复；TCP 在长肥管道上会被 RTT 拖死 |
| C6 | **iOS 客户端** | 见下方"复用面" | 需要一层平台抽象 |
| C7 | **热插拔 / 睡眠唤醒 / 网络切换自愈** | 无（A11） | 必须人工重连 |
| C8 | **异构多客户端** | 按"全部对端都走雷雳"一刀切（`HostSession.swift:76-87`） | 一台弱端把所有人拖到同一档 |

### C6 细节：iOS 复用面（哪些能直接用、哪些必须替换）

| 文件 | 可复用性 | 说明 |
|---|---|---|
| `WireProtocol.swift`（467 行） | **几乎全可复用** | 纯 `Codable` + `Data`/`CMBlockBuffer` 工具，零 AppKit 依赖。只有 `NWError.isAddressInUse` 等小工具是 macOS 语义。 |
| `SecurityAuth.swift`（796 行） | **可复用** | 只用 `CryptoKit`（Curve25519 / Ed25519 / HKDF / AES-GCM），iOS 全有。 |
| `ClientSession.swift`（1630 行） | **60% 可复用** | 网络/时钟/组帧/统计与平台无关；但 `import AppKit`、`NSCursor`、`NSPasteboard`（`ClipboardMonitor`）需要抽象成协议。`NSEvent.ModifierFlags.rawValue` 在 iOS 上没有对应物，键盘 flags 必须改成自定义位图（协议层已经在传 `UInt64`，所以只改两端映射即可）。 |
| `VideoRenderer.swift` | **30% 可复用** | `AVSampleBufferDisplayLayer` 在 iOS 存在，`VideoSampleFactory`/`VideoFormatBuilder` 可直接用；`RemoteCanvasView`（NSView + NSEvent + CGEventTap + NSCursor）、`SystemHotkeyCapture`（CGEventTap）必须重写（iOS 用 UIKit 手势 + 自己的快捷键面板）。 |
| `HostSession` / `InputInjector` / `VirtualDisplay*` / `CursorShapeSync` | **不可复用** | CGEvent 注入、CGVirtualDisplay、`CGSCurrentCursorSeed` 全为 macOS 私有能力。iOS 端只做客户端，不做被控端，这块正好不需要。 |
| `FileTransfer.swift` | **部分** | 传输协议可复用，"拖进访达窗口"的落点逻辑（`NSPasteboard`/Finder）需要换成 iOS 的 Files/分享面板。 |

> 结论：iOS 客户端的工作量集中在 **视图/输入层重写 + 平台抽象**，协议与安全层可以直接吃。当前最大的耦合是 `ClientSession` 里混着 `NSCursor`/`NSPasteboard` 与视图耦合（`onCursorShape`、`attach(layer:)`），建议先把这三处抽成协议（`CursorPresenting` / `PasteboardSyncing` / `VideoSurface`）。

## B-4 可选优化

| 编号 | 做法 | 位置 | 收益 | 成本 |
|---|---|---|---|---|
| D1 | **读 `NumberOfPendingFrames` 并据此丢帧**（VT 官方只读属性，`API`：`VTCompressionProperties.h:86-92`）。积压 ≥2 时直接丢弃当前采集帧 + `requestKeyframe()` | `CaptureEncoder.swift:494-528` | 把 4K120 的 65ms 排队延迟变成 <20ms（代价是掉帧）；同时把该值上报 UI | 小-中 |
| D2 | 主控端 block buffer 乒乓/三缓冲复用 | `ClientSession.swift:1112-1170` | 去掉每秒 120 次 MB 级分配 | 小 |
| D3 | **让 SCK 直接输出 `444f`**，删掉 Metal 转换与 BGRA 路径 | `CaptureEncoder.swift:229-234, 456-467, 616-710` | 4:4:4 档省 0.9ms/帧 + 省 4GB/s 采集带宽 | 小（**先做 F1 实验**，若 SCK 不支持就作废） |
| D4 | Metal 转换改三缓冲 + `addCompletedHandler`，去掉 `waitUntilCompleted` 与 per-frame `Flush` | `CaptureEncoder.swift:696-705` | 转换与编码重叠 | 中 |
| D5 | 统计体系补齐：上屏 FPS / 丢帧数 / P50-P95-P99 / 在途帧 / 编码积压 / 采集段耗时（`SCStreamFrameInfoDisplayTime`） | `ClientSession.swift:1599-1626`、`ContentView.swift:716-770`、`CaptureEncoder.swift:483-489` | 让所有后续优化可被验证 | 中 |
| D6 | 4K120/单帧 >1MB 场景把 `inflight` 上限从 2 降到 1 | `HostSession.swift:690` | 少一帧的排队延迟（4K120 ProRes 省 ~8.6ms） | 小 |
| D7 | keepalive 从「按目标帧率重复编码」改成「静止时 1Hz 心跳帧」（或只在"新对端接入 + 静止"时补一帧） | `CaptureEncoder.swift:249-279` | 静止画面下 CPU/带宽归零 | 小 |
| D8 | `.native` 上限按显示器像素自适应（+ 虚拟屏 descriptor 上限提到 8192） | `App.swift:574-577`、`VirtualDisplay.swift:87-88, 151-152` | 真 5K/6K | 小-中（连带 A2） |
| D9 | `DataRateLimits` 修正 / 分档 | `CaptureEncoder.swift:411-412` | 码率可控 | 1 行（需取舍） |
| D10 | 主控端改 `VTDecompressionSession` + 自绘 | 新代码 | 可控/可测/可插后处理 | **大，不建议现在做** |

### 明确「不值得做」的项（理由比做法更重要）

1. **应用层增量更新（拿 `dirtyRects` 做 tile 编码）** —— **现在不值得**。
   - 原因：VT/ProRes 都没有"部分帧"接口（`API`：`kVTCompressionPropertyKey_*` 里没有 ROI/局部编码，`API` 见 `VTCompressionProperties.h` 的 supported properties 列表），要做只能另起一条"tile 用 JPEG/HEVC-intra 单独编、客户端合成"的路径 —— 那就放弃了硬解零拷贝与现有一切。
   - 而且收益被高估了：`showsCursor = false`（`CaptureEncoder.swift:237`）意味着**光标移动根本不产生帧**，所以"大量小变化"里最大的一块已经免费优化掉了。打字/小面积重绘确实是"整帧 4K 编码"，但这些场景帧率只有几 fps，延迟预算宽松。
   - 真正会受益的是"低带宽 + 高分辨率文本编辑"，那更像 VNC 的战场，不是本项目"雷电 + 高画质"的定位。
   - 若将来为 iOS/弱网做，优先做的是**降分辨率 + 降帧率**（D8/协商），而不是增量更新。
2. **回退到 UDP + FEC/NACK** —— 不值得。当前 TCP 在雷电/10GbE 上实测网络只占 0.8ms（`实测B`），UDP 会引入乱序重排、参考链断裂、NACK 往返，换来的是"丢包时更优雅"——而目标场景不丢包。
3. **自绘 Metal 解码渲染替换 `AVSampleBufferDisplayLayer`** —— 除非要做 HDR 或局部合成，否则纯亏（要自己管解码器/色彩/垂直同步）。
4. **把控制通道换成二进制协议** —— 收益几个 % CPU，改动面却横跨协议、两端、测试（`AGENTS.md` 明确要求改协议四处同步）。除非要做 8K 鼠标/触控笔。
5. **多码率阶梯 / ABR** —— 目标场景（点对点直连、无他人竞争）不需要 ABR；需要的是"链路类型 → 固定档位"的映射（B5/D6）。

## B-5 硬件或系统固有约束

| 编号 | 约束 | 证据 |
|---|---|---|
| E1 | **VT 没有 ROI / 部分帧编码**，硬件编码器只吃整帧 | `API`：`VTCompressionProperties.h` 的 supported property 列表无任何 ROI 键 |
| E2 | `ave.hevc` **不支持** `EnableLowLatencyRateControl`（-12900）与 `MaxFrameDelayCount`（-12900） | `实测A`；README 的待办因此无解 |
| E3 | ProRes 会话**不支持** `AverageBitRate` / `DataRateLimits` → 帧内编码码率不可控 | `实测A`（supported properties 里没有这两个键） |
| E4 | ProRes 4444 4K 的码率量级 ~0.66Gbps@60fps、**~1.3Gbps@120fps** → 只有雷电/10GbE 能承载 | Apple 官方 ProRes 数据率表（3840×2160@29.97 ≈ 339Mbps）线性外推 + `实测A` 的单帧耗时；**注：这是规格外推，需 F3 实测** |
| E5 | 4K HEVC 编码 63–106 fps 是**硬件天花板**（M4 Pro） | `实测A` + `实测B` |
| E6 | TCP 有序可靠 → 队头阻塞不可消除（除非换传输） | 设计选择 |
| E7 | `AVSampleBufferDisplayLayer` 是黑盒：不能插后处理、不能局部更新、不暴露解码耗时 | `API` |
| E8 | `CGVirtualDisplay` 是私有 API（ObjC runtime 调用），系统更新可能失效 | `VirtualDisplay.swift:83-90` 已做失败回滚，但仍是风险 |
| E9 | SCK 事件驱动：画面不变不出帧（没有"恒定帧率"选项），所以 keepalive 只能自己补 | `API` + 现有实现 |
| E10 | HEVC 参考链对丢帧极敏感：丢一个 P 帧必须等 IDR，否则花屏/错配 | 现有 `shouldAcceptDecodedFrame`（`ClientSession.swift:1241-1252`）已按此设计 |

## B-6 需实验验证（按"信息量/成本"排序）

| 编号 | 实验 | 怎么做 | 决定什么 |
|---|---|---|---|
| **F1** | **SCK 能否直接输出 `444f`**（`kCVPixelFormatType_444YpCbCr8BiPlanarFullRange`） | 把 `CaptureEncoder.swift:233` 的 `32BGRA` 换成 `444f`，`start()` 里跑一次，看回调是否出帧、`CVPixelBufferGetPixelFormatType` 是否被接受；不行就试 `xf44`（10bit 444） | D3 是否能把整条 Metal 路径删掉（收益最大、成本最低的一次实验） |
| **F2** | 真实桌面内容下 4K120 HEVC 的稳态帧率 + `NumberOfPendingFrames` | 在 App 里每帧读 `VTSessionCopyProperty("NumberOfPendingFrames")` 打到日志，跑 1 分钟真实办公负载 | 4K90/4K120 的"是否可行"结论（我的合成数据只是上限） |
| **F3** | ProRes4444 4K120 双机端到端 | 雷电桥 + 120Hz 常驻虚拟屏，测 p50/p95 端到端与掉帧 | 4K120 唯一现实的组合是否真的成立 |
| F4 | 主线程 enqueue 的抖动 | Instruments：Time Profiler + Core Animation，看 `ClientSession.render` 主线程块与 `CA::Transaction::commit` | B2 是否值得改（拆队列 vs 保持主线程） |
| F5 | 加密路径 CPU | 4K60 ProRes4444 + 加密开关，看被控端 CPU 与端到端 | B3 的优先级 |
| F6 | 雷电桥真实吞吐 | `iperf3` over `bridge0`（两台机器） | 4K120 ProRes4444 的带宽余量（E4） |
| F7 | 多对端（2×4K60）串行发送成本 | 两个主控端同时连，看被控端 CPU 与两端延迟 | B3 是否需要在"多对端"时改并行发送 |
| F8 | `dirtyRects` 的真实收益占比 | 统计 1 分钟真实桌面的 dirty area / 全屏面积 分布 | 是否值得为 iOS/弱网做增量更新 |
| F9 | HDR 全链路（SCK `captureDynamicRange` + Main10 + 显示层） | 单独分支做最小闭环（HDR 视频播放器作为内容源） | A14 的第二阶段是否启动 |
| F10 | 1GbE 下 2 帧在途的实测排队 | 强制 `en0` + 限速（`dnctl`/`pfctl`）跑 4K60 ProRes4444 | B5/D6 的"弱网档位"设计 |

---

# (c) 按优先级排序的优化清单

## P0 —— 现在就值得做（收益明确、风险低、不牺牲现有体验）

| # | 动作 | 对应条目 | 预期收益 | 成本 | 风险 |
|---|---|---|---|---|---|
| P0-1 | 修 `DataRateLimits` 单位为「bytes / seconds」，并按链路分档（默认保留 4× 突发，新增 strict 档） | A1 | 让码率上限真正可控 | 1 行 + 一个枚举 | 改死会让滚屏更糊 → 必须分档 |
| P0-2 | 主控端 FPS 改为统计"真正 enqueue 上屏"的帧，并单列 `dropped` | A8 | 指标可信，是后续所有判断的前提 | 小 | 无 |
| P0-3 | 延迟统计补 P50/P95/P99（256 槽环形缓冲）+ 偏移量滑动中位数；`clockOffset` 不用 0 当哨兵 | A9 | 能看到抖动，才谈得上"低延迟" | 小 | 无 |
| P0-4 | 「编码」耗时把 4:4:4 的 Metal 转换算进去（`stamp` 移到采集回调入口） | A7 | 调优不跑偏 | 极小 | 无 |
| P0-5 | 上报 `NumberOfPendingFrames`（+ `inFlight`），仅观测、先不动策略 | D1 前半 | 立刻能回答"是不是在排队" | 极小 | 无 |
| P0-6 | 4:4:4 的 `CVMetalTextureCacheFlush` 去掉（每帧 flush 纯属反模式） | A6 的一半 | 省每帧一次纹理重建 | 1 行 | 需实测确认不引入 stale 纹理（用 CVMetalTexture 的 ARC 持有即可） |

## P1 —— 解锁高刷 / 弱机所需（有条件、需要小设计）

| # | 动作 | 对应 | 收益 | 成本 | 前置 |
|---|---|---|---|---|---|
| P1-1 | **采集→编码积压保护**：`inFlight ≥ 2` 丢当前帧 + 请求 IDR | A5 | 把"65ms 隐形排队"变成"确定性掉帧"，是 4K90/120 与弱机 4K60 的保命符 | 中 | P0-5 的观测先上线，确认阈值 |
| P1-2 | 物理高刷屏跟随 `displayRefreshRate`（保留 `Config.targetFPS` 作下限） | A4 | 物理 120Hz 屏直接可用 | 1 行 | **必须先有 P1-1**，否则 4K 高刷会变成排队 |
| P1-3 | 4:4:4 转换去同步化（三缓冲 + `addCompletedHandler`）；若 F1 通过则直接删掉整条 Metal 路径 | A6 / D3 / D4 | 4K60 省 0.5–1ms；4K120 必需 | 中 / 小 | F1 实验 |
| P1-4 | `inflight` 按链路降到 1（单帧 >1MB 或 4K120） | B5 / D6 | 省一帧排队（4K120 ProRes 约 8.6ms） | 小 | 需要链路类型判定（沿用现有 `bridge*` 判定即可） |
| P1-5 | 断流自愈：`didStopWithError` → 带退避重载；客户端断线 → 3 次退避重连 | A11 | 无头挂机场景不再需要人工干预 | 中 | 注意 `encoderGeneration` 代际 |
| P1-6 | keepalive 改为 1Hz 静止心跳（或仅新对端接入时补水） | A12 / D7 | 静止画面 CPU/带宽归零；不再占用编码器预算 | 小 | 要保证"新客户端秒开"不退化（已有 `cachedKeyframe`，`HostSession.swift:572`） |
| P1-7 | 客户端 block buffer 三缓冲复用 | A10 / D2 | 120fps 下的分配抖动 | 小 | 无 |
| P1-8 | 客户端能力协商（`caps` 位图：codec/444/10bit/HDR/maxFPS/maxRes） | A15 | iOS 与多端异构的前置 | 中 | 协议需四处同步（`AGENTS.md` 有明确要求） |

## P2 —— 值得但可以排后（要配套设计）

| # | 动作 | 对应 | 备注 |
|---|---|---|---|
| P2-1 | `.native` 上限自适应到 5K/6K/8K + 虚拟屏 descriptor 上限提高 | A3 / D8 | 必须和 A2（码率截断）一起改，否则"更高分辨率 = 更糊" |
| P2-2 | 宽色域（Display P3）全链路；HDR 单独立项 | A14 | 先 P3 再 HDR，别一次做完 |
| P2-3 | 主控端渲染路径从主线程移出（需 F4 结论） | B2 | `AVSampleBufferDisplayLayer` 线程模型没有官方保证，风险自负 |
| P2-4 | 多显示器支持（多 `SCContentFilter` + 坐标空间扩展） | C3 | 改动面大（协议 + 坐标 + UI） |
| P2-5 | 音频（`capturesAudio` + 独立音频通道 + 抖动缓冲） | C4 | 与视频同步是独立课题 |
| P2-6 | 控制通道鼠标事件二进制化 / 视频接收拆独立队列 | B4 / B8 | 收益几个 % CPU，属于"顺手优化" |
| P2-7 | 死代码/注释清理（`wakeTimer`、`hadDropBefore`、26 字节包头注释、`fragIndex`） | A16 | 单独 commit，别混在功能里 |
| P2-8 | 分辨率/帧率切换改用 `SCStream.updateConfiguration` 热更新（编码切换仍重建 VT） | A17 | 少一次黑屏与采集管线拆建；需处理宽高/池/会话的时序 |

## 明确「不值得做」（现在）

| 项 | 结论 | 理由（一句话） |
|---|---|---|
| 应用层增量更新 / dirtyRects tile 编码 | **不做** | 要放弃硬解与零拷贝，而 `showsCursor=false` 已经免费干掉了最大的一块"小变化"（光标） |
| 回退 UDP + FEC/NACK | **不做** | 目标场景不丢包，网络只占 0.8ms；换来的是乱序与参考链复杂度 |
| 自绘 Metal 解码渲染 | **不做**（除非做 HDR） | 自管解码/色彩/垂直同步，纯亏 |
| 控制协议全面二进制化 | **不做** | 收益 < 改动面（协议要四处同步 + 单测） |
| ABR 多码率阶梯 | **不做** | 点对点直连，需要的是"链路→档位"映射，不是自适应算法 |
| 把 `AVSampleBufferDisplayLayer` 换成 `VTDecompressionSession` 仅为"能测解码耗时" | **不做** | 用 F4 的 Instruments 就能测，不值得为指标重写渲染层 |

---

# (d) 4K120 / 4K144 可行性分析

## d.1 帧预算

| 目标 | 每帧预算 | 每秒字节（HEVC 444 @0.22bpp 目标） | 每秒字节（ProRes4444） |
|---|---|---|---|
| 4K60 | 16.67 ms | 109 Mbps ≈ 13.6 MB/s | ~660 Mbps ≈ 82 MB/s |
| 4K90 | 11.11 ms | 164 Mbps ≈ 20.5 MB/s | ~990 Mbps ≈ 124 MB/s |
| **4K120** | **8.33 ms** | **219 Mbps（会被 160 截断）≈ 20 MB/s** | **~1.36 Gbps ≈ 170 MB/s** |
| **4K144** | **6.94 ms** | 263 Mbps（截断到 160）≈ 20 MB/s | **~1.63 Gbps ≈ 204 MB/s** |

> ProRes4444 的码率是按 Apple 规格（3840×2160@29.97 ≈ 339 Mbps）线性外推的**推断值**，需 F3 实测；ProRes 422 Proxy 的实测量级是 0.61MB/帧（噪声最坏情况）→ 120fps ≈ 585 Mbps，真实桌面会低得多（规格 45Mbps@30fps → ~180Mbps@120）。

## d.2 逐阶段能不能进预算（4K120，8.33ms）

| 阶段 | 实测/推算 | 进预算？ | 说明 |
|---|---|---|---|
| 采集（SCK 出帧） | 4K 420f 1.99GB/s；BGRA 3.98GB/s | ✅（带宽够） | 但 `queueDepth=4` 意味着"延迟预算"里有最多 4 帧的采集缓冲，必须压到 2 |
| 4:4:4 Metal 转换 | 0.9ms（作者实测）/ 本机同量级 | ⚠️ 串行时吃掉 11% | 同步 `waitUntilCompleted` 时**不可接受**；异步化后可与编码重叠 |
| **HEVC 编码** | **9.4ms（合成）/ 15.9ms（真实桌面）** | ❌ **不可能** | 每帧预算 8.33ms，编码器最小单帧就要 9.4ms → 上限 106fps，真实内容只有 63fps |
| HEVC 444 编码 | 与 420 基本相同（105 vs 106 fps，`实测A`） | ❌ 同上 | Main444 的编码代价几乎为零，代价在转换与码率 |
| ProRes 422 Proxy 编码 | 3.2–5.2ms | ✅ 有 ~3ms 余量 | 唯一"有余量"的档位 |
| ProRes 4444 编码 | 6.5ms p50 / 7.6ms p95 | ⚠️ **临界** | p95 已经吃掉 91% 预算，任何抖动就掉帧 |
| 网络（雷电桥） | 单帧 1.4MB / ~10Gbps ≈ 1.1ms | ✅ | 但「2 帧在途」= 2.2ms 排队 + 编码 6.5ms ≈ 8.7ms → 超预算 |
| 解码（硬解） | 4K HEVC 硬解 <2ms（`API`：Main/Main444/Main10 均硬件可用） | ✅ | 解码不是瓶颈 |
| 渲染（AVSBDL + 120Hz vsync） | 帧到即显示，抖动 ≤1 个刷新周期（8.3ms） | ⚠️ | `DisplayImmediately` 会牺牲帧率节奏换取延迟，属于有意的取舍 |

## d.3 结论

**4K120：**

- **HEVC（420 或 444）：不可行。** 硬件编码器上限 106fps（合成）/ 63fps（真实桌面），8.33ms 的预算连单帧都装不下。这不是参数问题、不是网络问题、不是优化问题 —— 是 M4 Pro 的媒体引擎能力边界（`实测A` + `实测B` 双向确认）。
- **ProRes 422 Proxy：可行，且是唯一"有舒适余量"的组合。** 3.2–5.2ms 编码 + ~1.1ms 网络（雷电）= 4.3–6.3ms，留 2ms 给采集与调度。带宽 180–585Mbps，千兆有线即可（但要 D6 把 inflight 降到 1，否则 2 帧在途就吃掉 10–20ms 的千兆排队）。**注意：这只在雷电/有线成立，Wi-Fi 6 的实测有效吞吐与抖动撑不住 585Mbps 持续 + 8.3ms 节奏。**
- **ProRes 4444：临界，不建议。** p95 7.6ms + 网络 1.1ms + 2 帧在途 ≈ 8.7ms > 8.33ms，会周期性掉帧；带宽 1.36Gbps 只有雷电/10GbE 能承载。若一定要 4K120 + 444，必须同时满足：编码 p99 < 7ms、inflight = 1、雷电桥、无其它背景负载。

**4K144（6.94ms）：全部不可行。** 最快的 ProRes 4444 p50 也要 6.5ms，p95 7.6ms 已经超预算；ProRes 422 Proxy（3.2–5.2ms）在 6.94ms 下只剩 1.7ms 给采集+网络+调度，4K 的采集本身就要 1–2ms，**必然周期性掉帧**。

**现实可用的"高刷"阶梯（本机 M4 Pro 实测支撑）：**

| 组合 | 帧率 | 依据 |
|---|---|---|
| 4K + HEVC 420/444 | **60**（真实内容偶尔掉到 ~55） | 15.9ms → 63fps 上限，60 是安全值 |
| 4K + ProRes 422 Proxy | **90–120**（雷电）/ 90（千兆有线） | 3.2–5.2ms 编码 |
| 4K + ProRes 4444 | **60**（雷电）；90 需实测 | 6.5–7.6ms p95 |
| 2K/1080p + 任意档 | 120–144 | 2K HEVC 4.7ms（211fps）；1080p ProRes4444 2.7ms（370fps） |

**要追 4K120 的必需前置条件（缺一不可）：**

1. **P1-1 积压保护必须先上**（A5）——否则 120fps 请求会变成 65ms 的排队延迟，比 60fps 还难用；
2. 用 **ProRes 422 Proxy**（HEVC 物理上做不到）；
3. `inflight = 1`（D6），网络必须是雷电/10GbE（F6 实测吞吐）；
4. 4:4:4 档若要用，必须先把 Metal 转换异步化或删掉（A6/F1）；
5. `constantFPS` 必须关（A12：开着等于用双倍编码预算发重复帧）；
6. 客户端主线程不能被 SwiftUI 拖住（B2/F4），否则 8.3ms 一轮的 enqueue 会被 flush 打断。

**一句话：4K120 在本项目里不是"再优化一点"的问题，而是"换帧内编码 + 换链路 + 先修积压"的组合工程；4K144 在 M4 Pro 上不存在可行路径。**

---

# 结论：8 条最关键发现

1. **编码器是唯一真瓶颈，且 4K120 撞的是硬件墙。** 本机实测（M4 Pro）4K HEVC 单帧 9.4ms（合成）/ 15.9ms（真实桌面，README），即 63–106 fps 上限；4K120 需要 8.33ms/帧。网络只占 0.8ms，优化网络一分收益都没有。
2. **采集→编码之间没有任何积压控制，VT 会排队而不是丢帧。** 4K@120 匀速提交时 `NumberOfPendingFrames` 涨到 6–7，提交→回调 p50 = **64.7ms**，360 帧一帧不丢。这是 4K120 的第一道墙，也是弱机跑 4K60 的隐性延迟源（`CaptureEncoder.swift:450-528`）。
3. **`DataRateLimits` 单位写错，硬上限实际是目标码率的 4 倍。** `[bitrate/4, 0.5]` 的语义是"0.5 秒内不超过 bitrate/4 **字节**"= 4×bitrate bit/s（`CaptureEncoder.swift:411-412` + SDK `VTCompressionProperties.h:216-227`）。
4. **高刷在物理屏上默认被钉死 60fps。** `resolvedTargetFPS` 无 `preferredMaxFPS` 时走 `min(60, refresh)`，只有"常驻虚拟屏"能把刷新率传进来（`CaptureEncoder.swift:86`；`HostSession.swift:397-404`）。
5. **`.native` 硬编码 3840 宽，5K/6K/8K 静默缩水**（5K 丢 44%、6K 丢 59%），虚拟屏 descriptor 也 clamp 在 5120×3200，6K/8K 连创建都不行（`App.swift:576`；`VirtualDisplay.swift:87-88, 151-152`）。
6. **指标不可信：FPS 统计的是"组帧"不是"上屏"，延迟只有最后一帧的瞬时值，编码耗时还漏掉了 4:4:4 的 GPU 转换。** 因此"指标好看但手感卡"无法被现有 UI 发现（`ClientSession.swift:1337` / `:1310-1318` / `CaptureEncoder.swift:503`）。
7. **4:4:4 档的 Metal 转换是同步阻塞 + 每帧清纹理缓存**，在采集回调里插入 0.9ms 的 GPU 等待，并在 `queueDepth=4` 的采集缓冲上放大成 4 帧的隐性延迟（`CaptureEncoder.swift:456-467, 700-702`）。
8. **高画质方向上有两块"零成本即可验证"的空白：SCK 可能能直接输出 444f（省掉整条 Metal 路径），以及 `NumberOfPendingFrames` 这个官方只读指标完全没用。** 另外 10bit/HDR 的硬编硬解已实测可用（Main10 4K 硬解 OK），所以 HDR 是"没做"而不是"做不到"。

> **报告路径：`~/git/mac-remote-desktop/docs/architecture-audit-2026-12-11.md`**
> 本次审计未修改任何代码，未执行任何 git 写操作；仓库工作区保持干净（`git status --short` 为空）。
> 文中的「实测A」均为独立 VideoToolbox 会话（合成画面）在本机 M4 Pro 上取得，脚本在 `/tmp`，不进入仓库。

---

# 附录：2026-12-11 09:45 实机 A/B 结果（新指标上线后首测）

> 链路：Mac mini **Apple M6 / Mac18,5 / macOS 27.3**（被控，4K HiDPI 常驻虚拟屏）→ MacBook Pro **M4 Pro**（主控）。
> 视频走**雷雳网桥**（控制连接先走 LAN，`hello` 后自动升级到雷雳 `169.254.x.x`）。
> 构建：`main` @ `11d8ea5`（含真实上屏帧率、P50/P95/P99、编码积压遥测与提交侧丢帧保护）。
> 数据来自客户端 `~/Library/Logs/MacRemoteDesktop.log` 的 `stats:` 行（每 5s 一条），下取 4–5 个窗口。

| 配置 | 请求帧率 | 实际上屏 | 端到端 p50 / p95 / p99 | 编码 p50 | 网络 p50 | 码率 | 主机队列 P/I | 主机背压丢帧 |
|---|---|---|---|---|---|---|---|---|
| 4K + HEVC 444 | 60 | **56–57 fps** | **22.5 / 30.6–36.0 / 33–40 ms** | 21.9–27.5 ms | 0.6–0.7 ms | 7–14 Mbps | 2 / 1–2 | ~0.7 /s |
| **4K + ProRes 422 Proxy** | **120** | **120–127 fps** | **7.2–7.8 / 9.8–10.8 / 10.5–13.6 ms** | 6.3–6.7 ms | 0.6–1.0 ms | **560–593 Mbps** | 1 / 0–1 | ~3 /s |
| 4K + HEVC 444 | 120 | **62–65 fps** | 26.9–27.9 / 31.1–33.3 / 32–38 ms | 26.2–27.4 ms | 0.5–0.7 ms | 0–15 Mbps | 2 / 1–2 | **~37 /s** |

## 这三行数据说明了什么

1. **4K120 不是「不可能」，是「HEVC 不可能」。** 同一台被控机、同一条雷雳桥上：
   - 换 **ProRes 422 Proxy** → 120–127 fps、p50 **7.2ms**、p99 **13.6ms** 稳定达标；
   - 换回 **HEVC 444** → 卡在 62–65 fps，请求的 120fps 里有 ~37 帧/秒被提交侧丢掉。
   结论从"4K120 在 M4 Pro 上不可行"更正为：**4K120 只有帧内编码（ProRes）能达标，HEVC 在 4K 上的编码上限就是 60–65fps。**
2. **ProRes 4K120 的端到端比 HEVC 4K60 还低（7.2ms vs 22.5ms）。** 反直觉但成立：ProRes 编码 6.5ms ≪ HEVC ~13ms，而且 120fps 的帧间隔更短、队列更浅。**"高刷=更高负载"在这个区间是错的 —— 它同时降低了延迟。**
3. **提交侧丢帧保护按设计工作。** 三行的 `主机背压丢帧` 与 `实际 fps` 完全对得上：能编多少就出多少，多出来的采集帧被丢掉，而不是排队。作为对比，审计时（无保护）4K@120 提交会让 `提交→回调` 冲到 p50 **64.7ms**；现在最坏的一行也只有 27.9ms。
4. **`编码` 这个指标是「提交→回调」，含排队。** 4K60 HEVC 显示 22ms 并不是"编码器要 22ms"，而是 2 帧在途时第 2 帧的等待；同理 HEVC 4K120 显示 27ms。真正的单帧编码成本要按「在途帧数 → 吞吐」反推（4K HEVC ≈ 13–15ms，ProRes 4K ≈ 6.5ms）。UI 上这两个数一起看才有意义。
5. **带宽口径得到验证。** ProRes 422 Proxy 4K120 实测 **560–593 Mbps**，与审计里"最坏 585Mbps"的估算吻合 → 千兆有线可承载，但已接近上限；雷雳桥下网络只占 0.6–1.0ms。

## 仍需注意

- 这一轮内容基本是静态桌面（7–15Mbps @ HEVC 4K60），**真实办公负载下 HEVC 会更慢**，ProRes 码率也会更高（帧内编码对内容敏感但无参考链）。
- 客户端 `丢 0` 三行全为 0，说明瓶颈完全在被控端编码，不在渲染/解码。
- `constantFPS` 在测试中**关掉**了；原始配置里它是开着的（=按目标帧率重复编码），对 4K 高刷是纯浪费，建议默认关。
