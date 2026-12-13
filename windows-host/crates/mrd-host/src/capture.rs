//! Windows 屏幕采集：WGC → NV12 → HEVC → 视频通道。
//!
//! 采集按需启停：第一个视频对端接入才启动，全部断开 1.5 秒后停止。
//!
//! 结构上分成两段：
//! - WGC 回调线程：只做「节流 + BGRA→NV12」，投递到有界队列，绝不做编码；
//! - 编码线程：独占 Media Foundation 编码器（MFT 有线程亲和性），并按需重发 IDR。
//!
//! 这样即使桌面完全静止（WGC 不再送帧），主控端请求关键帧时也能用上一帧
//! 重新编码一个 IDR 发过去，不会卡在"等画面变化"上。

use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::mpsc::{Receiver, RecvTimeoutError, SyncSender, TrySendError, sync_channel};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::Result;
use windows_capture::capture::{CaptureControl, Context, GraphicsCaptureApiHandler};
use windows_capture::frame::Frame;
use windows_capture::graphics_capture_api::InternalCaptureControl;
use windows_capture::monitor::Monitor;
use windows_capture::settings::{
    ColorFormat, CursorCaptureSettings, DirtyRegionSettings, DrawBorderSettings,
    MinimumUpdateIntervalSettings, SecondaryWindowSettings, Settings,
};

use crate::clock;
use crate::encoder::color::{bgra_to_nv12, nv12_len};
use crate::encoder::mf::{EncoderConfig, MfHevcEncoder};
use crate::video::{EncodedFrame, VideoHub, VideoSourceControl};

/// 队列里最多存两帧：满了直接丢，采集回调不能阻塞。
const FRAME_QUEUE_DEPTH: usize = 2;

struct FrameMessage {
    nv12: Vec<u8>,
    width: u32,
    height: u32,
    timestamp_micros: u64,
}

/// NV12 缓冲池，避免每帧分配/清零 8–12MB。
#[derive(Clone)]
struct BufferPool(Arc<Mutex<Vec<Vec<u8>>>>);

impl BufferPool {
    fn new() -> Self {
        Self(Arc::new(Mutex::new(Vec::new())))
    }

    fn take(&self, length: usize) -> Vec<u8> {
        let mut pool = self.0.lock().unwrap();
        while let Some(buffer) = pool.pop() {
            if buffer.len() == length {
                return buffer;
            }
        }
        vec![0u8; length]
    }

    fn recycle(&self, buffer: Vec<u8>) {
        let mut pool = self.0.lock().unwrap();
        if pool.len() < 4 {
            pool.push(buffer);
        }
    }
}

/// 传给采集回调的参数。
#[derive(Clone)]
struct CaptureFlags {
    sender: SyncSender<FrameMessage>,
    pool: BufferPool,
    fps: u32,
}

struct LiveCapture {
    sender: SyncSender<FrameMessage>,
    pool: BufferPool,
    min_interval: Duration,
    last_send: Instant,
}

impl GraphicsCaptureApiHandler for LiveCapture {
    type Flags = CaptureFlags;
    type Error = anyhow::Error;

    fn new(ctx: Context<Self::Flags>) -> Result<Self> {
        let flags = ctx.flags;
        Ok(Self {
            sender: flags.sender,
            pool: flags.pool,
            min_interval: Duration::from_micros(1_000_000 / u64::from(flags.fps.max(1))),
            last_send: Instant::now(),
        })
    }

    fn on_frame_arrived(
        &mut self,
        frame: &mut Frame,
        _capture_control: InternalCaptureControl,
    ) -> Result<()> {
        let now = Instant::now();
        if now.duration_since(self.last_send) < self.min_interval {
            return Ok(());
        }

        let width = (frame.width() as usize) & !1;
        let height = (frame.height() as usize) & !1;
        if width == 0 || height == 0 {
            return Ok(());
        }

        let length = nv12_len(width, height);
        let mut nv12 = self.pool.take(length);
        {
            let mut buffer = frame.buffer()?;
            let pitch = buffer.row_pitch() as usize;
            bgra_to_nv12(buffer.as_raw_buffer(), pitch, width, height, &mut nv12);
        }

        let message = FrameMessage {
            nv12,
            width: width as u32,
            height: height as u32,
            timestamp_micros: clock::now_micros(),
        };
        match self.sender.try_send(message) {
            Ok(()) => self.last_send = now,
            Err(TrySendError::Full(_)) => {
                // 编码跟不上：丢这帧，WGC 之后还会送新的。
            }
            Err(TrySendError::Disconnected(_)) => {
                anyhow::bail!("编码线程已退出");
            }
        }
        Ok(())
    }

    fn on_closed(&mut self) -> Result<()> {
        tracing::warn!("采集目标已关闭（显示器切换/会话断开？）");
        Ok(())
    }
}

