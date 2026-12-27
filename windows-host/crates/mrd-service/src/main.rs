//! Mac Remote Desktop Windows 服务（登录前 / 锁屏阶段的安全桌面通道）入口。
//!
//! 三种运行方式：
//! - `--install`：把当前 exe 注册成 Windows 服务 `MRDService`（LocalSystem、自动启动）；
//! - `--uninstall`：停止并删除该服务；
//! - `--run`：前台调试（日志照常写文件，另外打印到控制台），按回车退出。
//!
//! 不带参数启动时按 SCM 服务方式运行（由服务控制管理器拉起，**不能直接双击**）。
//!
//! 服务只负责「登录前 / 锁屏」这一段：维护会话状态、通过命名管道对外汇报状态、
//! 在安全桌面上按固定间隔采帧（骨架）。用户登录且未锁屏时，视频推流仍由
//! 用户会话里的 `mrd-host`（WGC 采集）负责，两者不重叠。

#[cfg(windows)]
// 注入骨架已实现但还没有 IPC 命令触发（等 Input 命令设计好再接）。
#[allow(dead_code)]
mod desktop_input;
#[cfg(windows)]
mod helper;
#[cfg(windows)]
mod ipc;
#[cfg(windows)]
mod logon_desktop;
#[cfg(windows)]
mod session;

#[cfg(windows)]
use std::ffi::c_void;
#[cfg(windows)]
use std::fs::OpenOptions;
#[cfg(windows)]
use std::io::Write;
#[cfg(windows)]
use std::path::PathBuf;
#[cfg(windows)]
use std::sync::atomic::{AtomicBool, AtomicIsize, Ordering};
#[cfg(windows)]
use std::sync::{Arc, Mutex, OnceLock};
#[cfg(windows)]
use std::thread::JoinHandle;
#[cfg(windows)]
use std::time::Duration;

#[cfg(windows)]
use anyhow::{Context, Result, bail};
#[cfg(windows)]
use clap::Parser;
#[cfg(windows)]
use tracing_subscriber::EnvFilter;
#[cfg(windows)]
use tracing_subscriber::fmt::MakeWriter;
#[cfg(windows)]
use windows::Win32::Foundation::{
    CloseHandle, ERROR_FAILED_SERVICE_CONTROLLER_CONNECT, ERROR_SERVICE_EXISTS, HANDLE, NO_ERROR,
};
#[cfg(windows)]
use windows::Win32::System::RemoteDesktop::WTSSESSION_NOTIFICATION;
#[cfg(windows)]
use windows::Win32::System::Services::{
    ChangeServiceConfig2W, ControlService, CreateServiceW, DeleteService, OpenSCManagerW,
    OpenServiceW, RegisterServiceCtrlHandlerExW, SC_MANAGER_CONNECT, SC_MANAGER_CREATE_SERVICE,
    SERVICE_ACCEPT_SESSIONCHANGE, SERVICE_ACCEPT_SHUTDOWN, SERVICE_ACCEPT_STOP, SERVICE_ALL_ACCESS,
    SERVICE_AUTO_START, SERVICE_CONFIG_DESCRIPTION, SERVICE_CONTROL_INTERROGATE,
    SERVICE_CONTROL_SESSIONCHANGE, SERVICE_CONTROL_SHUTDOWN, SERVICE_CONTROL_STOP,
    SERVICE_DESCRIPTIONW, SERVICE_ERROR_NORMAL, SERVICE_QUERY_STATUS, SERVICE_RUNNING,
    SERVICE_START_PENDING, SERVICE_STATUS, SERVICE_STATUS_CURRENT_STATE, SERVICE_STATUS_HANDLE,
    SERVICE_STOP, SERVICE_STOP_PENDING, SERVICE_STOPPED, SERVICE_TABLE_ENTRYW,
    SERVICE_WIN32_OWN_PROCESS, SetServiceStatus, StartServiceCtrlDispatcherW,
};
#[cfg(windows)]
use windows::Win32::System::Threading::{CreateEventW, INFINITE, SetEvent, WaitForSingleObject};
#[cfg(windows)]
use windows::core::{PCWSTR, PWSTR, w};

