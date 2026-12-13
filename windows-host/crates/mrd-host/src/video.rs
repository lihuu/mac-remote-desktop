//! 视频发送端。
//!
//! [`VideoHub`] 负责对端注册、按对端排队、关键帧缓存与线协议打包；
//! 画面来源由 [`VideoSourceControl`] 控制（Windows 上是 WGC 采集，
//! 其它平台退化为静态测试画面）。采集/编码与发送完全解耦。

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use anyhow::{Context, Result};
use mrd_proto::{
    SessionCipher,
    media::{PacketHeader, VideoPacketizer},
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpStream, tcp::OwnedWriteHalf},
    sync::mpsc,
};

use crate::control::SessionInfo;

/// 采集源开关：由 [`VideoHub`] 在对端数量变化时调用。
pub trait VideoSourceControl: Send + Sync {
    fn set_active(&self, active: bool);
}

#[derive(Debug, Clone)]
pub struct EncodedFrame {
    /// 4 字节大端长度前缀的 NAL 序列（不是 Annex B）。
    pub data: Vec<u8>,
    pub is_keyframe: bool,
    pub timestamp_micros: u64,
    pub encode_micros: u16,
    /// VPS/SPS/PPS；有值时在帧前发 config 包。
    pub parameter_sets: Option<Vec<Vec<u8>>>,
}

/// 所有视频对端的注册表 + 发送队列。
pub struct VideoHub {
    peers: Mutex<HashMap<u64, mpsc::Sender<EncodedFrame>>>,
    next_peer_id: AtomicU64,
    cached_keyframe: Mutex<Option<EncodedFrame>>,
    /// 编码源需要出 IDR（新对端接入、丢帧、主控端主动请求）。
    force_keyframe: AtomicBool,
    /// 对端数量代际：用于 1.5 秒宽限期内取消停止。
    generation: AtomicU64,
    source: Mutex<Option<Arc<dyn VideoSourceControl>>>,
}

impl VideoHub {
    pub fn new() -> Self {
        Self {
            peers: Mutex::new(HashMap::new()),
            next_peer_id: AtomicU64::new(1),
            cached_keyframe: Mutex::new(None),
            force_keyframe: AtomicBool::new(false),
            generation: AtomicU64::new(0),
            source: Mutex::new(None),
        }
    }

    /// 绑定采集源（Windows 上由 `WindowsCaptureService` 实现）。
    pub fn set_source(&self, source: Arc<dyn VideoSourceControl>) {
        *self.source.lock().unwrap() = Some(source);
    }

    /// 注册一个已完成 36B preamble 鉴权的视频连接。
    pub async fn register(self: &Arc<Self>, stream: TcpStream, session: SessionInfo) -> Result<()> {
        stream.set_nodelay(true).ok();
        let (mut reader, writer) = stream.into_split();
        let peer_id = self.next_peer_id.fetch_add(1, Ordering::Relaxed);

        // 每个对端独立的有界队列：网络慢时丢帧，不阻塞采集/编码。
        let (tx, rx) = mpsc::channel::<EncodedFrame>(4);
        let cipher = session
            .use_encryption
            .then(|| Arc::new(SessionCipher::new(&session.session_key, "VIDEO", true)));

        let first_peer = {
            let mut peers = self.peers.lock().expect("video peers mutex poisoned");
            let was_empty = peers.is_empty();
            peers.insert(peer_id, tx);
            was_empty
        };
        if first_peer {
            // 取消可能还在等待的“空闲停止”任务，并启动采集。
            self.generation.fetch_add(1, Ordering::Relaxed);
            let source = self.source.lock().unwrap().clone();
            if let Some(source) = source {
                // WGC/D3D 初始化有几十毫秒，别占着 tokio worker。
                let _ = tokio::task::spawn_blocking(move || source.set_active(true));
            }
        }

        tokio::spawn(writer_loop(writer, rx, cipher));

        // 客户端在 preamble 之后不该再发数据；读到 EOF/错误就摘掉对端。
        let hub = self.clone();
        tokio::spawn(async move {
            let mut buffer = [0u8; 1024];
            loop {
                match reader.read(&mut buffer).await {
                    Ok(0) | Err(_) => break,
                    Ok(_) => {}
                }
            }
            hub.remove_peer(peer_id);
        });

        tracing::info!(
            peer_id,
            device = %session.device_name,
            encrypted = session.use_encryption,
            "视频对端已加入"
        );

        match self.cached_keyframe.lock().unwrap().clone() {
            Some(mut frame) => {
                // 缓存帧可能是很久以前编码的；给新对端补发时刷新时间戳，
                // 否则客户端会把启动时的旧时间戳算成巨大的端到端延迟。
                frame.timestamp_micros = crate::clock::now_micros();
                self.send_to_peer(peer_id, frame);
            }
            None => self.request_keyframe(),
        }
        Ok(())
    }

