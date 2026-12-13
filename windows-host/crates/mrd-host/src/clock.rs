//! 进程级单调时钟。
//!
//! `ping/pong` 的 `h` 与视频帧 `timestamp` 必须用同一个时钟。

use std::sync::OnceLock;
use std::time::Instant;

static START: OnceLock<Instant> = OnceLock::new();

pub fn init_clock() {
    let _ = START.set(Instant::now());
}

pub fn now_micros() -> u64 {
    START.get_or_init(Instant::now).elapsed().as_micros() as u64
}
