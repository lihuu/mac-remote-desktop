//! 控制通道 TCP 服务 + 认证状态机。
//!
//! 当前做到：认证、hello、ping/pong、clientInfo、输入/剪贴板占位日志，
//! 视频 token 鉴权 + 静态 HEVC 测试画面广播。
//! 采集/编码/输入注入/VDD 在后续模块接入。

use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::{Arc, Mutex};
#[cfg(windows)]
use std::time::Duration;

use anyhow::{Context, Result, bail};
use mrd_proto::{
    PROTOCOL_VERSION, SessionCipher,
    auth::{
        compute_sas_code, compute_shared_secret, derive_session_key, ephemeral_public_key_bytes,
        fingerprint, generate_ephemeral_secret, random_bytes, sign, verify,
    },
    control::{ControlMessage, ControlMessageCodec, NetworkCandidate, msg},
    framing::MessageFramer,
    media::StreamAuthPreamble,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream, tcp::OwnedWriteHalf},
};

use crate::{
    clock,
    config::{Config, TrustMode},
    identity::DeviceIdentity,
    video::{VideoHub, run_test_pattern},
};

#[derive(Debug, Clone)]
pub struct SessionInfo {
    pub token: [u8; 32],
    pub session_key: [u8; 32],
    pub use_encryption: bool,
    pub peer_id: String,
    pub device_name: String,
}

pub struct HostState {
    pub config: Config,
    pub identity: Arc<DeviceIdentity>,
    /// sessionToken → 会话信息；视频/音频/文件通道用它校验首包。
    pub sessions: Mutex<HashMap<[u8; 32], SessionInfo>>,
    pub video: Arc<VideoHub>,
    /// 全局唯一的注入器：同一时刻只让一个主控端驱动键鼠。
    #[cfg(windows)]
    pub input: Mutex<crate::input::InputInjector>,
    /// 采集服务（切主屏后需要重启采集）。
    #[cfg(windows)]
    pub capture: Option<Arc<crate::capture::WindowsCaptureService>>,
    /// 剪贴板同步状态（待推送内容 + 防回环指纹）。
    #[cfg(windows)]
    pub clipboard: Mutex<crate::clipboard::ClipboardState>,
    /// 虚拟屏运行状态（物理主屏、当前已配置尺寸）。
    #[cfg(windows)]
    pub display: Mutex<DisplayRuntime>,
}

#[cfg(windows)]
pub struct DisplayRuntime {
    /// 连接前的物理主屏，断开后还给系统。
    pub physical_primary: Option<String>,
    /// 已经配置过的虚拟屏参数（宽、高、刷新率、DPI%）。
    pub configured: Option<(u32, u32, u32, u32)>,
    /// 连接前物理屏的模式（设备、宽、高、刷新率），退出时还原。
    pub physical_mode: Option<(String, u32, u32, u32)>,
}

