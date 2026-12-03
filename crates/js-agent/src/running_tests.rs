//! What the running program says of itself: the answer of `GET /version`, the start line, and
//! the start that takes the version the process before left.

use std::fs::{self, Permissions};
use std::os::unix::fs::{PermissionsExt, symlink};
use std::path::Path;
use std::time::Duration;

use js_testkit::dir::TestDir;

use super::{Previous, Running, announce, start_line};
use crate::lifecycle::Clock;
use crate::lifecycle::drain_bound::{self, DRAIN_BOUND_FILE};
use crate::lifecycle::handover::{self, HANDOVER_FILE, PROCESS_FILE, VERSION_FILE};

const ID: &str = "0123456789abcdef0123456789abcdef";

/// A clock whose Unix time is as given.
struct Fixed(Option<u64>);

impl Clock for Fixed {
    fn now_ms(&self) -> u64 {
        0
    }

    fn unix_ms(&self) -> Option<u64> {
        self.0
    }
}

fn scratch(name: &str) -> TestDir {
    TestDir::under(std::env::temp_dir(), name)
}

/// The line a start of version 9.9.9 in this process prints, with `how` in the parentheses.
fn line(how: &str) -> String {
    format!(
        "js-agent: starting 9.9.9 pid {} ({how})\n",
        std::process::id()
    )
}

/// What a start of version 9.9.9 over `root` prints.
fn started(root: Option<&Path>, adopts: bool) -> String {
    let mut err = Vec::new();
    announce(root, adopts, "9.9.9", &mut err);
    String::from_utf8(err).expect("utf8")
}

/// Leaves what a process that handed over leaves: the handover request, and the version file.
fn handed_over(root: &Path, version: &str) {
    handover::write(root).unwrap();
    handover::leave_process(root, ID, Duration::from_secs(15), version).unwrap();
}

/// Puts `text` as the file `name` of `root`, private as the process that ends leaves it.
fn put(root: &Path, name: &str, text: &str) {
    let file = root.join(name);
    fs::write(&file, text).unwrap();
    fs::set_permissions(&file, Permissions::from_mode(0o600)).unwrap();
}

/// Puts `version` as the version file, left with the process file of [`ID`] as a stop leaves
/// them, without checking the version as the stop would not either.
fn put_version(root: &Path, version: &str) {
    put(root, PROCESS_FILE, &format!("{ID}\n15000\n"));
    put(root, VERSION_FILE, &format!("{version}\n{ID}\n"));
}

/// Proves the program's start is the unix seconds of its clock, none when the clock gives none,
/// and that the answer of `GET /version` is `version` and `started` lines, `unknown` for a start
/// that is not known. Catches milliseconds sent as seconds and a missing time said as 0.
#[test]
fn the_start_is_whole_seconds_of_the_clock_and_the_body_says_both_lines() {
    let known = Running::at_start("1.2.3", &Fixed(Some(1_800_000_123_999)));
    assert_eq!(
        known,
        Running {
            version: "1.2.3",
            started_secs: Some(1_800_000_123)
        }
    );
    assert_eq!(known.body(), "version 1.2.3\nstarted 1800000123\n");
    let unknown = Running::at_start("1.2.3", &Fixed(None));
    assert_eq!(unknown.started_secs, None);
    assert_eq!(unknown.body(), "version 1.2.3\nstarted unknown\n");
}

/// Proves the start line of each way a process can start. Catches a line that names the wrong
/// version, drops the process id, or says nothing of a handover from an agent that left no
/// version.
#[test]
fn the_start_line_says_how_the_process_came_to_be() {
    assert_eq!(
        start_line("1.2.3", 42, &Previous::Fresh),
        "js-agent: starting 1.2.3 pid 42 (fresh)"
    );
    assert_eq!(
        start_line("1.2.3", 42, &Previous::HandedOver(Some("1.2.2".to_owned()))),
        "js-agent: starting 1.2.3 pid 42 (handed over from 1.2.2)"
    );
    assert_eq!(
        start_line("1.2.3", 42, &Previous::HandedOver(None)),
        "js-agent: starting 1.2.3 pid 42 (handed over from an agent that named no version)"
    );
}

