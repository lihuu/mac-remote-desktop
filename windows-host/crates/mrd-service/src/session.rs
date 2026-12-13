//! 会话通知与状态机。
//!
//! 服务通过一个**隐藏的消息窗口**接收 `WM_WTSSESSION_CHANGE`：
//! `WTSRegisterSessionNotificationEx(NOTIFY_FOR_ALL_SESSIONS)` 只能把通知投递到窗口，
//! 所以必须有一个跑消息循环的线程（不能只靠 SCM 的 `SERVICE_CONTROL_SESSIONCHANGE`，
//! 那条路径只覆盖服务自身可见的会话，且拿不到完整的桌面切换时序）。
//!
//! 维护的状态很简单：
//! - `logged_on`：是否已有用户登录（WTSActive / WTSDisconnected 都算登录）；
//! - `locked`：当前会话是否锁屏（只能靠 LOCK/UNLOCK 事件，枚举 API 查不到）；
//! - `active_session_id`：最近一次发生事件的会话；
//! - `console_session_id`：`WTSGetActiveConsoleSessionId()`，0xFFFFFFFF 表示无控制台会话。
//!
//! `is_secure_desktop_active()` = 未登录 **或** 已锁屏，服务只在这段时间采集安全桌面。

use std::ffi::c_void;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Sender};
use std::sync::{Arc, Mutex, OnceLock};
use std::thread::{self, JoinHandle};
use std::time::Duration;

use anyhow::{Context, Result, bail};
use windows::Win32::Foundation::{HWND, LPARAM, LRESULT, WPARAM};
use windows::Win32::System::RemoteDesktop::{
    NOTIFY_FOR_ALL_SESSIONS, WTS_SESSION_INFOW, WTSActive, WTSDisconnected, WTSEnumerateSessionsW,
    WTSFreeMemory, WTSGetActiveConsoleSessionId, WTSRegisterSessionNotificationEx,
    WTSUnRegisterSessionNotificationEx,
};
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DefWindowProcW, DestroyWindow, DispatchMessageW, GetMessageW, HWND_MESSAGE,
    MSG, PostMessageW, PostQuitMessage, RegisterClassW, TranslateMessage, WINDOW_EX_STYLE,
    WINDOW_STYLE, WM_CLOSE, WM_DESTROY, WM_WTSSESSION_CHANGE, WNDCLASSW, WTS_CONSOLE_CONNECT,
    WTS_CONSOLE_DISCONNECT, WTS_REMOTE_CONNECT, WTS_REMOTE_DISCONNECT, WTS_SESSION_LOCK,
    WTS_SESSION_LOGOFF, WTS_SESSION_LOGON, WTS_SESSION_UNLOCK,
};
use windows::core::PCWSTR;

/// 会话/锁屏状态快照（IPC `Status` 直接读它）。
#[derive(Debug, Clone)]
pub struct SessionSnapshot {
    /// 是否已有用户登录（WTSActive 或 WTSDisconnected）。
    pub logged_on: bool,
    /// 当前是否锁屏。注意：只能通过 WTS 通知维护，初始值不可靠。
    pub locked: bool,
    /// 最近一次发生 WTS 事件的会话 ID。
    pub active_session_id: u32,
    /// 当前活动控制台会话；0xFFFFFFFF = 没有控制台会话。
    pub console_session_id: u32,
    /// 最近一次事件名（排查用）。
    pub last_event: String,
}

impl Default for SessionSnapshot {
    fn default() -> Self {
        Self {
            logged_on: false,
            locked: false,
            active_session_id: 0,
            console_session_id: 0xFFFF_FFFF,
            last_event: String::new(),
        }
    }
}

impl SessionSnapshot {
    /// 是否处于需要服务采集安全桌面的阶段（未登录或已锁屏）。
    pub fn is_secure_desktop_active(&self) -> bool {
        !self.logged_on || self.locked
    }
}

/// 窗口过程通过全局变量拿到状态（只有一个监视器实例）。
static SESSION_STATE: OnceLock<Arc<Mutex<SessionSnapshot>>> = OnceLock::new();

/// 会话通知窗口 + 消息循环线程。
pub struct SessionMonitor {
    hwnd: HWND,
    thread: Option<JoinHandle<()>>,
    stopped: AtomicBool,
}

impl SessionMonitor {
    /// 启动监视线程并等待窗口就绪（最多 5 秒）。
    pub fn start(shared: Arc<Mutex<SessionSnapshot>>) -> Result<Self> {
        if SESSION_STATE.set(shared.clone()).is_err() {
            bail!("会话监视器已经启动过（SessionMonitor 只允许一个实例）");
        }

        let (ready_tx, ready_rx) = mpsc::channel::<Result<isize, String>>();
        let state = shared;
        let thread = thread::Builder::new()
            .name("mrd-session-monitor".to_string())
            .spawn(move || message_loop(ready_tx, state))
            .context("创建会话监视线程失败")?;

        match ready_rx.recv_timeout(Duration::from_secs(5)) {
            Ok(Ok(raw)) => Ok(Self {
                hwnd: HWND(raw as *mut c_void),
                thread: Some(thread),
                stopped: AtomicBool::new(false),
            }),
            Ok(Err(message)) => {
                let _ = thread.join();
                bail!("会话通知窗口初始化失败：{message}");
            }
            Err(error) => {
                // 线程可能还卡在初始化里；不 join，避免服务启动被拖死。
                bail!("等待会话通知窗口超时：{error}");
            }
        }
    }

