//! 文件通道：接收主控端拖放的文件/文件夹（Mac → Windows）。
//!
//! 落点规则（和 Mac 端被控端一致）：
//! 1. 拖到桌面 → 落到桌面；
//! 2. 拖到资源管理器窗口 → 落到那个窗口当前的文件夹；
//! 3. 其它地方 → 落到「下载」目录。
//!
//! 传输先流式写到临时目录，`batchEnd` 之后再整体移入目标目录（防覆盖重命名），
//! 中途断开则清理临时目录。

use std::path::{Path, PathBuf};
use std::sync::Arc;

use anyhow::{Context, Result, bail};
use mrd_proto::{
    crypto::SessionCipher,
    file::{
        FILE_CHUNK_SIZE, FileBatchHeader, FileBatchResult, FileDropDestinationKind, FileEntryHeader,
        FilePacket, FilePacketCodec, FilePacketFramer, FilePacketType,
        sanitize_relative_path_windows,
    },
    media::StreamAuthPreamble,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
};

use crate::control::HostState;

/// 启动文件通道监听。
pub async fn run_listener(port: u16, state: Arc<HostState>) -> Result<()> {
    let listener = TcpListener::bind(("0.0.0.0", port))
        .await
        .with_context(|| format!("绑定文件端口 {port} 失败"))?;
    tracing::info!(port, "文件通道监听中");

    loop {
        let (stream, peer) = match listener.accept().await {
            Ok(pair) => pair,
            Err(error) => {
                tracing::warn!(%error, "接受文件连接失败，继续监听");
                tokio::time::sleep(std::time::Duration::from_millis(100)).await;
                continue;
            }
        };
        let state = state.clone();
        tokio::spawn(async move {
            if let Err(error) = handle_connection(stream, peer, state).await {
                tracing::warn!(%peer, %error, "文件连接结束");
            }
        });
    }
}

/// 一次批量传输的接收状态。
struct BatchReceiver {
    header: FileBatchHeader,
    temp_dir: PathBuf,
    entries: Vec<String>,
    current: Option<CurrentEntry>,
    received_bytes: u64,
}

struct CurrentEntry {
    relative_path: String,
    is_directory: bool,
    file: Option<tokio::fs::File>,
}

async fn handle_connection(
    mut stream: TcpStream,
    peer: std::net::SocketAddr,
    state: Arc<HostState>,
) -> Result<()> {
    stream.set_nodelay(true).ok();

    let mut preamble = [0u8; StreamAuthPreamble::SIZE];
    stream
        .read_exact(&mut preamble)
        .await
        .context("读取文件通道首包失败")?;
    let token = StreamAuthPreamble::decode(&preamble).context("文件通道首包非法")?;
    let session = state
        .sessions
        .lock()
        .expect("sessions mutex poisoned")
        .get(&token)
        .cloned();
    let Some(session) = session else {
        bail!("未知文件 sessionToken");
    };
    let cipher = session
        .use_encryption
        .then(|| Arc::new(SessionCipher::new(&session.session_key, "FILE", true)));
    tracing::info!(
        %peer,
        device = %session.device_name,
        encrypted = cipher.is_some(),
        "文件通道鉴权通过"
    );

    let mut framer = FilePacketFramer::new();
    let mut buffer = vec![0u8; 256 * 1024];
    let mut batch: Option<BatchReceiver> = None;

    loop {
        let count = stream.read(&mut buffer).await.context("读取文件包失败")?;
        if count == 0 {
            break;
        }
        for packet in framer.append(&buffer[..count]) {
            let payload = FilePacketCodec::open_payload(
                &packet.payload,
                packet.packet_type,
                cipher.as_deref(),
            )
            .ok_or_else(|| anyhow::anyhow!("文件包解密失败"))?;
            handle_packet(
                &mut stream,
                &state,
                cipher.as_deref(),
                &mut batch,
                packet,
                &payload,
            )
            .await?;
        }
        if framer.has_protocol_error() {
            bail!("文件通道分帧错误");
        }
    }

    // 连接中断且批次未完成：清理临时目录。
    if let Some(receiver) = batch {
        tracing::warn!(batch = %receiver.header.batchID, "文件传输中断，清理临时目录");
        let _ = tokio::fs::remove_dir_all(&receiver.temp_dir).await;
    }
    Ok(())
}

