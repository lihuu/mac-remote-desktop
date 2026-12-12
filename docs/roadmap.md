# 后续规划（Roadmap）

## 1. 跨网与弱网传输（UDP）
- **背景**：当前基于 IP 直连已天然支持跨网三层互通（可配合 Tailscale / WireGuard 等组网工具使用「直连 IP」连接，且跨非可信网络需开启「加密传输（AES-GCM）」）。
- **规划方向**：
  - 为视频通道补充 UDP 传输路径，结合 FEC / NACK 缓解无线 Wi-Fi 丢包及跨网场景下的 TCP 队头阻塞。
  - 增加面向公网窄带宽的低码率档位（当前 `Config.minBitrate` 为 `25 Mbps`）及动态码率/帧率自适应（ABR）。

## 2. Apple Developer ID 签名与公证
- **背景**：当前仓库以开源自编译为主，Release 安装包使用 ad-hoc 签名并提示用户首次运行 `xattr -cr`。
- **规划方向**：
  - 后续开通 Apple Developer 账号（例如结合 iOS App 开发或大量普通用户使用需求时），验证 `ENABLE_HARDENED_RUNTIME = YES` 下 `CGVirtualDisplay`、`CGEvent` 与 `SCStream` 的兼容性。
  - 接入 Developer ID Application 签名与 `xcrun notarytool` 公证，实现零 Gatekeeper 拦截且升级保留 TCC 权限的正式 `.dmg` 分发。

## 3. iOS 端与「手机自适应模式」产品方向
- **产品构想**：面向手机端使用 Mac 的差异化体验，先以轻量工具验证形态与手感，若效果理想则作为开通 Apple Developer 账号与全面推进 iOS 客户端的核心驱动方向。
- **核心交互链路**：
  - **应用图标启动页（Launcher）**：iOS 端连接后默认展示类似 iPhone 主屏的紧凑型应用图标页（直接同步/渲染 Mac 本机已安装应用图标），而不是直接把一整块高分辨率桌面缩成极小画面。
  - **单应用全屏 / 手机尺寸自适应推流**：点击目标应用后再切入远程画面；连接/启动时自动匹配近似手机屏幕比例与尺寸的虚拟屏或单应用全屏窗口，让桌面应用在手机上接近原生全屏的浏览与操作体验。
- **架构契合点**：现有协议（`WireProtocol` + `ControlMessage` + `AVSampleBufferDisplayLayer` 硬解）与虚拟屏动态调分辨率机制（`CGVirtualDisplay` / `SCContentFilter`）均支持向 iOS 端扩展，并与规划 1（跨网/UDP/低码率）和规划 2（Apple 开发者账号）天然互补。

