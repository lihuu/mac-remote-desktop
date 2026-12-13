//! 控制通道消息。
//!
//! 线格式：TCP + `[4B 大端长度][JSON]`，可选 AES-GCM。
//! `ControlMessage` 刻意保持「扁平 + 全可选字段」：跨版本时新增字段不会破坏旧实现，
//! 未识别字段由 serde 默认忽略。

use serde::{Deserialize, Serialize};
use serde_with::skip_serializing_none;

use crate::{
    crypto::SessionCipher,
    error::{ProtocolError, Result},
    framing::wrap_length_prefixed,
};

/// 消息类型常量，与 Swift 端 `Msg` 一一对应。
pub mod msg {
    pub const AUTH_INIT: &str = "authInit";
    pub const AUTH_CHALLENGE: &str = "authChallenge";
    pub const AUTH_PROOF: &str = "authProof";
    pub const AUTH_PIN_SUBMIT: &str = "authPinSubmit";
    pub const AUTH_RESULT: &str = "authResult";
    pub const HELLO: &str = "hello";
    pub const CLIENT_INFO: &str = "clientInfo";
    pub const PING: &str = "ping";
    pub const PONG: &str = "pong";
    pub const MOUSE: &str = "mouse";
    pub const BUTTON: &str = "button";
    pub const SCROLL: &str = "scroll";
    pub const KEY: &str = "key";
    pub const KEYFRAME: &str = "keyframe";
    pub const STREAM_TUNING: &str = "streamTuning";
    pub const CLIPBOARD: &str = "clipboard";
    pub const CURSOR_SHAPE: &str = "cursorShape";
    pub const HOST_STATS: &str = "hostStats";
    /// 主控端 → 被控端：在登录界面上用账号密码完成交互式登录（不需要往安全桌面注入按键）。
    pub const LOGIN: &str = "login";
    /// 被控端 → 主控端：登录结果。
    pub const LOGIN_RESULT: &str = "loginResult";
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NetworkCandidate {
    /// "thunderbolt" | "lan"
    pub kind: String,
    /// "bridge0", "en0", "Ethernet", ...
    pub iface: String,
    pub host: String,
}

/// 控制消息 DTO。
///
/// 字段名刻意与线上 JSON 完全一致（包括 `constantFPS` 这类缩写），
/// 避免因 serde rename 规则产生大小写偏差。
#[skip_serializing_none]
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, Default)]
#[allow(non_snake_case)]
pub struct ControlMessage {
    #[serde(rename = "type")]
    pub r#type: String,

    // ---- 新增的版本/能力字段（旧客户端不发送，新 Host 可选读取）----
    pub protocolVersion: Option<u32>,
    /// "macos" | "windows"
    pub platform: Option<String>,
    /// 被控端把光标烧进了视频帧（true）还是由主控端本地绘制（false）。
    pub cursorInVideo: Option<bool>,
    /// 例如 ["hevc", "h264", "audio_pcm_f32", "file", "clipboard", "cursor"]
    pub caps: Option<Vec<String>>,

    pub x: Option<f64>,
    pub y: Option<f64>,
    pub button: Option<i64>,
    pub down: Option<bool>,
    pub count: Option<i64>,
    pub dx: Option<f64>,
    pub dy: Option<f64>,
    pub keyCode: Option<u16>,
    /// USB HID Usage ID（Keyboard/Keypad page 0x07），平台无关的物理键位。
    /// 旧客户端不发送；Windows Host 应优先使用它，缺失时再回退到 `keyCode` 映射。
    pub hidUsage: Option<u16>,
    /// 中性修饰键位掩码：shift=1, ctrl=2, alt=4, meta=8, caps=16, fn=32。
    pub modifiers: Option<u32>,
    /// `NSEvent.ModifierFlags.rawValue`（旧字段；Windows Host 应优先使用新协议的 `modifiers`）。
    pub flags: Option<u64>,
    /// 客户端时间（微秒）
    pub t: Option<u64>,
    /// 被控端时间（微秒）
    pub h: Option<u64>,
    pub name: Option<String>,
    pub host: Option<String>,
    /// 历史命名：实际是视频 TCP 端口。
    pub udpPort: Option<u16>,
    pub controlPort: Option<u16>,
    pub filePort: Option<u16>,
    pub audioPort: Option<u16>,
    pub candidates: Option<Vec<NetworkCandidate>>,

