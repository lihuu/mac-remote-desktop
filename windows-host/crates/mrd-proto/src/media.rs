//! 视频通道线格式：28 字节包头、36 字节流鉴权头、HEVC/ProRes 配置载荷。
//!
//! 视频通道实际是 TCP（不是 UDP）。`udpPort` 只是历史命名。
//! 一帧一条消息：`[28B PacketHeader][整帧 payload]`，`fragIndex/fragCount` 保留但恒为 0/1。

/// "MRD1"
pub const VIDEO_MAGIC: u32 = 0x4D52_4431;
/// "MRDA"
pub const STREAM_AUTH_MAGIC: u32 = 0x4D52_4441;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct PacketHeader {
    pub packet_type: u8,
    pub flags: u8,
    pub frag_index: u16,
    pub frag_count: u16,
    pub frame_id: u32,
    pub timestamp: u64,
    pub total_length: u32,
    pub encode_micros: u16,
}

impl PacketHeader {
    pub const SIZE: usize = 28;
    pub const MAGIC: u32 = VIDEO_MAGIC;

    /// bit0
    pub const KEYFRAME_FLAG: u8 = 1;
    /// bit1
    pub const PRORES_FLAG: u8 = 2;
    /// bit2
    pub const ENCRYPTED_FLAG: u8 = 4;
    /// bit3（只对 config 包有意义）
    pub const WIDE_GAMUT_FLAG: u8 = 8;

    pub fn is_keyframe(&self) -> bool {
        self.flags & Self::KEYFRAME_FLAG != 0
    }

    pub fn is_prores(&self) -> bool {
        self.flags & Self::PRORES_FLAG != 0
    }

    pub fn is_encrypted(&self) -> bool {
        self.flags & Self::ENCRYPTED_FLAG != 0
    }

    pub fn is_wide_gamut(&self) -> bool {
        self.flags & Self::WIDE_GAMUT_FLAG != 0
    }

    pub fn encode(&self) -> [u8; Self::SIZE] {
        let mut out = [0u8; Self::SIZE];
        out[0..4].copy_from_slice(&Self::MAGIC.to_be_bytes());
        out[4] = self.packet_type;
        out[5] = self.flags;
        out[6..8].copy_from_slice(&self.frag_index.to_be_bytes());
        out[8..10].copy_from_slice(&self.frag_count.to_be_bytes());
        out[10..14].copy_from_slice(&self.frame_id.to_be_bytes());
        out[14..22].copy_from_slice(&self.timestamp.to_be_bytes());
        out[22..26].copy_from_slice(&self.total_length.to_be_bytes());
        out[26..28].copy_from_slice(&self.encode_micros.to_be_bytes());
        out
    }

    pub fn decode(data: &[u8]) -> Option<Self> {
        if data.len() < Self::SIZE {
            return None;
        }
        if u32::from_be_bytes(data[0..4].try_into().ok()?) != Self::MAGIC {
            return None;
        }
        Some(Self {
            packet_type: data[4],
            flags: data[5],
            frag_index: u16::from_be_bytes(data[6..8].try_into().ok()?),
            frag_count: u16::from_be_bytes(data[8..10].try_into().ok()?),
            frame_id: u32::from_be_bytes(data[10..14].try_into().ok()?),
            timestamp: u64::from_be_bytes(data[14..22].try_into().ok()?),
            total_length: u32::from_be_bytes(data[22..26].try_into().ok()?),
            encode_micros: u16::from_be_bytes(data[26..28].try_into().ok()?),
        })
    }
}

/// 视频/音频/文件通道首包鉴权头：`[4B "MRDA"][32B sessionToken]`。
pub struct StreamAuthPreamble;

impl StreamAuthPreamble {
    pub const MAGIC: u32 = STREAM_AUTH_MAGIC;
    pub const TOKEN_LENGTH: usize = 32;
    pub const SIZE: usize = 4 + Self::TOKEN_LENGTH;

    pub fn encode(token: &[u8]) -> Option<[u8; Self::SIZE]> {
        if token.len() != Self::TOKEN_LENGTH {
            return None;
        }
        let mut out = [0u8; Self::SIZE];
        out[0..4].copy_from_slice(&Self::MAGIC.to_be_bytes());
        out[4..].copy_from_slice(token);
        Some(out)
    }

    pub fn decode(data: &[u8]) -> Option<[u8; Self::TOKEN_LENGTH]> {
        if data.len() < Self::SIZE {
            return None;
        }
        if u32::from_be_bytes(data[0..4].try_into().ok()?) != Self::MAGIC {
            return None;
        }
        let mut token = [0u8; Self::TOKEN_LENGTH];
        token.copy_from_slice(&data[4..Self::SIZE]);
        Some(token)
    }
}

/// HEVC 参数集打包：`[4B 长度][NAL]...`。
pub struct VideoPacketizer;

