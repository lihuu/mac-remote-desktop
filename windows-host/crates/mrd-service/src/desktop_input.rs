//! 安全桌面（Winlogon）输入注入骨架。
//!
//! 和普通会话不同，锁屏/登录界面的键鼠要注入到 **Winlogon 桌面**：
//! 1. `SendInput` 只会进入**调用线程当前桌面**的输入队列，所以必须先
//!    `SetThreadDesktop`（本模块 `ensure_desktop()` 已封装）；
//! 2. 访问 WinSta0\Winlogon 需要 SYSTEM 权限（服务本身即 LocalSystem，满足条件）；
//! 3. 进程窗口站必须是 WinSta0（`attach_to_winlogon_station()`）；
//! 4. 线程不能创建过窗口，否则 `SetThreadDesktop` 失败（ERROR_BUSY），
//!    因此注入也必须跑在独立线程上；
//! 5. 锁屏界面通常只在主屏，坐标按主屏 0…65535 归一化（未加 `MOUSEEVENTF_VIRTUALDESK`）。
//!
//! 当前只是骨架：没有 IPC 命令触发注入。等会话状态机跑通、抓屏验证可用后，
//! 再在 `ipc::Request` 里加 `Input` 命令，把主控端的 `mrd_proto` 键鼠消息转进来。
//! 注意：只在 `SessionSnapshot::is_secure_desktop_active()` 为 true 时调用注入——
//! 未锁屏时 Winlogon 不是活动桌面，注入的事件不会有人接收。

use std::mem::size_of;

use anyhow::{Context, Result, bail};
use windows::Win32::System::StationsAndDesktops::{CloseDesktop, HDESK};
use windows::Win32::UI::Input::KeyboardAndMouse::{
    INPUT, INPUT_0, INPUT_KEYBOARD, INPUT_MOUSE, KEYBDINPUT, KEYEVENTF_EXTENDEDKEY,
    KEYEVENTF_KEYUP, KEYEVENTF_SCANCODE, MOUSE_EVENT_FLAGS, MOUSEEVENTF_ABSOLUTE,
    MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP, MOUSEEVENTF_MIDDLEDOWN, MOUSEEVENTF_MIDDLEUP,
    MOUSEEVENTF_MOVE, MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP, MOUSEINPUT, SendInput,
};
use windows::Win32::UI::WindowsAndMessaging::{GetSystemMetrics, SM_CXSCREEN, SM_CYSCREEN};

use crate::logon_desktop::{attach_to_winlogon_station, open_input_desktop};

/// 安全桌面鼠标按键。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MouseButton {
    Left,
    Right,
    Middle,
}

impl MouseButton {
    fn down_flag(self) -> MOUSE_EVENT_FLAGS {
        match self {
            Self::Left => MOUSEEVENTF_LEFTDOWN,
            Self::Right => MOUSEEVENTF_RIGHTDOWN,
            Self::Middle => MOUSEEVENTF_MIDDLEDOWN,
        }
    }

    fn up_flag(self) -> MOUSE_EVENT_FLAGS {
        match self {
            Self::Left => MOUSEEVENTF_LEFTUP,
            Self::Right => MOUSEEVENTF_RIGHTUP,
            Self::Middle => MOUSEEVENTF_MIDDLEUP,
        }
    }
}

/// 安全桌面输入注入器（绑定一个线程：它的线程桌面会被切到 Winlogon）。
pub struct SecureDesktopInput {
    desktop: Option<HDESK>,
    desktop_name: String,
}

impl SecureDesktopInput {
    pub fn new() -> Result<Self> {
        attach_to_winlogon_station()?;
        Ok(Self {
            desktop: None,
            desktop_name: String::new(),
        })
    }