#[cfg(windows)]
use crate::ipc::PipeServer;
#[cfg(windows)]
use crate::session::{SessionMonitor, SessionSnapshot};

/// 服务名（SCM 里唯一标识）。
#[cfg(windows)]
const SERVICE_NAME: &str = "MRDService";
/// 服务显示名。
#[cfg(windows)]
const SERVICE_DISPLAY_NAME: &str = "Mac Remote Desktop Service";
/// `DELETE` 标准访问权限（OpenService 删除服务时需要，windows crate 里没有单独常量）。
#[cfg(windows)]
const SERVICE_DELETE_ACCESS: u32 = 0x0001_0000;
/// 服务模式下的安全桌面采集间隔。
#[cfg(windows)]
const DEFAULT_FRAME_INTERVAL: Duration = Duration::from_millis(150);

/// 服务与各工作线程共享的状态。
#[cfg(windows)]
pub struct ServiceShared {
    /// 会话/锁屏状态，由 `session` 模块的窗口线程维护。
    pub session: Arc<Mutex<SessionSnapshot>>,
}

#[cfg(windows)]
impl ServiceShared {
    fn new() -> Self {
        Self {
            session: Arc::new(Mutex::new(SessionSnapshot::default())),
        }
    }
}

// ---------------------------------------------------------------------------
// 全局状态（SCM 回调是 extern "system" 裸函数，只能通过全局变量通信）
// ---------------------------------------------------------------------------

#[cfg(windows)]
static STATUS_HANDLE: AtomicIsize = AtomicIsize::new(0);
#[cfg(windows)]
static STOP_EVENT: AtomicIsize = AtomicIsize::new(0);
#[cfg(windows)]
static SHARED: OnceLock<Arc<ServiceShared>> = OnceLock::new();

/// 命令行参数。
#[cfg(windows)]
#[derive(Debug, Parser)]
#[command(
    name = "mrd-service",
    version,
    about = "Mac Remote Desktop 登录前/锁屏安全桌面服务"
)]
struct Args {
    /// 安装为 Windows 服务（需要管理员）
    #[arg(long)]
    install: bool,

    /// 停止并删除服务（需要管理员）
    #[arg(long)]
    uninstall: bool,

    /// 注册同目录下的 mrd_credprov.dll 为 Windows 凭据提供程序（需要管理员）
    #[arg(long)]
    install_credprov: bool,

    /// 注销 Hatch Windows 凭据提供程序（需要管理员）
    #[arg(long)]
    uninstall_credprov: bool,

    /// 探测 LogonUI 是否已加载 mrd_credprov.dll（需以 SYSTEM 运行或配合服务日志排查）
    #[arg(long)]
    test_credprov: bool,

    /// 前台调试运行（按回车退出）
    #[arg(long)]
    run: bool,

    /// 内部使用：在控制台会话里跑安全桌面采集（由服务用 winlogon token 拉起）
    #[arg(long, hide = true)]
    helper: bool,

    /// 安全桌面采集间隔（毫秒）
    #[arg(long, default_value_t = 150)]
    frame_interval_ms: u64,
}

// ---------------------------------------------------------------------------
// 入口
// ---------------------------------------------------------------------------

#[cfg(windows)]
fn main() -> Result<()> {
    let args = Args::parse();
    if args.install {
        return install_service();
    }
    if args.uninstall {
        return uninstall_service();
    }
    if args.install_credprov {
        return install_credprov();
    }
    if args.uninstall_credprov {
        return uninstall_credprov();
    }
    if args.test_credprov {
        return test_credprov();
    }
    if args.helper {
        return run_helper(Duration::from_millis(args.frame_interval_ms.max(16)));
    }
    if args.run {
        return run_foreground(Duration::from_millis(args.frame_interval_ms.max(16)));
    }
    run_dispatcher()
}

/// 非 Windows 平台只用于 `cargo check`，不提供任何实现。
#[cfg(not(windows))]
fn main() {
    println!("mrd-service 仅 Windows 可用（当前平台不是 Windows）");
}

