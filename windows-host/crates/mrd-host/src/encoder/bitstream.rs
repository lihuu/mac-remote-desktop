//! HEVC 码流整理：Annex B → 4 字节长度前缀（AVCC），并拆出参数集。
//!
//! 编码器（Media Foundation / NVENC）输出的是 Annex B 起始码格式，而线协议
//! 要求每个 NAL 前面是 4 字节大端长度（主控端用 `nalUnitHeaderLength = 4`
//! 建 `CMVideoFormatDescription`）。本模块只做这一层转换，不依赖 Windows，
//! 因此可以在 macOS 上单测。

/// 一个访问单元（一帧）整理后的结果。
#[derive(Debug, Clone, Default)]
pub struct AccessUnit {
    /// 4 字节大端长度前缀的 NAL 序列，可直接进视频包。
    pub data: Vec<u8>,
    /// 是否含 IDR/BLA/CRA（16..=21）。
    pub is_keyframe: bool,
    /// VPS(32)/SPS(33)/PPS(34)，按出现顺序。
    pub parameter_sets: Vec<Vec<u8>>,
}

impl AccessUnit {
    pub fn is_empty(&self) -> bool {
        self.data.is_empty()
    }
}

/// 整理一个压缩帧。自动识别 Annex B 和已经是长度前缀两种形态。
pub fn normalize_access_unit(data: &[u8]) -> AccessUnit {
    let nalus = if has_start_code(data) {
        split_annex_b(data)
    } else {
        split_length_prefixed(data).unwrap_or_else(|| vec![data])
    };

    let mut result = AccessUnit::default();
    for nal in nalus {
        if nal.is_empty() {
            continue;
        }
        let nal_type = (nal[0] >> 1) & 0x3F;
        match nal_type {
            // VPS/SPS/PPS 走 config 包，不重复塞进帧里。
            32..=34 => result.parameter_sets.push(nal.to_vec()),
            // BLA_W_LP..CRA_NUT 都是随机接入点。
            16..=21 => {
                result.is_keyframe = true;
                push_nal(&mut result.data, nal);
            }
            _ => push_nal(&mut result.data, nal),
        }
    }
    result
}

fn push_nal(out: &mut Vec<u8>, nal: &[u8]) {
    out.extend_from_slice(&(nal.len() as u32).to_be_bytes());
    out.extend_from_slice(nal);
}

/// 是否包含 Annex B 起始码。
pub fn has_start_code(data: &[u8]) -> bool {
    data.windows(3).any(|w| w == [0, 0, 1])
}

/// 把 Annex B（`00 00 01` / `00 00 00 01`）切成裸 NAL。
///
/// 4 字节起始码的前导 0 会落在上一个 NAL 尾部，这里统一去掉。
pub fn split_annex_b(data: &[u8]) -> Vec<&[u8]> {
    let mut starts = Vec::new();
    let mut index = 0;
    while index + 3 <= data.len() {
        if data[index] == 0 && data[index + 1] == 0 && data[index + 2] == 1 {
            starts.push(index + 3);
            index += 3;
        } else {
            index += 1;
        }
    }

    let mut nalus = Vec::with_capacity(starts.len());
    for (position, start) in starts.iter().copied().enumerate() {
        let end = starts
            .get(position + 1)
            .map_or(data.len(), |next_start| next_start.saturating_sub(3));
        if end <= start {
            continue;
        }
        let mut nal = &data[start..end];
        while nal.ends_with(&[0u8]) {
            nal = &nal[..nal.len() - 1];
        }
        if !nal.is_empty() {
            nalus.push(nal);
        }
    }
    nalus
}

/// 尝试按 4 字节长度前缀切分；格式不成立时返回 `None`。
fn split_length_prefixed(data: &[u8]) -> Option<Vec<&[u8]>> {
    let mut offset = 0usize;
    let mut nalus = Vec::new();
    while offset < data.len() {
        if offset + 4 > data.len() {
            return None;
        }
        let length = u32::from_be_bytes(data[offset..offset + 4].try_into().ok()?) as usize;
        if length == 0 || offset + 4 + length > data.len() {
            return None;
        }
        nalus.push(&data[offset + 4..offset + 4 + length]);
        offset += 4 + length;
    }
    if nalus.is_empty() { None } else { Some(nalus) }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 3 字节起始码 + 4 字节起始码混用，模拟真实编码器输出。
    fn sample_stream() -> Vec<u8> {
        let mut data = Vec::new();
        for (start_code, nal) in [
            (&[0u8, 0, 0, 1][..], &[0x40u8, 0x01, 0x0C][..]), // VPS(32)
            (&[0u8, 0, 0, 0, 1][..], &[0x42u8, 0x01, 0x01][..]), // SPS(33)
            (&[0u8, 0, 0, 1][..], &[0x44u8, 0x01, 0xC0][..]), // PPS(34)
            (&[0u8, 0, 0, 1][..], &[0x26u8, 0x01, 0xAF, 0x01][..]), // IDR_W_RADL(19)
        ] {
            data.extend_from_slice(start_code);
            data.extend_from_slice(nal);
        }
        data
    }

    #[test]
    fn annex_b_is_split_and_parameter_sets_are_extracted() {
        let unit = normalize_access_unit(&sample_stream());
        assert!(unit.is_keyframe);
        assert_eq!(unit.parameter_sets.len(), 3);
        assert_eq!((unit.parameter_sets[0][0] >> 1) & 0x3F, 32);
        assert_eq!((unit.parameter_sets[1][0] >> 1) & 0x3F, 33);
        assert_eq!((unit.parameter_sets[2][0] >> 1) & 0x3F, 34);

        // 帧里只剩 VCL：4 字节长度 + 4 字节负载。
        assert_eq!(unit.data.len(), 8);
        assert_eq!(u32::from_be_bytes(unit.data[0..4].try_into().unwrap()), 4);
        assert_eq!((unit.data[4] >> 1) & 0x3F, 19);
    }

    #[test]
    fn length_prefixed_input_is_passed_through() {
        let mut data = Vec::new();
        data.extend_from_slice(&3u32.to_be_bytes());
        data.extend_from_slice(&[0x02, 0x01, 0xD0]); // TRAIL_R(1)
        let unit = normalize_access_unit(&data);
        assert!(!unit.is_keyframe);
        assert_eq!(unit.data, data);
        assert!(unit.parameter_sets.is_empty());
    }

    #[test]
    fn non_keyframe_has_no_parameter_sets() {
        let data = vec![0u8, 0, 0, 1, 0x02, 0x01, 0xD0];
        let unit = normalize_access_unit(&data);
        assert!(!unit.is_keyframe);
        assert_eq!(unit.data.len(), 7);
    }

    #[test]
    fn empty_input_is_empty() {
        let unit = normalize_access_unit(&[]);
        assert!(unit.is_empty());
        assert!(!unit.is_keyframe);
    }
}
