//! 登录界面阶段的 GDI 桌面采集（安全桌面）。
//!
//! 用户没登录 / 锁屏时，控制台会话里没有 DWM，WGC 抓不到东西；这里用
//! `OpenInputDesktop` + `SetThreadDesktop` + `BitBlt` 拿像素（TigerVNC/MeshAgent 的老路子）。
//! 只在 `mrd-host --secure-desktop`（由 mrd-service 以 SYSTEM 拉起）里使用。

use std::ffi::c_void;
use std::mem::size_of;

use anyhow::{Context, Result, bail};
use windows::Win32::{
    Foundation::HANDLE,
    Graphics::Gdi::{
        BI_RGB, BITMAPINFO, BITMAPINFOHEADER, BitBlt, CAPTUREBLT, CreateCompatibleDC,
        CreateDIBSection, DIB_RGB_COLORS, DeleteDC, DeleteObject, GetDC, HBITMAP, HDC, HGDIOBJ,
        ReleaseDC, SRCCOPY, SelectObject,
    },
    System::StationsAndDesktops::{
        CloseDesktop, DESKTOP_ACCESS_FLAGS, DESKTOP_CONTROL_FLAGS, GetUserObjectInformationW,
        HDESK, OpenDesktopW, OpenInputDesktop, OpenWindowStationW, SetProcessWindowStation,
        SetThreadDesktop, UOI_NAME,
    },
    UI::WindowsAndMessaging::{GetSystemMetrics, SM_CXSCREEN, SM_CYSCREEN},
};

/// WINSTA_ALL_ACCESS（windows crate 没导出）。
const WINSTA_ALL_ACCESS: u32 = 0x000F_037F;
/// DESKTOP_READOBJECTS | DESKTOP_WRITEOBJECTS | DESKTOP_SWITCHDESKTOP
const DESKTOP_INPUT_ACCESS: u32 = 0x0001 | 0x0080 | 0x0100;

/// 一帧 BGRA 像素（自下而上已翻转成自上而下）。
pub struct DesktopFrame {
    pub width: u32,
    pub height: u32,
    pub bgra: Vec<u8>,
    pub desktop: String,
}

/// GDI 桌面抓取器。创建后线程会一直挂在当前输入桌面上。
pub struct GdiDesktop {
    desktop: Option<HDESK>,
    desktop_name: String,
    surface: Option<Surface>,
    pixel: Vec<u8>,
}

struct Surface {
    dc: HDC,
    bitmap: HBITMAP,
    previous: HGDIOBJ,
    bits: *mut c_void,
    width: i32,
    height: i32,
}

impl Drop for Surface {
    fn drop(&mut self) {
        unsafe {
            let _ = SelectObject(self.dc, self.previous);
            let _ = DeleteObject(HGDIOBJ(self.bitmap.0));
            let _ = DeleteDC(self.dc);
        }
    }
}

impl GdiDesktop {
    pub fn new() -> Result<Self> {
        // 进程窗口站必须在任何窗口/USER32 调用之前切到 WinSta0。
        unsafe {
            let station = OpenWindowStationW(windows::core::w!("WinSta0"), false, WINSTA_ALL_ACCESS)
                .context("打开 WinSta0 失败（需要 SYSTEM）")?;
            SetProcessWindowStation(station).context("SetProcessWindowStation(WinSta0) 失败")?;
        }
        Ok(Self {
            desktop: None,
            desktop_name: String::new(),
            surface: None,
            pixel: Vec::new(),
        })
    }

    /// 抓一帧当前输入桌面。
    pub fn grab(&mut self) -> Result<DesktopFrame> {
        self.ensure_input_desktop()?;
        let width = unsafe { GetSystemMetrics(SM_CXSCREEN) };
        let height = unsafe { GetSystemMetrics(SM_CYSCREEN) };
        if width <= 0 || height <= 0 {
            bail!("桌面尺寸无效：{width}x{height}");
        }
        self.ensure_surface(width, height)?;
        let surface = self.surface.as_ref().expect("surface 已创建");
        let screen = unsafe { GetDC(None) };
        if screen.is_invalid() {
            bail!("GetDC(NULL) 失败");
        }
        let result = unsafe {
            BitBlt(surface.dc, 0, 0, width, height, Some(screen), 0, 0, SRCCOPY | CAPTUREBLT)
        };
        unsafe {
            let _ = ReleaseDC(None, screen);
        }
        result.context("BitBlt 失败")?;
        let length = surface.width as usize * surface.height as usize * 4;
        self.pixel.resize(length, 0);
        unsafe {
            std::ptr::copy_nonoverlapping(surface.bits as *const u8, self.pixel.as_mut_ptr(), length);
        }
        Ok(DesktopFrame {
            width: surface.width as u32,
            height: surface.height as u32,
            bgra: std::mem::take(&mut self.pixel),
            desktop: self.desktop_name.clone(),
        })
    }

