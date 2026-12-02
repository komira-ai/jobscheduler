//! The drain bound file: what the hook writes is the bound the agent reads, and a file that
//! breaks its form is no request.

use std::fs;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::time::Duration;

use js_testkit::dir::TestDir;

use super::{DRAIN_BOUND_FILE, DRAIN_BOUND_TEMP_FILE, DrainBound, read, remove, write};

fn scratch(name: &str) -> TestDir {
    TestDir::under(std::env::temp_dir(), name)
}

fn me() -> u32 {
    rustix::process::geteuid().as_raw()
}

/// Proves the bound the hook writes is the one the agent reads, the file written private and
/// through its temporary file, written again over itself, and removed once: catches a request
/// the agent reads as another bound, one left open to others, and a removal that says it removed
/// a file that was not there.
#[test]
fn a_written_bound_is_read_back_and_a_removed_one_is_none() {
    let dir = scratch("drain-bound-write");
    let root = dir.path();
    assert_eq!(read(root, me()), DrainBound::Absent);
    write(root, 300).unwrap();
    let file = root.join(DRAIN_BOUND_FILE);
    assert_eq!(fs::read_to_string(&file).unwrap(), "300\n");
    assert_eq!(
        fs::metadata(&file).unwrap().permissions().mode() & 0o777,
        0o600
    );
    assert!(!root.join(DRAIN_BOUND_TEMP_FILE).exists());
    assert_eq!(
        read(root, me()),
        DrainBound::Asked(Duration::from_secs(300))
    );
    write(root, 0).unwrap();
    assert_eq!(read(root, me()), DrainBound::Asked(Duration::ZERO));
    assert!(remove(root).unwrap());
    assert_eq!(read(root, me()), DrainBound::Absent);
    assert!(!remove(root).unwrap());
}

/// Proves the text of a bound: digits with or without the newline are read; a sign, a space, a
/// fraction, nothing at all and text that is not UTF-8 are not, and the refusal names the text.
/// Catches a file a person edited read as some other bound than the one it shows.
#[test]
fn only_decimal_digits_are_a_bound() {
    let dir = scratch("drain-bound-text");
    let root = dir.path();
    let file = root.join(DRAIN_BOUND_FILE);
    let put = |bytes: &[u8]| {
        fs::write(&file, bytes).unwrap();
        fs::set_permissions(&file, fs::Permissions::from_mode(0o600)).unwrap();
        read(root, me())
    };
    assert_eq!(put(b"45"), DrainBound::Asked(Duration::from_secs(45)));
    for text in ["+45\n", " 45\n", "4.5\n", "\n", "", "45\n\n"] {
        assert_eq!(
            put(text.as_bytes()),
            DrainBound::Refused(format!(
                "it does not hold a whole number of seconds: {text:?}"
            )),
            "{text:?}"
        );
    }
    let DrainBound::Refused(why) = put(&[0xff, b'\n']) else {
        panic!("text that is not UTF-8 is read as a bound");
    };
    assert!(why.starts_with("it cannot be read: "), "{why}");
}

/// Proves a file that breaks the form of the files the update writes is no request, and says
/// why: open to the group, another user's, a directory, a link. Catches a bound a job or another
/// user could plant to cut an operator's drain short.
#[test]
fn a_file_that_breaks_the_form_is_no_request_and_says_why() {
    let dir = scratch("drain-bound-form");
    let root = dir.path();
    let file = root.join(DRAIN_BOUND_FILE);

    fs::write(&file, "300\n").unwrap();
    fs::set_permissions(&file, fs::Permissions::from_mode(0o640)).unwrap();
    assert_eq!(
        read(root, me()),
        DrainBound::Refused("group or others have permission on it (mode 0640)".to_owned())
    );

    fs::set_permissions(&file, fs::Permissions::from_mode(0o600)).unwrap();
    let other = me().wrapping_add(1);
    assert_eq!(
        read(root, other),
        DrainBound::Refused(format!(
            "it is owned by user {}, not by the user running the agent ({other})",
            me()
        ))
    );

    fs::remove_file(&file).unwrap();
    let target = root.join("elsewhere");
    fs::write(&target, "300\n").unwrap();
    fs::set_permissions(&target, fs::Permissions::from_mode(0o600)).unwrap();
    symlink(&target, &file).unwrap();
    assert_eq!(
        read(root, me()),
        DrainBound::Refused("it is not a regular file (a link is not accepted)".to_owned())
    );
}

/// Proves a state root that cannot be looked in is no request, and that a write and a removal
/// there fail rather than report success. Catches an unreadable root read as a bound, and a
/// request reported as made where no agent could read it.
#[test]
fn a_root_that_cannot_be_looked_in_is_no_request_and_writing_there_fails() {
    let dir = scratch("drain-bound-root");
    let root = dir.path().join("not-a-dir");
    fs::write(&root, "x").unwrap();
    let DrainBound::Refused(why) = read(&root, me()) else {
        panic!("a root that is a file is read as a request or as none");
    };
    assert!(why.starts_with("it cannot be looked at: "), "{why}");
    assert!(write(&root, 300).is_err());
    assert!(remove(&root).is_err());
}
