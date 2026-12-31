//! Owns the prompt panel for one shortcut invocation: captures context, streams the reply, and
//! inserts or copies it. Mirrors `PromptController` in the macOS app. The webview only renders
//! `PanelState` and sends intents; captured content and screenshots stay in Rust.

use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde::Serialize;
use tauri::async_runtime::JoinHandle;
use tauri::{AppHandle, Emitter, Manager, PhysicalPosition, PhysicalSize, WebviewWindow};
use tokio::sync::watch;

use crate::core::context::{ContextOptions, ScreenContext};
use crate::core::debug::{self, DebugImage, DebugInfo};
use crate::core::reply_guard::{ReplyFailure, ReplyGuard, ReplyVerdict};
use crate::core::error::LlmError;
use crate::core::placement::{self, Anchor};
use crate::core::prompt::{self, Exchange, Mode, RequestInput};
use crate::core::recent::{self, Direction, SavedConversation};
use crate::core::reply::Reply;
use crate::core::skills;
use crate::core::trace::{self, Trace};
use crate::core::turn::{self, InsertRoute, Submission, COPIED_NOTICE_DURATION};
use crate::core::pkce;
use crate::credentials;
use crate::i18n::t;
use crate::insert;
use crate::platform::{self, Rect, Target};
use crate::providers::{stream, Provider};
use crate::settings::{write_atomically, Connection, Settings, SettingsStore};
use crate::shell::{self, SETTINGS_LABEL};

pub const PANEL_LABEL: &str = "panel";
const PANEL_WIDTH: f64 = 600.0;
/// The panel grows with the screen, up to this width, so its footer does not crowd on large displays.
const PANEL_MAX_WIDTH: f64 = 760.0;
/// Share of the work area's width the panel takes when there is room to grow.
const PANEL_SHARE: f64 = 0.4;
/// Transparent room above the panel for a floating card. It is only there while a card is open.
const PANEL_HEADROOM: f64 = 240.0;

/// The panel's width in physical pixels for a work area of this physical width.
fn panel_width_for(work_area_width: impl Into<f64>, scale: f64) -> u32 {
    let logical = (work_area_width.into() / scale * PANEL_SHARE).clamp(PANEL_WIDTH, PANEL_MAX_WIDTH);
    (logical * scale).round() as u32
}

fn connection_name(connection: Connection) -> &'static str {
    match connection {
        Connection::OpenCodeGo => "openCodeGo",
        Connection::OpenAi => "openAI",
        Connection::Claude => "claude",
        Connection::FeatherPlus => "featherPlus",
    }
}

/// The host the reply is sent to, never the URL with a key or a token in it.
fn base_host(settings: &Settings) -> String {
    let url = match settings.connection {
        Connection::OpenCodeGo => crate::providers::OPENCODE_GO_BASE_URL,
        Connection::OpenAi => crate::providers::OPENAI_BASE_URL,
        Connection::Claude => crate::providers::CLAUDE_BASE_URL,
        Connection::FeatherPlus => settings.plus_base_url.as_str(),
    };
    trace::host(url)
}

fn open_line(settings: &Settings, session_id: &str) -> String {
    format!(
        "version={} connection={} model={} host={} session={}",
        env!("CARGO_PKG_VERSION"),
        connection_name(settings.connection),
        trace::quote(&settings.model),
        trace::quote(&base_host(settings)),
        session_id
    )
}

/// A screenshot's dimensions and size; never the image itself.
fn image_line(image: Option<&[u8]>) -> String {
    let Some(bytes) = image else { return "none".to_owned() };
    let dimensions = image::ImageReader::new(std::io::Cursor::new(bytes))
        .with_guessed_format()
        .ok()
        .and_then(|reader| reader.into_dimensions().ok());
    match dimensions {
        Some((width, height)) => format!("{width}x{height} {}B", bytes.len()),
        None => format!("?x? {}B", bytes.len()),
    }
}

fn reply_line(reply: &Reply) -> String {
    let shown = if !reply.suggestion.is_empty() {
        "suggestion"
    } else if !reply.answer.is_empty() {
        "answer"
    } else {
        "none"
    };
    format!(
        "shown={shown} answer={} suggestion={}",
        trace::quote(&reply.answer),
        trace::quote(&reply.suggestion)
    )
}

fn request_line(request: &prompt::GenerationRequest) -> String {
    let reasoning = match request.reasoning {
        prompt::Reasoning::Minimal => "minimal",
        prompt::Reasoning::ProviderDefault => "providerDefault",
    };
    format!(
        "turns={} first_chars={} max_tokens={} reasoning={} image={}",
        request.turns.len(),
        request.turns.first().map(|turn| trace::chars(&turn.text)).unwrap_or(0),
        request.max_tokens,
        reasoning,
        request.image_jpeg.is_some()
    )
}

fn capture_line(context: &ScreenContext, elapsed: Duration) -> String {
    let chars = |value: Option<&str>| value.map(trace::chars).unwrap_or(0);
    format!(
        "app={} title={} app_chars={} title_chars={} selection_chars={} field_chars={} window_chars={} image={} ms={}",
        trace::quote(context.app_name.as_deref().unwrap_or("")),
        trace::quote(context.window_title.as_deref().unwrap_or("")),
        chars(context.app_name.as_deref()),
        chars(context.window_title.as_deref()),
        chars(context.selected_text.as_deref()),
        chars(context.focused_text.as_deref()),
        chars(context.window_text.as_deref()),
        image_line(context.screenshot_jpeg.as_deref()),
        elapsed.as_millis()
    )
}
const PANEL_INSET: f64 = 18.0;
/// Every published delta re-renders the panel; a few updates per second still read as typing.
const STREAM_PUBLISH_INTERVAL: Duration = Duration::from_millis(80);

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum CaptureStatus {
    ReadingScreen,
    CapturingWindow,
}

/// What `PanelView` renders. Holds no captured text beyond the selection preview.
#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PanelState {
    app_name: Option<String>,
    selected_preview: Option<String>,
    has_focused_text: bool,
    has_window_text: bool,
    window_text_was_truncated: bool,
    /// The shortcut was pressed while typing in a field, such as a message or email body.
    focus_is_in_text_field: bool,
    options: ContextOptions,
    is_capturing: bool,
    capture_status: Option<CaptureStatus>,
    /// The text to insert.
    result: String,
    streaming_result: String,
    /// What Feather says to the user, in assistant mode only.
    answer: String,
    streaming_answer: String,
    is_generating: bool,
    /// Milliseconds since the Unix epoch.
    generation_started_at: Option<u64>,
    error_message: Option<String>,
    /// Optional technical line under `error_message`, sanitized and truncated; never announced.
    error_detail: Option<String>,
    notice: Option<String>,
    /// Whether `notice` reports something done, such as a copy, rather than something to review.
    notice_is_success: bool,
    /// Shown alone, briefly, after a reply was pasted, while the target app has the keyboard.
    /// No provider is connected yet, so the panel only offers to open Settings.
    needs_setup: bool,
    /// The app Insert pastes into; `None` when the reply goes to Feather's own window or nowhere.
    insert_target: Option<String>,
    /// How many times the shortcut has read the screen for this conversation.
    capture_count: u32,
    has_screenshot: bool,
    /// How many recent conversations ↑ can bring back.
    recent_count: usize,
    /// Bumped on every show so the view re-focuses its text field.
    focus_token: u64,
    /// An instruction to put back in the field, such as after cancelling.
    restore_instruction: Option<String>,
    /// Changes whenever `restore_instruction` is set, so the view applies it once.
    restore_token: u64,
    /// Set while ↑ and ↓ show a recent conversation.
    browsing: Option<Browsing>,
    /// The last instruction was a question on a connection that only assists typing.
    suggests_plus: bool,
    /// The admin Debug section, in memory only; nil unless an admin turned it on.
    debug: Option<DebugInfo>,
    /// Whether the panel can fetch the screenshot the debug section shows.
    has_debug_image: bool,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Browsing {
    /// 1 is the newest saved conversation.
    position: usize,
    count: usize,
    instruction: String,
}