pub async fn run(config: Config) -> Result<()> {
    // 虚拟屏三态开关（登录界面模式下完全不碰显示配置）：
    //   Never  = 关闭设备，单屏直接采物理屏；
    //   Always = 确保设备启用（客户端连上后再设分辨率/布局）；
    //   Auto   = 有物理显示器就关、没有（无头）就开，作为唯一一块屏。
    #[cfg(windows)]
    let config = {
        let mut config = config;
        let policy = config
            .vdd
            .as_ref()
            .map(|vdd| vdd.policy)
            .unwrap_or(crate::config::VddPolicy::Never);
        if config.secure_desktop {
            // 登录界面模式完全不动显示配置。
            config.vdd = None;
        } else {
        let device_on = crate::display::find_virtual_display().is_some();
        match policy {
            crate::config::VddPolicy::Never => {
                config.vdd = None;
                if device_on {
                    tracing::info!("虚拟屏已关闭，改用物理显示器");
                    if let Err(error) = crate::display::shutdown_virtual_display() {
                        tracing::warn!(%error, "关闭虚拟屏失败");
                    }
                }
            }
            crate::config::VddPolicy::Always => {
                if !device_on {
                    tracing::info!("按配置启用虚拟屏");
                    if let Err(error) = crate::display::set_virtual_device_enabled(true) {
                        tracing::error!(%error, "启用虚拟屏失败");
                    }
                }
            }
            crate::config::VddPolicy::Auto => {
                let has_physical = crate::display::enumerate_displays()
                    .iter()
                    .any(|display| !display.is_virtual());
                if has_physical {
                    config.vdd = None;
                    if device_on {
                        tracing::info!("检测到物理显示器，关闭虚拟屏（避免多一块桌面）");
                        if let Err(error) = crate::display::shutdown_virtual_display() {
                            tracing::warn!(%error, "关闭虚拟屏失败");
                        }
                    }
                } else {
                    tracing::warn!("没有检测到物理显示器，自动启用虚拟屏作为唯一屏幕");
                    if let Err(error) = crate::display::set_virtual_device_enabled(true) {
                        tracing::error!(%error, "启用虚拟屏失败");
                    }
                    if let Some(vdd) = config.vdd.as_mut() {
                        vdd.layout = crate::config::VddLayout::Extend;
                    }
                }
            }
        }
        }
        config
    };

    clock::init_clock();
    let identity = Arc::new(
        DeviceIdentity::load_or_create(&config.identity_path).context("加载设备身份失败")?,
    );
    tracing::info!(
        fingerprint = %identity.fingerprint(),
        peer_id = %identity.peer_id(),
        path = %config.identity_path.display(),
        "设备身份已加载"
    );

    match &config.trust_mode {
        TrustMode::TrustAll => {
            tracing::warn!("--trust-all：任何客户端都会被视为已信任，仅用于开发/测试");
            println!("开发模式：任何客户端都会被视为已信任（--trust-all）");
        }
        TrustMode::Pin(pin) => {
            tracing::info!("首次连接配对码: {} {}", &pin[..3], &pin[3..]);
            println!("配对码: {} {}", &pin[..3], &pin[3..]);
        }
    }

    let video = Arc::new(VideoHub::new());

    #[cfg(windows)]
    let capture_service = if config.test_pattern {
        tracing::warn!("使用内置静态测试画面（--test-pattern）");
        tokio::spawn(run_test_pattern(video.clone()));
        None
    } else {
        let capture = crate::capture::WindowsCaptureService::new(
            video.clone(),
            config.fps,
            config.bitrate_bps,
            config.monitor_index,
            config.cursor_in_video,
            config.secure_desktop,
        );
        video.set_source(capture.clone());
        Some(capture)
    };

    #[cfg(not(windows))]
    tokio::spawn(run_test_pattern(video.clone()));

    #[cfg(windows)]
    {
        // WGC 与 SendInput 都按物理像素工作；不声明 DPI 感知会让坐标被系统虚拟化。
        unsafe {
            use windows::Win32::UI::HiDpi::{
                DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, SetProcessDpiAwarenessContext,
            };
            let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        }
        crate::display::log_topology("启动");
    }

    #[cfg(windows)]
    let display_runtime = {
        let physical = if config.vdd.is_some() {
            crate::display::physical_primary_device()
        } else {
            None
        };
        // 崩溃/强杀时主屏可能还停在 VDD 上，启动时先还给物理显示器。
        if let Some(virtual_display) = crate::display::find_virtual_display() {
            if virtual_display.primary {
                if let Some(physical) = &physical {
                    tracing::info!(device = %physical, "主屏当前在虚拟屏上，先还给物理显示器");
                    if let Err(error) = crate::display::restore_primary(physical) {
                        tracing::warn!(%error, "启动时恢复物理主屏失败");
                    }
                }
            }
        }
        let physical_mode = crate::display::enumerate_displays()
            .into_iter()
            .find(|item| !item.is_virtual())
            .map(|item| (item.device, item.width, item.height, item.hz));
        Mutex::new(DisplayRuntime {
            physical_primary: physical,
            configured: None,
            physical_mode,
        })
    };

    let state = Arc::new(HostState {
        config: config.clone(),
        identity,
        sessions: Mutex::new(HashMap::new()),
        video,
        #[cfg(windows)]
        input: Mutex::new(crate::input::InputInjector::new(
            config.monitor_index,
            config.secure_desktop,
        )),
        #[cfg(windows)]
        capture: capture_service,
        #[cfg(windows)]
        clipboard: Mutex::new(crate::clipboard::ClipboardState::default()),
        #[cfg(windows)]
        display: display_runtime,
    });

    #[cfg(windows)]
    if !state.config.secure_desktop {
        crate::clipboard::spawn(state.clone());
    }

    // 登录界面模式自检：起来 3 秒后自己注入一次 Shift，确认安全桌面上 SendInput 是否可用。
    #[cfg(windows)]
    if state.config.secure_desktop {
        std::thread::spawn(|| {
            std::thread::sleep(Duration::from_secs(3));
            if let Err(error) = crate::gdi_desktop::selftest_input() {
                tracing::warn!(%error, "输入自检失败");
            }
        });
    }

    let listener = TcpListener::bind(("0.0.0.0", config.control_port))
        .await
        .with_context(|| format!("绑定控制端口 {} 失败", config.control_port))?;
    tracing::info!(
        port = config.control_port,
        name = %config.host_name,
        "控制通道监听中"
    );

    if config.audio_port != 0 && !config.secure_desktop {
        #[cfg(windows)]
        {
            let audio_state = state.clone();
            let audio_port = config.audio_port;
            tokio::spawn(async move {
                if let Err(error) = crate::audio::run_listener(audio_port, audio_state).await {
                    tracing::error!(%error, "音频通道监听结束");
                }
            });
        }
    }

    if config.file_port != 0 && !config.secure_desktop {
        #[cfg(windows)]
        {
        let file_state = state.clone();
        let file_port = config.file_port;
        tokio::spawn(async move {
            if let Err(error) = crate::files::run_listener(file_port, file_state).await {
                tracing::error!(%error, "文件通道监听结束");
            }
        });
        }
    }

    let video_state = state.clone();
    let video_port = config.video_port;
    tokio::spawn(async move {
        if let Err(error) = run_video_listener(video_port, video_state).await {
            tracing::error!(%error, "视频通道监听失败");
        }
    });

    loop {
        tokio::select! {
            _ = tokio::signal::ctrl_c() => {
                tracing::info!("收到 Ctrl-C，退出");
                break;
            }
            accepted = listener.accept() => {
                let (stream, peer) = match accepted {
                    Ok(pair) => pair,
                    Err(error) => {
                        // 被中途放弃的连接可能让 accept 报错，不能让监听循环整个退出。
                        tracing::warn!(%error, "接受控制连接失败，继续监听");
                        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
                        continue;
                    }
                };
                let state = state.clone();
                tokio::spawn(async move {
                    if let Err(error) = handle_control(stream, peer, state).await {
                        tracing::warn!(%peer, %error, "控制连接结束（错误）");
                    }
                });
            }
        }
    }

    Ok(())
}

