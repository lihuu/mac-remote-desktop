//! Windows 剪贴板双向同步：文本 + 图片（PNG ↔ CF_DIB）。
//!
//! 与 Mac 端 `ClipboardSync.swift` 对称：
//! - 本地剪贴板变化（`GetClipboardSequenceNumber` 变化）→ 读内容 → 广播给所有主控端；
//! - 收到主控端的 `clipboard` 消息 → 写进 Windows 剪贴板，并记下指纹防回环；
//! - 只在有活跃会话时读剪贴板，待机零开销。

use std::sync::Arc;
use std::time::Duration;

use mrd_proto::control::{ControlMessage, msg};

use crate::control::HostState;

const MAX_TEXT_BYTES: usize = 1024 * 1024;
const MAX_PNG_BYTES: usize = 2_500_000;
const POLL_INTERVAL: Duration = Duration::from_millis(250);

/// 同步内容（和 Mac 端 `ClipboardPayload` 对应）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ClipboardPayload {
    Text(String),
    Png(Vec<u8>),
}

impl ClipboardPayload {
    pub fn fingerprint(&self) -> u64 {
        // FNV-1a：防回环只需要"内容有没有变"，不需要抗碰撞。
        let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
        let mut feed = |bytes: &[u8]| {
            for byte in bytes {
                hash ^= u64::from(*byte);
                hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
            }
        };
        match self {
            Self::Text(text) => {
                feed(b"t");
                feed(text.as_bytes());
            }
            Self::Png(data) => {
                feed(b"p");
                feed(data);
            }
        }
        hash
    }

    pub fn to_message(&self) -> ControlMessage {
        let mut message = ControlMessage::new(msg::CLIPBOARD);
        match self {
            Self::Text(text) => message.clipboardText = Some(text.clone()),
            Self::Png(data) => message.clipboardPNGData = Some(data.clone()),
        }
        message
    }

    pub fn from_message(message: &ControlMessage) -> Option<Self> {
        if message.r#type != msg::CLIPBOARD {
            return None;
        }
        if let Some(data) = &message.clipboardPNGData {
            if !data.is_empty() && data.len() <= MAX_PNG_BYTES {
                return Some(Self::Png(data.clone()));
            }
        }
        if let Some(text) = &message.clipboardText {
            if !text.is_empty() && text.len() <= MAX_TEXT_BYTES {
                return Some(Self::Text(text.clone()));
            }
        }
        None
    }
}

/// 主机剪贴板 → 主控端的待推送内容，以及防回环状态。
#[derive(Default)]
pub struct ClipboardState {
    /// 每次内容变化 +1；控制连接按版本号取最新消息。
    pub version: u64,
    pub pending: Option<ControlMessage>,
    /// 最近一次同步过的内容指纹（本地发出或远端写入），用于防回环。
    pub last_hash: Option<u64>,
    /// 最近一次看到的剪贴板序号，避免重复解析。
    pub last_sequence: u32,
}

/// 启动轮询线程（进程内只需要一个）。
pub fn spawn(state: Arc<HostState>) {
    let _ = std::thread::Builder::new()
        .name("mrd-clipboard".into())
        .spawn(move || poll_loop(state));
}

fn poll_loop(state: Arc<HostState>) {
    if let Ok(mut guard) = state.clipboard.lock() {
        guard.last_sequence = sequence_number();
    }
    loop {
        std::thread::sleep(POLL_INTERVAL);
        let active = state
            .sessions
            .lock()
            .map(|sessions| !sessions.is_empty())
            .unwrap_or(false);
        let Ok(mut guard) = state.clipboard.lock() else {
            return;
        };
        if !active {
            // 待机时只对齐序号：连上之后不会把几分钟前复制的东西推过去。
            guard.last_sequence = sequence_number();
            continue;
        }
        let sequence = sequence_number();
        if sequence == guard.last_sequence {
            continue;
        }
        guard.last_sequence = sequence;
        let Some(payload) = read_payload() else {
            continue; // 复制的是文件等不支持的内容
        };
        let hash = payload.fingerprint();
        if guard.last_hash == Some(hash) {
            continue;
        }
        guard.last_hash = Some(hash);
        guard.version += 1;
        guard.pending = Some(payload.to_message());
        tracing::debug!(bytes = payload_size(&payload), "本地剪贴板变化，已广播");
    }
}