#[derive(Default)]
struct Session {
    context: ScreenContext,
    options: ContextOptions,
    result: String,
    streaming_result: String,
    answer: String,
    streaming_answer: String,
    is_generating: bool,
    generation_started_at: Option<u64>,
    error_message: Option<String>,
    error_detail: Option<String>,
    notice: Option<String>,
    notice_is_success: bool,
    needs_setup: bool,
    insert_target: Option<String>,
    capture_count: u32,
    recent_count: usize,
    /// Whether the target's focused field takes a password.
    focused_field_is_secure: bool,
    /// The last request went without the screenshot because it was not ready within
    /// `turn::SCREENSHOT_WAIT`.
    screenshot_skipped: bool,
    /// What the panel's Debug section shows. In memory only; nil unless an admin turned it on.
    debug: Option<DebugInfo>,
    /// The screenshot exactly as the debug request sent it, for the panel's thumbnail.
    sent_image: Option<Vec<u8>>,
    is_capturing: bool,
    capture_status: Option<CaptureStatus>,
    focus_token: u64,
    restore_instruction: Option<String>,
    restore_token: u64,
    history: Vec<Exchange>,
    last_instruction: String,
    /// The turn state before the running generation, restored when it is cancelled.
    turn_before_generation: Option<(Vec<Exchange>, String)>,
    /// Which recent conversation ↑ brought back: `None` is this panel's own, 0 the newest saved one.
    browsing_index: Option<usize>,
    browsing_count: usize,
    /// This panel's own conversation, put back when ↓ returns to it.
    own_conversation: Option<SavedConversation>,
    /// The saved conversation shown or refined here, replaced when this one is saved.
    restored_from: Option<SavedConversation>,
    session_id: String,
    is_suspended_for_recapture: bool,
    /// When and over which app the panel was hidden for a recapture.
    suspended_at: Option<Instant>,
    suspended_app: Option<AppIdentity>,
    /// The last instruction was a question on a connection that only assists typing.
    suggests_plus: bool,
}

/// Tells apps apart for resuming a hidden session: the process, and its id where there is no pid.
type AppIdentity = (u32, Option<String>);

fn app_identity(target: Option<&Target>) -> Option<AppIdentity> {
    target.map(|target| (target.pid, target.app_id.clone()))
}

impl Session {
    fn reset(&mut self, include_window: bool) {
        let focus_token = self.focus_token;
        let restore_token = self.restore_token;
        *self = Session {
            options: ContextOptions { include_window, ..ContextOptions::default() },
            session_id: pkce::random_string(16),
            focus_token,
            restore_token,
            ..Session::default()
        };
    }

    /// Clears the conversation but keeps what was captured, so a new one starts on the same screen.
    fn start_new_conversation(&mut self) {
        let fresh = Session::default();
        self.result = fresh.result;
        self.streaming_result = fresh.streaming_result;
        self.answer = fresh.answer;
        self.streaming_answer = fresh.streaming_answer;
        self.is_generating = false;
        self.generation_started_at = None;
        self.error_message = None;
        self.error_detail = None;
        self.notice = None;
        self.notice_is_success = false;
        self.suggests_plus = false;
        self.history.clear();
        self.last_instruction.clear();
        self.browsing_index = None;
        self.browsing_count = 0;
        self.own_conversation = None;
        self.restored_from = None;
        self.turn_before_generation = None;
        self.screenshot_skipped = false;
        self.debug = None;
        self.sent_image = None;
        self.restore_instruction = None;
        self.session_id = pkce::random_string(16);
        self.focus_token += 1;
    }

    fn conversation(&self) -> Option<SavedConversation> {
        recent::conversation(&self.history, &self.last_instruction, &self.answer, &self.result)
    }

    /// The last response as the model wrote it, so a refinement keeps its format.
    fn raw_result(&self) -> String {
        Reply { answer: self.answer.clone(), suggestion: self.result.clone() }.raw()
    }

    /// Undoes the running generation's turn and puts its instruction back for editing.
    fn roll_back_generation(&mut self) {
        if !self.is_generating {
            return;
        }
        let instruction = std::mem::take(&mut self.last_instruction);
        if let Some((history, last_instruction)) = self.turn_before_generation.take() {
            self.history = history;
            self.last_instruction = last_instruction;
        }
        self.streaming_result.clear();
        self.streaming_answer.clear();
        self.generation_started_at = None;
        self.is_generating = false;
        self.restore_instruction = Some(instruction);
        self.restore_token += 1;
    }

    fn state(&self) -> PanelState {
        let context = &self.context;
        PanelState {
            app_name: context.app_name.clone(),
            selected_preview: context.selected_text.as_ref().map(|text| text.replace('\n', " ").chars().take(240).collect()),
            has_focused_text: context.focused_text.is_some(),
            has_window_text: context.window_text.is_some(),
            window_text_was_truncated: context.window_text_was_truncated,
            focus_is_in_text_field: context.focus_is_in_text_field,
            options: self.options,
            is_capturing: self.is_capturing,
            capture_status: self.capture_status,
            result: self.result.clone(),
            streaming_result: self.streaming_result.clone(),
            answer: self.answer.clone(),
            streaming_answer: self.streaming_answer.clone(),
            is_generating: self.is_generating,
            generation_started_at: self.generation_started_at,
            error_message: self.error_message.clone(),
            error_detail: self.error_detail.clone(),
            notice: self.notice.clone(),
            notice_is_success: self.notice_is_success,
            needs_setup: self.needs_setup,
            insert_target: self.insert_target.clone(),
            capture_count: self.capture_count,
            has_screenshot: context.screenshot_jpeg.is_some(),
            recent_count: self.recent_count,
            focus_token: self.focus_token,
            restore_instruction: self.restore_instruction.clone(),
            restore_token: self.restore_token,
            browsing: self.browsing_index.map(|index| Browsing {
                position: index + 1,
                count: self.browsing_count,
                instruction: self.last_instruction.clone(),
            }),
            suggests_plus: self.suggests_plus,
            debug: self.debug.clone(),
            has_debug_image: self.debug.is_some() && self.sent_image.is_some(),
        }
    }
}

