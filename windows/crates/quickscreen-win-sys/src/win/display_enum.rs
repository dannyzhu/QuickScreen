//! Native Windows physical display enumeration using `EnumDisplayMonitors`,
//! `GetMonitorInfoW`, `EnumDisplaySettingsExW`, and `DisplayConfigGetDeviceInfo`.

use std::collections::HashMap;
use std::ffi::OsString;
use std::os::windows::ffi::OsStringExt;

use quickscreen_win_kit::{DisplayEnumeratorBackend, PhysicalDisplayInfo};
use windows::core::PCWSTR;
use windows::Win32::Devices::Display::{
    DisplayConfigGetDeviceInfo, GetDisplayConfigBufferSizes, QueryDisplayConfig,
    DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME, DISPLAYCONFIG_DEVICE_INFO_GET_TARGET_NAME,
    DISPLAYCONFIG_MODE_INFO, DISPLAYCONFIG_PATH_INFO, DISPLAYCONFIG_SOURCE_DEVICE_NAME,
    DISPLAYCONFIG_TARGET_DEVICE_NAME, QDC_ONLY_ACTIVE_PATHS,
};
use windows::Win32::Foundation::{LPARAM, RECT, WIN32_ERROR};
use windows::Win32::Graphics::Gdi::{
    EnumDisplayMonitors, EnumDisplaySettingsExW, GetMonitorInfoW, DEVMODEW,
    EDS_RAWMODE, ENUM_CURRENT_SETTINGS, HDC, HMONITOR, MONITORINFOEXW,
};
use windows::Win32::UI::WindowsAndMessaging::MONITORINFOF_PRIMARY;
use windows_core::BOOL;

use crate::vdd_protocol::DisplayModeCandidate;

/// Internal snapshot of an enumerated Windows monitor with its `HMONITOR` handle and GDI name.
#[derive(Debug, Clone)]
pub struct WindowsMonitorRecord {
    pub id: u32,
    pub hmonitor_raw: isize,
    pub pixel_origin: Option<(i32, i32)>,
    pub gdi_device_name: String,
    pub friendly_name: String,
    pub source: Option<windows::Win32::Devices::Display::DISPLAYCONFIG_DEVICE_INFO_HEADER>,
    pub info: PhysicalDisplayInfo,
}

/// Native Windows physical display enumerator.
#[derive(Debug, Default)]
pub struct WinDisplayEnumerator;

impl WinDisplayEnumerator {
    pub fn new() -> Self {
        Self
    }

    /// Enumerates all active Windows monitors including `HMONITOR` handles and GDI device names.
    pub fn enumerate_monitors() -> Vec<WindowsMonitorRecord> {
        let friendly_map = query_friendly_monitor_names();
        let mut raw_monitors: Vec<HMONITOR> = Vec::new();

        unsafe {
            let lparam = LPARAM((&mut raw_monitors as *mut Vec<HMONITOR>) as isize);
            let _ = EnumDisplayMonitors(None, None, Some(enum_monitor_proc), lparam);
        }

        let mut records = Vec::with_capacity(raw_monitors.len());
        for (idx, hmon) in raw_monitors.into_iter().enumerate() {
            if let Some(rec) = inspect_monitor(hmon, idx as u32 + 1, &friendly_map) {
                records.push(rec);
            }
        }

        // Primary monitor first, then deterministic by id
        records.sort_by(|a, b| {
            b.info
                .is_main
                .cmp(&a.info.is_main)
                .then_with(|| a.id.cmp(&b.id))
        });
        records
    }

    /// Resolves a `PhysicalDisplayInfo::id` back to its `WindowsMonitorRecord`.
    pub fn find_monitor_by_id(display_id: u32) -> Option<WindowsMonitorRecord> {
        Self::enumerate_monitors()
            .into_iter()
            .find(|m| m.id == display_id)
    }

