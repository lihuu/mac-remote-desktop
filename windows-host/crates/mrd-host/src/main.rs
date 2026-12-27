//! Windows 被控端（Host）入口。

// GUI 子系统：登录自启、手动双击都不弹控制台窗口。代价是没有现成的 stdout——
// 诊断输出靠 `init_stdio` 现场接回终端，运行日志靠 `init_logging` 落文件。
#![cfg_attr(windows, windows_subsystem = "windows")]

use std::path::Path;

use anyhow::{Context, Result, bail};
use clap::Parser;
use mrd_host::{Config, TrustMode};
use tracing_subscriber::EnvFilter;
use tracing_subscriber::fmt;
use tracing_subscriber::prelude::*;

/// Mac Remote Desktop Windows Host
#[derive(Debug, Parser)]
#[command(name = "mrd-host", version, about = "Windows 被控端（受控端）")]
struct Args {
    /// 控制通道端口
    #[arg(long, default_value_t = 59100)]
    control_port: u16,

    /// 视频通道端口（协议字段名仍是 udpPort，但实际走 TCP）
    #[arg(long, default_value_t = 59101)]
    video_port: u16,

    /// 文件通道端口
    #[arg(long, default_value_t = 59102)]
    file_port: u16,

    /// 音频通道端口
    #[arg(long, default_value_t = 59103)]
    audio_port: u16,

    /// 广播/显示的主机名
    #[arg(long)]
    host_name: Option<String>,

    /// 目标虚拟显示器名称（Virtual-Display-Driver，后续接入）
    #[arg(long)]
    display_name: Option<String>,

    /// 强制通道加密（客户端 wantEncryption 也会触发）
    #[arg(long)]
    encrypt: bool,

    /// 开发模式：任何客户端都视为已信任（不要在生产用）
    #[arg(long)]
    trust_all: bool,

    /// 固定 6 位配对码；不传则启动时随机生成
    #[arg(long)]
    pin: Option<String>,

    /// 设备身份私钥路径（默认 %LOCALAPPDATA%\MacRemoteDesktop\device_identity.key）
    #[arg(long)]
    identity_path: Option<std::path::PathBuf>,

    /// 目标帧率；不填 = 跟虚拟屏刷新率（没有虚拟屏时 60）
    #[arg(long)]
    fps: Option<u32>,

    /// 视频码率（Mbps）；不填/0 = 按分辨率自动（像素率 × 0.20，夹在 25–160Mbps）
    #[arg(long)]
    bitrate_mbps: Option<u32>,

    /// 采集哪块显示器：0 = 主显示器，1.. = 第 N 块
    #[arg(long, default_value_t = 0)]
    monitor: usize,

    /// 使用内置静态测试画面，不采集屏幕（排查协议用）
    #[arg(long)]
    test_pattern: bool,

    /// 列出当前会话的显示器（含虚拟显示器）后退出
    #[arg(long)]
    list_monitors: bool,

    /// 用 VDD 虚拟屏跟随主控端（Retina）分辨率；物理显示器分辨率不变
    #[arg(long)]
    virtual_display: bool,

    /// 虚拟屏分辨率覆盖，如 3840x2160；不填 = 跟随主控端上报的像素尺寸
    #[arg(long)]
    vdd_resolution: Option<String>,

    /// 虚拟屏刷新率，如 120 / 160；不填 = 跟随主控端（拿不到用 60）
    #[arg(long)]
    vdd_hz: Option<u32>,

    /// 虚拟屏 DPI 缩放百分比，如 200；不填 = 跟随主控端缩放（Retina → 200）
    #[arg(long)]
    vdd_scale: Option<u32>,

    /// 光标模式：hidden = 不进画面、由主控端本地绘制（默认）；embedded = 用 Windows 光标烧进视频
    #[arg(long, value_name = "hidden|embedded")]
    capture_cursor: Option<String>,

    /// 虚拟屏布局：clone = 镜像（默认，物理屏同步显示）；extend = 独立桌面并设为主屏
    #[arg(long, value_name = "clone|extend")]
    vdd_mode: Option<String>,

    /// 虚拟屏开关（持久策略）：auto = 有物理屏就关、没屏就开（默认）；on = 总是开；off = 总是关
    #[arg(long, value_name = "auto|on|off")]
    vdd_policy: Option<String>,

