//! 音频通道：WASAPI loopback 采集系统播放混音 + 独立 TCP 推流。
//!
//! 不需要虚拟声卡：在**渲染端点**上用 `AUDCLNT_STREAMFLAGS_LOOPBACK` 初始化即可拿到
//! "系统正在放什么"。统一转成 48 kHz / 2ch / float32 interleaved（AUTOCONVERTPCM），
//! 与 Mac 端 `AudioStream.swift` 的 `AudioFormatSpec` 对齐。
//!
//! 生命周期：第一个音频对端连上才开始采集，最后一个断开 1.5s 后停止。

use std::sync::{
    Arc,
    atomic::{AtomicBool, AtomicUsize, Ordering},
};

use anyhow::{Context, Result, bail};
use mrd_proto::{
    audio::{AudioFormatSpec, AudioPacketHeader},
    crypto::SessionCipher,
    media::StreamAuthPreamble,
};
use tokio::{
    io::{AsyncWriteExt, AsyncReadExt},
    net::{TcpListener, TcpStream},
    sync::broadcast,
};
use windows::{
    Win32::{
        Media::Audio::{
            AUDCLNT_BUFFERFLAGS_SILENT, AUDCLNT_SHAREMODE_SHARED,
            AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM, AUDCLNT_STREAMFLAGS_LOOPBACK,
            AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY, IAudioCaptureClient, IAudioClient,
            IMMDeviceEnumerator, MMDeviceEnumerator, WAVEFORMATEX, WAVEFORMATEXTENSIBLE,
            eConsole, eRender,
        },
        Media::Multimedia::KSDATAFORMAT_SUBTYPE_IEEE_FLOAT,
        System::Com::{
            CLSCTX_ALL, COINIT_MULTITHREADED, CoCreateInstance, CoInitializeEx, CoUninitialize,
        },
    },
    core::Interface,
};

use crate::control::HostState;

const SAMPLE_RATE: u32 = 48_000;
const CHANNELS: u16 = 2;
const BYTES_PER_SAMPLE: u16 = 4;
const PACKET_TYPE_CONFIG: u8 = 0;
const PACKET_TYPE_AUDIO: u8 = 1;

/// 一帧 PCM（给各音频连接广播）。
#[derive(Clone)]
struct AudioFrame {
    header: AudioPacketHeader,
    payload: Arc<Vec<u8>>,
}

struct AudioHub {
    sender: broadcast::Sender<AudioFrame>,
    spec: AudioFormatSpec,
    peers: AtomicUsize,
    running: AtomicBool,
}

static HUB: std::sync::OnceLock<Arc<AudioHub>> = std::sync::OnceLock::new();

/// 启动音频通道监听。
pub async fn run_listener(port: u16, state: Arc<HostState>) -> Result<()> {
    let listener = TcpListener::bind(("0.0.0.0", port))
        .await
        .with_context(|| format!("绑定音频端口 {port} 失败"))?;
    tracing::info!(port, "音频通道监听中");
    let hub = hub();
    loop {
        let (stream, peer) = match listener.accept().await {
            Ok(pair) => pair,
            Err(error) => {
                tracing::warn!(%error, "接受音频连接失败，继续监听");
                tokio::time::sleep(std::time::Duration::from_millis(100)).await;
                continue;
            }
        };
        let state = state.clone();
        let hub = hub.clone();
        tokio::spawn(async move {
            if let Err(error) = handle_connection(stream, peer, state, hub).await {
                tracing::warn!(%peer, %error, "音频连接结束");
            }
        });
    }
}

fn hub() -> Arc<AudioHub> {
    HUB.get_or_init(|| {
        let (sender, _) = broadcast::channel(64);
        Arc::new(AudioHub {
            sender,
            spec: AudioFormatSpec::float32_planar(f64::from(SAMPLE_RATE), u32::from(CHANNELS)),
            peers: AtomicUsize::new(0),
            running: AtomicBool::new(false),
        })
    })
    .clone()
}