#[derive(Default)]
struct Inner {
    session: Session,
    target: Option<Target>,
    /// Whether Feather's own Settings window, such as the welcome guide's practice box, had focus
    /// when the shortcut was pressed. Replies go straight into its field instead of being pasted.
    own_window: bool,
    /// Bumped whenever the panel hides, so late capture results are dropped.
    epoch: u64,
    is_presenting: bool,
    anchor: Option<Anchor>,
    /// The top of the work area the panel is on; a tall reply slides it down rather than past it.
    work_area_top: Option<i32>,
    /// The panel's width in physical pixels, chosen from the work area when the panel is placed.
    panel_width: Option<u32>,
    /// The panel's content height in logical pixels, as the webview last measured it.
    panel_content_height: Option<f64>,
    /// Whether the window has room above the panel for a floating card.
    panel_headroom: bool,
    capture_task: Option<JoinHandle<()>>,
    screenshot_task: Option<JoinHandle<()>>,
    generation_task: Option<JoinHandle<()>>,
    /// The on-demand "What does the AI see?" request, kept apart from the reply.
    vision_task: Option<JoinHandle<()>>,
    notice_task: Option<JoinHandle<()>>,
    /// True once the text capture of this show has finished; generation waits for it.
    captured: Option<watch::Sender<bool>>,
    /// Set while this show's screenshot is being taken; generation waits for it, up to
    /// `turn::SCREENSHOT_WAIT`.
    screenshot_taken: Option<watch::Sender<bool>>,
    /// The last few conversations, newest first, and the file that keeps them on this computer.
    recent: Vec<SavedConversation>,
    recent_path: Option<PathBuf>,
    /// Dev-only file trace of this panel invocation; nil in release builds.
    trace: Option<Trace>,
}

impl Inner {
    /// Keeps the finished conversation on this computer for ↑. Screen context is not part of it.
    fn save_conversation(&mut self) {
        if self.session.is_generating {
            return;
        }
        let Some(conversation) = self.session.conversation() else { return };
        let updated = recent::saving(conversation, self.session.restored_from.as_ref(), &self.recent);
        if updated == self.recent {
            return;
        }
        self.recent = updated;
        if let Some(path) = &self.recent_path {
            if let Err(error) = write_atomically(path, &recent::encode(&self.recent)) {
                eprintln!("Feather could not save recent conversations: {error}");
            }
        }
    }

    /// Stops capturing; `everything` also stops the generation and the copied notice timer.
    fn abort_tasks(&mut self, everything: bool) {
        for task in [self.capture_task.take(), self.screenshot_task.take()].into_iter().flatten() {
            task.abort();
        }
        // The image read is a debug action of its own; hiding the panel ends it either way.
        if let Some(task) = self.vision_task.take() {
            task.abort();
        }
        if let Some(debug) = self.session.debug.as_mut() {
            debug.vision.loading = false;
        }
        if everything {
            for task in [self.generation_task.take(), self.notice_task.take()].into_iter().flatten() {
                task.abort();
            }
        }
        for sender in [self.captured.take(), self.screenshot_taken.take()].into_iter().flatten() {
            let _ = sender.send(true);
        }
    }
}

#[derive(Clone)]
pub struct PromptController {
    app: AppHandle,
    inner: Arc<Mutex<Inner>>,
}

impl PromptController {
    pub fn new(app: AppHandle) -> Self {
        let recent_path = app.path().app_data_dir().ok().map(|dir| dir.join("recent-conversations.json"));
        let recent = recent::decode(recent_path.as_ref().and_then(|path| std::fs::read(path).ok()).as_deref());
        let inner = Inner { recent, recent_path, ..Inner::default() };
        Self { app, inner: Arc::new(Mutex::new(inner)) }
    }

    fn lock(&self) -> MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    fn panel(&self) -> Option<WebviewWindow> {
        self.app.get_webview_window(PANEL_LABEL)
    }

    fn settings(&self) -> crate::settings::Settings {
        self.app.state::<SettingsStore>().current()
    }

    fn publish(&self, inner: &Inner) {
        let _ = self.app.emit_to(PANEL_LABEL, "prompt-state", inner.session.state());
    }

    pub fn state(&self) -> PanelState {
        self.lock().session.state()
    }

    pub fn toggle(&self) {
        let visible = self.panel().and_then(|panel| panel.is_visible().ok()).unwrap_or(false);
        let inner = self.lock();
        let suspends = visible || inner.is_presenting;
        drop(inner);
        if suspends {
            self.suspend_for_recapture();
        } else {
            self.show();
        }
    }

    // MARK: Showing

    fn show(&self) {
        // Settings > Replies changed on another computer reach this one by the next reply.
        crate::reply_sync::pull(&self.app, true);
        // Remember the target before the panel takes keyboard focus.
        let target = platform::foreground_target();
        let own_window = target.is_none()
            && self.app.get_webview_window(SETTINGS_LABEL).and_then(|window| window.is_focused().ok()).unwrap_or(false);
        if !shell::has_credentials(&self.app) {
            self.show_setup_needed();
            return;
        }
        let settings = self.settings();
        let provider = self.provider_for_preconnect(settings.connection, &settings.plus_base_url);
        {
            let mut inner = self.lock();
            if inner.session.is_suspended_for_recapture {
                let same_app = app_identity(target.as_ref()) == inner.session.suspended_app;
                let hidden_for = inner.session.suspended_at.map(|at| at.elapsed()).unwrap_or(Duration::MAX);
                if !turn::resumes_suspended_session(same_app, hidden_for) {
                    // A reply still running for the other app is dropped rather than shown here.
                    if let Some(task) = inner.generation_task.take() {
                        task.abort();
                    }
                    inner.session.roll_back_generation();
                    inner.session.is_suspended_for_recapture = false;
                }
            }
            if inner.session.is_suspended_for_recapture {
                inner.session.options.include_window = settings.include_screenshot;
            } else {
                inner.save_conversation();
                inner.session.reset(settings.include_screenshot);
            }
            inner.session.insert_target = target.as_ref().and_then(|target| target.app_name.clone());
            inner.session.recent_count = inner.recent.len();
            inner.target = target;
            inner.own_window = own_window;
            inner.is_presenting = true;
        }
        // Connecting can take seconds on a cold or flaky network; do it while the user types.
        if let Some(provider) = provider {
            tauri::async_runtime::spawn(async move { stream::preconnect(&provider).await });
        }
        self.start_capture(settings.include_screenshot);
    }

    /// Without a provider there is nothing to generate with, so nothing is captured: the panel
    /// says what is missing and Enter opens Settings.
    fn show_setup_needed(&self) {
        let mut inner = self.lock();
        inner.abort_tasks(true);
        inner.epoch += 1;
        inner.session.roll_back_generation();
        inner.save_conversation();
        inner.session.reset(false);
        inner.session.needs_setup = true;
        inner.trace = None;
        inner.target = None;
        inner.own_window = false;
        inner.is_presenting = true;
        drop(inner);
        self.position_panel(None);
        self.present_panel();
    }