async fn run_video_listener(port: u16, state: Arc<HostState>) -> Result<()> {
    let listener = TcpListener::bind(("0.0.0.0", port))
        .await
        .with_context(|| format!("绑定视频端口 {port} 失败"))?;
    tracing::info!(port, "视频通道监听中");

    loop {
        let (stream, peer) = match listener.accept().await {
            Ok(pair) => pair,
            Err(error) => {
                tracing::warn!(%error, "接受视频连接失败，继续监听");
                tokio::time::sleep(std::time::Duration::from_millis(100)).await;
                continue;
            }
        };
        let state = state.clone();
        tokio::spawn(async move {
            if let Err(error) = handle_video_connection(stream, peer, state).await {
                tracing::warn!(%peer, %error, "视频连接结束");
            }
        });
    }
}

async fn handle_video_connection(
    mut stream: TcpStream,
    peer: SocketAddr,
    state: Arc<HostState>,
) -> Result<()> {
    stream.set_nodelay(true).ok();

    let mut preamble = [0u8; StreamAuthPreamble::SIZE];
    stream
        .read_exact(&mut preamble)
        .await
        .context("读取视频通道首包失败")?;
    let token = StreamAuthPreamble::decode(&preamble).context("视频通道首包非法")?;

    let session = state
        .sessions
        .lock()
        .expect("sessions mutex poisoned")
        .get(&token)
        .cloned();

    let Some(session) = session else {
        bail!("未知视频 sessionToken");
    };
    tracing::info!(
        %peer,
        peer_id = %session.peer_id,
        device = %session.device_name,
        "视频通道鉴权通过"
    );

    state.video.register(stream, session).await?;
    Ok(())
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Flow {
    Continue,
    Close,
}

#[derive(Clone)]
enum AuthState {
    AwaitingInit,
    AwaitingProof(PendingAuth),
    AwaitingPin(PendingAuth),
    Authenticated,
}

#[derive(Clone)]
struct PendingAuth {
    client_pub: [u8; 32],
    client_name: String,
    client_nonce: Vec<u8>,
    client_eph: [u8; 32],
    host_nonce: [u8; 16],
    host_eph_pub: [u8; 32],
    session_key: [u8; 32],
    sas: String,
    use_encryption: bool,
    trusted: bool,
}

struct ControlConnection {
    state: Arc<HostState>,
    peer: SocketAddr,
    local_addr: SocketAddr,
    writer: OwnedWriteHalf,
    auth_state: AuthState,
    cipher: Option<Arc<SessionCipher>>,
    session: Option<SessionInfo>,
    client_pixel_width: Option<i64>,
    client_pixel_height: Option<i64>,
    /// 主控端上报的刷新率（Hz），用于决定虚拟屏刷新率。
    client_refresh_hz: Option<u32>,
    /// 已经推给这个主控端的剪贴板版本号。
    clipboard_version: u64,
}

impl ControlConnection {
    async fn send(&mut self, message: &ControlMessage) -> Result<()> {
        let frame = ControlMessageCodec::frame_encrypted(message, self.cipher.as_deref())?;
        self.writer.write_all(&frame).await?;
        Ok(())
    }

    async fn reject_auth(&mut self, reason: &str, fatal: bool) -> Result<()> {
        let mut result = ControlMessage::new(msg::AUTH_RESULT);
        result.authAccepted = Some(false);
        result.authFatal = Some(fatal);
        result.authError = Some(reason.to_string());
        self.send(&result).await
    }

    async fn handle(&mut self, message: ControlMessage) -> Result<Flow> {
        match self.auth_state.clone() {
            AuthState::AwaitingInit => {
                if message.r#type != msg::AUTH_INIT {
                    self.reject_auth("需要设备认证握手", true).await?;
                    return Ok(Flow::Close);
                }
                self.handle_auth_init(message).await?;
                Ok(Flow::Continue)
            }
            AuthState::AwaitingProof(pending) => {
                if message.r#type != msg::AUTH_PROOF {
                    self.reject_auth("认证流程顺序错误", true).await?;
                    return Ok(Flow::Close);
                }
                self.handle_auth_proof(message, pending).await
            }
            AuthState::AwaitingPin(pending) => {
                if message.r#type == msg::AUTH_PIN_SUBMIT {
                    self.handle_pin(message, pending).await
                } else {
                    Ok(Flow::Continue)
                }
            }
            AuthState::Authenticated => self.handle_authenticated(message).await,
        }
    }

    async fn handle_auth_init(&mut self, message: ControlMessage) -> Result<()> {
        let client_pub = message
            .clientPubKey
            .as_deref()
            .context("缺少 clientPubKey")?;
        let client_nonce = message.clientNonce.as_deref().context("缺少 clientNonce")?;
        let client_eph = message
            .clientEphemeralPubKey
            .as_deref()
            .context("缺少 clientEphemeralPubKey")?;

        if client_pub.len() != 32 || client_nonce.len() < 16 || client_eph.len() != 32 {
            self.reject_auth("无效的设备认证参数", true).await?;
            return Ok(());
        }

        let client_pub: [u8; 32] = client_pub.try_into().expect("length checked");
        let client_eph: [u8; 32] = client_eph.try_into().expect("length checked");
        let client_nonce = client_nonce.to_vec();

        let host_nonce: [u8; 16] = random_bytes();
        let host_eph = generate_ephemeral_secret();
        let host_eph_pub = ephemeral_public_key_bytes(&host_eph);

        let shared_secret =
            compute_shared_secret(&host_eph, &client_eph).context("X25519 密钥协商失败")?;
        let host_transcript = mrd_proto::host_challenge_transcript(
            &client_nonce,
            &host_nonce,
            &client_eph,
            &host_eph_pub,
            &client_pub,
        );
        let host_signature = sign(self.state.identity.signing_key(), &host_transcript);
        let session_key = derive_session_key(&shared_secret, &client_nonce, &host_nonce);
        let sas = compute_sas_code(&shared_secret, &client_nonce, &host_nonce)
            .unwrap_or_else(|| "000000".to_string());

        let use_encryption = self.state.config.encrypt || message.wantEncryption.unwrap_or(false);
        let trusted = self.state.config.trust_mode.is_trust_all();
        let client_name = message
            .clientName
            .clone()
            .filter(|name| !name.is_empty())
            .unwrap_or_else(|| fingerprint(&client_pub));

        let pending = PendingAuth {
            client_pub,
            client_name,
            client_nonce: client_nonce.clone(),
            client_eph,
            host_nonce,
            host_eph_pub,
            session_key,
            sas: sas.clone(),
            use_encryption,
            trusted,
        };
        self.auth_state = AuthState::AwaitingProof(pending.clone());

        let mut challenge = ControlMessage::new(msg::AUTH_CHALLENGE);
        challenge.hostPubKey = Some(self.state.identity.public_key().to_vec());
        challenge.name = Some(self.state.config.host_name.clone());
        challenge.hostNonce = Some(host_nonce.to_vec());
        challenge.hostEphemeralPubKey = Some(host_eph_pub.to_vec());
        challenge.hostSignature = Some(host_signature.to_vec());
        challenge.authStatus = Some(if trusted {
            "trusted".to_string()
        } else {
            "pendingPairing".to_string()
        });
        challenge.pinAvailable = Some(self.state.config.trust_mode.pin_available());
        challenge.useEncryption = Some(use_encryption);
        challenge.protocolVersion = Some(PROTOCOL_VERSION);
        challenge.platform = Some("windows".to_string());
        self.send(&challenge).await?;

        tracing::info!(
            peer = %self.peer,
            name = %pending.client_name,
            trusted,
            encrypted = use_encryption,
            sas = %pending.sas,
            "收到 authInit，已发送 authChallenge"
        );
        Ok(())
    }

    async fn handle_auth_proof(
        &mut self,
        message: ControlMessage,
        pending: PendingAuth,
    ) -> Result<Flow> {
        let signature = message
            .clientSignature
            .as_deref()
            .context("缺少 clientSignature")?;
        let transcript = mrd_proto::client_proof_transcript(
            &pending.client_nonce,
            &pending.host_nonce,
            &pending.client_eph,
            &pending.host_eph_pub,
            &self.state.identity.public_key(),
        );

        if !verify(&pending.client_pub, signature, &transcript) {
            self.reject_auth("设备签名验证失败", true).await?;
            return Ok(Flow::Close);
        }

        if pending.trusted {
            self.complete_auth(pending).await?;
            Ok(Flow::Continue)
        } else {
            tracing::info!(
                peer = %self.peer,
                sas = %pending.sas,
                "客户端签名有效，等待 6 位配对码"
            );
            self.auth_state = AuthState::AwaitingPin(pending);
            Ok(Flow::Continue)
        }
    }

    async fn handle_pin(&mut self, message: ControlMessage, pending: PendingAuth) -> Result<Flow> {
        let code = message.pairingCode.unwrap_or_default();
        let code = code.trim();
        if self.state.config.trust_mode.pin() == Some(code) {
            self.complete_auth(pending).await?;
            Ok(Flow::Continue)
        } else {
            self.reject_auth("配对码错误", true).await?;
            Ok(Flow::Close)
        }
    }

    async fn complete_auth(&mut self, pending: PendingAuth) -> Result<()> {
        let token: [u8; 32] = random_bytes();
        let session = SessionInfo {
            token,
            session_key: pending.session_key,
            use_encryption: pending.use_encryption,
            peer_id: mrd_proto::peer_id(&pending.client_pub),
            device_name: pending.client_name.clone(),
        };
        self.state
            .sessions
            .lock()
            .expect("sessions mutex poisoned")
            .insert(token, session.clone());

        let mut result = ControlMessage::new(msg::AUTH_RESULT);
        result.authAccepted = Some(true);
        result.authFatal = Some(false);
        result.useEncryption = Some(pending.use_encryption);
        result.sessionToken = Some(token.to_vec());
        // authResult 必须是切换密文前的最后一帧明文
        self.send(&result).await?;

        if pending.use_encryption {
            self.cipher = Some(Arc::new(SessionCipher::new(
                &pending.session_key,
                "CTRL",
                true,
            )));
        }
        self.session = Some(session);
        self.auth_state = AuthState::Authenticated;

        let host_ip = self.local_addr.ip().to_string();
        let mut hello = ControlMessage::new(msg::HELLO);
        hello.name = Some(self.state.config.host_name.clone());
        hello.host = Some(host_ip.clone());
        hello.udpPort = Some(self.state.config.video_port);
        hello.controlPort = Some(self.local_addr.port());
        // 0 表示该通道未启用；省略字段，客户端就不会去连 0 端口。
        hello.filePort = (self.state.config.file_port != 0).then_some(self.state.config.file_port);
        hello.audioPort =
            (self.state.config.audio_port != 0).then_some(self.state.config.audio_port);
        hello.candidates = Some(vec![NetworkCandidate {
            kind: "lan".to_string(),
            iface: String::new(),
            host: host_ip,
        }]);
        hello.platform = Some("windows".to_string());
        hello.cursorInVideo = Some(self.state.config.cursor_in_video);
        if self.state.config.secure_desktop || crate::gdi_desktop::is_service_reporting_locked() {
            hello.secureDesktop = Some(true);
        }
        hello.protocolVersion = Some(PROTOCOL_VERSION);
        self.send(&hello).await?;

        tracing::info!(
            peer = %self.peer,
            device = %pending.client_name,
            fingerprint = %fingerprint(&pending.client_pub),
            sas = %pending.sas,
            encrypted = pending.use_encryption,
            secure_desktop = ?hello.secureDesktop,
            "认证成功，已发送 hello"
        );
        Ok(())
    }

    async fn handle_authenticated(&mut self, message: ControlMessage) -> Result<Flow> {
        match message.r#type.as_str() {
            msg::PING => {
                let mut pong = ControlMessage::new(msg::PONG);
                pong.t = message.t;
                pong.h = Some(clock::now_micros());
                self.send(&pong).await?;
            }
            msg::CLIENT_INFO => {
                self.client_pixel_width = message.pixelWidth;
                self.client_pixel_height = message.pixelHeight;
                self.client_refresh_hz = message.refreshHz;
                tracing::debug!(
                    peer = %self.peer,
                    width = ?self.client_pixel_width,
                    height = ?self.client_pixel_height,
                    scale = ?message.scale,
                    "收到 clientInfo"
                );
                #[cfg(windows)]
                self.apply_virtual_display(message.scale);
            }
            msg::MOUSE | msg::BUTTON | msg::SCROLL | msg::KEY => {
                #[cfg(windows)]
                {
                    self.state
                        .input
                        .lock()
                        .expect("input mutex poisoned")
                        .handle(&message);
                }
                #[cfg(not(windows))]
                tracing::trace!(
                    peer = %self.peer,
                    kind = %message.r#type,
                    x = ?message.x,
                    y = ?message.y,
                    "输入事件（非 Windows 平台忽略）"
                );
            }
            msg::KEYFRAME => {
                tracing::debug!(peer = %self.peer, "客户端请求 IDR");
                self.state.video.request_keyframe();
            }
            msg::STREAM_TUNING => {
                tracing::debug!(
                    peer = %self.peer,
                    constant_fps = ?message.constantFPS,
                    paused = ?message.streamPaused,
                    "streamTuning"
                );
            }
            msg::LOGIN => {
                let user = message.loginUser.clone().unwrap_or_default();
                let password = message.loginPassword.clone().unwrap_or_default();
                let domain = message.loginDomain.clone().filter(|d| !d.is_empty());
                if user.is_empty() || password.is_empty() {
                    let mut reply = ControlMessage::new(msg::LOGIN_RESULT);
                    reply.loginOk = Some(false);
                    reply.loginError = Some("账号或密码为空".into());
                    self.send(&reply).await?;
                    return Ok(Flow::Continue);
                }
                let is_secure_host = self.state.config.secure_desktop;
                tracing::info!(peer = %self.peer, user = %user, is_secure_host, "收到登录请求");
                let result = tokio::task::spawn_blocking(move || {
                    if is_secure_host {
                        let session_id = unsafe {
                            windows::Win32::System::RemoteDesktop::WTSGetActiveConsoleSessionId()
                        };
                        if session_id == 0xFFFF_FFFF {
                            anyhow::bail!("没有活动的控制台会话");
                        }
                        crate::gdi_desktop::interactive_logon(
                            &user,
                            &password,
                            domain.as_deref(),
                            session_id,
                        )
                    } else {
                        crate::gdi_desktop::service_relay_logon(
                            &user,
                            &password,
                            domain.as_deref(),
                        )
                    }
                })
                .await;
                let (ok, error) = match result {
                    Ok(Ok(())) => (true, None),
                    Ok(Err(error)) => (false, Some(error.to_string())),
                    Err(error) => (false, Some(format!("登录任务失败：{error}"))),
                };
                let mut reply = ControlMessage::new(msg::LOGIN_RESULT);
                reply.loginOk = Some(ok);
                if let Some(error) = &error {
                    reply.loginError = Some(error.clone());
                }
                self.send(&reply).await?;
                tracing::info!(peer = %self.peer, ok, error = ?error, "登录结果已回复");
            }
            msg::CLIPBOARD => {
                let text_len = message.clipboardText.as_ref().map(String::len);
                let png_len = message.clipboardPNGData.as_ref().map(Vec::len);
                let applied = apply_remote_clipboard(&self.state, &message);
                tracing::debug!(
                    peer = %self.peer,
                    text = ?text_len,
                    png = ?png_len,
                    applied,
                    "收到主控端剪贴板"
                );
            }
            other => {
                tracing::debug!(peer = %self.peer, kind = other, "忽略未处理的控制消息");
            }
        }
        Ok(Flow::Continue)
    }

    fn cleanup(&self) {
        #[cfg(windows)]
        self.state
            .input
            .lock()
            .expect("input mutex poisoned")
            .release_all();
        if let Some(session) = &self.session {
            self.state
                .sessions
                .lock()
                .expect("sessions mutex poisoned")
                .remove(&session.token);
        }
        #[cfg(windows)]
        self.restore_physical_primary();
    }

    /// 主控端上报屏幕像素尺寸后，把 VDD 调成目标分辨率/刷新率/DPI 并设为主屏。
    ///
    /// 三项都可以在配置里写死（`--vdd-resolution/--vdd-hz/--vdd-scale` 或 `host.json`），
    /// 没写死就跟随主控端：分辨率 = 上报的像素尺寸，DPI = `backingScaleFactor × 100%`。
    #[cfg(windows)]
    fn apply_virtual_display(&self, scale: Option<f64>) {
        let Some(vdd) = self.state.config.vdd.clone() else {
            return;
        };
        // 分辨率：配置优先，其次主控端上报的像素尺寸。
        let target = match vdd.resolution {
            Some((width, height)) => Some((width, height)),
            None => match (self.client_pixel_width, self.client_pixel_height) {
                (Some(width), Some(height)) => {
                    let (Ok(width), Ok(height)) = (u32::try_from(width), u32::try_from(height))
                    else {
                        return;
                    };
                    // 太小的尺寸多半是窗口异常；夹到 VDD 能接受的范围内。
                    let width = width & !1;
                    let height = height & !1;
                    if !(800..=7680).contains(&width) || !(600..=4320).contains(&height) {
                        return;
                    }
                    Some((width, height))
                }
                _ => None,
            },
        };
        let Some((width, height)) = target else {
            tracing::warn!("还没拿到主控端分辨率，暂时沿用当前虚拟屏尺寸");
            return;
        };

        let hz = vdd.effective_hz(self.client_refresh_hz);
        let dpi_percent = vdd.effective_scale_percent(scale);
        let layout = vdd.layout;

        {
            let mut runtime = self.state.display.lock().unwrap();
            if runtime.configured == Some((width, height, hz, dpi_percent)) {
                return;
            }
            // 先占位，避免同一尺寸的重复 clientInfo 触发多次配置。
            runtime.configured = Some((width, height, hz, dpi_percent));
        }

        let state = self.state.clone();
        tracing::info!(
            width,
            height,
            hz,
            dpi_percent,
            layout = ?layout,
            resolution_source = if vdd.resolution.is_some() { "config" } else { "client" },
            hz_source = if vdd.refresh_hz.is_some() { "config" } else { "client" },
            scale_source = if vdd.scale_percent.is_some() { "config" } else { "client" },
            "配置虚拟屏"
        );
        tokio::task::spawn_blocking(move || {
            // 设备重启后第一次枚举有时会赶在 DisplayConfig 更新前，允许重试一次。
            let mut last_error = None;
            for attempt in 1..=2 {
                match apply_virtual_display_now(width, height, hz, dpi_percent, layout) {
                    Ok(()) => {
                        tracing::info!(
                            width,
                            height,
                            hz,
                            dpi_percent,
                            attempt,
                            "虚拟屏已就绪，重启采集"
                        );
                        crate::display::log_topology("切换虚拟屏后");
                        if let Some(capture) = &state.capture {
                            // 帧率自动跟刷新率：连接前不知道客户端多少 Hz，这里补上。
                            if state.config.fps_auto {
                                capture.set_fps(hz);
                            }
                            capture.restart();
                        }
                        return;
                    }
                    Err(error) => {
                        tracing::warn!(%error, attempt, "配置虚拟屏失败");
                        last_error = Some(error);
                        std::thread::sleep(Duration::from_millis(1500));
                    }
                }
            }
            if let Some(error) = last_error {
                tracing::error!(%error, "虚拟屏配置失败，继续使用当前显示器");
            }
            state.display.lock().unwrap().configured = None;
        });
    }

    /// 最后一个控制会话断开后，把主屏还给物理显示器。
    #[cfg(windows)]
    fn restore_physical_primary(&self) {
        if self.state.config.vdd.is_none() {
            return;
        }
        let empty = self
            .state
            .sessions
            .lock()
            .expect("sessions mutex poisoned")
            .is_empty();
        if !empty {
            return;
        }
        let (physical, physical_mode, configured) = {
            let runtime = self.state.display.lock().unwrap();
            (
                runtime.physical_primary.clone(),
                runtime.physical_mode.clone(),
                runtime.configured.is_some(),
            )
        };
        let (Some(physical), true) = (physical, configured) else {
            return;
        };
        self.state.display.lock().unwrap().configured = None;
        tokio::task::spawn_blocking(move || {
            if let Err(error) = crate::display::extend_all() {
                tracing::warn!(%error, "恢复扩展拓扑失败");
            }
            // 克隆期间物理屏的模式可能被拉成和虚拟屏一致，这里还回去。
            if let Some((device, width, height, hz)) = physical_mode {
                if let Err(error) = crate::display::set_mode(&device, width, height, hz) {
                    tracing::warn!(%error, "恢复物理屏模式失败");
                }
            }
            if let Err(error) = crate::display::restore_primary(&physical) {
                tracing::warn!(%error, "恢复物理主屏失败");
            } else {
                tracing::info!(device = %physical, "显示布局已还原");
                crate::display::log_topology("恢复显示布局后");
            }
        });
    }
}

