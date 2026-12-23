//! The job user's subordinate id ranges, given by the rules of the package's postinst
//! (`packaging/js-agent/deb/postinst`, its `subids`, `has_range` and `free_start`), for the
//! first install's package setup in `prepare` (see [`package_setup`](super::package_setup)).
//! The postinst keeps its own shell copy, which a forced install runs with no `prepare`; a test
//! of xtask (`crates/xtask/tests/js_agent_postinst.rs`) runs both on the same hosts and compares
//! the files they leave, byte for byte.
//!
//! For each of `etc/subuid` and `etc/subgid` below the root that gives the job user (`jsjob`)
//! no range the agent accepts, a line `jsjob:<first>:65536` is appended, after a newline when
//! the file's last line has none (a file that is not there is made). A range the agent accepts
//! is a line of exactly three fields that names the user, or its uid in `etc/passwd`, with a
//! first id above 0 and 65536 ids or more that end at or below 2^32. `<first>` is the
//! first id from 200000 that starts 65536 ids overlapping no range of either file
//! and holding no uid of `etc/passwd` and no gid of `etc/group`, the same in both files. A file
//! that has a range is left as it is. A number is what the postinst takes for one: decimal
//! digits only, at most 10 of them after the leading zeros. A file is read only when it is a
//! regular file (links followed), as the postinst's `[ -f ]` has it, and as lines split at
//! each newline; a last line without one counts when it is not empty (when its first field is
//! not, for the loops that split fields), as the shell's `read ... || [ -n "$var" ]` has it.

use std::fs::{self, OpenOptions};
use std::io::{self, Write as _};
use std::path::{Path, PathBuf};

/// The job user: the account `js-agent-crun.service` names with `--job-user`, which the
/// package's sysusers file makes and the postinst gives its ranges.
pub(super) const JOB_USER: &str = "jsjob";

/// The ids of the range given: the least the agent's start check accepts.
pub(super) const RANGE_IDS: u64 = 65_536;

/// The lowest first id of a range given.
pub(super) const FIRST_ID: u64 = 200_000;

/// 2^32: a range ends at or below it.
const LIMIT: u64 = 1 << 32;

/// The subordinate id files, below the root.
const SUBID_FILES: [&str; 2] = ["etc/subuid", "etc/subgid"];

/// The user and group databases, below the root.
const PASSWD: &str = "etc/passwd";
const GROUP: &str = "etc/group";

/// Why the ranges could not be given.
#[derive(Debug, thiserror::Error)]
pub enum SubidError {
    /// A file could not be read or written.
    #[error("{}: {source}", path.display())]
    Io {
        /// The file.
        path: PathBuf,
        /// What the system said.
        source: io::Error,
    },
    /// Every block of 65536 ids from 200000 that overlaps no range, uid or gid of the host ends
    /// above 2^32. The text is the postinst's warning.
    #[error(
        "no free block of {RANGE_IDS} ids below 2^32 for {JOB_USER} in /etc/subuid and \
         /etc/subgid; add one, or the agent will not start"
    )]
    NoRoom,
}

/// Gives the job user a range in each subordinate id file below `root` that has none (see the
/// module header), calling `before_write` before each file is written. Returns the first id
/// of the range written, or `None` when both files had one and nothing was written.
///
/// # Errors
/// A file cannot be read (one that is not there is read as empty) or written, or no block is
/// free below 2^32 ([`SubidError::NoRoom`], nothing written).
pub fn give_ranges(root: &Path, before_write: &dyn Fn()) -> Result<Option<u64>, SubidError> {
    let passwd = read(root, PASSWD)?;
    let uid = job_uid(&passwd);
    let texts = [read(root, SUBID_FILES[0])?, read(root, SUBID_FILES[1])?];
    let need: Vec<usize> = (0..SUBID_FILES.len())
        .filter(|&at| !has_range(&texts[at], uid.as_deref()))
        .collect();
    if need.is_empty() {
        return Ok(None);
    }
    let ids = [passwd, read(root, GROUP)?];
    let start = free_start(&texts, &ids).ok_or(SubidError::NoRoom)?;
    for at in need {
        before_write();
        append(&root.join(SUBID_FILES[at]), &texts[at], start)?;
    }
    Ok(Some(start))
}

/// The text of `file` below `root`, as UTF-8 with each invalid byte replaced (no digit and no
/// `:` is lost); empty when it is not there or, links followed, is not a regular file, as the
/// postinst reads a file only when `[ -f ]` holds.
fn read(root: &Path, file: &str) -> Result<String, SubidError> {
    let path = root.join(file);
    let looked = fs::metadata(&path).and_then(|meta| match meta.is_file() {
        true => fs::read(&path).map(Some),
        false => Ok(None),
    });
    match looked {
        Ok(bytes) => Ok(String::from_utf8_lossy(&bytes.unwrap_or_default()).into_owned()),
        Err(why) if why.kind() == io::ErrorKind::NotFound => Ok(String::new()),
        Err(source) => Err(SubidError::Io { path, source }),
    }
}

