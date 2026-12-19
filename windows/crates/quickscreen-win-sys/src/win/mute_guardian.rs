//! Native Windows crash-safe audio mute guardian (`IAudioEndpointVolume`,
//! per-PID `ISimpleAudioVolume`, `mute_guard.json` persistence, and detached
//! `--restore-mute-watchdog <pid>` process watchdog).

use std::os::windows::process::CommandExt;
use std::path::PathBuf;
use std::sync::Mutex;

use quickscreen_win_kit::AudioBackendError;
use windows::core::{Interface, GUID};
use windows::Win32::Foundation::{CloseHandle, STILL_ACTIVE};
use windows::Win32::Media::Audio::Endpoints::IAudioEndpointVolume;
use windows::Win32::Media::Audio::{
    eConsole, eRender, IAudioSessionControl2, IAudioSessionManager2, IMMDevice,
    IMMDeviceEnumerator, ISimpleAudioVolume, MMDeviceEnumerator,
};
use windows::Win32::System::Com::{
    CoCreateInstance, CoInitializeEx, CoUninitialize, CLSCTX_ALL, COINIT_MULTITHREADED,
};
use windows::Win32::System::Threading::{
    GetCurrentProcessId, GetExitCodeProcess, OpenProcess, WaitForSingleObject, INFINITE,
    PROCESS_QUERY_LIMITED_INFORMATION, PROCESS_SYNCHRONIZE,
};

use crate::mute_state::{
    clear_mute_guard_record, default_mute_guard_path, recover_stale_mute_with,
    write_mute_guard_record, MuteGuardRecord, MuteRecoveryOutcome,
};

const CREATE_NO_WINDOW: u32 = 0x0800_0000;

/// Crash-safe Windows local audio mute controller.
///
/// - For system-wide casting: snapshots `IAudioEndpointVolume::GetMute()`, writes
///   `%LOCALAPPDATA%\QuickScreen\mute_guard.json`, spawns `--restore-mute-watchdog <pid>`,
///   and restores ONLY if the user was not already muted.
/// - For `AppWindow` casting: mutes only the target PID's audio session via `ISimpleAudioVolume`,
///   preserving original per-app mute state.
pub struct WinMuteGuardian {
    guard_path: PathBuf,
    state: Mutex<ActiveMuteState>,
}

#[derive(Debug, Default)]
struct ActiveMuteState {
    record: Option<MuteGuardRecord>,
    watchdog: Option<std::process::Child>,
}

impl WinMuteGuardian {
    pub fn new() -> Self {
        Self::with_guard_path(default_mute_guard_path())
    }

    pub fn with_guard_path(guard_path: PathBuf) -> Self {
        Self {
            guard_path,
            state: Mutex::new(ActiveMuteState::default()),
        }
    }

    pub fn set_system_muted(&self, mute: bool) -> Result<(), AudioBackendError> {
        self.set_guard(None, mute)
    }

    pub fn set_process_muted(&self, pid: u32, mute: bool) -> Result<(), AudioBackendError> {
        self.set_guard(Some(pid), mute)
    }

    // Only one capture scope is active. Persist the exact endpoint before changing it.
    fn set_guard(&self, target: Option<u32>, mute: bool) -> Result<(), AudioBackendError> {
        let mut state = self.state.lock().unwrap();
        if let Some(current) = &state.record {
            if !mute && current.target_process_pid != target { return Ok(()); }
            if mute && current.target_process_pid == target { return Ok(()); }
            self.restore_locked(&mut state)?;
        }
        if !mute { return Ok(()); }
        let endpoint = endpoint_id()?;
        let previous = match target {
            Some(pid) => get_pid_session_mute(&endpoint, pid)?,
            None => get_endpoint_mute(&endpoint)?,
        };
        if previous { return Ok(()); }
        let owner = unsafe { GetCurrentProcessId() };
        let record = MuteGuardRecord::new(owner, false, Some(endpoint.clone()), target);
        let io_error = |e: std::io::Error| AudioBackendError::MuteControlFailed(e.to_string());
        let running = match state.watchdog.as_mut() {
            Some(child) => child.try_wait().map_err(io_error)?.is_none(),
            None => false,
        };
        if !running {
            state.watchdog = Some(spawn_restore_mute_watchdog(owner).map_err(io_error)?);
        }
        write_mute_guard_record(&self.guard_path, &record).map_err(io_error)?;
        state.record = Some(record);
        let result = match target {
            Some(pid) => set_pid_session_mute(&endpoint, pid, true),
            None => set_endpoint_mute(&endpoint, true),
        };
        if result.is_err() { let _ = self.restore_locked(&mut state); }
        result
    }