    /// Hides the panel without discarding the session, so the user can scroll and capture again.
    /// A running generation keeps going, so clicking away to reread the conversation loses nothing.
    /// Only the same app, within `turn::RESUME_WINDOW`, picks the session up again.
    pub fn suspend_for_recapture(&self) {
        let mut inner = self.lock();
        inner.abort_tasks(false);
        inner.epoch += 1;
        inner.session.is_capturing = false;
        inner.session.capture_status = None;
        inner.session.is_suspended_for_recapture = !inner.session.needs_setup;
        inner.session.suspended_at = Some(Instant::now());
        inner.session.suspended_app = app_identity(inner.target.as_ref());
        inner.is_presenting = false;
        drop(inner);
        if let Some(panel) = self.panel() {
            let _ = panel.hide();
        }
    }

    /// Esc stops a running reply; otherwise it closes, and ↑ brings the conversation back.
    pub fn dismiss(&self) {
        if self.lock().session.is_generating {
            self.cancel_generation();
        } else {
            self.close();
        }
    }

    /// Closes the panel and discards everything captured for this invocation.
    pub fn close(&self) {
        let mut inner = self.lock();
        inner.abort_tasks(true);
        inner.epoch += 1;
        inner.is_presenting = false;
        inner.target = None;
        inner.own_window = false;
        inner.session.roll_back_generation();
        inner.save_conversation();
        inner.session.reset(false);
        inner.trace = None;
        self.publish(&inner);
        drop(inner);
        if let Some(panel) = self.panel() {
            let _ = panel.hide();
        }
    }

    pub fn open_settings(&self) {
        self.close();
        shell::show_settings(&self.app);
    }

    fn start_capture(&self, include_screenshot: bool) {
        let mut inner = self.lock();
        let Some(target) = inner.target.clone() else {
            drop(inner);
            self.position_panel(None);
            self.present_panel();
            return;
        };
        let epoch = inner.epoch;
        // One trace file per invocation, in dev builds only.
        let settings = self.settings();
        let session_id = inner.session.session_id.clone();
        let mut trace = Trace::start();
        trace.event("open", || open_line(&settings, &session_id));
        inner.trace = Some(trace);
        inner.session.context.app_name = target.app_name.clone();
        inner.session.context.app_id = target.app_id.clone();
        inner.session.is_capturing = true;
        inner.session.capture_status = Some(CaptureStatus::ReadingScreen);
        let (captured, _) = watch::channel(false);
        inner.captured = Some(captured);
        // Open the panel as soon as the window's position is known; the field stays disabled while
        // the window text is read. Where the screenshot must be taken before the panel covers the
        // window, the panel still waits for it.
        let shot_first = include_screenshot && platform::CAPTURES_SCREENSHOT_BEFORE_PANEL;
        // Created now rather than when the screenshot starts, so a prompt submitted before then
        // still waits for it.
        inner.screenshot_taken = (include_screenshot && !shot_first).then(|| watch::channel(false).0);
        drop(inner);

        if !shot_first {
            self.position_panel(platform::window_frame(&target));
            self.present_panel();
        }

        let controller = self.clone();
        let capture_started = Instant::now();
        let task = tauri::async_runtime::spawn(async move {
            let capture_target = target.clone();
            let Ok((snapshot, early_screenshot)) = tauri::async_runtime::spawn_blocking(move || {
                let screenshot = shot_first.then(|| platform::screenshot_jpeg(&capture_target, None)).flatten();
                (platform::capture(&capture_target), screenshot)
            })
            .await
            else {
                return;
            };

            {
                let mut inner = controller.lock();
                if inner.epoch != epoch {
                    return;
                }
                let context = &mut inner.session.context;
                context.window_title = snapshot.window_title.clone().or(context.window_title.take());
                context.focused_text = snapshot.focused_text.clone().or(context.focused_text.take());
                context.selected_text = snapshot.selected_text.clone().or(context.selected_text.take());
                context.window_text = turn::merge_window_text(snapshot.window_text.clone(), context.window_text.take());
                context.window_text_was_truncated |= snapshot.window_text_was_truncated;
                context.focus_is_in_text_field |= snapshot.focus_is_in_text_field;
                inner.session.focused_field_is_secure = snapshot.focused_field_is_secure;
                inner.session.capture_count += 1;
                let line = capture_line(&inner.session.context, capture_started.elapsed());
                if let Some(trace) = inner.trace.as_mut() {
                    trace.event("capture", || line);
                }
                if let Some(captured) = inner.captured.take() {
                    let _ = captured.send(true);
                }
            }
            if shot_first {
                controller.position_panel(snapshot.window_frame);
                controller.present_panel();
            }

            let mut inner = controller.lock();
            if inner.epoch != epoch {
                return;
            }
            if !include_screenshot || shot_first {
                if early_screenshot.is_some() {
                    inner.session.context.screenshot_jpeg = early_screenshot;
                }
                inner.session.is_capturing = false;
                inner.session.capture_status = None;
                controller.publish(&inner);
                return;
            }
            // A screenshot improves visual context but must not hold a submitted prompt for long:
            // it runs after the text capture, and generation waits for it only up to
            // `turn::SCREENSHOT_WAIT`.
            inner.session.capture_status = Some(CaptureStatus::CapturingWindow);
            controller.publish(&inner);
            let frame = snapshot.window_frame;
            let screenshot_controller = controller.clone();
            inner.screenshot_task = Some(tauri::async_runtime::spawn(async move {
                let jpeg = tauri::async_runtime::spawn_blocking(move || platform::screenshot_jpeg(&target, frame)).await.ok().flatten();
                let mut inner = screenshot_controller.lock();
                if inner.epoch != epoch {
                    return;
                }
                inner.session.context.screenshot_jpeg = jpeg;
                inner.session.is_capturing = false;
                inner.session.capture_status = None;
                let line = image_line(inner.session.context.screenshot_jpeg.as_deref());
                if let Some(trace) = inner.trace.as_mut() {
                    trace.event("capture", || format!("image={line} late=1"));
                }
                if let Some(taken) = inner.screenshot_taken.take() {
                    let _ = taken.send(true);
                }
                screenshot_controller.publish(&inner);
            }));
        });
        self.lock().capture_task = Some(task);
    }

