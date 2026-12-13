//! 视频编码：码流整理、像素转换与平台编码器。
//!
//! `bitstream` / `color` 与平台无关（可在 macOS 上单测），
//! `mf` 是 Windows 的 Media Foundation HEVC 硬件编码器。

pub mod bitstream;
pub mod color;

#[cfg(windows)]
pub mod mf;

#[cfg(windows)]
pub use mf::{EncoderConfig, MfHevcEncoder, VideoFrame};
