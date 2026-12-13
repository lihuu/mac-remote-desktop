//! 控制台会话里的 SYSTEM helper。
//!
//! session 0 的服务看不到控制台登录界面（窗口站不同），所以要：
//! 找控制台会话里的 `winlogon.exe` → 复制它的 SYSTEM token → `CreateProcessAsUserW`
//! 把本 exe 以 `--helper` 启动到那个会话里。helper 负责安全桌面的采集/注入。

use std::sync::Mutex;
use std::time::Duration;

use anyhow::{Context, Result, bail};
use windows::Win32::{
    Foundation::{CloseHandle, HANDLE, WAIT_OBJECT_0},
    System::{
        Diagnostics::ToolHelp::{
            CreateToolhelp32Snapshot, PROCESSENTRY32W, Process32FirstW, Process32NextW,
            TH32CS_SNAPPROCESS,
        },
        RemoteDesktop::{ProcessIdToSessionId, WTSGetActiveConsoleSessionId},
        Threading::{
            CREATE_NO_WINDOW, CREATE_UNICODE_ENVIRONMENT, CreateProcessAsUserW, GetExitCodeProcess,
            OpenProcess, OpenProcessToken, PROCESS_INFORMATION, PROCESS_QUERY_LIMITED_INFORMATION,
            STARTF_USESHOWWINDOW, STARTUPINFOW, WaitForSingleObject,
        },
    },
    Security::{
        DuplicateTokenEx, SECURITY_IMPERSONATION_LEVEL, TOKEN_ALL_ACCESS, TOKEN_ASSIGN_PRIMARY,
        TOKEN_DUPLICATE, TOKEN_QUERY, TokenPrimary,
    },
    UI::WindowsAndMessaging::SW_HIDE,
};

/// 已拉起的 helper / 登录阶段 host 进程句柄（服务整个生命周期内最多各一个）。
static HELPER: Mutex<Option<isize>> = Mutex::new(None);
static SECURE_HOST: Mutex<Option<isize>> = Mutex::new(None);

/// 控制台会话 ID；没有控制台时返回 `None`。
pub fn console_session_id() -> Option<u32> {
    let id = unsafe { WTSGetActiveConsoleSessionId() };
    (id != 0xFFFF_FFFF).then_some(id)
}

/// 在控制台会话里跑一个 SYSTEM 的 `--helper` 进程（已经在跑就不重复拉）。
pub fn ensure_helper(session_id: u32) -> Result<()> {
    if helper_alive() {
        return Ok(());
    }
    let exe = std::env::current_exe().context("取当前 exe 路径失败")?;
    // CreateProcessAsUserW 需要可写的命令行缓冲
    let mut command_line: Vec<u16> = format!("\"{}\" --helper", exe.display())
        .encode_utf16()
        .collect();
    command_line.push(0);

    let token = winlogon_token(session_id)
        .with_context(|| format!("拿不到会话 {session_id} 的 winlogon token"))?;

    let desktop: Vec<u16> = "winsta0\\default\0".encode_utf16().collect();
    let mut startup = STARTUPINFOW {
        cb: std::mem::size_of::<STARTUPINFOW>() as u32,
        lpDesktop: windows::core::PWSTR(desktop.as_ptr() as *mut u16),
        dwFlags: STARTF_USESHOWWINDOW,
        wShowWindow: SW_HIDE.0 as u16,
        ..Default::default()
    };
    let mut process = PROCESS_INFORMATION::default();

    let created = unsafe {
        CreateProcessAsUserW(
            Some(token),
            None,
            Some(windows::core::PWSTR(command_line.as_mut_ptr())),
            None,
            None,
            false,
            CREATE_UNICODE_ENVIRONMENT | CREATE_NO_WINDOW,
            None,
            None,
            &mut startup,
            &mut process,
        )
    };
    unsafe {
        let _ = CloseHandle(token);
    }
    created.context("CreateProcessAsUserW(helper) 失败")?;

    unsafe {
        let _ = CloseHandle(process.hThread);
    }
    tracing::info!(
        session_id,
        pid = process.dwProcessId,
        "已在控制台会话拉起 SYSTEM helper"
    );
    *HELPER.lock().unwrap() = Some(process.hProcess.0 as isize);
    Ok(())
}

/// helper 是否还活着（顺带回收退出码）。
fn helper_alive() -> bool {
    let mut guard = HELPER.lock().unwrap();
    let Some(raw) = *guard else {
        return false;
    };
    let handle = HANDLE(raw as *mut std::ffi::c_void);
    let wait = unsafe { WaitForSingleObject(handle, 0) };
    if wait == WAIT_OBJECT_0 {
        let mut code = 0u32;
        unsafe {
            let _ = GetExitCodeProcess(handle, &mut code);
            let _ = CloseHandle(handle);
        }
        tracing::warn!(code, "helper 已退出");
        *guard = None;
        return false;
    }
    true
}