    /// Enumerates all supported native `DEVMODEW` modes for a GDI device name (e.g. `\\.\DISPLAY1`).
    pub fn enumerate_display_modes(gdi_device_name: &str) -> Vec<DisplayModeCandidate> {
        let wide: Vec<u16> = gdi_device_name
            .encode_utf16()
            .chain(std::iter::once(0))
            .collect();
        let mut modes = Vec::new();
        let mut mode_idx = 0u32;

        loop {
            let mut dm = DEVMODEW {
                dmSize: std::mem::size_of::<DEVMODEW>() as u16,
                ..Default::default()
            };
            let ok = unsafe {
                EnumDisplaySettingsExW(
                    PCWSTR(wide.as_ptr()),
                    windows::Win32::Graphics::Gdi::ENUM_DISPLAY_SETTINGS_MODE(mode_idx),
                    &mut dm,
                    EDS_RAWMODE,
                )
            };
            if !ok.as_bool() {
                break;
            }
            if dm.dmPelsWidth > 0 && dm.dmPelsHeight > 0 {
                modes.push(DisplayModeCandidate {
                    width: dm.dmPelsWidth,
                    height: dm.dmPelsHeight,
                    refresh_hz: dm.dmDisplayFrequency,
                    bits_per_pixel: dm.dmBitsPerPel,
                });
            }
            mode_idx = mode_idx.saturating_add(1);
            if mode_idx > 4096 {
                break;
            }
        }

        modes
    }
}

impl DisplayEnumeratorBackend for WinDisplayEnumerator {
    fn active_displays(&self) -> Vec<PhysicalDisplayInfo> {
        Self::enumerate_monitors()
            .into_iter()
            .map(|r| r.info)
            .collect()
    }
}

unsafe extern "system" fn enum_monitor_proc(
    hmonitor: HMONITOR,
    _hdc: HDC,
    _rect: *mut RECT,
    lparam: LPARAM,
) -> BOOL {
    let vec_ptr = lparam.0 as *mut Vec<HMONITOR>;
    if !vec_ptr.is_null() {
        (*vec_ptr).push(hmonitor);
    }
    BOOL(1)
}

fn inspect_monitor(
    hmon: HMONITOR,
    fallback_index: u32,
    friendly_map: &HashMap<String, (String, windows::Win32::Devices::Display::DISPLAYCONFIG_DEVICE_INFO_HEADER)>,
) -> Option<WindowsMonitorRecord> {
    let mut info = MONITORINFOEXW::default();
    info.monitorInfo.cbSize = std::mem::size_of::<MONITORINFOEXW>() as u32;

    let ok = unsafe { GetMonitorInfoW(hmon, &mut info.monitorInfo as *mut _ as *mut _) };
    if !ok.as_bool() {
        return None;
    }

    let gdi_name = wide_nul_to_string(&info.szDevice);
    let rc = info.monitorInfo.rcMonitor;
    let logical_w = (rc.right - rc.left).unsigned_abs().max(1);
    let logical_h = (rc.bottom - rc.top).unsigned_abs().max(1);
    let is_main = (info.monitorInfo.dwFlags & MONITORINFOF_PRIMARY) != 0;

    // Query native pixel dimensions via EnumDisplaySettingsExW(ENUM_CURRENT_SETTINGS)
    let wide_dev: Vec<u16> = gdi_name.encode_utf16().chain(std::iter::once(0)).collect();
    let mut dm = DEVMODEW {
        dmSize: std::mem::size_of::<DEVMODEW>() as u16,
        ..Default::default()
    };
    let mut pixel_origin = None;
    let (pixel_w, pixel_h) = if unsafe {
        EnumDisplaySettingsExW(
            PCWSTR(wide_dev.as_ptr()),
            ENUM_CURRENT_SETTINGS,
            &mut dm,
            windows::Win32::Graphics::Gdi::ENUM_DISPLAY_SETTINGS_FLAGS(0),
        )
        .as_bool()
    } && dm.dmPelsWidth > 0
        && dm.dmPelsHeight > 0
    {
        let position = unsafe { dm.Anonymous1.Anonymous2.dmPosition };
        pixel_origin = Some((position.x, position.y));
        (dm.dmPelsWidth, dm.dmPelsHeight)
    } else {
        (logical_w, logical_h)
    };

    let friendly = friendly_map
        .get(&gdi_name)
        .map(|entry| &entry.0)
        .filter(|s| !s.trim().is_empty())
        .cloned()
        .unwrap_or_else(|| {
            if is_main {
                format!("主显示器 {fallback_index} ({pixel_w}×{pixel_h})")
            } else {
                format!("显示器 {fallback_index} ({pixel_w}×{pixel_h})")
            }
        });

    let id = stable_display_id(&gdi_name, fallback_index);

    Some(WindowsMonitorRecord {
        id,
        hmonitor_raw: hmon.0 as isize,
        pixel_origin,
        source: friendly_map.get(&gdi_name).map(|entry| entry.1),
        gdi_device_name: gdi_name,
        friendly_name: friendly.clone(),
        info: PhysicalDisplayInfo {
            id,
            name: friendly,
            width: logical_w,
            height: logical_h,
            pixel_width: pixel_w,
            pixel_height: pixel_h,
            is_main,
        },
    })
}