/// Proves a start with no state root, and one over an empty state root, print the fresh line
/// alone. Catches a start that claims a handover nothing asked for.
#[test]
fn a_start_with_no_handover_is_fresh() {
    assert_eq!(started(None, true), line("fresh"));
    let dir = scratch("running-fresh");
    assert_eq!(started(Some(dir.path()), true), line("fresh"));
}

/// Proves a handover file and the version file the process before left make a start that names
/// that version, after the line that says the handover file is removed, and that both files are
/// gone and a start after it is fresh. Catches a start that leaves either file for a later one.
#[test]
fn a_start_after_a_handover_names_the_version_and_takes_both_files() {
    let dir = scratch("running-handed-over");
    let root = dir.path();
    handed_over(root, "0.1.0-before");
    assert_eq!(
        started(Some(root), true),
        format!(
            "js-agent: removed a handover file left by an earlier stop\n{}",
            line("handed over from 0.1.0-before")
        )
    );
    assert!(!root.join(HANDOVER_FILE).exists());
    assert!(!root.join(VERSION_FILE).exists());
    assert_eq!(started(Some(root), true), line("fresh"));
}

/// Proves a version file with no handover file beside it, as a start that was not asked for a
/// handover leaves, is not a handover: the start is fresh, and the file is removed so a later
/// start does not meet it. Catches a stale version naming a start that nothing handed over to.
#[test]
fn a_stale_version_file_without_a_handover_is_fresh_and_removed() {
    let dir = scratch("running-stale");
    let root = dir.path();
    put_version(root, "0.0.9");
    assert_eq!(started(Some(root), true), line("fresh"));
    assert!(!root.join(VERSION_FILE).exists());
}

/// Proves a start removes the drain bound file an update's stop of the process before it left,
/// whether or not it adopts runs, and says nothing of it: the start is fresh. Catches a bound
/// left for a later stop of this process, which would cut an operator's drain short.
#[test]
fn a_start_removes_a_drain_bound_the_stop_before_it_left() {
    for adopts in [true, false] {
        let dir = scratch("running-drain-bound");
        let root = dir.path();
        drain_bound::write(root, 300).unwrap();
        assert_eq!(started(Some(root), adopts), line("fresh"), "{adopts}");
        assert!(!root.join(DRAIN_BOUND_FILE).exists(), "{adopts}");
    }
}

/// Proves a process that adopts nothing leaves a handover file where it is and still takes the
/// version file. Catches a no-jobs agent that removes a request that is not its to remove.
#[test]
fn a_start_that_adopts_nothing_leaves_the_handover_file_and_takes_the_version() {
    let dir = scratch("running-no-adopt");
    let root = dir.path();
    handed_over(root, "0.1.0-before");
    assert_eq!(started(Some(root), false), line("fresh"));
    assert!(root.join(HANDOVER_FILE).exists());
    assert!(!root.join(VERSION_FILE).exists());
}

/// Proves a handover with no version file, and one whose version file is empty, too long, or has
/// a control character or a second line, names no version, and that a version of exactly the
/// longest length is named. Catches a version taken from a file that breaks its bound, and a
/// handover from an agent before the file that is told as a fresh start.
#[test]
fn a_handover_whose_version_is_missing_or_unusable_names_no_version() {
    let no_version = line("handed over from an agent that named no version");
    let said_for = |version: Option<&str>| {
        let dir = scratch("running-unusable");
        let root = dir.path();
        handover::write(root).unwrap();
        version.iter().for_each(|text| put_version(root, text));
        let text = started(Some(root), true);
        assert!(!root.join(VERSION_FILE).exists(), "{version:?}");
        text
    };
    let removed = "js-agent: removed a handover file left by an earlier stop\n";
    assert_eq!(said_for(None), format!("{removed}{no_version}"));
    let longest = "v".repeat(64);
    let too_long = "v".repeat(65);
    for text in ["", "a\u{7}b", "two\nlines", too_long.as_str()] {
        let said = said_for(Some(text));
        assert_eq!(said, format!("{removed}{no_version}"), "{text:?}");
    }
    assert_eq!(
        said_for(Some(&longest)),
        format!("{removed}{}", line(&format!("handed over from {longest}")))
    );
}