    /// 发送 WM_CLOSE 让消息循环退出并 join。
    pub fn stop(&mut self) {
        if self.stopped.swap(true, Ordering::SeqCst) {
            return;
        }
        if let Some(thread) = self.thread.take() {
            unsafe {
                let _ = PostMessageW(Some(self.hwnd), WM_CLOSE, WPARAM(0), LPARAM(0));
            }
            let _ = thread.join();
        }
    }
}

impl Drop for SessionMonitor {
    fn drop(&mut self) {
        self.stop();
    }
}

/// 消息循环线程：注册窗口类 → 建隐藏窗口 → 注册 WTS 通知 → 跑 GetMessage。
fn message_loop(ready: Sender<Result<isize, String>>, state: Arc<Mutex<SessionSnapshot>>) {
    let class_name: Vec<u16> = "MrdServiceSessionNotify\0".encode_utf16().collect();
    let window_name: Vec<u16> = "mrd-service-session\0".encode_utf16().collect();

    let window_class = WNDCLASSW {
        lpfnWndProc: Some(session_wndproc),
        lpszClassName: PCWSTR(class_name.as_ptr()),
        ..Default::default()
    };
    if unsafe { RegisterClassW(&window_class) } == 0 {
        let _ = ready.send(Err(format!("RegisterClassW 失败：{:?}", unsafe {
            windows::Win32::Foundation::GetLastError()
        })));
        return;
    }

    let hwnd = match unsafe {
        CreateWindowExW(
            WINDOW_EX_STYLE(0),
            PCWSTR(class_name.as_ptr()),
            PCWSTR(window_name.as_ptr()),
            WINDOW_STYLE(0),
            0,
            0,
            0,
            0,
            Some(HWND_MESSAGE), // message-only window，不显示也不进 Z 序
            None,
            None,
            None,
        )
    } {
        Ok(hwnd) => hwnd,
        Err(error) => {
            let _ = ready.send(Err(format!("CreateWindowExW 失败：{error}")));
            return;
        }
    };

    // NOTIFY_FOR_ALL_SESSIONS：服务需要看到所有会话（包括控制台/远程），不只是自己的。
    if let Err(error) =
        unsafe { WTSRegisterSessionNotificationEx(None, hwnd, NOTIFY_FOR_ALL_SESSIONS) }
    {
        let _ = ready.send(Err(format!(
            "WTSRegisterSessionNotificationEx 失败：{error}（需要 LocalSystem 权限）"
        )));
        let _ = unsafe { DestroyWindow(hwnd) };
        return;
    }

    // 初始状态只能靠枚举推断；locked 初始为 false（未知）。
    {
        let mut guard = state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        refresh_from_system(&mut guard, "启动");
    }
    let _ = ready.send(Ok(hwnd.0 as isize));

    let mut message = MSG::default();
    loop {
        // 0 = WM_QUIT，-1 = 错误。
        let result = unsafe { GetMessageW(&mut message, None, 0, 0) };
        if result.0 == 0 || result.0 == -1 {
            break;
        }
        unsafe {
            let _ = TranslateMessage(&message);
            DispatchMessageW(&message);
        }
    }

    unsafe {
        let _ = WTSUnRegisterSessionNotificationEx(None, hwnd);
        let _ = DestroyWindow(hwnd);
    }
    tracing::info!("会话通知窗口已退出");
}

unsafe extern "system" fn session_wndproc(
    hwnd: HWND,
    message: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    match message {
        WM_WTSSESSION_CHANGE => {
            // wParam = 事件类型，lParam = 会话 ID。
            apply_session_event(wparam.0 as u32, lparam.0 as u32);
            LRESULT(0)
        }
        WM_CLOSE => {
            let _ = unsafe { DestroyWindow(hwnd) };
            LRESULT(0)
        }
        WM_DESTROY => {
            unsafe { PostQuitMessage(0) };
            LRESULT(0)
        }
        _ => unsafe { DefWindowProcW(hwnd, message, wparam, lparam) },
    }
}

