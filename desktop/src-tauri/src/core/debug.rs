//! The panel's Debug section: what was sent, what the screenshot was, and what the Feather Plus
//! proxy reported. Mirrors `DebugReport.swift` in the macOS app. Metadata only, kept in memory
//! with the session and discarded when the panel closes.

use serde::Serialize;

use super::context::{ContextOptions, ScreenContext};
use super::prompt::{DebugMode, GenerationRequest, Reasoning, Role, Turn, MAX_FIELD_CHARACTERS};

/// One part of the context, as the first turn actually carried it.
#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DebugField {
    pub kind: DebugFieldKind,
    pub state: DebugState,
    pub detail: Option<DebugDetail>,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum DebugFieldKind {
    App,
    WindowTitle,
    SelectedText,
    FocusedText,
    WindowText,
    Screenshot,
}

/// `included`: sent with a value; `empty`: allowed but nothing was captured; `off`: the user left
/// it out of this request.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum DebugState {
    Included,
    Empty,
    Off,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum DebugDetail {
    /// Characters that went into the prompt after the cut, and whether the 8,000-character limit
    /// cut the value. `partial` is a window the capture itself could not read whole.
    Characters { count: usize, cut: bool, partial: bool },
    /// The screenshot that went with the request.
    Image { bytes: usize, width: Option<u32>, height: Option<u32> },
    /// The screenshot was still being taken when the request left.
    NotReady,
}

/// The screenshot actually sent, and its size.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct DebugImage {
    pub bytes: usize,
    pub width: Option<u32>,
    pub height: Option<u32>,
}

/// What the Feather Plus proxy reported in its `X-Feather-Debug-*` headers.
#[derive(Clone, Debug, Default, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DebugServer {
    pub provider: Option<String>,
    pub model: Option<String>,
    /// `forwarded`, `stripped` (the model can't read images), or `none`.
    pub image: Option<String>,
    pub image_bytes: Option<usize>,
    /// One entry per provider tried, such as `workers-ai:daily_limit` and `opencode-go:ok`.
    pub attempts: Vec<String>,
}

impl DebugServer {
    /// None when the response carries no debug headers, as for a provider other than Feather Plus
    /// or an account the proxy did not accept as an admin.
    pub fn from_headers(headers: &reqwest::header::HeaderMap) -> Option<Self> {
        let value = |name: &str| {
            headers
                .get(name)
                .and_then(|value| value.to_str().ok())
                .map(str::trim)
                .filter(|value| !value.is_empty())
                .map(str::to_owned)
        };
        let server = DebugServer {
            provider: value("x-feather-debug-provider"),
            model: value("x-feather-debug-model"),
            image: value("x-feather-debug-image"),
            image_bytes: value("x-feather-debug-image-bytes").and_then(|bytes| bytes.parse().ok()),
            attempts: value("x-feather-debug-attempts")
                .map(|attempts| attempts.split(',').map(str::to_owned).collect())
                .unwrap_or_default(),
        };
        let empty = server.provider.is_none()
            && server.model.is_none()
            && server.image.is_none()
            && server.image_bytes.is_none()
            && server.attempts.is_empty();
        (!empty).then_some(server)
    }
}

/// The on-demand "What does the AI see?" answer, kept apart from the reply.
#[derive(Clone, Debug, Default, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Vision {
    pub loading: bool,
    pub text: String,
    pub error: Option<String>,
    pub server: Option<DebugServer>,
}

/// Everything the panel's Debug section shows for one session.
#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DebugInfo {
    pub fields: Vec<DebugField>,
    /// The exact first turn the reply carried.
    pub context: String,
    pub system_prompt: String,
    pub image_bytes: Option<usize>,
    pub image_width: Option<u32>,
    pub image_height: Option<u32>,
    /// The screenshot was still being taken when the request left.
    pub image_late: bool,
    /// What Feather Plus reported, when it answered with debug headers.
    pub server: Option<DebugServer>,
    pub error: Option<String>,
    /// The reply repeated the other person and was generated again; see `echo::EchoGuard`.
    pub echo: Option<super::echo::EchoReport>,
    pub vision: Vision,
}

