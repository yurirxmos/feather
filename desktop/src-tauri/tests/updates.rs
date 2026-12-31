//! Tests `src/updates.rs` against the real updater. They are not unit tests because the updater needs
//! Common Controls 6, whose manifest `build.rs` can only add to integration tests.
#![cfg(all(windows, feature = "desktop"))]

#[path = "../src/manual_update.rs"]
mod manual_update;
#[allow(dead_code)]
#[path = "../src/updates.rs"]
mod updates;

use std::io::{Read, Write};
use std::net::TcpListener;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;

use tauri::test::{mock_builder, mock_context, noop_assets};
use tauri_plugin_updater::{Error, Result, Update, UpdaterExt};

use updates::PendingUpdate;

const INSTALLER: &[u8] = b"signed installer";
/// A throwaway key made for this test (its private half was discarded), and its signature of `INSTALLER`.
const TEST_PUBKEY: &str = "dW50cnVzdGVkIGNvbW1lbnQ6IG1pbmlzaWduIHB1YmxpYyBrZXk6IDZGNzBFNTc2RTJEOTEzNDUKUldSRkU5bmlkdVZ3YjE5SGZRTGF3OFhZSGI0V3dNSjhrUnBnRS9qTjRDZXp6MHZJTk1CSXRsaEwK";
const SIGNATURE: &str = "dW50cnVzdGVkIGNvbW1lbnQ6IHNpZ25hdHVyZSBmcm9tIHRhdXJpIHNlY3JldCBrZXkKUlVSRkU5bmlkdVZ3YnpaUDhLaGVvWU5TTkhraDRGb21sU0ZUV1lPbFR2Q0xsSS96SDBaVDVUSGZmMzVvZ3hIdVpXaVBuby9DcEtIZW5aV2NSTEs0UkkxSDh1VkJJNFB6NVFZPQp0cnVzdGVkIGNvbW1lbnQ6IHRpbWVzdGFtcDoxNzk4NzUzNzI0CWZpbGU6aW5zdGFsbGVyLmV4ZQpCRUJTUHB6cWVGK1dwU2lzTEtLeGJNbzd3Y2JSNy9tZTNpQUVQR2hVandhMXEwSUF6TkhkbTQ0NlVQdHJLM0cyUUxQQnVXMlFnenJ6OXJsMFpMeXFEdz09Cg==";

/// Runs the real updater's check against a local feed that lists only the platform `test`, with
/// `installer` and `signature`. `target` is the platform to look for; `None` is the real one. Also
/// returns how many requests the feed received.
fn check(target: Option<&str>, pubkey: Option<&str>, installer: &'static [u8], signature: &str) -> (Result<Option<Update>>, Arc<AtomicUsize>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let feed = serde_json::json!({
        "version": "99.0.0",
        "notes": format!("{base}/notes"),
        "url": format!("{base}/installer.exe"),
        "signature": signature,
        "platforms": { "test": { "url": format!("{base}/installer.exe"), "signature": signature } }
    })
    .to_string();
    let requests = Arc::new(AtomicUsize::new(0));
    let counter = requests.clone();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let mut stream = stream.unwrap();
            counter.fetch_add(1, Ordering::SeqCst);
            let mut request = [0; 4096];
            let read = stream.read(&mut request).unwrap();
            let body = if request[..read].starts_with(b"GET /installer.exe") { installer } else { feed.as_bytes() };
            write!(stream, "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", body.len()).unwrap();
            stream.write_all(body).unwrap();
        }
    });

    // The app's own updater configuration, with its built-in public key.
    let config: serde_json::Value = serde_json::from_str(include_str!("../tauri.conf.json")).unwrap();
    let mut context = mock_context(noop_assets());
    context.config_mut().plugins.0.insert("updater".into(), config["plugins"]["updater"].clone());
    let app = mock_builder().plugin(tauri_plugin_updater::Builder::new().build()).build(context).unwrap();
    let mut builder = app.updater_builder().no_proxy().endpoints(vec![base.parse().unwrap()]).unwrap();
    if let Some(target) = target {
        builder = builder.target(target);
    }
    if let Some(pubkey) = pubkey {
        builder = builder.pubkey(pubkey);
    }

    (tauri::async_runtime::block_on(builder.build().unwrap().check()), requests)
}

fn download(pubkey: Option<&str>, installer: &'static [u8], signature: &str) -> (PendingUpdate, Result<()>) {
    let update = check(Some("test"), pubkey, installer, signature).0.unwrap().expect("the feed offers a newer version");
    let pending = PendingUpdate::default();
    let result = tauri::async_runtime::block_on(pending.download(update));
    (pending, result)
}

fn installed(pending: &PendingUpdate, enabled: bool, session_ending: bool) -> Option<Vec<u8>> {
    let mut installed = None;
    pending.apply(enabled, session_ending, |_, installer| {
        installed = Some(installer);
        Ok(())
    });
    installed
}

#[test]
fn verified_update_waits_for_the_user_to_quit() {
    let (pending, result) = download(Some(TEST_PUBKEY), INSTALLER, SIGNATURE);
    result.unwrap();
    // Downloading only stored the installer: this process is still running, and quitting finds it.
    assert_eq!(installed(&pending, true, false).as_deref(), Some(INSTALLER));
    assert_eq!(installed(&pending, true, false), None, "an update is installed once");
}

#[test]
fn update_that_fails_verification_is_never_installed() {
    for (pubkey, installer, signature) in [
        (Some(TEST_PUBKEY), b"tampered installer".as_slice(), SIGNATURE),
        (Some(TEST_PUBKEY), INSTALLER, ""),
        (Some(TEST_PUBKEY), INSTALLER, "not a signature"),
        // Correctly signed, but not with the key built into the app.
        (None, INSTALLER, SIGNATURE),
    ] {
        let (pending, result) = download(pubkey, installer, signature);
        assert_eq!(manual_update::link(&result.unwrap_err()), None, "a rejected update is an error, not a missing platform");
        assert_eq!(installed(&pending, true, false), None);
    }
}

#[test]
fn nothing_is_installed_at_shutdown_while_disabled_or_before_the_download_ends() {
    let (pending, result) = download(Some(TEST_PUBKEY), INSTALLER, SIGNATURE);
    result.unwrap();
    assert_eq!(installed(&pending, true, true), None);
    assert_eq!(installed(&pending, false, false), None);
    assert_eq!(installed(&PendingUpdate::default(), true, false), None);
}

#[test]
fn missing_platform_offers_only_the_fixed_download_page() {
    let (result, requests) = check(None, Some(TEST_PUBKEY), INSTALLER, SIGNATURE);
    let error = result.err().expect("another platform's installer must not be offered, even correctly signed");
    assert!(matches!(error, Error::TargetsNotFound(_)), "{error}");
    // The manifest is full of other URLs; none of them may become the link.
    assert_eq!(manual_update::link(&error), Some("https://feather.rxmos.dev/download"));
    assert_eq!(requests.load(Ordering::SeqCst), 1, "only the manifest is requested");
}