/// 把虚拟屏调成主控端的分辨率/DPI 并设为主屏（阻塞调用，需在 `spawn_blocking` 里跑）。
#[cfg(windows)]
fn apply_virtual_display_now(
    width: u32,
    height: u32,
    hz: u32,
    dpi_percent: u32,
    layout: crate::config::VddLayout,
) -> Result<()> {
    crate::display::ensure_mode(width, height, hz)?;
    let display = crate::display::find_virtual_display()
        .ok_or_else(|| anyhow::anyhow!("配置后仍找不到虚拟屏"))?;
    crate::display::set_mode(&display.device, width, height, hz)?;
    crate::display::set_dpi_percent(&display.device, dpi_percent)?;
    match layout {
        crate::config::VddLayout::Clone => {
            // 镜像要求两块屏的时序完全一致：先把物理屏也调到同一模式（退出时还原）。
            if let Some(physical) = crate::display::physical_primary_device() {
                if let Err(error) = crate::display::set_mode(&physical, width, height, hz) {
                    tracing::warn!(%error, "把物理屏切到镜像模式失败");
                }
            }
            // 镜像：一个桌面，物理屏显示和虚拟屏同一画面。
            crate::display::clone_all()?;
            if !crate::display::is_cloned() {
                // 分辨率/刷新率对不上时无法镜像，退回扩展 + 设主屏，并明确告警。
                tracing::warn!("克隆拓扑没生效（两块屏分辨率/刷新率不一致？），退回扩展模式");
                crate::display::set_primary(&display.device)?;
            }
            Ok(())
        }
        crate::config::VddLayout::Extend => crate::display::set_primary(&display.device),
    }
}

