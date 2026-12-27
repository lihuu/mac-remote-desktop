//! 显示器控制：识别 VDD 虚拟屏、设置分辨率/主屏/DPI。
//!
//! 目标：主控端（Mac，Retina）连上来时，把 **虚拟屏** 调到它的像素尺寸，
//! 物理显示器保持自己的分辨率完全不动。做法是：
//! 1. 需要的新分辨率不在 VDD 的模式列表里时，写 `vdd_settings.xml` 并重启虚拟显示设备；
//! 2. `ChangeDisplaySettingsEx` 只作用于 VDD 这一个设备；
//! 3. 把 VDD 设为主屏（任务栏/新窗口落在远端），物理屏仍是扩展屏，分辨率不变；
//! 4. 按主控端 `backingScaleFactor` 设置该屏的 DPI 缩放（Retina → 200%）。
//!
//! 断开后由上层调用 [`restore_primary`] 把主屏还给物理显示器。

use std::mem::size_of;
use std::path::Path;
use std::time::{Duration, Instant};

use anyhow::{Context, Result, bail};
use windows::Win32::Devices::DeviceAndDriverInstallation::{
    DIGCF_PRESENT, GUID_DEVCLASS_DISPLAY, GUID_DEVCLASS_MONITOR, SP_DEVINFO_DATA,
    SetupDiDestroyDeviceInfoList, SetupDiEnumDeviceInfo, SetupDiGetClassDevsW,
    SetupDiGetDeviceInstanceIdW,
};
use windows::Win32::Devices::Display::{
    DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME, DISPLAYCONFIG_DEVICE_INFO_HEADER,
    DISPLAYCONFIG_DEVICE_INFO_TYPE, DISPLAYCONFIG_MODE_INFO, DISPLAYCONFIG_PATH_INFO,
    DISPLAYCONFIG_SOURCE_DEVICE_NAME, DisplayConfigGetDeviceInfo, DisplayConfigSetDeviceInfo,
    GetDisplayConfigBufferSizes, QDC_ONLY_ACTIVE_PATHS, QueryDisplayConfig, SDC_ALLOW_CHANGES,
    SDC_APPLY, SDC_SAVE_TO_DATABASE, SDC_TOPOLOGY_CLONE, SDC_TOPOLOGY_EXTEND,
    SDC_USE_SUPPLIED_DISPLAY_CONFIG, SetDisplayConfig,
};
use windows::Win32::Foundation::{LPARAM, LUID, POINT, POINTL, RECT};
use windows::Win32::Graphics::Gdi::{
    CDS_SET_PRIMARY, CDS_TYPE, CDS_UPDATEREGISTRY, ChangeDisplaySettingsExW, DEVMODEW,
    DISP_CHANGE_SUCCESSFUL, DISPLAY_DEVICEW, DM_DISPLAYFREQUENCY, DM_PELSHEIGHT, DM_PELSWIDTH,
    DM_POSITION, ENUM_CURRENT_SETTINGS, ENUM_DISPLAY_SETTINGS_MODE, EnumDisplayDevicesW,
    EnumDisplayMonitors, EnumDisplaySettingsW, GetMonitorInfoW, HDC, HMONITOR,
    MONITOR_DEFAULTTONEAREST, MONITORINFO, MONITORINFOEXW, MonitorFromPoint,
};
use windows::Win32::UI::HiDpi::{GetDpiForMonitor, MDT_EFFECTIVE_DPI};
use windows::core::{BOOL, PCWSTR};

/// VDD 的配置文件路径（驱动写死）。
const VDD_CONFIG_DIR: &str = r"C:\VirtualDisplayDriver";
/// 内置的 VDD 配置模板（MIT，来自 Virtual-Display-Driver 26.12.3 的示例）。
const VDD_TEMPLATE: &str = include_str!("../assets/vdd_settings.xml");

#[derive(Debug, Clone)]
pub struct DisplayInfo {
    pub device: String,
    pub adapter: String,
    pub monitor: String,
    pub width: u32,
    pub height: u32,
    pub hz: u32,
    pub primary: bool,
    pub left: i32,
    pub top: i32,
    /// 有效 DPI（96 = 100%）。
    pub dpi: u32,
}

impl DisplayInfo {
    pub fn is_virtual(&self) -> bool {
        let adapter = self.adapter.to_ascii_lowercase();
        let monitor = self.monitor.to_ascii_lowercase();
        // VDD 在交互会话里是「Generic Monitor (VDD by MTT)」；
        // 在非交互会话（SSH/session 0）里退化成老式的 `WinDisc` 设备，
        // 且 adapter/monitor 字符串都是空的，只能靠设备名认。
        self.device.eq_ignore_ascii_case("WinDisc")
            || adapter.contains("virtual display")
            || monitor.contains("virtual display")
            || adapter.contains("mttvdd")
            || monitor.contains("mttvdd")
            || adapter.contains("vdd by mtt")
            || monitor.contains("vdd by mtt")
    }

    /// 非交互会话（session 0）里 VDD 会退化成 `WinDisc` 占位设备：
    /// 能枚举出标准模式列表，但读不到真实的显卡/监视器名字，改了配置也看不出效果。
    pub fn is_placeholder(&self) -> bool {
        self.adapter.is_empty() && self.monitor.is_empty()
    }
}