/// 把一条 WTS 会话事件喂给状态机（消息窗口和 SCM 兜底路径共用，幂等）。
pub fn apply_session_event(event: u32, session_id: u32) {
    let Some(state) = SESSION_STATE.get() else {
        return;
    };
    let mut guard = state
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let event_name = session_event_name(event);

    match event {
        WTS_SESSION_LOGON => {
            guard.logged_on = true;
            guard.locked = false;
            guard.active_session_id = session_id;
        }
        WTS_SESSION_LOGOFF => {
            if guard.active_session_id == session_id {
                guard.logged_on = false;
                guard.locked = false;
            }
        }
        WTS_SESSION_LOCK => {
            guard.locked = true;
            guard.active_session_id = session_id;
        }
        WTS_SESSION_UNLOCK => {
            // 能解锁说明用户已登录。
            guard.logged_on = true;
            guard.locked = false;
            guard.active_session_id = session_id;
        }
        WTS_CONSOLE_CONNECT | WTS_REMOTE_CONNECT => {
            guard.active_session_id = session_id;
        }
        WTS_CONSOLE_DISCONNECT | WTS_REMOTE_DISCONNECT => {
            // 断开不等于注销：仍可能有会话处于 WTSDisconnected，交给枚举确认。
        }
        _ => {}
    }

    // 登录/注销/连接/断开之后重新枚举，避免只靠事件推断导致状态漂移。
    if matches!(
        event,
        WTS_SESSION_LOGON
            | WTS_SESSION_LOGOFF
            | WTS_CONSOLE_CONNECT
            | WTS_CONSOLE_DISCONNECT
            | WTS_REMOTE_CONNECT
            | WTS_REMOTE_DISCONNECT
    ) {
        refresh_from_system(&mut guard, event_name);
    }

    guard.last_event = event_name.to_string();
    tracing::info!(
        event = event_name,
        session_id,
        logged_on = guard.logged_on,
        locked = guard.locked,
        active_session = guard.active_session_id,
        console_session = guard.console_session_id,
        "会话状态更新"
    );
}

/// 用 `WTSEnumerateSessionsW` 修正 `logged_on` / `console_session_id`。
fn refresh_from_system(snapshot: &mut SessionSnapshot, reason: &str) {
    let sessions = enumerate_sessions();
    for (session_id, state, station) in &sessions {
        tracing::debug!(session_id, state, station = station.as_str(), "WTS 会话");
    }

    // 有 Active（正在用）或 Disconnected（已登录但客户端断开）都算"已登录"。
    let logged_on = sessions
        .iter()
        .any(|(_, state, _)| *state == WTSActive.0 || *state == WTSDisconnected.0);
    if logged_on != snapshot.logged_on {
        tracing::info!(reason, logged_on, "登录状态被枚举修正");
    }
    snapshot.logged_on = logged_on;
    if !logged_on {
        // 没人登录时不可能处于"已锁屏的用户会话"。
        snapshot.locked = false;
        snapshot.active_session_id = 0;
    } else if snapshot.active_session_id == 0 {
        // 事件没带会话 ID 时，挑一个已登录的会话填上。
        if let Some((session_id, _, _)) = sessions
            .iter()
            .find(|(_, state, _)| *state == WTSActive.0 || *state == WTSDisconnected.0)
        {
            snapshot.active_session_id = *session_id;
        }
    }

    snapshot.console_session_id = unsafe { WTSGetActiveConsoleSessionId() };
}

/// 返回 `(session_id, connect_state, station_name)`。
fn enumerate_sessions() -> Vec<(u32, i32, String)> {
    let mut result = Vec::new();
    let mut info: *mut WTS_SESSION_INFOW = std::ptr::null_mut();
    let mut count = 0u32;

    if unsafe { WTSEnumerateSessionsW(None, 0, 1, &mut info, &mut count) }.is_err() {
        tracing::warn!("WTSEnumerateSessionsW 失败，会话状态可能不准确");
        return result;
    }
    if info.is_null() {
        return result;
    }

    for session in unsafe { std::slice::from_raw_parts(info, count as usize) } {
        let station = if session.pWinStationName.is_null() {
            String::new()
        } else {
            unsafe { session.pWinStationName.to_string() }.unwrap_or_default()
        };
        result.push((session.SessionId, session.State.0, station));
    }
    unsafe { WTSFreeMemory(info as *mut c_void) };
    result
}

fn session_event_name(event: u32) -> &'static str {
    match event {
        WTS_SESSION_LOGON => "SESSION_LOGON",
        WTS_SESSION_LOGOFF => "SESSION_LOGOFF",
        WTS_SESSION_LOCK => "SESSION_LOCK",
        WTS_SESSION_UNLOCK => "SESSION_UNLOCK",
        WTS_CONSOLE_CONNECT => "CONSOLE_CONNECT",
        WTS_CONSOLE_DISCONNECT => "CONSOLE_DISCONNECT",
        WTS_REMOTE_CONNECT => "REMOTE_CONNECT",
        WTS_REMOTE_DISCONNECT => "REMOTE_DISCONNECT",
        other => {
            // 其余事件（AUTO_RECONNECT/CLIENT_FAILURE 等）不参与状态机，只打日志。
            let _ = other;
            "OTHER"
        }
    }
}