/// 当前剪贴板待推送版本号（连接建立时用来对齐）。
#[cfg(windows)]
fn state_version(state: &HostState) -> u64 {
    state
        .clipboard
        .lock()
        .map(|guard| guard.version)
        .unwrap_or(0)
}

#[cfg(not(windows))]
fn state_version(_state: &HostState) -> u64 {
    0
}

/// 把主控端发来的剪贴板写进本机（Windows 才有真实实现）。
#[cfg(windows)]
fn apply_remote_clipboard(state: &HostState, message: &ControlMessage) -> bool {
    crate::clipboard::apply_remote(state, message)
}

#[cfg(not(windows))]
fn apply_remote_clipboard(_state: &HostState, _message: &ControlMessage) -> bool {
    false
}

/// 有新剪贴板内容时推给这个主控端。
#[cfg(windows)]
async fn push_clipboard(connection: &mut ControlConnection) -> Result<()> {
    if connection.session.is_none() || connection.state.config.secure_desktop {
        return Ok(());
    }
    let pending = {
        let guard = connection
            .state
            .clipboard
            .lock()
            .map_err(|_| anyhow::anyhow!("剪贴板状态锁中毒"))?;
        if guard.version <= connection.clipboard_version {
            return Ok(());
        }
        (guard.version, guard.pending.clone())
    };
    connection.clipboard_version = pending.0;
    if let Some(message) = pending.1 {
        connection.send(&message).await?;
        tracing::debug!(peer = %connection.peer, "已推送剪贴板");
    }
    Ok(())
}

