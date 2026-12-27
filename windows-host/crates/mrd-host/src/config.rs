//! Host 运行配置。
//!
//! 三层优先级（越低越优先）：默认值 < 配置文件 < 命令行参数。
//! 配置文件默认在 `%LOCALAPPDATA%\MacRemoteDesktop\host.json`（存在才读），
//! 也可以用 `--config <路径>` 指定。

use std::path::{Path, PathBuf};

use anyhow::{Context, Result, bail};
use serde::Deserialize;

#[derive(Debug, Clone)]
pub enum TrustMode {
    /// 开发/自动化测试：任何客户端都视为已信任。
    TrustAll,
    /// 首次连接需要输入这个 6 位配对码；成功后仍不落信任库（当前版本）。
    Pin(String),
}

impl TrustMode {
    pub fn is_trust_all(&self) -> bool {
        matches!(self, Self::TrustAll)
    }

    pub fn pin(&self) -> Option<&str> {
        match self {
            Self::Pin(code) => Some(code.as_str()),
            Self::TrustAll => None,
        }
    }

    pub fn pin_available(&self) -> bool {
        self.pin().is_some()
    }
}

/// 虚拟屏的桌面布局。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum VddLayout {
    /// 镜像（复制）：一个桌面，物理屏显示和虚拟屏同一画面（默认）。
    #[default]
    Clone,
    /// 扩展：虚拟屏单独一块桌面，并设为主屏（无头/多桌面场景才需要）。
    Extend,
}

/// 虚拟屏设备策略（开关）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum VddPolicy {
    /// 有物理显示器就关、没有就开（默认）。
    #[default]
    Auto,
    /// 总是启用虚拟屏设备。
    Always,
    /// 总是关闭虚拟屏设备（单屏，直接采物理屏）。
    Never,
}

impl VddPolicy {
    pub fn parse(value: &str) -> Result<Self> {
        match value.trim().to_ascii_lowercase().as_str() {
            "auto" => Ok(Self::Auto),
            "on" | "always" | "true" => Ok(Self::Always),
            "off" | "never" | "false" => Ok(Self::Never),
            other => bail!("虚拟屏策略只能是 auto / on / off，收到 {other:?}"),
        }
    }
}

/// 虚拟屏（VDD）跟随策略。`None` / `0` 都表示"自动"。
#[derive(Debug, Clone, Default)]
pub struct VddConfig {
    /// 设备策略（开关）：auto / always / never。
    pub policy: VddPolicy,
    /// 桌面布局，默认镜像。
    pub layout: VddLayout,
    /// 分辨率覆盖；`None` = 跟随主控端上报的像素尺寸（Retina 的物理像素）。
    pub resolution: Option<(u32, u32)>,
    /// 刷新率；`None` = 跟随主控端（客户端还没上报刷新率时用 60）。
    pub refresh_hz: Option<u32>,
    /// DPI 缩放百分比；`None` = 跟随主控端 `backingScaleFactor`（Retina → 200）。
    pub scale_percent: Option<u32>,
}

impl VddConfig {
    /// 实际使用的刷新率（自动时先按客户端上报值，拿不到用 60）。
    pub fn effective_hz(&self, client_hz: Option<u32>) -> u32 {
        self.refresh_hz.or(client_hz).unwrap_or(60).clamp(30, 360)
    }

    /// 实际使用的 DPI 百分比（自动时跟客户端缩放）。
    pub fn effective_scale_percent(&self, client_scale: Option<f64>) -> u32 {
        if let Some(percent) = self.scale_percent {
            return percent.clamp(50, 500);
        }
        let scale = client_scale.unwrap_or(2.0);
        (scale * 100.0).round().clamp(50.0, 500.0) as u32
    }
}

#[derive(Debug, Clone)]
pub struct Config {
    pub control_port: u16,
    pub video_port: u16,
    pub file_port: u16,
    pub audio_port: u16,
    pub host_name: String,
    pub display_name: Option<String>,
    /// 强制控制/视频/音频/文件通道加密；客户端 wantEncryption 也会触发。
    pub encrypt: bool,
    pub trust_mode: TrustMode,
    pub identity_path: PathBuf,
    /// 采集/编码目标帧率（自动模式下已按虚拟屏刷新率解析好）。
    pub fps: u32,
    /// `true` = 帧率跟随虚拟屏刷新率（连接后刷新率变了要重配采集）。
    pub fps_auto: bool,
    /// 视频码率；0 表示按分辨率自动计算。
    pub bitrate_bps: u32,
    /// 采集哪块显示器：0 = 主显示器，1.. = `Monitor::from_index`。
    pub monitor_index: usize,
    /// 强制使用内置静态测试画面（排查协议问题）。
    pub test_pattern: bool,
    /// 虚拟屏跟随设置；`None` = 不启用（直接录物理屏）。
    pub vdd: Option<VddConfig>,
    /// 光标是否烧进视频帧（true）还是留空由主控端本地绘制（false）。
    pub cursor_in_video: bool,
    /// 登录界面模式：以 SYSTEM 跑在控制台会话里，用 GDI 抓安全桌面（由 mrd-service 拉起）。
    pub secure_desktop: bool,
}