/// 枚举当前会话的所有显示器。
pub fn enumerate_displays() -> Vec<DisplayInfo> {
    let mut handles: Vec<HMONITOR> = Vec::new();
    unsafe {
        let _ = EnumDisplayMonitors(
            None,
            None,
            Some(collect_monitor),
            LPARAM(&mut handles as *mut Vec<HMONITOR> as isize),
        );
    }

    let adapters = adapter_names();
    let mut result = Vec::new();
    for hmonitor in handles {
        let mut info = MONITORINFOEXW::default();
        info.monitorInfo.cbSize = size_of::<MONITORINFOEXW>() as u32;
        if !unsafe { GetMonitorInfoW(hmonitor, &mut info.monitorInfo as *mut MONITORINFO) }
            .as_bool()
        {
            continue;
        }
        let device = wide_to_string(&info.szDevice);
        if device.is_empty() {
            continue;
        }
        let primary = info.monitorInfo.dwFlags & 1 != 0; // MONITORINFOF_PRIMARY

        let mut monitor_device = DISPLAY_DEVICEW {
            cb: size_of::<DISPLAY_DEVICEW>() as u32,
            ..Default::default()
        };
        let monitor_name = if unsafe {
            EnumDisplayDevicesW(PCWSTR(info.szDevice.as_ptr()), 0, &mut monitor_device, 0)
        }
        .as_bool()
        {
            wide_to_string(&monitor_device.DeviceString)
        } else {
            String::new()
        };

        let mut dev_mode = DEVMODEW::default();
        dev_mode.dmSize = size_of::<DEVMODEW>() as u16;
        let (width, height, hz) = if unsafe {
            EnumDisplaySettingsW(
                PCWSTR(info.szDevice.as_ptr()),
                ENUM_CURRENT_SETTINGS,
                &mut dev_mode,
            )
        }
        .as_bool()
        {
            (
                dev_mode.dmPelsWidth,
                dev_mode.dmPelsHeight,
                dev_mode.dmDisplayFrequency,
            )
        } else {
            (
                (info.monitorInfo.rcMonitor.right - info.monitorInfo.rcMonitor.left) as u32,
                (info.monitorInfo.rcMonitor.bottom - info.monitorInfo.rcMonitor.top) as u32,
                0,
            )
        };

        let mut dpi_x = 96u32;
        let mut dpi_y = 96u32;
        let _ = unsafe { GetDpiForMonitor(hmonitor, MDT_EFFECTIVE_DPI, &mut dpi_x, &mut dpi_y) };

        result.push(DisplayInfo {
            device: device.clone(),
            adapter: adapters.get(&device).cloned().unwrap_or_default(),
            monitor: monitor_name,
            width,
            height,
            hz,
            primary,
            left: info.monitorInfo.rcMonitor.left,
            top: info.monitorInfo.rcMonitor.top,
            dpi: dpi_x,
        });
    }
    result
}

unsafe extern "system" fn collect_monitor(
    hmonitor: HMONITOR,
    _hdc: HDC,
    _rect: *mut RECT,
    data: LPARAM,
) -> BOOL {
    let handles = unsafe { &mut *(data.0 as *mut Vec<HMONITOR>) };
    handles.push(hmonitor);
    BOOL(1)
}

/// `\.\DISPLAYn` → 显卡适配器名字。
fn adapter_names() -> std::collections::HashMap<String, String> {
    let mut result = std::collections::HashMap::new();
    let mut index = 0u32;
    loop {
        let mut device = DISPLAY_DEVICEW {
            cb: size_of::<DISPLAY_DEVICEW>() as u32,
            ..Default::default()
        };
        if !unsafe { EnumDisplayDevicesW(PCWSTR::null(), index, &mut device, 0) }.as_bool() {
            break;
        }
        index += 1;
        result.insert(
            wide_to_string(&device.DeviceName),
            wide_to_string(&device.DeviceString),
        );
    }
    result
}

/// 把当前会话的显示器拓扑写进日志（方便远程排查分辨率/DPI 是否真的生效）。
pub fn log_topology(stage: &str) {
    for info in enumerate_displays() {
        tracing::info!(
            stage,
            device = %info.device,
            width = info.width,
            height = info.height,
            hz = info.hz,
            dpi = info.dpi,
            percent = info.dpi * 100 / 96,
            primary = info.primary,
            virtual_display = info.is_virtual(),
            placeholder = info.is_placeholder(),
            left = info.left,
            top = info.top,
            adapter = %info.adapter,
            monitor = %info.monitor,
            "显示器"
        );
    }
}

/// 找到 VDD 虚拟屏（当前会话可见时）。
/// 非交互会话里只有 `WinDisc` 占位设备，改不了它的分辨率/位置，
/// 所以这里直接跳过，让调用方按「看不见 VDD」处理。
pub fn find_virtual_display() -> Option<DisplayInfo> {
    enumerate_displays()
        .into_iter()
        .find(|display| display.is_virtual() && !display.is_placeholder())
}

/// 物理显示器（用于恢复主屏）。若当前主屏就是 VDD，选第一块非虚拟屏。
pub fn physical_primary_device() -> Option<String> {
    let displays = enumerate_displays();
    if let Some(primary) = displays
        .iter()
        .find(|display| display.primary && !display.is_virtual())
    {
        return Some(primary.device.clone());
    }
    displays
        .iter()
        .find(|display| !display.is_virtual())
        .map(|display| display.device.clone())
}