/// Describes every context source exactly as `prompt::first_turn` used it.
pub fn fields(context: &ScreenContext, options: ContextOptions, image: Option<DebugImage>, late: bool) -> Vec<DebugField> {
    fn text(value: &Option<String>) -> Option<String> {
        let trimmed = value.as_deref()?.trim();
        (!trimmed.is_empty()).then(|| super::prompt::neutralized(trimmed))
    }
    fn field(kind: DebugFieldKind, included: bool, value: Option<String>, partial: bool) -> DebugField {
        if !included {
            return DebugField { kind, state: DebugState::Off, detail: None };
        }
        let Some(value) = value else {
            return DebugField { kind, state: DebugState::Empty, detail: None };
        };
        let count = value.chars().count();
        DebugField {
            kind,
            state: DebugState::Included,
            detail: Some(DebugDetail::Characters {
                count: count.min(MAX_FIELD_CHARACTERS),
                cut: count > MAX_FIELD_CHARACTERS,
                partial,
            }),
        }
    }

    let app = text(&context.app_name);
    let selected = text(&context.selected_text);
    let focused = text(&context.focused_text);
    // The first turn sends the focused text only when it differs from the selection.
    let focused_sent = focused.is_some() && focused != selected;
    let mut fields = vec![
        field(DebugFieldKind::App, options.include_app, app, false),
        field(DebugFieldKind::WindowTitle, options.include_app, text(&context.window_title), false),
        field(DebugFieldKind::SelectedText, options.include_selection, selected, false),
        field(DebugFieldKind::FocusedText, options.include_focused_text, focused_sent.then_some(focused).flatten(), false),
        field(
            DebugFieldKind::WindowText,
            options.include_window_text,
            text(&context.window_text),
            context.window_text_was_truncated,
        ),
    ];
    fields.push(if !options.include_window {
        DebugField { kind: DebugFieldKind::Screenshot, state: DebugState::Off, detail: None }
    } else if let Some(image) = image {
        DebugField {
            kind: DebugFieldKind::Screenshot,
            state: DebugState::Included,
            detail: Some(DebugDetail::Image { bytes: image.bytes, width: image.width, height: image.height }),
        }
    } else {
        DebugField {
            kind: DebugFieldKind::Screenshot,
            state: DebugState::Empty,
            detail: late.then_some(DebugDetail::NotReady),
        }
    });
    fields
}

/// The Debug section for a request about to be sent.
pub fn info(request: &GenerationRequest, context: &ScreenContext, options: ContextOptions, image: Option<DebugImage>, late: bool) -> DebugInfo {
    DebugInfo {
        fields: fields(context, options, image, late),
        context: request.turns.first().map(|turn| turn.text.clone()).unwrap_or_default(),
        system_prompt: request.system.clone(),
        image_bytes: image.map(|image| image.bytes),
        image_width: image.and_then(|image| image.width),
        image_height: image.and_then(|image| image.height),
        image_late: late,
        server: None,
        error: None,
        echo: None,
        vision: Vision::default(),
    }
}

/// The on-demand "What does the AI see?" request. It asks about the exact first turn and screenshot
/// the reply carried, without changing the prompt the reply itself uses.
pub fn describe_request(context: &str, image: Option<Vec<u8>>, model: &str, session_id: &str) -> GenerationRequest {
    GenerationRequest {
        system: DESCRIBE_PROMPT.to_owned(),
        turns: vec![Turn { role: Role::User, text: format!("{context}\n\n{DESCRIBE_INSTRUCTION}") }],
        image_jpeg: image,
        model: model.to_owned(),
        max_tokens: 2_000,
        session_id: session_id.to_owned(),
        reasoning: Reasoning::ProviderDefault,
        debug: Some(DebugMode::Describe),
    }
}

const DESCRIBE_PROMPT: &str = "You are checking what another assistant was given. Read the attached screenshot and the context above, then describe, briefly and concretely, what you see and what you understand from the context. Say plainly when there is no screenshot attached. Answer in the language of the context, in plain text, with no tags or headings.";

/// The user turn that asks for the description, after the exact context the reply carried.
const DESCRIBE_INSTRUCTION: &str = "Describe the screenshot and what you understood from the context above.";

#[cfg(test)]
mod tests {
    use super::*;

    fn kinds(fields: &[DebugField]) -> Vec<DebugFieldKind> {
        fields.iter().map(|field| field.kind).collect()
    }