/// 处理主控端发来的剪贴板：写进 Windows 剪贴板，并转发给其它主控端。
pub fn apply_remote(state: &HostState, message: &ControlMessage) -> bool {
    let Some(payload) = ClipboardPayload::from_message(message) else {
        return false;
    };
    let hash = payload.fingerprint();
    let Ok(mut guard) = state.clipboard.lock() else {
        return false;
    };
    if guard.last_hash == Some(hash) {
        return true; // 就是刚同步出去的内容，忽略
    }
    if !write_payload(&payload) {
        tracing::warn!("写入 Windows 剪贴板失败");
        return false;
    }
    guard.last_hash = Some(hash);
    guard.last_sequence = sequence_number();
    // 其它主控端也要拿到这份内容（发送方自己会按指纹去重）。
    guard.version += 1;
    guard.pending = Some(payload.to_message());
    tracing::debug!(bytes = payload_size(&payload), "已应用主控端剪贴板");
    true
}

fn payload_size(payload: &ClipboardPayload) -> usize {
    match payload {
        ClipboardPayload::Text(text) => text.len(),
        ClipboardPayload::Png(data) => data.len(),
    }
}

// MARK: - Win32 剪贴板读写

use windows::Win32::Foundation::{HANDLE, HGLOBAL};
use windows::Win32::System::DataExchange::{
    CloseClipboard, EmptyClipboard, GetClipboardData, GetClipboardSequenceNumber, OpenClipboard,
    SetClipboardData,
};
use windows::Win32::System::Memory::{
    GMEM_MOVEABLE, GlobalAlloc, GlobalLock, GlobalSize, GlobalUnlock,
};

const CF_TEXT_FORMAT: u32 = 1;
const CF_DIB_FORMAT: u32 = 8;
const CF_UNICODETEXT_FORMAT: u32 = 13;

fn sequence_number() -> u32 {
    unsafe { GetClipboardSequenceNumber() }
}