// ---------------------------------------------------------------------------
// 安装 / 卸载
// ---------------------------------------------------------------------------

#[cfg(windows)]
fn install_service() -> Result<()> {
    let exe = std::env::current_exe().context("无法定位当前 exe")?;
    let exe = exe.canonicalize().unwrap_or(exe);
    // 路径可能带空格（Program Files），必须加引号。
    let binary = format!("\"{}\"", exe.display());
    let binary_wide: Vec<u16> = binary.encode_utf16().chain(std::iter::once(0)).collect();
    let binary_pcwstr = PCWSTR::from_raw(binary_wide.as_ptr());

    unsafe {
        let manager = OpenSCManagerW(None, None, SC_MANAGER_CREATE_SERVICE)
            .context("打开服务管理器失败（需要管理员权限）")?;

        let created = CreateServiceW(
            manager,
            w!("MRDService"),
            w!("Mac Remote Desktop Service"),
            SERVICE_ALL_ACCESS,
            SERVICE_WIN32_OWN_PROCESS,
            SERVICE_AUTO_START,
            SERVICE_ERROR_NORMAL,
            binary_pcwstr,
            PCWSTR::null(), // 不加入任何加载顺序组
            None,           // 不需要 tag id
            PCWSTR::null(), // 无依赖服务
            PCWSTR::null(), // LocalSystem
            PCWSTR::null(), // LocalSystem 无密码
        );

        let service = match created {
            Ok(service) => service,
            Err(error) => {
                let _ = windows::Win32::System::Services::CloseServiceHandle(manager);
                if win32_code(&error) == ERROR_SERVICE_EXISTS.0 {
                    bail!("服务 MRDService 已存在，先执行 --uninstall");
                }
                return Err(error).context("CreateServiceW 失败（需要管理员权限）");
            }
        };

        // 显示名之外再补一段描述（失败不影响安装）。
        let description: Vec<u16> = "Mac Remote Desktop 登录前/锁屏安全桌面服务\0"
            .encode_utf16()
            .collect();
        let description = SERVICE_DESCRIPTIONW {
            lpDescription: PWSTR(description.as_ptr() as *mut u16),
        };
        let _ = ChangeServiceConfig2W(
            service,
            SERVICE_CONFIG_DESCRIPTION,
            Some(&description as *const _ as *const c_void),
        );

        let _ = windows::Win32::System::Services::CloseServiceHandle(service);
        let _ = windows::Win32::System::Services::CloseServiceHandle(manager);
    }

    println!("已安装服务 {SERVICE_NAME} → {binary}");
    println!("  显示名: {SERVICE_DISPLAY_NAME}");
    println!("  账户:   LocalSystem（服务默认账户）");
    println!("  启动:   自动（SCM）");
    println!("  用 `sc start {SERVICE_NAME}` 启动，或 `mrd-service --run` 前台调试。");
    Ok(())
}

#[cfg(windows)]
fn uninstall_service() -> Result<()> {
    unsafe {
        let manager = OpenSCManagerW(None, None, SC_MANAGER_CONNECT)
            .context("打开服务管理器失败（需要管理员权限）")?;

        let service = OpenServiceW(
            manager,
            w!("MRDService"),
            SERVICE_DELETE_ACCESS | SERVICE_STOP | SERVICE_QUERY_STATUS,
        )
        .context("打开服务 MRDService 失败（可能尚未安装）")?;

        // 先尝试停止；已经停止或正在停止都不算错误。
        let mut status = SERVICE_STATUS::default();
        let _ = ControlService(service, SERVICE_CONTROL_STOP, &mut status);

        DeleteService(service).context("DeleteService 失败")?;
        let _ = windows::Win32::System::Services::CloseServiceHandle(service);
        let _ = windows::Win32::System::Services::CloseServiceHandle(manager);
    }

    println!("已停止并删除服务 {SERVICE_NAME}");
    Ok(())
}