/// Appends the job user's range from `start` to `path`, whose text is `text`, after a newline
/// when its last line has none, in one write.
fn append(path: &Path, text: &str, start: u64) -> Result<(), SubidError> {
    let lead = if ends_open(text) { "\n" } else { "" };
    let line = format!("{lead}{JOB_USER}:{start}:{RANGE_IDS}\n");
    OpenOptions::new()
        .append(true)
        .create(true)
        .open(path)
        .and_then(|mut file| file.write_all(line.as_bytes()))
        .map_err(|source| SubidError::Io {
            path: path.to_owned(),
            source,
        })
}

/// The lines of `text` as the shell's `read` loop sees them: each piece ended by a newline, and
/// a last piece without one when `keep_last` takes it.
fn lines<'a>(text: &'a str, keep_last: fn(&str) -> bool) -> impl Iterator<Item = &'a str> {
    let ended = text.ends_with('\n');
    let mut pieces: Vec<&str> = text.split('\n').collect();
    // The piece after the last newline: empty when the text ends with one.
    let last = pieces.pop().unwrap_or_default();
    let open = (!ended && keep_last(last)).then_some(last);
    pieces.into_iter().chain(open)
}

/// Whether a last line without a newline is read by `read -r a b ... || [ -n "$a" ]`: its first
/// field is not empty.
fn first_field_set(line: &str) -> bool {
    !line.split(':').next().unwrap_or_default().is_empty()
}

/// Whether a last line without a newline is read by `IFS= read -r line || [ -n "$line" ]`.
fn line_set(line: &str) -> bool {
    !line.is_empty()
}

/// Field `at` (0 first) of a line split at each `:`; empty when the line has fewer.
fn field(line: &str, at: usize) -> &str {
    line.split(':').nth(at).unwrap_or_default()
}

/// The value of `text` when it is a decimal number of at most 10 digits after its leading
/// zeros (the postinst's `number`).
fn number(text: &str) -> Option<u64> {
    if text.is_empty() || !text.bytes().all(|byte| byte.is_ascii_digit()) {
        return None;
    }
    let digits = text.trim_start_matches('0');
    // All zeros leave nothing to parse, which is 0; ten digits or fewer always fit.
    (digits.len() <= 10).then(|| digits.parse().unwrap_or(0))
}

/// The uid field of the job user's first line in the passwd text `passwd`, as written (the
/// postinst's `job_uid`); `None` when no line names the user.
fn job_uid(passwd: &str) -> Option<String> {
    lines(passwd, first_field_set)
        .find(|line| field(line, 0) == JOB_USER)
        .map(|line| field(line, 2).to_owned())
}

/// Whether a line of the subordinate id text `text` gives the job user (by name, or by `uid`
/// when it is known and not empty) a range the agent accepts (the postinst's `has_range`).
fn has_range(text: &str, uid: Option<&str>) -> bool {
    lines(text, line_set).any(|line| {
        let parts: Vec<&str> = line.split(':').collect();
        let &[owner, first, count] = parts.as_slice() else {
            return false;
        };
        let named = owner == JOB_USER || uid.is_some_and(|uid| !uid.is_empty() && owner == uid);
        match (named, number(first), number(count)) {
            (true, Some(first), Some(count)) => {
                first > 0 && count >= RANGE_IDS && first + count <= LIMIT
            }
            _ => false,
        }
    })
}

/// The first id at or above [`FIRST_ID`] that starts [`RANGE_IDS`] ids overlapping no range of
/// the subordinate id texts `subids` and holding no id of the passwd and group texts `ids`
/// (their third field); `None` when that block ends above 2^32 (the postinst's `free_start`).
fn free_start(subids: &[String; 2], ids: &[String; 2]) -> Option<u64> {
    let mut start = FIRST_ID;
    let mut moved = true;
    while moved {
        moved = false;
        for line in subids.iter().flat_map(|text| lines(text, first_field_set)) {
            if let (Some(first), Some(count)) = (number(field(line, 1)), number(field(line, 2)))
                && start < first + count
                && first < start + RANGE_IDS
            {
                start = first + count;
                moved = true;
            }
        }
        for line in ids.iter().flat_map(|text| lines(text, first_field_set)) {
            if let Some(id) = number(field(line, 2))
                && (start..start + RANGE_IDS).contains(&id)
            {
                start = id + 1;
                moved = true;
            }
        }
    }
    (start + RANGE_IDS <= LIMIT).then_some(start)
}

/// Whether `text` is not empty and its last line has no newline (the postinst's `ends_open`).
fn ends_open(text: &str) -> bool {
    !text.is_empty() && !text.ends_with('\n')
}

#[cfg(test)]
#[path = "subids_tests.rs"]
mod tests;
