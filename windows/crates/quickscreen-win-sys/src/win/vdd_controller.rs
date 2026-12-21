//! Native Windows `IddCx` Virtual Display Driver (VDD) controller and 16:9 display mode manager.
//!
//! - Detects `QuickScreenVDD` / `Virtual-Display-Driver` / `MttVDD` via named pipes
//!   (`\\.\pipe\QuickScreenVddControl` / `\\.\pipe\MTTVirtualDisplayPipe`) and `EnumDisplayDevicesW`.
//! - Hot-plugs / updates / unplugs virtual monitors (`1080p60`, `4k_hidpi`, `4k_2k_hidpi`, `4k60`)
//!   and resolves the resulting `HMONITOR` / `display_id`.
//! - Implements `Mirror` + `Fit16x9` via `ChangeDisplaySettingsExW(..., CDS_FULLSCREEN)` selecting
//!   the highest native 16:9 `DEVMODEW` (zero stretch, restored on teardown), with virtual 16:9
//!   display fallback if VDD is installed.
//! - Launches the bundled `vdd\install-vdd.ps1` installer elevated via `ShellExecuteExW` (`"runas"`).

use std::collections::HashSet;
use std::io::{Read, Write};
use std::path::PathBuf;
use std::sync::Mutex;
use std::time::{Duration, Instant};

use async_trait::async_trait;
use quickscreen_win_kit::{
    VddDriverStatus, VirtualDisplayBackend, VirtualDisplayError, VirtualDisplayHandle,
    VirtualDisplayPreset,
};
use windows::core::PCWSTR;
use windows::Win32::Foundation::{CloseHandle, WAIT_OBJECT_0};
use windows::Win32::Graphics::Gdi::{
    ChangeDisplaySettingsExW, EnumDisplayDevicesW, EnumDisplaySettingsExW, CDS_FULLSCREEN,
    CDS_TYPE, CDS_UPDATEREGISTRY, DEVMODEW, DISPLAY_DEVICEW, DISP_CHANGE_SUCCESSFUL,
    DM_BITSPERPEL, DM_DISPLAYFREQUENCY, DM_PELSHEIGHT, DM_PELSWIDTH, ENUM_CURRENT_SETTINGS,
};
use windows::Win32::System::Pipes::WaitNamedPipeW;
use windows::Win32::System::Threading::{GetExitCodeProcess, WaitForSingleObject};
use windows::Win32::UI::Shell::{
    ShellExecuteExW, SEE_MASK_NOASYNC, SEE_MASK_NOCLOSEPROCESS, SHELLEXECUTEINFOW,
};
use windows::Win32::UI::WindowsAndMessaging::SW_HIDE;

use crate::vdd_protocol::{
    decode_pipe_response, encode_mtt_vdd_pipe_command, encode_pipe_command,
    matches_vdd_device_name, select_best_native_16x9_mode, vdd_preset_params, VddPipeCommand,
    VddPipeResponse, MTT_VDD_PIPE, QUICKSCREEN_VDD_PIPE, VDD_CONTROL_PIPES,
    VDD_INSTALL_SCRIPT_REL_PATH,
};
use crate::vmware::Session as VmwareSession;
use super::vmware_tools::VmwareTools;
use crate::win::display_enum::{wide_nul_to_string, WinDisplayEnumerator};

#[derive(Debug, Clone)]
struct SavedPhysicalDisplayMode {
    gdi_device_name: String,
    physical_display_id: u32,
}

#[derive(Debug, Default)]
struct VddInternalState {
    active_handle: Option<VirtualDisplayHandle>,
    active_vdd_index: Option<u32>,
    active_vdd_pipe: Option<&'static str>,
    saved_physical_mode: Option<SavedPhysicalDisplayMode>,
    vmware: Option<(VmwareTools, VmwareSession)>,
}

/// Native Windows IddCx Virtual Display Driver & 16:9 Mirror Mode controller.
pub struct WinVirtualDisplayBackend {
    state: Mutex<VddInternalState>,
}

impl WinVirtualDisplayBackend {
    pub fn new() -> Self {
        Self {
            state: Mutex::new(VddInternalState::default()),
        }
    }

