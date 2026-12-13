//! 安全桌面（Winlogon）采集骨架。
//!
//! 采集流程：
//! 1. 把进程窗口站切到 `WinSta0`（服务默认在 `Service-0x0-...$` 上，看不到交互桌面）；
//! 2. `OpenInputDesktop` 拿到当前输入桌面，用 `UOI_NAME` 判断是不是 `Winlogon`；
//! 3. `SetThreadDesktop` 把采集线程切到该桌面；
//! 4. `GetDC(NULL)` + `BitBlt` 抓屏到 32bpp 顶朝下的 DIB；
//! 5. BGRA→RGBA 后用 `png` 编码，按固定间隔交给上层（当前只打日志）。
//!
//! 重要限制（方案 B 的下一步）：
//! - 服务运行在 **session 0**。控制台上登录界面的 Winlogon 桌面在**控制台会话**里，
//!   session 0 的 `OpenInputDesktop` 只能看到 session 0 自己的输入桌面，通常不是控制台
//!   登录界面。真要抓登录界面，需要在控制台会话里跑一个 helper（例如复制该会话
//!   `winlogon.exe` 的 SYSTEM token 后 `CreateProcessAsUser`），helper 再调用本模块。
//!   本模块刻意只做「拿到桌面并 BitBlt」这一段，方便上面两种宿主复用。
//! - `SetThreadDesktop` 要求线程还没有创建过窗口，否则返回 `ERROR_BUSY`；所以采集必须
//!   跑在独立线程上。
//! - 某些 Windows 版本 / 策略下，安全桌面会对 `BitBlt` 返回全黑；必须实测确认
//!   （见 README「已知未实现项 / 待验证」）。

use std::ffi::c_void;
use std::mem::size_of;
use std::ptr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

use anyhow::{Context, Result, bail};
use windows::Win32::Foundation::HANDLE;
use windows::Win32::Graphics::Gdi::{
    BI_RGB, BITMAPINFO, BITMAPINFOHEADER, BitBlt, CAPTUREBLT, CreateCompatibleDC, CreateDIBSection,
    DIB_RGB_COLORS, DeleteDC, DeleteObject, GetDC, HBITMAP, HDC, HGDIOBJ, ReleaseDC, SRCCOPY,
    SelectObject,
};
use windows::Win32::System::StationsAndDesktops::{
    CloseDesktop, DESKTOP_ACCESS_FLAGS, DESKTOP_CONTROL_FLAGS, GetUserObjectInformationW, HDESK,
    OpenDesktopW, OpenInputDesktop, OpenWindowStationW, SetProcessWindowStation, SetThreadDesktop,
    UOI_NAME,
};
use windows::Win32::UI::WindowsAndMessaging::{GetSystemMetrics, SM_CXSCREEN, SM_CYSCREEN};
use windows::core::w;

use crate::session::SessionSnapshot;

/// `WINSTA_ALL_ACCESS`（windows crate 没导出，值来自 winuser.h：
/// STANDARD_RIGHTS_REQUIRED | WINSTA_ENUMDESKTOPS | ... | WINSTA_EXITWINDOWS）。
const WINSTA_ALL_ACCESS: u32 = 0x000F_037F;
/// 打开输入桌面需要的访问权限：READOBJECTS | WRITEOBJECTS（SetThreadDesktop 要求）
/// | SWITCHDESKTOP。
const DESKTOP_INPUT_ACCESS: u32 = 0x0001 | 0x0080 | 0x0100;

static WINSTA_HANDLE: OnceLock<usize> = OnceLock::new();

/// 一帧安全桌面画面（PNG 编码）。
#[derive(Debug)]
pub struct CapturedFrame {
    pub width: u32,
    pub height: u32,
    /// 编码后的 PNG 字节。
    pub png: Vec<u8>,
    /// 采集时所在桌面名（"Winlogon" / "Default" / ...）。
    pub desktop: String,
    /// 是否 Winlogon（安全）桌面。
    pub secure: bool,
    /// 采样统计：平均亮度（0–255）与"画面是否有内容"（不是纯色）。
    pub mean_luma: f32,
    pub nonuniform: bool,
}

