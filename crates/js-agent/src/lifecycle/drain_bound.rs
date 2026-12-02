//! The drain bound file: a request, made by the update hook's `cutover` just before it stops the
//! agent's unit for an update that drains the host, that the agent's stop end its runs once the
//! bound it names has passed, instead of after `--drain-wait`.
//!
//! # What it changes
//!
//! A stop request (SIGTERM) that does not hand over drains (see the crate's `run` module): the
//! agent takes no new job, says `draining`, lets its runs go on for `--drain-wait`, then stops
//! them, each `killed` with the detail `host-stop`, which the lease server ends as lost and runs
//! again on another host. When the stop request finds [`DRAIN_BOUND_FILE`] in the state root
//! (`--state-root`), of its form, the runs are stopped once its bound has passed, or once
//! `--drain-wait` has when that is shorter: an update holds the host out of service for the
//! bound, never for its longest job, and the unit's stop timeout, sized for `--drain-wait`, still
//! covers the drain. A stop that finds no file (an operator's, a reboot's) waits `--drain-wait`
//! as before, and so does one that finds a file that is not of its form, which the agent names
//! in its log.
//!
//! The file is looked at once, when the stop request is taken; one written later changes nothing
//! for that stop. The update hook removes it once the unit is down, and the agent removes one it
//! finds at its start (see the crate's `running` module): a request is for the process that is
//! running when it is made, never for a later one.
//!
//! # Its form
//!
//! The bound in whole seconds, in decimal digits, and a newline. It is written as the handover
//! file is (see [`super::handover`]): through [`DRAIN_BOUND_TEMP_FILE`] with mode 0600, synced,
//! renamed and the directory synced, and it must be a regular file of the agent's user, not a
//! link, that group and others have no permission on.

use std::fs;
use std::io;
use std::path::Path;
use std::time::Duration;

use super::handover::{of_form, sync, write_through};

/// The name of the drain bound file in the state root.
pub const DRAIN_BOUND_FILE: &str = "drain-bound";

/// The temporary file the drain bound file is written through, renamed over
/// [`DRAIN_BOUND_FILE`].
pub const DRAIN_BOUND_TEMP_FILE: &str = "drain-bound.tmp";

/// What the state root says of an update's drain bound.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DrainBound {
    /// There is no drain bound file: a drain waits `--drain-wait`.
    Absent,
    /// The file is there, of its form, and asks for this bound.
    Asked(Duration),
    /// A file is there under the name that breaks the rule of its form, cannot be looked at
    /// or read, or does not hold a number of seconds; the text says why. A drain waits
    /// `--drain-wait`.
    Refused(String),
}

/// The drain bound of the state root `root`, whose files belong to the user `owner`: the file
/// looked at without following a link, and read when it is of its form.
#[must_use]
pub fn read(root: &Path, owner: u32) -> DrainBound {
    let path = root.join(DRAIN_BOUND_FILE);
    let meta = match fs::symlink_metadata(&path) {
        Ok(meta) => meta,
        Err(why) if why.kind() == io::ErrorKind::NotFound => return DrainBound::Absent,
        Err(why) => return DrainBound::Refused(format!("it cannot be looked at: {why}")),
    };
    let read = |()| fs::read_to_string(&path).map_err(|why| format!("it cannot be read: {why}"));
    let text = of_form(&meta, owner).and_then(read);
    match text.and_then(|text| seconds(&text)) {
        Ok(bound) => DrainBound::Asked(bound),
        Err(why) => DrainBound::Refused(why),
    }
}

/// The bound `text` holds: decimal digits, and a newline or not (no sign, no space).
fn seconds(text: &str) -> Result<Duration, String> {
    let digits = text.strip_suffix('\n').unwrap_or(text);
    let plain = digits.bytes().all(|byte| byte.is_ascii_digit());
    let secs = digits.parse::<u64>().ok().filter(|_| plain);
    secs.map(Duration::from_secs)
        .ok_or_else(|| format!("it does not hold a whole number of seconds: {text:?}"))
}

/// Writes the drain bound file of `root` asking for `secs` seconds, as the handover file is
/// written (see the module documentation). A file that is there already is written again.
///
/// # Errors
///
/// Any step failed. The file is then what it was before, or the new one: never a part of it.
pub fn write(root: &Path, secs: u64) -> io::Result<()> {
    let names = (DRAIN_BOUND_TEMP_FILE, DRAIN_BOUND_FILE);
    write_through(root, names, &format!("{secs}\n"))
}

/// Removes the drain bound file of `root` and syncs the directory; `true` when there was one.
///
/// # Errors
///
/// The file is there and cannot be removed, or the sync failed.
pub fn remove(root: &Path) -> io::Result<bool> {
    match fs::remove_file(root.join(DRAIN_BOUND_FILE)) {
        Err(why) if why.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(why) => Err(why),
        Ok(()) => sync(root).map(|()| true),
    }
}

#[cfg(test)]
#[path = "drain_bound_tests.rs"]
mod tests;
