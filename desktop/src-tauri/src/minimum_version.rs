//! Whether this version is below the minimum `feather-api` publishes at `GET /v1/version`. The
//! answer is only a hint for a warning, never access control: anything missing, malformed, or
//! unreachable means no warning, and Feather works the same either way.

use std::time::Duration;

use serde_json::Value;

use crate::build_info::normalize_version;
use crate::core::error::endpoint;
use crate::providers::stream::CLIENT;

/// Where to update by hand. Always this constant, never a URL from a response. The Store build
/// opens the Store's own updates page, because it may only update through the Store (policy 10.2.5).
#[cfg(feature = "desktop")]
pub const MANUAL_UPDATE_URL: &str = crate::manual_update::DOWNLOAD_PAGE_URL;
#[cfg(feature = "store")]
pub const MANUAL_UPDATE_URL: &str = "ms-windows-store://downloadsandupdates";

/// The link to offer when `installed` is below the minimum for `platform`, or `None` for no warning.
pub async fn manual_link(base_url: &str, platform: &str, installed: &str) -> Option<&'static str> {
    let url = endpoint(base_url, "/v1/version").ok()?;
    let response = CLIENT.get(url).timeout(Duration::from_secs(10)).send().await.ok()?.error_for_status().ok()?;
    let body: Value = response.json().await.ok()?;
    let minimum = parse(body["minimum"][platform].as_str()?)?;
    (parse(installed)? < minimum).then_some(MANUAL_UPDATE_URL)
}

fn parse(version: &str) -> Option<Vec<u32>> {
    normalize_version(version)?.split('.').map(|part| part.parse().ok()).collect()
}

#[cfg(test)]
mod tests {
    use std::io::{Read, Write};
    use std::net::TcpListener;

    use super::*;

    /// The link offered to version 1.9.0 on Windows when the server answers with `status` and `body`.
    fn offered(status: &str, body: &str) -> Option<&'static str> {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let answer = format!("HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
        let server = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut request = [0; 4096];
            let read = stream.read(&mut request).unwrap();
            stream.write_all(answer.as_bytes()).unwrap();
            assert!(request[..read].starts_with(b"GET /v1/version HTTP/1.1\r\n"));
        });
        let link = tauri::async_runtime::block_on(manual_link(&base, "windows", "1.9.0"));
        server.join().unwrap();
        link
    }

    fn minimum(version: &str) -> String {
        format!(r#"{{"latest":"99.0.0","minimum":{{"windows":"{version}","macos":null}}}}"#)
    }

    #[test]
    fn below_the_minimum_warns() {
        // Compared as numbers: as text, 1.10.0 would sort before 1.9.0.
        for version in ["1.9.1", "1.10.0", "2.0.0"] {
            assert_eq!(offered("200 OK", &minimum(version)), Some(MANUAL_UPDATE_URL), "{version}");
        }
    }

    #[test]
    fn at_or_above_the_minimum_shows_nothing() {
        for version in ["1.9.0", "1.8.99", "0.10.10"] {
            assert_eq!(offered("200 OK", &minimum(version)), None, "{version}");
        }
    }

    #[test]
    fn no_minimum_for_this_platform_shows_nothing() {
        for body in [
            r#"{"latest":"99.0.0","minimum":{"windows":null,"macos":null}}"#,
            r#"{"latest":"99.0.0","minimum":{"windows":"","macos":null}}"#,
            r#"{"latest":"99.0.0","minimum":{"macos":"99.0.0"}}"#,
            r#"{"latest":"99.0.0"}"#,
        ] {
            assert_eq!(offered("200 OK", body), None, "{body}");
        }
    }

    #[test]
    fn a_failed_or_malformed_answer_shows_nothing() {
        for body in ["", "<html>", "[]", "null", r#"{"minimum":"99.0.0"}"#, r#"{"minimum":{"windows":99}}"#, &minimum("99"), &minimum("<b>99.0.0</b>")] {
            assert_eq!(offered("200 OK", body), None, "{body}");
        }
        assert_eq!(offered("500 Internal Server Error", &minimum("99.0.0")), None);
        // Nothing listens on a port that was just released.
        let closed = TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
        for base in [format!("http://{closed}"), "not a url".into()] {
            assert_eq!(tauri::async_runtime::block_on(manual_link(&base, "windows", "1.9.0")), None, "{base}");
        }
    }

    #[test]
    fn the_link_never_comes_from_the_response() {
        let body = r#"{"url":"https://evil.example","download":"https://evil.example","minimum":{"windows":"99.0.0","url":"https://evil.example"}}"#;
        #[cfg(feature = "desktop")]
        assert_eq!(offered("200 OK", body), Some("https://feather.rxmos.dev/download"));
        #[cfg(feature = "store")]
        assert_eq!(offered("200 OK", body), Some("ms-windows-store://downloadsandupdates"));
    }
}
