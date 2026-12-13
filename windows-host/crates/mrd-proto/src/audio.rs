//! 音频通道线格式。
//!
//! 音频是 48 kHz 裸 PCM，独立 TCP 通道；包头 28 字节（"MRA1"）。
//! `AudioFormatSpec` 直接沿用 CoreAudio ASBD 的 36 字节定长格式，
//! Windows Host 侧只需要填出等价的 ASBD 数值（例如 float32 interleaved）。

/// "MRA1"
pub const AUDIO_MAGIC: u32 = 0x4D52_4131;

pub const K_AUDIO_FORMAT_LINEAR_PCM: u32 = 0x6C70_636D; // 'lpcm'
pub const K_AUDIO_FORMAT_FLAG_IS_FLOAT: u32 = 1 << 0;
pub const K_AUDIO_FORMAT_FLAG_IS_BIG_ENDIAN: u32 = 1 << 1;
pub const K_AUDIO_FORMAT_FLAG_IS_SIGNED_INTEGER: u32 = 1 << 2;
pub const K_AUDIO_FORMAT_FLAG_IS_PACKED: u32 = 1 << 3;
pub const K_AUDIO_FORMAT_FLAG_IS_ALIGNED_HIGH: u32 = 1 << 4;
pub const K_AUDIO_FORMAT_FLAG_IS_NON_INTERLEAVED: u32 = 1 << 5;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct AudioFormatSpec {
    pub sample_rate: f64,
    pub format_id: u32,
    pub format_flags: u32,
    pub bytes_per_packet: u32,
    pub frames_per_packet: u32,
    pub bytes_per_frame: u32,
    pub channels_per_frame: u32,
    pub bits_per_channel: u32,
}

impl AudioFormatSpec {
    pub const ENCODED_SIZE: usize = 36;

    /// 48 kHz / 2ch / float32 / interleaved / little-endian，Windows WASAPI loopback 最容易产出的格式。
    pub fn float32_interleaved(sample_rate: f64, channels: u32) -> Self {
        Self {
            sample_rate,
            format_id: K_AUDIO_FORMAT_LINEAR_PCM,
            format_flags: K_AUDIO_FORMAT_FLAG_IS_FLOAT | K_AUDIO_FORMAT_FLAG_IS_PACKED,
            bytes_per_packet: 4 * channels,
            frames_per_packet: 1,
            bytes_per_frame: 4 * channels,
            channels_per_frame: channels,
            bits_per_channel: 32,
        }
    }

    /// 48 kHz / Nch / float32 / **非交错（平面）**，与 macOS `AVAudioSourceNode` 的要求一致。
    ///
    /// 注意：非交错 ASBD 的 bytesPerPacket/bytesPerFrame 是**单个平面**的字节数。
    pub fn float32_planar(sample_rate: f64, channels: u32) -> Self {
        Self {
            sample_rate,
            format_id: K_AUDIO_FORMAT_LINEAR_PCM,
            format_flags: K_AUDIO_FORMAT_FLAG_IS_FLOAT
                | K_AUDIO_FORMAT_FLAG_IS_PACKED
                | K_AUDIO_FORMAT_FLAG_IS_NON_INTERLEAVED,
            bytes_per_packet: 4,
            frames_per_packet: 1,
            bytes_per_frame: 4,
            channels_per_frame: channels,
            bits_per_channel: 32,
        }
    }

    pub fn is_non_interleaved(&self) -> bool {
        self.format_flags & K_AUDIO_FORMAT_FLAG_IS_NON_INTERLEAVED != 0
    }

    pub fn plane_count(&self) -> usize {
        if self.is_non_interleaved() {
            self.channels_per_frame as usize
        } else {
            1
        }
    }

    pub fn is_valid_pcm(&self) -> bool {
        self.format_id == K_AUDIO_FORMAT_LINEAR_PCM
            && self.sample_rate.is_finite()
            && (8_000.0..=384_000.0).contains(&self.sample_rate)
            && (1..=16).contains(&self.channels_per_frame)
            && self.frames_per_packet == 1
            && self.bytes_per_frame > 0
            && self.bytes_per_packet == self.bytes_per_frame
            && (1..=64).contains(&self.bits_per_channel)
    }

    pub fn expected_payload_size(&self, sample_count: usize) -> Option<usize> {
        if !self.is_valid_pcm() || sample_count == 0 {
            return None;
        }
        sample_count
            .checked_mul(self.bytes_per_frame as usize)?
            .checked_mul(self.plane_count())
    }

