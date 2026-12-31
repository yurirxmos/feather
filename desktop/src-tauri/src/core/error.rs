use std::sync::LazyLock;

use regex::Regex;

use crate::i18n::t;

#[derive(Clone, Debug, Eq, PartialEq)]
pub enum LlmError {
    MissingApiKey,
    MissingModel,
    InvalidBaseUrl,
    Http { status: u16, message: Option<String> },
    Api(String),
    Refused,
    TimedOut,
    /// The stream stopped sending text before it said it was done.
    Stalled,
    /// The request never reached the provider.
    Network,
}

impl LlmError {
    /// Technical text for catalogs, Plus auth and commands. The panel uses `presentation()`.
    pub fn message(&self) -> String {
        match self {
            LlmError::MissingApiKey => t("Add an API key in Settings."),
            LlmError::MissingModel => t("Set a model in Settings."),
            LlmError::InvalidBaseUrl => t("The base URL in Settings is not valid."),
            LlmError::Http { status: 401, .. } => t("The provider rejected your sign-in or API key. Check it in Settings."),
            LlmError::Http { status: 429, message: None } => {
                t("The provider is limiting requests right now. Wait a moment and try again.")
            }
            LlmError::Http { status: status @ 500..=599, .. } => {
                t("The provider is having trouble right now (error {status}). Try again in a moment.").replace("{status}", &status.to_string())
            }
            LlmError::Http { status, message: Some(message) } => format!("{status}: {message}"),
            LlmError::Http { status, message: None } => {
                t("Request failed with status {status}.").replace("{status}", &status.to_string())
            }
            LlmError::Api(message) => message.clone(),
            LlmError::Refused => t("The model declined this request."),
            LlmError::TimedOut => {
                t("The model took more than 1 minute to respond. Try again or choose a faster model in Settings.")
            }
            LlmError::Stalled => t("The reply stopped arriving. Try again."),
            LlmError::Network => t("Feather could not reach the provider. Check your connection and try again."),
        }
    }

    /// The panel's main message and optional technical detail. The main message is always a
    /// fixed localized string chosen by status code (never provider text); the detail is a
    /// sanitized, redacted, character-truncated excerpt of the provider's own message.
    pub fn presentation(&self) -> (String, Option<String>) {
        match self {
            LlmError::Http { status: status @ 401, message } => (self.message(), http_detail(*status, message.as_deref())),
            LlmError::Http { status: status @ 402, message } => (
                t("The provider account is out of credit. Check your billing with the provider."),
                http_detail(*status, message.as_deref()),
            ),
            LlmError::Http { status: status @ 403, message } => (
                t("The provider refused this request. Check your plan or API key in Settings."),
                http_detail(*status, message.as_deref()),
            ),
            LlmError::Http { status: status @ (400 | 404 | 422), message } => (
                t("The provider rejected the request. Check the model or settings and try again."),
                http_detail(*status, message.as_deref()),
            ),
            LlmError::Http { status: status @ 429, message } => {
                let main = if message.as_deref().is_some_and(looks_like_quota) {
                    t("You've used up this period's allowance. It resets when your plan renews.")
                } else {
                    t("The provider is limiting requests right now. Wait a moment and try again.")
                };
                (main, http_detail(*status, message.as_deref()))
            }
            LlmError::Http { status: status @ 500..=599, message } => (self.message(), http_detail(*status, message.as_deref())),
            LlmError::Http { status, message } => (
                t("The provider couldn't complete the request. Try again in a moment."),
                http_detail(*status, message.as_deref()),
            ),
            LlmError::Api(message) => (t("The provider could not finish the reply. Try again."), sanitize_detail(message)),
            _ => (self.message(), None),
        }
    }
}

/// The technical line shown under the panel's error; at most this many characters.
const MAX_DETAIL_CHARS: usize = 300;

/// Closed list of secret names followed by `:` or `=` and a value, quoted or not. Keep the pattern and
/// the test cases identical in `LLMProvider.swift`.
/// shortcut: an unquoted value without a digit is redacted only when it ends the text or clause, so
/// "Invalid token: expected a string" stays readable; tighten if providers echo such values mid-sentence.
static NAMED_SECRET: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
        r#"(?i)((?:\b|_|access|auth|client|refresh)(?:api[ _-]?key|token|authorization|bearer|password|secret)["']?\s*[:=]\s*)(?:"[^"\\]*(?:\\.[^"\\]*)*"?|'[^']*'?|(?:bearer|basic)\s+\S+|\S*\d\S*|[^\s,;"'{}]+(\s*$|[,;}]))"#,
    )
    .expect("valid pattern")
});

