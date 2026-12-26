//! The unit a release carries, and whether it differs from the one the previous release
//! carried: the comparison `prepare` makes so that `cutover` knows whether the agent restarts
//! on a new unit layout (systemd's `Slice`, `Delegate`, `DelegateSubgroup`, `ExecStart`...) and
//! waits for the unit's cgroup to empty before it starts, and whether the change is one the new
//! agent takes up at a plain start with the runs left where they are, which lets the update hand
//! the runs over by stop and start instead of draining (see [`plan_change`]).
//!
//! A release directory is read in one of two layouts, told apart by `tree/`:
//!
//! - with a `tree/` directory it is a native package (a `.deb` installed by hostkeeper's apt
//!   installer, which keeps the package's files there as they are laid out on the system): the
//!   unit is `tree/usr/lib/systemd/system/<unit>` for a systemd unit and
//!   `tree/Library/LaunchDaemons/<unit>.plist` for a launchd job, and the agent is
//!   `tree/usr/bin/js-agent` (a `.deb`) or
//!   `tree/Library/Application Support/js-agent/bin/js-agent` (a macOS package);
//! - without it, it is an archive release of the earlier format: the unit is `units/<unit>` or
//!   `units/<unit>.plist` ([`Manager::file_name`]) and the agent is `bin/js-agent`.
//!
//! The layouts may differ between the previous release and the staged one: the first native
//! update of a host that ran an archive release still compares the units, each read as its own
//! layout says. The previous release's file is the installed unit. A previous release that
//! carries no unit (the agent was installed some other way before) counts as a change, named
//! [`INSTALLED_MISSING`].
//!
//! A systemd unit is compared as the list of its assignments: the `[Section]` and `Key=value`
//! lines, with comments, blank lines and the spacing around a key and a value taken away and a
//! line ending in a backslash joined to the next. The values of one key are compared in order.
//! A line before the first section or without `=` is ignored, as systemd ignores it. A plist is
//! compared as the bytes it is.
//!
//! A systemd unit's change is taken up at a start when every key that differs is one of these,
//! and any other change (a key not named here, a plist, an installed unit that is missing) is
//! not:
//!
//! - `Service.MemoryMin`, `Service.MemoryLow`, `Service.MemoryHigh` and `Service.MemoryMax`
//!   ([`START_KEYS`]): systemd writes them to the unit's cgroup where it is, and they move no
//!   process and name no root;
//! - `Service.LimitNOFILE` ([`START_KEYS`]): systemd sets it on the agent's process when it
//!   starts it, and the jobs left running keep the limit they started with;
//! - `Service.ExecStart`, when each command line differs only in the flags of [`START_FLAGS`] and
//!   their values (the flag and the next word, or `flag=value`), the other words the same and in
//!   the same order and as many command lines on each side. A command line that quotes or escapes
//!   (`"`, `'` or `\`), or that names such a flag with no value after it (the end of the line or a
//!   word that starts with `-`), is not split here, and its change is not taken up at a start.
//!
//! The layout keys (`Slice`, `Delegate`, `DelegateSubgroup`, `KillMode`, `Type`), every `[Unit]`
//! and `[Install]` key, and every flag that names a root or a runtime path (`--state-root`,
//! `--scratch-root`, `--crun-bin` and the rest) stay a restart on a new unit, so the default is
//! still the drain.

use std::collections::{BTreeMap, BTreeSet};
use std::io;
use std::path::{Path, PathBuf};

use super::record::UnitRestart;

/// The name the plan gives to the change when the previous release carries no unit file.
pub const INSTALLED_MISSING: &str = "(installed unit missing)";

/// The `[Service]` keys whose change the agent takes up at a plain start (see the module header).
const START_KEYS: [&str; 5] = [
    "LimitNOFILE",
    "MemoryHigh",
    "MemoryLow",
    "MemoryMax",
    "MemoryMin",
];

/// The flags of `ExecStart` whose change the agent takes up at a plain start: each takes a value
/// and names no root or runtime path (see the module header).
const START_FLAGS: [&str; 1] = ["--supervisor-memory-min"];

/// The section and the key of the agent's command line.
const EXEC_START: (&str, &str) = ("Service", "ExecStart");

/// The directory of an archive release that holds its units.
const UNITS_DIR: &str = "units";

/// The directory of a native package release that holds the package's files.
const TREE_DIR: &str = "tree";

/// The agent's file in an archive release.
const ARCHIVE_AGENT: &str = "bin/js-agent";

/// The agent's file in a native package release of a systemd host (a `.deb`).
const NATIVE_AGENT: &str = "tree/usr/bin/js-agent";

/// The agent's file in a native package release of a launchd host (a macOS package).
const NATIVE_MAC_AGENT: &str = "tree/Library/Application Support/js-agent/bin/js-agent";

