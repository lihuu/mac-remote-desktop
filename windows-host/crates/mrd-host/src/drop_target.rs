//! 拖放落点判定：桌面 / 资源管理器窗口的当前文件夹 / 下载目录。

use std::path::PathBuf;

use mrd_proto::file::FileDropDestinationKind;
use windows::{
    Win32::{
        Foundation::{HWND, POINT},
        System::{
            Com::{
                CLSCTX_ALL, COINIT_APARTMENTTHREADED, CoCreateInstance, CoInitializeEx,
                CoTaskMemFree, CoUninitialize, IServiceProvider,
            },
            Variant::VARIANT,
        },
        UI::{
            Shell::{
                Common::ITEMIDLIST, FOLDERID_Downloads, IFolderView, IPersistFolder2,
                IShellBrowser, IShellFolder, IShellWindows, KNOWN_FOLDER_FLAG,
                SHGetKnownFolderPath, SHGetPathFromIDListW, SID_STopLevelBrowser, ShellWindows,
            },
            WindowsAndMessaging::{
                GA_ROOT, GetAncestor, GetClassNameW, GetShellWindow, WindowFromPoint,
            },
        },
    },
    core::Interface,
};

/// COM 初始化守卫：文件通道跑在 tokio 工作线程上，这些线程默认没初始化 COM。
struct ComGuard {
    needs_uninit: bool,
}

impl ComGuard {
    fn init() -> Self {
        unsafe {
            // S_OK/S_FALSE = 这次调用成功（需要配对 Uninitialize）；
            // RPC_E_CHANGED_MODE = 本线程已经是 MTA，COM 可用但不要 Uninitialize。
            let result = CoInitializeEx(None, COINIT_APARTMENTTHREADED);
            Self {
                needs_uninit: result.is_ok(),
            }
        }
    }
}

impl Drop for ComGuard {
    fn drop(&mut self) {
        if self.needs_uninit {
            unsafe { CoUninitialize() };
        }
    }
}

/// 拖放点落在哪：返回 (目标目录, 类型)。返回 `None` 表示用下载目录兜底。
pub fn target_at(point: POINT) -> Option<(PathBuf, FileDropDestinationKind)> {
    let _com = ComGuard::init();
    unsafe {
        let child = WindowFromPoint(point);
        if child.is_invalid() {
            return None;
        }
        // WindowFromPoint 给的是最深的子窗口（SysListView32/SysTreeView32…），
        // 必须往上找到顶层窗口才能认出桌面/资源管理器。
        let root = GetAncestor(child, GA_ROOT);
        let hwnd = if root.is_invalid() { child } else { root };
        let class = class_name(hwnd);
        // 桌面窗口：Progman（静态壁纸）/ WorkerW（壁纸动画）/ 桌面列表视图
        if class == "Progman"
            || class == "WorkerW"
            || class == "SHELLDLL_DefView"
            || hwnd == GetShellWindow()
        {
            return desktop_dir().map(|dir| (dir, FileDropDestinationKind::Desktop));
        }
        // 资源管理器窗口：取它当前打开的那个文件夹
        if class == "CabinetWClass" || class == "ExploreWClass" {
            if let Some(folder) = explorer_folder(hwnd) {
                return Some((folder, FileDropDestinationKind::FinderWindow));
            }
        }
        None
    }
}

/// 下载目录（Known Folder，用户改过位置也认得）。
pub fn downloads_dir() -> PathBuf {
    let _com = ComGuard::init();
    unsafe {
        if let Ok(pointer) = SHGetKnownFolderPath(&FOLDERID_Downloads, KNOWN_FOLDER_FLAG(0), None) {
            let text = pointer.to_string().unwrap_or_default();
            CoTaskMemFree(Some(pointer.0 as *const _));
            if !text.is_empty() {
                return PathBuf::from(text);
            }
        }
    }
    std::env::var("USERPROFILE")
        .map(|home| PathBuf::from(home).join("Downloads"))
        .unwrap_or_else(|_| std::env::temp_dir())
}

pub fn desktop_dir() -> Option<PathBuf> {
    let profile = std::env::var("USERPROFILE").ok()?;
    let desktop = std::path::Path::new(&profile).join("Desktop");
    desktop.is_dir().then_some(desktop)
}