/// 确保 VDD 提供指定分辨率。
///
/// VDD 只在设备启动时读 `vdd_settings.xml`，而且 Windows 按监视器实例缓存 EDID，
/// 所以流程是：
/// 1. 当前会话看得见 VDD 且已经支持该模式 → 什么都不做（避免每次连接都重置显示器）；
/// 2. 配置文件里已经有该分辨率、但当前会话看不到 VDD（SSH/session 0）→ 认为就绪；
/// 3. 否则写配置 + 重启适配器；还不够就把监视器 devnode 摘掉重新扫描。
pub fn ensure_mode(width: u32, height: u32, hz: u32) -> Result<()> {
    let visible = find_virtual_display();
    let mode_supported_now = visible
        .as_ref()
        .is_some_and(|display| mode_supported(&display.device, width, height, hz));
    if mode_supported_now {
        return Ok(());
    }

    let configured = settings_has_mode(width, height, hz);
    if configured && visible.is_none() {
        // SSH/session 0 里看不到 VDD 的真实监视器（只有 WinDisc 兜底），没法验证；
        // 配置已经写好了，留给桌面会话生效。
        tracing::info!(width, height, "VDD 配置已包含该分辨率（当前会话看不到虚拟屏，跳过验证）");
        return Ok(());
    }

    if !configured {
        write_settings(width, height, hz)?;
    }
    // 摘监视器之前先把主屏还给物理屏，别让桌面留在即将被移除的屏上。
    if visible.as_ref().is_some_and(|display| display.primary) {
        if let Some(physical) = physical_primary_device() {
            if let Err(error) = restore_primary(&physical) {
                tracing::warn!(%error, "临时把主屏还给物理显示器失败");
            }
        }
    }

    restart_virtual_device()?;
    if wait_for_mode(width, height, hz, Duration::from_secs(8)) {
        return Ok(());
    }

    tracing::warn!(width, height, "重启适配器后仍没有该模式，重新枚举 VDD 监视器");
    reenumerate_virtual_monitor()?;
    if wait_for_mode(width, height, hz, Duration::from_secs(15)) {
        return Ok(());
    }
    if find_virtual_display().is_none() {
        bail!("重新枚举后虚拟显示器没有出现");
    }
    bail!("VDD 没有出现 {width}x{height}@{hz} 模式")
}

/// 轮询等待 VDD 提供指定模式。
fn wait_for_mode(width: u32, height: u32, hz: u32, timeout: Duration) -> bool {
    let deadline = Instant::now() + timeout;
    while Instant::now() < deadline {
        if let Some(display) = find_virtual_display() {
            if mode_supported(&display.device, width, height, hz) {
                return true;
            }
        }
        std::thread::sleep(Duration::from_millis(300));
    }
    false
}

/// 诊断用：强制重写配置并重启驱动（不管当前配置里有没有）。
pub fn force_reload_vdd(width: u32, height: u32, hz: u32) -> Result<()> {
    write_settings(width, height, hz)?;
    restart_virtual_device()?;
    if wait_for_mode(width, height, hz, Duration::from_secs(8)) {
        tracing::info!(width, height, hz, "重启适配器后模式已生效");
        return Ok(());
    }
    tracing::warn!("重启适配器后仍没有该模式，重新枚举 VDD 监视器");
    reenumerate_virtual_monitor()?;
    if wait_for_mode(width, height, hz, Duration::from_secs(15)) {
        tracing::info!(width, height, hz, "重新枚举后模式已生效");
        return Ok(());
    }
    if find_virtual_display().is_none() {
        bail!("VDD 监视器没有出现在当前会话（非交互会话看不到，属正常）");
    }
    bail!("VDD 仍然没有 {width}x{height}@{hz} 模式")
}

/// 设置指定显示器的分辨率（只影响这一块屏）。
pub fn set_mode(device: &str, width: u32, height: u32, hz: u32) -> Result<()> {
    let wide: Vec<u16> = device.encode_utf16().chain(std::iter::once(0)).collect();
    let mut dev_mode = DEVMODEW::default();
    dev_mode.dmSize = size_of::<DEVMODEW>() as u16;
    if !unsafe { EnumDisplaySettingsW(PCWSTR(wide.as_ptr()), ENUM_CURRENT_SETTINGS, &mut dev_mode) }
        .as_bool()
    {
        bail!("读取 {device} 当前模式失败");
    }
    dev_mode.dmPelsWidth = width;
    dev_mode.dmPelsHeight = height;
    dev_mode.dmDisplayFrequency = hz;
    dev_mode.dmFields = DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYFREQUENCY;

    let result = unsafe {
        ChangeDisplaySettingsExW(
            PCWSTR(wide.as_ptr()),
            Some(&dev_mode),
            None,
            CDS_UPDATEREGISTRY,
            None,
        )
    };
    if result != DISP_CHANGE_SUCCESSFUL {
        bail!("设置 {device} 为 {width}x{height}@{hz} 失败（代码 {result:?}）");
    }
    Ok(())
}

/// 把指定显示器设为主屏（位置挪到 0,0）。
pub fn set_primary(device: &str) -> Result<()> {
    if is_primary(device) {
        return Ok(());
    }
    let mut errors = Vec::new();
    for strategy in [
        PrimaryStrategy::DisplayConfig,
        PrimaryStrategy::Simple,
        PrimaryStrategy::FullMode,
    ] {
        match set_primary_with(device, strategy) {
            Ok(()) if is_primary(device) => return Ok(()),
            Ok(()) => {
                tracing::warn!(device, ?strategy, "主屏没变，换下一种写法");
                errors.push(format!("{strategy:?}: 返回成功但主屏没变"));
            }
            Err(error) => {
                tracing::warn!(device, ?strategy, %error, "切换主屏失败，换下一种写法");
                errors.push(format!("{strategy:?}: {error}"));
            }
        }
    }
    bail!("把 {device} 设为主屏失败：{}", errors.join("; "))
}

/// 诊断/调试用：指定切换主屏的调用方式。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PrimaryStrategy {
    /// 用 DisplayConfig 提交整份拓扑（主屏 = source 位置在 0,0 的那块），Win11 上才真的生效
    DisplayConfig,
    /// 只设置 dmPosition（老写法，Win11 上常常返回成功但不变）
    Simple,
    /// 连分辨率/刷新率一起填，部分驱动只认这种
    FullMode,
}