/// 打开剪贴板（别的进程可能正占着，重试几次）。
fn open_clipboard() -> bool {
    for _ in 0..5 {
        if unsafe { OpenClipboard(None) }.is_ok() {
            return true;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    false
}

/// 读当前剪贴板内容：优先图片（CF_DIB），其次 Unicode 文本。
fn read_payload() -> Option<ClipboardPayload> {
    if !open_clipboard() {
        return None;
    }
    let result = (|| {
        if let Some(dib) = read_dib() {
            if let Some((width, height, rgba)) = dib_to_rgba(&dib) {
                if let Some(png) = encode_png(width, height, &rgba) {
                    if png.len() <= MAX_PNG_BYTES {
                        return Some(ClipboardPayload::Png(png));
                    }
                }
            }
        }
        read_text()
    })();
    unsafe {
        let _ = CloseClipboard();
    }
    result
}

fn read_text() -> Option<ClipboardPayload> {
    unsafe {
        let handle = GetClipboardData(CF_UNICODETEXT_FORMAT).ok()?;
        let hglobal = HGLOBAL(handle.0);
        let pointer = GlobalLock(hglobal) as *const u16;
        if pointer.is_null() {
            return None;
        }
        let units = GlobalSize(hglobal) / 2;
        let mut length = 0usize;
        while length < units {
            if *pointer.add(length) == 0 {
                break;
            }
            length += 1;
        }
        let slice = std::slice::from_raw_parts(pointer, length);
        let text = String::from_utf16_lossy(slice);
        let _ = GlobalUnlock(hglobal);
        if text.is_empty() || text.len() > MAX_TEXT_BYTES {
            return None;
        }
        Some(ClipboardPayload::Text(text))
    }
}

fn read_dib() -> Option<Vec<u8>> {
    unsafe {
        let handle = GetClipboardData(CF_DIB_FORMAT).ok()?;
        let hglobal = HGLOBAL(handle.0);
        let size = GlobalSize(hglobal);
        if size == 0 {
            return None;
        }
        let pointer = GlobalLock(hglobal) as *const u8;
        if pointer.is_null() {
            return None;
        }
        let data = std::slice::from_raw_parts(pointer, size).to_vec();
        let _ = GlobalUnlock(hglobal);
        Some(data)
    }
}

fn write_payload(payload: &ClipboardPayload) -> bool {
    if !open_clipboard() {
        return false;
    }
    let ok = unsafe {
        let _ = EmptyClipboard();
        match payload {
            ClipboardPayload::Text(text) => write_text(text),
            ClipboardPayload::Png(png) => match decode_png(png) {
                Some((width, height, rgba)) => write_dib(&rgba_to_dib(width, height, &rgba)),
                None => false,
            },
        }
    };
    unsafe {
        let _ = CloseClipboard();
    }
    ok
}

unsafe fn write_text(text: &str) -> bool {
    let units: Vec<u16> = text.encode_utf16().chain(std::iter::once(0)).collect();
    let bytes = units.len() * 2;
    let Ok(handle) = (unsafe { GlobalAlloc(GMEM_MOVEABLE, bytes) }) else {
        return false;
    };
    let pointer = unsafe { GlobalLock(handle) } as *mut u16;
    if pointer.is_null() {
        return false;
    }
    unsafe {
        std::ptr::copy_nonoverlapping(units.as_ptr(), pointer, units.len());
        let _ = GlobalUnlock(handle);
        SetClipboardData(CF_UNICODETEXT_FORMAT, Some(HANDLE(handle.0))).is_ok()
    }
}

unsafe fn write_dib(dib: &[u8]) -> bool {
    let Ok(handle) = (unsafe { GlobalAlloc(GMEM_MOVEABLE, dib.len()) }) else {
        return false;
    };
    let pointer = unsafe { GlobalLock(handle) } as *mut u8;
    if pointer.is_null() {
        return false;
    }
    unsafe {
        std::ptr::copy_nonoverlapping(dib.as_ptr(), pointer, dib.len());
        let _ = GlobalUnlock(handle);
        SetClipboardData(CF_DIB_FORMAT, Some(HANDLE(handle.0))).is_ok()
    }
}

// MARK: - DIB ⇄ RGBA ⇄ PNG

/// CF_DIB（BITMAPINFOHEADER + 像素）→ RGBA8。
fn dib_to_rgba(dib: &[u8]) -> Option<(u32, u32, Vec<u8>)> {
    if dib.len() < 40 {
        return None;
    }
    let header_size = u32::from_le_bytes(dib[0..4].try_into().ok()?) as usize;
    let width = i32::from_le_bytes(dib[4..8].try_into().ok()?);
    let height = i32::from_le_bytes(dib[8..12].try_into().ok()?);
    let bit_count = u16::from_le_bytes(dib[14..16].try_into().ok()?);
    let compression = u32::from_le_bytes(dib[16..20].try_into().ok()?);

    if header_size < 40 || header_size > dib.len() || width <= 0 || height == 0 {
        return None;
    }
    let (width, height, top_down) = if height < 0 {
        (width as u32, (-height) as u32, true)
    } else {
        (width as u32, height as u32, false)
    };
    if width == 0 || height == 0 || width > 16384 || height > 16384 {
        return None;
    }
    // BI_RGB = 0，BI_BITFIELDS = 3（40 字节头后面跟 3 个 DWORD 掩码）
    let pixel_offset = match compression {
        0 => header_size,
        3 => header_size + 12,
        _ => return None,
    };
    let bytes_per_pixel = match bit_count {
        32 => 4usize,
        24 => 3usize,
        _ => return None,
    };
    let stride = (width as usize * bytes_per_pixel).div_ceil(4) * 4;
    let needed = pixel_offset + stride * height as usize;
    if needed > dib.len() {
        return None;
    }

    let mut rgba = vec![0u8; width as usize * height as usize * 4];
    for row in 0..height as usize {
        let source_row = if top_down {
            row
        } else {
            height as usize - 1 - row
        };
        let source = &dib[pixel_offset + source_row * stride..];
        let target = &mut rgba[row * width as usize * 4..];
        for column in 0..width as usize {
            let pixel = &source[column * bytes_per_pixel..];
            // DIB 是 BGRA/BGR 顺序
            target[column * 4] = pixel[2];
            target[column * 4 + 1] = pixel[1];
            target[column * 4 + 2] = pixel[0];
            target[column * 4 + 3] = if bytes_per_pixel == 4 { pixel[3] } else { 0xFF };
        }
    }
    Some((width, height, rgba))
}

/// RGBA8 → CF_DIB（32bpp BI_RGB，自下而上）。
fn rgba_to_dib(width: u32, height: u32, rgba: &[u8]) -> Vec<u8> {
    let stride = width as usize * 4;
    let mut dib = vec![0u8; 40 + stride * height as usize];
    dib[0..4].copy_from_slice(&40u32.to_le_bytes());
    dib[4..8].copy_from_slice(&(width as i32).to_le_bytes());
    dib[8..12].copy_from_slice(&(height as i32).to_le_bytes()); // 正数 = 自下而上
    dib[12..14].copy_from_slice(&1u16.to_le_bytes()); // planes
    dib[14..16].copy_from_slice(&32u16.to_le_bytes()); // bit count
    dib[16..20].copy_from_slice(&0u32.to_le_bytes()); // BI_RGB
    dib[20..24].copy_from_slice(&((stride * height as usize) as u32).to_le_bytes());
    for row in 0..height as usize {
        let source_row = height as usize - 1 - row;
        let source = &rgba[source_row * stride..source_row * stride + stride];
        let target = &mut dib[40 + row * stride..40 + row * stride + stride];
        for column in 0..width as usize {
            target[column * 4] = source[column * 4 + 2];
            target[column * 4 + 1] = source[column * 4 + 1];
            target[column * 4 + 2] = source[column * 4];
            target[column * 4 + 3] = source[column * 4 + 3];
        }
    }
    dib
}

fn encode_png(width: u32, height: u32, rgba: &[u8]) -> Option<Vec<u8>> {
    let mut output = Vec::new();
    {
        let mut encoder = png::Encoder::new(&mut output, width, height);
        encoder.set_color(png::ColorType::Rgba);
        encoder.set_depth(png::BitDepth::Eight);
        let mut writer = encoder.write_header().ok()?;
        writer.write_image_data(rgba).ok()?;
    }
    Some(output)
}

fn decode_png(data: &[u8]) -> Option<(u32, u32, Vec<u8>)> {
    let decoder = png::Decoder::new(std::io::Cursor::new(data));
    let mut reader = decoder.read_info().ok()?;
    let mut buffer = vec![0u8; reader.output_buffer_size()];
    let info = reader.next_frame(&mut buffer).ok()?;
    buffer.truncate(info.buffer_size());
    let rgba = match info.color_type {
        png::ColorType::Rgba => buffer,
        png::ColorType::Rgb => {
            let mut out = Vec::with_capacity(info.width as usize * info.height as usize * 4);
            for pixel in buffer.chunks_exact(3) {
                out.extend_from_slice(&[pixel[0], pixel[1], pixel[2], 0xFF]);
            }
            out
        }
        png::ColorType::Grayscale => {
            let mut out = Vec::with_capacity(info.width as usize * info.height as usize * 4);
            for value in buffer {
                out.extend_from_slice(&[value, value, value, 0xFF]);
            }
            out
        }
        _ => return None,
    };
    Some((info.width, info.height, rgba))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dib_round_trip_keeps_pixels() {
        // 2x2：左上红、右上绿、左下蓝、右下白
        let rgba = vec![
            255, 0, 0, 255, 0, 255, 0, 255, //
            0, 0, 255, 255, 255, 255, 255, 255,
        ];
        let dib = rgba_to_dib(2, 2, &rgba);
        assert_eq!(dib.len(), 40 + 16);
        let (width, height, decoded) = dib_to_rgba(&dib).unwrap();
        assert_eq!((width, height), (2, 2));
        assert_eq!(decoded, rgba);
    }

    #[test]
    fn padded_stride_is_honored() {
        // 3x1 24bpp：stride = 12（9 字节 + 3 字节填充）
        let mut dib = vec![0u8; 40 + 12];
        dib[0..4].copy_from_slice(&40u32.to_le_bytes());
        dib[4..8].copy_from_slice(&3i32.to_le_bytes());
        dib[8..12].copy_from_slice(&1i32.to_le_bytes());
        dib[12..14].copy_from_slice(&1u16.to_le_bytes());
        dib[14..16].copy_from_slice(&24u16.to_le_bytes());
        // BGR: 蓝 绿 红
        dib[40..43].copy_from_slice(&[255, 0, 0]);
        dib[43..46].copy_from_slice(&[0, 255, 0]);
        dib[46..49].copy_from_slice(&[0, 0, 255]);
        let (width, height, rgba) = dib_to_rgba(&dib).unwrap();
        assert_eq!((width, height), (3, 1));
        assert_eq!(&rgba[0..4], &[0, 0, 255, 255]);
        assert_eq!(&rgba[4..8], &[0, 255, 0, 255]);
        assert_eq!(&rgba[8..12], &[255, 0, 0, 255]);
    }

    #[test]
    fn png_round_trip() {
        let rgba = vec![10u8, 20, 30, 255, 40, 50, 60, 255];
        let png = encode_png(2, 1, &rgba).unwrap();
        let (width, height, decoded) = decode_png(&png).unwrap();
        assert_eq!((width, height), (2, 1));
        assert_eq!(decoded, rgba);
    }

    #[test]
    fn payload_fingerprint_differs_by_kind() {
        let text = ClipboardPayload::Text("hello".into());
        let png = ClipboardPayload::Png(b"hello".to_vec());
        assert_ne!(text.fingerprint(), png.fingerprint());
        assert_eq!(text.fingerprint(), ClipboardPayload::Text("hello".into()).fingerprint());
    }
}