    fn ensure_input_desktop(&mut self) -> Result<()> {
        let desktop = unsafe {
            OpenInputDesktop(
                DESKTOP_CONTROL_FLAGS(0),
                false,
                DESKTOP_ACCESS_FLAGS(DESKTOP_INPUT_ACCESS),
            )
        }
        .context("OpenInputDesktop 失败")?;
        let name = desktop_name(desktop)?;
        if self.desktop.is_some() && name == self.desktop_name {
            unsafe {
                let _ = CloseDesktop(desktop);
            }
            return Ok(());
        }
        unsafe { SetThreadDesktop(desktop) }.with_context(|| {
            format!("SetThreadDesktop({name}) 失败：采集线程不能创建过窗口，且需要 SYSTEM")
        })?;
        if let Some(old) = self.desktop.take() {
            unsafe {
                let _ = CloseDesktop(old);
            }
        }
        tracing::info!(desktop = %name, "采集线程已切到输入桌面");
        self.desktop = Some(desktop);
        self.desktop_name = name;
        self.surface = None; // 换桌面后旧 DIB 作废
        Ok(())
    }

    fn ensure_surface(&mut self, width: i32, height: i32) -> Result<()> {
        let reuse = self
            .surface
            .as_ref()
            .is_some_and(|surface| surface.width == width && surface.height == height);
        if reuse {
            return Ok(());
        }
        let screen = unsafe { GetDC(None) };
        if screen.is_invalid() {
            bail!("GetDC(NULL) 失败");
        }
        let dc = unsafe { CreateCompatibleDC(Some(screen)) };
        let mut info = BITMAPINFO::default();
        info.bmiHeader = BITMAPINFOHEADER {
            biSize: size_of::<BITMAPINFOHEADER>() as u32,
            biWidth: width,
            biHeight: -height, // 负数 = 自上而下
            biPlanes: 1,
            biBitCount: 32,
            biCompression: BI_RGB.0,
            ..Default::default()
        };
        let mut bits: *mut c_void = std::ptr::null_mut();
        let bitmap =
            unsafe { CreateDIBSection(Some(dc), &info, DIB_RGB_COLORS, &mut bits, None, 0) }
                .context("CreateDIBSection 失败")?;
        let previous = unsafe { SelectObject(dc, HGDIOBJ(bitmap.0)) };
        unsafe {
            let _ = ReleaseDC(None, screen);
        }
        self.surface = Some(Surface {
            dc,
            bitmap,
            previous,
            bits,
            width,
            height,
        });
        Ok(())
    }

    /// 供注入器使用：把**当前线程**挂到输入桌面（Winlogon），否则 SendInput 打不进去。
    pub fn attach_current_thread_to_input_desktop() -> Result<String> {
        unsafe {
            let station = OpenWindowStationW(windows::core::w!("WinSta0"), false, WINSTA_ALL_ACCESS)
                .context("打开 WinSta0 失败")?;
            let _ = SetProcessWindowStation(station);
            let desktop = OpenInputDesktop(
                DESKTOP_CONTROL_FLAGS(0),
                false,
                DESKTOP_ACCESS_FLAGS(DESKTOP_INPUT_ACCESS),
            )
            .context("OpenInputDesktop 失败")?;
            let name = desktop_name(desktop)?;
            SetThreadDesktop(desktop).with_context(|| format!("SetThreadDesktop({name}) 失败"))?;
            Ok(name)
        }
    }
}

/// 用账号密码在登录/锁屏界面完成官方交互式登录。
///
/// 走 Hatch Credential Provider DLL（`\\.\pipe\hatch-credprov`，SYSTEM 专用命名管道）：
/// `LogonUI.exe` 收到 `CredentialsChanged` 后调用 `GetSerialization()` 拿 Negotiate 凭据，
/// 走 Windows 官方 LSA 认证与桌面切换流程（支持开机首次登录与锁屏解锁，无需微软内核驱动签名）。
pub fn interactive_logon(
    user: &str,
    password: &str,
    domain: Option<&str>,
    session_id: u32,
) -> Result<()> {
    let request = mrd_credprov::protocol::PipeRequest::Logon {
        user: user.to_string(),
        password: password.to_string(),
        domain: domain.map(str::to_string),
    };
    let response = mrd_credprov::send_pipe_request(&request, 3_000)
        .map_err(|message| anyhow::anyhow!("{message}"))?;

    if response.ok {
        tracing::info!(
            session_id,
            user,
            detail = ?response.detail,
            "Credential Provider 登录/解锁成功"
        );
        return Ok(());
    }

    let reason = response
        .error
        .unwrap_or_else(|| "Windows 凭据提供程序拒绝登录".to_string());
    tracing::warn!(session_id, user, %reason, ntstatus = ?response.ntstatus, "Credential Provider 登录失败");
    bail!("{reason}");
}