    fn restore_locked(&self, state: &mut ActiveMuteState) -> Result<(), AudioBackendError> {
        if let Some(record) = &state.record {
            restore_record(record)?;
            clear_mute_guard_record(&self.guard_path)
                .map_err(|e| AudioBackendError::MuteControlFailed(e.to_string()))?;
            state.record = None;
        }
        Ok(())
    }

    pub fn restore_all(&self) {
        let _ = self.restore_locked(&mut self.state.lock().unwrap());
    }
}

impl Default for WinMuteGuardian {
    fn default() -> Self {
        Self::new()
    }
}

impl Drop for WinMuteGuardian {
    fn drop(&mut self) {
        self.restore_all();
    }
}

/// Entrypoint for `QuickScreen.exe --restore-mute-watchdog <parent_pid>`.
///
/// Waits for `parent_pid` to exit (`OpenProcess(PROCESS_SYNCHRONIZE)` + `WaitForSingleObject`),
/// then checks `%LOCALAPPDATA%\QuickScreen\mute_guard.json` and restores local audio if the parent
/// died without cleaning up (never unmuting if the user had already muted prior to casting).
pub fn run_mute_watchdog(parent_pid: u32) {
    unsafe {
        if let Ok(handle) = OpenProcess(PROCESS_SYNCHRONIZE, false, parent_pid) {
            let _ = WaitForSingleObject(handle, INFINITE);
            let _ = CloseHandle(handle);
        }
    }

    let path = default_mute_guard_path();
    // A new application instance may have replaced the record in the meantime.
    let _ = recover_stale_mute_with(&path, false, |pid| pid != parent_pid, restore_record);
}

fn restore_record(record: &MuteGuardRecord) -> Result<(), AudioBackendError> {
    let Some(id) = record.endpoint_id.as_deref().filter(|id| *id != "default") else {
        return Err(AudioBackendError::MuteControlFailed("Unknown original endpoint".into()));
    };
    if let Some(pid) = record.target_process_pid {
        if is_process_alive(pid) { set_pid_session_mute(id, pid, false)?; }
        Ok(())
    } else {
        set_endpoint_mute(id, false)
    }
}

pub fn recover_stale_mute_on_startup() -> Result<MuteRecoveryOutcome, String> {
    recover_stale_mute_with(&default_mute_guard_path(), false, is_process_alive, restore_record)
}

fn spawn_restore_mute_watchdog(current_pid: u32) -> std::io::Result<std::process::Child> {
    std::process::Command::new(std::env::current_exe()?)
        .arg("--restore-mute-watchdog")
        .arg(current_pid.to_string())
        .creation_flags(CREATE_NO_WINDOW)
        .spawn()
}

fn is_process_alive(pid: u32) -> bool {
    unsafe {
        let Ok(handle) = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid) else {
            return false;
        };
        let mut exit_code: u32 = 0;
        let ok = GetExitCodeProcess(handle, &mut exit_code).is_ok();
        let _ = CloseHandle(handle);
        ok && exit_code == STILL_ACTIVE.0 as u32
    }
}

fn endpoint_id() -> Result<String, AudioBackendError> {
    with_render_device(None, |device| unsafe {
        let raw = device.GetId().map_err(|e| AudioBackendError::MuteControlFailed(e.to_string()))?;
        let id = raw.to_string();
        windows::Win32::System::Com::CoTaskMemFree(Some(raw.0.cast()));
        id.map_err(|e| AudioBackendError::MuteControlFailed(e.to_string()))
    })
}