    /// Places the panel at the bottom of the target window's monitor, or the one under the
    /// pointer when the window is unknown.
    fn position_panel(&self, window_frame: Option<Rect>) {
        let Some(panel) = self.panel() else { return };
        let point = match window_frame {
            Some(frame) => (f64::from(frame.x) + f64::from(frame.width) / 2.0, f64::from(frame.y) + f64::from(frame.height) / 2.0),
            None => self.app.cursor_position().map(|position| (position.x, position.y)).unwrap_or((0.0, 0.0)),
        };
        let monitor = self
            .app
            .monitor_from_point(point.0, point.1)
            .ok()
            .flatten()
            .or_else(|| self.app.primary_monitor().ok().flatten());
        let Some(monitor) = monitor else { return };
        let scale = monitor.scale_factor();
        let area = monitor.work_area();
        let work_area = Rect { x: area.position.x, y: area.position.y, width: area.size.width, height: area.size.height };
        let width = panel_width_for(work_area.width, scale);
        let anchor = placement::anchor(width, window_frame, work_area, (PANEL_INSET * scale).round() as i32);
        {
            let mut inner = self.lock();
            inner.anchor = Some(anchor);
            inner.work_area_top = Some(work_area.y);
            inner.panel_width = Some(width);
        }
        let height = panel.outer_size().map(|size| size.height).unwrap_or(80);
        let _ = panel.set_position(PhysicalPosition::new(anchor.x, anchor.bottom - height as i32));
    }

    /// Resizes the panel to its content, growing upward from the anchored bottom edge.
    pub fn resize_panel(&self, height: f64) {
        self.lock().panel_content_height = Some(height);
        self.apply_panel_size();
    }

    /// Makes room above the panel for a floating card, or gives it back when the card closes.
    pub fn set_panel_headroom(&self, open: bool) {
        self.lock().panel_headroom = open;
        self.apply_panel_size();
    }

    fn apply_panel_size(&self) {
        let Some(panel) = self.panel() else { return };
        let scale = panel.scale_factor().unwrap_or(1.0);
        let (height, headroom, anchor, top, width) = {
            let inner = self.lock();
            (inner.panel_content_height.unwrap_or(40.0), inner.panel_headroom, inner.anchor, inner.work_area_top, inner.panel_width)
        };
        let extra = if headroom { PANEL_HEADROOM } else { 0.0 };
        let width = width.unwrap_or_else(|| (PANEL_WIDTH * scale).round() as u32);
        let size = PhysicalSize::new(width, ((height.max(40.0) + extra) * scale).round() as u32);
        let _ = panel.set_size(size);
        if let Some(anchor) = anchor {
            let y = anchor.bottom - size.height as i32;
            let _ = panel.set_position(PhysicalPosition::new(anchor.x, top.map_or(y, |top| y.max(top))));
        }
    }

    fn present_panel(&self) {
        let mut inner = self.lock();
        if !inner.is_presenting {
            return;
        }
        inner.is_presenting = false;
        inner.session.is_suspended_for_recapture = false;
        inner.session.focus_token += 1;
        self.publish(&inner);
        drop(inner);
        // The room for the floating card is set while the panel is still hidden, so showing it
        // never resizes the window on screen.
        self.set_panel_headroom(true);
        if let Some(panel) = self.panel() {
            let _ = panel.set_focusable(true);
            let _ = panel.show();
            let _ = panel.set_focus();
        }
    }

    // MARK: Actions

    pub fn submit(&self, instruction: &str) {
        let submission = {
            let inner = self.lock();
            if inner.session.needs_setup {
                drop(inner);
                self.open_settings();
                return;
            }
            turn::submission(instruction, &inner.session.result, &inner.session.answer, inner.session.is_generating)
        };
        match submission {
            Submission::Generate(text) => self.generate(text),
            Submission::Insert => self.insert(),
            Submission::Copy => self.copy_result(),
            Submission::None => {}
        }
    }

    /// A new instruction after a result refines that result.
    fn generate(&self, instruction: String) {
        let mut inner = self.lock();
        let session = &mut inner.session;
        session.turn_before_generation = Some((session.history.clone(), session.last_instruction.clone()));
        let raw = session.raw_result();
        session.history = turn::history(&session.history, &session.last_instruction, &raw, session.is_generating);
        session.last_instruction = instruction;
        // A refined conversation is this panel's own again, and replaces the one it came from.
        session.browsing_index = None;
        drop(inner);
        self.run();
    }

    pub fn regenerate(&self) {
        let mut inner = self.lock();
        if inner.session.last_instruction.is_empty() || inner.session.is_generating {
            return;
        }
        let session = &mut inner.session;
        session.turn_before_generation = Some((session.history.clone(), session.last_instruction.clone()));
        drop(inner);
        self.run();
    }

    /// Stops the stream, keeps the previous result, and puts the instruction back for editing.
    pub fn cancel_generation(&self) {
        let mut inner = self.lock();
        if !inner.session.is_generating {
            return;
        }
        if let Some(task) = inner.generation_task.take() {
            task.abort();
        }
        inner.session.roll_back_generation();
        self.publish(&inner);
    }

    /// Ctrl+N: saves this conversation for ↑ and starts a new one on the same screen.
    pub fn start_new_conversation(&self) {
        let mut inner = self.lock();
        if inner.session.needs_setup {
            return;
        }
        for task in [inner.generation_task.take(), inner.vision_task.take(), inner.notice_task.take()].into_iter().flatten() {
            task.abort();
        }
        inner.session.roll_back_generation();
        inner.save_conversation();
        inner.session.start_new_conversation();
        inner.session.recent_count = inner.recent.len();
        self.publish(&inner);
    }

    /// ↑ and ↓ with an empty field move through recent conversations.
    pub fn browse(&self, direction: Direction) {
        let mut inner = self.lock();
        if inner.session.is_generating {
            return;
        }
        let index = recent::browse(inner.session.browsing_index, direction, inner.recent.len());
        if index == inner.session.browsing_index {
            return;
        }
        let saved = index.map(|index| inner.recent[index].clone());
        let count = inner.recent.len();
        let session = &mut inner.session;
        if session.browsing_index.is_none() {
            session.own_conversation = session.conversation();
        }
        let shown = saved.clone().or_else(|| session.own_conversation.clone()).unwrap_or_default();
        session.history = shown.history;
        session.last_instruction = shown.last_instruction;
        session.answer = shown.answer;
        session.result = shown.result;
        session.restored_from = saved;
        session.browsing_index = index;
        session.browsing_count = count;
        session.error_message = None;
        session.error_detail = None;
        session.notice = None;
        session.suggests_plus = false;
        self.publish(&inner);
    }

    pub fn toggle_option(&self, option: &str) {
        let mut inner = self.lock();
        let options = &mut inner.session.options;
        match option {
            "app" => options.include_app = !options.include_app,
            "selection" => options.include_selection = !options.include_selection,
            "windowText" => options.include_window_text = !options.include_window_text,
            "window" => options.include_window = !options.include_window,
            _ => return,
        }
        self.publish(&inner);
    }

