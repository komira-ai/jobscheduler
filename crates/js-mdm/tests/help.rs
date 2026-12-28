//! The help text of the program and of its four verbs, held to golden files under
//! `goldens/help/`. The Mojo package `src/js_mdm` reads the same files in its tests (its
//! `test_data`) and holds its own help to them.

mod common;

use std::path::Path;

use common::{FakeNet, with_env};
use js_host_step::fake::FakeHost;
use js_mdm::run;

/// The directory of the help goldens.
const GOLDENS: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/goldens/help");

/// Each golden file and the words of the command whose `--help` it holds.
const COMMANDS: &[(&str, &[&str])] = &[
    ("js-mdm.txt", &[]),
    ("js-mdm-fetch.txt", &["fetch"]),
    ("js-mdm-install.txt", &["install"]),
    ("js-mdm-tls.txt", &["tls"]),
    ("js-mdm-verify.txt", &["verify"]),
];

/// What `js-mdm <words> --help` prints on stdout; it must exit 0 and print nothing on stderr.
fn help(words: &[&str]) -> String {
    let mut args: Vec<String> = vec!["js-mdm".to_owned()];
    args.extend(words.iter().map(|w| (*w).to_owned()));
    args.push("--help".to_owned());
    let (host, net) = (FakeHost::new(1000), FakeNet::new(Default::default()));
    let (mut out, mut err) = (Vec::new(), Vec::new());
    let code = with_env(&host, &net, |env| run(&args, env, &mut out, &mut err));
    assert_eq!(code, 0, "{words:?}");
    assert!(err.is_empty(), "{words:?}");
    String::from_utf8(out).unwrap()
}

/// Asserts that `--help` of the program and of each verb equals its golden: the verbs' words,
/// each flag with its comment and the required flags. A difference prints the golden's path
/// and the text it should hold, escaped as one string, so the text can be copied from a test
/// log exactly.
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
        let usage = format!("Usage: js-mdm {}", words.join(" "));
        assert!(text.contains(usage.trim_end()), "{file}: {text}");
    }
}