/// Proves a version file that breaks the form (open to group and others, or a link) is not used
/// and is removed: the handover is told, from an agent that named no version. Catches a version
/// taken from a file another user or a link put there.
#[test]
fn a_version_file_that_breaks_the_form_is_not_used() {
    let no_version = line("handed over from an agent that named no version");
    let removed = "js-agent: removed a handover file left by an earlier stop\n";

    let open = scratch("running-open");
    handed_over(open.path(), "0.1.0-before");
    let file = open.path().join(VERSION_FILE);
    fs::set_permissions(&file, Permissions::from_mode(0o644)).unwrap();
    assert_eq!(
        started(Some(open.path()), true),
        format!("{removed}{no_version}")
    );
    assert!(!file.exists());

    let linked = scratch("running-linked");
    handover::write(linked.path()).unwrap();
    let target = linked.path().join("elsewhere");
    put_version(linked.path(), "0.0.1");
    fs::rename(linked.path().join(VERSION_FILE), &target).unwrap();
    symlink(&target, linked.path().join(VERSION_FILE)).unwrap();
    assert_eq!(
        started(Some(linked.path()), true),
        format!("{removed}{no_version}")
    );
    assert!(fs::symlink_metadata(linked.path().join(VERSION_FILE)).is_err());
    assert!(target.exists(), "what the link named is left");
}

/// Proves a handover file that cannot be removed (a directory is under its name) is named in a
/// warning that says what it costs, the start line says fresh, and the version file is taken
/// all the same. Catches a start that says it was handed over to when its request is still there.
#[test]
fn a_handover_file_that_cannot_be_removed_is_a_warning_and_the_start_is_fresh() {
    let dir = scratch("running-stuck");
    let root = dir.path();
    fs::create_dir(root.join(HANDOVER_FILE)).unwrap();
    put_version(root, "0.1.0-before");
    let said = started(Some(root), true);
    let warning = "js-agent: warning: a handover file left by an earlier stop cannot be removed (";
    let costs = "): a stop of this process may hand its runs over instead of draining\n";
    assert!(said.starts_with(warning), "{said}");
    assert!(
        said.ends_with(&format!("{costs}{}", line("fresh"))),
        "{said}"
    );
    assert!(!root.join(VERSION_FILE).exists());
}

/// Proves a version file is used only beside the process file it was left with: one whose
/// process file a release from before the version file rewrote since (a rollback, so another
/// id), and one in the form before the id was written beside the version, name no version.
/// Catches a start that names the version of a process two stops back.
#[test]
fn a_version_left_with_another_process_file_names_no_version() {
    let removed = "js-agent: removed a handover file left by an earlier stop\n";
    let no_version = line("handed over from an agent that named no version");

    let rolled_back = scratch("running-rolled-back");
    handed_over(rolled_back.path(), "0.1.0-before");
    let other = "fedcba9876543210fedcba9876543210";
    put(
        rolled_back.path(),
        PROCESS_FILE,
        &format!("{other}\n15000\n"),
    );
    assert_eq!(
        started(Some(rolled_back.path()), true),
        format!("{removed}{no_version}")
    );

    let bare = scratch("running-bare-version");
    handed_over(bare.path(), "0.1.0-before");
    put(bare.path(), VERSION_FILE, "0.1.0-before\n");
    assert_eq!(
        started(Some(bare.path()), true),
        format!("{removed}{no_version}")
    );
}
