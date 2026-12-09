//! Skills: named instructions the user switches on and off in Settings > Skills. Enabled ones reach
//! the model in the system prompt, after the writing preferences. The default skill, humanize, is
//! on from the first run and can be edited or switched off, but not removed.

use std::collections::HashSet;

use serde::{Deserialize, Serialize};

pub const DEFAULT_SKILL_ID: &str = "humanize";

/// Condensed from the humanizer skill (MIT, github.com/blader/humanizer): the patterns that most
/// often make AI text sound like AI, without the full guide, which would cost tokens on every reply.
pub const HUMANIZE_INSTRUCTIONS: &str = r#"Write so the text reads like the writer, without changing what it says. Avoid these patterns:
- "Not X but Y" contrasts, or any contrast that only adds weight. State the point directly.
- One-line closers that repeat the point ("That is the real win.", "Let that sink in.").
- Sayings that sound deep ("the real question is", "at its core"). Say the specific claim instead.
- Triads and dashes used by reflex. Use the number of items the content has, and dashes only where the meaning needs them.
- Inflated claims ("pivotal", "a testament to", "stands as") on ordinary facts.
- Sales language and stock words ("delve", "crucial", "showcase", "landscape", "tapestry").
- Bold labels and title case on every item.
- Filler and chat leftovers ("Certainly!", "Great question", "I hope this helps").
Keep every fact, name, number and date. Vary sentence length. Do not invent details. Keep the register of the conversation: casual messages stay casual."#;

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct Skill {
    pub id: String,
    pub name: String,
    pub instructions: String,
    pub enabled: bool,
}

pub fn default_skill() -> Skill {
    Skill { id: DEFAULT_SKILL_ID.into(), name: "Humanize".into(), instructions: HUMANIZE_INSTRUCTIONS.into(), enabled: true }
}

pub fn default_skills() -> Vec<Skill> {
    vec![default_skill()]
}

fn is_default(skill: &Skill) -> bool {
    skill.id == DEFAULT_SKILL_ID
}

/// Checks a list before it is saved: every skill has a unique id, a name, and instructions, and the
/// default skill is still there.
pub fn validate(skills: &[Skill]) -> Result<(), String> {
    let mut ids = HashSet::new();
    for skill in skills {
        if skill.id.trim().is_empty() || !ids.insert(skill.id.as_str()) {
            return Err("Each skill needs its own id.".into());
        }
        if skill.name.trim().is_empty() {
            return Err("A skill needs a name.".into());
        }
        if skill.instructions.trim().is_empty() {
            return Err("A skill needs instructions.".into());
        }
    }
    if !skills.iter().any(is_default) {
        return Err("The default skill cannot be removed.".into());
    }
    Ok(())
}

/// The list with the default skill's text and name restored. It keeps its on or off choice, and is
/// added back if it is missing.
pub fn with_default_restored(skills: &[Skill]) -> Vec<Skill> {
    let mut restored: Vec<Skill> =
        skills.iter().map(|skill| if is_default(skill) { Skill { enabled: skill.enabled, ..default_skill() } } else { skill.clone() }).collect();
    if !restored.iter().any(is_default) {
        restored.insert(0, default_skill());
    }
    restored
}

/// The instructions of the skills that are on, trimmed, in list order.
pub fn enabled_instructions(skills: &[Skill]) -> Vec<String> {
    skills
        .iter()
        .filter(|skill| skill.enabled)
        .map(|skill| skill.instructions.trim())
        .filter(|instructions| !instructions.is_empty())
        .map(str::to_owned)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn custom(id: &str, enabled: bool) -> Skill {
        Skill { id: id.into(), name: "Custom".into(), instructions: format!("Text of {id}."), enabled }
    }

    #[test]
    fn the_default_skill_is_humanize_and_on() {
        let skill = &default_skills()[0];
        assert_eq!((skill.id.as_str(), skill.enabled), (DEFAULT_SKILL_ID, true));
        assert!(skill.instructions.starts_with("Write so the text reads like the writer"));
    }

    #[test]
    fn only_enabled_skills_are_applied_in_order() {
        let skills = [custom("a", true), custom("b", false), custom("c", true)];
        assert_eq!(enabled_instructions(&skills), ["Text of a.", "Text of c."]);
    }

    #[test]
    fn the_default_skill_cannot_be_removed() {
        assert!(validate(&default_skills()).is_ok());
        assert!(validate(&[custom("a", true)]).is_err());
        assert!(validate(&[default_skill(), custom("a", true)]).is_ok());
    }

    #[test]
    fn skills_need_unique_ids_names_and_instructions() {
        assert!(validate(&[default_skill(), custom(DEFAULT_SKILL_ID, true)]).is_err());
        let unnamed = Skill { name: " ".into(), ..custom("a", true) };
        assert!(validate(&[default_skill(), unnamed]).is_err());
        let empty = Skill { instructions: String::new(), ..custom("a", true) };
        assert!(validate(&[default_skill(), empty]).is_err());
    }

    #[test]
    fn restoring_the_default_keeps_its_switch_and_adds_it_back() {
        let edited = Skill { name: "Mine".into(), instructions: "Changed.".into(), enabled: false, ..default_skill() };
        let restored = with_default_restored(&[edited, custom("a", true)]);
        assert_eq!(restored[0], Skill { enabled: false, ..default_skill() });
        assert_eq!(with_default_restored(&[custom("a", true)])[0], default_skill());
    }
}