pub fn set_primary_with(device: &str, strategy: PrimaryStrategy) -> Result<()> {
    if strategy == PrimaryStrategy::DisplayConfig {
        return set_primary_via_display_config(device);
    }
    let wide: Vec<u16> = device.encode_utf16().chain(std::iter::once(0)).collect();
    let mut dev_mode = DEVMODEW::default();
    dev_mode.dmSize = size_of::<DEVMODEW>() as u16;
    if !unsafe { EnumDisplaySettingsW(PCWSTR(wide.as_ptr()), ENUM_CURRENT_SETTINGS, &mut dev_mode) }
        .as_bool()
    {
        bail!("读取 {device} 当前模式失败");
    }
    let (width, height, hz) = (dev_mode.dmPelsWidth, dev_mode.dmPelsHeight, dev_mode.dmDisplayFrequency);
    dev_mode.Anonymous1.Anonymous2.dmPosition = POINTL { x: 0, y: 0 };
    dev_mode.dmFields = match strategy {
        // 上面已经提前返回，这里不会出现
        PrimaryStrategy::DisplayConfig | PrimaryStrategy::Simple => DM_POSITION,
        PrimaryStrategy::FullMode => {
            DM_POSITION | DM_PELSHEIGHT | DM_PELSWIDTH | DM_DISPLAYFREQUENCY
        }
    };
    let result = unsafe {
        ChangeDisplaySettingsExW(
            PCWSTR(wide.as_ptr()),
            Some(&dev_mode),
            None,
            CDS_SET_PRIMARY | CDS_UPDATEREGISTRY,
            None,
        )
    };
    // 应用挂起的设置。
    let applied = unsafe { ChangeDisplaySettingsExW(PCWSTR::null(), None, None, CDS_TYPE(0), None) };
    tracing::info!(
        device,
        ?strategy,
        width,
        height,
        hz,
        result = result.0,
        applied = applied.0,
        "切换主屏"
    );
    if result != DISP_CHANGE_SUCCESSFUL {
        bail!("把 {device} 设为主屏失败（代码 {result:?}）");
    }
    Ok(())
}

/// 用 DisplayConfig 提交整份拓扑：主屏 = source 位置在 (0,0) 的那块屏。
///
/// Win11 上 `CDS_SET_PRIMARY` 会返回成功却不生效，这条路才可靠。
fn set_primary_via_display_config(device: &str) -> Result<()> {
    let mut path_count = 0u32;
    let mut mode_count = 0u32;
    let flags = QDC_ONLY_ACTIVE_PATHS;
    let status = unsafe { GetDisplayConfigBufferSizes(flags, &mut path_count, &mut mode_count) };
    if status.0 != 0 {
        bail!("GetDisplayConfigBufferSizes 失败（{status:?}）");
    }
    let mut paths = vec![DISPLAYCONFIG_PATH_INFO::default(); path_count as usize];
    let mut modes = vec![DISPLAYCONFIG_MODE_INFO::default(); mode_count as usize];
    let status = unsafe {
        QueryDisplayConfig(
            flags,
            &mut path_count,
            paths.as_mut_ptr(),
            &mut mode_count,
            modes.as_mut_ptr(),
            None,
        )
    };
    if status.0 != 0 {
        bail!("QueryDisplayConfig 失败（{status:?}）");
    }
    paths.truncate(path_count as usize);
    modes.truncate(mode_count as usize);

    let mut target = None;
    for (index, path) in paths.iter().enumerate() {
        let mut source = DISPLAYCONFIG_SOURCE_DEVICE_NAME::default();
        source.header = DISPLAYCONFIG_DEVICE_INFO_HEADER {
            r#type: DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME,
            size: size_of::<DISPLAYCONFIG_SOURCE_DEVICE_NAME>() as u32,
            adapterId: path.sourceInfo.adapterId,
            id: path.sourceInfo.id,
        };
        if unsafe { DisplayConfigGetDeviceInfo(&mut source.header) } == 0
            && wide_to_string(&source.viewGdiDeviceName) == device
        {
            target = Some(index);
        }
    }
    let Some(target) = target else {
        bail!("DisplayConfig 里找不到 {device}");
    };

    let source_mode = |index: usize| -> Option<usize> {
        let mode_index = unsafe { paths[index].sourceInfo.Anonymous.modeInfoIdx };
        if mode_index == u32::MAX {
            None
        } else {
            Some(mode_index as usize)
        }
    };
    let Some(target_mode) = source_mode(target) else {
        bail!("{device} 没有 source mode 信息");
    };

    // 其余屏按当前从左到右的顺序排在目标屏右边，避免位置重叠。
    let mut others: Vec<usize> = (0..paths.len()).filter(|&i| i != target).collect();
    others.sort_by_key(|&i| match source_mode(i) {
        Some(mode) => unsafe { modes[mode].Anonymous.sourceMode }.position.x,
        None => 0,
    });

    let mut target_source = unsafe { modes[target_mode].Anonymous.sourceMode };
    target_source.position = POINTL { x: 0, y: 0 };
    modes[target_mode].Anonymous.sourceMode = target_source;
    let mut x = target_source.width as i32;
    for index in others {
        if let Some(mode) = source_mode(index) {
            let mut source = unsafe { modes[mode].Anonymous.sourceMode };
            source.position = POINTL { x, y: 0 };
            modes[mode].Anonymous.sourceMode = source;
            x += source.width as i32;
        }
    }

    let status = unsafe {
        SetDisplayConfig(
            Some(&paths),
            Some(&modes),
            SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_SAVE_TO_DATABASE,
        )
    };
    if status != 0 {
        bail!("SetDisplayConfig 失败（代码 {status}）");
    }
    tracing::info!(device, "已用 DisplayConfig 切换主屏");
    Ok(())
}