    /// 登录界面模式：跑在控制台会话（SYSTEM）里，用 GDI 抓安全桌面；由 mrd-service 拉起
    #[arg(long)]
    secure_desktop: bool,

    /// 配置文件路径（JSON）；不填则读 %LOCALAPPDATA%\MacRemoteDesktop\host.json
    #[arg(long)]
    config: Option<std::path::PathBuf>,

    /// 诊断：把 VDD 配成指定分辨率（如 3840x2160）后退出
    #[arg(long)]
    set_vdd: Option<String>,

    /// 诊断：强制重写 VDD 配置并重启驱动（搭配 --set-vdd 使用）
    #[arg(long)]
    force_reload: bool,

    /// 诊断：把指定显示器（如 \\.\DISPLAY9）设为主屏，打印前后拓扑
    #[arg(long)]
    make_primary: Option<String>,

    /// 诊断：把屏幕坐标 (x,y) 解析成拖放落点，例如 --probe-drop 200,200
    #[arg(long, value_name = "x,y")]
    probe_drop: Option<String>,

    /// 虚拟屏开关：on = 启用设备，off = 恢复布局并禁用设备，status = 打印当前拓扑
    #[arg(long, value_name = "on|off|status")]
    vdd: Option<String>,
}

#[cfg(windows)]
fn list_monitors() -> Result<()> {
    // 先声明 DPI 感知，否则系统会把 DPI 按缩放虚拟化，打印出来的值不可信。
    unsafe {
        use windows::Win32::UI::HiDpi::{
            DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, SetProcessDpiAwarenessContext,
        };
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    }
    for display in mrd_host::display::enumerate_displays() {
        println!(
            "{} {}x{} @{}Hz dpi={} ({}%) primary={} virtual={} placeholder={} pos=({}, {})",
            display.device,
            display.width,
            display.height,
            display.hz,
            display.dpi,
            display.dpi * 100 / 96,
            display.primary,
            display.is_virtual(),
            display.is_placeholder(),
            display.left,
            display.top,
        );
        println!("   adapter: {}", display.adapter);
        println!("   monitor: {}", display.monitor);
        let modes = mrd_host::display::supported_modes(&display.device);
        let summary: Vec<String> = modes
            .iter()
            .map(|(w, h, hz)| format!("{w}x{h}@{hz}"))
            .collect();
        println!("   modes: {}", summary.join(", "));
    }
    Ok(())
}

#[cfg(windows)]
fn set_vdd(spec: &str, force: bool) -> Result<()> {
    let (width, height) = spec
        .split_once('x')
        .context("--set-vdd 格式应为 宽x高，例如 3840x2160")?;
    let width: u32 = width.parse().context("宽度不是数字")?;
    let height: u32 = height.parse().context("高度不是数字")?;
    if force {
        mrd_host::display::force_reload_vdd(width, height, 60)?;
    } else {
        mrd_host::display::ensure_mode(width, height, 60)?;
    }
    let Some(display) = mrd_host::display::find_virtual_display() else {
        println!("已把 {width}x{height}@60 写进 C:\\VirtualDisplayDriver\\vdd_settings.xml。");
        println!("当前会话看不到真实的虚拟屏（SSH/session 0 只有 WinDisc 占位），");
        println!("请在桌面会话里运行 --list-monitors 确认 VDD 已提供该模式。");
        return Ok(());
    };
    mrd_host::display::set_mode(&display.device, width, height, 60)?;
    println!("VDD {} -> {width}x{height}@60", display.device);
    for (w, h, hz) in mrd_host::display::supported_modes(&display.device) {
        println!("  {w}x{h}@{hz}");
    }
    Ok(())
}