    pub pixelWidth: Option<i64>,
    pub pixelHeight: Option<i64>,
    pub scale: Option<f64>,
    /// 主控端显示器刷新率（Hz）；旧客户端不发送，Host 端据此决定虚拟屏刷新率。
    pub refreshHz: Option<u32>,
    /// 目标显示器稳定 ID（新增，可选；多屏时使用）。
    pub displayID: Option<String>,
    pub constantFPS: Option<bool>,
    pub streamPaused: Option<bool>,

    /// 登录界面阶段：账号 / 密码 / 域名（本机账号留空即可）。
    pub loginUser: Option<String>,
    pub loginPassword: Option<String>,
    pub loginDomain: Option<String>,
    /// 登录结果：成功与否 / 错误信息 / 当前是否停在登录界面。
    pub loginOk: Option<bool>,
    pub loginError: Option<String>,
    /// 被控端是否停在登录界面（需要主控端提供账号密码）。
    pub secureDesktop: Option<bool>,

    pub clipboardText: Option<String>,
    #[serde(default, with = "base64_option")]
    pub clipboardPNGData: Option<Vec<u8>>,

    #[serde(default, with = "base64_option")]
    pub cursorPNG: Option<Vec<u8>>,
    pub cursorWidth: Option<f64>,
    pub cursorHeight: Option<f64>,
    pub hotSpotX: Option<f64>,
    pub hotSpotY: Option<f64>,

    pub pendingFrames: Option<i64>,
    pub inFlightFrames: Option<i64>,
    pub backpressureDrops: Option<i64>,
    pub captureFPS: Option<f64>,
    pub hostCPUPercent: Option<f64>,
    pub hostMemoryMB: Option<f64>,

    // ---- 认证握手 ----
    #[serde(default, with = "base64_option")]
    pub clientPubKey: Option<Vec<u8>>,
    pub clientName: Option<String>,
    #[serde(default, with = "base64_option")]
    pub clientNonce: Option<Vec<u8>>,
    #[serde(default, with = "base64_option")]
    pub clientEphemeralPubKey: Option<Vec<u8>>,
    pub wantEncryption: Option<bool>,

    #[serde(default, with = "base64_option")]
    pub hostPubKey: Option<Vec<u8>>,
    #[serde(default, with = "base64_option")]
    pub hostNonce: Option<Vec<u8>>,
    #[serde(default, with = "base64_option")]
    pub hostEphemeralPubKey: Option<Vec<u8>>,
    #[serde(default, with = "base64_option")]
    pub hostSignature: Option<Vec<u8>>,
    /// "trusted" | "bridgeAutoTrust" | "pendingPairing"
    pub authStatus: Option<String>,
    pub bridgeHost: Option<String>,
    pub pinAvailable: Option<bool>,
    pub useEncryption: Option<bool>,

    #[serde(default, with = "base64_option")]
    pub clientSignature: Option<Vec<u8>>,
    pub pairingCode: Option<String>,
    pub authAccepted: Option<bool>,
    pub authFatal: Option<bool>,
    pub authError: Option<String>,
    #[serde(default, with = "base64_option")]
    pub sessionToken: Option<Vec<u8>>,
}

impl ControlMessage {
    pub fn new(kind: impl Into<String>) -> Self {
        Self {
            r#type: kind.into(),
            ..Default::default()
        }
    }
}

/// Swift `JSONEncoder` 对 `Data` 的默认编码是标准 base64 字符串；
/// 这里保持完全一致，避免 Windows Host 与 Mac 客户端互换消息时出现数组/字符串不匹配。
mod base64_option {
    use base64::{Engine as _, engine::general_purpose::STANDARD};
    use serde::{Deserialize, Deserializer, Serializer};

    pub fn serialize<S>(
        value: &Option<Vec<u8>>,
        serializer: S,
    ) -> std::result::Result<S::Ok, S::Error>
    where
        S: Serializer,
    {
        match value {
            Some(bytes) => serializer.serialize_some(&STANDARD.encode(bytes)),
            None => serializer.serialize_none(),
        }
    }

    pub fn deserialize<'de, D>(deserializer: D) -> std::result::Result<Option<Vec<u8>>, D::Error>
    where
        D: Deserializer<'de>,
    {
        match Option::<String>::deserialize(deserializer)? {
            Some(text) => STANDARD
                .decode(text.as_bytes())
                .map(Some)
                .map_err(serde::de::Error::custom),
            None => Ok(None),
        }
    }
}

/// 控制消息编解码。
pub struct ControlMessageCodec;

impl ControlMessageCodec {
    /// 明文帧（含 4 字节长度前缀）。
    pub fn frame(message: &ControlMessage) -> Result<Vec<u8>> {
        let json = serde_json::to_vec(message)?;
        Ok(wrap_length_prefixed(&json))
    }

