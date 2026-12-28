//! The help pages and the usage errors of `js-bundle`, held to golden files under
//! `goldens/`. The Mojo program (`src/js_bundle_cli`) reads the same files in its tests, so
//! a change to the command line moves both programs' tests together.
//!
//! Each case is the arguments after the program's name; the text is what clap prints for
//! them, as the program prints it: help and version on standard output with exit 0, a usage
//! error on standard error with exit 2.

use clap::{CommandFactory as _, error::ErrorKind};
use js_bundle_cli::Cli;

/// The directory of the goldens.
const GOLDENS: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/goldens");

/// One command line the program is held to: its golden, its words, whether it is a help
/// page (exit 0, standard output) or a usage error (exit 2, standard error).
struct Case {
    golden: &'static str,
    args: Vec<&'static str>,
    help: bool,
}

fn help(golden: &'static str, args: &[&'static str]) -> Case {
    Case {
        golden,
        args: args.to_vec(),
        help: true,
    }
}

fn usage(golden: &'static str, args: &[&'static str]) -> Case {
    Case {
        golden,
        args: args.to_vec(),
        help: false,
    }
}

/// `pack` with its four required flags and then `flags`, so the flag under test is the one
/// refused.
fn pack(flags: &[&'static str]) -> Vec<&'static str> {
    let mut args = vec![
        "pack",
        "--out",
        "o",
        "--name",
        "n",
        "--bundle-version",
        "1.0.0",
        "--os-version",
        "14.0",
    ];
    args.extend_from_slice(flags);
    args
}

fn cases() -> Vec<Case> {
    vec![
        help("help/js-bundle.txt", &["--help"]),
        help("help/js-bundle-pack.txt", &["pack", "--help"]),
        help("help/js-bundle-inspect.txt", &["inspect", "--help"]),
        help("help/js-bundle-verify.txt", &["verify", "--help"]),
        help("help/js-bundle-push.txt", &["push", "--help"]),
        help("help/js-bundle.short.txt", &["-h"]),
        help("help/js-bundle-pack.short.txt", &["pack", "-h"]),
        help("help/js-bundle-inspect.short.txt", &["inspect", "-h"]),
        help("help/js-bundle-verify.short.txt", &["verify", "-h"]),
        help("help/js-bundle-push.short.txt", &["push", "-h"]),
        help("help/help-pack.txt", &["help", "pack"]),
        help("help/help-push.txt", &["help", "push"]),
        help("help/help.txt", &["help"]),
        usage("usage/no-verb.txt", &[]),
        usage("usage/unknown-verb.txt", &["frob"]),
        usage("usage/unknown-flag.txt", &["pack", "--bogus"]),
        usage("usage/pack-missing-required.txt", &["pack"]),
        usage("usage/inspect-no-layout.txt", &["inspect"]),
        usage("usage/inspect-two-layouts.txt", &["inspect", "a", "b"]),
        usage("usage/verify-no-scratch.txt", &["verify", "x"]),
        usage("usage/push-no-to.txt", &["push", "x"]),
        usage(
            "usage/push-user-without-password-file.txt",
            &["push", "x", "--to", "r/p:1", "--user", "u"],
        ),
        usage(
            "usage/push-password-file-without-user.txt",
            &["push", "x", "--to", "r/p:1", "--password-file", "f"],
        ),
        usage(
            "usage/pack-env-unknown-op.txt",
            &pack(&["--env", "frob:X=1"]),
        ),
        usage("usage/pack-env-no-op.txt", &pack(&["--env", "nothing"])),
        usage("usage/pack-env-no-value.txt", &pack(&["--env", "set"])),
        usage("usage/pack-read-unknown.txt", &pack(&["--read", "disk"])),
        usage(
            "usage/pack-network-unknown.txt",
            &pack(&["--network", "wide"]),
        ),
        usage(
            "usage/pack-entrypoint-shape.txt",
            &pack(&["--entrypoint", "tool"]),
        ),
        usage("usage/pack-tree-shape.txt", &pack(&["--tree", "main"])),
        usage("usage/pack-license-shape.txt", &pack(&["--license", "MIT"])),
        usage(
            "usage/pack-annotation-shape.txt",
            &pack(&["--annotation", "k"]),
        ),
        usage("usage/pack-out-twice.txt", &pack(&["--out", "p"])),
        usage(
            "usage/pack-network-twice.txt",
            &pack(&["--network", "on", "--network", "off"]),
        ),
        usage(
            "usage/inspect-digest-without-value.txt",
            &["inspect", "x", "--digest"],
        ),
        usage(
            "usage/verify-scratch-without-value.txt",
            &["verify", "x", "--scratch"],
        ),
    ]
}

/// What the program prints for `args`: the text, and whether it is help or a usage error.
fn printed(args: &[&str]) -> (String, ErrorKind, i32, bool) {
    let words = std::iter::once("js-bundle").chain(args.iter().copied());
    let error = Cli::command()
        .try_get_matches_from(words)
        .expect_err("these command lines print help or are refused");
    (
        error.to_string(),
        error.kind(),
        error.exit_code(),
        error.use_stderr(),
    )
}

/// Asserts that every command line prints its golden, with the exit status and the stream
/// the Mojo program's tests expect. The goldens that differ are listed with the text each
/// should hold as one JSON string, so the text can be copied from a test log exactly.
#[test]
fn help_pages_and_usage_errors_match_the_goldens() {
    let mut differing = Vec::new();
    for case in &cases() {
        let (text, kind, code, on_stderr) = printed(&case.args);
        assert_eq!(code, if case.help { 0 } else { 2 }, "{:?}", case.args);
        assert_eq!(on_stderr, !case.help, "{:?}", case.args);
        assert_eq!(kind == ErrorKind::DisplayHelp, case.help, "{:?}", case.args);
        let path = std::path::Path::new(GOLDENS).join(case.golden);
        let golden = std::fs::read_to_string(&path).unwrap_or_default();
        if text != golden {
            let shown = serde_json::to_string(&text).unwrap_or_default();
            differing.push(format!("{}: {shown}", path.display()));
        }
    }
    assert!(differing.is_empty(), "\n{}", differing.join("\n"));
}

/// Proves `--version` is `js-bundle <workspace version>` on standard output with exit 0.
/// Catches a program that names itself otherwise or prints its version on standard error.
#[test]
fn the_version_is_the_name_and_the_workspace_version() {
    for flag in ["--version", "-V"] {
        let (text, kind, code, on_stderr) = printed(&[flag]);
        assert_eq!(kind, ErrorKind::DisplayVersion);
        assert_eq!((code, on_stderr), (0, false));
        assert_eq!(text, format!("js-bundle {}\n", env!("CARGO_PKG_VERSION")));
    }
}