fn http_detail(status: u16, message: Option<&str>) -> Option<String> {
    let raw = match message.map(str::trim).filter(|text| !text.is_empty()) {
        Some(message) => format!("{status}: {message}"),
        None => format!("HTTP {status}"),
    };
    sanitize_detail(&raw)
}

/// Whether a 429's provider text means the period allowance is spent (not a short rate limit).
/// Only used to choose the friendly wording; the HTTP status remains the source of truth.
fn looks_like_quota(message: &str) -> bool {
    let lower = message.to_lowercase();
    let normalized = lower.split_whitespace().collect::<Vec<_>>().join(" ");
    const PHRASES: &[&str] = &[
        "monthly allowance",
        "allowance spent",
        "allowance exhausted",
        "allowance exceeded",
        "quota exceeded",
        "quota exhausted",
        "insufficient quota",
        "insufficient_quota",
        "out of quota",
        "usage limit reached",
        "monthly limit reached",
    ];
    PHRASES.iter().any(|phrase| normalized.contains(phrase))
}

/// Cleans provider text for the secondary line: removes control and bidi/zero-width characters,
/// collapses whitespace, redacts echoed credentials, and truncates by characters (never bytes).
fn sanitize_detail(raw: &str) -> Option<String> {
    let mut cleaned = String::with_capacity(raw.len().min(1024));
    let mut pending_space = false;
    for ch in raw.chars() {
        if ch.is_whitespace() {
            if !cleaned.is_empty() {
                pending_space = true;
            }
            continue;
        }
        if ch.is_control() || is_bidi_or_zero_width(ch) {
            continue;
        }
        if pending_space {
            cleaned.push(' ');
            pending_space = false;
        }
        cleaned.push(ch);
    }
    let cleaned = cleaned.trim();
    if cleaned.is_empty() {
        return None;
    }

    let cleaned = NAMED_SECRET.replace_all(cleaned, "$1[redacted]$2");
    let mut masked: Vec<String> = Vec::new();
    let mut redact_next = false;
    for word in cleaned.split(' ') {
        if redact_next {
            masked.push("[redacted]".to_owned());
            redact_next = false;
            continue;
        }
        if word.eq_ignore_ascii_case("bearer") {
            masked.push(word.to_owned());
            redact_next = true;
            continue;
        }
        masked.push(mask_word(word));
    }
    let masked = masked.join(" ");
    if masked.is_empty() {
        return None;
    }

    let out = if masked.chars().count() > MAX_DETAIL_CHARS {
        let mut shortened: String = masked.chars().take(MAX_DETAIL_CHARS - 1).collect();
        shortened.push('…');
        shortened
    } else {
        masked
    };
    let out = out.trim_end().to_owned();
    (!out.is_empty()).then_some(out)
}

fn is_bidi_or_zero_width(ch: char) -> bool {
    matches!(
        ch,
        '\u{061C}' | '\u{200B}'..='\u{200F}' | '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}' | '\u{FEFF}'
    )
}

/// Redacts credential-looking tokens a provider might echo back: `key=value` with a secret-like
/// key, `sk-...`, and long opaque tokens. Ordinary words are left alone.
fn mask_word(word: &str) -> String {
    if let Some((name, value)) = word.split_once('=') {
        let lower = name.to_ascii_lowercase();
        let secret_key = ["key", "token", "secret", "password", "authorization", "auth"]
            .iter()
            .any(|needle| lower.contains(needle));
        if secret_key && !value.is_empty() {
            return format!("{name}=[redacted]");
        }
    }
    let lower = word.to_ascii_lowercase();
    if lower.starts_with("sk-") && word.len() >= 8 {
        return "[redacted]".to_owned();
    }
    let opaque = word.len() >= 24
        && word.chars().all(|ch| ch.is_ascii_alphanumeric() || matches!(ch, '.' | '_' | '~' | '+' | '/' | '-' | '='))
        && word.chars().any(|ch| ch.is_ascii_alphanumeric());
    if opaque {
        return "[redacted]".to_owned();
    }
    word.to_owned()
}