    fn run(&self) {
        let settings = self.settings();
        // Only the paid plans answer questions; the free version assists typing.
        let mode = if settings.connection == Connection::FeatherPlus { Mode::Assistant } else { Mode::TypeAssist };
        let submitted = Instant::now();
        let mut inner = self.lock();
        if let Some(task) = inner.generation_task.take() {
            task.abort();
        }
        // A new reply starts a new debug snapshot; an image read of the old one must not land in it.
        if let Some(task) = inner.vision_task.take() {
            task.abort();
        }
        if let Some(debug) = inner.session.debug.as_mut() {
            debug.vision.loading = false;
        }
        let session = &mut inner.session;
        session.streaming_result.clear();
        session.streaming_answer.clear();
        session.error_message = None;
        session.error_detail = None;
        session.notice = None;
        session.screenshot_skipped = false;
        session.suggests_plus = mode == Mode::TypeAssist && settings.plus_enabled && turn::looks_like_question(&session.last_instruction);
        session.is_generating = true;
        session.generation_started_at = Some(now_millis());
        let instruction_line = format!("history={} text={}", session.history.len(), trace::quote(&session.last_instruction));
        if let Some(trace) = inner.trace.as_mut() {
            trace.event("instruction", || instruction_line);
        }
        let mut captured = inner.captured.as_ref().map(|sender| sender.subscribe());
        let mut screenshot_taken = inner.screenshot_taken.as_ref().map(|sender| sender.subscribe());
        self.publish(&inner);

        let controller = self.clone();
        let task = tauri::async_runtime::spawn(async move {
            if let Some(captured) = captured.as_mut() {
                let _ = captured.wait_for(|done| *done).await;
            }
            if let Some(taken) = screenshot_taken.as_mut() {
                let wait = tokio::time::timeout(turn::SCREENSHOT_WAIT, taken.wait_for(|done| *done));
                if wait.await.is_err() {
                    // Sent with text only; a screenshot that arrives later goes with the next request.
                    let mut inner = controller.lock();
                    inner.session.screenshot_skipped = inner.session.options.include_window;
                }
            }
            let provider = match controller.provider(settings.connection, &settings.plus_base_url).await {
                Ok(provider) => provider,
                Err(message) => {
                    let mut inner = controller.lock();
                    let line = format!(
                        "outcome=provider total_ms={} error={}",
                        submitted.elapsed().as_millis(),
                        trace::quote(&message)
                    );
                    if let Some(trace) = inner.trace.as_mut() {
                        trace.event("failed", || line);
                    }
                    Self::fail(&mut inner.session, message);
                    controller.publish(&inner);
                    return;
                }
            };
            // Debug is for an admin's account only. The proxy checks again for Feather Plus, and
            // the panel keeps everything below in memory until it closes.
            let debug_on = settings.debug_enabled && credentials::plus_token().is_some();
            let (request, debug_info, sent_image, mut guard) = {
                let inner = controller.lock();
                let session = &inner.session;
                let guard = ReplyGuard::new(&session.last_instruction, &session.context, session.options);
                let writing_preferences = settings.reply_style().writing_preferences(&settings.custom_instructions);
                let enabled_skills = skills::enabled_instructions(&settings.skills);
                let mut request = prompt::request(RequestInput {
                    instruction: &session.last_instruction,
                    context: &session.context,
                    options: session.options,
                    history: &session.history,
                    model: &settings.model,
                    session_id: &session.session_id,
                    custom_instructions: &writing_preferences,
                    skills: &enabled_skills,
                    mode,
                });
                if debug_on {
                    request.debug = Some(prompt::DebugMode::Metadata);
                }
                let image = request.image_jpeg.as_ref().map(|jpeg| {
                    let size = image::ImageReader::new(std::io::Cursor::new(jpeg))
                        .with_guessed_format()
                        .ok()
                        .and_then(|reader| reader.into_dimensions().ok());
                    DebugImage { bytes: jpeg.len(), width: size.map(|(width, _)| width), height: size.map(|(_, height)| height) }
                });
                let info = debug_on.then(|| debug::info(&request, &session.context, session.options, image, session.screenshot_skipped));
                let sent = if debug_on { request.image_jpeg.clone() } else { None };
                (request, info, sent, guard)
            };
            {
                let mut inner = controller.lock();
                inner.session.debug = debug_info;
                inner.session.sent_image = sent_image;
                let line = request_line(&request);
                let context_line = format!(
                    "text={}",
                    trace::quote(request.turns.first().map(|turn| turn.text.as_str()).unwrap_or(""))
                );
                if let Some(trace) = inner.trace.as_mut() {
                    trace.event("request", || line);
                    trace.event("context", || context_line);
                }
                controller.publish(&inner);
            }

            let started = Instant::now();
            let mut first_text_after = None;
            let mut response_server = None;
            let mut request = request;
            // One retry when the reply came back empty or only repeated the other person, and an
            // explicit failure when the retry has the same problem; see `ReplyGuard`.
            let mut failure = None;
            let (text, outcome) = loop {
                let mut text = String::new();
                let mut published = Instant::now();
                let mut last_progress = Instant::now();
                let attempt_started = Instant::now();
                let mut chunks = 0usize;
                {
                    let mut inner = controller.lock();
                    let line = format!("attempt={} ms={}", guard.attempts() + 1, submitted.elapsed().as_millis());
                    if let Some(trace) = inner.trace.as_mut() {
                        trace.event("sent", || line);
                    }
                }
                let outcome = stream::generate(
                    &provider,
                    request.clone(),
                    |headers| response_server = debug::DebugServer::from_headers(headers),
                    |chunk| {
                        text.push_str(chunk);
                        chunks += 1;
                        if first_text_after.is_none() {
                            first_text_after = Some(started.elapsed());
                            let line = format!("ms={}", attempt_started.elapsed().as_millis());
                            let mut inner = controller.lock();
                            if let Some(trace) = inner.trace.as_mut() {
                                trace.event("first-token", || line);
                            }
                        }
                        if published.elapsed() >= STREAM_PUBLISH_INTERVAL {
                            let reply = Reply::parse(&text, mode);
                            let mut inner = controller.lock();
                            inner.session.streaming_result = reply.suggestion;
                            inner.session.streaming_answer = reply.answer;
                            controller.publish(&inner);
                            published = Instant::now();
                        }
                        if last_progress.elapsed() >= Duration::from_secs(1) {
                            last_progress = Instant::now();
                            let chars = trace::chars(&text);
                            let mut inner = controller.lock();
                            if let Some(trace) = inner.trace.as_mut() {
                                trace.progress(chars);
                            }
                        }
                    },
                )
                .await;
                let line = format!("chunks={chunks} ms={}", attempt_started.elapsed().as_millis());
                {
                    let mut inner = controller.lock();
                    if let Some(trace) = inner.trace.as_mut() {
                        trace.event("stream-end", || line);
                    }
                }
                if outcome.is_err() {
                    // A retry that fails never falls back to the first attempt: that one was empty
                    // or an echo, and neither is shown as a finished reply.
                    break (text, outcome);
                }
                let parsed = Reply::parse(&text, mode);
                let verdict = guard.check(&text, &parsed.suggestion, &parsed.answer);
                {
                    let mut inner = controller.lock();
                    if let Some(debug) = inner.session.debug.as_mut() {
                        debug.echo = guard.echo_report();
                    }
                    if matches!(verdict, ReplyVerdict::Retry(_)) {
                        inner.session.streaming_result.clear();
                        inner.session.streaming_answer.clear();
                    }
                    let verdict_label = match &verdict {
                        ReplyVerdict::Use => "accept",
                        ReplyVerdict::Retry(_) => "retry",
                        ReplyVerdict::Fail(_) => "fail",
                    };
                    let line = format!(
                        "answer_chars={} suggestion_chars={} verdict={} attempt={}",
                        trace::chars(&parsed.answer),
                        trace::chars(&parsed.suggestion),
                        verdict_label,
                        guard.attempts()
                    );
                    if let Some(trace) = inner.trace.as_mut() {
                        trace.event("parse", || line);
                    }
                    let blocked = matches!(verdict, ReplyVerdict::Retry(_) | ReplyVerdict::Fail(_));
                    if blocked && (!parsed.suggestion.is_empty() || !parsed.answer.is_empty()) {
                        if let Some(report) = guard.echo_report() {
                            let echo_line = format!(
                                "verdict={verdict_label} attempt={} similarity={} retry_similarity={} rejected={}",
                                guard.attempts(),
                                report.first_similarity,
                                report.retry_similarity.map(|value| value.to_string()).unwrap_or_default(),
                                trace::quote(&parsed.suggestion)
                            );
                            if let Some(trace) = inner.trace.as_mut() {
                                trace.event("echo", || echo_line);
                            }
                        }
                    }
                    controller.publish(&inner);
                }
                match verdict {
                    ReplyVerdict::Use => break (text, outcome),
                    ReplyVerdict::Fail(reason) => {
                        failure = Some(reason);
                        break (text, outcome);
                    }
                    ReplyVerdict::Retry(note) => {
                        if let Some(last) = request.turns.last_mut() {
                            last.text.push_str("\n\n");
                            last.text.push_str(&note);
                        }
                        let reason = if parsed.suggestion.is_empty() && parsed.answer.is_empty() { "empty" } else { "echo" };
                        let line = format!("reason={reason} note={}", trace::quote(&note));
                        let mut inner = controller.lock();
                        if let Some(trace) = inner.trace.as_mut() {
                            trace.event("retry", || line);
                        }
                    }
                }
            };

            let mut inner = controller.lock();
            if let Some(server) = response_server.as_ref() {
                let line = format!(
                    "provider={} model={} image={} image_bytes={} attempts={}",
                    server.provider.as_deref().unwrap_or(""),
                    server.model.as_deref().unwrap_or(""),
                    server.image.as_deref().unwrap_or(""),
                    server.image_bytes.map(|bytes| bytes.to_string()).unwrap_or_default(),
                    server.attempts.join(",")
                );
                if let Some(trace) = inner.trace.as_mut() {
                    trace.event("server", || line);
                }
            }
            if let Some(debug) = inner.session.debug.as_mut() {
                debug.server = response_server;
            }
            let partial = Reply::parse(&text, mode);
            let has_text = !partial.suggestion.is_empty() || !partial.answer.is_empty();
            let label = match (outcome, failure) {
                (Ok(()), Some(reason)) => {
                    let message = match reason {
                        ReplyFailure::Empty => t("Feather couldn't write a reply. Try again."),
                        ReplyFailure::Echoed => t("Feather repeated the message on screen instead of writing a reply. Try again."),
                    };
                    if let Some(debug) = inner.session.debug.as_mut() {
                        debug.error = Some(message.clone());
                    }
                    Self::fail(&mut inner.session, message);
                    match reason {
                        ReplyFailure::Empty => "empty_twice",
                        ReplyFailure::Echoed => "echo_twice",
                    }
                }
                (Ok(()), None) => {
                    let line = reply_line(&partial);
                    inner.session.result = partial.suggestion;
                    inner.session.answer = partial.answer;
                    if let Some(trace) = inner.trace.as_mut() {
                        trace.event("reply", || line);
                    }
                    if guard.attempts() > 1 {
                        "completed_after_retry"
                    } else {
                        "completed"
                    }
                }
                (Err(error @ (LlmError::TimedOut | LlmError::Stalled)), _) if has_text => {
                    let line = reply_line(&partial);
                    inner.session.result = partial.suggestion;
                    inner.session.answer = partial.answer;
                    if let Some(trace) = inner.trace.as_mut() {
                        trace.event("reply", || line);
                    }
                    inner.session.notice_is_success = false;
                    if error == LlmError::TimedOut {
                        inner.session.notice = Some(t("Stopped after 1 minute. Review the text before inserting it."));
                        "timed_out_with_text"
                    } else {
                        inner.session.notice = Some(t("The reply stopped arriving and may be incomplete. Review it before inserting it."));
                        "stalled_with_text"
                    }
                }
                (Err(error), _) => {
                    let (message, detail) = error.presentation();
                    if let Some(debug) = inner.session.debug.as_mut() {
                        debug.error = Some(match &detail {
                            Some(detail) => format!("{message} ({detail})"),
                            None => message.clone(),
                        });
                    }
                    Self::fail(&mut inner.session, message);
                    inner.session.error_detail = detail;
                    // The retry after an echo failed; the echo itself is never shown.
                    if guard.echo_report().is_some() {
                        "echo_retry_failed"
                    } else {
                        "failed"
                    }
                }
            };
            if label.ends_with("_with_text") {
                let notice = inner.session.notice.clone();
                if let Some(debug) = inner.session.debug.as_mut() {
                    if debug.error.is_none() {
                        debug.error = notice;
                    }
                }
            }
            inner.session.streaming_result.clear();
            inner.session.streaming_answer.clear();
            inner.session.is_generating = false;
            inner.session.turn_before_generation = None;
            let failure_label = matches!(label, "failed" | "empty_twice" | "echo_twice" | "echo_retry_failed");
            let summary = format!("outcome={label} total_ms={}", submitted.elapsed().as_millis());
            if failure_label {
                let error = inner.session.error_message.clone().unwrap_or_default();
                if let Some(trace) = inner.trace.as_mut() {
                    trace.event("failed", || format!("{summary} error={}", trace::quote(&error)));
                }
            } else if let Some(trace) = inner.trace.as_mut() {
                trace.event("done", || summary);
            }
            controller.publish(&inner);
            // Timings only in the app log; the dev trace file (debug builds only) has the details.
            eprintln!(
                "generation {label}: first_text={} total={:.2}s screenshot={}",
                first_text_after.map(|duration| format!("{:.2}s", duration.as_secs_f64())).unwrap_or_else(|| "none".into()),
                started.elapsed().as_secs_f64(),
                if inner.session.screenshot_skipped { "skipped" } else { "ok" }
            );
        });
        inner.generation_task = Some(task);
    }

