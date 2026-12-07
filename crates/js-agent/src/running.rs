//! What the running agent program says of itself: which version it is, since when it runs, and
//! the line it prints when it starts.
//!
//! [`Running`] is read once, at the start of the program, and is what the `GET /version` route
//! of [`health`](crate::health) answers and what the hello's `agent_start_secs` says. A handover
//! in place runs the program again in the same process, so the start is the program's, not the
//! process's.
//!
//! # The start line
//!
//! A start prints one line ([`start_line`]):
//! `js-agent: starting <version> pid <pid> (handed over from <previous version>)` when the
//! process before it handed its runs over at a stop request, or `(fresh)` when none did. The
//! handover is told by the handover file the start removes (the request of an update step, see
//! [`crate::lifecycle::handover`]) and the version by the version file the process before it
//! left beside its process file. The version file holds the version and the agent process id of
//! the process file it was left with, and is used only when that id is the one the process file
//! holds now: a version file an earlier process left, under a process file that a release from
//! before the version file wrote since (a rollback), is not taken for that release's. A handover
//! file with no usable version beside it (the id does not match, or the version is empty, over
//! [`MAX_VERSION_LEN`] bytes or has a control character; for instance because the agent before
//! it predates the file) says `handed over from an agent that named no version`. The version
//! file is taken at every start that has a state root.
//!
//! A start that has a state root also removes the drain bound file an update's stop may have
//! left there (see [`crate::lifecycle::drain_bound`]): it asked the process before it, never
//! this one, to end its runs early.

use std::io::Write;
use std::path::Path;

use js_agent_wire::limits::MAX_VERSION_LEN;

use crate::lifecycle::Clock;
use crate::lifecycle::drain_bound;
use crate::lifecycle::handover::{self, Left};

/// Which version of the agent program runs, and since when.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Running {
    /// The version of the program, as its crate says it.
    pub version: &'static str,
    /// When the program started, in whole seconds since the Unix epoch; `None` when its clock
    /// gave no Unix time.
    pub started_secs: Option<u64>,
}

impl Running {
    /// The program `version` as it starts now, by `clock`'s Unix time.
    #[must_use]
    pub fn at_start(version: &'static str, clock: &dyn Clock) -> Self {
        Self {
            version,
            started_secs: clock.unix_ms().map(|ms| ms / 1000),
        }
    }

    /// The text `GET /version` answers: `version <version>` and `started <seconds>` (`started
    /// unknown` when the start is not known), each line ended by a newline.
    #[must_use]
    pub fn body(&self) -> String {
        let started = self
            .started_secs
            .map_or_else(|| "unknown".to_owned(), |secs| secs.to_string());
        format!("version {}\nstarted {started}\n", self.version)
    }
}

/// How the process that starts came to be.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Previous {
    /// No process handed its runs over to it.
    Fresh,
    /// A process handed its runs over to it; the version that process ran, when it left one.
    HandedOver(Option<String>),
}

/// The line a start prints: its `version`, its process id `pid`, and how it came to be.
#[must_use]
pub fn start_line(version: &str, pid: u32, previous: &Previous) -> String {
    let how = match previous {
        Previous::Fresh => "fresh".to_owned(),
        Previous::HandedOver(Some(before)) => format!("handed over from {before}"),
        Previous::HandedOver(None) => "handed over from an agent that named no version".to_owned(),
    };
    format!("js-agent: starting {version} pid {pid} ({how})")
}

/// Whether `text` is a version the start line may name: not empty, at most
/// [`MAX_VERSION_LEN`] bytes, and no control character (a line break included).
fn fits(text: &str) -> bool {
    !text.is_empty() && text.len() <= MAX_VERSION_LEN && !text.chars().any(char::is_control)
}

/// The version the process before left, when what the state root held is usable: a version
/// that [`fits`], left with the process id `id` the process file holds now.
fn left_version(left: Left, id: Option<&str>) -> Option<String> {
    let Left::Kept { text, .. } = left else {
        return None;
    };
    let (version, left_by) = text.split_once('\n')?;
    (fits(version) && Some(left_by) == id).then(|| version.to_owned())
}

/// The start of a process whose state root is `root` (none for a process that keeps none), and
/// the line that says so. With `adopts` (the process adopts runs) a handover file left by an
/// earlier stop is removed: a request is for the process that is running when it is made, never
/// for a later one; that is said, or why it could not be removed, before the start line. The
/// version file the process before left is taken (read and removed) whether or not it is used.
/// `version` is the program's own.
pub(crate) fn announce(root: Option<&Path>, adopts: bool, version: &str, err: &mut dyn Write) {
    let owner = rustix::process::geteuid().as_raw();
    let removed = root.filter(|_| adopts).map(handover::remove);
    // An update's drain bound is for the process that was running when the hook asked for it
    // (see [`drain_bound`]): a start removes one a stop before it left, whatever it adopts. One
    // that cannot be removed is let be; the hook removes it once the stop it asked for is done.
    let _ = root.map(drain_bound::remove);
    let id = root.and_then(handover::process_id);
    let before = root.map_or(Left::Absent, |root| handover::take_version(root, owner));
    let before = left_version(before, id.as_deref());
    let previous = match removed {
        Some(Ok(true)) => {
            let _ = writeln!(
                err,
                "js-agent: removed a handover file left by an earlier stop"
            );
            Previous::HandedOver(before)
        }
        Some(Err(why)) => {
            let _ = writeln!(
                err,
                "js-agent: warning: a handover file left by an earlier stop cannot be removed \
                 ({why}): a stop of this process may hand its runs over instead of draining"
            );
            Previous::Fresh
        }
        Some(Ok(false)) | None => Previous::Fresh,
    };
    let line = start_line(version, std::process::id(), &previous);
    let _ = writeln!(err, "{line}");
}

#[cfg(test)]
#[path = "running_tests.rs"]
mod tests;