    /// Probes the system for an installed IddCx Virtual Display Driver.
    pub fn detect_driver_status() -> VddDriverStatus {
        // 1. Check QuickScreen custom JSON control pipe
        if is_pipe_available(QUICKSCREEN_VDD_PIPE) {
            match send_pipe_command(QUICKSCREEN_VDD_PIPE, &VddPipeCommand::Status) {
                Ok(resp) if resp.ok => {
                    return VddDriverStatus::Installed {
                        version: resp.version.unwrap_or_else(|| "1.0.0".to_string()),
                    };
                }
                _ => {
                    return VddDriverStatus::Installed {
                        version: "1.0.0".to_string(),
                    };
                }
            }
        }

        // 2. Check MttVDD (`Virtual-Display-Driver 26.12.3`) control pipe without sending JSON
        if is_pipe_available(MTT_VDD_PIPE) {
            return VddDriverStatus::Installed {
                version: "MttVDD 26.12.3".to_string(),
            };
        }

        // A working IddCx pipe takes priority. In Fusion an SVGA guest can
        // instead create a temporary second screen using the existing Tools.
        if VmwareTools::guest() {
            if VmwareTools::locate().is_some() {
                return VddDriverStatus::VmwareTools;
            }
            return VddDriverStatus::Error {
                message: "检测到 VMware 显卡。请在虚拟机安装或更新 VMware Tools 后刷新状态，以免安装额外的副屏驱动。".into(),
            };
        }

        // Creating an IddCx monitor requires a working control pipe, even when GDI sees an adapter.
        if find_installed_vdd_adapter_name().is_some() {
            return VddDriverStatus::Error {
                message: "检测到虚拟显示器，但控制通道未就绪。请先刷新状态，仍不可用时再修复。".into(),
            };
        }

        VddDriverStatus::NotInstalled
    }

    fn active_pipe() -> Option<&'static str> {
        VDD_CONTROL_PIPES
            .iter()
            .copied()
            .find(|&p| is_pipe_available(p))
    }

    fn resolve_vdd_installer_script() -> Option<PathBuf> {
        let mut candidates = Vec::new();
        if let Ok(exe) = std::env::current_exe() {
            if let Some(dir) = exe.parent() {
                candidates.push(dir.join(VDD_INSTALL_SCRIPT_REL_PATH));
                candidates.push(dir.join("resources").join(VDD_INSTALL_SCRIPT_REL_PATH));
            }
        }
        // Never elevate a script found in the working directory or a parent folder.
        candidates.into_iter().find(|p| p.is_file())
    }
}

impl Default for WinVirtualDisplayBackend {
    fn default() -> Self {
        Self::new()
    }
}

impl Drop for WinVirtualDisplayBackend {
    fn drop(&mut self) {
        self.destroy_display();
    }
}

#[async_trait]
impl VirtualDisplayBackend for WinVirtualDisplayBackend {
    fn driver_status(&self) -> VddDriverStatus {
        Self::detect_driver_status()
    }

    fn active_display(&self) -> Option<VirtualDisplayHandle> {
        let st = self.state.lock().unwrap();
        if let Some((tools, session)) = &st.vmware {
            if !session.is_current(tools) { return None; }
        }
        st.active_handle.clone()
    }

    fn is_hardware_mirror_active(&self) -> bool {
        self.state.lock().unwrap().saved_physical_mode.is_some()
    }

    fn mirrored_physical_display_id(&self) -> Option<u32> {
        self.state
            .lock()
            .unwrap()
            .saved_physical_mode
            .as_ref()
            .map(|s| s.physical_display_id)
    }

