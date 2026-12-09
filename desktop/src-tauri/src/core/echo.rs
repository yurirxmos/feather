//! Tells the user's messages from the other person's in a conversation, and catches a reply that
//! only repeats what the other person said. Mirrors `EchoGuard.swift` in the macOS app.
//!
//! A typing assistant that sees a chat sometimes returns the other person's last message rewritten
//! as if the user wrote it. The prompt says not to; this module labels the conversation so the
//! model knows who is who, and checks the reply afterwards so the controller can ask once more.

use std::collections::{HashMap, HashSet};

use super::context::{ContextOptions, ScreenContext};

/// A message with a sender header, such as "[16:07, 12/9/2026] Ana Laura: Oi" or "Ana Laura: Oi".
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct SenderMessage {
    pub sender: String,
    pub text: String,
}

/// What the capture says about the conversation on screen.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct Conversation {
    /// The person the user is talking to, when the text names them.
    pub contact: Option<String>,
    /// The screen shows a chat app, even when no sender could be read.
    pub is_chat: bool,
    /// Text the other person wrote, or that is on screen and not the user's draft. A reply must
    /// not be a copy or close paraphrase of any of these.
    pub other_messages: Vec<String>,
}

impl Conversation {
    pub fn is_conversation(&self) -> bool {
        self.contact.is_some() || self.is_chat
    }

    /// The note that goes after the instruction, last in the turn, so it is the closest text to
    /// what the model writes next.
    pub fn reminder(&self) -> Option<String> {
        if !self.is_conversation() {
            return None;
        }
        Some(match &self.contact {
            Some(contact) => format!(
                "Reminder: the user is talking to {contact}. Messages from {contact} are theirs, never the user's. Write the user's own next message to {contact}; never repeat or rephrase {contact}'s messages."
            ),
            None => "Reminder: write the user's own next message in this conversation; never repeat or rephrase the other person's messages.".to_owned(),
        })
    }
}

/// Names the user's own messages carry in chat apps and exports.
const SELF_NAMES: [&str; 6] = ["você", "voce", "you", "eu", "me", "mim"];

/// Labels that look like a sender but are not one.
const NOT_SENDERS: [&str; 24] = [
    "app", "window", "selected text", "focused field text", "window text", "my instruction", "note", "nota", "obs", "re",
    "fwd", "subject", "assunto", "to", "para", "from", "de", "cc", "date", "data", "reminder", "http", "https", "ps",
];

const CHAT_APPS: [&str; 9] = ["whatsapp", "telegram", "signal", "discord", "slack", "teams", "messenger", "instagram", "imessage"];

/// Instructions that ask for the text on screen itself, so a reply close to it is expected.
const COPY_REQUESTS: [&str; 22] = [
    "rewrite", "reescrev", "reescreva", "translat", "traduz", "tradução", "fix", "corrig", "corrija", "quote", "cita",
    "repeat", "repet", "copy", "copi", "melhor", "improve", "revis", "resum", "summar", "paraphras", "parafras",
];

/// Reads a sender header at the start of one line.
pub fn parse_line(line: &str) -> Option<SenderMessage> {
    let mut rest = line.trim();
    let bracketed = rest.starts_with('[');
    if bracketed {
        let close = rest.find(']')?;
        let stamp = &rest[1..close];
        if !stamp.chars().any(|character| character.is_ascii_digit()) {
            return None;
        }
        rest = rest[close + 1..].trim_start();
    }
    let colon = rest.find(':')?;
    let sender = rest[..colon].trim();
    let text = rest[colon + 1..].trim();
    if text.is_empty() || !rest[colon + 1..].starts_with(char::is_whitespace) || !is_name(sender) {
        return None;
    }
    if NOT_SENDERS.contains(&sender.to_lowercase().as_str()) {
        return None;
    }
    Some(SenderMessage { sender: sender.to_owned(), text: text.to_owned() })
}

fn is_name(value: &str) -> bool {
    let words: Vec<&str> = value.split_whitespace().collect();
    !words.is_empty()
        && words.len() <= 4
        && value.chars().count() <= 40
        && words[0].chars().next().is_some_and(|first| first.is_alphabetic() && (first.is_uppercase() || SELF_NAMES.contains(&words[0].to_lowercase().as_str())))
        && value.chars().all(|character| character.is_alphabetic() || character == ' ' || character == '.' || character == '\'' || character == '-')
}

