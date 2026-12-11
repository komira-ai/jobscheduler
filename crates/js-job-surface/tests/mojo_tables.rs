//! The Mojo tables committed in `src/js_job_surface/js_job_surface/` ([`MOJO_DIR`]): each equals
//! what the generator renders now from the descriptor set js-proto builds, byte for byte, so a
//! change to the `.proto` files or to the generator that is not followed by a regeneration is a
//! red build.

use std::path::Path;

use js_job_surface::{MOJO_CALLS_FILE, MOJO_COMMANDS_FILE, MOJO_DIR, generate};
use js_testkit::dir::TestDir;

/// The repository root.
const ROOT: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../..");

/// The names of the committed files that differ from `rendered` (file name and text) in the
/// directory `dir`, each with the text it should hold, quoted; a missing file differs.
fn stale(dir: &Path, rendered: &[(&str, &str)]) -> Vec<String> {
    rendered
        .iter()
        .filter(|(name, text)| {
            std::fs::read_to_string(dir.join(name)).ok().as_deref() != Some(text)
        })
        .map(|(name, text)| format!("{name}: {text:?}"))
        .collect()
}

/// Asserts that `calls.mojo` and `commands.mojo` in `src/js_job_surface/js_job_surface/` are the
/// generator's rendering of the job service. On a difference it names each stale file with the
/// text it should hold. It catches a call, a field or a comment of the `.proto` files, or a
/// change to the Mojo renderer, that reaches the Rust build (which renders its files on every
/// build) and not the Mojo one (which compiles the committed files).
#[test]
fn mojo_tables_are_fresh() {
    let generated = generate(js_proto::FILE_DESCRIPTOR_SET).expect("the job service renders");
    let rendered = [
        (MOJO_CALLS_FILE, generated.mojo_calls.as_str()),
        (MOJO_COMMANDS_FILE, generated.mojo_commands.as_str()),
    ];
    let dir = Path::new(ROOT).join(MOJO_DIR);
    let stale = stale(&dir, &rendered);
    assert!(
        stale.is_empty(),
        "stale in {MOJO_DIR}: regenerate with `cargo xtask gen-job-surface --out target/job-surface` and copy {MOJO_CALLS_FILE} and {MOJO_COMMANDS_FILE} from there:\n{}",
        stale.join("\n")
    );
}

/// Asserts what the check names on a directory made here: nothing when both files are what
/// renders, a file whose text differs by one byte, and a missing file, each with the text it
/// should hold.
#[test]
fn the_check_names_a_stale_or_missing_table() {
    let scratch = TestDir::under(
        Path::new(env!("CARGO_TARGET_TMPDIR")).join("mojo-tables"),
        "stale",
    );
    let dir = scratch.path();
    let rendered = [("a.mojo", "x = 1\n"), ("b.mojo", "y = 2\n")];
    std::fs::write(dir.join("a.mojo"), "x = 1\n").expect("a.mojo");
    assert_eq!(stale(dir, &rendered), ["b.mojo: \"y = 2\\n\""]);
    std::fs::write(dir.join("a.mojo"), "x = 2\n").expect("a.mojo");
    std::fs::write(dir.join("b.mojo"), "y = 2\n").expect("b.mojo");
    assert_eq!(stale(dir, &rendered), ["a.mojo: \"x = 1\\n\""]);
    std::fs::write(dir.join("a.mojo"), "x = 1\n").expect("a.mojo");
    assert_eq!(stale(dir, &rendered), Vec::<String>::new());
}
