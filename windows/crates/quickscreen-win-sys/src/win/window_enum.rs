//! Native Windows shareable application window enumeration with DWM cloak filtering,
//! `QueryFullProcessImageNameW`, `PrintWindow(PW_RENDERFULLCONTENT)` 320x180 PNG thumbnails,
//! and `SHGetFileInfoW` application icon PNG data URLs.

use std::collections::HashMap;
use std::ffi::OsString;
use std::os::windows::ffi::OsStringExt;
use std::path::Path;

use async_trait::async_trait;
use quickscreen_win_kit::{ShareableWindowInfo, WindowEnumeratorBackend};
use windows::core::{PCWSTR, PWSTR};
use windows::Win32::Foundation::{CloseHandle, HWND, LPARAM, RECT};
use windows::Win32::Graphics::Dwm::{
    DwmGetWindowAttribute, DWMWA_CLOAKED, DWMWA_EXTENDED_FRAME_BOUNDS,
};
use windows::Win32::Graphics::Gdi::{
    CreateCompatibleBitmap, CreateCompatibleDC, DeleteDC, DeleteObject, GetDC, GetDIBits,
    ReleaseDC, SelectObject, BITMAPINFO, BITMAPINFOHEADER, BI_RGB, DIB_RGB_COLORS, HBITMAP,
};
use windows::Win32::Storage::Xps::{PrintWindow, PRINT_WINDOW_FLAGS};
use windows::Win32::System::Threading::{
    GetCurrentProcessId, OpenProcess, QueryFullProcessImageNameW, PROCESS_NAME_FORMAT,
    PROCESS_QUERY_LIMITED_INFORMATION,
};
use windows::Win32::UI::Shell::{SHGetFileInfoW, SHFILEINFOW, SHGFI_ICON, SHGFI_LARGEICON};
use windows::Win32::UI::WindowsAndMessaging::{
    DestroyIcon, DrawIconEx, EnumWindows, GetWindowLongW, GetWindowRect, GetWindowTextLengthW,
    GetWindowTextW, GetWindowThreadProcessId, IsIconic, IsWindowVisible, DI_NORMAL, GWL_EXSTYLE,
    WS_EX_TOOLWINDOW,
};
use windows_core::BOOL;

use crate::nal_annexb::scale_bgra_bilinear;
use crate::png_encode::bgra_to_png_data_url;

const THUMB_WIDTH: u32 = 320;
const THUMB_HEIGHT: u32 = 180;
const ICON_SIZE: u32 = 32;
/// `PW_RENDERFULLCONTENT` (0x00000002) captures DirectComposition / Chromium / Electron windows cleanly.
const PW_RENDERFULLCONTENT_FLAG: u32 = 0x0000_0002;

/// Native Windows shareable window enumerator.
#[derive(Debug, Default)]
pub struct WinWindowEnumerator;

impl WinWindowEnumerator {
    pub fn new() -> Self {
        Self
    }

    pub fn enumerate_sync() -> Vec<ShareableWindowInfo> {
        let own_pid = unsafe { GetCurrentProcessId() };
        let mut hwnds: Vec<HWND> = Vec::new();
        unsafe {
            let lparam = LPARAM((&mut hwnds as *mut Vec<HWND>) as isize);
            let _ = EnumWindows(Some(enum_window_proc), lparam);
        }

        let mut icon_cache: HashMap<String, Option<String>> = HashMap::new();
        let mut results = Vec::new();

        for hwnd in hwnds {
            if let Some(info) = inspect_window(hwnd, own_pid, &mut icon_cache) {
                results.push(info);
            }
        }

        results
    }
}

#[async_trait]
impl WindowEnumeratorBackend for WinWindowEnumerator {
    async fn active_windows(&self) -> Vec<ShareableWindowInfo> {
        tokio::task::spawn_blocking(Self::enumerate_sync)
            .await
            .unwrap_or_default()
    }
}

unsafe extern "system" fn enum_window_proc(hwnd: HWND, lparam: LPARAM) -> BOOL {
    let vec_ptr = lparam.0 as *mut Vec<HWND>;
    if !vec_ptr.is_null() {
        (*vec_ptr).push(hwnd);
    }
    BOOL(1)
}