    fn create_display(
        &self,
        device_id: &str,
        name: &str,
        preset: VirtualDisplayPreset,
    ) -> Result<VirtualDisplayHandle, VirtualDisplayError> {
        self.destroy_display();

        match self.driver_status() {
            VddDriverStatus::NotInstalled => return Err(VirtualDisplayError::DriverNotInstalled),
            VddDriverStatus::Error { message } => {
                return Err(VirtualDisplayError::DriverError(message))
            }
            VddDriverStatus::VmwareTools => {
                let tools = VmwareTools::locate().ok_or(VirtualDisplayError::DriverNotInstalled)?;
                let mut st = self.state.lock().unwrap();
                let session = VmwareSession::start(&tools, (preset.pixel_width(), preset.pixel_height()))?;
                let handle = VirtualDisplayHandle {
                    display_id: session.display_id(),
                    serial_number: session.display_id(),
                    device_id: device_id.to_owned(),
                    preset,
                };
                st.vmware = Some((tools, session));
                st.active_handle = Some(handle.clone());
                return Ok(handle);
            }
            VddDriverStatus::Installed { .. } => {}
        }

        let before_ids: HashSet<u32> = WinDisplayEnumerator::enumerate_monitors()
            .into_iter()
            .map(|m| m.id)
            .collect();

        let (width, height, refresh_hz, scale_percent) = preset_parameters(preset);
        let mut monitor_index = 0u32;
        let used_pipe = Self::active_pipe();

        let Some(pipe) = used_pipe else {
            return Err(VirtualDisplayError::DriverError("虚拟显示驱动控制管道不可用".into()));
        };
        // SETDISPLAYCOUNT controls the whole adapter. Do not take over another app's monitor.
        if pipe == MTT_VDD_PIPE && WinDisplayEnumerator::enumerate_monitors().iter()
            .any(|m| matches_adapter(&m.gdi_device_name, pipe)) {
            return Err(VirtualDisplayError::DriverError("虚拟副屏已被使用".into()));
        }
        {
            if pipe == MTT_VDD_PIPE {
                send_mtt_vdd_command(pipe, "SETDISPLAYCOUNT 1")
                    .map_err(VirtualDisplayError::DriverError)?;
            } else {
                let cmd = VddPipeCommand::AddMonitor {
                    monitor_index: 0,
                    width,
                    height,
                    refresh_hz,
                    scale_percent,
                    label: Some(name.to_string()),
                };
                let resp = send_pipe_command(pipe, &cmd)
                    .map_err(VirtualDisplayError::DriverError)?;
                if !resp.ok {
                    return Err(VirtualDisplayError::DriverError(
                        resp.message
                            .unwrap_or_else(|| "VDD AddMonitor command rejected".to_string()),
                    ));
                }
                monitor_index = resp.monitor_index.unwrap_or(0);
            }
        }

        // Wait up to 5.0s for Windows Display Manager to attach the new HMONITOR
        // (MttVDD reloads the UMDF adapter on SETDISPLAYCOUNT 1).
        let deadline = Instant::now() + Duration::from_millis(5000);
        let mut resolved_monitor: Option<(u32, String)> = None;

        while Instant::now() < deadline {
            let current = WinDisplayEnumerator::enumerate_monitors();
            let mut candidates = current.iter().filter(|m| {
                !before_ids.contains(&m.id) && !m.info.is_main && matches_adapter(&m.gdi_device_name, pipe)
            });
            if let Some(mon) = candidates.next() {
                if candidates.next().is_none() {
                    resolved_monitor = Some((mon.id, mon.gdi_device_name.clone()));
                    break;
                }
            }
            std::thread::sleep(Duration::from_millis(120));
        }

        let Some((display_id, gdi_name)) = resolved_monitor else {
            remove_monitor(pipe, monitor_index);
            return Err(VirtualDisplayError::DriverError("无法确认虚拟副屏身份，已取消创建".into()));
        };

        let preset = if pipe == MTT_VDD_PIPE {
            apply_mtt_mode(&gdi_name, preset).map_err(|error| {
                remove_monitor(pipe, monitor_index);
                error
            })?
        } else {
            preset
        };

        let handle = VirtualDisplayHandle {
            display_id,
            serial_number: monitor_index + 1,
            device_id: device_id.to_string(),
            preset,
        };

        let mut st = self.state.lock().unwrap();
        st.active_handle = Some(handle.clone());
        st.active_vdd_index = Some(monitor_index);
        st.active_vdd_pipe = used_pipe;
        st.saved_physical_mode = None;
        Ok(handle)
    }