fn with_render_device<T, F>(endpoint: Option<&str>, f: F) -> Result<T, AudioBackendError>
where
    F: FnOnce(&IMMDevice) -> Result<T, AudioBackendError>,
{
    let com_inited = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED).is_ok() };
    let res = (|| unsafe {
        let enumerator: IMMDeviceEnumerator =
            CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL).map_err(|e| {
                AudioBackendError::MuteControlFailed(format!("MMDeviceEnumerator: {e}"))
            })?;
        let device = match endpoint {
            Some(id) => enumerator.GetDevice(&windows::core::HSTRING::from(id)),
            None => enumerator.GetDefaultAudioEndpoint(eRender, eConsole),
        }
            .map_err(|e| {
                AudioBackendError::MuteControlFailed(format!("GetDefaultAudioEndpoint: {e}"))
            })?;
        f(&device)
    })();
    if com_inited {
        unsafe { CoUninitialize() };
    }
    res
}

fn get_endpoint_mute(id: &str) -> Result<bool, AudioBackendError> {
    with_render_device(Some(id), |device| unsafe {
        let vol: IAudioEndpointVolume = device
            .Activate(CLSCTX_ALL, None)
            .map_err(|e| AudioBackendError::MuteControlFailed(format!("Activate EndpointVol: {e}")))?;
        let muted = vol
            .GetMute()
            .map_err(|e| AudioBackendError::MuteControlFailed(format!("GetMute: {e}")))?;
        Ok(muted.as_bool())
    })
}

fn set_endpoint_mute(id: &str, muted: bool) -> Result<(), AudioBackendError> {
    with_render_device(Some(id), |device| unsafe {
        let vol: IAudioEndpointVolume = device
            .Activate(CLSCTX_ALL, None)
            .map_err(|e| AudioBackendError::MuteControlFailed(format!("Activate EndpointVol: {e}")))?;
        vol.SetMute(muted, &GUID::zeroed())
            .map_err(|e| AudioBackendError::MuteControlFailed(format!("SetMute: {e}")))?;
        Ok(())
    })
}

fn get_pid_session_mute(id: &str, target_pid: u32) -> Result<bool, AudioBackendError> {
    with_render_device(Some(id), |device| unsafe {
        let mgr: IAudioSessionManager2 = device.Activate(CLSCTX_ALL, None).map_err(|e| {
            AudioBackendError::MuteControlFailed(format!("Activate SessionManager2: {e}"))
        })?;
        let enumerator = mgr.GetSessionEnumerator().map_err(|e| {
            AudioBackendError::MuteControlFailed(format!("GetSessionEnumerator: {e}"))
        })?;
        let count = enumerator.GetCount().unwrap_or(0);
        for i in 0..count {
            let Ok(ctrl) = enumerator.GetSession(i) else {
                continue;
            };
            let Ok(ctrl2) = ctrl.cast::<IAudioSessionControl2>() else {
                continue;
            };
            if ctrl2.GetProcessId().unwrap_or(0) == target_pid {
                if let Ok(vol) = ctrl.cast::<ISimpleAudioVolume>() {
                    if let Ok(m) = vol.GetMute() {
                        return Ok(m.as_bool());
                    }
                }
            }
        }
        Err(AudioBackendError::MuteControlFailed("No active application audio session".into()))
    })
}

fn set_pid_session_mute(id: &str, target_pid: u32, muted: bool) -> Result<(), AudioBackendError> {
    with_render_device(Some(id), |device| unsafe {
        let mgr: IAudioSessionManager2 = device.Activate(CLSCTX_ALL, None).map_err(|e| {
            AudioBackendError::MuteControlFailed(format!("Activate SessionManager2: {e}"))
        })?;
        let enumerator = mgr.GetSessionEnumerator().map_err(|e| {
            AudioBackendError::MuteControlFailed(format!("GetSessionEnumerator: {e}"))
        })?;
        let count = enumerator.GetCount().unwrap_or(0);
        for i in 0..count {
            let Ok(ctrl) = enumerator.GetSession(i) else {
                continue;
            };
            let Ok(ctrl2) = ctrl.cast::<IAudioSessionControl2>() else {
                continue;
            };
            if ctrl2.GetProcessId().unwrap_or(0) == target_pid {
                if let Ok(vol) = ctrl.cast::<ISimpleAudioVolume>() {
                    vol.SetMute(muted, &GUID::zeroed())
                        .map_err(|e| AudioBackendError::MuteControlFailed(e.to_string()))?;
                    return Ok(());
                }
            }
        }
        Ok(())
    })
}
