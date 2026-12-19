//! Cross-platform crash-safe mute recovery state model (`mute_guard.json`).
//!
//! Ensures that if QuickScreen crashes or is forcefully terminated while muting
//! the local Windows audio endpoint during TV casting, either the detached watchdog
//! (`QuickScreen.exe --restore-mute-watchdog <pid>`) or the next app launch restores
//! the original mute state — while NEVER unmuting an endpoint the user had already muted.

use serde::{Deserialize, Serialize};
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

/// Persisted crash-recovery record written to `%LOCALAPPDATA%\QuickScreen\mute_guard.json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MuteGuardRecord {
    pub owner_pid: u32,
    pub was_previously_muted: bool,
    pub endpoint_id: Option<String>,
    pub target_process_pid: Option<u32>,
    pub muted_at_unix_ms: u64,
}

impl MuteGuardRecord {
    pub fn new(
        owner_pid: u32,
        was_previously_muted: bool,
        endpoint_id: Option<String>,
        target_process_pid: Option<u32>,
    ) -> Self {
        let muted_at_unix_ms = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_millis() as u64)
            .unwrap_or(0);
        Self {
            owner_pid,
            was_previously_muted,
            endpoint_id,
            target_process_pid,
            muted_at_unix_ms,
        }
    }

    /// Returns `true` only when QuickScreen itself muted an endpoint that was previously unmuted.
    pub fn should_unmute_on_restore(&self) -> bool {
        !self.was_previously_muted
    }
}

/// Outcome of inspecting and recovering a stale `mute_guard.json` file.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MuteRecoveryOutcome {
    /// No guard file was present.
    NoStaleState,
    /// Guard file belongs to an active process; left untouched.
    OwnerStillAlive { owner_pid: u32 },
    /// Stale guard found, and user had originally muted the device — cleaned up without unmuting.
    PreservedUserMute { owner_pid: u32 },
    /// Stale guard found, and endpoint was restored to unmuted.
    RestoredUnmuted { owner_pid: u32 },
}

/// Returns the default `mute_guard.json` location (`%LOCALAPPDATA%\QuickScreen\mute_guard.json`).
pub fn default_mute_guard_path() -> PathBuf {
    if let Ok(local_app_data) = std::env::var("LOCALAPPDATA") {
        if !local_app_data.trim().is_empty() {
            return PathBuf::from(local_app_data)
                .join("QuickScreen")
                .join("mute_guard.json");
        }
    }
    std::env::temp_dir()
        .join("QuickScreen")
        .join("mute_guard.json")
}

/// Atomically writes `record` to `path` (creating parent directories if needed).
pub fn write_mute_guard_record(path: &Path, record: &MuteGuardRecord) -> io::Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let json = serde_json::to_vec_pretty(record)
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
    let tmp_path = path.with_extension("json.tmp");
    fs::write(&tmp_path, &json)?;
    if fs::rename(&tmp_path, path).is_err() {
        // Windows rename fails if destination exists; fall back to direct overwrite + cleanup.
        fs::write(path, &json)?;
        let _ = fs::remove_file(&tmp_path);
    }
    Ok(())
}

/// Reads `mute_guard.json` if it exists.
pub fn read_mute_guard_record(path: &Path) -> io::Result<Option<MuteGuardRecord>> {
    match fs::read(path) {
        Ok(bytes) => {
            let record = serde_json::from_slice::<MuteGuardRecord>(&bytes)
                .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
            Ok(Some(record))
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e),
    }
}

/// Removes `mute_guard.json` (ignoring `NotFound`).
pub fn clear_mute_guard_record(path: &Path) -> io::Result<()> {
    match fs::remove_file(path) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(e),
    }
}