async fn handle_connection(
    mut stream: TcpStream,
    peer: std::net::SocketAddr,
    state: Arc<HostState>,
    hub: Arc<AudioHub>,
) -> Result<()> {
    stream.set_nodelay(true).ok();
    let mut preamble = [0u8; StreamAuthPreamble::SIZE];
    stream
        .read_exact(&mut preamble)
        .await
        .context("读取音频通道首包失败")?;
    let token = StreamAuthPreamble::decode(&preamble).context("音频通道首包非法")?;
    let session = state
        .sessions
        .lock()
        .expect("sessions mutex poisoned")
        .get(&token)
        .cloned();
    let Some(session) = session else {
        bail!("未知音频 sessionToken");
    };
    let cipher = session
        .use_encryption
        .then(|| Arc::new(SessionCipher::new(&session.session_key, "AUDIO", true)));
    tracing::info!(
        %peer,
        device = %session.device_name,
        encrypted = cipher.is_some(),
        "音频通道鉴权通过"
    );

    // 先发格式描述，再发 PCM。
    send_packet(
        &mut stream,
        cipher.as_deref(),
        PACKET_TYPE_CONFIG,
        &hub.spec.encode(),
        0,
        0,
    )
    .await?;
    tracing::info!(
        spec = ?hub.spec,
        "已发送音频格式描述"
    );

    let mut receiver = hub.sender.subscribe();
    hub.peers.fetch_add(1, Ordering::SeqCst);
    start_capture(hub.clone());

    let result = async {
        loop {
            match receiver.recv().await {
                Ok(frame) => {
                    let mut payload = frame.payload.as_ref().clone();
                    let mut header = frame.header;
                    if let Some(cipher) = cipher.as_deref() {
                        let sealed = cipher
                            .seal(&payload, &header.encode())
                            .ok_or_else(|| anyhow::anyhow!("音频加密失败"))?;
                        payload = sealed;
                        header.flags |= AudioPacketHeader::ENCRYPTED_FLAG;
                        header.total_length = payload.len() as u32;
                    }
                    let mut buffer = Vec::with_capacity(28 + payload.len());
                    buffer.extend_from_slice(&header.encode());
                    buffer.extend_from_slice(&payload);
                    stream.write_all(&buffer).await.context("发送音频包失败")?;
                }
                Err(broadcast::error::RecvError::Lagged(dropped)) => {
                    tracing::warn!(dropped, "音频包积压，跳过旧帧");
                }
                Err(broadcast::error::RecvError::Closed) => break,
            }
        }
        Ok::<(), anyhow::Error>(())
    }
    .await;

    hub.peers.fetch_sub(1, Ordering::SeqCst);
    result
}

async fn send_packet(
    stream: &mut TcpStream,
    cipher: Option<&SessionCipher>,
    packet_type: u8,
    payload: &[u8],
    frame_id: u32,
    timestamp: u64,
) -> Result<()> {
    let mut header = AudioPacketHeader {
        packet_type,
        flags: 0,
        reserved: 0,
        frame_id,
        timestamp,
        total_length: payload.len() as u32,
        sample_count: 0,
    };
    let payload = match cipher {
        Some(cipher) => {
            let sealed = cipher
                .seal(payload, &header.encode())
                .ok_or_else(|| anyhow::anyhow!("音频包加密失败"))?;
            header.flags |= AudioPacketHeader::ENCRYPTED_FLAG;
            header.total_length = sealed.len() as u32;
            sealed
        }
        None => payload.to_vec(),
    };
    let mut buffer = Vec::with_capacity(28 + payload.len());
    buffer.extend_from_slice(&header.encode());
    buffer.extend_from_slice(&payload);
    stream.write_all(&buffer).await.context("发送音频配置包失败")?;
    Ok(())
}

/// 启动采集线程（只启动一次）。
fn start_capture(hub: Arc<AudioHub>) {
    if hub.running.swap(true, Ordering::SeqCst) {
        return;
    }
    let thread_hub = hub.clone();
    let spawned = std::thread::Builder::new()
        .name("mrd-audio".into())
        .spawn(move || {
            if let Err(error) = capture_loop(thread_hub.clone()) {
                tracing::warn!(%error, "音频采集结束");
            }
            thread_hub.running.store(false, Ordering::SeqCst);
        });
    if let Err(error) = spawned {
        hub.running.store(false, Ordering::SeqCst);
        tracing::warn!(%error, "启动音频采集线程失败");
    }
}

