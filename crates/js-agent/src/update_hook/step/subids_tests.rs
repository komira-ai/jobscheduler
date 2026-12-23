//! The job user's ranges, by the postinst's rules: what counts as a range, which block is free,
//! and what the files hold after [`give_ranges`].

use std::cell::Cell;
use std::fs;
use std::path::Path;

use js_testkit::dir::TestDir;

use super::{FIRST_ID, SubidError, ends_open, free_start, give_ranges, has_range, job_uid, number};

/// A clean image's accounts and groups.
const PASSWD: &str = "root:x:0:0:root:/root:/bin/bash\n";
const GROUP: &str = "root:x:0:\n";

/// A root below a scratch directory with the files `files` (path below the root, text).
fn root_with(name: &str, files: &[(&str, &str)]) -> TestDir {
    let dir = TestDir::under(std::env::temp_dir(), name);
    fs::create_dir_all(dir.path().join("etc")).unwrap();
    for (file, text) in files {
        fs::write(dir.path().join(file), text).unwrap();
    }
    dir
}

/// The text of `file` below `root`, `None` when it is not there.
fn text(root: &Path, file: &str) -> Option<String> {
    fs::read_to_string(root.join(file)).ok()
}

/// Two owned texts, for [`free_start`].
fn two(first: &str, second: &str) -> [String; 2] {
    [first.to_owned(), second.to_owned()]
}

/// Asserts what the postinst takes for a number: decimal digits only, at most 10 after the
/// leading zeros (read without them, so `010` is ten, not octal eight), and all zeros as 0.
/// Catches a reader that takes a sign, a space or an 11-digit value the shell would refuse.
#[test]
fn a_number_is_at_most_ten_digits_after_its_leading_zeros() {
    assert_eq!(number("200000"), Some(200_000));
    assert_eq!(number("010"), Some(10));
    assert_eq!(number("000"), Some(0));
    assert_eq!(number("00009999999999"), Some(9_999_999_999));
    assert_eq!(number("10000000000"), None);
    assert_eq!(number(""), None);
    assert_eq!(number("-1"), None);
    assert_eq!(number(" 1"), None);
    assert_eq!(number("65536\r"), None);
}

/// Asserts the job user's uid field: the first line naming the user, as written (not checked
/// for a number), a last line without a newline included, none when no line names it or the
/// text is empty. Catches a reader that takes the last match or drops an unterminated line.
#[test]
fn the_job_users_uid_is_the_third_field_of_its_first_line() {
    let passwd = "root:x:0:0::/:/bin/sh\njsjob:x:998:998::/:/bin/false\njsjob:x:5:5::/:/x\n";
    assert_eq!(job_uid(passwd).as_deref(), Some("998"));
    assert_eq!(job_uid("jsjob:x:abc").as_deref(), Some("abc"));
    assert_eq!(job_uid("jsjob").as_deref(), Some(""));
    assert_eq!(job_uid("root:x:0:0::/:/bin/sh\n"), None);
    assert_eq!(job_uid(""), None);
}

/// Asserts what counts as the job user's range: exactly three fields, the user's name or its
/// known uid, a first id above 0, 65536 ids or more, an end at or below 2^32. A line of four
/// fields, a second user's line, a first id of 0, a short range and one past 2^32 are none,
/// and an unknown or empty uid matches no line. Catches the reader taking a range the agent's
/// start check refuses, so the agent would never start.
#[test]
fn a_range_is_three_fields_with_a_first_id_above_0_and_65536_ids_below_2_to_the_32() {
    assert!(has_range("jsjob:200000:65536\n", None));
    assert!(has_range("998:200000:65536", Some("998")));
    assert!(has_range("other:1:1\njsjob:4294901760:65536", None));
    assert!(has_range("jsjob:0001:0065536\n", None));
    assert!(!has_range("998:200000:65536\n", None));
    assert!(!has_range(":200000:65536\n", Some("")));
    assert!(!has_range("999:200000:65536\n", Some("998")));
    assert!(!has_range("jsjob:200000:65536:x\n", None));
    assert!(!has_range("jsjob:200000\n", None));
    assert!(!has_range("jsjob:0:65536\n", None));
    assert!(!has_range("jsjob:200000:65535\n", None));
    assert!(!has_range("jsjob:4294901761:65536\n", None));
    assert!(!has_range("jsjob:x:65536\n", None));
    assert!(!has_range("jsjob:200000:x\n", None));
    assert!(!has_range("other:200000:65536\n", None));
    assert!(!has_range("", None));
}

