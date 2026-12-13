//! 端到端认证握手测试：启动真实 `mrd-host` 子进程，用 `mrd-proto` 客户端完成
//! authInit → authChallenge → authProof → authResult → hello → ping/pong。
//!
//! 覆盖明文和加密两条控制通道路径。

use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result};
use mrd_proto::{
    SessionCipher,
    auth::{
        compute_sas_code, compute_shared_secret, derive_session_key, ephemeral_public_key_bytes,
        generate_ephemeral_secret, generate_signing_key, random_bytes, sign,
        signing_public_key_bytes, verify,
    },
    control::{ControlMessage, ControlMessageCodec, msg},
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpStream,
    time::sleep,
};

struct ChildGuard(Child);

impl Drop for ChildGuard {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

struct HostProcess {
    _guard: ChildGuard,
    control_port: u16,
    video_port: u16,
    temp_dir: PathBuf,
}

impl Drop for HostProcess {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.temp_dir);
    }
}

struct AuthedSession {
    stream: TcpStream,
    cipher: Option<SessionCipher>,
    #[allow(dead_code)]
    session_key: [u8; 32],
    #[allow(dead_code)]
    token: Vec<u8>,
}

fn bind_two_free_ports() -> (u16, u16) {
    let first = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let second = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let first_port = first.local_addr().unwrap().port();
    let second_port = second.local_addr().unwrap().port();
    drop(first);
    drop(second);
    assert_ne!(first_port, second_port);
    (first_port, second_port)
}

async fn start_host(extra_args: &[&str]) -> Result<HostProcess> {
    let (control_port, video_port) = bind_two_free_ports();
    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let temp_dir =
        std::env::temp_dir().join(format!("mrd-host-test-{}-{stamp}", std::process::id()));
    std::fs::create_dir_all(&temp_dir)?;
    let identity_path = temp_dir.join("device_identity.key");

    let child = Command::new(env!("CARGO_BIN_EXE_mrd-host"))
        .args(extra_args)
        .arg("--control-port")
        .arg(control_port.to_string())
        .arg("--video-port")
        .arg(video_port.to_string())
        .arg("--file-port")
        .arg("0")
        .arg("--audio-port")
        .arg("0")
        .arg("--identity-path")
        .arg(&identity_path)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .context("启动 mrd-host 失败")?;

    Ok(HostProcess {
        _guard: ChildGuard(child),
        control_port,
        video_port,
        temp_dir,
    })
}

async fn connect_control(port: u16) -> Result<TcpStream> {
    for _ in 0..40 {
        match TcpStream::connect(("127.0.0.1", port)).await {
            Ok(stream) => return Ok(stream),
            Err(_) => sleep(Duration::from_millis(50)).await,
        }
    }
    anyhow::bail!("mrd-host 未在 2s 内监听控制端口 {port}")
}

async fn read_frame(stream: &mut TcpStream) -> Result<Vec<u8>> {
    let mut length = [0u8; 4];
    stream.read_exact(&mut length).await?;
    let length = u32::from_be_bytes(length) as usize;
    let mut payload = vec![0u8; length];
    stream.read_exact(&mut payload).await?;
    Ok(payload)
}

async fn read_message(
    stream: &mut TcpStream,
    cipher: Option<&SessionCipher>,
) -> Result<ControlMessage> {
    let payload = read_frame(stream).await?;
    let plain = ControlMessageCodec::open_payload(&payload, cipher)?;
    Ok(ControlMessageCodec::decode(&plain)?)
}

async fn send_message(
    stream: &mut TcpStream,
    message: &ControlMessage,
    cipher: Option<&SessionCipher>,
) -> Result<()> {
    let frame = ControlMessageCodec::frame_encrypted(message, cipher)?;
    stream.write_all(&frame).await?;
    Ok(())
}

fn bytes<const N: usize>(value: Option<Vec<u8>>) -> Result<[u8; N]> {
    value
        .context("缺少字段")?
        .try_into()
        .map_err(|_| anyhow::anyhow!("字段长度不匹配"))
}