    #[test]
    fn every_context_source_says_included_empty_or_off() {
        let context = ScreenContext {
            app_name: Some("Mail".into()),
            window_title: Some("Inbox".into()),
            focused_text: Some("Draft".into()),
            selected_text: Some("Selected".into()),
            window_text: Some("Body".into()),
            ..Default::default()
        };
        let all = fields(&context, ContextOptions::default(), Some(DebugImage { bytes: 1_200, width: Some(1280), height: Some(800) }), false);
        assert_eq!(kinds(&all), vec![
            DebugFieldKind::App,
            DebugFieldKind::WindowTitle,
            DebugFieldKind::SelectedText,
            DebugFieldKind::FocusedText,
            DebugFieldKind::WindowText,
            DebugFieldKind::Screenshot,
        ]);
        assert!(all.iter().all(|field| field.state == DebugState::Included));

        let off = ContextOptions {
            include_app: false,
            include_focused_text: false,
            include_selection: false,
            include_window_text: false,
            include_window: false,
        };
        assert!(fields(&context, off, None, false).iter().all(|field| field.state == DebugState::Off));

        let empty = fields(&ScreenContext::default(), ContextOptions::default(), None, false);
        assert_eq!(empty[0].state, DebugState::Empty);
        assert_eq!(empty[4].state, DebugState::Empty);
        assert_eq!(empty[5].state, DebugState::Empty);
    }

    #[test]
    fn the_cut_at_eight_thousand_characters_is_reported() {
        let long = "a".repeat(MAX_FIELD_CHARACTERS + 25);
        let all = fields(&ScreenContext { window_text: Some(long), ..Default::default() }, ContextOptions::default(), None, false);
        assert_eq!(
            all[4].detail,
            Some(DebugDetail::Characters { count: MAX_FIELD_CHARACTERS, cut: true, partial: false })
        );

        let partial = fields(
            &ScreenContext { window_text: Some("Hi".into()), window_text_was_truncated: true, ..Default::default() },
            ContextOptions::default(),
            None,
            false,
        );
        assert_eq!(partial[4].detail, Some(DebugDetail::Characters { count: 2, cut: false, partial: true }));
    }

    #[test]
    fn focused_text_equal_to_the_selection_is_not_sent_twice() {
        let all = fields(
            &ScreenContext { selected_text: Some("Same".into()), focused_text: Some("Same".into()), ..Default::default() },
            ContextOptions::default(),
            None,
            false,
        );
        assert_eq!(all[2].state, DebugState::Included);
        assert_eq!(all[3].state, DebugState::Empty);
    }

    #[test]
    fn a_screenshot_that_missed_the_request_says_so() {
        let late = fields(&ScreenContext::default(), ContextOptions::default(), None, true);
        assert_eq!(late[5].state, DebugState::Empty);
        assert_eq!(late[5].detail, Some(DebugDetail::NotReady));

        let not_captured = fields(&ScreenContext::default(), ContextOptions::default(), None, false);
        assert_eq!(not_captured[5].detail, None);
    }

    #[test]
    fn reads_the_proxy_debug_headers() {
        let mut headers = reqwest::header::HeaderMap::new();
        headers.insert("x-feather-debug-provider", "opencode-go".parse().unwrap());
        headers.insert("x-feather-debug-model", "deepseek-v4.1-flash".parse().unwrap());
        headers.insert("x-feather-debug-image", "forwarded".parse().unwrap());
        headers.insert("x-feather-debug-image-bytes", "143200".parse().unwrap());
        headers.insert("x-feather-debug-attempts", "workers-ai:daily_limit,opencode-go:ok".parse().unwrap());

        let server = DebugServer::from_headers(&headers).unwrap();
        assert_eq!(server.provider.as_deref(), Some("opencode-go"));
        assert_eq!(server.model.as_deref(), Some("deepseek-v4.1-flash"));
        assert_eq!(server.image.as_deref(), Some("forwarded"));
        assert_eq!(server.image_bytes, Some(143_200));
        assert_eq!(server.attempts, vec!["workers-ai:daily_limit", "opencode-go:ok"]);
    }

    #[test]
    fn a_response_without_debug_headers_reports_nothing() {
        let mut headers = reqwest::header::HeaderMap::new();
        headers.insert("content-type", "text/event-stream".parse().unwrap());
        assert_eq!(DebugServer::from_headers(&headers), None);
    }

    #[test]
    fn the_image_read_uses_the_same_context_without_changing_the_reply_prompt() {
        let request = describe_request("Context", Some(vec![1, 2, 3]), "fast", "session");
        assert_eq!(request.debug, Some(DebugMode::Describe));
        assert_eq!(request.image_jpeg.as_deref(), Some(&[1, 2, 3][..]));
        assert!(request.turns[0].text.starts_with("Context\n\n"));
        assert!(request.system.starts_with("You are checking what another assistant was given"));
        assert!(!super::super::prompt::SYSTEM_PROMPT.contains("another assistant was given"));
    }
}