/// Asserts the free block: 200000 on a clean host; past every range that overlaps it, in
/// either file and whoever's it is, and past each uid or gid inside it, repeating until
/// nothing moves (a range found after a uid moved the block is still left). A range or an id
/// that is not a number, and a line of the wrong shape, move nothing; a range that ends where
/// the block starts, or starts where it ends, is not in its way; no block below 2^32 is
/// `None`. Catches a block that lands on another user's ids or overlaps an existing range.
#[test]
fn the_free_block_overlaps_no_range_uid_or_gid_and_ends_below_2_to_the_32() {
    let none = two("", "");
    assert_eq!(free_start(&none, &none), Some(FIRST_ID));
    // Adjacent ranges on each side are not in the way.
    let beside = two("a:100000:100000\nb:265536:10\n", "");
    assert_eq!(free_start(&beside, &none), Some(FIRST_ID));
    let overlaps = two("a:150000:60000\n", "b:210000:10\n");
    assert_eq!(free_start(&overlaps, &none), Some(210_010));
    let ids = two("u:x:200005:200005::/:/x\n", "g:x:240000:\n");
    assert_eq!(free_start(&none, &ids), Some(240_001));
    // A uid moves the block onto a range listed before it: the next round moves it past.
    let behind = two("a:300000:10\n", "");
    let uid = two("u:x:265000:1::/:/x\n", "");
    assert_eq!(free_start(&behind, &uid), Some(300_010));
    let junk = two("a:x:65536\nb:200000:y\nc\n", "u:x:abc:\n");
    assert_eq!(free_start(&junk, &two("u:x:abc:\nv\n", "")), Some(FIRST_ID));
    // A last line without a newline counts, unless its first field is empty.
    assert_eq!(free_start(&two("a:200000:10", ""), &none), Some(200_010));
    assert_eq!(free_start(&two(":200000:10", ""), &none), Some(FIRST_ID));
    assert_eq!(free_start(&two(":200000:10\n", ""), &none), Some(200_010));
    let full = two("a:200000:4294767296\n", "");
    assert_eq!(free_start(&full, &none), None);
    let last = two("a:200000:4294701760\n", "");
    assert_eq!(free_start(&last, &none), Some(4_294_901_760));
}

/// Asserts which texts end open: not empty and no final newline.
#[test]
fn a_text_ends_open_when_its_last_line_has_no_newline() {
    assert!(ends_open("a:1:2"));
    assert!(!ends_open("a:1:2\n"));
    assert!(!ends_open(""));
}

/// Asserts the files a clean host is left with: the same range from 200000 in both, made when
/// they were not there, each write announced first; a second run finds them and writes
/// nothing. Catches a range given twice, or a different block in each file.
#[test]
fn a_clean_host_gets_one_range_in_each_file_once() {
    let root = root_with(
        "subids-clean",
        &[("etc/passwd", PASSWD), ("etc/group", GROUP)],
    );
    let writes = Cell::new(0);
    let bump = || writes.set(writes.get() + 1);
    assert_eq!(give_ranges(root.path(), &bump).unwrap(), Some(FIRST_ID));
    assert_eq!(writes.get(), 2);
    for file in ["etc/subuid", "etc/subgid"] {
        assert_eq!(
            text(root.path(), file).as_deref(),
            Some("jsjob:200000:65536\n")
        );
    }
    assert_eq!(give_ranges(root.path(), &bump).unwrap(), None);
    assert_eq!(writes.get(), 2);
    assert_eq!(
        text(root.path(), "etc/subuid").as_deref(),
        Some("jsjob:200000:65536\n")
    );
}

/// Asserts that a range the host has is kept byte for byte (its file not written, a missing
/// final newline included) and only the other file gets a block, past that range; a range of
/// the job user's uid counts as its own. Catches a postinst port that rewrites or duplicates
/// a hand-made range.
#[test]
fn a_range_the_host_has_is_kept_and_only_the_other_file_gets_one() {
    let passwd = format!("{PASSWD}jsjob:x:998:998::/nonexistent:/usr/sbin/nologin\n");
    let root = root_with(
        "subids-kept",
        &[
            ("etc/passwd", &passwd),
            ("etc/group", GROUP),
            ("etc/subuid", "998:296608:65536"),
            ("etc/subgid", "other:100000:65536"),
        ],
    );
    assert_eq!(give_ranges(root.path(), &|| {}).unwrap(), Some(FIRST_ID));
    assert_eq!(
        text(root.path(), "etc/subuid").as_deref(),
        Some("998:296608:65536")
    );
    assert_eq!(
        text(root.path(), "etc/subgid").as_deref(),
        Some("other:100000:65536\njsjob:200000:65536\n")
    );
}