/// 查询本机 `mrd-service` 命名管道，判断当前控制台是否处于锁屏/安全桌面态。
///
/// 用于用户会话里的常规 `mrd-host` 在锁屏后也能告诉 Mac 客户端弹出登录卡片；
/// 服务未安装或未运行时静默返回 `false`。
pub fn is_service_reporting_locked() -> bool {
    let Ok(reply) = query_mrd_service_pipe(r#"{"cmd":"Status"}"#) else {
        return false;
    };
    let Ok(json) = serde_json::from_str::<serde_json::Value>(&reply) else {
        return false;
    };
    if !json.get("ok").and_then(|v| v.as_bool()).unwrap_or(false) {
        return false;
    }
    json.get("status")
        .and_then(|s| s.get("secureDesktopExpected"))
        .and_then(|v| v.as_bool())
        .unwrap_or(false)
}

/// 用户会话里的常规 `mrd-host` 无法直连 SYSTEM 专属管道，改为经 `\\.\pipe\mrd-service` 中转解锁。
pub fn service_relay_logon(user: &str, password: &str, domain: Option<&str>) -> Result<()> {
    let payload = serde_json::json!({
        "cmd": "Logon",
        "user": user,
        "password": password,
        "domain": domain,
    });
    let reply = query_mrd_service_pipe(&payload.to_string())?;
    let json: serde_json::Value =
        serde_json::from_str(&reply).context("解析 mrd-service Logon 应答失败")?;
    if json.get("ok").and_then(|v| v.as_bool()).unwrap_or(false) {
        tracing::info!(user, "经 mrd-service 中转 Credential Provider 解锁成功");
        return Ok(());
    }
    let error = json
        .get("error")
        .and_then(|v| v.as_str())
        .unwrap_or("Windows 解锁失败");
    bail!("{error}");
}

fn query_mrd_service_pipe(request_line: &str) -> Result<String> {
    use std::io::{BufRead, BufReader, Write};
    let mut pipe = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .open(r"\\.\pipe\mrd-service")
        .context("无法连接 mrd-service 管道（请确认已安装并启动 MRDService）")?;
    pipe.write_all(request_line.as_bytes())
        .context("写 mrd-service 管道失败")?;
    pipe.write_all(b"\n").context("写 mrd-service 换行失败")?;
    pipe.flush().ok();
    let mut reader = BufReader::new(pipe);
    let mut line = String::new();
    reader
        .read_line(&mut line)
        .context("读 mrd-service 应答失败")?;
    Ok(line)
}