    pub fn remove_peer(self: &Arc<Self>, peer_id: u64) {
        let became_empty = {
            let mut peers = self.peers.lock().expect("video peers mutex poisoned");
            let removed = peers.remove(&peer_id).is_some();
            if removed {
                tracing::info!(peer_id, "视频对端已断开");
            }
            removed && peers.is_empty()
        };
        if became_empty {
            self.schedule_idle_stop();
        }
    }

    /// 广播一帧给所有对端。关键帧会缓存，供新接入的对端立即补发。
    pub fn broadcast(&self, frame: EncodedFrame) {
        if frame.is_keyframe {
            *self.cached_keyframe.lock().unwrap() = Some(frame.clone());
        }

        let senders: Vec<mpsc::Sender<EncodedFrame>> = self
            .peers
            .lock()
            .expect("video peers mutex poisoned")
            .values()
            .cloned()
            .collect();

        let mut need_keyframe = false;
        for sender in senders {
            if sender.try_send(frame.clone()).is_err() {
                need_keyframe = true;
            }
        }
        if need_keyframe {
            self.request_keyframe();
        }
    }

    pub fn request_keyframe(&self) {
        self.force_keyframe.store(true, Ordering::Relaxed);
    }

    /// 采集线程每帧调用：取走并清除“需要 IDR”标记。
    pub fn take_keyframe_request(&self) -> bool {
        self.force_keyframe.swap(false, Ordering::Relaxed)
    }

    /// 最后一个对端断开后等 1.5 秒再停采集；期间有新对端接入就取消。
    fn schedule_idle_stop(self: &Arc<Self>) {
        let generation = self.generation.fetch_add(1, Ordering::Relaxed) + 1;
        let hub = self.clone();
        tokio::spawn(async move {
            tokio::time::sleep(std::time::Duration::from_millis(1500)).await;
            if hub.generation.load(Ordering::Relaxed) != generation {
                return;
            }
            if !hub
                .peers
                .lock()
                .expect("video peers mutex poisoned")
                .is_empty()
            {
                return;
            }
            let source = hub.source.lock().unwrap().clone();
            if let Some(source) = source {
                source.set_active(false);
            }
        });
    }

    fn send_to_peer(&self, peer_id: u64, frame: EncodedFrame) {
        let sender = self
            .peers
            .lock()
            .expect("video peers mutex poisoned")
            .get(&peer_id)
            .cloned();
        if let Some(sender) = sender {
            if sender.try_send(frame).is_err() {
                self.request_keyframe();
            }
        }
    }
}

async fn writer_loop(
    mut writer: OwnedWriteHalf,
    mut receiver: mpsc::Receiver<EncodedFrame>,
    cipher: Option<Arc<SessionCipher>>,
) {
    let mut frame_id = 1u32;
    while let Some(frame) = receiver.recv().await {
        if let Err(error) = write_frame(&mut writer, &frame, &mut frame_id, cipher.as_deref()).await
        {
            tracing::warn!(%error, "视频帧发送失败，关闭该视频连接");
            break;
        }
    }
    let _ = writer.shutdown().await;
}