/// Evaluates `path` and executes `restore_unmute` if a crashed owner left the system muted.
///
/// `is_owner_alive(pid)` determines whether the recorded owner process is still running.
/// `restore_unmute(&record)` is invoked ONLY when `!record.was_previously_muted`.
pub fn recover_stale_mute_with<FAlive, FRestore, E>(
    path: &Path,
    force_recover: bool,
    is_owner_alive: FAlive,
    mut restore_unmute: FRestore,
) -> Result<MuteRecoveryOutcome, String>
where
    FAlive: Fn(u32) -> bool,
    FRestore: FnMut(&MuteGuardRecord) -> Result<(), E>,
    E: std::fmt::Display,
{
    let record = match read_mute_guard_record(path) {
        Ok(Some(r)) => r,
        Ok(None) => return Ok(MuteRecoveryOutcome::NoStaleState),
        Err(e) => {
            // Corrupt file — remove so it cannot block future sessions.
            let _ = clear_mute_guard_record(path);
            return Err(format!("corrupt mute guard file removed: {e}"));
        }
    };

    if !force_recover && is_owner_alive(record.owner_pid) {
        return Ok(MuteRecoveryOutcome::OwnerStillAlive {
            owner_pid: record.owner_pid,
        });
    }

    let outcome = if record.should_unmute_on_restore() {
        restore_unmute(&record).map_err(|e| format!("failed to restore mute state: {e}"))?;
        MuteRecoveryOutcome::RestoredUnmuted {
            owner_pid: record.owner_pid,
        }
    } else {
        MuteRecoveryOutcome::PreservedUserMute {
            owner_pid: record.owner_pid,
        }
    };

    let _ = clear_mute_guard_record(path);
    Ok(outcome)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicBool, Ordering};

    fn unique_temp_file(name: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        std::env::temp_dir()
            .join(format!("quickscreen_mute_test_{name}_{nanos}"))
            .join("mute_guard.json")
    }

    #[test]
    fn recovers_stale_mute_only_when_user_was_not_previously_muted() {
        let path = unique_temp_file("unmute");
        let rec = MuteGuardRecord::new(999_991, false, Some("default".into()), None);
        write_mute_guard_record(&path, &rec).unwrap();

        let restored = AtomicBool::new(false);
        let outcome = recover_stale_mute_with(
            &path,
            false,
            |_pid| false,
            |r| -> Result<(), &'static str> {
                assert_eq!(r.owner_pid, 999_991);
                restored.store(true, Ordering::SeqCst);
                Ok(())
            },
        )
        .unwrap();

        assert_eq!(
            outcome,
            MuteRecoveryOutcome::RestoredUnmuted { owner_pid: 999_991 }
        );
        assert!(restored.load(Ordering::SeqCst));
        assert!(read_mute_guard_record(&path).unwrap().is_none());
    }

    #[test]
    fn never_unmutes_if_user_had_already_muted_endpoint() {
        let path = unique_temp_file("preserve_muted");
        let rec = MuteGuardRecord::new(999_992, true, Some("default".into()), None);
        write_mute_guard_record(&path, &rec).unwrap();

        let restored = AtomicBool::new(false);
        let outcome = recover_stale_mute_with(
            &path,
            false,
            |_pid| false,
            |_r| -> Result<(), &'static str> {
                restored.store(true, Ordering::SeqCst);
                Ok(())
            },
        )
        .unwrap();

        assert_eq!(
            outcome,
            MuteRecoveryOutcome::PreservedUserMute { owner_pid: 999_992 }
        );
        assert!(!restored.load(Ordering::SeqCst));
        assert!(read_mute_guard_record(&path).unwrap().is_none());
    }

    #[test]
    fn skips_recovery_when_owner_process_is_still_alive() {
        let path = unique_temp_file("alive");
        let rec = MuteGuardRecord::new(4242, false, None, None);
        write_mute_guard_record(&path, &rec).unwrap();

        let restored = AtomicBool::new(false);
        let outcome = recover_stale_mute_with(
            &path,
            false,
            |pid| pid == 4242,
            |_r| -> Result<(), &'static str> {
                restored.store(true, Ordering::SeqCst);
                Ok(())
            },
        )
        .unwrap();

        assert_eq!(
            outcome,
            MuteRecoveryOutcome::OwnerStillAlive { owner_pid: 4242 }
        );
        assert!(!restored.load(Ordering::SeqCst));
        assert!(read_mute_guard_record(&path).unwrap().is_some());
        let _ = clear_mute_guard_record(&path);
    }

    #[test]
    fn force_recovery_watchdog_path_restores_and_clears_corrupt_files() {
        let path = unique_temp_file("watchdog_force");
        let rec = MuteGuardRecord::new(5150, false, None, Some(7777));
        write_mute_guard_record(&path, &rec).unwrap();

        let restored_pid = std::sync::Mutex::new(None);
        let outcome = recover_stale_mute_with(
            &path,
            true,
            |_pid| true,
            |r| -> Result<(), &'static str> {
                *restored_pid.lock().unwrap() = r.target_process_pid;
                Ok(())
            },
        )
        .unwrap();
        assert_eq!(
            outcome,
            MuteRecoveryOutcome::RestoredUnmuted { owner_pid: 5150 }
        );
        assert_eq!(*restored_pid.lock().unwrap(), Some(7777));

        // Corrupt JSON is cleaned up instead of blocking future sessions
        let corrupt_path = unique_temp_file("corrupt");
        fs::create_dir_all(corrupt_path.parent().unwrap()).unwrap();
        fs::write(&corrupt_path, b"{not valid json").unwrap();
        let err = recover_stale_mute_with(&corrupt_path, false, |_| false, |_| -> Result<(), &str> {
            Ok(())
        })
        .unwrap_err();
        assert!(err.contains("corrupt"));
        assert!(!corrupt_path.exists());
    }
}