#[cfg(windows)]
fn install_credprov() -> Result<()> {
    let exe = std::env::current_exe().context("无法定位当前 exe")?;
    let exe = exe.canonicalize().unwrap_or(exe);
    let raw_dll = exe.with_file_name("mrd_credprov.dll");
    let dll_text = raw_dll.display().to_string();
    let dll_plain = dll_text.strip_prefix(r"\\?\").unwrap_or(&dll_text);
    if !std::path::Path::new(dll_plain).exists() {
        bail!(
            "找不到同目录下的 mrd_credprov.dll：{dll_plain}\n请先编译 `cargo build --release -p mrd-credprov` 并把 mrd_credprov.dll 放到与 mrd-service.exe 同一目录（建议 C:\\Program Files\\Hatch\\ 或 C:\\ProgramData\\MacRemoteDesktop\\）"
        );
    }
    mrd_credprov::register_dll_at_path(dll_plain)
        .map_err(|e| anyhow::anyhow!("注册 mrd_credprov.dll 失败（需要管理员权限）：{e}"))?;
    println!(
        "已注册 Hatch 凭据提供程序：{}",
        mrd_credprov::protocol::CREDPROV_CLSID_STR
    );
    println!("  DLL 路径：{dll_plain}");
    println!("  生效方式：下次锁屏（Win+L）或重启进入登录界面时，LogonUI.exe 会自动加载");
    println!("  诊断日志：%ProgramData%\\MacRemoteDesktop\\credprov.log");
    Ok(())
}

#[cfg(windows)]
fn uninstall_credprov() -> Result<()> {
    mrd_credprov::unregister_from_registry()
        .map_err(|e| anyhow::anyhow!("注销 mrd_credprov.dll 失败（需要管理员权限）：{e}"))?;
    println!(
        "已注销 Hatch 凭据提供程序：{}",
        mrd_credprov::protocol::CREDPROV_CLSID_STR
    );
    Ok(())
}

#[cfg(windows)]
fn test_credprov() -> Result<()> {
    match mrd_credprov::send_pipe_request(&mrd_credprov::protocol::PipeRequest::Ping, 1_500) {
        Ok(resp) => {
            println!("凭据提供程序管道连通：{resp:?}");
            Ok(())
        }
        Err(msg) => bail!("{msg}"),
    }
}

// ---------------------------------------------------------------------------
// 服务方式运行（SCM）
// ---------------------------------------------------------------------------

#[cfg(windows)]
fn run_dispatcher() -> Result<()> {
    let mut name: Vec<u16> = "MRDService\0".encode_utf16().collect();
    let table = [
        SERVICE_TABLE_ENTRYW {
            lpServiceName: PWSTR(name.as_mut_ptr()),
            lpServiceProc: Some(service_main),
        },
        SERVICE_TABLE_ENTRYW {
            lpServiceName: PWSTR::null(),
            lpServiceProc: None,
        },
    ];

    // 这个调用会一直阻塞到服务停止。
    if let Err(error) = unsafe { StartServiceCtrlDispatcherW(table.as_ptr()) } {
        if win32_code(&error) == ERROR_FAILED_SERVICE_CONTROLLER_CONNECT.0 {
            bail!(
                "这是服务进程，必须由服务控制管理器启动：\n\
                 安装：mrd-service --install\n\
                 调试：mrd-service --run"
            );
        }
        return Err(error).context("StartServiceCtrlDispatcherW 失败");
    }
    Ok(())
}

/// SCM 调用的服务入口（运行在 SCM 创建的线程上）。
#[cfg(windows)]
unsafe extern "system" fn service_main(_argc: u32, _argv: *mut PWSTR) {
    if let Err(error) = run_service() {
        tracing::error!(%error, "MRDService 运行失败");
        report_status(SERVICE_STOPPED, 0, 0);
    }
}

#[cfg(windows)]
fn run_service() -> Result<()> {
    // 先注册控制处理器：这样后面任何初始化失败都能通过 SetServiceStatus 报告 STOPPED，
    // 而不是让 SCM 等到超时（1053）。
    let handle =
        unsafe { RegisterServiceCtrlHandlerExW(w!("MRDService"), Some(service_handler), None) }
            .context("RegisterServiceCtrlHandlerExW 失败")?;
    STATUS_HANDLE.store(handle.0 as isize, Ordering::SeqCst);
    report_status(SERVICE_START_PENDING, 0, 10_000);

    init_logging(false)?;
    tracing::info!(
        service = SERVICE_NAME,
        version = env!("CARGO_PKG_VERSION"),
        "MRDService 启动（session 0 / LocalSystem）"
    );

    // 手动重置事件：handler 收到 STOP/SHUTDOWN 时 SetEvent，主线程在此等待。
    let stop_event = unsafe { CreateEventW(None, true, false, PCWSTR::null()) }
        .context("CreateEventW(停止事件) 失败")?;
    STOP_EVENT.store(stop_event.0 as isize, Ordering::SeqCst);

    let shared = Arc::new(ServiceShared::new());
    let _ = SHARED.set(shared.clone());

    let mut workers = Workers::start(shared, DEFAULT_FRAME_INTERVAL)?;
    // 控制台会话里的 SYSTEM helper（登录前/锁屏阶段由它采安全桌面）。
    std::thread::Builder::new()
        .name("mrd-helper-supervisor".into())
        .spawn(|| helper::supervise(Duration::from_secs(5)))
        .ok();

    report_status(
        SERVICE_RUNNING,
        SERVICE_ACCEPT_STOP | SERVICE_ACCEPT_SESSIONCHANGE | SERVICE_ACCEPT_SHUTDOWN,
        0,
    );
    tracing::info!("MRDService 已进入 SERVICE_RUNNING");

    unsafe {
        let _ = WaitForSingleObject(stop_event, INFINITE);
    }

    report_status(SERVICE_STOP_PENDING, 0, 10_000);
    workers.shutdown();
    unsafe {
        let _ = CloseHandle(stop_event);
    }
    STOP_EVENT.store(0, Ordering::SeqCst);
    // 必须先上报 STOPPED 再清句柄：report_status 看到句柄为 0 会直接返回，
    // SCM 就一直停在 STOP_PENDING，Stop-Service 永远等不到结束。
    report_status(SERVICE_STOPPED, 0, 0);
    STATUS_HANDLE.store(0, Ordering::SeqCst);
    tracing::info!("MRDService 已停止");
    Ok(())
}

/// 服务控制处理器：只做「置标志 + 叫醒主线程」这类轻量工作。
#[cfg(windows)]
unsafe extern "system" fn service_handler(
    control: u32,
    event_type: u32,
    event_data: *mut c_void,
    _context: *mut c_void,
) -> u32 {
    match control {
        SERVICE_CONTROL_STOP | SERVICE_CONTROL_SHUTDOWN => {
            tracing::info!(control, "收到停止/关机请求");
            let raw = STOP_EVENT.load(Ordering::SeqCst);
            if raw != 0 {
                let _ = unsafe { SetEvent(HANDLE(raw as *mut c_void)) };
            }
            NO_ERROR.0
        }
        SERVICE_CONTROL_INTERROGATE => {
            report_status(
                SERVICE_RUNNING,
                SERVICE_ACCEPT_STOP | SERVICE_ACCEPT_SESSIONCHANGE,
                0,
            );
            NO_ERROR.0
        }
        SERVICE_CONTROL_SESSIONCHANGE => {
            // WTS 通知窗口是主要来源；这里作为兜底，把 SCM 转来的事件也喂给状态机，
            // 两者都是幂等的（LOGON/LOCK/UNLOCK 重复到达不会出错）。
            if !event_data.is_null() {
                let notification = unsafe { &*(event_data as *const WTSSESSION_NOTIFICATION) };
                session::apply_session_event(event_type, notification.dwSessionId);
                tracing::debug!(
                    event_type,
                    session_id = notification.dwSessionId,
                    "SCM 会话变更通知"
                );
            }
            NO_ERROR.0
        }
        _ => NO_ERROR.0,
    }
}

#[cfg(windows)]
fn report_status(state: SERVICE_STATUS_CURRENT_STATE, controls: u32, wait_hint: u32) {
    let raw = STATUS_HANDLE.load(Ordering::SeqCst);
    if raw == 0 {
        return;
    }
    let status = SERVICE_STATUS {
        dwServiceType: SERVICE_WIN32_OWN_PROCESS,
        dwCurrentState: state,
        dwControlsAccepted: controls,
        dwWin32ExitCode: 0,
        dwServiceSpecificExitCode: 0,
        dwCheckPoint: 0,
        dwWaitHint: wait_hint,
    };
    let _ = unsafe {
        SetServiceStatus(
            SERVICE_STATUS_HANDLE(raw as *mut c_void),
            &status as *const SERVICE_STATUS,
        )
    };
}

// ---------------------------------------------------------------------------
// 工作线程（会话监视 + 命名管道 + 安全桌面采集骨架）
// ---------------------------------------------------------------------------

#[cfg(windows)]
struct Workers {
    monitor: SessionMonitor,
    pipe: PipeServer,
    capture_stop: Arc<AtomicBool>,
    capture: Option<JoinHandle<()>>,
}

#[cfg(windows)]
impl Workers {
    fn start(shared: Arc<ServiceShared>, interval: Duration) -> Result<Self> {
        // 0) 窗口站必须在创建任何窗口 / 调用 USER32 之前切换：
        //    进程一旦连接上默认的 Service-0x0-...$ 窗口站，SetProcessWindowStation 就再也改不了。
        //    失败（例如不是 SYSTEM）只降级：IPC 和会话监视继续可用，安全桌面采集会报错。
        if let Err(error) = logon_desktop::attach_to_winlogon_station() {
            tracing::warn!(%error, "无法切到 WinSta0，安全桌面采集/注入将不可用");
        }
        // 1) 会话通知：隐藏消息窗口 + WTSRegisterSessionNotificationEx(NOTIFY_FOR_ALL_SESSIONS)
        let monitor = SessionMonitor::start(shared.session.clone())?;
        // 2) 命名管道 IPC：给本地 CLI / 主控端查询状态
        let pipe = PipeServer::start(shared.clone())?;
        // 3) 安全桌面采集：**只能由控制台会话里的 helper 做**。
        //    服务在 session 0，窗口站不同，OpenInputDesktop 看到的不是控制台登录界面。
        let _ = interval;
        let capture: Option<JoinHandle<()>> = None;
        let capture_stop = Arc::new(AtomicBool::new(false));

        Ok(Self {
            monitor,
            pipe,
            capture_stop,
            capture,
        })
    }

    fn shutdown(&mut self) {
        self.capture_stop.store(true, Ordering::SeqCst);
        if let Some(handle) = self.capture.take() {
            // 采集线程最多睡一个 interval（150ms），join 很快。
            let _ = handle.join();
        }
        self.monitor.stop();
        self.pipe.shutdown();
    }
}

#[cfg(windows)]
impl Drop for Workers {
    fn drop(&mut self) {
        // 出错提前返回时也不会漏掉线程清理；各 stop/shutdown 都是幂等的。
        self.shutdown();
    }
}

/// 前台调试：和真实服务共用同一套工作线程，只是退出条件换成「按回车」。
#[cfg(windows)]
fn run_foreground(interval: Duration) -> Result<()> {
    init_logging(true)?;
    tracing::info!("mrd-service 前台调试模式");
    println!("日志文件：{}", log_path().display());

    let shared = Arc::new(ServiceShared::new());
    let mut workers = Workers::start(shared, interval)?;
    std::thread::Builder::new()
        .name("mrd-helper-supervisor".into())
        .spawn(|| helper::supervise(Duration::from_secs(5)))
        .ok();

    println!("mrd-service 正在前台运行，按回车退出…");
    let mut line = String::new();
    let _ = std::io::stdin().read_line(&mut line);

    workers.shutdown();
    println!("已退出。");
    Ok(())
}

// ---------------------------------------------------------------------------
// 日志
// ---------------------------------------------------------------------------

/// helper：跑在控制台会话（SYSTEM），抓安全桌面并在锁屏时落一张 PNG 供验证。
#[cfg(windows)]
fn run_helper(frame_interval: Duration) -> Result<()> {
    init_logging(true)?;
    let session = helper::require_interactive_session()?;
    tracing::info!(
        session,
        pid = std::process::id(),
        interval_ms = frame_interval.as_millis() as u64,
        "helper 启动（控制台会话）"
    );
    // 不声明 DPI 感知的话，GDI 拿到的是被系统虚拟化的分辨率（4K 会变成 1920x1080）。
    unsafe {
        use windows::Win32::UI::HiDpi::{
            DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, SetProcessDpiAwarenessContext,
        };
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    }
    logon_desktop::attach_to_winlogon_station()?;
    let mut capturer = logon_desktop::SecureDesktopCapturer::new()?;

    let dump_dir = std::env::var_os("ProgramData")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(r"C:\ProgramData"))
        .join("MacRemoteDesktop");
    let _ = std::fs::create_dir_all(&dump_dir);

    let mut last_dump = std::time::Instant::now() - Duration::from_secs(30);
    let mut last_error: Option<std::time::Instant> = None;
    let mut last_state = String::new();
    let mut dump_index = 0u32;
    let mut last_summary = std::time::Instant::now();
    let mut frames = 0u64;
    loop {
        // 只在安全桌面阶段工作（登录界面/锁屏/屏保），普通桌面交给 mrd-host。
        match capturer.input_desktop_name() {
            Ok(name) if name == "Winlogon" || name == "Screen-saver" => {}
            Ok(name) => {
                // 输入桌面判定为 Default 时，仍直接按名字抓 Winlogon：
                // 验证"锁屏时 BitBlt 到底有没有像素"（这是方案 B 的单点否决项）。
                if last_dump.elapsed() >= Duration::from_secs(2) {
                    last_dump = std::time::Instant::now();
                    match capturer.capture_named("Winlogon") {
                        Ok(frame) => {
                            tracing::info!(
                                input = %name,
                                mean = frame.mean_luma,
                                nonuniform = frame.nonuniform,
                                png_bytes = frame.png.len(),
                                "直采 Winlogon 桌面"
                            );
                            if frame.nonuniform {
                                let path = dump_dir.join("winlogon-probe.png");
                                let _ = std::fs::write(&path, &frame.png);
                                tracing::info!(path = %path.display(), "Winlogon 有画面，已落盘");
                            }
                        }
                        Err(error) => {
                            tracing::warn!(%error, "直采 Winlogon 失败");
                        }
                    }
                }
                if name != last_state || last_summary.elapsed() >= Duration::from_secs(5) {
                    let winlogon = logon_desktop::SecureDesktopCapturer::probe_named_winlogon();
                    tracing::info!(
                        desktop = %name,
                        winlogon_probe = ?winlogon.map(|n| n).map_err(|e| e.to_string()),
                        "当前不是安全桌面，helper 待机"
                    );
                    last_state = name;
                    last_summary = std::time::Instant::now();
                }
                std::thread::sleep(Duration::from_millis(300));
                continue;
            }
            Err(error) => {
                let should_log = last_error
                    .map(|last| last.elapsed() >= Duration::from_secs(10))
                    .unwrap_or(true);
                if should_log {
                    tracing::warn!(%error, "探测输入桌面失败");
                    last_error = Some(std::time::Instant::now());
                }
                std::thread::sleep(Duration::from_millis(500));
                continue;
            }
        }
        match capturer.capture() {
            Ok(frame) => {
                frames += 1;
                // 只在桌面/安全状态变化或每 5 秒汇总一次，避免日志刷屏。
                let state = format!("{}/{}", frame.desktop, frame.secure);
                if state != last_state || last_summary.elapsed() >= Duration::from_secs(5) {
                    tracing::info!(
                        desktop = %frame.desktop,
                        secure = frame.secure,
                        width = frame.width,
                        height = frame.height,
                        png_bytes = frame.png.len(),
                        frames,
                        "helper 抓帧"
                    );
                    last_state = state;
                    last_summary = std::time::Instant::now();
                    frames = 0;
                }
                if frame.secure && last_dump.elapsed() >= Duration::from_secs(30) {
                    // 连续落盘多张，用于判断"只有第一帧黑"还是"一直黑"。
                    let path = dump_dir.join("secure-desktop.png");
                    let brightness = mean_brightness(&frame.png);
                    match std::fs::write(&path, &frame.png) {
                        Ok(()) => tracing::info!(
                            path = %path.display(),
                            mean = brightness,
                            "已落盘安全桌面截图"
                        ),
                        Err(error) => tracing::warn!(%error, "写安全桌面截图失败"),
                    }
                    last_dump = std::time::Instant::now();
                }
            }
            Err(error) => {
                let should_log = last_error
                    .map(|last| last.elapsed() >= Duration::from_secs(10))
                    .unwrap_or(true);
                if should_log {
                    tracing::warn!(%error, "helper 抓帧失败");
                    last_error = Some(std::time::Instant::now());
                }
            }
        }
        std::thread::sleep(frame_interval);
    }
}

