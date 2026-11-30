//! The run-again ending: the line it prints, the arguments it passes, and what a failed exec
//! ends with.

use std::cell::RefCell;
use std::ffi::OsString;
use std::io;
use std::process::ExitCode;
use std::time::Duration;

use js_testkit::dir::TestDir;

use super::{exec, run_again};
use crate::lifecycle::handover;
use crate::running::announce;

fn args(words: &[&str]) -> Vec<OsString> {
    words.iter().map(OsString::from).collect()
}

#[test]
fn running_again_says_so_and_passes_the_arguments_as_given() {
    let given = args(&["/usr/bin/js-agent", "--flags-file", "/etc/js-agent.flags"]);
    let seen = RefCell::new(Vec::new());
    let mut err = Vec::new();
    let again = |words: &[OsString]| {
        seen.borrow_mut().extend_from_slice(words);
        io::Error::other("stand-in")
    };
    let _ = run_again(&given, &again, &mut err);
    assert_eq!(*seen.borrow(), given);
    let said = String::from_utf8(err).expect("utf8");
    assert!(
        said.starts_with("js-agent: handed over in place: running /usr/bin/js-agent again\n"),
        "{said}"
    );
}

#[test]
fn an_exec_that_returns_ends_with_status_one_and_says_why() {
    let given = args(&["/usr/bin/js-agent"]);
    let mut err = Vec::new();
    let code = run_again(&given, &|_| io::Error::other("stand-in"), &mut err);
    assert_eq!(code, ExitCode::from(1));
    assert_eq!(
        String::from_utf8(err).expect("utf8"),
        "js-agent: handed over in place: running /usr/bin/js-agent again\n\
         js-agent: cannot run /usr/bin/js-agent again in place: stand-in; the runs are left as they \
         are for the agent the unit starts next\n"
    );
}

#[test]
fn a_command_line_with_no_program_is_an_error_and_names_none() {
    let mut err = Vec::new();
    let code = run_again(&[], &exec, &mut err);
    assert_eq!(code, ExitCode::from(1));
    assert_eq!(
        String::from_utf8(err).expect("utf8"),
        "js-agent: handed over in place: running  again\n\
         js-agent: cannot run  again in place: there is no program name; the runs are left as they \
         are for the agent the unit starts next\n"
    );
}

#[test]
fn the_real_exec_of_a_program_that_does_not_exist_returns_the_error() {
    let missing = std::env::temp_dir().join("js-agent-no-such-program-for-exec");
    let why = exec(&[missing.into_os_string(), OsString::from("--flag")]);
    assert_eq!(why.kind(), io::ErrorKind::NotFound);
}

/// Asserts the start of the process that runs the program again in place after a handover: the
/// state root holds the handover file and the version file the process before it left (written
/// by the function a stop calls), and the start line says it was handed over from that version,
/// with this program's version and process id, and both files are gone. Catches a start line
/// that says fresh after a handover, one that names its own version as the previous, and a
/// version file left for a later start.
#[test]
fn the_start_after_a_handover_says_the_version_it_was_handed_over_from() {
    let dir = TestDir::under(std::env::temp_dir(), "in-place-start-line");
    let root = dir.path();
    handover::write(root).unwrap();
    let id = "0123456789abcdef0123456789abcdef";
    handover::leave_process(root, id, Duration::from_secs(15), "0.1.0-before").unwrap();
    let mut err = Vec::new();
    announce(Some(root), true, env!("CARGO_PKG_VERSION"), &mut err);
    assert_eq!(
        String::from_utf8(err).expect("utf8"),
        format!(
            "js-agent: removed a handover file left by an earlier stop\n\
             js-agent: starting {} pid {} (handed over from 0.1.0-before)\n",
            env!("CARGO_PKG_VERSION"),
            std::process::id()
        )
    );
    assert!(!root.join(handover::HANDOVER_FILE).exists());
    assert!(!root.join(handover::VERSION_FILE).exists());
}
