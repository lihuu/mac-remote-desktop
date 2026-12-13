//! Windows Host 库入口。
//!
//! 控制通道/认证、WGC 采集 + HEVC 编码、视频通道、输入/VDD 都会作为独立模块接入。

pub mod clock;
pub mod config;
pub mod control;
#[cfg(windows)]
pub mod display;
pub mod encoder;
pub mod identity;
pub mod keymap;
pub mod video;

#[cfg(windows)]
pub mod audio;
#[cfg(windows)]
pub mod capture;
#[cfg(windows)]
pub mod clipboard;
#[cfg(windows)]
pub mod drop_target;
#[cfg(windows)]
pub mod files;
#[cfg(windows)]
pub mod gdi_desktop;
#[cfg(windows)]
pub mod input;

pub use config::{Config, TrustMode};
pub use control::run;