impl Config {
    pub fn default_identity_path() -> PathBuf {
        if let Ok(local_app_data) = std::env::var("LOCALAPPDATA") {
            return PathBuf::from(local_app_data)
                .join("MacRemoteDesktop")
                .join("device_identity.key");
        }
        if let Ok(home) = std::env::var("HOME") {
            return PathBuf::from(home)
                .join("Library/Application Support/MacRemoteDesktop")
                .join("device_identity.key");
        }
        PathBuf::from("mrd_host_device_identity.key")
    }

    pub fn default_host_name() -> String {
        std::env::var("COMPUTERNAME")
            .or_else(|_| std::env::var("HOSTNAME"))
            .unwrap_or_else(|_| "WINDOWS-HOST".to_string())
    }

    /// 默认配置文件路径：`%LOCALAPPDATA%\MacRemoteDesktop\host.json`。
    pub fn default_config_path() -> Option<PathBuf> {
        let base = std::env::var("LOCALAPPDATA")
            .ok()
            .map(PathBuf::from)
            .or_else(|| std::env::var("HOME").ok().map(PathBuf::from))?;
        Some(base.join("MacRemoteDesktop").join("host.json"))
    }

    /// 默认日志文件路径：和配置文件同目录的 `host.log`；`MRD_HOST_LOG` 可覆盖。
    pub fn default_log_path() -> Option<PathBuf> {
        if let Some(path) = std::env::var_os("MRD_HOST_LOG") {
            return Some(PathBuf::from(path));
        }
        Some(Self::default_config_path()?.with_file_name("host.log"))
    }

    /// 读配置文件；文件不存在视为"全默认"。
    pub fn read_config_file(path: &Path) -> Result<FileConfig> {
        let text = match std::fs::read_to_string(path) {
            Ok(text) => text,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                return Ok(FileConfig::default());
            }
            Err(error) => {
                return Err(error).with_context(|| format!("读取 {} 失败", path.display()));
            }
        };
        let file: FileConfig = serde_json::from_str(&text)
            .with_context(|| format!("解析 {} 失败（JSON 格式不对）", path.display()))?;
        tracing::info!(path = %path.display(), "已加载配置文件");
        Ok(file)
    }
}

