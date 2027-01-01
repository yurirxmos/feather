//! Windows updates of the direct build: a new version is downloaded and its signature verified while
//! Feather runs, and installed only when the user quits.

use std::sync::Mutex;

use tauri::{AppHandle, Manager};
use tauri_plugin_updater::{Result, Update};
use windows::Win32::UI::WindowsAndMessaging::{GetSystemMetrics, SM_SHUTTINGDOWN};

/// The Windows installer has no Authenticode signature. The owner accepted that, so the minisign
/// signature, checked with the public key in `tauri.conf.json`, is the only proof that an update is
/// genuine. Set to `false`, Windows never contacts the feed, downloads an update, or installs one.
pub const ENABLED: bool = true;

/// The installer waiting for the user to quit. It is kept in memory, so nothing on disk can be
/// replaced between the signature check and the installation.
#[derive(Default)]
pub struct PendingUpdate(Mutex<Option<(Update, Vec<u8>)>>);

impl PendingUpdate {
    /// Downloads `update` and keeps it only if its signature matches the app's built-in public key.
    /// Any error leaves nothing new to install.
    pub async fn download(&self, update: Update) -> Result<()> {
        // `Update::download` verifies the minisign signature before it returns the bytes.
        let installer = update.download(|_, _| {}, || {}).await?;
        *self.0.lock().expect("update lock") = Some((update, installer));
        Ok(())
    }

    /// Whether a verified installer is waiting for the user to quit.
    pub fn is_ready(&self) -> bool {
        self.0.lock().expect("update lock").is_some()
    }

    /// Hands the verified installer, if there is one, to `install`. Never downloads.
    pub fn apply(&self, enabled: bool, session_ending: bool, install: impl FnOnce(Update, Vec<u8>) -> Result<()>) {
        if !enabled || session_ending {
            return;
        }
        let pending = self.0.lock().expect("update lock").take();
        if let Some((update, installer)) = pending {
            if let Err(error) = install(update, installer) {
                eprintln!("Feather: could not install the update: {error}");
            }
        }
    }
}

/// Call only when the user quits. Windows shutdown and sign-out end the event loop without coming
/// through here; the `SM_SHUTTINGDOWN` check covers a quit that overlaps with one.
pub fn apply_on_quit(app: &AppHandle) {
    let session_ending = unsafe { GetSystemMetrics(SM_SHUTTINGDOWN) } != 0;
    app.state::<PendingUpdate>().apply(ENABLED, session_ending, |update, installer| {
        // Exits the process once the installer has started. The user quit, so Feather stays closed.
        update.restart_after_install(false).install(installer)
    });
}