/// 编码线程：独占编码器，处理帧队列与关键帧请求。
fn encoder_loop(
    hub: Arc<VideoHub>,
    receiver: Receiver<FrameMessage>,
    pool: BufferPool,
    fps: u32,
    requested_bitrate: u32,
) {
    let mut encoder: Option<MfHevcEncoder> = None;
    let mut last_frame: Option<FrameMessage> = None;
    let mut frames = 0u64;
    let mut encode_total_micros = 0u64;
    let mut last_stats = Instant::now();
    let mut next_retry = Instant::now();

    loop {
        let message = match receiver.recv_timeout(Duration::from_millis(8)) {
            Ok(message) => Some(message),
            Err(RecvTimeoutError::Timeout) => None,
            Err(RecvTimeoutError::Disconnected) => break,
        };
        let force_keyframe = hub.take_keyframe_request();

        if let Some(message) = message {
            let width = message.width;
            let height = message.height;

            if encoder.is_none() {
                if Instant::now() < next_retry {
                    pool.recycle(message.nv12);
                    continue;
                }
                match MfHevcEncoder::new(EncoderConfig {
                    width,
                    height,
                    fps,
                    bitrate_bps: resolve_bitrate(width, height, fps, requested_bitrate),
                    keyframe_seconds: 3,
                }) {
                    Ok(created) => encoder = Some(created),
                    Err(error) => {
                        tracing::error!(%error, "创建 HEVC 编码器失败");
                        next_retry = Instant::now() + Duration::from_secs(1);
                        pool.recycle(message.nv12);
                        continue;
                    }
                }
            }

            let Some(active_encoder) = encoder.as_mut() else {
                pool.recycle(message.nv12);
                continue;
            };
            if active_encoder.config().width != width || active_encoder.config().height != height {
                tracing::info!(width, height, "分辨率变化，重建编码器");
                encoder = None;
                pool.recycle(message.nv12);
                continue;
            }
            if force_keyframe {
                active_encoder.request_keyframe();
            }

            let started = Instant::now();
            match active_encoder.encode(&message.nv12, (message.timestamp_micros as i64) * 10) {
                Ok(outputs) => {
                    let encode_micros =
                        started.elapsed().as_micros().min(u128::from(u16::MAX)) as u16;
                    for output in outputs {
                        frames += 1;
                        encode_total_micros += u64::from(encode_micros);
                        hub.broadcast(EncodedFrame {
                            data: output.data,
                            is_keyframe: output.is_keyframe,
                            timestamp_micros: message.timestamp_micros,
                            encode_micros,
                            parameter_sets: output.parameter_sets,
                        });
                    }
                }
                Err(error) => {
                    tracing::warn!(%error, "HEVC 编码失败，重建编码器");
                    encoder = None;
                    pool.recycle(message.nv12);
                    continue;
                }
            }

            if let Some(previous) = last_frame.replace(message) {
                pool.recycle(previous.nv12);
            }
        } else if force_keyframe {
            // 桌面静止：WGC 不会送帧，用上一帧补一个 IDR。
            if let (Some(active_encoder), Some(last)) = (encoder.as_mut(), last_frame.as_ref()) {
                active_encoder.request_keyframe();
                let timestamp_micros = clock::now_micros();
                let started = Instant::now();
                match active_encoder.encode(&last.nv12, (timestamp_micros as i64) * 10) {
                    Ok(outputs) => {
                        let encode_micros =
                            started.elapsed().as_micros().min(u128::from(u16::MAX)) as u16;
                        for output in outputs {
                            frames += 1;
                            encode_total_micros += u64::from(encode_micros);
                            hub.broadcast(EncodedFrame {
                                data: output.data,
                                is_keyframe: output.is_keyframe,
                                timestamp_micros,
                                encode_micros,
                                parameter_sets: output.parameter_sets,
                            });
                        }
                    }
                    Err(error) => {
                        tracing::warn!(%error, "补发关键帧失败，重建编码器");
                        encoder = None;
                    }
                }
            }
        }

        if last_stats.elapsed() >= Duration::from_secs(5) {
            let elapsed = last_stats.elapsed().as_secs_f64();
            let encoded_fps = frames as f64 / elapsed;
            let average_encode_ms = if frames > 0 {
                encode_total_micros as f64 / frames as f64 / 1000.0
            } else {
                0.0
            };
            let (width, height) = encoder.as_ref().map_or((0, 0), |encoder| {
                (encoder.config().width, encoder.config().height)
            });
            tracing::info!(
                fps = format!("{encoded_fps:.1}"),
                encode_ms = format!("{average_encode_ms:.2}"),
                width,
                height,
                encoded_frames = frames,
                "编码统计"
            );
            frames = 0;
            encode_total_micros = 0;
            last_stats = Instant::now();
        }
    }

    tracing::info!("编码线程退出");
}