impl VideoPacketizer {
    pub fn config_payload(parameter_sets: &[&[u8]]) -> Vec<u8> {
        let capacity = parameter_sets.iter().map(|s| 4 + s.len()).sum();
        let mut payload = Vec::with_capacity(capacity);
        for set in parameter_sets {
            payload.extend_from_slice(&(set.len() as u32).to_be_bytes());
            payload.extend_from_slice(set);
        }
        payload
    }

    pub fn config_parameter_sets(payload: &[u8]) -> Option<Vec<Vec<u8>>> {
        let mut sets = Vec::new();
        let mut offset = 0usize;
        while offset + 4 <= payload.len() {
            let length = u32::from_be_bytes(payload[offset..offset + 4].try_into().ok()?) as usize;
            offset += 4;
            if length == 0 || offset + length > payload.len() {
                return None;
            }
            sets.push(payload[offset..offset + length].to_vec());
            offset += length;
        }
        if offset == payload.len() && !sets.is_empty() {
            Some(sets)
        } else {
            None
        }
    }

    pub fn pro_res_config_payload(width: i32, height: i32, codec_type: u32) -> [u8; 12] {
        let mut out = [0u8; 12];
        out[0..4].copy_from_slice(&(width.max(0) as u32).to_be_bytes());
        out[4..8].copy_from_slice(&(height.max(0) as u32).to_be_bytes());
        out[8..12].copy_from_slice(&codec_type.to_be_bytes());
        out
    }

    /// 返回 `(width, height, codecType)`；兼容 8 字节旧格式（默认 422 Proxy）。
    pub fn pro_res_config_spec(payload: &[u8], default_codec_type: u32) -> Option<(i32, i32, u32)> {
        if payload.len() != 8 && payload.len() != 12 {
            return None;
        }
        let width = i32::from_be_bytes(payload[0..4].try_into().ok()?);
        let height = i32::from_be_bytes(payload[4..8].try_into().ok()?);
        if width <= 0 || height <= 0 {
            return None;
        }
        let codec_type = if payload.len() == 12 {
            u32::from_be_bytes(payload[8..12].try_into().ok()?)
        } else {
            default_codec_type
        };
        Some((width, height, codec_type))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn packet_header_round_trip_and_invalid_magic() {
        let header = PacketHeader {
            packet_type: 1,
            flags: PacketHeader::KEYFRAME_FLAG | PacketHeader::ENCRYPTED_FLAG,
            frag_index: 0,
            frag_count: 1,
            frame_id: 42,
            timestamp: 1_234_567_890,
            total_length: 4096,
            encode_micros: 15_900,
        };
        let encoded = header.encode();
        assert_eq!(encoded.len(), PacketHeader::SIZE);
        assert_eq!(PacketHeader::decode(&encoded), Some(header));
        assert!(header.is_keyframe());
        assert!(header.is_encrypted());
        assert!(!header.is_prores());

        let mut bad = encoded;
        bad[0] ^= 0xFF;
        assert_eq!(PacketHeader::decode(&bad), None);
        assert_eq!(PacketHeader::decode(&encoded[..27]), None);
    }

    #[test]
    fn stream_auth_preamble_round_trip() {
        let token = [0xABu8; StreamAuthPreamble::TOKEN_LENGTH];
        let preamble = StreamAuthPreamble::encode(&token).unwrap();
        assert_eq!(preamble.len(), StreamAuthPreamble::SIZE);
        assert_eq!(StreamAuthPreamble::decode(&preamble), Some(token));
        assert!(StreamAuthPreamble::encode(&[1, 2, 3]).is_none());

        let mut bad = preamble;
        bad[0] = b'X';
        assert!(StreamAuthPreamble::decode(&bad).is_none());
    }

    #[test]
    fn hevc_config_payload_round_trip() {
        let vps = [0x40, 0x01, 0x0C];
        let sps = [0x42, 0x01, 0x01, 0x60];
        let pps = [0x44, 0x01, 0xC0];
        let payload = VideoPacketizer::config_payload(&[&vps, &sps, &pps]);
        let sets = VideoPacketizer::config_parameter_sets(&payload).unwrap();
        assert_eq!(sets, vec![vps.to_vec(), sps.to_vec(), pps.to_vec()]);

        assert!(VideoPacketizer::config_parameter_sets(&[]).is_none());
        assert!(VideoPacketizer::config_parameter_sets(&[0, 0, 0, 0]).is_none());
    }

    #[test]
    fn prores_config_spec_supports_legacy_8_byte_payload() {
        let modern = VideoPacketizer::pro_res_config_payload(3840, 2160, 0x6170_7234);
        let spec = VideoPacketizer::pro_res_config_spec(&modern, 0).unwrap();
        assert_eq!(spec, (3840, 2160, 0x6170_7234));

        let legacy = &modern[..8];
        let spec = VideoPacketizer::pro_res_config_spec(legacy, 0x6170_7233).unwrap();
        assert_eq!(spec, (3840, 2160, 0x6170_7233));
    }
}