async fn handle_packet(
    stream: &mut TcpStream,
    state: &Arc<HostState>,
    cipher: Option<&SessionCipher>,
    batch: &mut Option<BatchReceiver>,
    packet: FilePacket,
    payload: &[u8],
) -> Result<()> {
    let packet_type = FilePacketType::try_from(packet.packet_type)?;
    match packet_type {
        FilePacketType::BatchStart => {
            if batch.is_some() {
                bail!("上一个文件批次还没结束");
            }
            let header: FileBatchHeader =
                serde_json::from_slice(payload).context("batchStart 解析失败")?;
            let temp_dir = incoming_root().join(format!("batch-{}", header.batchID));
            if temp_dir.exists() {
                let _ = tokio::fs::remove_dir_all(&temp_dir).await;
            }
            tokio::fs::create_dir_all(&temp_dir).await?;
            tracing::info!(
                batch = %header.batchID,
                items = header.itemCount,
                bytes = header.totalBytes,
                drop_x = header.dropX,
                drop_y = header.dropY,
                "开始接收文件批次"
            );
            *batch = Some(BatchReceiver {
                header,
                temp_dir,
                entries: Vec::new(),
                current: None,
                received_bytes: 0,
            });
        }
        FilePacketType::EntryStart => {
            let Some(receiver) = batch.as_mut() else {
                bail!("没收到 batchStart 就来 entryStart");
            };
            let entry: FileEntryHeader =
                serde_json::from_slice(payload).context("entryStart 解析失败")?;
            let Some(relative) = sanitize_relative_path_windows(&entry.relativePath) else {
                bail!("非法文件路径：{}", entry.relativePath);
            };
            let path = receiver.temp_dir.join(&relative);
            if entry.isDirectory {
                tokio::fs::create_dir_all(&path).await?;
            } else if let Some(parent) = path.parent() {
                tokio::fs::create_dir_all(parent).await?;
            }
            if receiver.entries.len() < 512 {
                receiver.entries.push(relative.clone());
            }
            let file = if entry.isDirectory {
                None
            } else {
                Some(
                    tokio::fs::File::create(&path)
                        .await
                        .with_context(|| format!("创建 {} 失败", path.display()))?,
                )
            };
            receiver.current = Some(CurrentEntry {
                relative_path: relative,
                is_directory: entry.isDirectory,
                file,
            });
        }
        FilePacketType::FileChunk => {
            let Some(receiver) = batch.as_mut() else {
                bail!("没收到 batchStart 就来文件分块");
            };
            let Some(current) = receiver.current.as_mut() else {
                bail!("没收到 entryStart 就来文件分块");
            };
            let Some(file) = current.file.as_mut() else {
                bail!("目录条目收到了文件分块");
            };
            if payload.len() > FILE_CHUNK_SIZE {
                bail!("文件分块过大：{}", payload.len());
            }
            file.write_all(payload).await.context("写入文件分块失败")?;
            receiver.received_bytes += payload.len() as u64;
        }
        FilePacketType::EntryEnd => {
            if let Some(receiver) = batch.as_mut() {
                if let Some(current) = receiver.current.take() {
                    if current.file.is_some() {
                        tracing::debug!(path = %current.relative_path, "文件条目接收完成");
                    }
                }
            }
        }
        FilePacketType::BatchEnd => {
            let Some(receiver) = batch.take() else {
                bail!("没收到 batchStart 就来 batchEnd");
            };
            let result = finish_batch(receiver).await;
            let (message, ok) = match &result {
                Ok(outcome) => {
                    tracing::info!(
                        path = %outcome.destination.display(),
                        kind = ?outcome.kind,
                        "文件已落盘"
                    );
                    (
                        FileBatchResult {
                            success: true,
                            destinationPath: Some(outcome.destination.display().to_string()),
                            destinationKind: Some(outcome.kind.clone()),
                            savedNames: outcome.names.clone(),
                            errorMessage: None,
                        },
                        true,
                    )
                }
                Err(error) => {
                    tracing::warn!(%error, "文件落盘失败");
                    (
                        FileBatchResult {
                            success: false,
                            destinationPath: None,
                            destinationKind: None,
                            savedNames: Vec::new(),
                            errorMessage: Some(error.to_string()),
                        },
                        false,
                    )
                }
            };
            let packet =
                FilePacketCodec::encode_json(FilePacketType::BatchComplete, &message)?;
            let sealed = FilePacketCodec::seal_packet(&packet, cipher)
                .ok_or_else(|| anyhow::anyhow!("文件结果包加密失败"))?;
            stream.write_all(&sealed).await?;
            stream.flush().await.ok();
            tracing::info!(success = ok, "批次结束，已回复 batchComplete");
        }
        FilePacketType::BatchComplete => {
            // 主机不会收到这个方向
        }
    }
    let _ = state;
    Ok(())
}

struct BatchOutcome {
    destination: PathBuf,
    kind: FileDropDestinationKind,
    names: Vec<String>,
}

async fn finish_batch(receiver: BatchReceiver) -> Result<BatchOutcome> {
    let (destination, kind) = resolve_destination(receiver.header.dropX, receiver.header.dropY);
    tokio::fs::create_dir_all(&destination).await.ok();

    let mut names = Vec::new();
    let mut entries = tokio::fs::read_dir(&receiver.temp_dir).await?;
    while let Some(entry) = entries.next_entry().await? {
        let name = entry.file_name().to_string_lossy().to_string();
        let target = unique_target(&destination, &name);
        if let Some(final_name) = target.file_name() {
            names.push(final_name.to_string_lossy().to_string());
        }
        move_path(&entry.path(), &target)
            .await
            .with_context(|| format!("移动到 {} 失败", target.display()))?;
    }
    let _ = tokio::fs::remove_dir_all(&receiver.temp_dir).await;
    Ok(BatchOutcome {
        destination,
        kind,
        names,
    })
}

