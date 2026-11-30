//! The judge of the js-agent package's tmpfiles.d file: the directories a crun job's ids walk
//! down to their run directory below the scratch root must let others search them (`x`).
//! komira-ai/jobscheduler#1013's package gave the scratch mount point `0700` there, so no job's
//! ids could reach its run directory; it was found by a fresh install.

use std::collections::BTreeMap;

/// Where the package puts its one tmpfiles.d file (below the root): the file boot applies.
pub const TMPFILES: &str = "usr/lib/tmpfiles.d/js-agent-crun.conf";

/// The directories a crun job's ids walk down to the run directory below the scratch root,
/// which the package's tmpfiles.d file declares.
pub const WALK: [&str; 3] = [
    "/var/lib/js-agent",
    "/var/lib/js-agent/scratch",
    "/var/lib/js-agent/scratch/runs",
];

/// The `d` lines of a tmpfiles.d file: each path with the mode of the first line that names it
/// (systemd-tmpfiles applies the first and ignores the rest). A mode that is not octal is `None`.
#[must_use]
pub fn directories(text: &str) -> BTreeMap<String, Option<u32>> {
    let mut found = BTreeMap::new();
    for line in text.lines() {
        let fields: Vec<&str> = line.split_whitespace().collect();
        if let ["d", path, mode, ..] = fields[..] {
            found
                .entry(path.to_owned())
                .or_insert_with(|| u32::from_str_radix(mode, 8).ok());
        }
    }
    found
}

/// What the tmpfiles.d file `text` gets wrong about [`WALK`]: one line per directory it does not
/// declare, or declares with a mode a job's ids cannot search through (others need `x`).
#[must_use]
pub fn walk_problems(text: &str) -> Vec<String> {
    let declared = directories(text);
    WALK.iter()
        .filter_map(|path| match declared.get(*path) {
            Some(Some(mode)) if mode & 0o001 != 0 => None,
            Some(Some(mode)) => Some(format!(
                "/{TMPFILES} gives {path} mode {mode:04o}: a job's ids cannot search it on the way to the run directory (others need x)"
            )),
            Some(None) => Some(format!("/{TMPFILES} gives {path} a mode that is not octal")),
            None => Some(format!("/{TMPFILES} does not declare {path}")),
        })
        .collect()
}