    async fn start_hardware_mirror_16x9(
        &self,
        physical_display_id: u32,
        device_id: &str,
        name: &str,
    ) -> Result<VirtualDisplayHandle, VirtualDisplayError> {
        self.destroy_display();

        let monitor = WinDisplayEnumerator::find_monitor_by_id(physical_display_id)
            .ok_or(VirtualDisplayError::DisplayNotFound(physical_display_id))?;

        let modes = WinDisplayEnumerator::enumerate_display_modes(&monitor.gdi_device_name);
        if let Some(best_16x9) = select_best_native_16x9_mode(&modes, None, None) {
            apply_fullscreen_display_mode(
                &monitor.gdi_device_name,
                best_16x9.width,
                best_16x9.height,
                best_16x9.refresh_hz,
                best_16x9.bits_per_pixel,
            )?;

            let preset = if best_16x9.width >= 3840 && best_16x9.height >= 2160 {
                VirtualDisplayPreset::Uhd4k60
            } else {
                VirtualDisplayPreset::Hd1080p60
            };

            let handle = VirtualDisplayHandle {
                display_id: physical_display_id,
                serial_number: physical_display_id,
                device_id: device_id.to_string(),
                preset,
            };

            let mut st = self.state.lock().unwrap();
            st.active_handle = Some(handle.clone());
            st.active_vdd_index = None;
            st.saved_physical_mode = Some(SavedPhysicalDisplayMode {
                gdi_device_name: monitor.gdi_device_name,
                physical_display_id,
            });
            return Ok(handle);
        }

        // Physical display has no native 16:9 mode -> fallback to virtual 16:9 display if VDD is installed
        if matches!(self.driver_status(), VddDriverStatus::Installed { .. }) {
            return self.create_display(device_id, name, VirtualDisplayPreset::Hd1080p60);
        }

        Err(VirtualDisplayError::DisplayModeChangeFailed(format!(
            "显示器 {} 不支持原生 16:9 分辨率模式，且未安装虚拟副屏驱动",
            monitor.friendly_name
        )))
    }

    fn update_preset(&self, preset: VirtualDisplayPreset) -> Result<(), VirtualDisplayError> {
        let (monitor_index, display_id, used_pipe) = {
            let mut st = self.state.lock().unwrap();
            if let Some((tools, session)) = &mut st.vmware {
                if let VirtualDisplayPreset::Matched { width, height, .. } = preset {
                    session.resize(tools, (width, height))?;
                    if let Some(handle) = st.active_handle.as_mut() {
                        handle.preset = preset;
                    }
                    return Ok(());
                }
                if !session.is_current(tools) {
                    return Err(VirtualDisplayError::DisplayNotFound(session.display_id()));
                }
                if st.active_handle.as_ref().map(|h| h.preset) == Some(preset) {
                    return Ok(());
                }
                return Err(VirtualDisplayError::DriverError("请停止投屏后再调整 VMware 副屏清晰度。".into()));
            }
            (
                st.active_vdd_index,
                st.active_handle.as_ref().map(|h| h.display_id),
                st.active_vdd_pipe,
            )
        };

        let Some(index) = monitor_index else {
            return Err(VirtualDisplayError::DriverError(
                "当前没有活动的虚拟副屏".to_string(),
            ));
        };

        let (width, height, refresh_hz, scale_percent) = preset_parameters(preset);
        let mut preset = preset;
        if used_pipe == Some(MTT_VDD_PIPE) {
            let mon = display_id.and_then(WinDisplayEnumerator::find_monitor_by_id)
                .filter(|m| !m.info.is_main && matches_adapter(&m.gdi_device_name, MTT_VDD_PIPE))
                .ok_or(VirtualDisplayError::DisplayNotFound(
                    display_id.unwrap_or(0),
                ))?;
            preset = apply_mtt_mode(&mon.gdi_device_name, preset)?;
        } else if let Some(pipe) = Self::active_pipe() {
            if pipe == QUICKSCREEN_VDD_PIPE {
                let cmd = VddPipeCommand::UpdateMode {
                    monitor_index: index,
                    width,
                    height,
                    refresh_hz,
                    scale_percent,
                };
                let resp =
                    send_pipe_command(pipe, &cmd).map_err(VirtualDisplayError::DriverError)?;
                if !resp.ok {
                    return Err(VirtualDisplayError::DriverError(
                        resp.message
                            .unwrap_or_else(|| "VDD UpdateMode rejected".to_string()),
                    ));
                }
            }
        }

        if let Some(handle) = self.state.lock().unwrap().active_handle.as_mut() {
            handle.preset = preset;
        }
        Ok(())
    }

