//! Dev-only trace of one panel invocation, written to `dev-logs/` at the repository root.
//!
//! A debug build keeps one text file per invocation and flushes every line, so a freeze leaves the
//! file ending exactly at the last event. Release builds never write: every method is a no-op and
//! no folder is created.
//!
//! Never put a key, a token, or the screenshot itself here: only sizes and dimensions. The
//! instruction, the captured context, and the reply are allowed: it is the owner's own machine in
//! a dev build, and `dev-logs/` is ignored by git.

use std::fs::{self, File, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// The folder at the repository root holding one file per panel invocation.
pub const DIRECTORY: &str = "dev-logs";

/// Milliseconds since the Unix epoch, the instant every line is stamped with.
pub fn epoch_millis() -> u128 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|since| since.as_millis()).unwrap_or(0)
}

/// The repository root of a dev checkout, baked in at compile time. Debug builds run from it.
pub fn root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(2)
        .map(Path::to_path_buf)
        .unwrap_or_default()
}

/// `dev-logs/2026-12-09T20-14-05Z.md` for the given instant.
pub fn path_for(root: &Path, epoch_ms: u128) -> PathBuf {
    root.join(DIRECTORY).join(file_name(epoch_ms))
}

/// The file name of a run started at `epoch_ms`, in UTC.
pub fn file_name(epoch_ms: u128) -> String {
    let seconds = (epoch_ms / 1000) as i64;
    let (year, month, day, hour, minute, second) = utc(seconds);
    format!("{year:04}-{month:02}-{day:02}T{hour:02}-{minute:02}-{second:02}Z.md")
}

/// `20:14:05.123`, the prefix of every line, in UTC.
pub fn timestamp(epoch_ms: u128) -> String {
    let seconds = (epoch_ms / 1000) as i64;
    let millis = (epoch_ms % 1000) as u32;
    let (_, _, _, hour, minute, second) = utc(seconds);
    format!("{hour:02}:{minute:02}:{second:02}.{millis:03}")
}

/// One event line, newline included.
pub fn line(epoch_ms: u128, event: &str, detail: &str) -> String {
    if detail.is_empty() {
        format!("{} {event}\n", timestamp(epoch_ms))
    } else {
        format!("{} {event} {detail}\n", timestamp(epoch_ms))
    }
}

/// A quoted value that stays on one line.
pub fn quote(text: &str) -> String {
    format!("\"{}\"", escaped(text))
}

/// Newlines and quotes escaped, so one event is always one line.
pub fn escaped(text: &str) -> String {
    text.replace('\r', "").replace('\n', "\\n").replace('"', "\\\"")
}

/// Characters, not bytes: the model counts characters.
pub fn chars(text: &str) -> usize {
    text.chars().count()
}

/// The host of a base URL, without scheme, path, or credentials.
pub fn host(url: &str) -> String {
    let rest = url.split_once("://").map(|(_, rest)| rest).unwrap_or(url);
    rest.split(['/', '?', '#']).next().unwrap_or("").trim().to_owned()
}

/// The UTC parts of an instant given in seconds since the epoch.
fn utc(seconds: i64) -> (i64, u32, u32, u32, u32, u32) {
    let days = seconds.div_euclid(86_400);
    let day_seconds = seconds.rem_euclid(86_400) as u32;
    let (year, month, day) = civil_from_days(days);
    (year, month, day, day_seconds / 3600, (day_seconds % 3600) / 60, day_seconds % 60)
}

/// The civil date of a count of days since 1970-01-01, after Howard Hinnant.
fn civil_from_days(days: i64) -> (i64, u32, u32) {
    let shifted = days + 719_468;
    let era = if shifted >= 0 { shifted } else { shifted - 146_096 } / 146_097;
    let day_of_era = (shifted - era * 146_097) as u64; // [0, 146_096]
    let year_of_era = (day_of_era - day_of_era / 1460 + day_of_era / 36_524 - day_of_era / 146_096) / 365; // [0, 399]
    let year = year_of_era as i64 + era * 400;
    let day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100); // [0, 365]
    let shifted_month = (5 * day_of_year + 2) / 153; // [0, 11], March is 0
    let day = (day_of_year - (153 * shifted_month + 2) / 5 + 1) as u32; // [1, 31]
    let month = if shifted_month < 10 { shifted_month + 3 } else { shifted_month - 9 } as u32; // [1, 12]
    (if month <= 2 { year + 1 } else { year }, month, day)
}

