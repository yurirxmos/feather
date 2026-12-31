//! Which app build is talking to Feather Plus: its release channel and normalized version.
//!
//! Only Feather Plus requests carry these headers. The Store build is compiled with the `store`
//! feature; every other build (direct download, macOS, Linux) is `direct`. The channel is
//! self-declared metadata, not a security boundary: it only lets the server apply a per-channel
//! minimum version during the Store certification lag.

use std::sync::OnceLock;

/// `store` only in the Microsoft Store build, `direct` everywhere else.
pub const CHANNEL: &str = if cfg!(feature = "store") { "store" } else { "direct" };

/// The version Tauri reports at runtime, set once during startup (for example `1.0.17`).
static APP_VERSION: OnceLock<String> = OnceLock::new();

/// Records the runtime app version so Feather Plus requests can send it normalized.
pub fn set_version(raw: &str) {
    let _ = APP_VERSION.set(raw.to_owned());
}

/// The header value `X-Feather-Version`, or `None` when the version is unreadable.
pub fn version_header() -> Option<String> {
    normalize_version(APP_VERSION.get()?)
}

/// Normalizes an app or package version to a short strict `X.Y.Z` for `X-Feather-Version`.
///
/// Accepts `1.2.3`, `v1.2.3`, `1.2.3-beta.1`, `1.2.3+build`, and the MSIX four-part `1.2.3.0`
/// (only when the fourth part is zero), returning the numeric `X.Y.Z` with each part `0..=65535`.
/// Anything else is rejected so no arbitrary text can reach the header.
pub fn normalize_version(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    let without_v = trimmed.strip_prefix('v').or_else(|| trimmed.strip_prefix('V')).unwrap_or(trimmed);
    let core = match without_v.find(['-', '+']) {
        Some(index) if without_v[index + 1..].is_empty() => return None,
        Some(index) => &without_v[..index],
        None => without_v,
    };
    let parts: Vec<&str> = core.split('.').collect();
    if !(parts.len() == 3 || (parts.len() == 4 && parts[3] == "0")) {
        return None;
    }
    let mut normalized = Vec::with_capacity(3);
    for part in &parts[..3] {
        if part.is_empty() || part.len() > 5 || !part.bytes().all(|byte| byte.is_ascii_digit()) {
            return None;
        }
        let value: u32 = part.parse().ok()?;
        if value > 65_535 {
            return None;
        }
        normalized.push(value.to_string());
    }
    Some(normalized.join("."))
}

/// The additive headers sent on every Feather Plus request. `channel` is allowlisted, never raw
/// input, and the version is already normalized to digits and dots.
pub fn feather_headers(channel: &str, version: Option<&str>) -> Vec<(&'static str, String)> {
    let channel = if channel == "store" { "store" } else { "direct" };
    let mut headers = vec![("X-Feather-Channel", channel.to_owned())];
    if let Some(version) = version.and_then(normalize_version) {
        headers.push(("X-Feather-Version", version));
    }
    headers
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalizes_app_and_package_versions_to_three_parts() {
        assert_eq!(normalize_version("1.0.17").as_deref(), Some("1.0.17"));
        assert_eq!(normalize_version("v1.2.3").as_deref(), Some("1.2.3"));
        assert_eq!(normalize_version(" 1.2.3 ").as_deref(), Some("1.2.3"));
        assert_eq!(normalize_version("1.2.3.0").as_deref(), Some("1.2.3"));
        assert_eq!(normalize_version("1.2.3-beta.1").as_deref(), Some("1.2.3"));
        assert_eq!(normalize_version("1.2.3+abc").as_deref(), Some("1.2.3"));
        assert_eq!(normalize_version("01.02.03").as_deref(), Some("1.2.3"));
        assert_eq!(normalize_version("65535.0.65535").as_deref(), Some("65535.0.65535"));
        for bad in ["", "1.2", "1.2.3.4", "1.2.3.1", "1.2.3-", "1.2.3+", "x.y.z", "1.2.3;evil", "65536.0.0", "1..2", "1.2.3.0.0"] {
            assert_eq!(normalize_version(bad), None, "{bad:?}");
        }
    }

    #[test]
    fn headers_are_allowlisted_and_only_carry_a_normalized_version() {
        assert_eq!(feather_headers("store", Some("1.2.3.0")), vec![("X-Feather-Channel", "store".into()), ("X-Feather-Version", "1.2.3".into())]);
        assert_eq!(feather_headers("direct", None), vec![("X-Feather-Channel", "direct".into())]);
        // Any unexpected channel falls back to `direct` and a bad version is omitted.
        assert_eq!(feather_headers("store\r\nInjected", Some("nope")), vec![("X-Feather-Channel", "direct".into())]);
    }

    #[test]
    fn channel_matches_the_compiled_feature() {
        #[cfg(feature = "store")]
        assert_eq!(CHANNEL, "store");
        #[cfg(not(feature = "store"))]
        assert_eq!(CHANNEL, "direct");
    }
}
