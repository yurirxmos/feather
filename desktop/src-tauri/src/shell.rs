//! The app around the panel: tray menu, global shortcut, Settings window, and updates. Mirrors
//! `AppDelegate` in the macOS app.

use std::sync::Mutex;

use tauri::image::Image;
use tauri::menu::{IconMenuItem, IconMenuItemBuilder, MenuBuilder};
use tauri::tray::TrayIconBuilder;
use tauri::{AppHandle, Emitter, Manager, WebviewUrl, WebviewWindowBuilder};
use tauri_plugin_dialog::{DialogExt, MessageDialogButtons, MessageDialogKind};
use tauri_plugin_global_shortcut::{GlobalShortcutExt, ShortcutState};
use tauri_plugin_opener::OpenerExt;
#[cfg(feature = "desktop")]
use tauri_plugin_updater::UpdaterExt;

use crate::controller::PromptController;
use crate::credentials;
use crate::i18n::t;
use crate::settings::{onboarding_completed, Connection, SettingsStore};

pub const SETTINGS_LABEL: &str = "settings";
pub const FEEDBACK_LABEL: &str = "feedback";

/// The tray item whose title shows the current shortcut, and whether that shortcut is registered.
#[derive(Default)]
pub struct ShellState {
    open_item: Mutex<Option<IconMenuItem<tauri::Wry>>>,
    pub hotkey_registered: Mutex<bool>,
}

pub fn has_credentials(app: &AppHandle) -> bool {
    match app.state::<SettingsStore>().current().connection {
        Connection::OpenCodeGo => credentials::api_key().is_some(),
        Connection::OpenAi => credentials::openai_api_key().is_some(),
        Connection::Claude => credentials::claude_api_key().is_some(),
        Connection::FeatherPlus => credentials::plus_token().is_some(),
    }
}

/// Whether the first-run welcome guide is still pending. It runs once on every install.
pub fn needs_onboarding(app: &AppHandle) -> bool {
    !onboarding_completed(app.state::<SettingsStore>().current().onboarding_completed)
}

pub fn show_settings(app: &AppHandle) {
    if let Some(window) = app.get_webview_window(SETTINGS_LABEL) {
        let _ = window.unminimize();
        let _ = window.show();
        let _ = window.set_focus();
    }
}

/// Brings back an open feedback form, or opens a fresh one, so a sent message never lingers.
/// Mirrors `showFeedback` in the macOS app.
pub fn show_feedback(app: &AppHandle) {
    if let Some(window) = app.get_webview_window(FEEDBACK_LABEL) {
        let _ = window.unminimize();
        let _ = window.show();
        let _ = window.set_focus();
        return;
    }
    let built = WebviewWindowBuilder::new(app, FEEDBACK_LABEL, WebviewUrl::App("index.html".into()))
        .title(t("Send Feedback"))
        .inner_size(440.0, 420.0)
        .resizable(false)
        .maximizable(false)
        .minimizable(false)
        .center()
        .focused(true)
        .build();
    if let Err(error) = built {
        eprintln!("Feather: could not open the feedback window: {error}");
    }
}

pub fn close_feedback(app: &AppHandle) {
    if let Some(window) = app.get_webview_window(FEEDBACK_LABEL) {
        let _ = window.close();
    }
}

/// The command-line option that opens the prompt in the running Feather.
pub const PROMPT_FLAG: &str = "--prompt";

/// Without a provider, the panel says so and offers Settings instead of capturing anything.
pub fn open_prompt(app: &AppHandle) {
    app.state::<PromptController>().toggle();
}

