//! `cargo xtask gen-gateway-page`: the generated blocks of the gateway's page are current on
//! this tree, and the verb's check, write and refusals, each on a copy of the page under a
//! scratch root.

use std::path::Path;
use std::process::Command as Process;

use js_testkit::dir::TestDir;
use xtask::gateway_page::{Args, DOC_FILE, run};

/// The repository root.
const ROOT: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../..");

/// A scratch directory under the target directory, removed when the test ends.
fn scratch(name: &str) -> TestDir {
    TestDir::under(
        Path::new(env!("CARGO_TARGET_TMPDIR")).join("gateway-page"),
        name,
    )
}

/// A root under `dir` holding the repository's page with `change` applied to its text.
fn copied(dir: &TestDir, change: impl Fn(String) -> String) {
    let text = std::fs::read_to_string(Path::new(ROOT).join(DOC_FILE)).expect("the page");
    let copy = dir.path().join(DOC_FILE);
    std::fs::create_dir_all(copy.parent().expect("a parent")).expect("the docs directory");
    std::fs::write(copy, change(text)).expect("the copy");
}

/// Runs the xtask program with `args`: its exit status, stdout and stderr.
fn xtask(args: &[&str]) -> (Option<i32>, String, String) {
    let out = Process::new(env!("CARGO_BIN_EXE_xtask"))
        .args(args)
        .output()
        .expect("xtask runs");
    (
        out.status.code(),
        String::from_utf8_lossy(&out.stdout).into_owned(),
        String::from_utf8_lossy(&out.stderr).into_owned(),
    )
}

/// What the verb says, in this process, for the root `root` with `--check` or without.
fn said(root: &Path, check: bool) -> Result<String, String> {
    run(&Args {
        root: root.to_path_buf(),
        check,
    })
    .map_err(|error| error.to_string())
}

/// Asserts that the route table and the served paragraph of the repository's page are what
/// the verb renders from the gateway's routes and the server's served calls. It fails when a
/// route or a served call changes and the page was not rendered again.
#[test]
fn gateway_page_is_current() {
    assert_eq!(
        said(Path::new(ROOT), true),
        Ok(format!("{DOC_FILE} is current"))
    );
}

/// Asserts that `--check` against a copy of the page whose route table has one row edited by
/// hand exits 1 naming the page and writes nothing, that the verb without `--check` writes
/// the table again and says so, and that `--check` then passes.
#[test]
fn check_names_a_page_whose_route_table_was_edited() {
    let dir = scratch("edited");
    copied(&dir, |text| {
        text.replace(
            "| `GET /v1/pools` | `ListPools` | 200 |",
            "| `GET /v1/pools` | `ListPools` | 201 |",
        )
    });
    let root = dir.path().to_str().expect("a UTF-8 path");
    let page = dir.path().join(DOC_FILE);
    let edited = std::fs::read_to_string(&page).expect("the copy");
    let (code, out, err) = xtask(&["gen-gateway-page", "--check", "--root", root]);
    assert_eq!(
        (code, out.as_str(), err.as_str()),
        (
            Some(1),
            "",
            "xtask: docs/http-gateway.md is not what `cargo xtask gen-gateway-page --root .` renders from the gateway's routes and the served calls\n"
        )
    );
    assert_eq!(std::fs::read_to_string(&page).ok(), Some(edited));
    let (code, out, err) = xtask(&["gen-gateway-page", "--root", root]);
    assert_eq!(
        (code, out.as_str(), err.as_str()),
        (
            Some(0),
            "wrote the generated blocks of docs/http-gateway.md\n",
            ""
        )
    );
    let (code, out, err) = xtask(&["gen-gateway-page", "--check", "--root", root]);
    assert_eq!(
        (code, out.as_str(), err.as_str()),
        (Some(0), "docs/http-gateway.md is current\n", "")
    );
}

/// Asserts that a stale served paragraph is rewritten in this process and the rest of the
/// page kept: after the write the page equals the repository's page, and `--check` passes.
#[test]
fn the_verb_writes_the_served_paragraph_again() {
    let dir = scratch("served");
    let want = std::fs::read_to_string(Path::new(ROOT).join(DOC_FILE)).expect("the page");
    let served = "The server serves every call of the service (`js_lease_server::SERVED_CALLS`).\n";
    assert!(want.contains(served), "the page's served paragraph");
    copied(&dir, |text| text.replace(served, "Stale.\n"));
    assert_eq!(
        said(dir.path(), false),
        Ok(format!("wrote the generated blocks of {DOC_FILE}"))
    );
    assert_eq!(
        std::fs::read_to_string(dir.path().join(DOC_FILE)).ok(),
        Some(want)
    );
    assert_eq!(said(dir.path(), true), Ok(format!("{DOC_FILE} is current")));
}

/// Asserts the verb's refusals by their text: a root without the page names the page it
/// cannot read, and a page without markers names the page and the missing marker, with
/// `--check` and without, and is left as it was.
#[test]
fn the_verb_names_a_page_it_cannot_render() {
    let dir = scratch("unrendered");
    let page = dir.path().join(DOC_FILE);
    for check in [false, true] {
        let refused = said(dir.path(), check).err().unwrap_or_default();
        assert!(
            refused.starts_with(&format!("{}: ", page.display())),
            "{refused}"
        );
    }
    copied(&dir, |_| "no markers\n".to_owned());
    for check in [false, true] {
        assert_eq!(
            said(dir.path(), check),
            Err(format!(
                "{}: has no line <!-- gen-gateway-page routes begin -->",
                page.display()
            ))
        );
    }
    assert_eq!(
        std::fs::read_to_string(&page).ok().as_deref(),
        Some("no markers\n")
    );
}