fn is_self(sender: &str) -> bool {
    SELF_NAMES.contains(&sender.to_lowercase().as_str())
}

/// Reads who the user is talking to and what the other person wrote, from the parts of the
/// context the user allowed and from the instruction (a pasted message is still theirs).
pub fn analyze(instruction: &str, context: &ScreenContext, options: ContextOptions) -> Conversation {
    let allowed = |include: bool, value: &Option<String>| -> Option<String> {
        include.then(|| value.as_deref().map(str::trim).filter(|value| !value.is_empty()).map(str::to_owned)).flatten()
    };
    let focused = allowed(options.include_focused_text, &context.focused_text);
    let selected = allowed(options.include_selection, &context.selected_text);
    let window = allowed(options.include_window_text, &context.window_text);

    let mut counts: HashMap<String, usize> = HashMap::new();
    let mut order: Vec<String> = Vec::new();
    let mut other_messages: Vec<String> = Vec::new();
    let push = |text: String, list: &mut Vec<String>| {
        if !list.contains(&text) {
            list.push(text);
        }
    };

    // Sender-labeled messages, wherever they are, belong to their sender. The focused field is
    // the user's own draft, so only a header there marks someone else's message.
    for source in [Some(instruction.to_owned()), selected.clone(), focused.clone(), window.clone()].into_iter().flatten() {
        for line in source.lines() {
            if let Some(message) = parse_line(line) {
                if is_self(&message.sender) {
                    continue;
                }
                if !counts.contains_key(&message.sender) {
                    order.push(message.sender.clone());
                }
                *counts.entry(message.sender.clone()).or_default() += 1;
                push(message.text, &mut other_messages);
            }
        }
    }

    // Other lines of the window are someone's messages or the page around them. None of them is
    // the user's draft, which lives in the focused field.
    if let Some(window) = &window {
        let draft = focused.as_deref().map(normalized).unwrap_or_default();
        for line in window.lines() {
            if parse_line(line).is_some() {
                continue;
            }
            let line = line.trim();
            let words = normalized(line);
            if words.split(' ').filter(|word| !word.is_empty()).count() < 5 || (!draft.is_empty() && draft.contains(&words)) {
                continue;
            }
            push(line.to_owned(), &mut other_messages);
        }
    }

    let contact = order.iter().max_by_key(|sender| (counts[*sender], std::cmp::Reverse(order.iter().position(|other| other == *sender)))).cloned();
    let app = [&context.app_name, &context.app_id, &context.window_title]
        .iter()
        .filter_map(|value| value.as_deref())
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase();
    let is_chat = options.include_app && CHAT_APPS.iter().any(|name| app.contains(name));
    Conversation { contact, is_chat, other_messages }
}

/// True when the instruction asks to rewrite, translate, fix, or quote text, so a reply close to
/// the text on screen is what the user wants.
pub fn asks_for_copy(instruction: &str) -> bool {
    let instruction = instruction.to_lowercase();
    instruction.split(|character: char| !character.is_alphanumeric()).any(|word| COPY_REQUESTS.iter().any(|request| word.starts_with(request)))
}

/// How a reply matched one of the other person's messages.
#[derive(Clone, Debug, PartialEq)]
pub struct Echo {
    pub message: String,
    /// Dice coefficient of the word stems, 0 to 1.
    pub similarity: f64,
}

/// A reply shorter than this many stems is too short to judge.
const MIN_SHARED_STEMS: usize = 4;
/// The share of the reply's stems that come from the other person's message.
const REPLY_SHARE: f64 = 0.6;
/// The share of the other person's stems the reply reuses.
const MESSAGE_SHARE: f64 = 0.5;