pub fn build_tray(app: &AppHandle) -> tauri::Result<()> {
    app.manage(ShellState::default());
    // Icons beside every item, the same glyphs as the macOS menu bar menu.
    let item = |id: &str, text: String, icon: &[u8]| -> tauri::Result<IconMenuItem<tauri::Wry>> {
        IconMenuItemBuilder::with_id(id, text).icon(Image::from_bytes(icon)?).build(app)
    };
    let open = item("open", open_title(app), include_bytes!("../icons/menu/open.png"))?;
    let settings = item("settings", t("Settings…"), include_bytes!("../icons/menu/settings.png"))?;
    let feedback = item("feedback", t("Send Feedback…"), include_bytes!("../icons/menu/feedback.png"))?;
    let quit = item("quit", t("Quit"), include_bytes!("../icons/menu/quit.png"))?;
    let menu = MenuBuilder::new(app).item(&open).separator().item(&settings);
    // The Store build has no updater and no "Check for Updates" entry (Microsoft Store policy 10.2.5).
    #[cfg(feature = "desktop")]
    let menu = {
        let updates = item("updates", t("Check for Updates…"), include_bytes!("../icons/menu/updates.png"))?;
        menu.item(&updates)
    };
    let menu = menu.item(&feedback).separator().item(&quit).build()?;
    *app.state::<ShellState>().open_item.lock().expect("shell lock") = Some(open);

    let mut tray = TrayIconBuilder::with_id("feather").tooltip("Feather").menu(&menu).on_menu_event(|app, event| {
        match event.id().as_ref() {
            "open" => open_prompt(app),
            "settings" => show_settings(app),
            #[cfg(feature = "desktop")]
            "updates" => check_for_updates(app.clone(), true),
            "feedback" => show_feedback(app),
            "quit" => self::quit(app),
            _ => {}
        }
    });
    if let Some(icon) = app.default_window_icon() {
        tray = tray.icon(icon.clone());
    }
    tray.build(app)?;
    Ok(())
}

/// Quits because the user asked to. On Windows this is the only place an update is installed.
pub fn quit(app: &AppHandle) {
    #[cfg(all(windows, feature = "desktop"))]
    crate::updates::apply_on_quit(app);
    app.exit(0);
}

fn open_title(app: &AppHandle) -> String {
    let label = app.state::<SettingsStore>().current().hotkey.label();
    t("Open ({shortcut})").replace("{shortcut}", label)
}

/// Registers the shortcut from Settings, replacing any earlier one.
pub fn register_hotkey(app: &AppHandle) {
    let shortcuts = app.global_shortcut();
    let _ = shortcuts.unregister_all();
    let accelerator = app.state::<SettingsStore>().current().hotkey.accelerator();
    let registered = shortcuts
        .on_shortcut(accelerator, |app, _, event| {
            if event.state == ShortcutState::Pressed {
                open_prompt(app);
            }
        })
        .is_ok();
    if !registered {
        eprintln!("Feather: could not register {accelerator}; another app may own it.");
    }
    let state = app.state::<ShellState>();
    *state.hotkey_registered.lock().expect("shell lock") = registered;
    if let Some(item) = state.open_item.lock().expect("shell lock").as_ref() {
        let _ = item.set_text(open_title(app));
    }
    let _ = app.emit("settings-changed", ());
}

/// Where this build gets app updates. The Store build never contacts the Tauri update feed: it
/// does not compile the updater plugin and leaves updates to the Microsoft Store.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum UpdateSource {
    #[cfg(feature = "store")]
    Store,
    #[cfg(feature = "desktop")]
    Feed(&'static str),
}

/// The direct build's update feed; must match `plugins.updater.endpoints` in `tauri.conf.json`.
#[cfg(feature = "desktop")]
pub const UPDATE_FEED_URL: &str = "https://github.com/yurirxmos/feather/releases/latest/download/latest-desktop.json";

pub fn update_source() -> UpdateSource {
    #[cfg(feature = "desktop")]
    {
        UpdateSource::Feed(UPDATE_FEED_URL)
    }
    #[cfg(feature = "store")]
    {
        UpdateSource::Store
    }
}

/// The Store build does not check for or install updates itself. Interactive callers get an
/// explicit answer; the silent launch check does nothing.
#[cfg(feature = "store")]
pub fn check_for_updates(app: AppHandle, interactive: bool) {
    debug_assert_eq!(update_source(), UpdateSource::Store);
    if interactive {
        app.dialog().message(t("Updates are delivered by the Microsoft Store.")).title("Feather").show(|_| {});
    }
}

