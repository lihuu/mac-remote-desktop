//! 命名管道 IPC：`\\.\pipe\mrd-service`。
//!
//! 协议是 **行分隔的 JSON**（每条消息一行，`\n` 结尾），方便用 `nc` / PowerShell 手测：
//!
//! ```text
//! 请求: {"cmd":"Status"}
//! 应答: {"ok":true,"status":{"loggedOn":false,"locked":false,...}}
//!
//! 请求: {"cmd":"SetVirtualDisplay","enabled":true}
//! 应答: {"ok":true,"detail":"已启用 ROOT\\DISPLAY\\0000", ...}
//! ```
//!
//! 管道 ACL 只允许 SYSTEM、Administrators、交互式用户（IU）连接；并且拒绝远程客户端。
//! 服务本身是 LocalSystem，主控端（用户会话里的 mrd-host / CLI）用当前用户身份即可连。

use std::ffi::c_void;
use std::mem::size_of;
use std::ptr;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread::{self, JoinHandle};
use std::time::Duration;

use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use tracing::{debug, error, info, warn};
use windows::Win32::Devices::DeviceAndDriverInstallation::{
    CONFIGFLAG_DISABLED, DIGCF_PRESENT, GUID_DEVCLASS_DISPLAY, SETUP_DI_GET_CLASS_DEVS_FLAGS,
    SP_DEVINFO_DATA, SPDRP_CONFIGFLAGS, SetupDiDestroyDeviceInfoList, SetupDiEnumDeviceInfo,
    SetupDiGetClassDevsW, SetupDiGetDeviceInstanceIdW, SetupDiGetDeviceRegistryPropertyW,
};
use windows::Win32::Foundation::{
    CloseHandle, ERROR_BROKEN_PIPE, ERROR_PIPE_CONNECTED, GetLastError, HANDLE, HLOCAL, LocalFree,
};
use windows::Win32::Security::Authorization::{
    ConvertStringSecurityDescriptorToSecurityDescriptorW, SDDL_REVISION_1,
};
use windows::Win32::Security::{PSECURITY_DESCRIPTOR, SECURITY_ATTRIBUTES};
use windows::Win32::Storage::FileSystem::{PIPE_ACCESS_DUPLEX, ReadFile, WriteFile};
use windows::Win32::System::Pipes::{
    ConnectNamedPipe, CreateNamedPipeW, DisconnectNamedPipe, GetNamedPipeClientProcessId,
    PIPE_READMODE_MESSAGE, PIPE_REJECT_REMOTE_CLIENTS, PIPE_TYPE_MESSAGE, PIPE_UNLIMITED_INSTANCES,
    PIPE_WAIT,
};
use windows::core::{BOOL, PCWSTR, w};

use crate::ServiceShared;
use crate::session::SessionSnapshot;

/// 管道名（固定，客户端写死同一个）。
pub const PIPE_NAME: &str = r"\\.\pipe\mrd-service";

/// 单次读缓冲；行协议消息都远小于它。
const READ_BUFFER: usize = 8 * 1024;

// ---------------------------------------------------------------------------
// 请求 / 应答
// ---------------------------------------------------------------------------

