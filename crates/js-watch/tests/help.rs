//! The help text of the program and of its two commands, held to golden files under
//! `goldens/`. The Mojo package `src/js_watch` reads the same files in its tests (its
//! `test_data`) and holds its own help to them.

use std::ffi::OsString;
use std::path::Path;
use std::process::ExitCode;

use js_watch::run;

/// The directory of the help goldens.
const GOLDENS: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/goldens");

/// Each golden file and the words of the command whose `--help` it holds.
const COMMANDS: &[(&str, &[&str])] = &[
    ("js-watch.txt", &[]),
    ("js-watch-run.txt", &["run"]),
    ("js-watch-abort.txt", &["abort"]),
];

/// What `js-watch <words> --help` prints on stdout; it must exit 0 and print nothing on
/// stderr.
fn help(words: &[&str]) -> String {
    let mut args: Vec<OsString> = vec!["js-watch".into()];
    args.extend(words.iter().map(OsString::from));
    args.push("--help".into());
    let (mut out, mut err) = (Vec::new(), Vec::new());
    let code = run(args, &mut out, &mut err, &|_| {});
    assert_eq!(format!("{code:?}"), format!("{:?}", ExitCode::SUCCESS));
    assert!(err.is_empty(), "{words:?}");
    String::from_utf8(out).unwrap()
}

/// Asserts that `--help` of the program, of `run` and of `abort` equal their goldens: the
/// commands' words, each flag with its comment and the required flags. A difference prints
/// the golden's path and the text it should hold as one JSON string, so the text can be
/// copied from a test log exactly.
#[test]
fn help_text_matches_goldens() {
    let differ: Vec<String> = COMMANDS
        .iter()
        .filter_map(|(file, words)| {
            let path = Path::new(GOLDENS).join(file);
            let want = std::fs::read_to_string(&path).unwrap_or_default();
            let got = help(words);
            (got != want).then(|| format!("{}: {:?}", path.display(), got))
        })
        .collect();
    assert!(differ.is_empty(), "{}", differ.join("\n"));
}

/// Asserts that each golden holds the words `--help` is for: it names the program and the
/// usage line, so an empty or swapped file is not a pass.
#[test]
fn each_golden_names_its_command() {
    for (file, words) in COMMANDS {
        let text = std::fs::read_to_string(Path::new(GOLDENS).join(file)).unwrap();
        let usage = format!("Usage: js-watch {}", words.join(" "));
        assert!(text.contains(usage.trim_end()), "{file}: {text}");
    }
}