#[cfg(not(windows))]
async fn push_clipboard(_connection: &mut ControlConnection) -> Result<()> {
    Ok(())
}

async fn handle_control(stream: TcpStream, peer: SocketAddr, state: Arc<HostState>) -> Result<()> {
    tracing::info!(%peer, "控制连接已接受");
    stream.set_nodelay(true).ok();
    let local_addr = stream.local_addr()?;
    let (mut reader, writer) = stream.into_split();
    // 连接建立时对齐当前版本：不会把连上之前复制的东西推过去。
    let clipboard_version = state_version(&state);

    let mut connection = ControlConnection {
        state,
        peer,
        local_addr,
        writer,
        auth_state: AuthState::AwaitingInit,
        cipher: None,
        session: None,
        client_pixel_width: None,
        client_pixel_height: None,
        client_refresh_hz: None,
        clipboard_version,
    };
    let mut framer = MessageFramer::new();
    let mut buffer = [0u8; 16 * 1024];
    let mut clipboard_ticker = tokio::time::interval(std::time::Duration::from_millis(200));
    clipboard_ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);

    loop {
        let count = tokio::select! {
            read = reader.read(&mut buffer) => match read {
                Ok(0) => break,
                Ok(count) => count,
                Err(error) => {
                    tracing::debug!(%peer, %error, "控制通道读错误");
                    break;
                }
            },
            _ = clipboard_ticker.tick() => {
                if let Err(error) = push_clipboard(&mut connection).await {
                    tracing::debug!(%peer, %error, "推送剪贴板失败");
                    break;
                }
                continue;
            }
        };

        for payload in framer.append(&buffer[..count]) {
            let plain =
                match ControlMessageCodec::open_payload(&payload, connection.cipher.as_deref()) {
                    Ok(plain) => plain,
                    Err(error) => {
                        tracing::warn!(%peer, %error, "控制消息解密失败");
                        connection.cleanup();
                        return Ok(());
                    }
                };
            let message = match ControlMessageCodec::decode(&plain) {
                Ok(message) => message,
                Err(error) => {
                    tracing::warn!(%peer, %error, "控制消息 JSON 解码失败");
                    connection.cleanup();
                    return Ok(());
                }
            };

            match connection.handle(message).await {
                Ok(Flow::Continue) => {}
                Ok(Flow::Close) => {
                    tracing::info!(%peer, "控制连接按协议关闭");
                    connection.cleanup();
                    return Ok(());
                }
                Err(error) => {
                    tracing::warn!(%peer, %error, "控制消息处理失败");
                    connection.cleanup();
                    return Err(error);
                }
            }
        }

        if framer.has_protocol_error() {
            tracing::warn!(%peer, "控制通道分帧错误");
            break;
        }
    }

    connection.cleanup();
    Ok(())
}
