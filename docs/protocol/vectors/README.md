# 协议测试向量

`auth_vectors.json` 由 Swift/CryptoKit 参考实现生成，`generate_vectors.swift` 是生成脚本。

## 重新生成

```bash
# 仓库根目录
swift docs/protocol/vectors/generate_vectors.swift > docs/protocol/vectors/auth_vectors.json
```

## 验证

```bash
cd windows-host
cargo test -p mrd-proto
```

`crates/mrd-proto/tests/swift_vectors.rs` 会读取同一份 JSON，逐字节比对：

- Ed25519 公钥/签名
- X25519 公钥/共享密钥
- 两个认证 transcript
- SAS、session key
- 4 个通道 × 2 个方向的 HKDF 密钥
- 3 组 AES-GCM 封装（含 counter/nonce/AAD）
- 28 字节视频包头

任何一边改了密码学细节、字段顺序、nonce 布局，这里都会立刻失败。

> **签名不是确定性的**：CryptoKit 的 Ed25519 可能使用随机化/hedged nonce，`signatures` 字段每次重新生成都会变。Rust 测试验证的是“这份签名能被对应公钥验签”，不比较签名字节。其余字段（transcript、shared secret、session key、channel key、AES-GCM 密文、包头）是确定性的。

## 注意

- 向量里的私钥只用于测试，**绝不能**用于生产。
- 修改 `SecurityAuth.swift` 的密码学行为时，先更新这份向量，再改 Rust；反之亦然。
- JSON 由 `JSONSerialization` 的 `sortedKeys` 输出；字段顺序稳定，但测试只比较值，不比较文件字节。