/// 历史实验路径（保留备查，不再作为主登录路径）。
#[allow(dead_code)]
fn legacy_interactive_logon(
    user: &str,
    password: &str,
    domain: Option<&str>,
    session_id: u32,
) -> Result<()> {
    // 先试 wtsapi32 的 WTSLogonUser：它才是"把凭据提交给某个会话完成登录"的正规入口
    // （未公开导出，GetProcAddress 拿）。成功的话会话会从 Conn 变成已登录。
    match wts_logon_user(user, password, domain, session_id) {
        Ok(true) => {
            tracing::info!(session_id, user, "WTSLogonUser 登录成功");
            return Ok(());
        }
        Ok(false) => tracing::warn!("WTSLogonUser 返回失败，回退到 userinit 方式"),
        Err(error) => tracing::warn!(%error, "WTSLogonUser 不可用，回退到 userinit 方式"),
    }

    use windows::Win32::{
        Foundation::{CloseHandle, HANDLE},
        Security::{
            DuplicateTokenEx, LOGON32_LOGON_INTERACTIVE, LOGON32_PROVIDER_DEFAULT, LogonUserW,
            SECURITY_IMPERSONATION_LEVEL, SetTokenInformation, TOKEN_ALL_ACCESS, TokenPrimary,
            TokenSessionId,
        },
        System::Threading::{
            CREATE_UNICODE_ENVIRONMENT, CreateProcessAsUserW, PROCESS_INFORMATION, STARTF_USESHOWWINDOW,
            STARTUPINFOW,
        },
        UI::WindowsAndMessaging::SW_HIDE,
    };

    let wide_user: Vec<u16> = user.encode_utf16().chain(std::iter::once(0)).collect();
    let wide_password: Vec<u16> = password.encode_utf16().chain(std::iter::once(0)).collect();
    let wide_domain: Vec<u16> = domain
        .unwrap_or_default()
        .encode_utf16()
        .chain(std::iter::once(0))
        .collect();

    let mut token = HANDLE::default();
    unsafe {
        LogonUserW(
            windows::core::PCWSTR(wide_user.as_ptr()),
            windows::core::PCWSTR(wide_domain.as_ptr()),
            windows::core::PCWSTR(wide_password.as_ptr()),
            LOGON32_LOGON_INTERACTIVE,
            LOGON32_PROVIDER_DEFAULT,
            &mut token,
        )
    }
    .map_err(|error| anyhow::anyhow!("账号或密码不正确（{error}）"))?;

    let result = (|| -> Result<()> {
        let mut primary = HANDLE::default();
        unsafe {
            DuplicateTokenEx(
                token,
                TOKEN_ALL_ACCESS,
                None,
                SECURITY_IMPERSONATION_LEVEL(2), // SecurityImpersonation
                TokenPrimary,
                &mut primary,
            )
        }
        .context("DuplicateTokenEx 失败")?;

        // 把令牌绑到控制台会话，否则 userinit 会跑在 session 0。
        unsafe {
            SetTokenInformation(
                primary,
                TokenSessionId,
                (&session_id as *const u32).cast(),
                std::mem::size_of::<u32>() as u32,
            )
        }
        .context("SetTokenInformation(TokenSessionId) 失败（需要 SYSTEM + SeTcbPrivilege）")?;

        // 必须有用户环境块，否则 userinit 起来会因为 USERPROFILE/APPDATA 缺失直接退出。
        let mut environment: *mut std::ffi::c_void = std::ptr::null_mut();
        let env_ok = unsafe {
            windows::Win32::System::Environment::CreateEnvironmentBlock(&mut environment, Some(primary), false)
        }
        .is_ok();
        if !env_ok {
            tracing::warn!("CreateEnvironmentBlock 失败，userinit 可能起不来");
        }

        let mut command: Vec<u16> = "userinit.exe\0".encode_utf16().collect();
        let desktop: Vec<u16> = "winsta0\\default\0".encode_utf16().collect();
        let startup = STARTUPINFOW {
            cb: std::mem::size_of::<STARTUPINFOW>() as u32,
            lpDesktop: windows::core::PWSTR(desktop.as_ptr() as *mut u16),
            dwFlags: STARTF_USESHOWWINDOW,
            wShowWindow: SW_HIDE.0 as u16,
            ..Default::default()
        };
        let mut process = PROCESS_INFORMATION::default();
        unsafe {
            CreateProcessAsUserW(
                Some(primary),
                None,
                Some(windows::core::PWSTR(command.as_mut_ptr())),
                None,
                None,
                false,
                CREATE_UNICODE_ENVIRONMENT,
                if environment.is_null() { None } else { Some(environment) },
                None,
                &startup,
                &mut process,
            )
        }
        .context("CreateProcessAsUserW(userinit.exe) 失败")?;
        unsafe {
            let _ = CloseHandle(process.hThread);
            let _ = CloseHandle(process.hProcess);
            let _ = CloseHandle(primary);
            if !environment.is_null() {
                let _ = windows::Win32::System::Environment::DestroyEnvironmentBlock(environment);
            }
        }
        tracing::info!(session_id, user, pid = process.dwProcessId, "已用账号密码完成会话登录");
        Ok(())
    })();

    unsafe {
        let _ = CloseHandle(token);
    }
    result
}