/// 顶层窗口（找不到就返回自己）。
fn root_of(hwnd: HWND) -> HWND {
    let root = unsafe { GetAncestor(hwnd, GA_ROOT) };
    if root.is_invalid() { hwnd } else { root }
}

unsafe fn class_name(hwnd: HWND) -> String {
    let mut buffer = [0u16; 64];
    let length = unsafe { GetClassNameW(hwnd, &mut buffer) };
    if length <= 0 {
        return String::new();
    }
    String::from_utf16_lossy(&buffer[..length as usize])
}

/// 用 ShellWindows 找到这个 HWND 对应的资源管理器文件夹。
///
/// 失败（虚拟文件夹、"此电脑"、取不到路径）就返回 `None`，由调用方回落下载目录。
unsafe fn explorer_folder(hwnd: HWND) -> Option<PathBuf> {
    let shell_windows: IShellWindows =
        unsafe { CoCreateInstance(&ShellWindows, None, CLSCTX_ALL) }.ok()?;
    let count = unsafe { shell_windows.Count() }.ok()?;
    tracing::debug!(count, "ShellWindows");
    for index in 0..count {
        let Ok(dispatch) = (unsafe { shell_windows.Item(&VARIANT::from(index)) }) else {
            continue;
        };
        // Explorer 的窗口对象直接实现了 IShellBrowser；取不到就走 IServiceProvider。
        let browser = match dispatch.cast::<IShellBrowser>() {
            Ok(browser) => browser,
            Err(_) => {
                let Ok(provider) = dispatch.cast::<IServiceProvider>() else {
                    tracing::debug!("窗口不是 IServiceProvider");
                    continue;
                };
                match unsafe { provider.QueryService::<IShellBrowser>(&SID_STopLevelBrowser) } {
                    Ok(browser) => browser,
                    Err(error) => {
                        tracing::debug!(%error, "QueryService IShellBrowser 失败");
                        continue;
                    }
                }
            }
        };
        let window = match unsafe { browser.GetWindow() } {
            Ok(window) => window,
            Err(error) => {
                tracing::debug!(%error, "IShellBrowser::GetWindow 失败");
                continue;
            }
        };
        // IShellBrowser::GetWindow 给的不一定是顶层窗口，按顶层比较。
        if root_of(window) != root_of(hwnd) {
            tracing::debug!(?window, ?hwnd, "ShellWindows 窗口不匹配");
            continue;
        }
        let Ok(view) = (unsafe { browser.QueryActiveShellView() }) else {
            continue;
        };
        let Ok(folder_view) = view.cast::<IFolderView>() else {
            continue;
        };
        let Ok(folder) = (unsafe { folder_view.GetFolder::<IShellFolder>() }) else {
            continue;
        };
        let Ok(persist) = folder.cast::<IPersistFolder2>() else {
            continue;
        };
        let Ok(pidl) = (unsafe { persist.GetCurFolder() }) else {
            continue;
        };
        if pidl.is_null() {
            continue;
        }
        let mut buffer = [0u16; 260];
        let ok = unsafe { SHGetPathFromIDListW(pidl, &mut buffer) };
        unsafe { CoTaskMemFree(Some(pidl as *const _)) };
        if ok.as_bool() {
            let text = String::from_utf16_lossy(&buffer);
            let text = text.trim_end_matches('\0').to_string();
            if !text.is_empty() {
                return Some(PathBuf::from(text));
            }
        }
    }
    None
}

/// 诊断：把某个像素点解析成落点，打印结果。
pub fn probe(point: POINT) {
    let _com = ComGuard::init();
    let class = unsafe {
        let child = WindowFromPoint(point);
        if child.is_invalid() {
            String::from("<none>")
        } else {
            let root = GetAncestor(child, GA_ROOT);
            format!(
                "{} < {}",
                class_name(if root.is_invalid() { child } else { root }),
                class_name(child)
            )
        }
    };
    match target_at(point) {
        Some((path, kind)) => println!(
            "({}, {}) window={class} -> {:?} {}",
            point.x,
            point.y,
            kind,
            path.display()
        ),
        None => println!(
            "({}, {}) window={class} -> 下载目录 {}",
            point.x,
            point.y,
            downloads_dir().display()
        ),
    }
}
