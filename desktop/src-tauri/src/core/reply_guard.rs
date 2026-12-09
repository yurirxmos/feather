//! Decides what to do with a finished reply: one retry when it came back empty or repeated the
//! other person, and an explicit failure when the retry has the same problem. An empty or copied
//! reply is never shown as a finished one. Mirrors `ReplyGuard.swift` in the macOS app.

use super::context::{ContextOptions, ScreenContext};
use super::echo::{EchoGuard, EchoReport, Verdict};

/// Why a reply was given up on after the last allowed attempt.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ReplyFailure {
    /// The model answered with no text twice.
    Empty,
    /// Both attempts repeated what the other person wrote.
    Echoed,
}

/// What the controller does after one generation attempt.
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum ReplyVerdict {
    /// The reply stands.
    Use,
    /// Generate once more with this note added to the last turn.
    Retry(String),
    /// Both attempts failed. Show this to the user and put the instruction back in the field.
    Fail(ReplyFailure),
}

/// All attempts allowed, the first one included.
pub const MAX_ATTEMPTS: u32 = 2;

/// Added to the last turn when the first attempt came back with no text.
pub const EMPTY_RETRY_NOTE: &str = "Your previous reply was empty. Write the user's reply now, as the user; never repeat the message on screen.";

#[derive(Clone, Debug)]
pub struct ReplyGuard {
    echo: EchoGuard,
    attempts: u32,
    echo_report: Option<EchoReport>,
}

impl ReplyGuard {
    pub fn new(instruction: &str, context: &ScreenContext, options: ContextOptions) -> Self {
        Self { echo: EchoGuard::new(instruction, context, options), attempts: 0, echo_report: None }
    }

    pub fn attempts(&self) -> u32 {
        self.attempts
    }

    /// What the Debug section shows when the echo guard caught something.
    pub fn echo_report(&self) -> Option<EchoReport> {
        self.echo_report
    }

    /// The first attempt, kept while the retry runs. The desktop never shows it after a failed
    /// retry, since it was empty or an echo; only tests read it.
    #[cfg(test)]
    pub fn first_attempt(&self) -> Option<&str> {
        self.echo.first_attempt()
    }

    /// `raw` is the whole reply as it streamed; `suggestion` and `answer` are the parts parsed
    /// from it. `suggestion` is what would be typed, so an empty one with an empty `answer` means
    /// the model wrote nothing.
    pub fn check(&mut self, raw: &str, suggestion: &str, answer: &str) -> ReplyVerdict {
        self.attempts += 1;
        if suggestion.trim().is_empty() && answer.trim().is_empty() {
            if self.attempts >= MAX_ATTEMPTS {
                return ReplyVerdict::Fail(ReplyFailure::Empty);
            }
            return ReplyVerdict::Retry(EMPTY_RETRY_NOTE.to_owned());
        }
        let verdict = self.echo.check(raw, suggestion);
        self.echo_report = self.echo.report();
        match verdict {
            // The echo guard accepts a retry that echoed less than the first attempt; it is still
            // an echo, so it fails like any other.
            Verdict::Accept if self.echo_report.is_some_and(|report| report.retry_similarity.is_some()) => {
                ReplyVerdict::Fail(ReplyFailure::Echoed)
            }
            Verdict::Accept => ReplyVerdict::Use,
            Verdict::Retry(note) => {
                if self.attempts >= MAX_ATTEMPTS {
                    ReplyVerdict::Fail(ReplyFailure::Echoed)
                } else {
                    ReplyVerdict::Retry(note)
                }
            }
            // Both attempts repeated the other person. Presenting the less bad copy as a finished
            // reply is exactly the bug being fixed, so this fails instead.
            Verdict::UseFirst(_) => ReplyVerdict::Fail(ReplyFailure::Echoed),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const ANA: &str = "[16:07, 12/9/2026] Ana Laura: Pq eu nunca precisei dele e ele me enche justamente o saco nisso";
    const ECHO: &str = "Eu não preciso dele pra nada. Ele só me enche o saco.";
    const REPLY: &str = "Nossa, sério? Então nem liga pra ele, você não precisa disso.";

    fn guard() -> ReplyGuard {
        let context = ScreenContext { app_name: Some("WhatsApp".into()), window_text: Some(ANA.into()), ..ScreenContext::default() };
        ReplyGuard::new("responde", &context, ContextOptions::default())
    }

    #[test]
    fn a_real_reply_is_used() {
        let mut guard = guard();
        assert_eq!(guard.check(REPLY, REPLY, ""), ReplyVerdict::Use);
        assert_eq!(guard.attempts(), 1);
        assert_eq!(guard.echo_report(), None);
    }

    #[test]
    fn an_empty_reply_is_retried_once_then_fails() {
        let mut guard = guard();
        assert_eq!(guard.check("", "", ""), ReplyVerdict::Retry(EMPTY_RETRY_NOTE.to_owned()));
        assert_eq!(guard.check(" ", " ", ""), ReplyVerdict::Fail(ReplyFailure::Empty));
    }

    #[test]
    fn an_empty_reply_then_a_real_one_is_used() {
        let mut guard = guard();
        assert!(matches!(guard.check("", "", ""), ReplyVerdict::Retry(_)));
        assert_eq!(guard.check(REPLY, REPLY, ""), ReplyVerdict::Use);
        assert_eq!(guard.attempts(), 2);
    }

    #[test]
    fn an_answer_without_a_suggestion_is_not_empty() {
        let mut guard = guard();
        assert_eq!(guard.check("<answer>UTC+1</answer>", "", "UTC+1"), ReplyVerdict::Use);
    }

    #[test]
    fn an_echo_is_retried_once_and_a_real_retry_is_used() {
        let mut guard = guard();
        let ReplyVerdict::Retry(note) = guard.check(ECHO, ECHO, "") else { panic!("the echo was not caught") };
        assert!(note.contains("repeated a message from Ana Laura"));
        assert_eq!(guard.first_attempt(), Some(ECHO));
        assert_eq!(guard.check(REPLY, REPLY, ""), ReplyVerdict::Use);
        assert!(guard.echo_report().is_some_and(|report| report.retry_similarity.is_none()));
    }

    #[test]
    fn two_echoes_fail_and_never_show_a_copy() {
        let mut guard = guard();
        assert!(matches!(guard.check(ECHO, ECHO, ""), ReplyVerdict::Retry(_)));
        assert_eq!(guard.check(ECHO, ECHO, ""), ReplyVerdict::Fail(ReplyFailure::Echoed));
        let copy = "Pq eu nunca precisei dele e ele me enche justamente o saco nisso";
        let mut guard = self::guard();
        assert!(matches!(guard.check(ECHO, ECHO, ""), ReplyVerdict::Retry(_)));
        assert_eq!(guard.check(copy, copy, ""), ReplyVerdict::Fail(ReplyFailure::Echoed));
        assert!(guard.echo_report().is_some_and(|report| report.retry_similarity.is_some()));
    }

    #[test]
    fn an_empty_retry_after_an_echo_fails_as_empty() {
        let mut guard = guard();
        assert!(matches!(guard.check(ECHO, ECHO, ""), ReplyVerdict::Retry(_)));
        assert_eq!(guard.check("", "", ""), ReplyVerdict::Fail(ReplyFailure::Empty));
    }
}