    fn destroy_display(&self) {
        let (saved_mode, vdd_index, used_pipe) = {
            let mut st = self.state.lock().unwrap();
            st.active_handle = None;
            if let Some((tools, session)) = st.vmware.take() {
                session.restore(&tools);
            }
            (
                st.saved_physical_mode.take(),
                st.active_vdd_index.take(),
                st.active_vdd_pipe.take(),
            )
        };

        // 1. Restore any temporary CDS_FULLSCREEN 16:9 physical display mode
        if let Some(saved) = saved_mode {
            restore_display_mode(&saved.gdi_device_name);
        }

        // 2. Unplug any active virtual monitor via VDD control pipe
        if let Some(index) = vdd_index {
            if let Some(pipe) = used_pipe { remove_monitor(pipe, index); }
        }
    }

    fn launch_driver_installer(&self) -> Result<(), VirtualDisplayError> {
        let script = Self::resolve_vdd_installer_script().ok_or_else(|| {
            VirtualDisplayError::InstallLaunchFailed(format!(
                "未找到虚拟副屏驱动安装脚本（{VDD_INSTALL_SCRIPT_REL_PATH}）"
            ))
        })?;

        let verb: Vec<u16> = "runas\0".encode_utf16().collect();
        let file: Vec<u16> = "powershell.exe\0".encode_utf16().collect();
        let params_str = format!(
            "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"{}\" -Silent -Repair\0",
            script.display()
        );
        let params: Vec<u16> = params_str.encode_utf16().collect();

        let mut sei = SHELLEXECUTEINFOW {
            cbSize: std::mem::size_of::<SHELLEXECUTEINFOW>() as u32,
            fMask: SEE_MASK_NOCLOSEPROCESS | SEE_MASK_NOASYNC,
            lpVerb: PCWSTR(verb.as_ptr()),
            lpFile: PCWSTR(file.as_ptr()),
            lpParameters: PCWSTR(params.as_ptr()),
            nShow: SW_HIDE.0,
            ..Default::default()
        };

        unsafe {
            ShellExecuteExW(&mut sei).map_err(|e| {
                let code = e.code().0 as u32;
                if code == 0x8007_04C7 || code == 1223 {
                    VirtualDisplayError::InstallLaunchFailed(
                        "已取消管理员权限授权 (UAC)，未安装虚拟副屏驱动".to_string(),
                    )
                } else {
                    VirtualDisplayError::InstallLaunchFailed(format!(
                        "无法启动管理员驱动安装程序：{e}"
                    ))
                }
            })?;
        }

        if !sei.hProcess.is_invalid() {
            let wait = unsafe { WaitForSingleObject(sei.hProcess, 120_000) };
            let mut exit_code = 1u32;
            let got_code = unsafe { GetExitCodeProcess(sei.hProcess, &mut exit_code).is_ok() };
            unsafe {
                let _ = CloseHandle(sei.hProcess);
            }
            if wait != WAIT_OBJECT_0 {
                return Err(VirtualDisplayError::InstallLaunchFailed(
                    "虚拟副屏驱动安装超时，请稍后点击「刷新状态」检查结果".to_string(),
                ));
            }
            if !got_code {
                return Err(VirtualDisplayError::DriverError("无法读取驱动安装结果，请刷新状态。".into()));
            }
            if exit_code == 3010 {
                return Err(VirtualDisplayError::DriverError("请重启 Windows 后再使用扩展副屏。".into()));
            }
            if exit_code != 0 {
                let detail = read_vdd_install_log_tail()
                    .unwrap_or_else(|| format!("安装或修复未完成（返回码 {exit_code}）。"));
                return Err(VirtualDisplayError::DriverError(detail));
            }
        } else {
            return Err(VirtualDisplayError::InstallLaunchFailed("未获得安装进程句柄。".into()));
        }

        // Wait briefly for Windows UMDF / IddCx to activate the control pipe after installer exits
        let deadline = Instant::now() + Duration::from_secs(3);
        while Instant::now() < deadline {
            if matches!(Self::detect_driver_status(), VddDriverStatus::Installed { .. }) {
                return Ok(());
            }
            std::thread::sleep(Duration::from_millis(250));
        }

        Err(VirtualDisplayError::DriverError(
            "驱动控制通道尚未就绪，请稍后刷新状态。".into(),
        ))
    }
}