/// 复制控制台会话里 `winlogon.exe` 的 token（登录前没有用户 token，只能用这个）。
fn winlogon_token(session_id: u32) -> Result<HANDLE> {
    let pid = find_winlogon_pid(session_id)?;
    unsafe {
        let process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid)
            .with_context(|| format!("打开 winlogon.exe(pid={pid}) 失败"))?;
        let mut token = HANDLE::default();
        let opened = OpenProcessToken(
            process,
            TOKEN_DUPLICATE | TOKEN_ASSIGN_PRIMARY | TOKEN_QUERY,
            &mut token,
        );
        let _ = CloseHandle(process);
        opened.with_context(|| format!("OpenProcessToken(winlogon pid={pid}) 失败"))?;

        let mut duplicated = HANDLE::default();
        let result = DuplicateTokenEx(
            token,
            TOKEN_ALL_ACCESS,
            None,
            SECURITY_IMPERSONATION_LEVEL(2), // SecurityImpersonation
            TokenPrimary,
            &mut duplicated,
        );
        let _ = CloseHandle(token);
        result.context("DuplicateTokenEx(winlogon) 失败")?;
        Ok(duplicated)
    }
}

fn find_winlogon_pid(session_id: u32) -> Result<u32> {
    unsafe {
        let snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0)
            .context("CreateToolhelp32Snapshot 失败")?;
        let mut entry = PROCESSENTRY32W {
            dwSize: std::mem::size_of::<PROCESSENTRY32W>() as u32,
            ..Default::default()
        };
        let mut found = None;
        if Process32FirstW(snapshot, &mut entry).is_ok() {
            loop {
                let name = String::from_utf16_lossy(
                    &entry
                        .szExeFile
                        .iter()
                        .take_while(|c| **c != 0)
                        .copied()
                        .collect::<Vec<u16>>(),
                );
                if name.eq_ignore_ascii_case("winlogon.exe") {
                    let mut pid_session = 0u32;
                    if ProcessIdToSessionId(entry.th32ProcessID, &mut pid_session).is_ok()
                        && pid_session == session_id
                    {
                        found = Some(entry.th32ProcessID);
                        break;
                    }
                }
                if Process32NextW(snapshot, &mut entry).is_err() {
                    break;
                }
            }
        }
        let _ = CloseHandle(snapshot);
        found.context("控制台会话里没有 winlogon.exe")
    }
}

/// 登录阶段：把 `mrd-host --secure-desktop` 以 SYSTEM 拉进控制台会话。
///
/// 这样协议/认证/编码/客户端全都不用改，只是把采集后端换成 GDI 安全桌面。
pub fn ensure_secure_host(session_id: u32) -> Result<()> {
    if process_alive(&SECURE_HOST) {
        return Ok(());
    }
    let host = plain_path(&secure_host_path()?);
    let identity = identity_path();
    // 用 cmd 包一层，把登录界面 host 的日志留下（它没有控制台）。
    let log_path = plain_path(&std::env::var_os("ProgramData")
        .map(std::path::PathBuf::from)
        .unwrap_or_else(|| std::path::PathBuf::from(r"C:\ProgramData"))
        .join("MacRemoteDesktop")
        .join("secure-host.log"));
    let mut command_line = format!(
        "cmd.exe /c \"\"{}\" --secure-desktop --trust-all --control-port 59100 --video-port 59101 --file-port 0 --audio-port 0 --identity-path \"{}\" --fps 8 >> \"{}\" 2>&1\"",
        host.display(),
        identity.display(),
        log_path.display()
    )
    .encode_utf16()
    .collect::<Vec<u16>>();
    command_line.push(0);

    let token = winlogon_token(session_id)
        .with_context(|| format!("拿不到会话 {session_id} 的 winlogon token"))?;
    let desktop: Vec<u16> = "winsta0\\default\0".encode_utf16().collect();
    let mut startup = STARTUPINFOW {
        cb: std::mem::size_of::<STARTUPINFOW>() as u32,
        lpDesktop: windows::core::PWSTR(desktop.as_ptr() as *mut u16),
        dwFlags: STARTF_USESHOWWINDOW,
        wShowWindow: SW_HIDE.0 as u16,
        ..Default::default()
    };
    let mut process = PROCESS_INFORMATION::default();
    let created = unsafe {
        CreateProcessAsUserW(
            Some(token),
            None,
            Some(windows::core::PWSTR(command_line.as_mut_ptr())),
            None,
            None,
            false,
            CREATE_UNICODE_ENVIRONMENT | CREATE_NO_WINDOW,
            None,
            None,
            &mut startup,
            &mut process,
        )
    };
    unsafe {
        let _ = CloseHandle(token);
    }
    created.context("CreateProcessAsUserW(mrd-host --secure-desktop) 失败")?;
    unsafe {
        let _ = CloseHandle(process.hThread);
    }
    tracing::info!(
        session_id,
        pid = process.dwProcessId,
        host = %host.display(),
        "已在控制台会话拉起登录界面 host（mrd-host --secure-desktop）"
    );
    *SECURE_HOST.lock().unwrap() = Some(process.hProcess.0 as isize);
    Ok(())
}