/// The directory of a native package release that holds a systemd unit.
const NATIVE_SYSTEMD_DIR: &str = "tree/usr/lib/systemd/system";

/// The directory of a native package release that holds a launchd job.
const NATIVE_LAUNCHD_DIR: &str = "tree/Library/LaunchDaemons";

/// The package's sysusers file in a native package release of a systemd host, at the path the
/// `.deb` installs it (`/usr/lib/sysusers.d/js-agent.conf`).
const NATIVE_SYSUSERS: &str = "tree/usr/lib/sysusers.d/js-agent.conf";

/// Whether `release` is a native package release (it holds `tree/`).
fn is_native(release: &Path) -> bool {
    release.join(TREE_DIR).is_dir()
}

/// Where the package's sysusers file lies in the release directory `release` when it is a
/// native package release (whether the file is there is not looked at); `None` for an archive
/// release, which carries none.
pub(crate) fn sysusers_in(release: &Path) -> Option<PathBuf> {
    is_native(release).then(|| release.join(NATIVE_SYSUSERS))
}

/// The agent's file in the release directory `release` of a host under `manager`, in the layout
/// the directory has.
#[must_use]
pub fn agent_in(manager: Manager, release: &Path) -> PathBuf {
    release.join(match (is_native(release), manager) {
        (false, _) => ARCHIVE_AGENT,
        (true, Manager::Systemd) => NATIVE_AGENT,
        (true, Manager::Launchd) => NATIVE_MAC_AGENT,
    })
}

/// Which unit manager runs the agent, and so what the unit file is.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Manager {
    /// systemd: the unit is a unit file.
    Systemd,
    /// launchd: the unit is a property list.
    Launchd,
}

impl Manager {
    /// The file name of `unit` in a release's unit directory.
    #[must_use]
    pub fn file_name(self, unit: &str) -> String {
        match self {
            Manager::Systemd => unit.to_owned(),
            Manager::Launchd => format!("{unit}.plist"),
        }
    }

    /// The path of the unit file in the release directory `release`, in the layout the
    /// directory has (see the module header).
    #[must_use]
    pub fn path_in(self, release: &Path, unit: &str) -> PathBuf {
        let dir = match (is_native(release), self) {
            (false, _) => UNITS_DIR,
            (true, Manager::Systemd) => NATIVE_SYSTEMD_DIR,
            (true, Manager::Launchd) => NATIVE_LAUNCHD_DIR,
        };
        release.join(dir).join(self.file_name(unit))
    }
}

/// Why the units of two releases could not be compared.
#[derive(Debug, thiserror::Error)]
pub enum PlanError {
    /// The staged release carries no unit file, or it cannot be read.
    #[error("the staged release carries no readable unit {}: {source}", path.display())]
    Staged {
        /// The file the staged release should hold.
        path: PathBuf,
        /// What the system said.
        source: io::Error,
    },
    /// The previous release's unit file is there and cannot be read.
    #[error("cannot read the installed unit {}: {source}", path.display())]
    Installed {
        /// The file.
        path: PathBuf,
        /// What the system said.
        source: io::Error,
    },
}

/// The change to the unit between the previous release and the staged one: `None` when the
/// two are the same, otherwise what differs. A first install (`previous` is `None`) has no
/// installed unit to differ from, but the staged release must still carry its unit.
///
/// # Errors
/// [`PlanError::Staged`] when the staged release has no readable unit, and
/// [`PlanError::Installed`] when the previous release's unit is there and cannot be read.
pub fn plan(
    manager: Manager,
    unit: &str,
    staged: &Path,
    previous: Option<&Path>,
) -> Result<Option<UnitRestart>, PlanError> {
    Ok(plan_change(manager, unit, staged, previous)?.map(|change| change.restart))
}

/// A change to the unit (see [`plan`]), and whether the new agent takes all of it up at a
/// plain start, with the runs left in the unit's cgroup (see the module header).
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct UnitChange {
    /// What differs, as the record keeps it.
    pub(crate) restart: UnitRestart,
    /// Every key that differs is one a start takes up: no layout, root or runtime path changes.
    pub(crate) at_start: bool,
}

