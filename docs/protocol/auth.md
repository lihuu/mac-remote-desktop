# 认证与通道加密

版本：v1（当前 Swift 客户端）+ v2 可选字段。参考实现：`RemoteDesktop/SecurityAuth.swift`。

## 1. 身份与算法

| 用途 | 算法 | 长度 |
|---|---|---:|
| 设备长期身份 | Ed25519 签名 | 私钥 32B，公钥 32B，签名 64B |
| 临时密钥协商 | X25519 | 私钥/公钥 32B |
| 会话密钥派生 | HKDF-SHA256 | 32B |
| 通道加密 | AES-256-GCM | key 32B，nonce 12B，tag 16B |
| SAS 核对码 | HKDF-SHA256 → u32 | 4B → 6 位十进制 |
| 设备指纹 | SHA-256 前 6B | `XXXX-XXXX-XXXX` |
| 设备 ID | SHA-256 | 64 位小写 hex |

- Ed25519/X25519 公钥都是 32 字节 raw representation，没有额外 DER 包装。
- 私钥持久化：macOS `~/Library/Application Support/MacRemoteDesktop/device_identity.key`，文件权限 0600。
- 每台设备独立生成，不要跨安装复制。

## 2. 握手时序

所有握手消息都在**控制通道**上，认证完成前是明文 JSON。

### 2.1 `authInit`（Client → Host）

| 字段 | 类型 | 说明 |
|---|---|---|
| `clientPubKey` | base64 | Ed25519 身份公钥，32B |
| `clientName` | string | 设备名 |
| `clientNonce` | base64 | 随机数，当前 16B（宿主校验 >=16） |
| `clientEphemeralPubKey` | base64 | X25519 临时公钥，32B |
| `wantEncryption` | bool | 客户端是否希望加密 |

Host 校验失败时直接回 `authResult`（`authAccepted=false`, `authFatal=true`）并断开。

### 2.2 `authChallenge`（Host → Client，明文）

Host 生成：

- `hostNonce`：16B 随机
- `hostEphemeral`：X25519 临时密钥对
- `sharedSecret = X25519(hostEphemeralPriv, clientEphemeralPub)`
- `hostSignature = Ed25519(hostIdentityPriv, hostTranscript)`

`hostTranscript` 的精确字节：

```
"MRD-AUTH-HOST-V1"
|| clientNonce
|| hostNonce
|| clientEphemeralPubKey
|| hostEphemeralPubKey
|| clientIdentityPubKey
```

消息字段：

| 字段 | 类型 | 说明 |
|---|---|---|
| `hostPubKey` | base64 | 32B |
| `name` | string | 主机名 |
| `hostNonce` | base64 | 16B |
| `hostEphemeralPubKey` | base64 | 32B |
| `hostSignature` | base64 | 64B |
| `authStatus` | string | `"trusted"` / `"pendingPairing"` / `"bridgeAutoTrust"` |
| `pinAvailable` | bool | 是否有可用 6 位配对码 |
| `useEncryption` | bool | Host 决定是否加密 |
| `bridgeHost` / `controlPort` | 可选 | 雷雳网桥升级提示 |

`useEncryption = hostPreference || clientWantEncryption`。当前两端默认都关闭。

### 2.3 `authProof`（Client → Host，明文）

Client 先验证 `hostSignature`，再计算同一个 `sharedSecret`，然后：

```
clientTranscript =
  "MRD-AUTH-CLIENT-V1"
  || clientNonce
  || hostNonce
  || clientEphemeralPubKey
  || hostEphemeralPubKey
  || hostIdentityPubKey

clientSignature = Ed25519(clientIdentityPriv, clientTranscript)
```

发送 `authProof { clientSignature }`。

- 如果 `authStatus == "pendingPairing"`，客户端显示主机名、指纹、SAS 和配对码输入框。
- 用户可以提交 `authPinSubmit { pairingCode }`（6 位数字）。

### 2.4 `authResult`（Host → Client，明文）

成功：

