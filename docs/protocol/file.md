# 文件通道

传输：TCP，按次建连（每次拖放一个 batch）。

```
TCP connect
  -> [36B "MRDA" + 32B sessionToken]
  -> 重复：
       [1B type][4B 大端长度][payload]
```

- 长度上限 16 MiB；文件分块建议 1 MiB。
- 加密时 payload = `[8B counter][ciphertext][16B tag]`，
  **AAD = 1 字节 type**（不是 5 字节头）。
- `totalLength` 包含 24B 加密开销。

## 1. 包类型

| type | 名称 | 方向 | payload |
|---:|---|---|---|
| 1 | `batchStart` | C → H | JSON `FileBatchHeader` |
| 2 | `entryStart` | C → H | JSON `FileEntryHeader` |
| 3 | `fileChunk` | C → H | 原始字节 |
| 4 | `entryEnd` | C → H | 空 |
| 5 | `batchEnd` | C → H | 空 |
| 11 | `batchComplete` | H → C | JSON `FileBatchResult` |

## 2. JSON 头

### batchStart

```json
{
  "batchID": "UUID",
  "dropX": 0.5,
  "dropY": 0.5,
  "totalBytes": 123456,
  "itemCount": 3
}
```

- `dropX/dropY` 是 0…1 归一化落点；Windows Host 可以忽略，固定落到 Desktop/Downloads。

### entryStart

```json
{
  "relativePath": "dir/file.txt",
  "isDirectory": false,
  "size": 1234,
  "posixPermissions": 420,
  "modificationTime": 1700000000.5
}
```

- 路径分隔符固定 `/`。
- `isDirectory=true` 时没有 fileChunk。
- `posixPermissions`/`modificationTime` 可选；Windows 可忽略权限，应用修改时间。
- 空目录也要发 entryStart + entryEnd。

### batchComplete

```json
{
  "success": true,
  "destinationPath": "C:\\Users\\me\\Downloads",
  "destinationKind": "downloads",
  "savedNames": ["file.txt"],
  "errorMessage": null
}
```

`destinationKind`：`"finderWindow"` / `"desktop"` / `"downloads"`（历史命名，Windows 可用 `"downloads"`）。

## 3. 接收流程

1. `batchStart`：创建临时目录，记录 totalBytes/itemCount。
2. `entryStart`：校验路径；目录则创建；文件则打开临时文件。
3. `fileChunk`：流式写入；累计字节，超过 `size` 立即报错。
4. `entryEnd`：关闭文件；校验实际字节数。
5. `batchEnd`：所有条目完成，原子移动到目标目录；重名自动加后缀。
6. 发 `batchComplete`；关闭连接。
7. 连接中断/超时：删除临时目录，不留半成品。

## 4. 路径安全

接收端必须先校验 `relativePath`：

- 拒绝空字符串、NUL、绝对路径（`/` 开头）、反斜杠。
- 拒绝 `.`、`..`、空组件（`a//b`）。
- Windows 额外拒绝：
  - `: * ? " < > |` 和控制字符
  - 结尾点/空格、开头空格
  - 保留名：`CON`、`PRN`、`AUX`、`NUL`、`COM1`…`COM9`、`LPT1`…`LPT9`（含扩展名）
  - 单组件 >255 字符
- 解析后的绝对路径必须仍在临时根目录内（防符号链接/目录穿越）。

Rust 参考：`mrd_proto::sanitize_relative_path_windows`。

## 5. 加密细节

- 发送 `seal_packet`：保留 5 字节头，只加密 `payload`；AAD = `[type]`。
- 接收 `open_payload`：用同一个 `type` 作为 AAD；type 不匹配则解密失败。
- 通道密钥：`SessionCipher(sessionKey, "FILE")`。
- 文件通道与视频/音频共用 sessionToken，但每次拖放新建 TCP 连接。

## 6. 限制

- 符号链接/硬链接：不传输。
- 单文件大小：受 `u64` 和磁盘限制；协议本身没有上限。
- 并发 batch：v1 一次一个；`batchID` 用于日志/结果关联。