/// 粗略判断截图是不是全黑（PNG 解回 RGBA 太贵，这里只做编码后字节熵的近似：
/// 直接用 png 解码第一行像素不划算，所以改成统计 PNG 字节里非零字节比例）。
#[cfg(windows)]
fn mean_brightness(png: &[u8]) -> f32 {
    if png.is_empty() {
        return 0.0;
    }
    let nonzero = png.iter().filter(|byte| **byte != 0).count();
    nonzero as f32 / png.len() as f32
}

#[cfg(windows)]
fn log_path() -> PathBuf {
    if let Some(path) = std::env::var_os("MRD_SERVICE_LOG") {
        return PathBuf::from(path);
    }
    let base = std::env::var_os("ProgramData")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(r"C:\ProgramData"));
    base.join("MacRemoteDesktop").join("mrd-service.log")
}

/// 把 `tracing` 写进日志文件。服务模式没有控制台，文件是唯一出口。
#[cfg(windows)]
#[derive(Clone)]
struct LogFile(Arc<Mutex<std::fs::File>>);

#[cfg(windows)]
impl Write for LogFile {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.0.lock().unwrap().write(buf)
    }

    fn flush(&mut self) -> std::io::Result<()> {
        self.0.lock().unwrap().flush()
    }
}

#[cfg(windows)]
impl<'a> MakeWriter<'a> for LogFile {
    type Writer = LogFile;