/// 用户登录后必须把登录界面 host 停掉，把端口让给用户会话里的 mrd-host。
pub fn stop_secure_host() {
    let mut guard = SECURE_HOST.lock().unwrap();
    let Some(raw) = *guard else {
        return;
    };
    let handle = HANDLE(raw as *mut std::ffi::c_void);
    unsafe {
        let _ = windows::Win32::System::Threading::TerminateProcess(handle, 0);
        let _ = CloseHandle(handle);
    }
    tracing::info!("已停止登录界面 host");
    *guard = None;
}

/// `current_exe()` 会带 `\\?\` 前缀，cmd.exe 不认，转成普通路径。
fn plain_path(path: &std::path::Path) -> std::path::PathBuf {
    let text = path.display().to_string();
    let stripped = text.strip_prefix(r"\\?\").unwrap_or(&text);
    std::path::PathBuf::from(stripped)
}

fn secure_host_path() -> Result<std::path::PathBuf> {
    if let Some(path) = std::env::var_os("MRD_SECURE_HOST") {
        return Ok(std::path::PathBuf::from(path));
    }
    let exe = std::env::current_exe().context("取当前 exe 路径失败")?;
    let sibling = exe.with_file_name("mrd-host.exe");
    sibling
        .exists()
        .then_some(sibling.clone())
        .context("找不到 mrd-host.exe（可用 MRD_SECURE_HOST 指定路径）")
}

fn identity_path() -> std::path::PathBuf {
    std::env::var_os("MRD_IDENTITY_PATH")
        .map(std::path::PathBuf::from)
        .unwrap_or_else(|| {
            std::env::var_os("ProgramData")
                .map(std::path::PathBuf::from)
                .unwrap_or_else(|| std::path::PathBuf::from(r"C:\ProgramData"))
                .join("MacRemoteDesktop")
                .join("device_identity.key")
        })
}

fn process_alive(slot: &Mutex<Option<isize>>) -> bool {
    let mut guard = slot.lock().unwrap();
    let Some(raw) = *guard else {
        return false;
    };
    let handle = HANDLE(raw as *mut std::ffi::c_void);
    if unsafe { WaitForSingleObject(handle, 0) } == WAIT_OBJECT_0 {
        unsafe {
            let _ = CloseHandle(handle);
        }
        *guard = None;
        return false;
    }
    true
}

/// 服务侧巡检：登录界面阶段保证 `mrd-host --secure-desktop` 在控制台会话里跑；
/// 用户一旦登录就把它停掉，把端口让给用户会话里的正常 `mrd-host`。
pub fn supervise(interval: Duration) {
    let mut last_state = String::new();
    loop {
        match console_session_id() {
            Some(session_id) => {
                let logged_in = session_user(&session_id);
                let state = if logged_in.is_some() { "logged-in" } else { "logon-screen" };
                if state != last_state {
                    tracing::info!(
                        session_id,
                        state,
                        user = %logged_in.clone().unwrap_or_default(),
                        "控制台会话状态"
                    );
                    last_state = state.to_string();
                }
                match logged_in {
                    Some(_) => stop_secure_host(),
                    None => {
                        if let Err(error) = ensure_secure_host(session_id) {
                            tracing::warn!(%error, "拉起登录界面 host 失败");
                        }
                    }
                }
            }
            None => {
                stop_secure_host();
                if helper_alive() {
                    tracing::warn!("控制台会话消失，helper 保留到它自己退出");
                }
            }
        }
        std::thread::sleep(interval);
    }
}

/// 控制台会话里的登录用户名；`None` = 停在登录界面（没人登录）。
fn session_user(session_id: &u32) -> Option<String> {
    use windows::Win32::System::RemoteDesktop::{
        WTSQuerySessionInformationW, WTSUserName, WTS_CURRENT_SERVER_HANDLE,
    };
    unsafe {
        let mut buffer = windows::core::PWSTR::null();
        let mut bytes = 0u32;
        if WTSQuerySessionInformationW(
            Some(WTS_CURRENT_SERVER_HANDLE),
            *session_id,
            WTSUserName,
            &mut buffer,
            &mut bytes,
        )
        .is_err()
        {
            return None;
        }
        let name = if buffer.is_null() || bytes == 0 {
            String::new()
        } else {
            let slice = std::slice::from_raw_parts(buffer.0, (bytes / 2) as usize);
            String::from_utf16_lossy(slice)
                .trim_end_matches('\0')
                .to_string()
        };
        if !buffer.is_null() {
            windows::Win32::Foundation::LocalFree(Some(windows::Win32::Foundation::HLOCAL(
                buffer.0 as *mut std::ffi::c_void,
            )));
        }
        (!name.is_empty()).then_some(name)
    }
}

/// 兜底：确保当前进程确实在交互会话里（helper 用）。
pub fn require_interactive_session() -> Result<u32> {
    unsafe {
        let mut session = 0u32;
        ProcessIdToSessionId(std::process::id(), &mut session)
            .context("ProcessIdToSessionId 失败")?;
        if session == 0 {
            bail!("helper 跑在 session 0，看不到登录界面");
        }
        Ok(session)
    }
}