/// 当前主屏是不是这块设备。
pub fn is_primary(device: &str) -> bool {
    enumerate_displays()
        .into_iter()
        .any(|display| display.device.eq_ignore_ascii_case(device) && display.primary)
}

/// 按绝对百分比设置某个显示器的 DPI 缩放（100/125/…/200）。
///
/// Windows 的接口只接受“相对推荐值”的步进，所以先读推荐值和当前值再换算。
pub fn set_dpi_percent(device: &str, percent: u32) -> Result<()> {
    let Some((adapter_id, source_id)) = find_source(device) else {
        bail!("在 DisplayConfig 里找不到 {device}");
    };

    // 当前实际 DPI（96 = 100%）。
    let Some(display) = enumerate_displays()
        .into_iter()
        .find(|item| item.device == device)
    else {
        bail!("找不到 {device} 的位置");
    };
    let center = POINT {
        x: display.left + (display.width as i32) / 2,
        y: display.top + (display.height as i32) / 2,
    };
    let monitor: HMONITOR = unsafe { MonitorFromPoint(center, MONITOR_DEFAULTTONEAREST) };
    let mut dpi_x = 96u32;
    let mut dpi_y = 96u32;
    let _ = unsafe { GetDpiForMonitor(monitor, MDT_EFFECTIVE_DPI, &mut dpi_x, &mut dpi_y) };
    let current_percent = (dpi_x as f64 / 96.0 * 100.0).round() as i32;

    let mut get = DpiScaleGet {
        header: DISPLAYCONFIG_DEVICE_INFO_HEADER {
            r#type: DISPLAYCONFIG_DEVICE_INFO_TYPE(-3), // DISPLAYCONFIG_SOURCE_DPI_SCALE_GET
            size: size_of::<DpiScaleGet>() as u32,
            adapterId: adapter_id,
            id: source_id,
        },
        min_scale: 0,
        cur_scale: 0,
        max_scale: 0,
    };
    if unsafe { DisplayConfigGetDeviceInfo(&mut get.header) } != 0 {
        bail!("读取 {device} 的 DPI 档位失败");
    }

    // 每一档是 25 个百分点，cur_scale 是相对推荐值的步数。
    let recommended = current_percent - 25 * get.cur_scale;
    let mut relative = ((percent as i32 - recommended) as f64 / 25.0).round() as i32;
    relative = relative.clamp(get.min_scale, get.max_scale);
    if relative == get.cur_scale {
        return Ok(());
    }

    let set = DpiScaleSet {
        header: DISPLAYCONFIG_DEVICE_INFO_HEADER {
            r#type: DISPLAYCONFIG_DEVICE_INFO_TYPE(-4), // DISPLAYCONFIG_SOURCE_DPI_SCALE_SET
            size: size_of::<DpiScaleSet>() as u32,
            adapterId: adapter_id,
            id: source_id,
        },
        scale: relative,
    };
    if unsafe { DisplayConfigSetDeviceInfo(&set.header) } != 0 {
        bail!("设置 {device} 的 DPI 为 {percent}% 失败");
    }
    tracing::info!(device, percent, recommended, relative, "DPI 缩放已设置");
    Ok(())
}

/// 把所有活动显示器设成"复制（镜像）"拓扑：一个桌面，物理屏显示和虚拟屏同一画面。
///
/// `SDC_TOPOLOGY_CLONE` 在 Win11 + IddCx 虚拟屏上会返回 87（参数错误），
/// 所以这里改用显式路径：让两块屏共用**同一个 source**，各自保留自己的 target。
pub fn clone_all() -> Result<()> {
    // 先试官方拓扑开关（带上 ALLOW_CHANGES，让 Windows 自己挑兼容时序）。
    let topology = unsafe {
        SetDisplayConfig(
            None,
            None,
            SDC_TOPOLOGY_CLONE | SDC_APPLY | SDC_ALLOW_CHANGES | SDC_SAVE_TO_DATABASE,
        )
    };
    if topology == 0 {
        tracing::info!("已按 SDC_TOPOLOGY_CLONE 切换为镜像拓扑");
        return Ok(());
    }
    tracing::debug!(code = topology, "SDC_TOPOLOGY_CLONE 不可用，改用手工共享 source");

    let mut path_count = 0u32;
    let mut mode_count = 0u32;
    let flags = QDC_ONLY_ACTIVE_PATHS;
    let status = unsafe { GetDisplayConfigBufferSizes(flags, &mut path_count, &mut mode_count) };
    if status.0 != 0 {
        bail!("GetDisplayConfigBufferSizes 失败（{status:?}）");
    }
    let mut paths = vec![DISPLAYCONFIG_PATH_INFO::default(); path_count as usize];
    let mut modes = vec![DISPLAYCONFIG_MODE_INFO::default(); mode_count as usize];
    let status = unsafe {
        QueryDisplayConfig(
            flags,
            &mut path_count,
            paths.as_mut_ptr(),
            &mut mode_count,
            modes.as_mut_ptr(),
            None,
        )
    };
    if status.0 != 0 {
        bail!("QueryDisplayConfig 失败（{status:?}）");
    }
    paths.truncate(path_count as usize);
    modes.truncate(mode_count as usize);
    if paths.len() < 2 {
        return Ok(()); // 只有一块屏，本来就是"镜像"
    }

    // 以第一块物理屏为源；其它路径全部改成共享它的 source。
    let base = paths[0].sourceInfo;
    for path in paths.iter_mut().skip(1) {
        path.sourceInfo.adapterId = base.adapterId;
        path.sourceInfo.id = base.id;
        path.sourceInfo.Anonymous = base.Anonymous;
    }

    let status = unsafe {
        SetDisplayConfig(
            Some(&paths),
            Some(&modes),
            SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES | SDC_SAVE_TO_DATABASE,
        )
    };
    if status != 0 {
        bail!("SetDisplayConfig(镜像路径) 失败（代码 {status}）");
    }
    tracing::info!("已切换为镜像（复制）显示拓扑");
    Ok(())
}

