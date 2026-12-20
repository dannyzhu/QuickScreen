use std::os::windows::process::CommandExt;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use windows::Win32::System::Com::CoTaskMemFree;
use windows::Win32::UI::Shell::{FOLDERID_ProgramFiles, SHGetKnownFolderPath, KF_FLAG_DEFAULT};

use super::vdd_controller::adapter_identity;
use super::WinDisplayEnumerator;
use crate::vmware::{Screen, Tools};

#[derive(Debug)]
pub(super) struct VmwareTools(PathBuf);

fn is_svga(gdi: &str) -> bool {
    adapter_identity(gdi).is_some_and(|(id, name)| {
        id.starts_with(r"pci\ven_15ad&") && name.contains("vmware") && name.contains("svga")
    })
}

impl VmwareTools {
    pub fn guest() -> bool {
        WinDisplayEnumerator::enumerate_monitors()
            .iter()
            .any(|m| m.info.is_main && is_svga(&m.gdi_device_name))
    }

    pub fn locate() -> Option<Self> {
        // Resolve the vendor installation under Program Files, never via PATH,
        // the app directory or a shell. This runs as the current desktop user.
        let folder =
            unsafe { SHGetKnownFolderPath(&FOLDERID_ProgramFiles, KF_FLAG_DEFAULT, None).ok()? };
        let path = unsafe { folder.to_string() };
        unsafe { CoTaskMemFree(Some(folder.0.cast())) };
        let exe = PathBuf::from(path.ok()?).join(r"VMware\VMware Tools\VMwareResolutionSet.exe");
        exe.is_file().then_some(Self(exe))
    }
}

impl Tools for VmwareTools {
    fn screens(&self) -> Option<Vec<Screen>> {
        WinDisplayEnumerator::enumerate_monitors()
            .into_iter()
            .map(|m| {
                if !is_svga(&m.gdi_device_name) {
                    return None;
                }
                Some(Screen {
                    id: m.id,
                    main: m.info.is_main,
                    origin: m.pixel_origin?,
                    size: (m.info.pixel_width, m.info.pixel_height),
                })
            })
            .collect()
    }

    fn apply(&self, args: &[String]) -> Result<(), String> {
        let mut child = Command::new(&self.0)
            .args(args)
            .creation_flags(0x0800_0000) // CREATE_NO_WINDOW
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|e| {
                format!("无法启动 VMwareResolutionSet，请检查 VMware Tools 及运行权限（{e}）。")
            })?;
        let until = Instant::now() + Duration::from_secs(5);
        loop {
            match child.try_wait() {
                Ok(Some(status)) if status.success() => return Ok(()),
                Ok(Some(status)) => return Err(format!(
                    "VMware Tools 未能调整显示器（{status}）。请检查运行权限和窗口自动适配设置。"
                )),
                Ok(None) if Instant::now() < until => std::thread::sleep(Duration::from_millis(50)),
                _ => {
                    let _ = child.kill();
                    let _ = child.wait();
                    return Err("VMware Tools 调整显示器超时。".into());
                }
            }
        }
    }

    fn wait(&self) {
        std::thread::sleep(Duration::from_millis(100));
    }
}
