//! What the agent keeps of its count of the server's silence, so that a restart cannot reset
//! it: `silence.json` in the state root, the wall-clock time of the last 200 welcome or 200
//! heartbeat answer and the silence limit the last welcome told.
//!
//! It is written whole (a temporary file, synced, renamed over, the directory synced, as a
//! held result is) whenever either changed, at most once a step. A new process reads it
//! before its first hello: the age of the silence counts from the recorded time, and the
//! recorded limit applies until a welcome tells another. A file that is missing, cannot be
//! read or does not parse is no record, and the count starts when the process arms the bound.
//! An agent of an earlier release never reads the file.

use std::path::Path;

use serde::{Deserialize, Serialize};

use super::held::{read_capped, write_whole};

/// The name of the file, in the state root.
const FILE: &str = "silence.json";

/// The most bytes of the file that are read: a record is two numbers.
const MAX: u64 = 4096;

/// What the file holds. A field that is not known is left out of the file.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(super) struct Record {
    /// The Unix time in milliseconds of the last 200 welcome or heartbeat answer.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) heard_unix_ms: Option<u64>,
    /// The silence limit the last welcome told, in milliseconds; none when it told none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) limit_ms: Option<u64>,
}

/// The record in the state root `root`; none when there is no file or it cannot be used.
pub(super) fn read(root: &Path) -> Option<Record> {
    let text = read_capped(&root.join(FILE), MAX).ok()?;
    serde_json::from_str(&text).ok()
}

/// Writes `record` to the state root `root`.
///
/// # Errors
///
/// The text says why the file could not be written.
pub(super) fn write(root: &Path, record: &Record) -> Result<(), String> {
    // Two optional numbers always serialise; a failure would write an empty file, which a read
    // takes for no record.
    let body = serde_json::to_vec(record).unwrap_or_default();
    write_whole(root, FILE, &body).map_err(|why| why.to_string())
}