#[cfg(windows)]
fn vdd_command(action: &str) -> Result<()> {
    match action.trim().to_ascii_lowercase().as_str() {
        "on" => {
            mrd_host::display::set_virtual_device_enabled(true)?;
            println!("虚拟屏已启用（Windows 设置里会多出一块显示器）");
        }
        "off" => {
            mrd_host::display::shutdown_virtual_display()?;
            println!("已恢复单屏并禁用虚拟屏");
        }
        "status" => {
            for info in mrd_host::display::enumerate_displays() {
                println!(
                    "{} {}x{}@{}Hz primary={} virtual={} pos=({}, {})",
                    info.device,
                    info.width,
                    info.height,
                    info.hz,
                    info.primary,
                    info.is_virtual(),
                    info.left,
                    info.top
                );
            }
            return Ok(());
        }
        other => bail!("--vdd 只支持 on / off / status，收到 {other:?}"),
    }
    Ok(())
}

#[cfg(windows)]
fn probe_drop(spec: &str) -> Result<()> {
    let (x, y) = spec.split_once(',').context("--probe-drop 格式应为 x,y")?;
    let point = windows::Win32::Foundation::POINT {
        x: x.trim().parse().context("x 不是数字")?,
        y: y.trim().parse().context("y 不是数字")?,
    };
    mrd_host::drop_target::probe(point);
    Ok(())
}

#[cfg(windows)]
fn make_primary(device: &str) -> Result<()> {
    unsafe {
        use windows::Win32::UI::HiDpi::{
            DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, SetProcessDpiAwarenessContext,
        };
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    }
    println!("--- 切换前 ---");
    list_monitors()?;
    mrd_host::display::set_primary(device)?;
    println!("--- 切换后 ---");
    list_monitors()?;
    Ok(())
}

#[cfg(not(windows))]
fn list_monitors() -> Result<()> {
    bail!("--list-monitors 只在 Windows 上可用")
}

/// 让 stdout/stderr 有地方去；返回 stdout 是不是终端（决定要不要输出 ANSI 颜色）。
///
/// GUI 子系统的进程默认没有控制台，std 句柄是空的，这时 `println!` 会直接 panic。
/// 已经是文件或管道的句柄（`>> host.log`、`> diag.txt`）原样保留，其余的按情况补：
/// - 父进程是终端（在 cmd / PowerShell 里手敲诊断命令）：`AttachConsole` 接回去，
///   重新打开 `CONOUT$` 顶上；
/// - 父进程没有控制台（任务计划程序、资源管理器、服务拉起）：指向 `NUL`，静默丢弃，日志另有文件。
#[cfg(windows)]
fn init_stdio() -> bool {
    use std::os::windows::io::AsRawHandle;
    use std::sync::OnceLock;
    use windows::Win32::Foundation::HANDLE;
    use windows::Win32::Storage::FileSystem::{FILE_TYPE_DISK, FILE_TYPE_PIPE, GetFileType};
    use windows::Win32::System::Console::{
        ATTACH_PARENT_PROCESS, AttachConsole, CONSOLE_MODE, GetConsoleMode, GetStdHandle,
        SetConsoleMode, SetStdHandle, STD_ERROR_HANDLE, STD_HANDLE, STD_OUTPUT_HANDLE,
        ENABLE_VIRTUAL_TERMINAL_PROCESSING,
    };

    // 句柄交给 std 当 stdout/stderr 用，得活到进程结束：存进全局，不关。
    static SINK: OnceLock<std::fs::File> = OnceLock::new();

    // 继承来的控制台句柄在本进程里无效（GUI 子系统不会自动接上父进程的控制台），不算数。
    let redirected = |id: STD_HANDLE| unsafe {
        GetStdHandle(id)
            .map(|handle| {
                let kind = GetFileType(handle);
                kind == FILE_TYPE_DISK || kind == FILE_TYPE_PIPE
            })
            .unwrap_or(false)
    };
    let (stdout_redirected, stderr_redirected) =
        (redirected(STD_OUTPUT_HANDLE), redirected(STD_ERROR_HANDLE));
    if stdout_redirected && stderr_redirected {
        return false;
    }

    let write = |name: &str| std::fs::OpenOptions::new().write(true).open(name).ok();
    let console = unsafe { AttachConsole(ATTACH_PARENT_PROCESS).is_ok() }
        .then(|| write("CONOUT$"))
        .flatten();
    let is_console = console.is_some();
    // 连 NUL 都打不开只能随它去：此时往缺的那个句柄写会 panic，但没有更好的出口。
    let Some(sink) = console.or_else(|| write("NUL")) else {
        return false;
    };
    let handle = HANDLE(sink.as_raw_handle());
    let _ = SINK.set(sink);
    unsafe {
        if !stdout_redirected {
            let _ = SetStdHandle(STD_OUTPUT_HANDLE, handle);
        }
        if !stderr_redirected {
            let _ = SetStdHandle(STD_ERROR_HANDLE, handle);
        }
        if is_console {
            // 终端要开了 VT 处理才认 ANSI 转义（tracing 的等级颜色）。
            let mut mode = CONSOLE_MODE(0);
            if GetConsoleMode(handle, &mut mode).is_ok() {
                let _ = SetConsoleMode(handle, mode | ENABLE_VIRTUAL_TERMINAL_PROCESSING);
            }
        }
    }
    is_console && !stdout_redirected
}