/// 与 Mac 端一致：像素率 × 0.20bpp，夹在 25–160 Mbps。
fn resolve_bitrate(width: u32, height: u32, fps: u32, requested: u32) -> u32 {
    if requested > 0 {
        return requested;
    }
    let pixel_rate = f64::from(width) * f64::from(height) * f64::from(fps);
    let computed = (pixel_rate * 0.20) as u64;
    computed.clamp(25_000_000, 160_000_000) as u32
}

/// 采集服务：WGC 会话 + 编码线程的启停。
pub struct WindowsCaptureService {
    hub: Arc<VideoHub>,
    /// 目标帧率；自动模式下会随虚拟屏刷新率变化，所以是可变的。
    fps: AtomicU32,
    bitrate_bps: u32,
    monitor_index: usize,
    /// 光标是否烧进视频帧。
    with_cursor: bool,
    /// 登录界面模式：用 GDI 抓安全桌面（SYSTEM、控制台会话）。
    secure_desktop: bool,
    /// 安全桌面采集的停止开关与线程。
    secure_stop: AtomicBool,
    secure_thread: Mutex<Option<std::thread::JoinHandle<()>>>,
    control: Mutex<Option<CaptureControl<LiveCapture, anyhow::Error>>>,
    active: AtomicBool,
}

impl WindowsCaptureService {
    pub fn new(
        hub: Arc<VideoHub>,
        fps: u32,
        bitrate_bps: u32,
        monitor_index: usize,
        with_cursor: bool,
        secure_desktop: bool,
    ) -> Arc<Self> {
        Arc::new(Self {
            hub,
            fps: AtomicU32::new(fps.max(1)),
            bitrate_bps,
            monitor_index,
            with_cursor,
            secure_desktop,
            secure_stop: AtomicBool::new(false),
            secure_thread: Mutex::new(None),
            control: Mutex::new(None),
            active: AtomicBool::new(false),
        })
    }

    fn start(&self) -> Result<()> {
        if self.secure_desktop {
            return self.start_secure();
        }
        let mut control = self.control.lock().unwrap();
        if control.is_some() {
            return Ok(());
        }

        let monitor = if self.monitor_index == 0 {
            Monitor::primary()
        } else {
            Monitor::from_index(self.monitor_index)
        }
        .map_err(|error| anyhow::anyhow!("选择显示器失败：{error}"))?;
        let width = monitor.width().unwrap_or(0);
        let height = monitor.height().unwrap_or(0);

        let (sender, receiver) = sync_channel::<FrameMessage>(FRAME_QUEUE_DEPTH);
        let pool = BufferPool::new();
        let hub = self.hub.clone();
        let encoder_pool = pool.clone();
        let fps = self.current_fps();
        let bitrate = self.bitrate_bps;
        std::thread::Builder::new()
            .name("mrd-encoder".into())
            .spawn(move || encoder_loop(hub, receiver, encoder_pool, fps, bitrate))?;

        let cursor = if self.with_cursor {
            CursorCaptureSettings::WithCursor
        } else {
            CursorCaptureSettings::WithoutCursor
        };
        let settings = Settings::new(
            monitor,
            cursor,
            DrawBorderSettings::WithoutBorder,
            SecondaryWindowSettings::Default,
            MinimumUpdateIntervalSettings::Custom(Duration::from_micros(
                1_000_000 / u64::from(fps),
            )),
            DirtyRegionSettings::Default,
            ColorFormat::Bgra8,
            CaptureFlags { sender, pool, fps },
        );

        let capture = LiveCapture::start_free_threaded(settings)
            .map_err(|error| anyhow::anyhow!("启动 WGC 采集失败：{error}"))?;
        *control = Some(capture);
        self.active.store(true, Ordering::Relaxed);
        tracing::info!(
            width,
            height,
            fps,
            monitor = self.monitor_index,
            "WGC 采集已启动"
        );
        Ok(())
    }

    /// 当前目标帧率。
    pub fn current_fps(&self) -> u32 {
        self.fps.load(Ordering::Relaxed).max(1)
    }

    /// 改目标帧率（自动跟虚拟屏刷新率时用）；下次 `restart()` 生效。
    pub fn set_fps(&self, fps: u32) {
        let fps = fps.clamp(1, 240);
        let previous = self.fps.swap(fps, Ordering::Relaxed);
        if previous != fps {
            tracing::info!(previous, fps, "采集帧率已更新");
        }
    }