    /// 按对端是否启用加密，生成明文或 AEAD 帧。
    ///
    /// 加密时：`seal(JSON)` 输出 `[8B counter][ciphertext][16B tag]`，
    /// 外面再套 4 字节长度前缀；AAD 为空。
    pub fn frame_encrypted(
        message: &ControlMessage,
        cipher: Option<&SessionCipher>,
    ) -> Result<Vec<u8>> {
        let json = serde_json::to_vec(message)?;
        let payload = match cipher {
            Some(cipher) => cipher.seal(&json, &[]).ok_or(ProtocolError::Crypto)?,
            None => json,
        };
        Ok(wrap_length_prefixed(&payload))
    }

    /// 解开一帧 payload（不含长度前缀）。
    pub fn open_payload(payload: &[u8], cipher: Option<&SessionCipher>) -> Result<Vec<u8>> {
        match cipher {
            Some(cipher) => cipher.open(payload, &[]).ok_or(ProtocolError::Crypto),
            None => Ok(payload.to_vec()),
        }
    }

    pub fn decode(payload: &[u8]) -> Result<ControlMessage> {
        Ok(serde_json::from_slice(payload)?)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{crypto::SessionCipher, framing::MessageFramer};

    #[test]
    fn hello_ports_round_trip() {
        let mut message = ControlMessage::new(msg::HELLO);
        message.name = Some("DESKTOP-01".into());
        message.host = Some("192.168.1.20".into());
        message.udpPort = Some(59101);
        message.controlPort = Some(59100);
        message.filePort = Some(59102);
        message.audioPort = Some(59103);

        let json = serde_json::to_vec(&message).unwrap();
        let decoded: ControlMessage = serde_json::from_slice(&json).unwrap();

        assert_eq!(decoded.r#type, msg::HELLO);
        assert_eq!(decoded.udpPort, Some(59101));
        assert_eq!(decoded.audioPort, Some(59103));
        // 未设置的可选字段不应出现在 JSON 里
        let text = String::from_utf8(json).unwrap();
        assert!(!text.contains("pixelWidth"));
    }

    #[test]
    fn data_fields_are_base64_strings() {
        let mut message = ControlMessage::new(msg::CLIPBOARD);
        message.clipboardPNGData = Some(vec![0x89, b'P', b'N', b'G']);
        message.clipboardText = Some("hello".into());

        let json = serde_json::to_vec(&message).unwrap();
        let text = String::from_utf8(json.clone()).unwrap();
        assert!(text.contains("\"clipboardPNGData\":\"iVBORw==\""));

        let decoded: ControlMessage = serde_json::from_slice(&json).unwrap();
        assert_eq!(decoded.clipboardPNGData, Some(vec![0x89, b'P', b'N', b'G']));

        // None 的 base64 字段也必须被省略，而不是写成 null/空字符串
        let mut empty = ControlMessage::new(msg::CLIPBOARD);
        empty.clipboardText = Some("x".into());
        let text = serde_json::to_string(&empty).unwrap();
        assert!(!text.contains("clipboardPNGData"));
    }

    #[test]
    fn unknown_fields_are_ignored() {
        let json = br#"{"type":"hello","host":"10.0.0.2","futureField":123}"#;
        let decoded: ControlMessage = serde_json::from_slice(json).unwrap();
        assert_eq!(decoded.host.as_deref(), Some("10.0.0.2"));
    }

    #[test]
    fn encrypted_control_frame_round_trip() {
        let key = [7u8; 32];
        let host = SessionCipher::new(&key, "CTRL", true);
        let client = SessionCipher::new(&key, "CTRL", false);

        let mut message = ControlMessage::new(msg::HELLO);
        message.host = Some("192.168.1.2".into());
        message.udpPort = Some(59101);

        let framed = ControlMessageCodec::frame_encrypted(&message, Some(&host)).unwrap();
        let mut framer = MessageFramer::new();
        let frames = framer.append(&framed);
        assert_eq!(frames.len(), 1);

        let plain = ControlMessageCodec::open_payload(&frames[0], Some(&client)).unwrap();
        let decoded = ControlMessageCodec::decode(&plain).unwrap();
        assert_eq!(decoded.host.as_deref(), Some("192.168.1.2"));
        assert_eq!(decoded.udpPort, Some(59101));

        // 重放必须失败
        assert!(ControlMessageCodec::open_payload(&frames[0], Some(&client)).is_err());
    }
}