/// The message the reply copies or paraphrases, if any.
///
/// Words are compared by their first five letters without accents, so "preciso" and "precisei"
/// match. A reply echoes a message when it contains it, or when at least four stems are shared,
/// they make up 60% or more of the reply, and they cover half or more of the message. A real reply
/// reuses a word or two ("ele", "precisa"); the echo in the bug report reused 8 of its 12 stems and
/// 8 of the message's 13.
pub fn find_echo(reply: &str, messages: &[String]) -> Option<Echo> {
    let reply_words = normalized(reply);
    let reply_stems = stems(&reply_words);
    if reply_stems.len() < MIN_SHARED_STEMS {
        return None;
    }
    let mut best: Option<Echo> = None;
    for message in messages {
        let message_words = normalized(message);
        let message_stems = stems(&message_words);
        if message_stems.len() < MIN_SHARED_STEMS {
            continue;
        }
        let shared = reply_stems.intersection(&message_stems).count();
        let similarity = 2.0 * shared as f64 / (reply_stems.len() + message_stems.len()) as f64;
        let contains = reply_words.contains(&message_words) || message_words.contains(&reply_words);
        let paraphrase = shared >= MIN_SHARED_STEMS
            && shared as f64 / reply_stems.len() as f64 >= REPLY_SHARE
            && shared as f64 / message_stems.len() as f64 >= MESSAGE_SHARE;
        if (contains || paraphrase) && best.as_ref().is_none_or(|best| similarity > best.similarity) {
            best = Some(Echo { message: message.clone(), similarity: if contains { similarity.max(0.99) } else { similarity } });
        }
    }
    best
}

/// The note added to the last turn when the first reply echoed the other person.
pub fn correction(echo: &Echo, contact: Option<&str>) -> String {
    let who = contact.unwrap_or("the other person");
    format!(
        "Your previous reply repeated a message from {who} (\"{}\") instead of answering it. Write the user's own reply to {who} now, as the user; do not repeat or rephrase that message.",
        echo.message.chars().take(300).collect::<String>()
    )
}

/// What the Debug section shows when a reply echoed the other person. Similarities are percents.
#[derive(Clone, Copy, Debug, Eq, PartialEq, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct EchoReport {
    pub first_similarity: u32,
    /// None while the retry runs, or when the retry was a real reply.
    pub retry_similarity: Option<u32>,
    /// Both attempts echoed and the first was further from the other person's message.
    pub kept_first: bool,
}

/// What the controller does after an attempt.
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum Verdict {
    /// The reply stands.
    Accept,
    /// Generate once more with this note added to the last turn.
    Retry(String),
    /// Both attempts echoed: show this first attempt, which was the less similar one.
    UseFirst(String),
}

/// Checks each finished reply against the other person's messages and allows one retry.
#[derive(Clone, Debug, Default)]
pub struct EchoGuard {
    contact: Option<String>,
    messages: Vec<String>,
    first: Option<(String, Echo)>,
    retried: bool,
    report: Option<EchoReport>,
}

impl EchoGuard {
    pub fn new(instruction: &str, context: &ScreenContext, options: ContextOptions) -> Self {
        if asks_for_copy(instruction) {
            return Self::default();
        }
        let conversation = analyze(instruction, context, options);
        Self { contact: conversation.contact, messages: conversation.other_messages, ..Self::default() }
    }

    /// `raw` is the whole reply as it streamed; `suggestion` is the part that would be typed.
    pub fn check(&mut self, raw: &str, suggestion: &str) -> Verdict {
        let Some(echo) = find_echo(suggestion, &self.messages) else { return Verdict::Accept };
        if !self.retried {
            self.retried = true;
            self.report = Some(EchoReport { first_similarity: percent(echo.similarity), retry_similarity: None, kept_first: false });
            let note = correction(&echo, self.contact.as_deref());
            self.first = Some((raw.to_owned(), echo));
            return Verdict::Retry(note);
        }
        let Some((first_raw, first_echo)) = self.first.take() else { return Verdict::Accept };
        let kept_first = first_echo.similarity < echo.similarity;
        self.report = Some(EchoReport {
            first_similarity: percent(first_echo.similarity),
            retry_similarity: Some(percent(echo.similarity)),
            kept_first,
        });
        if kept_first { Verdict::UseFirst(first_raw) } else { Verdict::Accept }
    }

    /// The first attempt, kept while the retry runs. The desktop never shows it after a failed
    /// retry, since it was empty or an echo; only tests read it.
    #[cfg(test)]
    pub fn first_attempt(&self) -> Option<&str> {
        self.first.as_ref().map(|(raw, _)| raw.as_str())
    }

    pub fn report(&self) -> Option<EchoReport> {
        self.report
    }
}