#[derive(Debug, Deserialize)]
#[serde(tag = "cmd")]
enum Request {
    /// 查询会话 / 锁屏 / 虚拟屏状态。
    Status,
    /// 启用或禁用 VDD 虚拟屏。
    SetVirtualDisplay { enabled: bool },
    /// 探活 `LogonUI` 里的 Hatch 凭据提供程序管道。
    PingCredProv,
    /// 通过 SYSTEM 服务中转登录/解锁凭据给 `\\.\pipe\hatch-credprov`（供锁屏态用户会话 host 使用）。
    Logon {
        user: String,
        password: String,
        #[serde(default)]
        domain: Option<String>,
    },
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct StatusPayload {
    /// 是否已有用户登录。
    logged_on: bool,
    /// 当前是否锁屏。
    locked: bool,
    /// 最近一次 WTS 事件所属会话。
    session_id: u32,
    /// 当前控制台会话（0xFFFFFFFF = 无）。
    console_session_id: u32,
    /// 虚拟屏设备当前是否在位（启用且被系统识别）。
    virtual_display: bool,
    /// 是否处于「未登录 / 已锁屏」，即服务应该接管画面的阶段。
    secure_desktop_expected: bool,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct Response {
    ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    status: Option<StatusPayload>,
    #[serde(skip_serializing_if = "Option::is_none")]
    detail: Option<String>,
}

impl Response {
    fn ok_status(status: StatusPayload) -> Self {
        Self {
            ok: true,
            error: None,
            status: Some(status),
            detail: None,
        }
    }

    fn error(message: impl Into<String>) -> Self {
        Self {
            ok: false,
            error: Some(message.into()),
            status: None,
            detail: None,
        }
    }
}

// ---------------------------------------------------------------------------
// 服务器
// ---------------------------------------------------------------------------

pub struct PipeServer {
    stop: Arc<AtomicBool>,
    thread: Option<JoinHandle<()>>,
}

impl PipeServer {
    pub fn start(shared: Arc<ServiceShared>) -> Result<Self> {
        let stop = Arc::new(AtomicBool::new(false));
        let thread_stop = stop.clone();
        let thread = thread::Builder::new()
            .name("mrd-ipc-server".to_string())
            .spawn(move || {
                info!(pipe = PIPE_NAME, "命名管道服务已启动");
                while !thread_stop.load(Ordering::SeqCst) {
                    let handle = match create_pipe_instance() {
                        Ok(handle) => handle,
                        Err(error) => {
                            // 管道被别的进程占着之类的问题，退避后重试，不能把服务拖死。
                            error!(%error, "创建管道实例失败");
                            thread::sleep(Duration::from_millis(500));
                            continue;
                        }
                    };

                    // ConnectNamedPipe 会阻塞到有客户端连接。ERROR_PIPE_CONNECTED 表示
                    // 客户端在 CreateNamedPipe 之后、ConnectNamedPipe 之前就连上了，视为成功。
                    let connected = match unsafe { ConnectNamedPipe(handle, None) } {
                        Ok(()) => true,
                        Err(error) if win32_code(&error) == ERROR_PIPE_CONNECTED.0 => true,
                        Err(error) => {
                            warn!(%error, "ConnectNamedPipe 失败");
                            false
                        }
                    };

                    if thread_stop.load(Ordering::SeqCst) {
                        unsafe {
                            let _ = DisconnectNamedPipe(handle);
                            let _ = CloseHandle(handle);
                        }
                        break;
                    }

                    if connected {
                        // 每个客户端一个线程；HANDLE 不是 Send，线程内用原始地址重建。
                        let raw = handle.0 as usize;
                        let shared = shared.clone();
                        let spawned = thread::Builder::new()
                            .name("mrd-ipc-client".to_string())
                            .spawn(move || handle_client(HANDLE(raw as *mut c_void), shared));
                        if let Err(error) = spawned {
                            error!(%error, "创建 IPC 客户端线程失败");
                            unsafe {
                                let _ = CloseHandle(handle);
                            }
                        }
                    } else {
                        unsafe {
                            let _ = CloseHandle(handle);
                        }
                        thread::sleep(Duration::from_millis(100));
                    }
                }
                info!("命名管道服务已停止");
            })
            .context("创建管道服务线程失败")?;

        Ok(Self {
            stop,
            thread: Some(thread),
        })
    }

    /// 唤醒阻塞在 `ConnectNamedPipe` 上的服务线程并 join。
    pub fn shutdown(&mut self) {
        if self.stop.swap(true, Ordering::SeqCst) {
            return;
        }
        // 自己连一次自己的管道：ConnectNamedPipe 返回后线程会看到 stop 标志退出。
        match std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .open(PIPE_NAME)
        {
            Ok(_) => debug!("已发送管道唤醒连接"),
            Err(error) => debug!(%error, "管道唤醒连接失败（可能已在退出）"),
        }
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

impl Drop for PipeServer {
    fn drop(&mut self) {
        self.shutdown();
    }
}

// ---------------------------------------------------------------------------
// 管道实例 / ACL
// ---------------------------------------------------------------------------

/// `ConvertStringSecurityDescriptorToSecurityDescriptorW` 申请的内存需要 LocalFree。
struct SecurityDescriptor(PSECURITY_DESCRIPTOR);

impl SecurityDescriptor {
    fn new() -> Result<Self> {
        // D:P  = DACL + protected（不继承父目录 ACE）
        // SY  = LocalSystem，BA = Builtin Administrators，IU = 任何交互式登录用户
        let sddl = w!("D:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;GA;;;IU)");
        let mut descriptor = PSECURITY_DESCRIPTOR(ptr::null_mut());
        unsafe {
            ConvertStringSecurityDescriptorToSecurityDescriptorW(
                sddl,
                SDDL_REVISION_1,
                &mut descriptor,
                None,
            )
        }
        .context("构造管道 DACL 失败（D:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;GA;;;IU)）")?;
        Ok(Self(descriptor))
    }
}

impl Drop for SecurityDescriptor {
    fn drop(&mut self) {
        if !self.0.0.is_null() {
            unsafe {
                let _ = LocalFree(Some(HLOCAL(self.0.0)));
            }
        }
    }
}

fn create_pipe_instance() -> Result<HANDLE> {
    let descriptor = SecurityDescriptor::new()?;
    let attributes = SECURITY_ATTRIBUTES {
        nLength: size_of::<SECURITY_ATTRIBUTES>() as u32,
        lpSecurityDescriptor: descriptor.0.0,
        bInheritHandle: BOOL(0),
    };

    let handle = unsafe {
        CreateNamedPipeW(
            w!(r"\\.\pipe\mrd-service"),
            PIPE_ACCESS_DUPLEX,
            PIPE_TYPE_MESSAGE | PIPE_READMODE_MESSAGE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
            PIPE_UNLIMITED_INSTANCES,
            // 出/入缓冲各 64KB：Status 应答只有几百字节，PNG 不走这条管道。
            64 * 1024,
            64 * 1024,
            0,
            Some(&attributes),
        )
    };
    if handle.is_invalid() {
        bail!("CreateNamedPipeW 失败：{:?}", unsafe { GetLastError() });
    }
    Ok(handle)
}

// ---------------------------------------------------------------------------
// 客户端处理
// ---------------------------------------------------------------------------

fn handle_client(handle: HANDLE, shared: Arc<ServiceShared>) {
    let mut pid = 0u32;
    let _ = unsafe { GetNamedPipeClientProcessId(handle, &mut pid) };
    info!(pid, "IPC 客户端已连接");

    let mut pending: Vec<u8> = Vec::new();
    loop {
        let mut buffer = [0u8; READ_BUFFER];
        let mut read = 0u32;
        match unsafe { ReadFile(handle, Some(&mut buffer[..]), Some(&mut read), None) } {
            Ok(()) => {
                if read == 0 {
                    break;
                }
                pending.extend_from_slice(&buffer[..read as usize]);
                while let Some(position) = pending.iter().position(|byte| *byte == b'\n') {
                    let mut line: Vec<u8> = pending.drain(..=position).collect();
                    line.pop(); // 去掉换行
                    if line.iter().all(|byte| byte.is_ascii_whitespace()) {
                        continue;
                    }
                    let response = handle_request(&line, &shared);
                    if !write_line(handle, &response) {
                        break;
                    }
                }
            }
            Err(error) if win32_code(&error) == ERROR_BROKEN_PIPE.0 => break,
            Err(error) => {
                // 客户端断开 / 消息比缓冲大（正常协议不会发生）。
                warn!(%error, "读取管道失败（客户端可能已断开）");
                break;
            }
        }
    }

    unsafe {
        let _ = DisconnectNamedPipe(handle);
        let _ = CloseHandle(handle);
    }
    info!(pid, "IPC 客户端已断开");
}

fn handle_request(line: &[u8], shared: &Arc<ServiceShared>) -> Response {
    let request: Request = match serde_json::from_slice(line) {
        Ok(request) => request,
        Err(error) => return Response::error(format!("JSON 解析失败：{error}")),
    };

    match request {
        Request::Status => Response::ok_status(status_payload(shared)),
        Request::SetVirtualDisplay { enabled } => match set_virtual_display(enabled) {
            Ok(detail) => {
                let mut response = Response::ok_status(status_payload(shared));
                response.detail = Some(detail);
                response
            }
            Err(error) => Response::error(format!("{error:#}")),
        },
        Request::PingCredProv => match mrd_credprov::send_pipe_request(
            &mrd_credprov::protocol::PipeRequest::Ping,
            1_000,
        ) {
            Ok(resp) if resp.ok => {
                let mut r = Response::ok_status(status_payload(shared));
                r.detail = resp.detail.or_else(|| Some("hatch-credprov ready".into()));
                r
            }
            Ok(resp) => Response::error(resp.error.unwrap_or_else(|| "PingCredProv 失败".into())),
            Err(message) => Response::error(message),
        },
        Request::Logon {
            user,
            password,
            domain,
        } => {
            let status = status_payload(shared);
            let req = mrd_credprov::protocol::PipeRequest::Logon {
                user,
                password,
                domain,
            };
            match mrd_credprov::send_pipe_request(&req, 3_000) {
                Ok(resp) if resp.ok => {
                    let mut r = Response::ok_status(status);
                    r.detail = resp.detail.or_else(|| Some("登录/解锁成功".into()));
                    r
                }
                Ok(resp) => Response::error(
                    resp.error
                        .unwrap_or_else(|| "Windows 凭据提供程序拒绝登录".into()),
                ),
                Err(message) => Response::error(message),
            }
        }
    }
}

fn write_line(handle: HANDLE, response: &Response) -> bool {
    let mut payload = match serde_json::to_vec(response) {
        Ok(payload) => payload,
        Err(error) => {
            error!(%error, "序列化应答失败");
            return false;
        }
    };
    payload.push(b'\n');

    let mut written = 0u32;
    match unsafe { WriteFile(handle, Some(&payload[..]), Some(&mut written), None) } {
        Ok(()) => true,
        Err(error) => {
            warn!(%error, "写管道失败");
            false
        }
    }
}

fn status_payload(shared: &Arc<ServiceShared>) -> StatusPayload {
    let snapshot = shared
        .session
        .lock()
        .map(|guard| guard.clone())
        .unwrap_or_else(|poisoned| poisoned.into_inner().clone());
    StatusPayload {
        logged_on: snapshot.logged_on,
        locked: snapshot.locked,
        session_id: snapshot.active_session_id,
        console_session_id: snapshot.console_session_id,
        // 设备存在且没有被 CONFIGFLAG_DISABLED 标记才算"有虚拟屏"。
        virtual_display: find_virtual_display()
            .map(|info| !info.disabled)
            .unwrap_or(false),
        secure_desktop_expected: snapshot.is_secure_desktop_active(),
    }
}

/// `SessionSnapshot` 在别处只用于内部日志，这里补一个显式转换点，方便以后扩展字段。
#[allow(dead_code)]
fn snapshot_json(snapshot: &SessionSnapshot) -> StatusPayload {
    StatusPayload {
        logged_on: snapshot.logged_on,
        locked: snapshot.locked,
        session_id: snapshot.active_session_id,
        console_session_id: snapshot.console_session_id,
        virtual_display: false,
        secure_desktop_expected: snapshot.is_secure_desktop_active(),
    }
}

// ---------------------------------------------------------------------------
// 虚拟屏开关（pnputil）
// ---------------------------------------------------------------------------
//
// 为什么不用 `mrd-host::display` 里的逻辑：
// 1. mrd-service 跑在 session 0，`ChangeDisplaySettingsEx` 等 API 只对**调用进程所在会话**
//    的显示拓扑生效，服务改不到用户会话的桌面布局；
// 2. 引入 mrd-host 会把 WGC / Media Foundation 一整套依赖拖进服务二进制，而服务在
//    session 0 根本没有可采集的交互桌面；
// 3. 启/禁用 VDD 是机器级操作（SetupAPI + pnputil），与具体会话无关，正适合服务做。
//
// 因此这里直接 `pnputil /enable-device|/disable-device`，与 mrd-host 的 `--vdd on|off`
// 走的是同一条底层路径（`MrdHost` 里也是 `run_pnputil`）。

/// VDD 设备信息。
struct VirtualDisplayInfo {
    /// 设备实例 ID，例如 `ROOT\DISPLAY\0000`。
    instance: String,
    /// 是否被设备管理器禁用（`CONFIGFLAG_DISABLED`）。
    disabled: bool,
}

/// 找到 VDD 适配器实例 ID（`ROOT\DISPLAY\NNNN`）并读取启/停用状态。
///
/// 与 mrd-host 的 `virtual_adapter_instance()` 保持同一判定：取根枚举实例
/// `ROOT\DISPLAY\*`。先查在位设备；查不到再不带 `DIGCF_PRESENT` 查一次，
/// 这样被 `/disable-device` 禁用（未启动）的 VDD 也能被找到并重新启用。
/// TODO：更严格地按 HardwareID（`ROOT\MTTVDD`）过滤，避免把其它 indirect display
/// 驱动误认成 VDD。
fn find_virtual_display() -> Result<VirtualDisplayInfo> {
    for flags in [DIGCF_PRESENT, SETUP_DI_GET_CLASS_DEVS_FLAGS(0)] {
        if let Some(info) = find_virtual_display_with(flags)? {
            return Ok(info);
        }
    }
    bail!("没有找到 VDD 虚拟屏设备（ROOT\\DISPLAY\\*），请先安装 Virtual-Display-Driver")
}

fn find_virtual_display_with(
    flags: SETUP_DI_GET_CLASS_DEVS_FLAGS,
) -> Result<Option<VirtualDisplayInfo>> {
    unsafe {
        let devices =
            SetupDiGetClassDevsW(Some(&GUID_DEVCLASS_DISPLAY), PCWSTR::null(), None, flags)
                .context("枚举显示设备失败")?;

        let mut found = None;
        let mut index = 0u32;
        loop {
            let mut info = SP_DEVINFO_DATA {
                cbSize: size_of::<SP_DEVINFO_DATA>() as u32,
                ..Default::default()
            };
            if SetupDiEnumDeviceInfo(devices, index, &mut info).is_err() {
                break;
            }
            index += 1;

            let mut buffer = [0u16; 512];
            let mut required = 0u32;
            if SetupDiGetDeviceInstanceIdW(devices, &info, Some(&mut buffer), Some(&mut required))
                .is_err()
            {
                continue;
            }
            let instance = wide_to_string(&buffer);
            if !instance.to_ascii_uppercase().starts_with(r"ROOT\DISPLAY\") {
                continue;
            }

            // 读 ConfigFlags 判断设备是否被禁用（禁用后设备仍在位，只是不启动）。
            let mut config_flags = [0u8; size_of::<u32>()];
            let disabled = SetupDiGetDeviceRegistryPropertyW(
                devices,
                &info,
                SPDRP_CONFIGFLAGS,
                None,
                Some(&mut config_flags[..]),
                None,
            )
            .is_ok()
                && u32::from_ne_bytes(config_flags) & CONFIGFLAG_DISABLED.0 != 0;

            found = Some(VirtualDisplayInfo { instance, disabled });
            break;
        }

        let _ = SetupDiDestroyDeviceInfoList(devices);
        Ok(found)
    }
}

fn set_virtual_display(enabled: bool) -> Result<String> {
    let info = find_virtual_display()?;
    let instance = info.instance;
    let action = if enabled {
        "/enable-device"
    } else {
        "/disable-device"
    };

    let output = std::process::Command::new(r"C:\Windows\System32\pnputil.exe")
        .args([action, instance.as_str()])
        .output()
        .context("执行 pnputil 失败")?;
    let stdout = String::from_utf8_lossy(&output.stdout).trim().to_string();
    let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
    if !output.status.success() {
        bail!("pnputil {action} {instance} 失败：{stdout} {stderr}");
    }

    let verb = if enabled { "已启用" } else { "已禁用" };
    info!(instance = %instance, enabled, "虚拟屏设备切换完成");
    Ok(format!("{verb}虚拟屏 {instance}"))
}

fn wide_to_string(buffer: &[u16]) -> String {
    let length = buffer
        .iter()
        .position(|unit| *unit == 0)
        .unwrap_or(buffer.len());
    String::from_utf16_lossy(&buffer[..length])
}

/// 从 `windows::core::Error` 里取回 Win32 错误码。
fn win32_code(error: &windows::core::Error) -> u32 {
    (error.code().0 as u32) & 0xFFFF
}