/// Maps GDI device names (`\\.\DISPLAY1`) -> human-friendly EDID monitor names via DisplayConfig API.
fn query_friendly_monitor_names() -> HashMap<String, (String, windows::Win32::Devices::Display::DISPLAYCONFIG_DEVICE_INFO_HEADER)> {
    let mut map = HashMap::new();
    let mut num_paths = 0u32;
    let mut num_modes = 0u32;

    let rc = unsafe {
        GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &mut num_paths, &mut num_modes)
    };
    if rc != WIN32_ERROR(0) || num_paths == 0 {
        return map;
    }

    let mut paths = vec![DISPLAYCONFIG_PATH_INFO::default(); num_paths as usize];
    let mut modes = vec![DISPLAYCONFIG_MODE_INFO::default(); num_modes as usize];

    let rc = unsafe {
        QueryDisplayConfig(
            QDC_ONLY_ACTIVE_PATHS,
            &mut num_paths,
            paths.as_mut_ptr(),
            &mut num_modes,
            modes.as_mut_ptr(),
            None,
        )
    };
    if rc != WIN32_ERROR(0) {
        return map;
    }

    for path in &paths[..num_paths as usize] {
        let mut src_name = DISPLAYCONFIG_SOURCE_DEVICE_NAME::default();
        src_name.header.r#type = DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME;
        src_name.header.size = std::mem::size_of::<DISPLAYCONFIG_SOURCE_DEVICE_NAME>() as u32;
        src_name.header.adapterId = path.sourceInfo.adapterId;
        src_name.header.id = path.sourceInfo.id;

        if unsafe { DisplayConfigGetDeviceInfo(&mut src_name.header) } != 0 {
            continue;
        }
        let gdi_name = wide_nul_to_string(&src_name.viewGdiDeviceName);
        if gdi_name.is_empty() {
            continue;
        }

        let mut target_name = DISPLAYCONFIG_TARGET_DEVICE_NAME::default();
        target_name.header.r#type = DISPLAYCONFIG_DEVICE_INFO_GET_TARGET_NAME;
        target_name.header.size = std::mem::size_of::<DISPLAYCONFIG_TARGET_DEVICE_NAME>() as u32;
        target_name.header.adapterId = path.targetInfo.adapterId;
        target_name.header.id = path.targetInfo.id;

        if unsafe { DisplayConfigGetDeviceInfo(&mut target_name.header) } != 0 {
            continue;
        }
        let friendly = wide_nul_to_string(&target_name.monitorFriendlyDeviceName);
        map.insert(gdi_name, (friendly, src_name.header));
    }

    map
}

/// Derives a stable non-zero u32 ID from the Windows GDI display device name (e.g. `\\.\DISPLAY1` -> `1`).
pub fn stable_display_id(gdi_device_name: &str, fallback: u32) -> u32 {
    let digits: String = gdi_device_name
        .chars()
        .rev()
        .take_while(|c| c.is_ascii_digit())
        .collect::<String>()
        .chars()
        .rev()
        .collect();
    if let Ok(parsed) = digits.parse::<u32>() {
        if parsed > 0 {
            return parsed;
        }
    }
    fallback.max(1)
}

pub(crate) fn wide_nul_to_string(buf: &[u16]) -> String {
    let len = buf.iter().position(|&c| c == 0).unwrap_or(buf.len());
    OsString::from_wide(&buf[..len])
        .to_string_lossy()
        .into_owned()
}