fn inspect_window(
    hwnd: HWND,
    own_pid: u32,
    icon_cache: &mut HashMap<String, Option<String>>,
) -> Option<ShareableWindowInfo> {
    unsafe {
        if !IsWindowVisible(hwnd).as_bool() {
            return None;
        }
        if IsIconic(hwnd).as_bool() {
            return None;
        }

        // Filter out WS_EX_TOOLWINDOW (floating palettes, tooltips, overlays)
        let ex_style = GetWindowLongW(hwnd, GWL_EXSTYLE) as u32;
        if (ex_style & WS_EX_TOOLWINDOW.0) != 0 {
            return None;
        }

        // Filter out DWM-cloaked UWP / virtual desktop background windows
        let mut cloaked: u32 = 0;
        let cloaked_res = DwmGetWindowAttribute(
            hwnd,
            DWMWA_CLOAKED,
            &mut cloaked as *mut u32 as *mut core::ffi::c_void,
            std::mem::size_of::<u32>() as u32,
        );
        if cloaked_res.is_ok() && cloaked != 0 {
            return None;
        }

        // Filter out QuickScreen's own process windows
        let mut pid: u32 = 0;
        GetWindowThreadProcessId(hwnd, Some(&mut pid));
        if pid == 0 || pid == own_pid {
            return None;
        }

        // Window title
        let title_len = GetWindowTextLengthW(hwnd);
        if title_len <= 0 {
            return None;
        }
        let mut title_buf = vec![0u16; (title_len + 1) as usize];
        let copied = GetWindowTextW(hwnd, &mut title_buf);
        if copied <= 0 {
            return None;
        }
        let title = OsString::from_wide(&title_buf[..copied as usize])
            .to_string_lossy()
            .trim()
            .to_string();
        if title.is_empty() {
            return None;
        }

        // Extended frame bounds (fallback to GetWindowRect)
        let mut rect = RECT::default();
        let bounds_ok = DwmGetWindowAttribute(
            hwnd,
            DWMWA_EXTENDED_FRAME_BOUNDS,
            &mut rect as *mut RECT as *mut core::ffi::c_void,
            std::mem::size_of::<RECT>() as u32,
        )
        .is_ok();
        if !bounds_ok {
            let _ = GetWindowRect(hwnd, &mut rect);
        }

        let width = (rect.right - rect.left).max(0) as u32;
        let height = (rect.bottom - rect.top).max(0) as u32;
        if width < 64 || height < 64 {
            return None;
        }

        let (exe_path, exe_name, app_name) = query_process_identity(pid);

        let app_icon_data_url = if let Some(path) = exe_path.as_deref() {
            icon_cache
                .entry(path.to_string())
                .or_insert_with(|| extract_exe_icon_data_url(path))
                .clone()
        } else {
            None
        };

        let thumbnail_data_url = capture_window_thumbnail_data_url(hwnd, width, height);

        Some(ShareableWindowInfo {
            id: hwnd.0 as usize as u64,
            title,
            app_name,
            exe_name,
            owning_pid: pid,
            width,
            height,
            is_on_screen: true,
            thumbnail_data_url,
            app_icon_data_url,
        })
    }
}

fn query_process_identity(pid: u32) -> (Option<String>, String, String) {
    unsafe {
        let Ok(handle) = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid) else {
            return (None, format!("pid-{pid}.exe"), format!("应用 ({pid})"));
        };

        let mut buf = vec![0u16; 1024];
        let mut size = buf.len() as u32;
        let ok = QueryFullProcessImageNameW(
            handle,
            PROCESS_NAME_FORMAT(0),
            PWSTR(buf.as_mut_ptr()),
            &mut size,
        )
        .is_ok();
        let _ = CloseHandle(handle);

        if !ok || size == 0 {
            return (None, format!("pid-{pid}.exe"), format!("应用 ({pid})"));
        }

        let full_path = OsString::from_wide(&buf[..size as usize])
            .to_string_lossy()
            .into_owned();
        let path_obj = Path::new(&full_path);
        let exe_name = path_obj
            .file_name()
            .map(|s| s.to_string_lossy().into_owned())
            .unwrap_or_else(|| format!("pid-{pid}.exe"));
        let app_name = path_obj
            .file_stem()
            .map(|s| s.to_string_lossy().into_owned())
            .unwrap_or_else(|| exe_name.clone());

        (Some(full_path), exe_name, app_name)
    }
}