fn is_pipe_available(pipe_name: &str) -> bool {
    let wide: Vec<u16> = pipe_name.encode_utf16().chain(std::iter::once(0)).collect();
    unsafe { WaitNamedPipeW(PCWSTR(wide.as_ptr()), 150).as_bool() }
}

fn send_mtt_vdd_command(pipe_name: &str, cmd: &str) -> Result<(), String> {
    let payload = encode_mtt_vdd_pipe_command(cmd);
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .open(pipe_name)
        .map_err(|e| format!("open MttVDD pipe {pipe_name}: {e}"))?;
    file.write_all(&payload)
        .map_err(|e| format!("write MttVDD pipe {pipe_name}: {e}"))?;
    let _ = file.flush();
    Ok(())
}

fn read_vdd_install_log_tail() -> Option<String> {
    let path = std::env::temp_dir().join("quickscreen-vdd-install.log");
    let raw = std::fs::read_to_string(path).ok()?;
    raw.lines()
        .rev()
        .map(str::trim)
        .find_map(|line| line.split_once("ERROR: ").map(|(_, message)| message.to_owned()))
}

pub(super) fn adapter_identity(gdi_name: &str) -> Option<(String, String)> {
    for index in 0..128 {
        let mut adapter = DISPLAY_DEVICEW {
            cb: std::mem::size_of::<DISPLAY_DEVICEW>() as u32,
            ..Default::default()
        };
        if !unsafe { EnumDisplayDevicesW(PCWSTR::null(), index, &mut adapter, 0) }.as_bool() { break; }
        if wide_nul_to_string(&adapter.DeviceName) != gdi_name { continue; }
        let id = wide_nul_to_string(&adapter.DeviceID).to_ascii_lowercase();
        let name = wide_nul_to_string(&adapter.DeviceString).to_ascii_lowercase();
        return Some((id, name));
    }
    None
}