fn capture_loop(hub: Arc<AudioHub>) -> Result<()> {
    let _com = ComScope::init()?;
    let enumerator: IMMDeviceEnumerator =
        unsafe { CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL) }
            .context("创建音频设备枚举器失败")?;
    let device = unsafe { enumerator.GetDefaultAudioEndpoint(eRender, eConsole) }
        .context("没有默认播放设备")?;
    let client: IAudioClient = unsafe { device.Activate::<IAudioClient>(CLSCTX_ALL, None) }
        .context("激活音频客户端失败")?;

    // 统一请求 48k/2ch/f32；AUTOCONVERTPCM 让系统替我们做重采样和混声道。
    let format = WAVEFORMATEXTENSIBLE {
        Format: WAVEFORMATEX {
            wFormatTag: 0xFFFE, // WAVE_FORMAT_EXTENSIBLE
            nChannels: CHANNELS,
            nSamplesPerSec: SAMPLE_RATE,
            nAvgBytesPerSec: SAMPLE_RATE * u32::from(CHANNELS) * u32::from(BYTES_PER_SAMPLE),
            nBlockAlign: CHANNELS * BYTES_PER_SAMPLE,
            wBitsPerSample: BYTES_PER_SAMPLE * 8,
            cbSize: (std::mem::size_of::<WAVEFORMATEXTENSIBLE>() - std::mem::size_of::<WAVEFORMATEX>())
                as u16,
        },
        Samples: windows::Win32::Media::Audio::WAVEFORMATEXTENSIBLE_0 {
            wValidBitsPerSample: BYTES_PER_SAMPLE * 8,
        },
        dwChannelMask: 0x3, // SPEAKER_FRONT_LEFT | SPEAKER_FRONT_RIGHT
        SubFormat: KSDATAFORMAT_SUBTYPE_IEEE_FLOAT,
    };

    let flags = AUDCLNT_STREAMFLAGS_LOOPBACK
        | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM
        | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;
    unsafe {
        client
            .Initialize(
                AUDCLNT_SHAREMODE_SHARED,
                flags,
                2_000_000, // 200ms，loopback 只需要能跟上即可
                0,
                &format.Format,
                None,
            )
            .context("初始化 loopback 音频流失败")?;
    }
    let capture: IAudioCaptureClient = unsafe { client.GetService() }.context("获取采集接口失败")?;
    unsafe { client.Start() }.context("启动音频流失败")?;
    tracing::info!(
        sample_rate = SAMPLE_RATE,
        channels = CHANNELS,
        "WASAPI loopback 音频采集已启动"
    );

    let mut frame_id = 0u32;
    let mut silent_warned = false;
    loop {
        if hub.peers.load(Ordering::SeqCst) == 0 {
            // 没有对端了：留 1.5s 宽限再退出。
            std::thread::sleep(std::time::Duration::from_millis(1500));
            if hub.peers.load(Ordering::SeqCst) == 0 {
                break;
            }
        }
        let mut packet_frames = unsafe { capture.GetNextPacketSize() }
            .context("读取音频包大小失败")?;
        if packet_frames == 0 {
            std::thread::sleep(std::time::Duration::from_millis(5));
            continue;
        }
        while packet_frames > 0 {
            let mut data: *mut u8 = std::ptr::null_mut();
            let mut frames = 0u32;
            let mut flags = 0u32;
            let mut device_position = 0u64;
            let mut qpc_position = 0u64;
            unsafe {
                capture.GetBuffer(
                    &mut data,
                    &mut frames,
                    &mut flags,
                    Some(&mut device_position),
                    Some(&mut qpc_position),
                )
            }
            .context("读取音频缓冲失败")?;

            let bytes = frames as usize * CHANNELS as usize * BYTES_PER_SAMPLE as usize;
            let silent = flags & AUDCLNT_BUFFERFLAGS_SILENT.0 as u32 != 0;
            // WASAPI 给的是交错 LRLR…，Mac 端 AVAudioSourceNode 需要平面（LLLL…RRRR…）。
            let payload: Vec<u8> = if silent || data.is_null() {
                if !silent_warned {
                    silent_warned = true;
                    tracing::debug!("音频缓冲静音（系统没在播放）");
                }
                vec![0u8; bytes]
            } else {
                let interleaved = unsafe { std::slice::from_raw_parts(data, bytes) };
                deinterleave_stereo_f32(interleaved, frames as usize)
            };
            unsafe { capture.ReleaseBuffer(frames) }.context("释放音频缓冲失败")?;

            frame_id = frame_id.wrapping_add(1);
            let header = AudioPacketHeader {
                packet_type: PACKET_TYPE_AUDIO,
                flags: 0,
                reserved: 0,
                frame_id,
                timestamp: qpc_position / 10, // 100ns → µs
                total_length: payload.len() as u32,
                sample_count: frames,
            };
            // 没人在听就不用打包广播了
            if hub.sender.receiver_count() > 0 {
                let _ = hub.sender.send(AudioFrame {
                    header,
                    payload: Arc::new(payload),
                });
            }
            packet_frames = unsafe { capture.GetNextPacketSize() }.unwrap_or(0);
        }
    }

    unsafe {
        let _ = client.Stop();
    }
    tracing::info!("WASAPI loopback 音频采集已停止");
    Ok(())
}

/// 交错 f32 立体声 → 平面（先左后右）。
fn deinterleave_stereo_f32(interleaved: &[u8], frames: usize) -> Vec<u8> {
    let mut out = vec![0u8; frames * CHANNELS as usize * BYTES_PER_SAMPLE as usize];
    let sample_bytes = BYTES_PER_SAMPLE as usize;
    let (left, right) = out.split_at_mut(frames * sample_bytes);
    for frame in 0..frames {
        let source = &interleaved[frame * 2 * sample_bytes..(frame + 1) * 2 * sample_bytes];
        left[frame * sample_bytes..(frame + 1) * sample_bytes].copy_from_slice(&source[..sample_bytes]);
        right[frame * sample_bytes..(frame + 1) * sample_bytes]
            .copy_from_slice(&source[sample_bytes..]);
    }
    out
}

/// 线程内的 COM 作用域。
struct ComScope {
    needs_uninit: bool,
}

impl ComScope {
    fn init() -> Result<Self> {
        use windows::Win32::Foundation::RPC_E_CHANGED_MODE;
        unsafe {
            let result = CoInitializeEx(None, COINIT_MULTITHREADED);
            // 本线程已经是别的套间模型：COM 可用，只是不用配对 Uninitialize。
            if result.is_err() && result != RPC_E_CHANGED_MODE {
                bail!("初始化 COM 失败（{result:?}）");
            }
            Ok(Self {
                needs_uninit: result.is_ok(),
            })
        }
    }
}

impl Drop for ComScope {
    fn drop(&mut self) {
        if self.needs_uninit {
            unsafe { CoUninitialize() };
        }
    }
}