    /// 确保线程桌面就是当前输入桌面。
    pub fn ensure_desktop(&mut self) -> Result<()> {
        let (desktop, name) = open_input_desktop()?;
        if self.desktop.is_some() && name == self.desktop_name {
            unsafe {
                let _ = CloseDesktop(desktop);
            }
            return Ok(());
        }

        unsafe { windows::Win32::System::StationsAndDesktops::SetThreadDesktop(desktop) }
            .with_context(|| {
                format!("SetThreadDesktop({name}) 失败：注入线程不能创建过窗口，且需要 SYSTEM 权限")
            })?;

        if let Some(old) = self.desktop.take() {
            unsafe {
                let _ = CloseDesktop(old);
            }
        }
        tracing::info!(desktop = %name, "注入线程已切到输入桌面");
        self.desktop = Some(desktop);
        self.desktop_name = name;
        Ok(())
    }

    /// 鼠标绝对移动。`x` / `y` 是主屏像素坐标（左上原点）。
    pub fn move_pointer(&mut self, x: i32, y: i32) -> Result<()> {
        self.ensure_desktop()?;
        let (width, height) = unsafe {
            (
                GetSystemMetrics(SM_CXSCREEN).max(1),
                GetSystemMetrics(SM_CYSCREEN).max(1),
            )
        };
        // SendInput 的绝对坐标范围是 0…65535（含），按像素映射。
        let abs_x = (i64::from(x.clamp(0, width - 1)) * 65535 / i64::from(width - 1)) as i32;
        let abs_y = (i64::from(y.clamp(0, height - 1)) * 65535 / i64::from(height - 1)) as i32;
        self.send_mouse(MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE, 0, abs_x, abs_y)
    }

    /// 鼠标按键按下/抬起。
    pub fn button(&mut self, button: MouseButton, down: bool) -> Result<()> {
        self.ensure_desktop()?;
        let flag = if down {
            button.down_flag()
        } else {
            button.up_flag()
        };
        self.send_mouse(flag, 0, 0, 0)
    }

    /// 键盘扫描码注入（和 mrd-host 的 `input.rs` 保持同一套约定：
    /// 主控端发来的按键已经翻译成 PC 扫描码）。
    pub fn key_scancode(&mut self, scan: u16, extended: bool, down: bool) -> Result<()> {
        self.ensure_desktop()?;
        let mut flags = KEYEVENTF_SCANCODE;
        if extended {
            flags |= KEYEVENTF_EXTENDEDKEY;
        }
        if !down {
            flags |= KEYEVENTF_KEYUP;
        }

        let input = INPUT {
            r#type: INPUT_KEYBOARD,
            Anonymous: INPUT_0 {
                ki: KEYBDINPUT {
                    wVk: Default::default(),
                    wScan: scan,
                    dwFlags: flags,
                    time: 0,
                    dwExtraInfo: 0,
                },
            },
        };
        let inserted = unsafe { SendInput(&[input], size_of::<INPUT>() as i32) };
        if inserted == 0 {
            bail!("SendInput(键盘) 被拒绝：线程桌面不是输入桌面、UIPI 拦截，或权限不足");
        }
        Ok(())
    }

    fn send_mouse(
        &self,
        flags: MOUSE_EVENT_FLAGS,
        data: u32,
        abs_x: i32,
        abs_y: i32,
    ) -> Result<()> {
        let input = INPUT {
            r#type: INPUT_MOUSE,
            Anonymous: INPUT_0 {
                mi: MOUSEINPUT {
                    dx: abs_x,
                    dy: abs_y,
                    mouseData: data,
                    dwFlags: flags,
                    time: 0,
                    dwExtraInfo: 0,
                },
            },
        };
        let inserted = unsafe { SendInput(&[input], size_of::<INPUT>() as i32) };
        if inserted == 0 {
            bail!("SendInput(鼠标) 被拒绝：线程桌面不是输入桌面、UIPI 拦截，或权限不足");
        }
        Ok(())
    }
}

impl Drop for SecureDesktopInput {
    fn drop(&mut self) {
        if let Some(desktop) = self.desktop.take() {
            unsafe {
                let _ = CloseDesktop(desktop);
            }
        }
    }
}