/// `host.json` 的结构，全部可选。
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct FileConfig {
    /// 采集帧率；0/缺省 = 跟虚拟屏刷新率。
    pub fps: Option<u32>,
    /// 码率 Mbps；0/缺省 = 自动（像素率 × 0.20，夹在 25–160Mbps）。
    pub bitrate_mbps: Option<u32>,
    /// 被控端名称（Bonjour 广播/hello 里用）。
    pub host_name: Option<String>,
    /// 采集相关设置。
    pub capture: Option<FileCapture>,
    pub vdd: Option<FileVdd>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct FileCapture {
    /// `"hidden"`（默认，光标不进画面）或 `"embedded"`（用 Windows 光标，烧进视频）。
    pub cursor: Option<String>,
}

impl FileCapture {
    /// 解析 `capture.cursor`：返回 `true` 表示光标烧进视频。
    pub fn cursor_in_video(&self) -> Result<bool> {
        match self.cursor.as_deref().map(str::trim) {
            None | Some("") => Ok(false),
            Some(value) if value.eq_ignore_ascii_case("hidden") => Ok(false),
            Some(value) if value.eq_ignore_ascii_case("embedded") => Ok(true),
            Some(other) => bail!("capture.cursor 只能是 \"hidden\" 或 \"embedded\"，收到 {other:?}"),
        }
    }
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct FileVdd {
    /// 是否启用虚拟屏（等价于命令行的 `--virtual-display`）。
    pub enabled: Option<bool>,
    /// `"auto"` 或 `"3840x2160"`。
    pub resolution: Option<String>,
    /// 刷新率；0/缺省 = 自动。
    pub refresh_hz: Option<u32>,
    /// DPI 缩放百分比（100/125/…/200）；0/缺省 = 跟主控端。
    pub scale_percent: Option<u32>,
    /// `"clone"`（默认，镜像）或 `"extend"`（独立桌面 + 设为主屏）。
    pub mode: Option<String>,
    /// `"auto"`（默认：有物理屏就关）/ `"on"` / `"off"`。
    pub policy: Option<String>,
}

impl FileVdd {
    /// 解析 `vdd.policy`；没写时按 `vdd.enabled` 兼容旧配置。
    pub fn parse_policy(&self) -> Result<VddPolicy> {
        if let Some(value) = self.policy.as_deref() {
            return VddPolicy::parse(value);
        }
        match self.enabled {
            Some(true) => Ok(VddPolicy::Always),
            Some(false) => Ok(VddPolicy::Never),
            None => Ok(VddPolicy::Auto),
        }
    }

    /// 解析 `vdd.mode`。
    pub fn parse_layout(&self) -> Result<VddLayout> {
        match self.mode.as_deref().map(str::trim) {
            None | Some("") => Ok(VddLayout::Clone),
            Some(value)
                if value.eq_ignore_ascii_case("clone")
                    || value.eq_ignore_ascii_case("mirror")
                    || value.eq_ignore_ascii_case("duplicate") =>
            {
                Ok(VddLayout::Clone)
            }
            Some(value) if value.eq_ignore_ascii_case("extend") => Ok(VddLayout::Extend),
            Some(other) => bail!("vdd.mode 只能是 \"clone\" 或 \"extend\"，收到 {other:?}"),
        }
    }

    /// 把 `"3840x2160"` / `"auto"` 解析成分辨率。
    pub fn parse_resolution(&self) -> Result<Option<(u32, u32)>> {
        let Some(raw) = self.resolution.as_deref() else {
            return Ok(None);
        };
        let raw = raw.trim();
        if raw.is_empty() || raw.eq_ignore_ascii_case("auto") {
            return Ok(None);
        }
        let (width, height) = raw
            .split_once(['x', 'X'])
            .with_context(|| format!("vdd.resolution 应为 \"auto\" 或 宽x高，收到 {raw:?}"))?;
        let width: u32 = width.trim().parse().context("vdd.resolution 宽度不是数字")?;
        let height: u32 = height.trim().parse().context("vdd.resolution 高度不是数字")?;
        if width < 800 || height < 600 || width > 7680 || height > 4320 {
            bail!("vdd.resolution {width}x{height} 超出 800x600–7680x4320");
        }
        Ok(Some((width & !1, height & !1)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn vdd_config_falls_back_to_client() {
        let vdd = VddConfig::default();
        assert_eq!(vdd.effective_hz(None), 60);
        assert_eq!(vdd.effective_hz(Some(120)), 120);
        assert_eq!(vdd.effective_scale_percent(None), 200);
        assert_eq!(vdd.effective_scale_percent(Some(1.5)), 150);
    }

    #[test]
    fn vdd_config_overrides_client() {
        let vdd = VddConfig {
            policy: VddPolicy::Always,
            layout: VddLayout::Extend,
            resolution: Some((2560, 1440)),
            refresh_hz: Some(160),
            scale_percent: Some(125),
        };
        assert_eq!(vdd.effective_hz(Some(120)), 160);
        assert_eq!(vdd.effective_scale_percent(Some(2.0)), 125);
    }

    #[test]
    fn resolution_string_parsing() {
        let mut vdd = FileVdd {
            resolution: Some("auto".into()),
            ..Default::default()
        };
        assert_eq!(vdd.parse_resolution().unwrap(), None);
        vdd.resolution = Some("3024x1964".into());
        assert_eq!(vdd.parse_resolution().unwrap(), Some((3024, 1964)));
        // 奇数宽高对齐到偶数。
        vdd.resolution = Some("3025x1965".into());
        assert_eq!(vdd.parse_resolution().unwrap(), Some((3024, 1964)));
        vdd.resolution = Some("oops".into());
        assert!(vdd.parse_resolution().is_err());
    }

    #[test]
    fn vdd_policy_parsing() {
        let mut vdd = FileVdd::default();
        assert_eq!(vdd.parse_policy().unwrap(), VddPolicy::Auto);
        vdd.enabled = Some(true);
        assert_eq!(vdd.parse_policy().unwrap(), VddPolicy::Always);
        vdd.enabled = Some(false);
        assert_eq!(vdd.parse_policy().unwrap(), VddPolicy::Never);
        // policy 优先于旧的 enabled
        vdd.policy = Some(" auto ".into());
        assert_eq!(vdd.parse_policy().unwrap(), VddPolicy::Auto);
        vdd.policy = Some("on".into());
        assert_eq!(vdd.parse_policy().unwrap(), VddPolicy::Always);
        assert!(VddPolicy::parse("maybe").is_err());
    }

    #[test]
    fn vdd_layout_parsing() {
        let mut vdd = FileVdd::default();
        assert_eq!(vdd.parse_layout().unwrap(), VddLayout::Clone);
        vdd.mode = Some("mirror".into());
        assert_eq!(vdd.parse_layout().unwrap(), VddLayout::Clone);
        vdd.mode = Some("EXTEND".into());
        assert_eq!(vdd.parse_layout().unwrap(), VddLayout::Extend);
        vdd.mode = Some("nope".into());
        assert!(vdd.parse_layout().is_err());
    }

    #[test]
    fn capture_cursor_parsing() {
        let mut capture = FileCapture::default();
        assert!(!capture.cursor_in_video().unwrap());
        capture.cursor = Some("embedded".into());
        assert!(capture.cursor_in_video().unwrap());
        capture.cursor = Some("HIDDEN".into());
        assert!(!capture.cursor_in_video().unwrap());
        capture.cursor = Some("nope".into());
        assert!(capture.cursor_in_video().is_err());
    }

    #[test]
    fn config_file_defaults_when_missing() {
        let file = Config::read_config_file(Path::new("/nonexistent/mrd-host.json")).unwrap();
        assert!(file.fps.is_none());
        assert!(file.vdd.is_none());
    }
}