```json
{"type":"authResult","authAccepted":true,"authFatal":false,"useEncryption":false,"sessionToken":"<base64 32B>"}
```

失败：

```json
{"type":"authResult","authAccepted":false,"authFatal":true,"authError":"..."}
```

**顺序很重要：`authResult` 必须是切换密文前的最后一帧明文。** 发送成功后：

- 如果 `useEncryption`，控制通道立即切换到 `SessionCipher(sessionKey, "CTRL")`。
- 紧接着的 `hello` 是密文。

`sessionToken` 是 32B 随机数（不是从 sessionKey 派生），只用于视频/音频/文件通道的首包鉴权。

### 2.5 信任与配对

- 已信任设备：`authStatus="trusted"`，直接完成。
- 未知设备：`authStatus="pendingPairing"`，Host 通过弹窗批准或校验 6 位配对码。
- 雷雳网桥连接可配置 `bridgeAutoTrust`（当前 macOS Host 的行为）。
- 失败限流：同一来源 5 次失败后锁定 60s。
- 配对码：6 位数字，120s TTL，一次性；存储为 `SHA256(salt + ":" + code)`。
- SAS：双方显示同一个 6 位码，用户肉眼比对，防中间人。

## 3. 密钥派生

### 3.1 会话密钥

```
salt = clientNonce || hostNonce
sessionKey = HKDF-SHA256(
  ikm  = sharedSecret,
  salt = salt,
  info = "MRD-SESSION-KEY-V1",
  L    = 32
)
```

### 3.2 SAS

```
salt = clientNonce || hostNonce
okm  = HKDF-SHA256(sharedSecret, salt, info="MRD-SAS-V1", L=4)
value = u32_be(okm) % 1_000_000
sas = 6 位十进制，显示为 "123 456"
```

### 3.3 通道密钥

每个通道（`CTRL` / `VIDEO` / `AUDIO` / `FILE`）和方向独立派生：

```
HKDF-SHA256(
  ikm  = sessionKey,
  salt = "MRD-CHANNEL-SALT-V1",
  info = "{CHANNEL}-HOST"   // Host → Client
       | "{CHANNEL}-CLIENT" // Client → Host
  L    = 32
)
```

## 4. AES-256-GCM 封装

```
[8B 大端 counter][ciphertext][16B tag]
```

- 发送 counter 从 `1` 开始，每帧 `+1`（`wrapping_add`）。
- nonce（12B）= `4B 方向前缀 || 8B 大端 counter`
  - Host → Client：`48 32 43 21`（"H2C!"）
  - Client → Host：`43 32 48 21`（"C2H!"）
- AAD：
  - 控制通道：空
  - 视频/音频：28 字节包头
  - 文件：1 字节 `type`
- 接收端：只接受 `counter >= expected`，解密成功后 `expected = counter + 1`。
  - 允许乱序/缺口（TCP 保序，正常不会出现；但语义上允许）。
  - 重放（`counter < expected`）直接拒绝。
- 加密后 `totalLength` 包含 24B 开销（8B counter + 16B tag）。

## 5. 媒体通道首包鉴权

视频/音频/文件连接建立后，先发：

```
[4B "MRDA" (0x4D524441)][32B sessionToken]
```

Host 用 token 在 `AuthorizedStreamSession` 表里查会话；查不到或超时（视频 3s）就断开。token 本身不参与加密；加密密钥来自该会话的 `sessionKey`。

## 6. 测试向量

`vectors/auth_vectors.json` 固定了：

- host/client 身份 seed、公钥、指纹、peerID
- 临时 X25519 私钥/公钥、共享密钥
- 两个 transcript 的完整 hex
- 两份**有效签名样本**（CryptoKit 可能使用随机化 nonce，签名字节每次生成会变；测试只验签，不比对字节）
- SAS、sessionKey
- 四个通道 × 两个方向的 HKDF 密钥
- 三组 AES-GCM 密文
- 28 字节视频包头

Swift 生成、Rust 逐字节验证；见 `README.md` 第 5 节。