/// Asserts that a range too small, or one from 0, is not taken for one: each file gets a
/// proper range after it, past the small one, and the bad lines stay. Catches a port that
/// keeps a range the agent refuses.
#[test]
fn a_range_too_small_or_from_0_gets_a_proper_one_beside_it() {
    let root = root_with(
        "subids-bad",
        &[
            ("etc/passwd", PASSWD),
            ("etc/subuid", "jsjob:200000:100\n"),
            ("etc/subgid", "jsjob:0:65536\n"),
        ],
    );
    assert_eq!(give_ranges(root.path(), &|| {}).unwrap(), Some(200_100));
    assert_eq!(
        text(root.path(), "etc/subuid").as_deref(),
        Some("jsjob:200000:100\njsjob:200100:65536\n")
    );
    assert_eq!(
        text(root.path(), "etc/subgid").as_deref(),
        Some("jsjob:0:65536\njsjob:200100:65536\n")
    );
}

/// Asserts that a host with no free block below 2^32 is refused with the postinst's own words
/// and nothing is written. Catches a range that wraps past 2^32.
#[test]
fn no_free_block_is_refused_and_nothing_is_written() {
    let root = root_with("subids-full", &[("etc/subuid", "x:200000:4294767296\n")]);
    let why = give_ranges(root.path(), &|| panic!("nothing is written")).unwrap_err();
    assert!(matches!(why, SubidError::NoRoom));
    assert_eq!(
        why.to_string(),
        "no free block of 65536 ids below 2^32 for jsjob in /etc/subuid and /etc/subgid; add \
         one, or the agent will not start"
    );
    assert_eq!(
        text(root.path(), "etc/subuid").as_deref(),
        Some("x:200000:4294767296\n")
    );
    assert_eq!(text(root.path(), "etc/subgid"), None);
}

/// Asserts that a file that is not a regular file (a directory in place of the passwd and the
/// group) is read as one that is not there, as the postinst's `[ -f ]` skips it: the ranges are
/// given. Catches a port that refuses a host the postinst sets up.
#[test]
fn a_file_that_is_not_regular_is_read_as_missing() {
    let root = root_with("subids-not-regular", &[]);
    fs::create_dir(root.path().join("etc/passwd")).unwrap();
    fs::create_dir(root.path().join("etc/group")).unwrap();
    assert_eq!(give_ranges(root.path(), &|| {}).unwrap(), Some(FIRST_ID));
    assert_eq!(
        text(root.path(), "etc/subgid").as_deref(),
        Some("jsjob:200000:65536\n")
    );
}

/// Asserts that a file that cannot be looked at (below an `etc` that is a regular file) is
/// refused naming it, before anything is written, and that a subordinate id file that is a
/// directory is refused when it is to be written. Catches a reader that takes a file it could
/// not see for an empty one and writes a range that may overlap what is in it.
#[test]
fn a_file_that_cannot_be_read_is_named_and_nothing_is_written() {
    let root = root_with("subids-unreadable", &[]);
    fs::remove_dir(root.path().join("etc")).unwrap();
    fs::write(root.path().join("etc"), "a file").unwrap();
    let why = give_ranges(root.path(), &|| panic!("nothing is written")).unwrap_err();
    let path = root.path().join("etc/passwd");
    assert!(
        matches!(&why, SubidError::Io { path: named, .. } if named == &path),
        "{why}"
    );
    assert!(
        why.to_string()
            .starts_with(&format!("{}: ", path.display()))
    );

    let root = root_with("subids-subuid-dir", &[]);
    fs::create_dir(root.path().join("etc/subuid")).unwrap();
    let why = give_ranges(root.path(), &|| {}).unwrap_err();
    let path = root.path().join("etc/subuid");
    assert!(
        matches!(&why, SubidError::Io { path: named, .. } if named == &path),
        "{why}"
    );
}

/// Asserts that a file that cannot be written (a link into a directory that is not there) is
/// refused naming it. Catches a write error read as success.
#[test]
fn a_file_that_cannot_be_written_is_named() {
    let root = root_with(
        "subids-unwritable",
        &[("etc/subuid", "jsjob:200000:65536\n")],
    );
    let subgid = root.path().join("etc/subgid");
    std::os::unix::fs::symlink(root.path().join("gone/subgid"), &subgid).unwrap();
    let why = give_ranges(root.path(), &|| {}).unwrap_err();
    assert!(
        matches!(&why, SubidError::Io { path, .. } if path == &subgid),
        "{why}"
    );
}