/// 把**进程**窗口站切到 `WinSta0`。
///
/// 服务默认窗口站是 `Service-0x0-...$`，`OpenInputDesktop` 在那里只能看到服务自己的
/// 桌面。切换是进程级操作，必须在创建任何窗口之前调用（服务启动时先调一次即可）。
/// 需要 LocalSystem 权限；句柄故意泄漏到进程结束（窗口站是进程长期资源）。
pub fn attach_to_winlogon_station() -> Result<()> {
    if WINSTA_HANDLE.get().is_some() {
        return Ok(());
    }
    let station = unsafe { OpenWindowStationW(w!("WinSta0"), false, WINSTA_ALL_ACCESS) }
        .context("打开 WinSta0 失败（需要 SYSTEM 权限）")?;
    unsafe { SetProcessWindowStation(station) }.context("SetProcessWindowStation(WinSta0) 失败")?;
    let _ = WINSTA_HANDLE.set(station.0 as usize);
    tracing::info!("进程窗口站已切到 WinSta0");
    Ok(())
}

/// 打开当前输入桌面并返回名字。调用方负责 `CloseDesktop`。
pub(crate) fn open_input_desktop() -> Result<(HDESK, String)> {
    let desktop = unsafe {
        OpenInputDesktop(
            DESKTOP_CONTROL_FLAGS(0),
            false,
            DESKTOP_ACCESS_FLAGS(DESKTOP_INPUT_ACCESS),
        )
    }
    .context("OpenInputDesktop 失败（当前没有可访问的输入桌面）")?;

    match desktop_name(desktop) {
        Ok(name) => Ok((desktop, name)),
        Err(error) => {
            unsafe {
                let _ = CloseDesktop(desktop);
            }
            Err(error)
        }
    }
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

/// 采样统计：平均亮度 + 是否存在明显不同的像素（判断"是不是纯色/全黑"）。
fn luma_stats(rgba: &[u8]) -> (f32, bool) {
    if rgba.is_empty() {
        return (0.0, false);
    }
    let mut sum: u64 = 0;
    let mut count: u64 = 0;
    let mut min = 255u8;
    let mut max = 0u8;
    // 每 256 个像素取一个，4K 也只有 ~3 万个采样点。
    for pixel in rgba.chunks_exact(4).step_by(256) {
        let luma = ((u16::from(pixel[0]) * 77
            + u16::from(pixel[1]) * 150
            + u16::from(pixel[2]) * 29)
            >> 8) as u8;
        sum += u64::from(luma);
        count += 1;
        min = min.min(luma);
        max = max.max(luma);
    }
    if count == 0 {
        return (0.0, false);
    }
    ((sum / count) as f32, max.saturating_sub(min) > 8)
}

/// 一块与屏幕兼容的 32bpp DIB（顶朝下），缓存起来按帧复用。
struct DibSurface {
    hdc: HDC,
    bitmap: HBITMAP,
    previous: HGDIOBJ,
    bits: *mut u8,
    width: i32,
    height: i32,
    desktop: String,
}

impl DibSurface {
    fn new(screen: HDC, width: i32, height: i32, desktop: &str) -> Result<Self> {
        let mem_dc = unsafe { CreateCompatibleDC(Some(screen)) };
        if mem_dc.is_invalid() {
            bail!("CreateCompatibleDC 失败");
        }

        let info = BITMAPINFO {
            bmiHeader: BITMAPINFOHEADER {
                biSize: size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: width,
                // 负高度 = 自上而下，PNG 编码时不用再翻转。
                biHeight: -height,
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB.0,
                ..Default::default()
            },
            ..Default::default()
        };

        let mut bits: *mut c_void = ptr::null_mut();
        let bitmap = match unsafe {
            CreateDIBSection(Some(screen), &info, DIB_RGB_COLORS, &mut bits, None, 0)
        } {
            Ok(bitmap) => bitmap,
            Err(error) => {
                unsafe {
                    let _ = DeleteDC(mem_dc);
                }
                return Err(error).context("CreateDIBSection 失败");
            }
        };

        if bits.is_null() {
            unsafe {
                let _ = DeleteObject(bitmap.into());
                let _ = DeleteDC(mem_dc);
            }
            bail!("CreateDIBSection 返回了空像素指针");
        }

        let previous = unsafe { SelectObject(mem_dc, bitmap.into()) };
        Ok(Self {
            hdc: mem_dc,
            bitmap,
            previous,
            bits: bits as *mut u8,
            width,
            height,
            desktop: desktop.to_string(),
        })
    }

    fn blit(&self, screen: HDC) -> Result<()> {
        unsafe {
            BitBlt(
                self.hdc,
                0,
                0,
                self.width,
                self.height,
                Some(screen),
                0,
                0,
                // CAPTUREBLT：把分层窗口（含登录界面的部分 UI）也画进来。
                SRCCOPY | CAPTUREBLT,
            )
        }
        .map_err(|error| {
            let code = unsafe { windows::Win32::Foundation::GetLastError() };
            anyhow::anyhow!(
                "BitBlt 抓屏失败（GetLastError={:?}）：安全桌面可能禁止 BitBlt",
                code
            )
        })
    }
}

impl Drop for DibSurface {
    fn drop(&mut self) {
        unsafe {
            if !self.previous.0.is_null() {
                let _ = SelectObject(self.hdc, self.previous);
            }
            let _ = DeleteObject(self.bitmap.into());
            let _ = DeleteDC(self.hdc);
        }
    }
}

/// 安全桌面采集器：绑定一个采集线程（线程桌面会被切走）。
pub struct SecureDesktopCapturer {
    desktop: Option<HDESK>,
    desktop_name: String,
    surface: Option<DibSurface>,
    rgba: Vec<u8>,
}

impl SecureDesktopCapturer {
    pub fn new() -> Result<Self> {
        attach_to_winlogon_station()?;
        Ok(Self {
            desktop: None,
            desktop_name: String::new(),
            surface: None,
            rgba: Vec::new(),
        })
    }

    /// 确保当前线程的桌面就是输入桌面；桌面变化时重建 GDI 资源。
    fn ensure_desktop(&mut self) -> Result<()> {
        let (desktop, name) = open_input_desktop()?;

        if self.desktop.is_some() && name == self.desktop_name {
            // 桌面没变，新句柄用不上。
            unsafe {
                let _ = CloseDesktop(desktop);
            }
            return Ok(());
        }

        // 关键：线程必须还没有窗口，否则 SetThreadDesktop 返回 ERROR_BUSY。
        unsafe { SetThreadDesktop(desktop) }.with_context(|| {
            format!("SetThreadDesktop({name}) 失败：采集线程不能创建过窗口，且需要 SYSTEM 权限")
        })?;

        if let Some(old) = self.desktop.take() {
            unsafe {
                let _ = CloseDesktop(old);
            }
        }
        tracing::info!(desktop = %name, "采集线程已切到输入桌面");
        self.desktop = Some(desktop);
        self.desktop_name = name;
        // 桌面变了，之前那块 DIB 可能对应旧桌面/旧分辨率。
        self.surface = None;
        Ok(())
    }

    /// 直接按名字打开桌面并采集（不依赖 `OpenInputDesktop` 的判定）。
    ///
    /// 用途：会话锁定时 Winlogon 桌面存在但输入桌面判定有时会给出 Default，
    /// 这里强制挂到 `Winlogon` 上抓，验证"BitBlt 到底有没有像素"。
    pub fn capture_named(&mut self, name: &str) -> Result<CapturedFrame> {
        let wide: Vec<u16> = name.encode_utf16().chain(std::iter::once(0)).collect();
        let desktop = unsafe {
            OpenDesktopW(
                windows::core::PCWSTR(wide.as_ptr()),
                DESKTOP_CONTROL_FLAGS(0),
                false,
                DESKTOP_INPUT_ACCESS,
            )
        }
        .with_context(|| format!("OpenDesktop({name}) 失败"))?;

        if self.desktop_name != name || self.desktop.is_none() {
            unsafe { SetThreadDesktop(desktop) }
                .with_context(|| format!("SetThreadDesktop({name}) 失败"))?;
            if let Some(old) = self.desktop.take() {
                unsafe {
                    let _ = CloseDesktop(old);
                }
            }
            self.desktop = Some(desktop);
            self.desktop_name = name.to_string();
            self.surface = None;
        } else {
            unsafe {
                let _ = CloseDesktop(desktop);
            }
        }

        let width = unsafe { GetSystemMetrics(SM_CXSCREEN) };
        let height = unsafe { GetSystemMetrics(SM_CYSCREEN) };
        if width <= 0 || height <= 0 {
            bail!("桌面尺寸无效：{width}x{height}");
        }
        let screen = unsafe { GetDC(None) };
        if screen.is_invalid() {
            bail!("GetDC(NULL) 失败");
        }
        let result = self.capture_with_screen(screen, width, height);
        unsafe {
            let _ = ReleaseDC(None, screen);
        }
        result.map(|mut frame| {
            frame.secure = true;
            frame
        })
    }

    /// 诊断：直接尝试打开 `Winlogon` 桌面（不依赖输入桌面判定），返回桌面名。
    pub fn probe_named_winlogon() -> Result<String> {
        unsafe {
            let desktop = OpenDesktopW(
                windows::core::w!("Winlogon"),
                DESKTOP_CONTROL_FLAGS(0),
                false,
                DESKTOP_INPUT_ACCESS,
            )
            .context("OpenDesktop(Winlogon) 失败")?;
            let name = desktop_name(desktop)?;
            let _ = CloseDesktop(desktop);
            Ok(name)
        }
    }

    /// 当前输入桌面名（不抓帧，只确保线程挂在输入桌面上）。
    ///
    /// helper 用它决定"现在该不该采"：只有 Winlogon / Screen-saver 才是我们负责的阶段，
    /// 用户已登录的 Default 桌面交给 `mrd-host`，不要在这里白白编 4K PNG。
    pub fn input_desktop_name(&mut self) -> Result<String> {
        self.ensure_desktop()?;
        Ok(self.desktop_name.clone())
    }

    /// 抓一帧并编码成 PNG。
    pub fn capture(&mut self) -> Result<CapturedFrame> {
        self.ensure_desktop()?;

        let width = unsafe { GetSystemMetrics(SM_CXSCREEN) };
        let height = unsafe { GetSystemMetrics(SM_CYSCREEN) };
        if width <= 0 || height <= 0 {
            bail!("安全桌面尺寸无效：{width}x{height}");
        }

        let screen = unsafe { GetDC(None) };
        if screen.is_invalid() {
            bail!("GetDC(NULL) 失败");
        }

        let result = self.capture_with_screen(screen, width, height);
        unsafe {
            let _ = ReleaseDC(None, screen);
        }
        result
    }

    fn capture_with_screen(
        &mut self,
        screen: HDC,
        width: i32,
        height: i32,
    ) -> Result<CapturedFrame> {
        let need_new = self.surface.as_ref().is_none_or(|surface| {
            surface.width != width
                || surface.height != height
                || surface.desktop != self.desktop_name
        });
        if need_new {
            // 先丢掉旧的再建，避免同时占两块 4K DIB。
            self.surface = None;
            self.surface = Some(DibSurface::new(screen, width, height, &self.desktop_name)?);
        }

        let bits = {
            let surface = self.surface.as_ref().expect("刚创建过 DIB");
            surface.blit(screen)?;
            surface.bits
        };

        // BGRA → RGBA：PNG 没有 BGRA 颜色类型。
        let length = width as usize * height as usize * 4;
        self.rgba.resize(length, 0);
        let bgra = unsafe { std::slice::from_raw_parts(bits, length) };
        for (dst, src) in self.rgba.chunks_exact_mut(4).zip(bgra.chunks_exact(4)) {
            dst[0] = src[2];
            dst[1] = src[1];
            dst[2] = src[0];
            dst[3] = 0xFF; // BitBlt 的 alpha 不可靠，直接按不透明处理
        }

        let mut png = Vec::new();
        {
            let mut encoder = png::Encoder::new(&mut png, width as u32, height as u32);
            encoder.set_color(png::ColorType::Rgba);
            encoder.set_depth(png::BitDepth::Eight);
            let mut writer = encoder.write_header().context("写 PNG 头失败")?;
            writer
                .write_image_data(&self.rgba)
                .context("PNG 编码失败")?;
        }

        let secure = self.desktop_name.eq_ignore_ascii_case("Winlogon");
        let (mean_luma, nonuniform) = luma_stats(&self.rgba);
        Ok(CapturedFrame {
            width: width as u32,
            height: height as u32,
            png,
            desktop: self.desktop_name.clone(),
            secure,
            mean_luma,
            nonuniform,
        })
    }

    /// 释放桌面句柄（登录/解锁后调用，避免长期占着 Winlogon 桌面）。
    pub fn release_desktop(&mut self) {
        if let Some(desktop) = self.desktop.take() {
            unsafe {
                let _ = CloseDesktop(desktop);
            }
            self.desktop_name.clear();
        }
        self.surface = None;
    }
}

impl Drop for SecureDesktopCapturer {
    fn drop(&mut self) {
        // 线程退出时顺手关掉桌面句柄和缓存的 DIB。
        self.release_desktop();
    }
}

/// 采集循环：
/// - 只在 `is_secure_desktop_active()`（未登录或锁屏）时工作；
/// - 每 `interval` 抓一帧，错误限流记录（10 秒最多一条），成功帧交给 `on_frame`；
/// - `stop` 置位后最多一个 interval 退出。
/// 保留给"服务自己也能采"的未来场景（目前安全桌面采集只在 helper 里跑，见 main.rs 注释）。
#[allow(dead_code)]
pub fn run_secure_desktop_loop<F>(
    state: Arc<Mutex<SessionSnapshot>>,
    interval: Duration,
    stop: Arc<AtomicBool>,
    mut on_frame: F,
) -> Result<()>
where
    F: FnMut(CapturedFrame),
{
    let mut capturer = SecureDesktopCapturer::new()?;
    tracing::info!(?interval, "安全桌面采集线程已启动");

    let mut last_error_log: Option<Instant> = None;
    let mut last_probe: Option<Instant> = None;
    let mut frames: u64 = 0;
    let mut last_summary = Instant::now();

    while !stop.load(Ordering::SeqCst) {
        let secure_active = state
            .lock()
            .map(|snapshot| snapshot.is_secure_desktop_active())
            .unwrap_or(false);

        if secure_active {
            match capturer.capture() {
                Ok(frame) => {
                    frames += 1;
                    if last_summary.elapsed() >= Duration::from_secs(60) {
                        tracing::info!(
                            frames,
                            width = frame.width,
                            height = frame.height,
                            desktop = %frame.desktop,
                            "安全桌面采集汇总"
                        );
                        frames = 0;
                        last_summary = Instant::now();
                    }
                    on_frame(frame);
                }
                Err(error) => {
                    // 登录界面之外 OpenInputDesktop/BitBlt 失败很正常，日志必须限流。
                    let should_log = last_error_log
                        .map(|last| last.elapsed() >= Duration::from_secs(10))
                        .unwrap_or(true);
                    if should_log {
                        tracing::warn!(%error, "安全桌面采集失败");
                        last_error_log = Some(Instant::now());
                    }
                }
            }
        } else {
            // 登录且未锁屏：交回 mrd-host，释放 Winlogon 桌面句柄。
            if capturer.desktop.is_some() {
                tracing::info!("用户已登录且未锁屏，安全桌面采集暂停");
                capturer.release_desktop();
            }

            // WTS 枚举查不到「锁屏」状态：服务在已锁屏的机器上启动时，状态机会误判为
            // 已登录未锁屏。这里每秒探测一次输入桌面名，看到 Winlogon 就补上 locked。
            if last_probe
                .map(|last| last.elapsed() >= Duration::from_secs(1))
                .unwrap_or(true)
            {
                last_probe = Some(Instant::now());
                if let Ok((desktop, name)) = open_input_desktop() {
                    unsafe {
                        let _ = CloseDesktop(desktop);
                    }
                    if name.eq_ignore_ascii_case("Winlogon") {
                        tracing::info!("探测到 Winlogon 输入桌面，按锁屏处理");
                        if let Ok(mut snapshot) = state.lock() {
                            snapshot.locked = true;
                        }
                    }
                }
            }
        }

        thread::sleep(interval);
    }

    tracing::info!("安全桌面采集线程退出");
    Ok(())
}