async fn handshake(
    control_port: u16,
    video_port: u16,
    want_encryption: bool,
    pin: Option<&str>,
) -> Result<AuthedSession> {
    let mut stream = connect_control(control_port).await?;

    let client_key = generate_signing_key();
    let client_pub = signing_public_key_bytes(&client_key);
    let client_eph = generate_ephemeral_secret();
    let client_eph_pub = ephemeral_public_key_bytes(&client_eph);
    let client_nonce: [u8; 16] = random_bytes();

    let mut init = ControlMessage::new(msg::AUTH_INIT);
    init.clientPubKey = Some(client_pub.to_vec());
    init.clientName = Some("handshake-test".to_string());
    init.clientNonce = Some(client_nonce.to_vec());
    init.clientEphemeralPubKey = Some(client_eph_pub.to_vec());
    init.wantEncryption = Some(want_encryption);
    send_message(&mut stream, &init, None).await?;

    let challenge = read_message(&mut stream, None).await?;
    assert_eq!(challenge.r#type, msg::AUTH_CHALLENGE);
    assert_eq!(challenge.platform.as_deref(), Some("windows"));
    assert_eq!(
        challenge.authStatus.as_deref(),
        Some(if pin.is_some() {
            "pendingPairing"
        } else {
            "trusted"
        })
    );
    assert_eq!(challenge.pinAvailable, Some(pin.is_some()));
    assert_eq!(challenge.useEncryption, Some(want_encryption));

    let host_pub: [u8; 32] = bytes(challenge.hostPubKey.clone())?;
    let host_nonce: [u8; 16] = bytes(challenge.hostNonce.clone())?;
    let host_eph_pub: [u8; 32] = bytes(challenge.hostEphemeralPubKey.clone())?;
    let host_signature = challenge
        .hostSignature
        .clone()
        .context("缺少 hostSignature")?;

    let host_transcript = mrd_proto::host_challenge_transcript(
        &client_nonce,
        &host_nonce,
        &client_eph_pub,
        &host_eph_pub,
        &client_pub,
    );
    assert!(verify(&host_pub, &host_signature, &host_transcript));

    let shared = compute_shared_secret(&client_eph, &host_eph_pub).context("X25519 失败")?;
    let session_key = derive_session_key(&shared, &client_nonce, &host_nonce);
    let sas = compute_sas_code(&shared, &client_nonce, &host_nonce).unwrap();
    assert_eq!(sas.len(), 6);

    let client_transcript = mrd_proto::client_proof_transcript(
        &client_nonce,
        &host_nonce,
        &client_eph_pub,
        &host_eph_pub,
        &host_pub,
    );
    let client_signature = sign(&client_key, &client_transcript);

    let mut proof = ControlMessage::new(msg::AUTH_PROOF);
    proof.clientSignature = Some(client_signature.to_vec());
    send_message(&mut stream, &proof, None).await?;

    if let Some(pin) = pin {
        let mut submit = ControlMessage::new(msg::AUTH_PIN_SUBMIT);
        submit.pairingCode = Some(pin.to_string());
        send_message(&mut stream, &submit, None).await?;
    }

    let result = read_message(&mut stream, None).await?;
    assert_eq!(result.r#type, msg::AUTH_RESULT);
    assert_eq!(result.authAccepted, Some(true));
    assert_eq!(result.useEncryption, Some(want_encryption));
    let token = result.sessionToken.context("缺少 sessionToken")?;
    assert_eq!(token.len(), 32);

    // 客户端在收到 authResult 后切换密文；hello 已经在密文路径上。
    let cipher = if want_encryption {
        Some(SessionCipher::new(&session_key, "CTRL", false))
    } else {
        None
    };

    let hello = read_message(&mut stream, cipher.as_ref()).await?;
    assert_eq!(hello.r#type, msg::HELLO);
    assert!(hello.name.is_some());
    assert_eq!(hello.udpPort, Some(video_port));
    assert_eq!(hello.controlPort, Some(control_port));

    Ok(AuthedSession {
        stream,
        cipher,
        session_key,
        token,
    })
}

async fn ping_pong(session: &mut AuthedSession) -> Result<()> {
    let mut ping = ControlMessage::new(msg::PING);
    ping.t = Some(123_456);
    send_message(&mut session.stream, &ping, session.cipher.as_ref()).await?;
    let pong = read_message(&mut session.stream, session.cipher.as_ref()).await?;
    assert_eq!(pong.r#type, msg::PONG);
    assert_eq!(pong.t, Some(123_456));
    assert!(pong.h.unwrap_or(0) > 0);
    Ok(())
}

#[tokio::test]
async fn full_auth_handshake_plaintext() -> Result<()> {
    let host = start_host(&["--trust-all"]).await?;
    let mut session = handshake(host.control_port, host.video_port, false, None).await?;
    assert!(session.cipher.is_none());
    ping_pong(&mut session).await?;
    Ok(())
}

#[tokio::test]
async fn full_auth_handshake_encrypted() -> Result<()> {
    let host = start_host(&["--trust-all"]).await?;
    let mut session = handshake(host.control_port, host.video_port, true, None).await?;
    assert!(session.cipher.is_some());
    ping_pong(&mut session).await?;
    Ok(())
}

#[tokio::test]
async fn full_auth_handshake_with_pin() -> Result<()> {
    let host = start_host(&["--pin", "123456"]).await?;
    let mut session = handshake(host.control_port, host.video_port, false, Some("123456")).await?;
    assert!(session.cipher.is_none());
    ping_pong(&mut session).await?;
    Ok(())
}
