//! Windows 输入注入：SendInput + 扫描码。
//!
//! 主控端（Mac）送来了两样东西：
//! - 归一化坐标 0…1（相对被采集的那块显示器）；
//! - macOS 虚拟键码 + NSEvent 修饰键位图。
//!
//! 这里把它们翻译成 Windows 的绝对坐标（虚拟桌面 0…65535）和 PC 扫描码。
//! 修饰键按位图实时同步：Cmd→Ctrl、Option→Alt、Ctrl→Ctrl、Shift→Shift，
//! 这样即使某一端的按下/抬起事件丢了，下一次按键也会把状态纠正回来。

use std::time::{Duration, Instant};

use mrd_proto::control::{ControlMessage, msg};
use windows::Win32::Foundation::{POINTL, RECT};
use windows::Win32::Graphics::Gdi::{DEVMODEW, ENUM_CURRENT_SETTINGS, EnumDisplaySettingsW};
use windows::Win32::UI::Input::KeyboardAndMouse::{
    INPUT, INPUT_KEYBOARD, INPUT_MOUSE, KEYEVENTF_EXTENDEDKEY, KEYEVENTF_KEYUP, KEYEVENTF_SCANCODE,
    MOUSE_EVENT_FLAGS, MOUSEEVENTF_ABSOLUTE, MOUSEEVENTF_HWHEEL, MOUSEEVENTF_LEFTDOWN,
    MOUSEEVENTF_LEFTUP, MOUSEEVENTF_MIDDLEDOWN, MOUSEEVENTF_MIDDLEUP, MOUSEEVENTF_MOVE,
    MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP, MOUSEEVENTF_VIRTUALDESK, MOUSEEVENTF_WHEEL,
    SendInput,
};
use windows::Win32::UI::WindowsAndMessaging::{
    GetSystemMetrics, SM_CXVIRTUALSCREEN, SM_CYVIRTUALSCREEN, SM_XVIRTUALSCREEN, SM_YVIRTUALSCREEN,
};
use windows::core::PCWSTR;
use windows_capture::monitor::Monitor;

use crate::keymap::{is_modifier_key, mac_to_scan};

/// NSEvent.ModifierFlags
const NS_SHIFT: u64 = 1 << 17;
const NS_CONTROL: u64 = 1 << 18;
const NS_OPTION: u64 = 1 << 19;
const NS_COMMAND: u64 = 1 << 20;

const WHEEL_DELTA: i32 = 120;
/// 主控端给的是像素增量；这个系数决定滚动手感（40px ≈ 一格）。
const SCROLL_PIXELS_PER_NOTCH: f64 = 40.0;

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
struct Modifiers {
    shift: bool,
    ctrl: bool,
    alt: bool,
}

pub struct InputInjector {
    monitor_index: usize,
    /// 登录界面模式：注入前要把线程挂到安全桌面（Winlogon）。
    secure_desktop: bool,
    secured: bool,
    rect: Option<RECT>,
    rect_refreshed: Instant,
    modifiers: Modifiers,
    buttons: u8,
    last_point: Option<(f64, f64)>,
    wheel_y: f64,
    wheel_x: f64,
    /// 前几个输入事件打 info 日志，方便排查"注入没反应"。
    events_logged: u32,
}

impl InputInjector {
    pub fn new(monitor_index: usize, secure_desktop: bool) -> Self {
        Self {
            monitor_index,
            secure_desktop,
            secured: false,
            rect: None,
            rect_refreshed: Instant::now() - Duration::from_secs(5),
            modifiers: Modifiers::default(),
            buttons: 0,
            last_point: None,
            wheel_y: 0.0,
            wheel_x: 0.0,
            events_logged: 0,
        }
    }