    /// Asks the same provider and model, with the same screenshot and context, what it sees. It is
    /// a separate call: the reply's prompt is never changed by the debug mode.
    pub fn describe_image(&self) {
        let settings = self.settings();
        let (context, image, session_id) = {
            let inner = self.lock();
            let Some(debug) = inner.session.debug.as_ref() else { return };
            if debug.vision.loading || inner.session.is_generating {
                return;
            }
            (debug.context.clone(), inner.session.sent_image.clone(), inner.session.session_id.clone())
        };
        if let Some(task) = self.lock().vision_task.take() {
            task.abort();
        }
        let controller = self.clone();
        let task = tauri::async_runtime::spawn(async move {
            let provider = match controller.provider(settings.connection, &settings.plus_base_url).await {
                Ok(provider) => provider,
                Err(message) => {
                    let mut inner = controller.lock();
                    if let Some(debug) = inner.session.debug.as_mut() {
                        debug.vision.error = Some(message);
                    }
                    controller.publish(&inner);
                    return;
                }
            };
            let request = debug::describe_request(&context, image, &settings.model, &session_id);
            {
                let mut inner = controller.lock();
                if let Some(debug) = inner.session.debug.as_mut() {
                    debug.vision.loading = true;
                    debug.vision.text.clear();
                    debug.vision.error = None;
                    debug.vision.server = None;
                }
                controller.publish(&inner);
            }
            let mut text = String::new();
            let mut published = Instant::now();
            let mut response_server = None;
            let outcome = stream::generate(
                &provider,
                request,
                |headers| response_server = debug::DebugServer::from_headers(headers),
                |chunk| {
                    text.push_str(chunk);
                    if published.elapsed() >= STREAM_PUBLISH_INTERVAL {
                        let mut inner = controller.lock();
                        if let Some(debug) = inner.session.debug.as_mut() {
                            debug.vision.text = text.clone();
                        }
                        controller.publish(&inner);
                        published = Instant::now();
                    }
                },
            )
            .await;
            let mut inner = controller.lock();
            if let Some(debug) = inner.session.debug.as_mut() {
                debug.vision.loading = false;
                debug.vision.text = text;
                debug.vision.server = response_server;
                if let Err(error) = outcome {
                    debug.vision.error = Some(error.message());
                }
            }
            controller.publish(&inner);
        });
        self.lock().vision_task = Some(task);
    }

