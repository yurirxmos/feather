//! Starting Feather at login.
//!
//! The direct build keeps `tauri-plugin-autostart` (registry on Windows, XDG entry on Linux).
//! The Microsoft Store build cannot write HKCU\Run from an MSIX, so it uses the package's
//! `windows.startupTask` through WinRT `StartupTask` instead. The plugin is not compiled there.

use tauri::AppHandle;

#[cfg(feature = "desktop")]
pub async fn is_enabled(_app: &AppHandle) -> bool {
    use tauri_plugin_autostart::ManagerExt as _;

    _app.autolaunch().is_enabled().unwrap_or(false)
}

#[cfg(feature = "desktop")]
pub async fn set_enabled(_app: &AppHandle, enabled: bool) -> Result<(), String> {
    use tauri_plugin_autostart::ManagerExt as _;

    let autolaunch = _app.autolaunch();
    let result = if enabled { autolaunch.enable() } else { autolaunch.disable() };
    result.map_err(|error| error.to_string())
}

#[cfg(all(feature = "store", windows))]
mod imp {
    use windows::ApplicationModel::{StartupTask, StartupTaskState};
    use windows::core::HSTRING;

    /// Must match `uap5:StartupTask TaskId` in `packaging/msix/Package.appxmanifest`.
    pub const STARTUP_TASK_ID: &str = "FeatherStartup";

    async fn task() -> windows::core::Result<StartupTask> {
        StartupTask::GetAsync(&HSTRING::from(STARTUP_TASK_ID))?.await
    }

    pub async fn state() -> windows::core::Result<StartupTaskState> {
        task().await?.State()
    }

    pub async fn request_enable() -> windows::core::Result<StartupTaskState> {
        let task = task().await?;
        task.RequestEnableAsync()?.await
    }

    pub async fn disable() -> windows::core::Result<()> {
        task().await?.Disable()
    }
}

#[cfg(all(feature = "store", windows))]
mod store {
    use super::*;
    use windows::ApplicationModel::StartupTaskState;

    fn is_on(state: StartupTaskState) -> bool {
        state == StartupTaskState::Enabled || state == StartupTaskState::EnabledByPolicy
    }

    /// The Store package's startup task is enabled only when the user asks to open Feather at
    /// login (the welcome guide's checkbox starts off, and Settings has the same toggle). It is
    /// never enabled automatically on launch, and `DisabledByUser`/`DisabledByPolicy` are never
    /// overridden.
    pub async fn is_enabled(_app: &AppHandle) -> bool {
        matches!(super::imp::state().await, Ok(state) if is_on(state))
    }

    pub async fn set_enabled(_app: &AppHandle, enabled: bool) -> Result<(), String> {
        if !enabled {
            return super::imp::disable().await.map_err(|error| error.message().to_owned());
        }
        let state = super::imp::state().await.map_err(|error| error.message().to_owned())?;
        if is_on(state) {
            return Ok(());
        }
        match state {
            StartupTaskState::DisabledByUser => {
                return Err(crate::i18n::t("Windows disabled Feather in Task Manager > Startup. Enable it there."));
            }
            StartupTaskState::DisabledByPolicy => {
                return Err(crate::i18n::t("Your organization's policy disabled Feather at login."));
            }
            _ => {}
        }
        let new_state = super::imp::request_enable().await.map_err(|error| error.message().to_owned())?;
        if is_on(new_state) {
            Ok(())
        } else {
            Err(crate::i18n::t("Windows did not enable Feather at login."))
        }
    }
}

#[cfg(all(feature = "store", windows))]
pub use store::{is_enabled, set_enabled};

#[cfg(all(feature = "store", not(windows)))]
mod store_unsupported {
    use super::*;

    pub async fn is_enabled(_app: &AppHandle) -> bool {
        false
    }

    pub async fn set_enabled(_app: &AppHandle, _enabled: bool) -> Result<(), String> {
        Err("The Store build is only supported on Windows.".to_owned())
    }
}

#[cfg(all(feature = "store", not(windows)))]
pub use store_unsupported::{is_enabled, set_enabled};