/// 恢复"扩展"拓扑（退出时把桌面布局还回去）。
pub fn extend_all() -> Result<()> {
    let status = unsafe {
        SetDisplayConfig(
            None,
            None,
            SDC_TOPOLOGY_EXTEND | SDC_APPLY | SDC_SAVE_TO_DATABASE,
        )
    };
    if status != 0 {
        bail!("SetDisplayConfig(扩展) 失败（代码 {status}）");
    }
    tracing::info!("已恢复为扩展显示拓扑");
    Ok(())
}

/// 启用/禁用 VDD 设备（`--vdd on|off`）。
pub fn set_virtual_device_enabled(enabled: bool) -> Result<()> {
    let instance = virtual_adapter_instance()?;
    if enabled {
        run_pnputil(&["/enable-device", &instance])?;
    } else {
        run_pnputil(&["/disable-device", &instance])?;
    }
    Ok(())
}

/// 一键撤销：恢复扩展拓扑 + 物理屏原模式 + 主屏，然后禁用虚拟屏。
pub fn shutdown_virtual_display() -> Result<()> {
    if let Err(error) = extend_all() {
        tracing::warn!(%error, "恢复扩展拓扑失败");
    }
    if let Some(physical) = physical_primary_device() {
        let mode = enumerate_displays()
            .into_iter()
            .find(|item| item.device == physical)
            .map(|item| (item.width, item.height, item.hz));
        if let Some((width, height, hz)) = mode {
            // 先尝试恢复主屏，再禁用虚拟屏（禁用时 Windows 会自动回落到物理屏）。
            let _ = set_mode(&physical, width, height, hz);
        }
        let _ = restore_primary(&physical);
    }
    set_virtual_device_enabled(false)
}

/// 当前是否所有显示器都叠在同一位置、同一尺寸（即镜像）。
pub fn is_cloned() -> bool {
    let displays = enumerate_displays();
    let Some(first) = displays.first() else {
        return false;
    };
    displays.len() > 1
        && displays.iter().all(|display| {
            display.left == first.left
                && display.top == first.top
                && display.width == first.width
                && display.height == first.height
        })
}

/// 把当前主屏还给物理显示器。
pub fn restore_primary(device: &str) -> Result<()> {
    set_primary(device)
}

/// 列出显示器支持的所有模式（去重后按面积排序）。
pub fn supported_modes(device: &str) -> Vec<(u32, u32, u32)> {
    let wide: Vec<u16> = device.encode_utf16().chain(std::iter::once(0)).collect();
    let mut modes = Vec::new();
    let mut index = 0u32;
    loop {
        let mut dev_mode = DEVMODEW::default();
        dev_mode.dmSize = size_of::<DEVMODEW>() as u16;
        if !unsafe {
            EnumDisplaySettingsW(
                PCWSTR(wide.as_ptr()),
                ENUM_DISPLAY_SETTINGS_MODE(index),
                &mut dev_mode,
            )
        }
        .as_bool()
        {
            break;
        }
        index += 1;
        let mode = (
            dev_mode.dmPelsWidth,
            dev_mode.dmPelsHeight,
            dev_mode.dmDisplayFrequency,
        );
        if !modes.contains(&mode) {
            modes.push(mode);
        }
    }
    modes.sort_by_key(|(w, h, hz)| (w * h, *hz));
    modes
}

fn mode_supported(device: &str, width: u32, height: u32, hz: u32) -> bool {
    let wide: Vec<u16> = device.encode_utf16().chain(std::iter::once(0)).collect();
    let mut index = 0u32;
    loop {
        let mut dev_mode = DEVMODEW::default();
        dev_mode.dmSize = size_of::<DEVMODEW>() as u16;
        if !unsafe {
            EnumDisplaySettingsW(
                PCWSTR(wide.as_ptr()),
                ENUM_DISPLAY_SETTINGS_MODE(index),
                &mut dev_mode,
            )
        }
        .as_bool()
        {
            return false;
        }
        index += 1;
        if dev_mode.dmPelsWidth == width
            && dev_mode.dmPelsHeight == height
            && (hz == 0 || dev_mode.dmDisplayFrequency == hz)
        {
            return true;
        }
    }
}

fn find_source(device: &str) -> Option<(LUID, u32)> {
    let mut path_count = 0u32;
    let mut mode_count = 0u32;
    if unsafe {
        GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &mut path_count, &mut mode_count)
    }
    .0 != 0
    {
        return None;
    }
    let mut paths = vec![DISPLAYCONFIG_PATH_INFO::default(); path_count as usize];
    let mut modes = vec![DISPLAYCONFIG_MODE_INFO::default(); mode_count as usize];
    if unsafe {
        QueryDisplayConfig(
            QDC_ONLY_ACTIVE_PATHS,
            &mut path_count,
            paths.as_mut_ptr(),
            &mut mode_count,
            modes.as_mut_ptr(),
            None,
        )
    }
    .0 != 0
    {
        return None;
    }

    for path in paths.iter().take(path_count as usize) {
        let mut source = DISPLAYCONFIG_SOURCE_DEVICE_NAME::default();
        source.header = DISPLAYCONFIG_DEVICE_INFO_HEADER {
            r#type: DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME,
            size: size_of::<DISPLAYCONFIG_SOURCE_DEVICE_NAME>() as u32,
            adapterId: path.sourceInfo.adapterId,
            id: path.sourceInfo.id,
        };
        if unsafe { DisplayConfigGetDeviceInfo(&mut source.header) } == 0 {
            if wide_to_string(&source.viewGdiDeviceName) == device {
                return Some((path.sourceInfo.adapterId, path.sourceInfo.id));
            }
        }
    }
    None
}