fn matches_adapter(gdi_name: &str, pipe: &str) -> bool {
    let Some((id, name)) = adapter_identity(gdi_name) else { return false; };
    if pipe == MTT_VDD_PIPE {
        id.starts_with(r"root\mttvdd") || (id.starts_with(r"root\") && name == "virtual display driver")
    } else {
        id.contains("quickscreenvdd") || name.starts_with("quickscreen virtual")
    }
}

fn remove_monitor(pipe: &str, index: u32) {
    if pipe == MTT_VDD_PIPE {
        let _ = send_mtt_vdd_command(pipe, "SETDISPLAYCOUNT 0");
    } else {
        let _ = send_pipe_command(pipe, &VddPipeCommand::RemoveMonitor { monitor_index: index });
    }
}

// The DPI packets are an optional Windows extension. Query support and verify the result.
fn apply_virtual_scale(name: &str, percent: u32) -> Result<(), VirtualDisplayError> {
    use windows::Win32::Devices::Display::{
        DisplayConfigGetDeviceInfo, DisplayConfigSetDeviceInfo, DISPLAYCONFIG_DEVICE_INFO_HEADER as Header,
        DISPLAYCONFIG_DEVICE_INFO_TYPE as Kind,
    };
    #[repr(C)]
    struct ScaleInfo { header: Header, min: i32, current: i32, max: i32 }
    #[repr(C)]
    struct ScaleRequest { header: Header, value: i32 }
    let failure = || VirtualDisplayError::DisplayModeChangeFailed(
        format!("无法在虚拟副屏上应用 {percent}% 缩放，请检查驱动与显示设置")
    );
    let mut header = WinDisplayEnumerator::enumerate_monitors().into_iter()
        .find(|m| m.gdi_device_name == name && !m.info.is_main && matches_adapter(name, MTT_VDD_PIPE))
        .and_then(|m| m.source).ok_or_else(failure)?;
    header.r#type = Kind(-3);
    header.size = std::mem::size_of::<ScaleInfo>() as u32;
    let mut info = ScaleInfo { header, min: 0, current: 0, max: 0 };
    if unsafe { DisplayConfigGetDeviceInfo(&mut info.header) } != 0 { return Err(failure()); }
    let value = crate::vdd_protocol::relative_scale(percent, info.min, info.max).ok_or_else(failure)?;
    if value == info.current { return Ok(()); }
    header.r#type = Kind(-4);
    header.size = std::mem::size_of::<ScaleRequest>() as u32;
    let request = ScaleRequest { header, value };
    if unsafe { DisplayConfigSetDeviceInfo(&request.header) } != 0 ||
       unsafe { DisplayConfigGetDeviceInfo(&mut info.header) } != 0 || info.current != value {
        return Err(failure());
    }
    Ok(())
}

fn preset_parameters(preset: VirtualDisplayPreset) -> (u32, u32, u32, u32) {
    match preset {
        VirtualDisplayPreset::Matched {
            width,
            height,
            hz,
            scale,
        } => (width, height, hz, scale),
        other => vdd_preset_params(other.id()),
    }
}

fn apply_mtt_mode(
    name: &str,
    preset: VirtualDisplayPreset,
) -> Result<VirtualDisplayPreset, VirtualDisplayError> {
    let VirtualDisplayPreset::Matched {
        width,
        height,
        hz,
        scale,
    } = preset
    else {
        let (w, h, rate, dpi) = preset_parameters(preset);
        apply_extended_display_mode(name, w, h, rate, dpi)?;
        return Ok(preset);
    };
    let modes = WinDisplayEnumerator::enumerate_display_modes(name);
    let candidate = crate::vdd_protocol::best_extended_mode(&modes, width, height, hz);
    let (w, h, rate) = candidate
        .map(|m| (m.width, m.height, m.refresh_hz))
        .unwrap_or((width, height, hz));
    let scale = match apply_extended_display_mode(name, w, h, rate, scale) {
        Ok(()) => scale,
        Err(_) if scale != 100 => {
            apply_extended_display_mode(name, w, h, rate, 100)?;
            100
        }
        Err(error) => return Err(error),
    };
    let actual = WinDisplayEnumerator::enumerate_monitors()
        .into_iter()
        .find(|m| {
            m.gdi_device_name == name && !m.info.is_main && matches_adapter(name, MTT_VDD_PIPE)
        })
        .ok_or_else(|| VirtualDisplayError::DriverError("虚拟副屏已断开".into()))?;
    if (actual.info.pixel_width, actual.info.pixel_height) != (w, h) {
        return Err(VirtualDisplayError::DriverError(
            "虚拟副屏尺寸未生效，请选择较低档位".into(),
        ));
    }
    Ok(VirtualDisplayPreset::Matched {
        width: w,
        height: h,
        hz: hz.min(rate),
        scale,
    })
}

fn apply_extended_display_mode(
    gdi_device_name: &str,
    width: u32,
    height: u32,
    refresh_hz: u32,
    scale_percent: u32,
) -> Result<(), VirtualDisplayError> {
    let wide: Vec<u16> = gdi_device_name
        .encode_utf16()
        .chain(std::iter::once(0))
        .collect();

    let mut dm = DEVMODEW {
        dmSize: std::mem::size_of::<DEVMODEW>() as u16,
        ..Default::default()
    };
    unsafe {
        let _ = EnumDisplaySettingsExW(
            PCWSTR(wide.as_ptr()),
            ENUM_CURRENT_SETTINGS,
            &mut dm,
            windows::Win32::Graphics::Gdi::ENUM_DISPLAY_SETTINGS_FLAGS(0),
        );
    }

    dm.dmPelsWidth = width;
    dm.dmPelsHeight = height;
    dm.dmBitsPerPel = 32;
    dm.dmDisplayFrequency = refresh_hz;
    dm.dmFields = DM_PELSWIDTH | DM_PELSHEIGHT | DM_BITSPERPEL | DM_DISPLAYFREQUENCY;

    let rc = unsafe {
        ChangeDisplaySettingsExW(
            PCWSTR(wide.as_ptr()),
            Some(&dm),
            None,
            CDS_UPDATEREGISTRY,
            None,
        )
    };
    if rc != DISP_CHANGE_SUCCESSFUL {
        return Err(VirtualDisplayError::DisplayModeChangeFailed(format!(
            "ChangeDisplaySettingsExW({gdi_device_name}, {width}x{height}@{refresh_hz}Hz) returned {}",
            rc.0
        )));
    }
    apply_virtual_scale(gdi_device_name, scale_percent)
}

fn send_pipe_command(pipe_name: &str, cmd: &VddPipeCommand) -> Result<VddPipeResponse, String> {
    let payload = encode_pipe_command(cmd)?;
    let mut file = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .open(pipe_name)
        .map_err(|e| format!("open VDD pipe {pipe_name}: {e}"))?;

    file.write_all(&payload)
        .map_err(|e| format!("write VDD pipe {pipe_name}: {e}"))?;
    file.flush()
        .map_err(|e| format!("flush VDD pipe {pipe_name}: {e}"))?;

    let mut resp_buf = [0u8; 4096];
    let n = file
        .read(&mut resp_buf)
        .map_err(|e| format!("read VDD pipe {pipe_name}: {e}"))?;
    decode_pipe_response(&resp_buf[..n])
}

fn find_installed_vdd_adapter_name() -> Option<String> {
    let mut dev_idx = 0u32;
    loop {
        let mut dd = DISPLAY_DEVICEW {
            cb: std::mem::size_of::<DISPLAY_DEVICEW>() as u32,
            ..Default::default()
        };
        let ok = unsafe { EnumDisplayDevicesW(PCWSTR::null(), dev_idx, &mut dd, 0) };
        if !ok.as_bool() {
            break;
        }
        let dev_string = wide_nul_to_string(&dd.DeviceString);
        let dev_id = wide_nul_to_string(&dd.DeviceID);
        if matches_vdd_device_name(&dev_string) || matches_vdd_device_name(&dev_id) {
            return Some(dev_string);
        }
        dev_idx = dev_idx.saturating_add(1);
        if dev_idx > 64 {
            break;
        }
    }

    // Also check active monitor friendly names
    WinDisplayEnumerator::enumerate_monitors()
        .into_iter()
        .find(|m| matches_vdd_device_name(&m.friendly_name))
        .map(|m| m.friendly_name)
}

fn apply_fullscreen_display_mode(
    gdi_device_name: &str,
    width: u32,
    height: u32,
    refresh_hz: u32,
    bpp: u32,
) -> Result<(), VirtualDisplayError> {
    let wide: Vec<u16> = gdi_device_name
        .encode_utf16()
        .chain(std::iter::once(0))
        .collect();

    let mut dm = DEVMODEW {
        dmSize: std::mem::size_of::<DEVMODEW>() as u16,
        ..Default::default()
    };
    unsafe {
        let _ = EnumDisplaySettingsExW(
            PCWSTR(wide.as_ptr()),
            ENUM_CURRENT_SETTINGS,
            &mut dm,
            windows::Win32::Graphics::Gdi::ENUM_DISPLAY_SETTINGS_FLAGS(0),
        );
    }

    dm.dmPelsWidth = width;
    dm.dmPelsHeight = height;
    dm.dmBitsPerPel = bpp;
    dm.dmDisplayFrequency = refresh_hz;
    dm.dmFields = DM_PELSWIDTH | DM_PELSHEIGHT | DM_BITSPERPEL | DM_DISPLAYFREQUENCY;

    let rc = unsafe {
        ChangeDisplaySettingsExW(
            PCWSTR(wide.as_ptr()),
            Some(&dm),
            None,
            CDS_FULLSCREEN,
            None,
        )
    };
    if rc != DISP_CHANGE_SUCCESSFUL {
        return Err(VirtualDisplayError::DisplayModeChangeFailed(format!(
            "ChangeDisplaySettingsExW({gdi_device_name}, {width}x{height}@{refresh_hz}Hz) returned {}",
            rc.0
        )));
    }
    Ok(())
}

fn restore_display_mode(gdi_device_name: &str) {
    let wide: Vec<u16> = gdi_device_name
        .encode_utf16()
        .chain(std::iter::once(0))
        .collect();
    unsafe {
        let _ = ChangeDisplaySettingsExW(
            PCWSTR(wide.as_ptr()),
            None,
            None,
            CDS_TYPE(0),
            None,
        );
    }
}
