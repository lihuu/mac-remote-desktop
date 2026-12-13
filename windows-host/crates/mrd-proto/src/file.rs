//! 文件通道线格式。
//!
//! `[1B type][4B 大端长度][payload]`；payload 可以是 JSON 头或文件分块。
//! 加密时 payload 变成 `[8B counter][ciphertext][16B tag]`，
//! AAD 是 1 字节的 packet type（注意：不是 5 字节头）。

use serde::{Deserialize, Serialize};

use crate::{
    crypto::SessionCipher,
    error::{ProtocolError, Result},
};

pub const MAX_FILE_PACKET_LENGTH: usize = 16 * 1024 * 1024;
pub const FILE_CHUNK_SIZE: usize = 1024 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum FilePacketType {
    BatchStart = 1,
    EntryStart = 2,
    FileChunk = 3,
    EntryEnd = 4,
    BatchEnd = 5,
    BatchComplete = 11,
}

impl TryFrom<u8> for FilePacketType {
    type Error = ProtocolError;

    fn try_from(value: u8) -> Result<Self> {
        match value {
            1 => Ok(Self::BatchStart),
            2 => Ok(Self::EntryStart),
            3 => Ok(Self::FileChunk),
            4 => Ok(Self::EntryEnd),
            5 => Ok(Self::BatchEnd),
            11 => Ok(Self::BatchComplete),
            _ => Err(ProtocolError::Protocol("未知文件包类型")),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[allow(non_snake_case)]
pub struct FileBatchHeader {
    pub batchID: String,
    pub dropX: f64,
    pub dropY: f64,
    pub totalBytes: u64,
    pub itemCount: i64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[allow(non_snake_case)]
pub struct FileEntryHeader {
    pub relativePath: String,
    pub isDirectory: bool,
    pub size: u64,
    pub posixPermissions: Option<u16>,
    pub modificationTime: Option<f64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum FileDropDestinationKind {
    FinderWindow,
    Desktop,
    Downloads,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[allow(non_snake_case)]
pub struct FileBatchResult {
    pub success: bool,
    pub destinationPath: Option<String>,
    pub destinationKind: Option<FileDropDestinationKind>,
    pub savedNames: Vec<String>,
    pub errorMessage: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FilePacket {
    pub packet_type: u8,
    pub payload: Vec<u8>,
}

pub struct FilePacketCodec;

impl FilePacketCodec {
    pub fn encode(packet_type: FilePacketType, payload: &[u8]) -> Vec<u8> {
        Self::encode_raw(packet_type as u8, payload)
    }

    pub fn encode_raw(packet_type: u8, payload: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(5 + payload.len());
        out.push(packet_type);
        out.extend_from_slice(&(payload.len() as u32).to_be_bytes());
        out.extend_from_slice(payload);
        out
    }

    pub fn encode_json<T: Serialize>(packet_type: FilePacketType, value: &T) -> Result<Vec<u8>> {
        let payload = serde_json::to_vec(value)?;
        Ok(Self::encode(packet_type, &payload))
    }

    /// 加密 payload（保留 5 字节头在外面）。AAD = `[type]`。
    /// `cipher == None` 时原样返回，保持与 Swift `sealPacket` 一致。
    pub fn seal_packet(packet: &[u8], cipher: Option<&SessionCipher>) -> Option<Vec<u8>> {
        let Some(cipher) = cipher else {
            return Some(packet.to_vec());
        };
        if packet.len() < 5 {
            return None;
        }
        let packet_type = packet[0];
        let sealed = cipher.seal(&packet[5..], &[packet_type])?;

        let mut out = Vec::with_capacity(5 + sealed.len());
        out.push(packet_type);
        out.extend_from_slice(&(sealed.len() as u32).to_be_bytes());
        out.extend_from_slice(&sealed);
        Some(out)
    }

    pub fn open_payload(
        payload: &[u8],
        packet_type: u8,
        cipher: Option<&SessionCipher>,
    ) -> Option<Vec<u8>> {
        match cipher {
            Some(cipher) => cipher.open(payload, &[packet_type]),
            None => Some(payload.to_vec()),
        }
    }
}

/// 流式文件包分帧器（5 字节头）。
#[derive(Debug, Default)]
pub struct FilePacketFramer {
    buffer: Vec<u8>,
    read_offset: usize,
    has_protocol_error: bool,
}

impl FilePacketFramer {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn append(&mut self, data: &[u8]) -> Vec<FilePacket> {
        if self.has_protocol_error || data.is_empty() {
            return Vec::new();
        }
        self.buffer.extend_from_slice(data);

        let mut packets = Vec::new();
        while self.buffer.len().saturating_sub(self.read_offset) >= 5 {
            let start = self.read_offset;
            let packet_type = self.buffer[start];
            let length = u32::from_be_bytes([
                self.buffer[start + 1],
                self.buffer[start + 2],
                self.buffer[start + 3],
                self.buffer[start + 4],
            ]) as usize;

            if length > MAX_FILE_PACKET_LENGTH {
                self.has_protocol_error = true;
                self.buffer.clear();
                self.read_offset = 0;
                break;
            }

            let total = 5 + length;
            if self.buffer.len().saturating_sub(self.read_offset) < total {
                break;
            }

            let payload_start = self.read_offset + 5;
            packets.push(FilePacket {
                packet_type,
                payload: self.buffer[payload_start..payload_start + length].to_vec(),
            });
            self.read_offset += total;
        }

        self.compact_if_needed();
        packets
    }

    pub fn reset(&mut self) {
        self.buffer.clear();
        self.read_offset = 0;
        self.has_protocol_error = false;
    }

    pub fn has_protocol_error(&self) -> bool {
        self.has_protocol_error
    }

    fn compact_if_needed(&mut self) {
        if self.read_offset >= self.buffer.len() {
            self.buffer.clear();
            self.read_offset = 0;
        } else if self.read_offset >= 128 * 1024 && self.read_offset * 2 >= self.buffer.len() {
            self.buffer.drain(..self.read_offset);
            self.read_offset = 0;
        }
    }
}

/// 跨平台基本校验：拒绝绝对路径、反斜杠、`.`/`..`、空组件。
pub fn sanitize_relative_path(raw: &str) -> Option<String> {
    if raw.is_empty()
        || raw.contains('\0')
        || raw.contains(':')
        || raw.starts_with('/')
        || raw.contains('\\')
    {
        return None;
    }

    let mut cleaned = Vec::new();
    for part in raw.split('/') {
        if part.is_empty() || part == "." || part == ".." {
            return None;
        }
        cleaned.push(part);
    }
    Some(cleaned.join("/"))
}

/// Windows 接收端的额外校验：非法字符、保留名、结尾点/空格、组件长度。
pub fn sanitize_relative_path_windows(raw: &str) -> Option<String> {
    let portable = sanitize_relative_path(raw)?;

    for component in portable.split('/') {
        if component.len() > 255 {
            return None;
        }
        if component.ends_with('.') || component.ends_with(' ') || component.starts_with(' ') {
            return None;
        }
        if component.chars().any(|c| {
            c == ':'
                || c == '*'
                || c == '?'
                || c == '"'
                || c == '<'
                || c == '>'
                || c == '|'
                || (c as u32) < 32
        }) {
            return None;
        }
        if is_windows_reserved_name(component) {
            return None;
        }
    }
    Some(portable)
}

fn is_windows_reserved_name(component: &str) -> bool {
    let stem = component
        .split('.')
        .next()
        .unwrap_or(component)
        .trim_end_matches(' ')
        .to_ascii_uppercase();

    matches!(stem.as_str(), "CON" | "PRN" | "AUX" | "NUL")
        || stem
            .strip_prefix("COM")
            .is_some_and(|n| n.len() == 1 && n.as_bytes()[0].is_ascii_digit() && n != "0")
        || stem
            .strip_prefix("LPT")
            .is_some_and(|n| n.len() == 1 && n.as_bytes()[0].is_ascii_digit() && n != "0")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn file_packet_framer_handles_split_and_coalesced_packets() {
        let p1 = FilePacketCodec::encode_json(
            FilePacketType::BatchStart,
            &FileBatchHeader {
                batchID: "b1".into(),
                dropX: 0.5,
                dropY: 0.5,
                totalBytes: 3,
                itemCount: 1,
            },
        )
        .unwrap();
        let p2 = FilePacketCodec::encode(FilePacketType::FileChunk, b"abc");
        let p3 = FilePacketCodec::encode(FilePacketType::BatchEnd, b"");

        let mut joined = p1.clone();
        joined.extend_from_slice(&p2);
        joined.extend_from_slice(&p3);

        let mut framer = FilePacketFramer::new();
        let packets = framer.append(&joined);
        assert_eq!(packets.len(), 3);
        assert_eq!(packets[0].packet_type, FilePacketType::BatchStart as u8);
        assert_eq!(packets[1].payload, b"abc");
        assert_eq!(packets[2].packet_type, FilePacketType::BatchEnd as u8);
        assert!(packets[2].payload.is_empty());

        // 逐字节喂入
        let mut framer = FilePacketFramer::new();
        let mut out = Vec::new();
        for byte in &joined {
            out.extend(framer.append(std::slice::from_ref(byte)));
        }
        assert_eq!(out.len(), 3);
    }

    #[test]
    fn oversized_packet_sets_protocol_error() {
        let mut framer = FilePacketFramer::new();
        let mut bad = vec![FilePacketType::FileChunk as u8];
        bad.extend_from_slice(&((MAX_FILE_PACKET_LENGTH + 1) as u32).to_be_bytes());
        assert!(framer.append(&bad).is_empty());
        assert!(framer.has_protocol_error());
    }

    #[test]
    fn encrypted_file_packet_uses_type_as_aad() {
        let key = [5u8; 32];
        let client = SessionCipher::new(&key, "FILE", false);
        let host = SessionCipher::new(&key, "FILE", true);

        let raw = FilePacketCodec::encode(FilePacketType::FileChunk, b"abc123");
        let sealed = FilePacketCodec::seal_packet(&raw, Some(&client)).unwrap();

        let mut framer = FilePacketFramer::new();
        let packets = framer.append(&sealed);
        assert_eq!(packets.len(), 1);
        assert_eq!(packets[0].packet_type, FilePacketType::FileChunk as u8);

        // 错误 type 作为 AAD 必须失败
        assert!(
            FilePacketCodec::open_payload(
                &packets[0].payload,
                FilePacketType::EntryEnd as u8,
                Some(&host)
            )
            .is_none()
        );

        let plain =
            FilePacketCodec::open_payload(&packets[0].payload, packets[0].packet_type, Some(&host))
                .unwrap();
        assert_eq!(plain, b"abc123");
    }

    #[test]
    fn sanitize_rejects_traversal_and_windows_reserved_names() {
        assert_eq!(
            sanitize_relative_path("a/b/c.txt").as_deref(),
            Some("a/b/c.txt")
        );
        assert!(sanitize_relative_path("../etc/passwd").is_none());
        assert!(sanitize_relative_path("a//b").is_none());
        assert!(sanitize_relative_path("C:/Windows").is_none());
        assert!(sanitize_relative_path("a\\b").is_none());

        assert!(sanitize_relative_path_windows("CON.txt").is_none());
        assert!(sanitize_relative_path_windows("a/NUL").is_none());
        assert!(sanitize_relative_path_windows("a/COM1.log").is_none());
        assert!(sanitize_relative_path_windows("a/file. ").is_none());
        assert!(sanitize_relative_path_windows("a/file:name").is_none());
        assert!(sanitize_relative_path_windows("a/normal.txt").is_some());
    }

    #[test]
    fn json_headers_round_trip() {
        let header = FileEntryHeader {
            relativePath: "dir/file.txt".into(),
            isDirectory: false,
            size: 123,
            posixPermissions: Some(0o644),
            modificationTime: Some(1_700_000_000.5),
        };
        let json = serde_json::to_vec(&header).unwrap();
        let decoded: FileEntryHeader = serde_json::from_slice(&json).unwrap();
        assert_eq!(decoded, header);
    }
}