    /// The screenshot the debug request sent, as a JPEG, for the panel's in-memory thumbnail.
    pub fn debug_image(&self) -> Option<Vec<u8>> {
        let inner = self.lock();
        inner.session.debug.as_ref()?;
        inner.session.sent_image.clone()
    }

    async fn provider(&self, connection: Connection, plus_base_url: &str) -> Result<Provider, String> {
        match connection {
            Connection::OpenCodeGo => Ok(Provider::OpenCodeGo { api_key: credentials::api_key().unwrap_or_default() }),
            Connection::Claude => Ok(Provider::Claude { api_key: credentials::claude_api_key().unwrap_or_default() }),
            Connection::OpenAi => Ok(Provider::OpenAi { api_key: credentials::openai_api_key().unwrap_or_default() }),
            Connection::FeatherPlus => credentials::plus_token()
                .map(|token| Provider::FeatherPlus { token, base_url: plus_base_url.to_owned() })
                .ok_or_else(|| t("Sign in to Feather Plus in Settings.")),
        }
    }

    /// A provider for warming the connection; it is never used to send credentials.
    fn provider_for_preconnect(&self, connection: Connection, plus_base_url: &str) -> Option<Provider> {
        Some(match connection {
            Connection::OpenCodeGo => Provider::OpenCodeGo { api_key: String::new() },
            Connection::OpenAi => Provider::OpenAi { api_key: String::new() },
            Connection::Claude => Provider::Claude { api_key: String::new() },
            Connection::FeatherPlus => Provider::FeatherPlus { token: String::new(), base_url: plus_base_url.to_owned() },
        })
    }

    /// A failed generation leaves the panel as it was before, with the instruction back in the
    /// field, so Enter tries again.
    fn fail(session: &mut Session, message: String) {
        session.roll_back_generation();
        session.suggests_plus = false;
        session.error_message = Some(message);
        session.error_detail = None;
    }

    pub fn insert(&self) {
        let (text, target, own_window, is_generating, is_secure, app_name) = {
            let inner = self.lock();
            let session = &inner.session;
            (
                session.result.clone(),
                inner.target.clone(),
                inner.own_window,
                session.is_generating,
                session.focused_field_is_secure,
                session.insert_target.clone().or_else(|| session.context.app_name.clone()),
            )
        };
        if text.is_empty() || is_generating {
            return;
        }
        if let Some(settings) = self.app.get_webview_window(SETTINGS_LABEL).filter(|_| own_window) {
            self.close();
            let _ = settings.set_focus();
            let _ = self.app.emit_to(SETTINGS_LABEL, "insert-text", text);
            return;
        }
        let route = turn::insert_route(
            target.is_some(),
            target.as_ref().is_some_and(platform::is_open),
            insert::can_paste(),
            is_secure,
        );
        match (route, target) {
            (InsertRoute::Paste, Some(target)) => {
                self.close();
                tauri::async_runtime::spawn_blocking(move || {
                    insert::paste(&text, &target);
                });
            }
            (InsertRoute::CopyWithoutPermission, _) => {
                insert::copy(&text);
                self.show_copied_notice(Some(t("Copied. This session can't insert text automatically, so paste it with Ctrl+V.")));
            }
            (InsertRoute::CopyIntoSecureField, _) => {
                insert::copy(&text);
                self.show_copied_notice(Some(t("That field takes a password, so Feather copied the reply instead of pasting it.")));
            }
            (InsertRoute::TargetClosed, _) => {
                let mut inner = self.lock();
                inner.session.error_message = Some(
                    t("{app} is no longer open, so Feather can't insert the reply. Copy it instead.")
                        .replace("{app}", app_name.as_deref().unwrap_or_default()),
                );
                inner.session.error_detail = None;
                self.publish(&inner);
            }
            _ => {
                insert::copy(&text);
                self.show_copied_notice(Some(t("Copied. Paste it with Ctrl+V.")));
            }
        }
    }

    pub fn copy_result(&self) {
        let (text, is_generating) = {
            let inner = self.lock();
            (turn::copyable_text(&inner.session.result, &inner.session.answer).to_owned(), inner.session.is_generating)
        };
        if text.is_empty() || is_generating {
            return;
        }
        insert::copy(&text);
        self.show_copied_notice(None);
    }

    /// Copying keeps the panel open, so the user can copy again, refine, or insert. The plain
    /// notice fades after a moment; an explanation of why Insert copied instead stays up.
    fn show_copied_notice(&self, explanation: Option<String>) {
        let controller = self.clone();
        let mut inner = self.lock();
        if let Some(task) = inner.notice_task.take() {
            task.abort();
        }
        let fades = explanation.is_none();
        let notice = explanation.unwrap_or_else(|| t("Copied to clipboard."));
        inner.session.error_message = None;
        inner.session.error_detail = None;
        inner.session.notice_is_success = true;
        inner.session.notice = Some(notice.clone());
        self.publish(&inner);
        if fades {
            inner.notice_task = Some(tauri::async_runtime::spawn(async move {
                tokio::time::sleep(COPIED_NOTICE_DURATION).await;
                let mut inner = controller.lock();
                inner.notice_task = None;
                if inner.session.notice.as_deref() == Some(notice.as_str()) {
                    inner.session.notice = None;
                    controller.publish(&inner);
                }
            }));
        }
    }
}

fn now_millis() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|duration| duration.as_millis() as u64).unwrap_or(0)
}
