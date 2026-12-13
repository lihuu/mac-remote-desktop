//! 会话通道加密（AES-256-GCM）。
//!
//! 与 Swift 端 `SessionAESGCMCipher` 完全一致：
//! - 每个方向独立密钥：`HKDF-SHA256(sessionKey, salt="MRD-CHANNEL-SALT-V1", info="{CHANNEL}-HOST|CLIENT")`
//! - 12 字节 nonce：`4B 方向前缀 + 8B 大端计数器`
//! - 封装格式：`[8B counter][ciphertext][16B tag]`
//! - 发送计数器从 1 开始；接收端只接受 `counter >= expected`，防重放
//! - AAD 由调用方提供：控制通道为空，视频/音频用包头，文件用 1 字节 type

use aes_gcm::{
    Aes256Gcm, Nonce,
    aead::{Aead, KeyInit, Payload},
};
use hkdf::Hkdf;
use parking_lot::Mutex;
use sha2::Sha256;

const CHANNEL_SALT: &[u8] = b"MRD-CHANNEL-SALT-V1";
const HOST_TO_CLIENT_PREFIX: [u8; 4] = *b"H2C!";
const CLIENT_TO_HOST_PREFIX: [u8; 4] = *b"C2H!";

struct Inner {
    send_key: [u8; 32],
    recv_key: [u8; 32],
    send_prefix: [u8; 4],
    recv_prefix: [u8; 4],
    send_counter: u64,
    expected_recv_counter: u64,
}

/// 一个方向的会话加密器。内部用互斥锁保护计数器，可跨线程共享。
pub struct SessionCipher {
    inner: Mutex<Inner>,
}

impl SessionCipher {
    pub fn new(session_key: &[u8], channel: &str, is_host: bool) -> Self {
        let host_key = derive_channel_key(session_key, &format!("{channel}-HOST"));
        let client_key = derive_channel_key(session_key, &format!("{channel}-CLIENT"));

        let (send_key, recv_key, send_prefix, recv_prefix) = if is_host {
            (
                host_key,
                client_key,
                HOST_TO_CLIENT_PREFIX,
                CLIENT_TO_HOST_PREFIX,
            )
        } else {
            (
                client_key,
                host_key,
                CLIENT_TO_HOST_PREFIX,
                HOST_TO_CLIENT_PREFIX,
            )
        };

        Self {
            inner: Mutex::new(Inner {
                send_key,
                recv_key,
                send_prefix,
                recv_prefix,
                send_counter: 1,
                expected_recv_counter: 1,
            }),
        }
    }

    /// 加密并返回 `[8B counter][ciphertext + 16B tag]`。
    pub fn seal(&self, plaintext: &[u8], aad: &[u8]) -> Option<Vec<u8>> {
        let mut inner = self.inner.lock();
        let counter = inner.send_counter;
        inner.send_counter = inner.send_counter.wrapping_add(1);

        let nonce_bytes = make_nonce(inner.send_prefix, counter);
        let cipher = Aes256Gcm::new_from_slice(&inner.send_key).ok()?;
        let sealed = cipher
            .encrypt(
                Nonce::from_slice(&nonce_bytes),
                Payload {
                    msg: plaintext,
                    aad,
                },
            )
            .ok()?;

        let mut out = Vec::with_capacity(8 + sealed.len());
        out.extend_from_slice(&counter.to_be_bytes());
        out.extend_from_slice(&sealed);
        Some(out)
    }

    /// 解开 `[8B counter][ciphertext + 16B tag]`，并推进接收计数器。
    pub fn open(&self, sealed_data: &[u8], aad: &[u8]) -> Option<Vec<u8>> {
        if sealed_data.len() < 8 + 16 {
            return None;
        }
        let counter = u64::from_be_bytes(sealed_data[0..8].try_into().ok()?);

        let mut inner = self.inner.lock();
        if counter < inner.expected_recv_counter {
            return None;
        }

        let nonce_bytes = make_nonce(inner.recv_prefix, counter);
        let cipher = Aes256Gcm::new_from_slice(&inner.recv_key).ok()?;
        let plaintext = cipher
            .decrypt(
                Nonce::from_slice(&nonce_bytes),
                Payload {
                    msg: &sealed_data[8..],
                    aad,
                },
            )
            .ok()?;

        inner.expected_recv_counter = counter.wrapping_add(1);
        Some(plaintext)
    }
}

fn make_nonce(prefix: [u8; 4], counter: u64) -> [u8; 12] {
    let mut nonce = [0u8; 12];
    nonce[0..4].copy_from_slice(&prefix);
    nonce[4..12].copy_from_slice(&counter.to_be_bytes());
    nonce
}

/// HKDF-SHA256 派生单个通道方向的 32 字节密钥。
pub fn derive_channel_key(session_key: &[u8], label: &str) -> [u8; 32] {
    let hkdf = Hkdf::<Sha256>::new(Some(CHANNEL_SALT), session_key);
    let mut okm = [0u8; 32];
    hkdf.expand(label.as_bytes(), &mut okm)
        .expect("32 bytes is a valid HKDF output length");
    okm
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn host_and_client_round_trip_with_aad() {
        let session_key = [7u8; 32];
        let host = SessionCipher::new(&session_key, "VIDEO", true);
        let client = SessionCipher::new(&session_key, "VIDEO", false);

        let aad = b"hdr-28-bytes";
        let plaintext = b"hevc-idr-frame-payload";
        let sealed = host.seal(plaintext, aad).unwrap();
        assert_eq!(sealed.len(), plaintext.len() + 24);
        assert_eq!(u64::from_be_bytes(sealed[0..8].try_into().unwrap()), 1);

        // 错误 AAD 拒绝
        assert!(client.open(&sealed, b"tampered-hdr").is_none());
        // 正确 AAD 解开
        let opened = client.open(&sealed, aad).unwrap();
        assert_eq!(opened, plaintext);
        // 重放拒绝
        assert!(client.open(&sealed, aad).is_none());
    }

    #[test]
    fn channels_are_isolated() {
        let session_key = [9u8; 32];
        let video_host = SessionCipher::new(&session_key, "VIDEO", true);
        let audio_client = SessionCipher::new(&session_key, "AUDIO", false);

        let sealed = video_host.seal(b"frame", b"").unwrap();
        assert!(audio_client.open(&sealed, b"").is_none());
    }

    #[test]
    fn counter_gaps_are_allowed_but_replays_are_not() {
        let session_key = [3u8; 32];
        let host = SessionCipher::new(&session_key, "CTRL", true);
        let client = SessionCipher::new(&session_key, "CTRL", false);

        let first = host.seal(b"one", b"").unwrap();
        let second = host.seal(b"two", b"").unwrap();

        // 先收到第二包：counter 2 >= expected 1，允许
        assert_eq!(client.open(&second, b"").unwrap(), b"two");
        // 再收到第一包：counter 1 < expected 3，拒绝
        assert!(client.open(&first, b"").is_none());
    }
}