fn percent(similarity: f64) -> u32 {
    (similarity * 100.0).round().clamp(0.0, 100.0) as u32
}

/// Lowercase words without accents or punctuation, separated by single spaces.
fn normalized(text: &str) -> String {
    let folded: String = text.chars().map(fold).collect();
    folded
        .to_lowercase()
        .split(|character: char| !character.is_alphanumeric())
        .filter(|word| !word.is_empty())
        .collect::<Vec<_>>()
        .join(" ")
}

fn stems(words: &str) -> HashSet<String> {
    words.split(' ').filter(|word| !word.is_empty()).map(|word| word.chars().take(5).collect()).collect()
}

fn fold(character: char) -> char {
    match character {
        'á' | 'à' | 'â' | 'ã' | 'ä' | 'Á' | 'À' | 'Â' | 'Ã' | 'Ä' => 'a',
        'é' | 'è' | 'ê' | 'ë' | 'É' | 'È' | 'Ê' | 'Ë' => 'e',
        'í' | 'ì' | 'î' | 'ï' | 'Í' | 'Ì' | 'Î' | 'Ï' => 'i',
        'ó' | 'ò' | 'ô' | 'õ' | 'ö' | 'Ó' | 'Ò' | 'Ô' | 'Õ' | 'Ö' => 'o',
        'ú' | 'ù' | 'û' | 'ü' | 'Ú' | 'Ù' | 'Û' | 'Ü' => 'u',
        'ç' | 'Ç' => 'c',
        'ñ' | 'Ñ' => 'n',
        other => other,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const ANA: &str = "[16:07, 12/9/2026] Ana Laura: Pq eu nunca precisei dele e ele me enche justamente o saco nisso";

    fn whatsapp(window_text: &str) -> ScreenContext {
        ScreenContext {
            app_name: Some("WhatsApp".into()),
            app_id: Some("WhatsApp.exe".into()),
            window_title: Some("WhatsApp".into()),
            window_text: Some(window_text.into()),
            ..ScreenContext::default()
        }
    }

    #[test]
    fn reads_whatsapp_sender_headers() {
        assert_eq!(
            parse_line(ANA),
            Some(SenderMessage { sender: "Ana Laura".into(), text: "Pq eu nunca precisei dele e ele me enche justamente o saco nisso".into() })
        );
        assert_eq!(parse_line("Ana Laura: oi"), Some(SenderMessage { sender: "Ana Laura".into(), text: "oi".into() }));
        assert_eq!(parse_line("Você: tudo bem?").map(|message| message.sender), Some("Você".into()));
        assert_eq!(parse_line("Obs: traz o carregador"), None);
        assert_eq!(parse_line("https://example.com"), None);
        assert_eq!(parse_line("Reunião às 16:07 hoje"), None);
        assert_eq!(parse_line("a gente se vê: amanhã"), None);
    }

    #[test]
    fn the_contact_is_whoever_sent_the_messages() {
        let context = whatsapp(&format!("Ana Laura\nonline\n{ANA}\n[16:08, 12/9/2026] Você: Sério? Por quê?"));
        let conversation = analyze("responde", &context, ContextOptions::default());
        assert_eq!(conversation.contact.as_deref(), Some("Ana Laura"));
        assert!(conversation.is_chat);
        assert!(conversation.other_messages.contains(&"Pq eu nunca precisei dele e ele me enche justamente o saco nisso".to_owned()));
        assert!(!conversation.other_messages.iter().any(|message| message.contains("Sério")));
    }

    #[test]
    fn a_pasted_message_in_the_instruction_belongs_to_its_sender() {
        let conversation = analyze(ANA, &ScreenContext::default(), ContextOptions::default());
        assert_eq!(conversation.contact.as_deref(), Some("Ana Laura"));
        assert!(conversation.reminder().unwrap().contains("never repeat or rephrase Ana Laura's messages"));
    }

    #[test]
    fn the_users_draft_is_never_someone_elses_message() {
        let mut context = whatsapp("Ana Laura\nvou chegar uns dez minutos atrasado hoje");
        context.focused_text = Some("vou chegar uns dez minutos atrasado hoje".into());
        assert!(analyze("melhora", &context, ContextOptions::default()).other_messages.is_empty());
    }

    #[test]
    fn a_mail_window_is_not_a_chat() {
        let context = ScreenContext { app_name: Some("Outlook".into()), window_title: Some("Re: meeting".into()), ..ScreenContext::default() };
        let conversation = analyze("reply", &context, ContextOptions::default());
        assert!(!conversation.is_conversation());
        assert_eq!(conversation.reminder(), None);
    }

    #[test]
    fn catches_the_reported_echo() {
        let messages = vec!["Pq eu nunca precisei dele e ele me enche justamente o saco nisso".to_owned()];
        let echo = find_echo("Eu não preciso dele pra nada. Ele só me enche o saco.", &messages).unwrap();
        assert!(echo.similarity > 0.6, "{}", echo.similarity);
        assert!(find_echo("Pq eu nunca precisei dele e ele me enche justamente o saco nisso", &messages).is_some());
    }

    #[test]
    fn a_real_reply_is_not_an_echo() {
        let messages = vec!["Pq eu nunca precisei dele e ele me enche justamente o saco nisso".to_owned()];
        assert_eq!(find_echo("Nossa, sério? Então nem liga pra ele, você não precisa disso.", &messages), None);
        assert_eq!(find_echo("Kkkk entendi", &messages), None);
        let form = vec!["Why do you want to work here?".to_owned()];
        assert_eq!(find_echo("I've followed your team's work for years, and I want to help build products people rely on every day.", &form), None);
    }

    #[test]
    fn copy_requests_are_recognized() {
        assert!(asks_for_copy("reescreve isso"));
        assert!(asks_for_copy("traduz pro inglês"));
        assert!(asks_for_copy("translate this"));
        assert!(!asks_for_copy("responde"));
        assert!(!asks_for_copy("não sei o que responder pra ela"));
    }

    const ECHO: &str = "Eu não preciso dele pra nada. Ele só me enche o saco.";
    const REPLY: &str = "Nossa, sério? Então nem liga pra ele, você não precisa disso.";

    #[test]
    fn the_guard_retries_an_echo_once_and_accepts_a_real_reply() {
        let mut guard = EchoGuard::new("responde", &whatsapp(ANA), ContextOptions::default());
        let Verdict::Retry(note) = guard.check(ECHO, ECHO) else { panic!("the echo was not caught") };
        assert!(note.contains("repeated a message from Ana Laura"));
        assert_eq!(guard.first_attempt(), Some(ECHO));
        assert_eq!(guard.check(REPLY, REPLY), Verdict::Accept);
        let report = guard.report().unwrap();
        assert!(report.first_similarity >= 60);
        assert_eq!(report.retry_similarity, None);
        assert!(!report.kept_first);
    }

    #[test]
    fn when_both_attempts_echo_the_less_similar_one_is_kept() {
        let mut guard = EchoGuard::new("responde", &whatsapp(ANA), ContextOptions::default());
        assert!(matches!(guard.check(ECHO, ECHO), Verdict::Retry(_)));
        let copy = "Pq eu nunca precisei dele e ele me enche justamente o saco nisso";
        assert_eq!(guard.check(copy, copy), Verdict::UseFirst(ECHO.to_owned()));
        let report = guard.report().unwrap();
        assert!(report.kept_first);
        assert!(report.retry_similarity.unwrap() > report.first_similarity);
        // Never a third attempt.
        assert_eq!(guard.check(ECHO, ECHO), Verdict::Accept);
    }

    #[test]
    fn the_guard_stays_out_of_copy_requests_and_real_replies() {
        let mut guard = EchoGuard::new("traduz pro inglês", &whatsapp(ANA), ContextOptions::default());
        assert_eq!(guard.check(ECHO, ECHO), Verdict::Accept);
        let mut guard = EchoGuard::new("responde", &whatsapp(ANA), ContextOptions::default());
        assert_eq!(guard.check(REPLY, REPLY), Verdict::Accept);
        assert_eq!(guard.report(), None);
    }

    #[test]
    fn the_correction_names_the_contact() {
        let echo = Echo { message: "Pq eu nunca precisei dele".into(), similarity: 0.7 };
        let text = correction(&echo, Some("Ana Laura"));
        assert!(text.contains("repeated a message from Ana Laura (\"Pq eu nunca precisei dele\")"));
        assert!(text.contains("Write the user's own reply to Ana Laura now"));
    }
}
