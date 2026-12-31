//! Starting Feather at login.
//!
//! The direct build keeps `tauri-plugin-autostart` (registry on Windows, XDG entry on Linux).
//! The Microsoft Store build cannot write HKCU\Run from an MSIX, so it uses the package's
//! `windows.startupTask` through WinRT `StartupTask` instead. The plugin is not compiled there.

use tauri::AppHandle;
use tauri::Manager;

use crate::settings::{key, SettingsStore};

/// Feather starts at login unless the user turns it off. The default is applied once per install,
/// so turning it off in Settings or the system's startup apps sticks. Debug builds leave startup
/// alone. Mirrors `enableLaunchAtLoginByDefault` in the macOS app.
#[cfg(feature = "desktop")]
pub fn enable_launch_at_login_by_default(app: &AppHandle) {
    use tauri_plugin_autostart::ManagerExt as _;

    let store = app.state::<SettingsStore>();
    if cfg!(debug_assertions) || store.flag(key::LAUNCH_AT_LOGIN_DEFAULT_APPLIED).unwrap_or(false) {
        return;
    }
    let autolaunch = app.autolaunch();
    if autolaunch.is_enabled().unwrap_or(false) || autolaunch.enable().is_ok() {
        let _ = store.set_flag(key::LAUNCH_AT_LOGIN_DEFAULT_APPLIED, true);
    }
}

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

    fn mark_applied(app: &AppHandle) {
        let _ = app.state::<SettingsStore>().set_flag(key::LAUNCH_AT_LOGIN_DEFAULT_APPLIED, true);
    }

    /// The Store package's startup task, enabled by default on first launch like the direct app.
    ///
    /// Runs off the setup path so the WinRT call can never hold up launch. It only requests the
    /// enable when the task is still `Disabled` (never decided): `Enabled` is already on, and
    /// `DisabledByUser`/`DisabledByPolicy` are the user's or policy's choice and are never
    /// overridden. Once the state is known the one-time flag is saved, so this does not run again.
    pub fn enable_launch_at_login_by_default(app: &AppHandle) {
        let store = app.state::<SettingsStore>();
        if cfg!(debug_assertions) || store.flag(key::LAUNCH_AT_LOGIN_DEFAULT_APPLIED).unwrap_or(false) {
            return;
        }
        let app = app.clone();
        tauri::async_runtime::spawn(async move {
            let Ok(state) = super::imp::state().await else {
                // Not packaged (for example a loose store build): leave the flag for a real install.
                return;
            };
            if state != StartupTaskState::Disabled {
                mark_applied(&app);
                return;
            }
            match super::imp::request_enable().await {
                Ok(_) => mark_applied(&app),
                Err(error) => eprintln!("Feather: could not enable the startup task: {}", error.message()),
            }
        });
    }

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
pub use store::{enable_launch_at_login_by_default, is_enabled, set_enabled};

#[cfg(all(feature = "store", not(windows)))]
mod store_unsupported {
    use super::*;

    pub fn enable_launch_at_login_by_default(_app: &AppHandle) {}

    pub async fn is_enabled(_app: &AppHandle) -> bool {
        false
    }

    pub async fn set_enabled(_app: &AppHandle, _enabled: bool) -> Result<(), String> {
        Err("The Store build is only supported on Windows.".to_owned())
    }
}

#[cfg(all(feature = "store", not(windows)))]
pub use store_unsupported::{enable_launch_at_login_by_default, is_enabled, set_enabled};
