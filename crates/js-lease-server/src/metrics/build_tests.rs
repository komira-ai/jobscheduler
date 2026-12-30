//! The series that names the server program ([`super::build`]).

use super::build::{Build, THIS, write};

/// Asserts the family is written whole, its labels escaped: a build of version `1.2.3` from the
/// commit `0123abc` writes its `HELP` and `TYPE` lines and one sample of 1 with both labels, and a
/// label holding a double quote, a backslash and a line feed is escaped as the text format
/// requires. Catches a sample with a label missing, a value other than 1, and a label written raw.
#[test]
fn the_build_is_one_sample_of_1_with_its_version_and_commit() {
    let mut out = String::new();
    write(
        &mut out,
        Build {
            version: "1.2.3",
            commit: "0123abc",
        },
    );
    let help = "# HELP js_build_info The server program answering: its version and the commit it was built from (unknown for a build outside the release workflow), as labels of a sample of 1.\n";
    let expected = format!(
        "{help}# TYPE js_build_info gauge\njs_build_info{{version=\"1.2.3\",commit=\"0123abc\"}} 1\n"
    );
    assert_eq!(out, expected);
    let mut odd = String::new();
    write(
        &mut odd,
        Build {
            version: "a\"b",
            commit: "c\\d\ne",
        },
    );
    let last = odd.lines().last().unwrap();
    assert_eq!(
        last,
        "js_build_info{version=\"a\\\"b\",commit=\"c\\\\d\\ne\"} 1"
    );
}

/// Asserts this program names the version its package was built at and a commit that is never
/// empty. Catches a version that is not the package's and an empty commit label.
#[test]
fn this_program_names_its_package_version_and_a_commit() {
    assert_eq!(THIS.version, env!("CARGO_PKG_VERSION"));
    assert!(!THIS.commit.is_empty());
}