    /// 主显示器变化（例如切到 VDD）后重启采集，让 WGC 抓住新的目标屏。
    ///
    /// 必须等旧会话真正停掉再启动，否则两个 WGC 会话会短暂抢同一块屏。
    /// 只在阻塞上下文里调用（目前由 `spawn_blocking` 触发）。
    pub fn restart(&self) {
        if self.secure_desktop {
            return;
        }
        let previous = self.control.lock().unwrap().take();
        if let Some(control) = previous {
            self.active.store(false, Ordering::Relaxed);
            if let Err(error) = control.stop() {
                tracing::warn!(%error, "停止 WGC 采集时出错");
            }
        }
        if let Err(error) = self.start() {
            tracing::error!(%error, "重启采集失败");
        }
    }

    /// 登录界面模式：GDI 抓安全桌面 → NV12 → 复用编码线程。
    fn start_secure(&self) -> Result<()> {
        if self.secure_thread.lock().unwrap().is_some() {
            return Ok(());
        }
        let (sender, receiver) = sync_channel::<FrameMessage>(FRAME_QUEUE_DEPTH);
        let pool = BufferPool::new();
        let fps = self.current_fps();
        let bitrate = self.bitrate_bps;
        let hub = self.hub.clone();
        std::thread::Builder::new()
            .name("mrd-encoder".into())
            .spawn(move || encoder_loop(hub, receiver, pool, fps, bitrate))?;

        self.secure_stop.store(false, Ordering::SeqCst);
        let interval = Duration::from_micros(1_000_000 / u64::from(fps.max(1)));
        let mut handle = std::thread::Builder::new()
            .name("mrd-gdi-capture".into())
            .spawn(move || {
                let mut desktop = match crate::gdi_desktop::GdiDesktop::new() {
                    Ok(desktop) => desktop,
                    Err(error) => {
                        tracing::error!(%error, "初始化 GDI 采集失败");
                        return;
                    }
                };
                let pool = BufferPool::new();
                let mut last_summary = Instant::now();
                let mut frames = 0u64;
                loop {
                    let started = Instant::now();
                    match desktop.grab() {
                        Ok(frame) => {
                            let width = frame.width;
                            let height = frame.height;
                            let mut nv12 = pool.take((width as usize * height as usize * 3) / 2);
                            crate::encoder::color::bgra_to_nv12(
                                &frame.bgra,
                                width as usize * 4,
                                width as usize,
                                height as usize,
                                &mut nv12,
                            );
                            let message = FrameMessage {
                                nv12,
                                width,
                                height,
                                timestamp_micros: crate::clock::now_micros(),
                            };
                            // 背压：满了就丢，保持低延迟
                            let _ = sender.try_send(message);
                            frames += 1;
                            if last_summary.elapsed() >= Duration::from_secs(5) {
                                tracing::info!(
                                    frames,
                                    width,
                                    height,
                                    desktop = %frame.desktop,
                                    "安全桌面采集统计"
                                );
                                frames = 0;
                                last_summary = Instant::now();
                            }
                        }
                        Err(error) => {
                            tracing::warn!(%error, "安全桌面采集失败");
                            std::thread::sleep(Duration::from_millis(200));
                            continue;
                        }
                    }
                    let elapsed = started.elapsed();
                    if elapsed < interval {
                        std::thread::sleep(interval - elapsed);
                    }
                }
            })?;
        // 立刻把停止开关交给线程之外的路径
        self.secure_stop.store(false, Ordering::SeqCst);
        *self.secure_thread.lock().unwrap() = Some(handle);
        self.active.store(true, Ordering::Relaxed);
        tracing::info!("已启动安全桌面（GDI）采集");
        Ok(())
    }

    fn stop(&self) {
        if self.secure_desktop {
            self.secure_stop.store(true, Ordering::SeqCst);
            if let Some(thread) = self.secure_thread.lock().unwrap().take() {
                let _ = thread.join();
            }
            self.active.store(false, Ordering::Relaxed);
            tracing::info!("安全桌面采集已停止");
            return;
        }
        let control = self.control.lock().unwrap().take();
        let Some(control) = control else {
            return;
        };
        self.active.store(false, Ordering::Relaxed);
        // stop() 会 post WM_QUIT 并 join 采集线程，不能阻塞运行时线程。
        std::thread::spawn(move || {
            if let Err(error) = control.stop() {
                tracing::warn!(%error, "停止 WGC 采集时出错");
            }
        });
        tracing::info!("WGC 采集已停止");
    }
}

impl VideoSourceControl for WindowsCaptureService {
    fn set_active(&self, active: bool) {
        if active {
            if self.active.load(Ordering::Relaxed) {
                return;
            }
            if let Err(error) = self.start() {
                tracing::error!(%error, "无法启动屏幕采集");
            }
        } else {
            if !self.active.load(Ordering::Relaxed) {
                return;
            }
            self.stop();
        }
    }
}
