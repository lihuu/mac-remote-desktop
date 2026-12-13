//! 控制通道长度前缀分帧。
//!
//! 线格式：`[4B 大端长度][payload]`，payload 是 JSON 明文或 AES-GCM 密文。
//! 长度上限 16 MiB，与 Swift 端 `MessageFramer.maxMessageLength` 一致。

/// 控制消息最大长度（不含 4 字节前缀）。
pub const MAX_CONTROL_MESSAGE_LENGTH: usize = 16 * 1024 * 1024;

/// 加 4 字节大端长度前缀。
pub fn wrap_length_prefixed(payload: &[u8]) -> Vec<u8> {
    let mut framed = Vec::with_capacity(4 + payload.len());
    framed.extend_from_slice(&(payload.len() as u32).to_be_bytes());
    framed.extend_from_slice(payload);
    framed
}

/// 流式控制消息分帧器。
///
/// 允许任意 TCP 切包/粘包；内部保持均摊 O(1) 的读游标，避免反复搬移大缓冲区。
#[derive(Debug, Default)]
pub struct MessageFramer {
    buffer: Vec<u8>,
    read_offset: usize,
    has_protocol_error: bool,
}

impl MessageFramer {
    pub fn new() -> Self {
        Self::default()
    }

    /// 追加任意字节，返回本次能完整解析出的 payload。
    pub fn append(&mut self, data: &[u8]) -> Vec<Vec<u8>> {
        if self.has_protocol_error || data.is_empty() {
            return Vec::new();
        }
        self.buffer.extend_from_slice(data);

        let mut frames = Vec::new();
        while self.buffer.len().saturating_sub(self.read_offset) >= 4 {
            let start = self.read_offset;
            let length = u32::from_be_bytes([
                self.buffer[start],
                self.buffer[start + 1],
                self.buffer[start + 2],
                self.buffer[start + 3],
            ]) as usize;

            if length == 0 || length > MAX_CONTROL_MESSAGE_LENGTH {
                self.has_protocol_error = true;
                self.buffer.clear();
                self.read_offset = 0;
                break;
            }

            let total = 4 + length;
            if self.buffer.len().saturating_sub(self.read_offset) < total {
                break;
            }

            let payload_start = self.read_offset + 4;
            frames.push(self.buffer[payload_start..payload_start + length].to_vec());
            self.read_offset += total;
        }

        self.compact_if_needed();
        frames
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
        } else if self.read_offset >= 64 * 1024 && self.read_offset * 2 >= self.buffer.len() {
            self.buffer.drain(..self.read_offset);
            self.read_offset = 0;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn splits_and_coalesces_arbitrary_chunks() {
        let a = wrap_length_prefixed(b"hello");
        let b = wrap_length_prefixed(b"world!");
        let mut joined = a.clone();
        joined.extend_from_slice(&b);

        // 逐字节喂入
        let mut framer = MessageFramer::new();
        let mut out = Vec::new();
        for byte in &joined {
            out.extend(framer.append(std::slice::from_ref(byte)));
        }
        assert_eq!(out, vec![b"hello".to_vec(), b"world!".to_vec()]);

        // 一次性喂入
        let mut framer = MessageFramer::new();
        assert_eq!(
            framer.append(&joined),
            vec![b"hello".to_vec(), b"world!".to_vec()]
        );
    }

    #[test]
    fn rejects_zero_and_oversized_lengths() {
        let mut framer = MessageFramer::new();
        assert!(framer.append(&[0, 0, 0, 0]).is_empty());
        assert!(framer.has_protocol_error());

        let mut framer = MessageFramer::new();
        let oversized = ((MAX_CONTROL_MESSAGE_LENGTH + 1) as u32).to_be_bytes();
        assert!(framer.append(&oversized).is_empty());
        assert!(framer.has_protocol_error());
    }
}
