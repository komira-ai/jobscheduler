//! What `drain` notes in the hold file after the text for a person ([`HOLD_TEXT`]), for
//! `resume` to read back: whether a cordon was in force before the drain, and the host facts
//! when the drain began, and the time the hold lapses at. The agent reads nothing in the file
//! but that last line (`expires_unix`, see [`crate::lifecycle::hold`]).
//!
//! ```text
//! js-agent starts no work on this host and keeps it cordoned while this file is here
//! cordoned_before=false
//! facts=os=linux arch=x86_64 ...
//! expires_unix=1767225600
//! ```

use crate::lifecycle::hold::{HOLD_EXPIRES, HOLD_TEXT};

/// The length of a hold from its last renewal, in seconds: a drain and the maintenance after it
/// (an OS update, a reboot) finish well within it, and a run that never comes back to resume
/// gives the host back to the agent within it, as the hold then lapses.
pub const HOLD_SECS: u64 = 6 * 3600;

/// The longest a drain that is still waiting goes before it writes the hold again with a fresh
/// expiry, in seconds, so a long drain never lets its own hold lapse.
pub const HOLD_REFRESH_SECS: u64 = 3600;

/// The line that says whether a cordon was in force before the drain.
const CORDONED_BEFORE: &str = "cordoned_before=";

/// The line of the host facts when the drain began.
const FACTS: &str = "facts=";

/// What `drain` notes in the hold file.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct Note {
    /// A cordon was in force when the drain began: an operator's, or another holder's.
    /// `resume` leaves it in force.
    pub(super) cordoned_before: bool,
    /// The host facts when the drain began, `None` when they could not be read.
    pub(super) facts: Option<String>,
    /// The time the hold lapses at, in whole seconds since the Unix epoch; `None` for a hold an
    /// earlier drain wrote, which has no expiry.
    pub(super) expires_unix: Option<u64>,
}

impl Note {
    /// The text of the hold file: [`HOLD_TEXT`], then the note, a line each (the expiry last).
    pub(super) fn text(&self) -> String {
        let mut text = format!("{HOLD_TEXT}{CORDONED_BEFORE}{}\n", self.cordoned_before);
        if let Some(facts) = &self.facts {
            text.push_str(&format!("{FACTS}{facts}\n"));
        }
        let expires = self
            .expires_unix
            .map(|at| format!("{HOLD_EXPIRES}{at}\n"))
            .unwrap_or_default();
        text.push_str(&expires);
        text
    }

    /// The note of a hold file's text. A line it does not know is ignored, and a text without
    /// the note (a hold file a person wrote) reads as no cordon before, no facts and no expiry:
    /// `resume` then lifts the cordon and restarts nothing.
    pub(super) fn parse(text: &str) -> Note {
        Note {
            cordoned_before: value(text, CORDONED_BEFORE) == Some("true"),
            facts: value(text, FACTS).map(str::to_owned),
            expires_unix: value(text, HOLD_EXPIRES).and_then(|expires| expires.parse().ok()),
        }
    }
}

/// The rest of the first line of `text` that starts with `key`.
fn value<'t>(text: &'t str, key: &str) -> Option<&'t str> {
    text.lines().find_map(|line| line.strip_prefix(key))
}