/// 日志两路出口：stdout + `Config::default_log_path()`（文件打不开就只剩 stdout）。
///
/// 后台运行时 stdout 是 NUL，文件是唯一的日志；在终端里手动跑则两边都有。
fn init_logging(default_level: &str, console: bool) {
    let filter =
        EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new(default_level));
    let subscriber = tracing_subscriber::registry().with(
        fmt::Layer::new()
            // stdout 被重定向进文件、或后台运行时，ANSI 转义没有颜色只剩乱码。
            .with_ansi(console)
            .with_filter(filter.clone()),
    );
    match Config::default_log_path().and_then(|path| open_append(&path)) {
        Some(file) => subscriber
            .with(
                fmt::Layer::new()
                    .with_ansi(false)
                    .with_writer(std::sync::Mutex::new(file))
                    .with_filter(filter),
            )
            .init(),
        None => subscriber.init(),
    }
}

/// 以追加方式打开日志文件；父目录不存在就先建。
fn open_append(path: &Path) -> Option<std::fs::File> {
    if let Some(parent) = path.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(path)
        .ok()
}

#[tokio::main]
async fn main() -> std::process::ExitCode {
    // 必须赶在第一句 println!/clap 之前，理由见 init_stdio。
    #[cfg(windows)]
    let console = init_stdio();
    #[cfg(not(windows))]
    let console = true;

    match main_inner(console).await {
        Ok(()) => std::process::ExitCode::SUCCESS,
        Err(error) => {
            // 后台运行时 stderr 是 NUL：致命错误不进日志文件就彻底没人看见。
            tracing::error!(error = %format!("{error:#}"), "mrd-host 异常退出");
            eprintln!("Error: {error:#}");
            std::process::ExitCode::FAILURE
        }
    }
}

