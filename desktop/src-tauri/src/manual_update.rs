//! What the direct build offers when a release has no automatic update for this platform.

use tauri_plugin_updater::Error;

/// The official download page, the only place a manual update link may point to.
pub const DOWNLOAD_PAGE_URL: &str = "https://feather.rxmos.dev/download";

/// The link to offer when the update manifest has no entry for this platform, which is not a
/// failure. `None` for every other error. The link never comes from the manifest, which is not signed.
pub fn link(error: &Error) -> Option<&'static str> {
    matches!(error, Error::TargetNotFound(_) | Error::TargetsNotFound(_)).then_some(DOWNLOAD_PAGE_URL)
}