/// 防覆盖：同名时追加 ` (1)`、` (2)`…
fn unique_target(directory: &Path, name: &str) -> PathBuf {
    let candidate = directory.join(name);
    if !candidate.exists() {
        return candidate;
    }
    let path = Path::new(name);
    let stem = path
        .file_stem()
        .map(|value| value.to_string_lossy().to_string())
        .unwrap_or_else(|| name.to_string());
    let extension = path.extension().map(|value| value.to_string_lossy().to_string());
    for index in 1..10_000 {
        let file_name = match &extension {
            Some(extension) => format!("{stem} ({index}).{extension}"),
            None => format!("{stem} ({index})"),
        };
        let candidate = directory.join(file_name);
        if !candidate.exists() {
            return candidate;
        }
    }
    directory.join(format!("{stem} (overflow)"))
}

async fn move_path(source: &Path, target: &Path) -> Result<()> {
    // 同盘 rename 是原子的；跨盘（临时目录在 LOCALAPPDATA、目标在 D:）退化为复制 + 删除。
    match tokio::fs::rename(source, target).await {
        Ok(()) => Ok(()),
        Err(_) => {
            if tokio::fs::metadata(source).await?.is_dir() {
                copy_dir(source, target).await?;
                tokio::fs::remove_dir_all(source).await?;
            } else {
                tokio::fs::copy(source, target).await?;
                tokio::fs::remove_file(source).await?;
            }
            Ok(())
        }
    }
}

async fn copy_dir(source: &Path, target: &Path) -> Result<()> {
    tokio::fs::create_dir_all(target).await?;
    let mut entries = tokio::fs::read_dir(source).await?;
    while let Some(entry) = entries.next_entry().await? {
        let destination = target.join(entry.file_name());
        if entry.file_type().await?.is_dir() {
            Box::pin(copy_dir(&entry.path(), &destination)).await?;
        } else {
            tokio::fs::copy(entry.path(), &destination).await?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unique_target_renames_without_overwriting() {
        let directory = std::env::temp_dir().join(format!("mrd-drop-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&directory);
        std::fs::create_dir_all(&directory).unwrap();

        assert_eq!(unique_target(&directory, "a.txt"), directory.join("a.txt"));
        std::fs::write(directory.join("a.txt"), b"1").unwrap();
        assert_eq!(unique_target(&directory, "a.txt"), directory.join("a (1).txt"));
        std::fs::write(directory.join("a (1).txt"), b"2").unwrap();
        assert_eq!(unique_target(&directory, "a.txt"), directory.join("a (2).txt"));

        // 目录（没有扩展名）也按同样规则
        std::fs::create_dir_all(directory.join("folder")).unwrap();
        assert_eq!(unique_target(&directory, "folder"), directory.join("folder (1)"));

        let _ = std::fs::remove_dir_all(&directory);
    }
}

/// 临时目录：`%LOCALAPPDATA%\MacRemoteDesktop\incoming`。
fn incoming_root() -> PathBuf {
    std::env::var("LOCALAPPDATA")
        .map(PathBuf::from)
        .unwrap_or_else(|_| std::env::temp_dir())
        .join("MacRemoteDesktop")
        .join("incoming")
}

/// 按拖放坐标决定落点：桌面 / 资源管理器当前文件夹 / 下载。
fn resolve_destination(drop_x: f64, drop_y: f64) -> (PathBuf, FileDropDestinationKind) {
    let point = drop_point_in_pixels(drop_x, drop_y);
    if let Some(point) = point {
        if let Some((path, kind)) = crate::drop_target::target_at(point) {
            return (path, kind);
        }
    }
    (crate::drop_target::downloads_dir(), FileDropDestinationKind::Downloads)
}

/// 把归一化拖放坐标换算成被采集那块屏的物理像素坐标。
fn drop_point_in_pixels(drop_x: f64, drop_y: f64) -> Option<windows::Win32::Foundation::POINT> {
    let displays = crate::display::enumerate_displays();
    let display = displays
        .iter()
        .find(|display| display.primary)
        .or_else(|| displays.first())?;
    let x = display.left as f64 + drop_x.clamp(0.0, 1.0) * (display.width as f64 - 1.0);
    let y = display.top as f64 + drop_y.clamp(0.0, 1.0) * (display.height as f64 - 1.0);
    Some(windows::Win32::Foundation::POINT {
        x: x.round() as i32,
        y: y.round() as i32,
    })
}