/// 现有的 VDD 配置里是否已经包含这个分辨率。
fn settings_has_mode(width: u32, height: u32, hz: u32) -> bool {
    let path = Path::new(VDD_CONFIG_DIR).join("vdd_settings.xml");
    match std::fs::read_to_string(&path) {
        Ok(xml) => xml_has_mode(&xml, width, height, hz),
        Err(_) => false,
    }
}

/// 在 VDD 配置文本里找 `<resolution>` 段 + 全局刷新率（纯函数，便于单测）。
fn xml_has_mode(xml: &str, width: u32, height: u32, hz: u32) -> bool {
    let width_tag = format!("<width>{width}</width>");
    let height_tag = format!("<height>{height}</height>");
    let rate_tag = format!("<g_refresh_rate>{hz}</g_refresh_rate>");
    xml.split("<resolution>")
        .skip(1)
        .any(|block| block.contains(&width_tag) && block.contains(&height_tag))
        && xml.contains(&rate_tag)
}

fn write_settings(width: u32, height: u32, hz: u32) -> Result<()> {
    let xml = render_settings(width, height, hz);
    std::fs::create_dir_all(VDD_CONFIG_DIR)
        .with_context(|| format!("创建 {VDD_CONFIG_DIR} 失败"))?;
    let path = Path::new(VDD_CONFIG_DIR).join("vdd_settings.xml");
    std::fs::write(&path, xml).with_context(|| format!("写入 {} 失败", path.display()))?;
    tracing::info!(width, height, hz, path = %path.display(), "已写入 VDD 分辨率配置");
    Ok(())
}

/// 生成 VDD 配置：保留模板里的其它设置，替换 `resolutions` 和全局刷新率列表。
///
/// VDD 的模式表是「每个分辨率 × 每个全局刷新率」，所以想要的刷新率必须出现在
/// `<global><g_refresh_rate>` 里，只改单分辨率的 `<refresh_rate>` 不够。
fn render_settings(width: u32, height: u32, hz: u32) -> String {
    let main_mode = (width.max(2), height.max(2), hz.clamp(30, 360));
    let mut modes = vec![main_mode];
    for fallback in [(1920, 1080, 60), (2560, 1440, 60), (3840, 2160, 60)] {
        if !modes.iter().any(|(w, h, _)| *w == fallback.0 && *h == fallback.1) {
            modes.push(fallback);
        }
    }

    // 刷新率列表：目标刷新率排最前，其余常用值兜底。
    let mut rates = vec![main_mode.2];
    for rate in [60, 90, 120, 144, 160, 165, 240] {
        if !rates.contains(&rate) {
            rates.push(rate);
        }
    }

    let mut block = String::from("    <resolutions>\n");
    for (w, h, refresh) in modes {
        block.push_str("        <resolution>\n");
        block.push_str(&format!("            <width>{w}</width>\n"));
        block.push_str(&format!("            <height>{h}</height>\n"));
        block.push_str(&format!(
            "            <refresh_rate>{refresh}</refresh_rate>\n"
        ));
        block.push_str("        </resolution>\n");
    }
    block.push_str("    </resolutions>");

    let mut output = replace_block(VDD_TEMPLATE, "<resolutions>", "</resolutions>", &block);
    let mut global = String::from("    <global>\n");
    for rate in rates {
        global.push_str(&format!(
            "        <g_refresh_rate>{rate}</g_refresh_rate>\n"
        ));
    }
    global.push_str("    </global>");
    output = replace_block(&output, "<global>", "</global>", &global);
    output
}

/// 把 `text` 里 `<start>…<end>` 这一段整体换成 `replacement`。
fn replace_block(text: &str, start_tag: &str, end_tag: &str, replacement: &str) -> String {
    let (Some(start), Some(end)) = (text.find(start_tag), text.find(end_tag)) else {
        return text.to_string();
    };
    let mut output = String::with_capacity(text.len() + replacement.len());
    output.push_str(&text[..start]);
    output.push_str(replacement);
    output.push_str(&text[end + end_tag.len()..]);
    output
}

/// 列出某类设备的实例 ID。
fn device_instances(class_guid: &windows::core::GUID) -> Result<Vec<String>> {
    unsafe {
        let devices = SetupDiGetClassDevsW(Some(class_guid), PCWSTR::null(), None, DIGCF_PRESENT)
            .context("枚举设备失败")?;
        let mut result = Vec::new();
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
            let mut buffer = [0u16; 256];
            let mut required = 0u32;
            if SetupDiGetDeviceInstanceIdW(devices, &info, Some(&mut buffer), Some(&mut required))
                .is_err()
            {
                continue;
            }
            result.push(wide_to_string(&buffer));
        }
        let _ = SetupDiDestroyDeviceInfoList(devices);
        Ok(result)
    }
}