async fn write_frame(
    writer: &mut OwnedWriteHalf,
    frame: &EncodedFrame,
    frame_id: &mut u32,
    cipher: Option<&SessionCipher>,
) -> Result<()> {
    let encrypted = cipher.is_some();

    if let Some(parameter_sets) = &frame.parameter_sets {
        let refs: Vec<&[u8]> = parameter_sets.iter().map(Vec::as_slice).collect();
        let payload = VideoPacketizer::config_payload(&refs);
        let total_length = payload.len() + if encrypted { 24 } else { 0 };
        let header = PacketHeader {
            packet_type: 0,
            flags: if encrypted {
                PacketHeader::ENCRYPTED_FLAG
            } else {
                0
            },
            frag_index: 0,
            frag_count: 1,
            frame_id: *frame_id,
            timestamp: frame.timestamp_micros,
            total_length: total_length as u32,
            encode_micros: 0,
        };
        let header_bytes = header.encode();
        let wire_payload = match cipher {
            Some(cipher) => cipher
                .seal(&payload, &header_bytes)
                .context("加密视频 config 失败")?,
            None => payload,
        };
        writer.write_all(&header_bytes).await?;
        writer.write_all(&wire_payload).await?;
    }

    let flags = (if frame.is_keyframe {
        PacketHeader::KEYFRAME_FLAG
    } else {
        0
    }) | if encrypted {
        PacketHeader::ENCRYPTED_FLAG
    } else {
        0
    };
    let total_length = frame.data.len() + if encrypted { 24 } else { 0 };
    let header = PacketHeader {
        packet_type: 1,
        flags,
        frag_index: 0,
        frag_count: 1,
        frame_id: *frame_id,
        timestamp: frame.timestamp_micros,
        total_length: total_length as u32,
        encode_micros: frame.encode_micros,
    };
    let header_bytes = header.encode();
    let wire_payload = match cipher {
        Some(cipher) => cipher
            .seal(&frame.data, &header_bytes)
            .context("加密视频帧失败")?,
        None => frame.data.clone(),
    };
    writer.write_all(&header_bytes).await?;
    writer.write_all(&wire_payload).await?;

    *frame_id = frame_id.wrapping_add(1);
    Ok(())
}

/// 非 Windows 平台的占位画面源：每秒重发同一帧 IDR，保证协议链路可联调。
pub async fn run_test_pattern(hub: Arc<VideoHub>) {
    let Some(mut frame) = load_test_pattern() else {
        tracing::error!("加载 HEVC 测试画面失败");
        return;
    };

    loop {
        frame.timestamp_micros = crate::clock::now_micros();
        hub.broadcast(frame.clone());
        tokio::time::sleep(std::time::Duration::from_secs(1)).await;
    }
}

fn load_test_pattern() -> Option<EncodedFrame> {
    let data = include_bytes!("../assets/test_pattern_720p.hevc");
    let unit = crate::encoder::bitstream::normalize_access_unit(data);
    if unit.is_empty() || unit.parameter_sets.is_empty() {
        return None;
    }
    Some(EncodedFrame {
        data: unit.data,
        is_keyframe: true,
        timestamp_micros: 0,
        encode_micros: 0,
        parameter_sets: Some(unit.parameter_sets),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_pattern_has_parameter_sets_and_vcl() {
        let frame = load_test_pattern().expect("测试画面");
        assert!(frame.is_keyframe);
        let sets = frame.parameter_sets.as_ref().unwrap();
        assert_eq!(sets.len(), 3);
        assert_eq!((sets[0][0] >> 1) & 0x3F, 32);
        assert_eq!((sets[1][0] >> 1) & 0x3F, 33);
        assert_eq!((sets[2][0] >> 1) & 0x3F, 34);
        assert!(!frame.data.is_empty());

        let mut offset = 0usize;
        let mut nal_types = Vec::new();
        while offset + 4 <= frame.data.len() {
            let length =
                u32::from_be_bytes(frame.data[offset..offset + 4].try_into().unwrap()) as usize;
            if length == 0 || offset + 4 + length > frame.data.len() {
                break;
            }
            nal_types.push((frame.data[offset + 4] >> 1) & 0x3F);
            offset += 4 + length;
        }
        assert!(
            nal_types.contains(&20),
            "测试画面应包含 IDR，实际 {nal_types:?}"
        );
    }
}