/// Parses a user-entered base URL and appends `path`, tolerating a trailing slash.
pub fn endpoint(base: &str, path: &str) -> Result<reqwest::Url, LlmError> {
    let trimmed = base.trim().trim_end_matches('/');
    let url = reqwest::Url::parse(&format!("{trimmed}{path}")).map_err(|_| LlmError::InvalidBaseUrl)?;
    if !matches!(url.scheme(), "http" | "https") || url.host_str().is_none() {
        return Err(LlmError::InvalidBaseUrl);
    }
    Ok(url)
}

/// Reads `error.message`, `error`, or `message` from a JSON error body, or returns the raw text.
pub fn error_message(body: &[u8]) -> Option<String> {
    match serde_json::from_slice::<serde_json::Value>(body) {
        Ok(json) => json
            .pointer("/error/message")
            .and_then(|value| value.as_str())
            .or_else(|| json.get("error").and_then(|value| value.as_str()))
            .or_else(|| json.get("message").and_then(|value| value.as_str()))
            // Some backends explain a rejected request in `detail`.
            .or_else(|| json.get("detail").and_then(|value| value.as_str()))
            .map(str::to_owned),
        Err(_) => {
            let text = String::from_utf8_lossy(body).trim().to_owned();
            (!text.is_empty()).then_some(text)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn endpoint_tolerates_trailing_slashes_and_rejects_other_schemes() {
        assert_eq!(endpoint("http://localhost:11434/v1/ ", "/models").unwrap().as_str(), "http://localhost:11434/v1/models");
        assert_eq!(endpoint("ftp://example.com", "/models"), Err(LlmError::InvalidBaseUrl));
        assert_eq!(endpoint("not a url", "/models"), Err(LlmError::InvalidBaseUrl));
    }

    #[test]
    fn common_http_failures_say_what_to_do() {
        assert!(LlmError::Http { status: 401, message: Some("bad key".into()) }.message().contains("Settings"));
        assert!(LlmError::Http { status: 503, message: None }.message().contains("503"));
        assert_eq!(LlmError::Http { status: 429, message: Some("Monthly allowance spent".into()) }.message(), "429: Monthly allowance spent");
        assert_eq!(LlmError::Http { status: 400, message: Some("Bad model".into()) }.message(), "400: Bad model");
    }

    #[test]
    fn presentation_keeps_http_status_as_the_source_of_truth() {
        let simple = LlmError::Http { status: 400, message: Some("Bad model".into()) }.presentation();
        assert_eq!(simple.0, t("The provider rejected the request. Check the model or settings and try again."));
        assert_eq!(simple.1.as_deref(), Some("400: Bad model"));
        for (status, key) in [
            (402, "The provider account is out of credit. Check your billing with the provider."),
            (403, "The provider refused this request. Check your plan or API key in Settings."),
            (404, "The provider rejected the request. Check the model or settings and try again."),
            (422, "The provider rejected the request. Check the model or settings and try again."),
        ] {
            let (main, detail) = LlmError::Http { status, message: Some("Nope".into()) }.presentation();
            assert_eq!(main, t(key), "status {status}");
            assert_eq!(detail.as_deref(), Some(format!("{status}: Nope").as_str()));
        }
        let (other, detail) = LlmError::Http { status: 418, message: Some("teapot".into()) }.presentation();
        assert_eq!(other, t("The provider couldn't complete the request. Try again in a moment."));
        assert_eq!(detail.as_deref(), Some("418: teapot"));
        assert_eq!(LlmError::Http { status: 418, message: None }.presentation().1.as_deref(), Some("HTTP 418"));
        assert_eq!(LlmError::Http { status: 503, message: None }.presentation().0, LlmError::Http { status: 503, message: None }.message());
        assert_eq!(LlmError::Network.presentation(), (t("Feather could not reach the provider. Check your connection and try again."), None));
    }

    #[test]
    fn quota_wording_requires_a_known_phrase_and_never_matches_partial_words() {
        for quota in ["Monthly allowance spent", "  monthly   allowance   spent ", "quota exceeded", "insufficient_quota", "Allowance exhausted"] {
            assert!(looks_like_quota(quota), "{quota}");
        }
        for rate_limit in ["more than 30 requests in a minute", "quotation", "quota", "rate limit"] {
            assert!(!looks_like_quota(rate_limit), "{rate_limit}");
        }
        let (quota_main, quota_detail) = LlmError::Http { status: 429, message: Some("Monthly allowance spent".into()) }.presentation();
        assert_eq!(quota_main, t("You've used up this period's allowance. It resets when your plan renews."));
        assert_eq!(quota_detail.as_deref(), Some("429: Monthly allowance spent"));
        let (rate_main, rate_detail) = LlmError::Http { status: 429, message: Some("Rate limit".into()) }.presentation();
        assert_eq!(rate_main, t("The provider is limiting requests right now. Wait a moment and try again."));
        assert_eq!(rate_detail.as_deref(), Some("429: Rate limit"));
    }

    #[test]
    fn details_are_plain_sanitized_redacted_and_truncated_by_character() {
        let raw = "Error <b>bold</b>\r\n\tBearer abc.def\u{202E}evil\u{200B}zero\u{0007}bell\r\nsk-secret1234567890 ghp_abcdefghijklmnopqrstuvwxyz0123456789";
        let detail = sanitize_detail(raw).unwrap();
        assert_eq!(detail, "Error <b>bold</b> Bearer [redacted] [redacted] [redacted]");
        assert_eq!(sanitize_detail(" \n\t\u{202E}\u{200B} "), None);
        assert_eq!(sanitize_detail(""), None);
        let long = "😀".repeat(400);
        let truncated = sanitize_detail(&long).unwrap();
        assert_eq!(truncated.chars().count(), 300);
        assert!(truncated.starts_with('😀'));
        assert!(truncated.ends_with('…'));
        let exactly = "é".repeat(300);
        assert_eq!(sanitize_detail(&exactly).as_deref(), Some(exactly.as_str()));
        let api = LlmError::Api("bad <script>alert(1)</script>".into()).presentation();
        assert_eq!(api.0, t("The provider could not finish the reply. Try again."));
        assert_eq!(api.1.as_deref(), Some("bad <script>alert(1)</script>"));
    }

    #[test]
    fn named_secrets_are_redacted_and_similar_messages_are_kept() {
        for (raw, expected) in [
            (r#"{"api_key": "two words", "model": "x"}"#, r#"{"api_key": [redacted], "model": "x"}"#),
            (r#"{"accessToken":"ab\"cd"}"#, r#"{"accessToken":[redacted]}"#),
            (r#"{'password': 'hunter'}"#, r#"{'password': [redacted]}"#),
            (r#"Authorization: Basic dXNlcg== rejected"#, r#"Authorization: [redacted] rejected"#),
            (r#"bearer: abc"#, r#"bearer: [redacted]"#),
            (r#"client_secret: ab12 rejected"#, r#"client_secret: [redacted] rejected"#),
            (r#"API key: abc, try again"#, r#"API key: [redacted], try again"#),
            (r#"password = "two words" rejected"#, r#"password = [redacted] rejected"#),
            (r#"token=abc rejected"#, r#"token=[redacted] rejected"#),
        ] {
            assert_eq!(sanitize_detail(raw).as_deref(), Some(expected));
        }
        for useful in [
            r#"{"max_tokens": "4096", "model": "x"}"#,
            r#"Unexpected token '<' at position 5"#,
            r#"Invalid token: expected a string"#,
            r#"Authorization header is missing"#,
            r#"max_tokens: 4096 is above the limit"#,
            r#"API keys: 3 allowed"#,
            r#"password: must be at least 8 characters"#,
            r#"secretary: ana"#,
            r#"Invalid API key provided"#,
        ] {
            assert_eq!(sanitize_detail(useful).as_deref(), Some(useful));
        }
    }

    #[test]
    fn reads_nested_and_flat_error_messages() {
        assert_eq!(error_message(br#"{"error":{"message":"Bad key"}}"#).as_deref(), Some("Bad key"));
        assert_eq!(error_message(br#"{"error":"Nope"}"#).as_deref(), Some("Nope"));
        assert_eq!(error_message(br#"{"detail":"Store must be set to false"}"#).as_deref(), Some("Store must be set to false"));
        assert_eq!(error_message(b"plain").as_deref(), Some("plain"));
        assert_eq!(error_message(b""), None);
    }
}