/// 调 wtsapi32!WTSLogonUser（未公开导出）。
fn wts_logon_user(
    user: &str,
    password: &str,
    domain: Option<&str>,
    session_id: u32,
) -> Result<bool> {
    use windows::core::{PCWSTR, s};
    use windows::Win32::System::LibraryLoader::{GetProcAddress, LoadLibraryW};

    type FnWtsLogonUser = unsafe extern "system" fn(
        windows::Win32::Foundation::HANDLE,
        u32,
        PCWSTR,
        PCWSTR,
        PCWSTR,
        PCWSTR,
        PCWSTR,
        PCWSTR,
        PCWSTR,
        *mut u32,
    ) -> windows::core::BOOL;

    unsafe {
        let module = LoadLibraryW(windows::core::w!("wtsapi32.dll"))
            .context("加载 wtsapi32.dll 失败")?;
        let Some(proc) = GetProcAddress(module, s!("WTSLogonUser")) else {
            anyhow::bail!("wtsapi32!WTSLogonUser 未导出");
        };
        let logon: FnWtsLogonUser = std::mem::transmute(proc);

        let wide_user: Vec<u16> = user.encode_utf16().chain(std::iter::once(0)).collect();
        let wide_password: Vec<u16> = password.encode_utf16().chain(std::iter::once(0)).collect();
        let wide_domain: Vec<u16> = domain
            .unwrap_or_default()
            .encode_utf16()
            .chain(std::iter::once(0))
            .collect();

        let mut result = 0u32;
        let ok = logon(
            windows::Win32::Foundation::HANDLE::default(),
            session_id,
            PCWSTR(wide_user.as_ptr()),
            PCWSTR(wide_domain.as_ptr()),
            PCWSTR(wide_password.as_ptr()),
            PCWSTR::null(),
            PCWSTR::null(),
            PCWSTR::null(),
            PCWSTR::null(),
            &mut result,
        );
        if ok.as_bool() {
            tracing::info!(session_id, result, "WTSLogonUser 返回成功");
            Ok(true)
        } else {
            let error = windows::Win32::Foundation::GetLastError();
            tracing::warn!(?error, result, "WTSLogonUser 失败");
            Ok(false)
        }
    }
}

/// 自检：在安全桌面上注入一次无害的 Shift 按下/抬起，返回实际插入数。
///
/// 用来判断"画面能抓、输入打不进去"到底是桌面没挂上还是 `SendInput` 被拦。
pub fn selftest_input() -> Result<u32> {
    use windows::Win32::UI::Input::KeyboardAndMouse::{
        INPUT, INPUT_0, INPUT_KEYBOARD, KEYBDINPUT, KEYEVENTF_KEYUP, KEYEVENTF_SCANCODE,
        SendInput,
    };
    let name = GdiDesktop::attach_current_thread_to_input_desktop()?;
    let mut inserted_total = 0u32;
    for down in [true, false] {
        let mut flags = KEYEVENTF_SCANCODE;
        if !down {
            flags |= KEYEVENTF_KEYUP;
        }
        let input = INPUT {
            r#type: INPUT_KEYBOARD,
            Anonymous: INPUT_0 {
                ki: KEYBDINPUT {
                    wVk: Default::default(),
                    wScan: 0x2A, // Left Shift
                    dwFlags: flags,
                    time: 0,
                    dwExtraInfo: 0,
                },
            },
        };
        let inserted = unsafe { SendInput(&[input], std::mem::size_of::<INPUT>() as i32) };
        let error = unsafe { windows::Win32::Foundation::GetLastError() };
        tracing::info!(desktop = %name, down, inserted, ?error, "输入自检：Shift");
        inserted_total += inserted;
    }
    Ok(inserted_total)
}

fn desktop_name(desktop: HDESK) -> Result<String> {
    let mut buffer = [0u16; 128];
    let mut needed = 0u32;
    unsafe {
        GetUserObjectInformationW(
            HANDLE(desktop.0),
            UOI_NAME,
            Some(buffer.as_mut_ptr() as *mut c_void),
            (buffer.len() * size_of::<u16>()) as u32,
            Some(&mut needed),
        )
    }
    .context("GetUserObjectInformationW(UOI_NAME) 失败")?;
    let length = buffer
        .iter()
        .position(|unit| *unit == 0)
        .unwrap_or(buffer.len());
    Ok(String::from_utf16_lossy(&buffer[..length]))
}

/// 打开指定名字的桌面并挂到当前线程（登录界面固定是 `Winlogon`）。
#[allow(dead_code)]
pub fn attach_current_thread_to_named_desktop(name: &str) -> Result<()> {
    let wide: Vec<u16> = name.encode_utf16().chain(std::iter::once(0)).collect();
    unsafe {
        let desktop = OpenDesktopW(
            windows::core::PCWSTR(wide.as_ptr()),
            DESKTOP_CONTROL_FLAGS(0),
            false,
            DESKTOP_INPUT_ACCESS,
        )
        .with_context(|| format!("OpenDesktop({name}) 失败"))?;
        SetThreadDesktop(desktop).with_context(|| format!("SetThreadDesktop({name}) 失败"))?;
    }
    Ok(())
}