    pub fn encode(&self) -> [u8; Self::ENCODED_SIZE] {
        let mut out = [0u8; Self::ENCODED_SIZE];
        out[0..8].copy_from_slice(&self.sample_rate.to_bits().to_be_bytes());
        out[8..12].copy_from_slice(&self.format_id.to_be_bytes());
        out[12..16].copy_from_slice(&self.format_flags.to_be_bytes());
        out[16..20].copy_from_slice(&self.bytes_per_packet.to_be_bytes());
        out[20..24].copy_from_slice(&self.frames_per_packet.to_be_bytes());
        out[24..28].copy_from_slice(&self.bytes_per_frame.to_be_bytes());
        out[28..32].copy_from_slice(&self.channels_per_frame.to_be_bytes());
        out[32..36].copy_from_slice(&self.bits_per_channel.to_be_bytes());
        out
    }

    pub fn decode(data: &[u8]) -> Option<Self> {
        if data.len() != Self::ENCODED_SIZE {
            return None;
        }
        let spec = Self {
            sample_rate: f64::from_bits(u64::from_be_bytes(data[0..8].try_into().ok()?)),
            format_id: u32::from_be_bytes(data[8..12].try_into().ok()?),
            format_flags: u32::from_be_bytes(data[12..16].try_into().ok()?),
            bytes_per_packet: u32::from_be_bytes(data[16..20].try_into().ok()?),
            frames_per_packet: u32::from_be_bytes(data[20..24].try_into().ok()?),
            bytes_per_frame: u32::from_be_bytes(data[24..28].try_into().ok()?),
            channels_per_frame: u32::from_be_bytes(data[28..32].try_into().ok()?),
            bits_per_channel: u32::from_be_bytes(data[32..36].try_into().ok()?),
        };
        spec.is_valid_pcm().then_some(spec)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct AudioPacketHeader {
    pub packet_type: u8,
    pub flags: u8,
    pub reserved: u16,
    pub frame_id: u32,
    pub timestamp: u64,
    pub total_length: u32,
    pub sample_count: u32,
}

impl AudioPacketHeader {
    pub const SIZE: usize = 28;
    pub const MAGIC: u32 = AUDIO_MAGIC;
    pub const ENCRYPTED_FLAG: u8 = 4;

    pub fn encode(&self) -> [u8; Self::SIZE] {
        let mut out = [0u8; Self::SIZE];
        out[0..4].copy_from_slice(&Self::MAGIC.to_be_bytes());
        out[4] = self.packet_type;
        out[5] = self.flags;
        out[6..8].copy_from_slice(&self.reserved.to_be_bytes());
        out[8..12].copy_from_slice(&self.frame_id.to_be_bytes());
        out[12..20].copy_from_slice(&self.timestamp.to_be_bytes());
        out[20..24].copy_from_slice(&self.total_length.to_be_bytes());
        out[24..28].copy_from_slice(&self.sample_count.to_be_bytes());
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
            reserved: u16::from_be_bytes(data[6..8].try_into().ok()?),
            frame_id: u32::from_be_bytes(data[8..12].try_into().ok()?),
            timestamp: u64::from_be_bytes(data[12..20].try_into().ok()?),
            total_length: u32::from_be_bytes(data[20..24].try_into().ok()?),
            sample_count: u32::from_be_bytes(data[24..28].try_into().ok()?),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn float32_interleaved_spec_round_trip() {
        let spec = AudioFormatSpec::float32_interleaved(48_000.0, 2);
        assert!(spec.is_valid_pcm());
        assert_eq!(spec.plane_count(), 1);
        assert_eq!(spec.expected_payload_size(960), Some(7_680));

        let encoded = spec.encode();
        assert_eq!(encoded.len(), AudioFormatSpec::ENCODED_SIZE);
        assert_eq!(AudioFormatSpec::decode(&encoded), Some(spec));

        let mut bad = encoded;
        bad[8..12].copy_from_slice(&0u32.to_be_bytes());
        assert!(AudioFormatSpec::decode(&bad).is_none());
    }

    #[test]
    fn audio_packet_header_round_trip() {
        let header = AudioPacketHeader {
            packet_type: 1,
            flags: AudioPacketHeader::ENCRYPTED_FLAG,
            reserved: 0,
            frame_id: 9,
            timestamp: 123_456,
            total_length: 7_704,
            sample_count: 960,
        };
        let encoded = header.encode();
        assert_eq!(encoded.len(), AudioPacketHeader::SIZE);
        assert_eq!(AudioPacketHeader::decode(&encoded), Some(header));

        let mut bad = encoded;
        bad[0] = b'X';
        assert!(AudioPacketHeader::decode(&bad).is_none());
    }
}