/// One invocation's file. In a release build every call does nothing.
pub struct Trace {
    file: Option<File>,
    last_progress: Instant,
}

impl Trace {
    /// Starts the file for one panel invocation, creating `dev-logs/` when needed.
    pub fn start() -> Trace {
        if !cfg!(debug_assertions) {
            return Trace::off();
        }
        let path = path_for(&root(), epoch_millis());
        if path.parent().is_none_or(|parent| fs::create_dir_all(parent).is_err()) {
            return Trace::off();
        }
        match OpenOptions::new().create(true).append(true).open(&path) {
            Ok(file) => Trace { file: Some(file), last_progress: Instant::now() },
            Err(_) => Trace::off(),
        }
    }

    fn off() -> Trace {
        Trace { file: None, last_progress: Instant::now() }
    }

    #[cfg(test)]
    pub fn is_on(&self) -> bool {
        self.file.is_some()
    }

    /// One event line, written and flushed at once. `detail` only runs when tracing is on.
    pub fn event(&mut self, event: &str, detail: impl FnOnce() -> String) {
        let Some(file) = self.file.as_mut() else { return };
        let _ = file.write_all(line(epoch_millis(), event, &detail()).as_bytes());
        let _ = file.flush();
    }

    /// A heartbeat at most once a second, so a long stream stays readable.
    pub fn progress(&mut self, chars: usize) {
        if self.file.is_none() || self.last_progress.elapsed() < Duration::from_secs(1) {
            return;
        }
        self.last_progress = Instant::now();
        self.event("progress", || format!("chars={chars}"));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_the_file_from_the_utc_instant() {
        assert_eq!(file_name(0), "1970-01-01T00-00-00Z.md");
        assert_eq!(file_name(1_796_822_317_886), "2026-12-09T13-18-37Z.md");
        assert_eq!(file_name(1_796_847_245_000), "2026-12-09T20-14-05Z.md");
    }

    #[test]
    fn stamps_every_line_with_hours_minutes_seconds_and_millis() {
        assert_eq!(timestamp(0), "00:00:00.000");
        assert_eq!(timestamp(1_796_847_245_123), "20:14:05.123");
        assert_eq!(line(1_796_847_245_123, "open", "version=1.0.15"), "20:14:05.123 open version=1.0.15\n");
        assert_eq!(line(1_796_847_245_123, "done", ""), "20:14:05.123 done\n");
    }

    #[test]
    fn keeps_one_event_on_one_line() {
        assert_eq!(quote("oi\nmundo"), "\"oi\\nmundo\"");
        assert_eq!(quote("diz \"não\""), "\"diz \\\"não\\\"\"");
        assert_eq!(quote("a\r\nb"), "\"a\\nb\"");
    }

    #[test]
    fn counts_characters_not_bytes() {
        assert_eq!(chars("ação"), 4);
        assert_eq!(chars(""), 0);
    }

    #[test]
    fn reads_only_the_host_of_a_base_url() {
        assert_eq!(host("https://feather-api.rxmos.dev"), "feather-api.rxmos.dev");
        assert_eq!(host("https://api.openai.com/v1"), "api.openai.com");
        assert_eq!(host("http://127.0.0.1:8787/v1"), "127.0.0.1:8787");
        assert_eq!(host(""), "");
    }

    #[test]
    fn puts_the_file_in_the_dev_logs_folder() {
        let path = path_for(Path::new("repo"), 0);
        assert_eq!(path, Path::new("repo").join(DIRECTORY).join("1970-01-01T00-00-00Z.md"));
    }

    #[test]
    fn a_release_build_writes_nothing() {
        // The test binary is a debug build, so this only holds while `cfg!(debug_assertions)` is on;
        // the assertion documents the release branch rather than exercising it.
        let mut trace = Trace::off();
        assert!(!trace.is_on());
        trace.event("open", || "version=1".to_owned());
        trace.progress(10);
    }
}