    fn make_writer(&'a self) -> Self::Writer {
        self.clone()
    }
}

/// 前台模式：同时写文件 + stderr。
#[cfg(windows)]
#[derive(Clone)]
struct LogFileStderr(LogFile);

#[cfg(windows)]
impl Write for LogFileStderr {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        let _ = std::io::stderr().write_all(buf);
        self.0.write(buf)
    }

    fn flush(&mut self) -> std::io::Result<()> {
        let _ = std::io::stderr().flush();
        self.0.flush()
    }
}

#[cfg(windows)]
impl<'a> MakeWriter<'a> for LogFileStderr {
    type Writer = LogFileStderr;

    fn make_writer(&'a self) -> Self::Writer {
        self.clone()
    }
}

#[cfg(windows)]
fn init_logging(foreground: bool) -> Result<()> {
    let path = log_path();
    if let Some(parent) = path.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    let file = OpenOptions::new()
        .create(true)
        .append(true)
        .open(&path)
        .with_context(|| format!("打开日志文件 {} 失败", path.display()))?;
    let writer = LogFile(Arc::new(Mutex::new(file)));

    let filter = EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("info"));
    if foreground {
        tracing_subscriber::fmt()
            .with_env_filter(filter)
            .with_ansi(false)
            .with_writer(LogFileStderr(writer))
            .init();
    } else {
        tracing_subscriber::fmt()
            .with_env_filter(filter)
            .with_ansi(false)
            .with_writer(writer)
            .init();
    }
    tracing::info!(log = %path.display(), foreground, "日志已初始化");
    Ok(())
}

// ---------------------------------------------------------------------------
// 小工具
// ---------------------------------------------------------------------------

/// 从 `windows::core::Error` 里取回 Win32 错误码（HRESULT_FROM_WIN32 的低 16 位）。
#[cfg(windows)]
fn win32_code(error: &windows::core::Error) -> u32 {
    (error.code().0 as u32) & 0xFFFF
}
