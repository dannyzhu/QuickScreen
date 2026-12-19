//! Native Windows power & session lock monitor using a hidden message-only window (`HWND_MESSAGE`).
//!
//! Listens for:
//! - `WM_POWERBROADCAST` (`PBT_APMSUSPEND`) -> [`SystemPowerEvent::WillSleep`]
//! - `WM_WTSSESSION_CHANGE` (`WTS_SESSION_LOCK`) -> [`SystemPowerEvent::ScreenLocked`]

use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;

use quickscreen_win_kit::{PowerEventCallback, SystemPowerEvent, SystemPowerMonitor};
use windows::core::PCWSTR;
use windows::Win32::Foundation::{HWND, LPARAM, LRESULT, WPARAM};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::System::RemoteDesktop::{
    WTSRegisterSessionNotification, WTSUnRegisterSessionNotification, NOTIFY_FOR_THIS_SESSION,
};
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DefWindowProcW, DestroyWindow, DispatchMessageW, GetMessageW,
    GetWindowLongPtrW, PostMessageW, PostQuitMessage, RegisterClassW, SetWindowLongPtrW,
    TranslateMessage, GWLP_USERDATA, HWND_MESSAGE, MSG, PBT_APMSUSPEND, WINDOW_EX_STYLE,
    WINDOW_STYLE, WM_CLOSE, WM_DESTROY, WM_POWERBROADCAST, WM_WTSSESSION_CHANGE, WNDCLASSW,
    WTS_SESSION_LOCK,
};

struct RunningMonitor {
    hwnd_raw: isize,
    thread: JoinHandle<()>,
}

/// Native Windows `SystemPowerMonitor` backed by a Win32 message-only window.
pub struct WinPowerMonitor {
    inner: Mutex<Option<RunningMonitor>>,
}

impl WinPowerMonitor {
    pub fn new() -> Self {
        Self {
            inner: Mutex::new(None),
        }
    }
}

impl Default for WinPowerMonitor {
    fn default() -> Self {
        Self::new()
    }
}

impl Drop for WinPowerMonitor {
    fn drop(&mut self) {
        self.stop();
    }
}

impl SystemPowerMonitor for WinPowerMonitor {
    fn start(&self, on_event: PowerEventCallback) -> Result<(), String> {
        self.stop();

        let (ready_tx, ready_rx) = std::sync::mpsc::channel::<Result<isize, String>>();

        let thread = std::thread::Builder::new()
            .name("quickscreen-power-monitor".to_string())
            .spawn(move || {
                run_message_loop(on_event, ready_tx);
            })
            .map_err(|e| format!("spawn power monitor thread: {e}"))?;

        match ready_rx.recv() {
            Ok(Ok(hwnd_raw)) => {
                *self.inner.lock().unwrap() = Some(RunningMonitor { hwnd_raw, thread });
                Ok(())
            }
            Ok(Err(err)) => {
                let _ = thread.join();
                Err(err)
            }
            Err(_) => {
                let _ = thread.join();
                Err("power monitor thread exited before initialization".to_string())
            }
        }
    }

    fn stop(&self) {
        if let Some(running) = self.inner.lock().unwrap().take() {
            let hwnd = HWND(running.hwnd_raw as *mut core::ffi::c_void);
            unsafe {
                let _ = PostMessageW(Some(hwnd), WM_CLOSE, WPARAM(0), LPARAM(0));
            }
            let _ = running.thread.join();
        }
    }
}

fn run_message_loop(
    on_event: PowerEventCallback,
    ready_tx: std::sync::mpsc::Sender<Result<isize, String>>,
) {
    unsafe {
        let hinstance = GetModuleHandleW(None).unwrap_or_default();
        let class_name: Vec<u16> = "QuickScreenPowerMonitorWindow\0".encode_utf16().collect();

        let wc = WNDCLASSW {
            lpfnWndProc: Some(power_wnd_proc),
            hInstance: hinstance.into(),
            lpszClassName: PCWSTR(class_name.as_ptr()),
            ..Default::default()
        };
        let _ = RegisterClassW(&wc);

        let hwnd = match CreateWindowExW(
            WINDOW_EX_STYLE(0),
            PCWSTR(class_name.as_ptr()),
            PCWSTR(class_name.as_ptr()),
            WINDOW_STYLE(0),
            0,
            0,
            0,
            0,
            Some(HWND_MESSAGE),
            None,
            Some(hinstance.into()),
            None,
        ) {
            Ok(h) if !h.is_invalid() => h,
            Ok(_) => {
                let _ = ready_tx.send(Err("CreateWindowExW returned null HWND".to_string()));
                return;
            }
            Err(e) => {
                let _ = ready_tx.send(Err(format!("CreateWindowExW failed: {e}")));
                return;
            }
        };

        // Store Arc callback pointer in GWLP_USERDATA
        let cb_box = Box::new(on_event);
        let cb_ptr = Box::into_raw(cb_box);
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, cb_ptr as isize);

        let wts_registered =
            WTSRegisterSessionNotification(hwnd, NOTIFY_FOR_THIS_SESSION).is_ok();

        let _ = ready_tx.send(Ok(hwnd.0 as isize));

        let mut msg = MSG::default();
        while GetMessageW(&mut msg, None, 0, 0).as_bool() {
            let _ = TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }

        if wts_registered {
            let _ = WTSUnRegisterSessionNotification(hwnd);
        }

        SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
        drop(Box::from_raw(cb_ptr));
    }
}

unsafe extern "system" fn power_wnd_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    match msg {
        WM_POWERBROADCAST => {
            if wparam.0 as u32 == PBT_APMSUSPEND {
                dispatch_power_event(hwnd, SystemPowerEvent::WillSleep);
            }
            LRESULT(1)
        }
        WM_WTSSESSION_CHANGE => {
            if wparam.0 as u32 == WTS_SESSION_LOCK {
                dispatch_power_event(hwnd, SystemPowerEvent::ScreenLocked);
            }
            LRESULT(0)
        }
        WM_CLOSE => {
            let _ = DestroyWindow(hwnd);
            LRESULT(0)
        }
        WM_DESTROY => {
            PostQuitMessage(0);
            LRESULT(0)
        }
        _ => DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}

unsafe fn dispatch_power_event(hwnd: HWND, event: SystemPowerEvent) {
    let raw = GetWindowLongPtrW(hwnd, GWLP_USERDATA);
    if raw != 0 {
        let cb = &*(raw as *const PowerEventCallback);
        let cb_clone: PowerEventCallback = Arc::clone(cb);
        cb_clone(event);
    }
}