/// Captures a window via `PrintWindow(PW_RENDERFULLCONTENT)` and scales cleanly into a 320x180 PNG data URL.
fn capture_window_thumbnail_data_url(hwnd: HWND, src_w: u32, src_h: u32) -> Option<String> {
    if src_w == 0 || src_h == 0 {
        return None;
    }

    unsafe {
        let screen_dc = GetDC(None);
        if screen_dc.is_invalid() {
            return None;
        }
        let mem_dc = CreateCompatibleDC(Some(screen_dc));
        if mem_dc.is_invalid() {
            ReleaseDC(None, screen_dc);
            return None;
        }

        let bmp = CreateCompatibleBitmap(screen_dc, src_w as i32, src_h as i32);
        if bmp.is_invalid() {
            let _ = DeleteDC(mem_dc);
            ReleaseDC(None, screen_dc);
            return None;
        }

        let prev = SelectObject(mem_dc, bmp.into());
        let printed = PrintWindow(hwnd, mem_dc, PRINT_WINDOW_FLAGS(PW_RENDERFULLCONTENT_FLAG));

        let result = if printed.as_bool() {
            read_hbitmap_bgra(mem_dc, bmp, src_w, src_h).map(|bgra| {
                let scaled = scale_bgra_bilinear(
                    &bgra,
                    src_w as usize,
                    src_h as usize,
                    (src_w as usize) * 4,
                    THUMB_WIDTH as usize,
                    THUMB_HEIGHT as usize,
                );
                bgra_to_png_data_url(
                    &scaled,
                    THUMB_WIDTH,
                    THUMB_HEIGHT,
                    (THUMB_WIDTH as usize) * 4,
                    false,
                )
            })
        } else {
            None
        };

        SelectObject(mem_dc, prev);
        let _ = DeleteObject(bmp.into());
        let _ = DeleteDC(mem_dc);
        ReleaseDC(None, screen_dc);

        result
    }
}

/// Extracts the application executable icon using `SHGetFileInfoW` and encodes it as a 32x32 PNG data URL.
fn extract_exe_icon_data_url(exe_path: &str) -> Option<String> {
    let wide: Vec<u16> = exe_path.encode_utf16().chain(std::iter::once(0)).collect();
    unsafe {
        let mut sfi = SHFILEINFOW::default();
        let ret = SHGetFileInfoW(
            PCWSTR(wide.as_ptr()),
            windows::Win32::Storage::FileSystem::FILE_FLAGS_AND_ATTRIBUTES(0),
            Some(&mut sfi),
            std::mem::size_of::<SHFILEINFOW>() as u32,
            SHGFI_ICON | SHGFI_LARGEICON,
        );
        if ret == 0 || sfi.hIcon.is_invalid() {
            return None;
        }

        let screen_dc = GetDC(None);
        let mem_dc = CreateCompatibleDC(Some(screen_dc));
        let bmp = CreateCompatibleBitmap(screen_dc, ICON_SIZE as i32, ICON_SIZE as i32);

        let data_url = if !mem_dc.is_invalid() && !bmp.is_invalid() {
            let prev = SelectObject(mem_dc, bmp.into());
            let _ = DrawIconEx(
                mem_dc,
                0,
                0,
                sfi.hIcon,
                ICON_SIZE as i32,
                ICON_SIZE as i32,
                0,
                None,
                DI_NORMAL,
            );
            let url = read_hbitmap_bgra(mem_dc, bmp, ICON_SIZE, ICON_SIZE).map(|bgra| {
                bgra_to_png_data_url(
                    &bgra,
                    ICON_SIZE,
                    ICON_SIZE,
                    (ICON_SIZE as usize) * 4,
                    false,
                )
            });
            SelectObject(mem_dc, prev);
            url
        } else {
            None
        };

        if !bmp.is_invalid() {
            let _ = DeleteObject(bmp.into());
        }
        if !mem_dc.is_invalid() {
            let _ = DeleteDC(mem_dc);
        }
        if !screen_dc.is_invalid() {
            ReleaseDC(None, screen_dc);
        }
        let _ = DestroyIcon(sfi.hIcon);

        data_url
    }
}

unsafe fn read_hbitmap_bgra(
    hdc: windows::Win32::Graphics::Gdi::HDC,
    bmp: HBITMAP,
    width: u32,
    height: u32,
) -> Option<Vec<u8>> {
    let mut bmi = BITMAPINFO {
        bmiHeader: BITMAPINFOHEADER {
            biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
            biWidth: width as i32,
            biHeight: -(height as i32), // top-down DIB
            biPlanes: 1,
            biBitCount: 32,
            biCompression: BI_RGB.0,
            ..Default::default()
        },
        ..Default::default()
    };

    let mut pixels = vec![0u8; (width as usize) * (height as usize) * 4];
    let lines = GetDIBits(
        hdc,
        bmp,
        0,
        height,
        Some(pixels.as_mut_ptr() as *mut core::ffi::c_void),
        &mut bmi,
        DIB_RGB_COLORS,
    );
    if lines == 0 {
        return None;
    }

    // Ensure opaque alpha when PrintWindow leaves alpha bytes at 0
    if pixels.chunks_exact(4).all(|px| px[3] == 0) {
        for px in pixels.chunks_exact_mut(4) {
            px[3] = 255;
        }
    }
    Some(pixels)
}