/// Checks for an update. On Windows, any check downloads and verifies the update, which is installed
/// when the user quits (`updates.rs`). On Linux, a background check, which runs on every launch,
/// installs the update and restarts without asking; a check the user asked for from the menu asks
/// first. A check from the menu also reports that Feather is up to date, that this platform has no
/// automatic update, or that the check failed.
#[cfg(feature = "desktop")]
pub fn check_for_updates(app: AppHandle, interactive: bool) {
    debug_assert_eq!(update_source(), UpdateSource::Feed(UPDATE_FEED_URL));
    // A development build carries the version in tauri.conf.json, not a release's, so the feed
    // would always offer the current release as an update and installing it would replace the
    // working copy. Only a build made for a release updates itself.
    if cfg!(debug_assertions) {
        if interactive {
            app.dialog()
                .message(t("A development build does not update itself."))
                .title("Feather")
                .show(|_| {});
        }
        return;
    }
    #[cfg(windows)]
    if !crate::updates::ENABLED {
        if interactive {
            app.dialog()
                .message(t("Automatic updates are not available on Windows yet. Download new versions from feather.rxmos.dev."))
                .title("Feather")
                .show(|_| {});
        }
        return;
    }
    tauri::async_runtime::spawn(async move {
        let result = match app.updater() {
            Ok(updater) => updater.check().await,
            Err(error) => Err(error),
        };
        match result {
            #[cfg(windows)]
            Ok(Some(update)) => {
                let version = update.version.clone();
                match app.state::<crate::updates::PendingUpdate>().download(update).await {
                    Ok(()) if interactive => {
                        app.dialog()
                            .message(t("Feather {version} is ready. It will be installed when you quit Feather.").replace("{version}", &version))
                            .title("Feather")
                            .show(|_| {});
                    }
                    Ok(()) => {}
                    Err(error) if interactive => {
                        app.dialog()
                            .message(t("The update could not be installed: {error}").replace("{error}", &error.to_string()))
                            .kind(MessageDialogKind::Error)
                            .title("Feather")
                            .show(|_| {});
                    }
                    Err(error) => eprintln!("Feather: could not download the update: {error}"),
                }
            }
            #[cfg(not(windows))]
            Ok(Some(update)) if !interactive => {
                // The owner's rule: on launch the app updates itself without asking. A failed
                // silent install leaves the running version in place, and the next launch retries.
                tauri::async_runtime::spawn(async move {
                    match update.download_and_install(|_, _| {}, || {}).await {
                        Ok(()) => app.restart(),
                        Err(error) => eprintln!("silent update failed: {error}"),
                    }
                });
            }
            #[cfg(not(windows))]
            Ok(Some(update)) => {
                let message = t("Feather {version} is available. Install it now? Feather restarts when it finishes.")
                    .replace("{version}", &update.version);
                let app_for_install = app.clone();
                app.dialog()
                    .message(message)
                    .title("Feather")
                    .buttons(MessageDialogButtons::OkCancelCustom(t("Install"), t("Later")))
                    .show(move |install| {
                        if !install {
                            return;
                        }
                        tauri::async_runtime::spawn(async move {
                            match update.download_and_install(|_, _| {}, || {}).await {
                                Ok(()) => app_for_install.restart(),
                                Err(error) => {
                                    app_for_install
                                        .dialog()
                                        .message(t("The update could not be installed: {error}").replace("{error}", &error.to_string()))
                                        .kind(MessageDialogKind::Error)
                                        .title("Feather")
                                        .show(|_| {});
                                }
                            }
                        });
                    });
            }
            Ok(None) if interactive => {
                app.dialog().message(t("Feather is up to date.")).title("Feather").show(|_| {});
            }
            Err(error) if interactive => {
                if let Some(url) = crate::manual_update::link(&error) {
                    let app_for_link = app.clone();
                    app.dialog()
                        .message(t("No automatic update is available for this computer. You can get new versions from the download page."))
                        .title("Feather")
                        .buttons(MessageDialogButtons::OkCancelCustom(t("Open Download Page"), t("Later")))
                        .show(move |open| {
                            if open {
                                let _ = app_for_link.opener().open_url(url, None::<&str>);
                            }
                        });
                    return;
                }
                let message = match error {
                    // The latest release has no update manifest yet: a new version is still being
                    // published, which takes a few minutes.
                    tauri_plugin_updater::Error::ReleaseNotFound => {
                        t("A new version of Feather is being published. Try again in a few minutes.")
                    }
                    tauri_plugin_updater::Error::Reqwest(_) | tauri_plugin_updater::Error::Network(_) => {
                        t("Feather could not reach the update server. Check your connection and try again.")
                    }
                    error => t("Feather could not check for updates: {error}").replace("{error}", &error.to_string()),
                };
                app.dialog()
                    .message(message)
                    .kind(MessageDialogKind::Error)
                    .title("Feather")
                    .show(|_| {});
            }
            _ => {}
        }
    });
}