async fn main_inner(console: bool) -> Result<()> {
    let args = Args::parse();
    // 登录界面模式默认开 debug：这一段出问题（输入打不进去、抓帧失败）只能靠日志定位。
    let default_level = if args.secure_desktop { "debug" } else { "info" };
    init_logging(default_level, console);

    if args.list_monitors {
        return list_monitors();
    }

    if args.vdd.is_some() {
        #[cfg(windows)]
        return vdd_command(args.vdd.as_deref().unwrap_or_default());
        #[cfg(not(windows))]
        bail!("--vdd 只在 Windows 上可用");
    }

    if args.probe_drop.is_some() {
        #[cfg(windows)]
        return probe_drop(args.probe_drop.as_deref().unwrap_or_default());
        #[cfg(not(windows))]
        bail!("--probe-drop 只在 Windows 上可用");
    }

    if args.make_primary.is_some() {
        #[cfg(windows)]
        return make_primary(args.make_primary.as_deref().unwrap_or_default());
        #[cfg(not(windows))]
        bail!("--make-primary 只在 Windows 上可用");
    }

    if args.set_vdd.is_some() {
        #[cfg(windows)]
        return set_vdd(args.set_vdd.as_deref().unwrap_or_default(), args.force_reload);
        #[cfg(not(windows))]
        bail!("--set-vdd 只在 Windows 上可用");
    }

    let trust_mode = if args.trust_all {
        TrustMode::TrustAll
    } else {
        let pin = args.pin.unwrap_or_else(|| {
            let value = u32::from_be_bytes(mrd_proto::auth::random_bytes::<4>()) % 1_000_000;
            format!("{value:06}")
        });
        if pin.len() != 6 || !pin.chars().all(|c| c.is_ascii_digit()) {
            bail!("--pin 必须是 6 位数字");
        }
        TrustMode::Pin(pin)
    };

    // 配置文件（存在才读）→ 命令行覆盖
    let config_path = args.config.clone().or_else(Config::default_config_path);
    let file = match config_path.as_deref() {
        Some(path) => Config::read_config_file(path)?,
        None => mrd_host::config::FileConfig::default(),
    };
    let file_vdd = file.vdd.clone().unwrap_or_default();
    let cli_vdd_resolution = match args.vdd_resolution.as_deref() {
        Some(raw) => mrd_host::config::FileVdd {
            resolution: Some(raw.to_string()),
            ..Default::default()
        }
        .parse_resolution()?,
        None => None,
    };

    // 虚拟屏三态开关：命令行 > 配置文件 > 兼容旧的 --virtual-display / enabled
    let policy = match args.vdd_policy.as_deref() {
        Some(value) => mrd_host::config::VddPolicy::parse(value)?,
        None if args.virtual_display => mrd_host::config::VddPolicy::Always,
        None => file_vdd.parse_policy()?,
    };
    let vdd_enabled = policy != mrd_host::config::VddPolicy::Never;
    let vdd = vdd_enabled.then(|| mrd_host::config::VddConfig {
        policy,
        layout: match args.vdd_mode.as_deref() {
            Some(value) => {
                let probe = mrd_host::config::FileVdd {
                    mode: Some(value.to_string()),
                    ..Default::default()
                };
                probe.parse_layout().unwrap_or_default()
            }
            None => file_vdd.parse_layout().unwrap_or_default(),
        },
        resolution: cli_vdd_resolution.or_else(|| file_vdd.parse_resolution().ok().flatten()),
        refresh_hz: args
            .vdd_hz
            .or(file_vdd.refresh_hz)
            .filter(|hz| *hz > 0),
        scale_percent: args
            .vdd_scale
            .or(file_vdd.scale_percent)
            .filter(|percent| *percent > 0),
    });

    // 帧率：显式参数 > 配置文件 > 跟虚拟屏刷新率（没虚拟屏时 60）
    let explicit_fps = args.fps.or(file.fps).filter(|fps| *fps > 0);
    let fps_auto = explicit_fps.is_none();
    let fps = explicit_fps.unwrap_or_else(|| {
        vdd.as_ref()
            .map(|vdd| vdd.effective_hz(None))
            .unwrap_or(60)
    });
    let bitrate_bps = args
        .bitrate_mbps
        .or(file.bitrate_mbps)
        .unwrap_or(0)
        .saturating_mul(1_000_000);

    let file_capture = file.capture.clone().unwrap_or_default();
    let cursor_in_video = match args.capture_cursor.as_deref() {
        Some(value) => mrd_host::config::FileCapture {
            cursor: Some(value.to_string()),
        }
        .cursor_in_video()?,
        None => file_capture.cursor_in_video()?,
    };

    let identity_path = args
        .identity_path
        .or_else(|| Some(Config::default_identity_path()))
        .context("无法确定身份文件路径")?;

    let config = Config {
        control_port: args.control_port,
        video_port: args.video_port,
        file_port: args.file_port,
        audio_port: args.audio_port,
        host_name: args
            .host_name
            .or(file.host_name)
            .unwrap_or_else(Config::default_host_name),
        display_name: args.display_name,
        encrypt: args.encrypt,
        trust_mode,
        identity_path,
        fps,
        fps_auto,
        bitrate_bps,
        monitor_index: if vdd_enabled { 0 } else { args.monitor },
        test_pattern: args.test_pattern,
        vdd,
        cursor_in_video,
        secure_desktop: args.secure_desktop,
    };

    tracing::info!(
        control_port = config.control_port,
        video_port = config.video_port,
        file_port = config.file_port,
        audio_port = config.audio_port,
        host_name = %config.host_name,
        protocol_version = mrd_proto::PROTOCOL_VERSION,
        fps = config.fps,
        vdd = config.vdd.is_some(),
        secure_desktop = config.secure_desktop,
        "启动 mrd-host"
    );

    mrd_host::run(config).await
}
