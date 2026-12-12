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