    pub fn handle(&mut self, message: &ControlMessage) {
        if self.secure_desktop && !self.secured {
            match crate::gdi_desktop::GdiDesktop::attach_current_thread_to_input_desktop() {
                Ok(name) => {
                    tracing::info!(desktop = %name, "注入线程已挂到安全桌面");
                    self.secured = true;
                }
                Err(error) => tracing::warn!(%error, "挂到安全桌面失败，输入可能打不进去"),
            }
        }
        if self.events_logged < 20 {
            self.events_logged += 1;
            tracing::info!(
                kind = %message.r#type,
                secured = self.secured,
                x = ?message.x,
                y = ?message.y,
                "收到输入事件"
            );
        }
        match message.r#type.as_str() {
            msg::MOUSE => {
                self.sync_modifiers(message.flags);
                if let (Some(x), Some(y)) = (message.x, message.y) {
                    self.move_to(x, y);
                }
            }
            msg::BUTTON => {
                self.sync_modifiers(message.flags);
                if let (Some(x), Some(y)) = (message.x, message.y) {
                    self.move_to(x, y);
                }
                let button = message.button.unwrap_or(0);
                let down = message.down.unwrap_or(false);
                self.set_button(button, down);
            }
            msg::SCROLL => {
                self.scroll(message.dx.unwrap_or(0.0), message.dy.unwrap_or(0.0));
            }
            msg::KEY => {
                self.sync_modifiers(message.flags);
                if let Some(key_code) = message.keyCode {
                    self.key(key_code, message.down.unwrap_or(false));
                }
            }
            _ => {}
        }
    }

    /// 控制连接断开时调用：把按住的键和鼠标键都松开，避免远端一直“卡住”。
    pub fn release_all(&mut self) {
        for (scan, extended) in [
            (0x2Au16, false), // LeftShift
            (0x1Du16, false), // LeftControl
            (0x38u16, false), // LeftAlt
        ] {
            let name = match scan {
                0x2A => "shift",
                0x1D => "ctrl",
                _ => "alt",
            };
            let pressed = match name {
                "shift" => self.modifiers.shift,
                "ctrl" => self.modifiers.ctrl,
                _ => self.modifiers.alt,
            };
            if pressed {
                self.send_key(scan, extended, false);
            }
        }
        self.modifiers = Modifiers::default();

        for (mask, flag) in [
            (1u8, MOUSEEVENTF_LEFTUP),
            (2u8, MOUSEEVENTF_RIGHTUP),
            (4u8, MOUSEEVENTF_MIDDLEUP),
        ] {
            if self.buttons & mask != 0 {
                self.send_mouse(flag, 0, 0, 0);
            }
        }
        self.buttons = 0;
        self.last_point = None;
        self.wheel_x = 0.0;
        self.wheel_y = 0.0;
    }

    // MARK: 坐标

    /// 目标显示器在虚拟桌面里的像素矩形（缓存 1 秒）。
    fn monitor_rect(&mut self) -> RECT {
        if let (Some(rect), refreshed) = (self.rect, self.rect_refreshed) {
            if refreshed.elapsed() < Duration::from_secs(1) {
                return rect;
            }
        }

        let rect = self.query_monitor_rect().unwrap_or_else(|| unsafe {
            RECT {
                left: GetSystemMetrics(SM_XVIRTUALSCREEN),
                top: GetSystemMetrics(SM_YVIRTUALSCREEN),
                right: GetSystemMetrics(SM_XVIRTUALSCREEN) + GetSystemMetrics(SM_CXVIRTUALSCREEN),
                bottom: GetSystemMetrics(SM_YVIRTUALSCREEN) + GetSystemMetrics(SM_CYVIRTUALSCREEN),
            }
        });
        if self.rect != Some(rect) {
            tracing::info!(
                left = rect.left,
                top = rect.top,
                width = rect.right - rect.left,
                height = rect.bottom - rect.top,
                "输入注入目标显示器"
            );
        }
        self.rect = Some(rect);
        self.rect_refreshed = Instant::now();
        rect
    }

    fn query_monitor_rect(&self) -> Option<RECT> {
        let monitor = if self.monitor_index == 0 {
            Monitor::primary()
        } else {
            Monitor::from_index(self.monitor_index)
        }
        .ok()?;
        let device = monitor.device_name().ok()?;
        let wide: Vec<u16> = device.encode_utf16().chain(std::iter::once(0)).collect();

        let mut dev_mode = DEVMODEW::default();
        dev_mode.dmSize = std::mem::size_of::<DEVMODEW>() as u16;
        let ok = unsafe {
            EnumDisplaySettingsW(PCWSTR(wide.as_ptr()), ENUM_CURRENT_SETTINGS, &mut dev_mode)
        };
        if !ok.as_bool() {
            return None;
        }
        let POINTL { x, y } = unsafe { dev_mode.Anonymous1.Anonymous2.dmPosition };
        Some(RECT {
            left: x,
            top: y,
            right: x + dev_mode.dmPelsWidth as i32,
            bottom: y + dev_mode.dmPelsHeight as i32,
        })
    }

    fn move_to(&mut self, normalized_x: f64, normalized_y: f64) {
        let rect = self.monitor_rect();
        let width = (rect.right - rect.left).max(1);
        let height = (rect.bottom - rect.top).max(1);
        let x = rect.left as f64 + normalized_x.clamp(0.0, 1.0) * f64::from(width - 1);
        let y = rect.top as f64 + normalized_y.clamp(0.0, 1.0) * f64::from(height - 1);
        self.last_point = Some((x, y));

        let (virtual_left, virtual_top, virtual_width, virtual_height) = unsafe {
            (
                GetSystemMetrics(SM_XVIRTUALSCREEN),
                GetSystemMetrics(SM_YVIRTUALSCREEN),
                GetSystemMetrics(SM_CXVIRTUALSCREEN).max(1),
                GetSystemMetrics(SM_CYVIRTUALSCREEN).max(1),
            )
        };
        let abs_x = ((x - f64::from(virtual_left)) * 65535.0 / f64::from(virtual_width - 1))
            .round()
            .clamp(0.0, 65535.0) as i32;
        let abs_y = ((y - f64::from(virtual_top)) * 65535.0 / f64::from(virtual_height - 1))
            .round()
            .clamp(0.0, 65535.0) as i32;

        let inserted = self.send_mouse(
            MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK,
            0,
            abs_x,
            abs_y,
        );
        tracing::trace!(
            normalized_x,
            normalized_y,
            x = x as i32,
            y = y as i32,
            abs_x,
            abs_y,
            inserted,
            "注入鼠标移动"
        );
    }

    fn set_button(&mut self, index: i64, down: bool) {
        let (mask, flag) = match index {
            1 => (
                2u8,
                if down {
                    MOUSEEVENTF_RIGHTDOWN
                } else {
                    MOUSEEVENTF_RIGHTUP
                },
            ),
            2 => (
                4u8,
                if down {
                    MOUSEEVENTF_MIDDLEDOWN
                } else {
                    MOUSEEVENTF_MIDDLEUP
                },
            ),
            _ => (
                1u8,
                if down {
                    MOUSEEVENTF_LEFTDOWN
                } else {
                    MOUSEEVENTF_LEFTUP
                },
            ),
        };
        if down {
            self.buttons |= mask;
        } else {
            self.buttons &= !mask;
        }
        let inserted = self.send_mouse(flag, 0, 0, 0);
        tracing::trace!(index, down, inserted, "注入鼠标按键");
    }

    fn scroll(&mut self, dx: f64, dy: f64) {
        self.wheel_y += dy / SCROLL_PIXELS_PER_NOTCH;
        self.wheel_x += dx / SCROLL_PIXELS_PER_NOTCH;

        let notches_y = self.wheel_y.trunc();
        if notches_y != 0.0 {
            self.wheel_y -= notches_y;
            let delta = (notches_y * f64::from(WHEEL_DELTA)) as i32;
            let inserted = self.send_mouse(MOUSEEVENTF_WHEEL, delta as u32, 0, 0);
            tracing::trace!(delta, inserted, "注入垂直滚轮");
        }
        let notches_x = self.wheel_x.trunc();
        if notches_x != 0.0 {
            self.wheel_x -= notches_x;
            let delta = (notches_x * f64::from(WHEEL_DELTA)) as i32;
            let inserted = self.send_mouse(MOUSEEVENTF_HWHEEL, delta as u32, 0, 0);
            tracing::trace!(delta, inserted, "注入水平滚轮");
        }
    }

    // MARK: 键盘

    fn sync_modifiers(&mut self, flags: Option<u64>) {
        let Some(flags) = flags else {
            return;
        };
        let desired = Modifiers {
            shift: flags & NS_SHIFT != 0,
            // 主控端的 Cmd 和 Ctrl 在 Windows 上都落成 Ctrl。
            ctrl: flags & (NS_CONTROL | NS_COMMAND) != 0,
            alt: flags & NS_OPTION != 0,
        };
        if desired == self.modifiers {
            return;
        }

        if desired.shift != self.modifiers.shift {
            self.send_key(0x2A, false, desired.shift);
        }
        if desired.ctrl != self.modifiers.ctrl {
            self.send_key(0x1D, false, desired.ctrl);
        }
        if desired.alt != self.modifiers.alt {
            self.send_key(0x38, false, desired.alt);
        }
        self.modifiers = desired;
    }

    fn key(&mut self, mac_key_code: u16, down: bool) {
        let Some((scan, extended)) = mac_to_scan(mac_key_code) else {
            return;
        };

        // CapsLock 是切换键：只在按下时发一次 down+up。
        if mac_key_code == 0x38 {
            if down {
                self.send_key(scan, extended, true);
                self.send_key(scan, extended, false);
            }
            return;
        }

        // 修饰键本身由 flags 同步，这里不重复发送（避免双份按下/抬起）。
        if is_modifier_key(mac_key_code) {
            return;
        }

        let inserted = self.send_key(scan, extended, down);
        tracing::trace!(mac_key_code, scan, extended, down, inserted, "注入按键");
    }

    fn send_key(&self, scan: u16, extended: bool, down: bool) -> u32 {
        let mut flags = KEYEVENTF_SCANCODE;
        if extended {
            flags |= KEYEVENTF_EXTENDEDKEY;
        }
        if !down {
            flags |= KEYEVENTF_KEYUP;
        }
        let input = INPUT {
            r#type: INPUT_KEYBOARD,
            Anonymous: windows::Win32::UI::Input::KeyboardAndMouse::INPUT_0 {
                ki: windows::Win32::UI::Input::KeyboardAndMouse::KEYBDINPUT {
                    wVk: Default::default(),
                    wScan: scan,
                    dwFlags: flags,
                    time: 0,
                    dwExtraInfo: 0,
                },
            },
        };
        let inserted = unsafe { SendInput(&[input], std::mem::size_of::<INPUT>() as i32) };
        if inserted == 0 && self.events_logged <= 40 {
            let error = unsafe { windows::Win32::Foundation::GetLastError() };
            tracing::warn!(scan, down, ?error, "SendInput(键盘) 返回 0");
        }
        inserted
    }

    fn send_mouse(&self, flags: MOUSE_EVENT_FLAGS, data: u32, abs_x: i32, abs_y: i32) -> u32 {
        let input = INPUT {
            r#type: INPUT_MOUSE,
            Anonymous: windows::Win32::UI::Input::KeyboardAndMouse::INPUT_0 {
                mi: windows::Win32::UI::Input::KeyboardAndMouse::MOUSEINPUT {
                    dx: abs_x,
                    dy: abs_y,
                    mouseData: data,
                    dwFlags: flags,
                    time: 0,
                    dwExtraInfo: 0,
                },
            },
        };
        let inserted = unsafe { SendInput(&[input], std::mem::size_of::<INPUT>() as i32) };
        if inserted == 0 && self.events_logged <= 20 {
            let error = unsafe { windows::Win32::Foundation::GetLastError() };
            tracing::warn!(?flags, abs_x, abs_y, ?error, "SendInput(鼠标) 返回 0");
        }
        inserted
    }
}