/// VDD 适配器的实例 ID（`ROOT\DISPLAY\NNNN`）。
fn virtual_adapter_instance() -> Result<String> {
    device_instances(&GUID_DEVCLASS_DISPLAY)?
        .into_iter()
        .find(|instance| instance.to_ascii_uppercase().starts_with(r"ROOT\DISPLAY\"))
        .context("没有找到 VDD 设备（ROOT\\DISPLAY\\*），请先安装 Virtual-Display-Driver")
}

fn run_pnputil(args: &[&str]) -> Result<()> {
    use std::os::windows::process::CommandExt;
    use windows::Win32::System::Threading::CREATE_NO_WINDOW;

    let output = std::process::Command::new(r"C:\Windows\System32\pnputil.exe")
        .args(args)
        // 本进程是 GUI 子系统、没有控制台可继承：不带这个标志 pnputil 会自己弹一个黑框。
        .creation_flags(CREATE_NO_WINDOW.0)
        .output()
        .context("执行 pnputil 失败")?;
    let stdout = String::from_utf8_lossy(&output.stdout);
    if !output.status.success() {
        bail!(
            "pnputil {:?} 失败：{}{}",
            args,
            stdout.trim(),
            String::from_utf8_lossy(&output.stderr).trim()
        );
    }
    tracing::info!(args = ?args, output = %stdout.trim(), "pnputil");
    Ok(())
}

/// 重启虚拟显示适配器，让驱动重新读 `vdd_settings.xml`。
///
/// 实测 `DIF_PROPERTYCHANGE`（DICS_PROPCHANGE）不够：驱动不会重新生成监视器/EDID。
/// `pnputil /restart-device` 才是「设备管理器里禁用再启用」的等价操作。
fn restart_virtual_device() -> Result<()> {
    let instance = virtual_adapter_instance()?;
    run_pnputil(&["/restart-device", &instance])?;
    tracing::info!(%instance, "VDD 适配器已重启");
    Ok(())
}

/// 把 VDD 的监视器 devnode 摘掉再重新扫描。
///
/// Windows 会按监视器实例缓存 EDID；改了分辨率配置后，只有让监视器重新枚举
/// 才能看到新的模式表。
fn reenumerate_virtual_monitor() -> Result<()> {
    let monitors = device_instances(&GUID_DEVCLASS_MONITOR).unwrap_or_default();
    let Some(instance) = monitors
        .iter()
        .find(|instance| instance.to_ascii_uppercase().starts_with(r"DISPLAY\MTT"))
    else {
        return Ok(());
    };
    let instance = instance.clone();
    run_pnputil(&["/remove-device", &instance])?;
    run_pnputil(&["/scan-devices"])?;
    tracing::info!(%instance, "VDD 监视器已重新枚举");
    Ok(())
}

#[repr(C)]
struct DpiScaleGet {
    header: DISPLAYCONFIG_DEVICE_INFO_HEADER,
    min_scale: i32,
    cur_scale: i32,
    max_scale: i32,
}

#[repr(C)]
struct DpiScaleSet {
    header: DISPLAYCONFIG_DEVICE_INFO_HEADER,
    scale: i32,
}

fn wide_to_string(buffer: &[u16]) -> String {
    let end = buffer.iter().position(|&c| c == 0).unwrap_or(buffer.len());
    String::from_utf16_lossy(&buffer[..end])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rendered_settings_keep_other_sections_and_add_mode() {
        let xml = render_settings(3024, 1964, 60);
        assert!(xml.contains("<width>3024</width>"));
        assert!(xml.contains("<height>1964</height>"));
        assert!(xml.contains("<width>1920</width>"));
        assert!(xml.contains("<monitors>"));
        assert!(xml.contains("<cursor>"));
        // 只保留一段 resolutions。
        assert_eq!(xml.matches("<resolutions>").count(), 1);
        assert_eq!(xml.matches("</resolutions>").count(), 1);
    }

    #[test]
    fn xml_has_mode_matches_exact_resolution() {
        let xml = render_settings(3024, 1964, 60);
        assert!(xml_has_mode(&xml, 3024, 1964, 60));
        assert!(xml_has_mode(&xml, 1920, 1080, 60));
        assert!(!xml_has_mode(&xml, 3024, 1080, 60));
        assert!(!xml_has_mode("", 3024, 1964, 60));
    }

    #[test]
    fn render_settings_keeps_requested_refresh_rate() {
        let xml = render_settings(3840, 2160, 160);
        assert!(xml_has_mode(&xml, 3840, 2160, 160));
        assert!(xml.contains("<g_refresh_rate>160</g_refresh_rate>"));
        // 单个分辨率只保留目标刷新率，模式表靠全局列表展开。
        assert!(xml.contains("<refresh_rate>160</refresh_rate>"));
        assert_eq!(xml.matches("<global>").count(), 1);
    }

    #[test]
    fn virtual_display_detection_matches_names() {
        let mut display = DisplayInfo {
            device: r"\\.\DISPLAY9".into(),
            adapter: "Virtual Display Driver".into(),
            monitor: String::new(),
            width: 1920,
            height: 1080,
            hz: 60,
            primary: false,
            left: 0,
            top: 0,
            dpi: 96,
        };
        assert!(display.is_virtual());
        display.adapter = "NVIDIA GeForce RTX 4070 Ti".into();
        display.monitor = "MttVDD".into();
        assert!(display.is_virtual());
        // 交互会话里 VDD 的监视器名。
        display.monitor = "Generic Monitor (VDD by MTT)".into();
        assert!(display.is_virtual());
        display.monitor = "DELL U2720Q".into();
        assert!(!display.is_virtual());
        // 非交互会话里的 WinDisc 退化形态。
        display.device = "WinDisc".into();
        assert!(display.is_virtual());
    }
}