/// Warns, once per launch and without blocking anything, when this version is below the minimum the
/// server publishes. The dialog is native and its text is fixed: nothing from the response is shown.
pub fn warn_below_minimum_version(app: AppHandle) {
    tauri::async_runtime::spawn(async move {
        let base_url = app.state::<SettingsStore>().current().plus_base_url;
        let installed = app.package_info().version.to_string();
        let Some(link) = crate::minimum_version::manual_link(&base_url, crate::platform::name(), &installed).await else { return };
        let app_for_update = app.clone();
        app.dialog()
            .message(t("This version of Feather is out of date. Update it to keep everything working."))
            .kind(MessageDialogKind::Warning)
            .title("Feather")
            .buttons(MessageDialogButtons::OkCancelCustom(t("Update"), t("Later")))
            .show(move |update| {
                if !update {
                    return;
                }
                tauri::async_runtime::spawn(async move {
                    #[cfg(feature = "desktop")]
                    if update_automatically(&app_for_update).await {
                        return;
                    }
                    let _ = app_for_update.opener().open_url(link, None::<&str>);
                });
            });
    });
}

/// Starts the signed automatic update the user asked for. `false` means there is none for this
/// build, or it failed, so the user has to update by hand.
#[cfg(feature = "desktop")]
async fn update_automatically(app: &AppHandle) -> bool {
    // See `check_for_updates`: a development build never updates itself.
    if cfg!(debug_assertions) {
        return false;
    }
    #[cfg(windows)]
    {
        let pending = app.state::<crate::updates::PendingUpdate>();
        // The check on launch has usually downloaded the update already.
        let ready = pending.is_ready()
            || match available_update(app).await {
                Some(update) => pending.download(update).await.is_ok(),
                None => false,
            };
        if ready {
            app.dialog().message(t("The update is ready. It will be installed when you quit Feather.")).title("Feather").show(|_| {});
        }
        ready
    }
    #[cfg(not(windows))]
    {
        let Some(update) = available_update(app).await else { return false };
        if update.download_and_install(|_, _| {}, || {}).await.is_err() {
            return false;
        }
        app.restart()
    }
}

#[cfg(feature = "desktop")]
async fn available_update(app: &AppHandle) -> Option<tauri_plugin_updater::Update> {
    #[cfg(windows)]
    if !crate::updates::ENABLED {
        return None;
    }
    app.updater().ok()?.check().await.ok()?
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The Store build has no updater plugin compiled in and never contacts the Tauri feed; the
    /// direct build keeps the same feed as `tauri.conf.json`.
    #[test]
    fn updater_is_only_part_of_the_direct_channel() {
        #[cfg(feature = "desktop")]
        {
            assert_eq!(update_source(), UpdateSource::Feed(UPDATE_FEED_URL));
            assert!(include_str!("../tauri.conf.json").contains(UPDATE_FEED_URL));
        }
        #[cfg(feature = "store")]
        {
            assert_eq!(update_source(), UpdateSource::Store);
        }
    }

    #[cfg(feature = "desktop")]
    #[test]
    fn only_a_missing_platform_offers_the_download_page() {
        use crate::manual_update::link;
        use tauri_plugin_updater::Error;

        let missing = Error::TargetsNotFound(vec!["windows-x86_64-nsis".into(), "windows-x86_64".into()]);
        assert_eq!(link(&missing), Some("https://feather.rxmos.dev/download"));
        assert_eq!(link(&Error::ReleaseNotFound), None);
        assert_eq!(link(&Error::Network("offline".into())), None);
    }
}
