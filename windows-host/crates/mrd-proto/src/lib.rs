//! Mac Remote Desktop 线协议（平台无关）。
//!
//! 这个 crate 是协议的「可执行规范」：消息 DTO、分帧、密码学、媒体包头与文件包。
//! 它不依赖 macOS 或 Windows 的任何框架，因此可以在 macOS 上跑单测，
//! 也可以被未来的 Linux/Windows 客户端复用。
//!
//! 线协议概览：
//! - 控制通道：TCP + 4B 大端长度 + JSON（可选 AES-256-GCM）
//! - 视频通道：TCP + 28B `PacketHeader` + 整帧 HEVC/ProRes
//! - 音频通道：TCP + 28B `AudioPacketHeader` + 裸 PCM
//! - 文件通道：TCP + 5B 头 + JSON/分块
//! - 三条媒体通道首包：36B `MRDA` + 32B sessionToken

pub mod audio;
pub mod auth;
pub mod control;
pub mod crypto;
pub mod error;
pub mod file;
pub mod framing;
pub mod media;

/// 旧版（当前 Swift 客户端）的隐式版本。
pub const PROTOCOL_VERSION_LEGACY: u32 = 1;
/// 引入 `protocolVersion/platform/caps/hidUsage/modifiers/displayID` 的版本。
pub const PROTOCOL_VERSION: u32 = 2;

pub use audio::{AudioFormatSpec, AudioPacketHeader};
pub use auth::{
    client_proof_transcript, compute_sas_code, compute_shared_secret,
    compute_shared_secret_from_bytes, derive_session_key, ephemeral_public_key_bytes,
    ephemeral_public_key_from_bytes, fingerprint, formatted_sas_code, host_challenge_transcript,
    peer_id, sign, signing_key_from_bytes, signing_public_key_bytes, verify,
};
pub use control::{ControlMessage, ControlMessageCodec, NetworkCandidate, msg};
pub use crypto::SessionCipher;
pub use error::{ProtocolError, Result};
pub use file::{
    FileBatchHeader, FileBatchResult, FileDropDestinationKind, FileEntryHeader, FilePacket,
    FilePacketCodec, FilePacketFramer, FilePacketType, sanitize_relative_path,
    sanitize_relative_path_windows,
};
pub use framing::{MessageFramer, wrap_length_prefixed};
pub use media::{PacketHeader, StreamAuthPreamble, VideoPacketizer};