/// [`plan`], with whether a start takes the change up: what `prepare` decides the hand-over by.
pub(crate) fn plan_change(
    manager: Manager,
    unit: &str,
    staged: &Path,
    previous: Option<&Path>,
) -> Result<Option<UnitChange>, PlanError> {
    let new_path = manager.path_in(staged, unit);
    let new = std::fs::read(&new_path).map_err(|source| PlanError::Staged {
        path: new_path,
        source,
    })?;
    let Some(previous) = previous else {
        return Ok(None);
    };
    let old_path = manager.path_in(previous, unit);
    let old = match std::fs::read(&old_path) {
        Ok(old) => old,
        Err(source) if source.kind() == io::ErrorKind::NotFound => {
            return Ok(Some(UnitChange {
                restart: UnitRestart {
                    changed: vec![INSTALLED_MISSING.to_owned()],
                },
                at_start: false,
            }));
        }
        Err(source) => {
            return Err(PlanError::Installed {
                path: old_path,
                source,
            });
        }
    };
    let (changed, at_start) = match manager {
        Manager::Launchd if old == new => (Vec::new(), false),
        Manager::Launchd => (vec![manager.file_name(unit)], false),
        Manager::Systemd => {
            let (old, new) = (assignments(&old), assignments(&new));
            let keys = differing_keys(&old, &new);
            let at_start = keys
                .iter()
                .all(|key| taken_at_start(key, values(&old, key), values(&new, key)));
            let changed = keys
                .into_iter()
                .map(|(section, key)| format!("{section}.{key}"))
                .collect();
            (changed, at_start)
        }
    };
    Ok((!changed.is_empty()).then_some(UnitChange {
        restart: UnitRestart { changed },
        at_start,
    }))
}

/// The values `assignments` gives `key`, in order; none when it does not set it.
fn values<'a>(assignments: &'a Assignments, key: &(String, String)) -> &'a [String] {
    assignments.get(key).map_or(&[], Vec::as_slice)
}

/// Whether the change of `key` from the values `old` to `new` (none where the unit does not set
/// it) is one the agent takes up at a plain start (see the module header).
fn taken_at_start(key: &(String, String), old: &[String], new: &[String]) -> bool {
    match (key.0.as_str(), key.1.as_str()) {
        EXEC_START => same_but_start_flags(old, new),
        ("Service", name) => START_KEYS.contains(&name),
        _ => false,
    }
}

/// Whether the command lines `old` and `new` are as many and each pair differs only in the flags
/// of [`START_FLAGS`] and their values.
fn same_but_start_flags(old: &[String], new: &[String]) -> bool {
    old.len() == new.len()
        && old
            .iter()
            .zip(new)
            .all(|(old, new)| match (other_words(old), other_words(new)) {
                (Some(old), Some(new)) => old == new,
                _ => false,
            })
}

/// The words of the command line `line` without the flags of [`START_FLAGS`] and their values;
/// `None` when the line quotes or escapes, or names such a flag with no value after it.
fn other_words(line: &str) -> Option<Vec<&str>> {
    if line.contains(['"', '\'', '\\']) {
        return None;
    }
    let mut words = line.split_whitespace();
    let mut kept = Vec::new();
    while let Some(word) = words.next() {
        if START_FLAGS.contains(&word) {
            words.next().filter(|value| !value.starts_with('-'))?;
        } else if !START_FLAGS.iter().any(|flag| {
            word.strip_prefix(flag)
                .is_some_and(|rest| rest.starts_with('='))
        }) {
            kept.push(word);
        }
    }
    Some(kept)
}

/// The assignments of a unit file as `(section, key)` and the values given, in order.
type Assignments = BTreeMap<(String, String), Vec<String>>;

/// The assignments of the unit file `bytes` (see the module header for the reading).
fn assignments(bytes: &[u8]) -> Assignments {
    let text = String::from_utf8_lossy(bytes);
    let mut found = Assignments::new();
    let mut section: Option<String> = None;
    let mut joined = String::new();
    for raw in text.lines() {
        let line = raw.trim();
        // A comment line is skipped wherever it is, inside a continuation too, as systemd does.
        if line.starts_with('#') || line.starts_with(';') {
            continue;
        }
        if let Some(cut) = line.strip_suffix('\\') {
            joined.push_str(cut.trim_end());
            joined.push(' ');
            continue;
        }
        joined.push_str(line);
        let whole = std::mem::take(&mut joined);
        let whole = whole.trim();
        if let Some(name) = whole
            .strip_prefix('[')
            .and_then(|rest| rest.strip_suffix(']'))
        {
            section = Some(name.to_owned());
        } else if let (Some(section), Some((key, value))) = (&section, whole.split_once('=')) {
            found
                .entry((section.clone(), key.trim().to_owned()))
                .or_default()
                .push(value.trim().to_owned());
        }
    }
    found
}

/// The `(section, key)` of every assignment the two lists do not give the same values for,
/// sorted.
fn differing_keys<'a>(old: &'a Assignments, new: &'a Assignments) -> Vec<&'a (String, String)> {
    let keys: BTreeSet<&(String, String)> = old.keys().chain(new.keys()).collect();
    keys.into_iter()
        .filter(|key| old.get(*key) != new.get(*key))
        .collect()
}
