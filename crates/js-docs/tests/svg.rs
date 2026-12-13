//! `js-docs-svg`: what it accepts and refuses in a diagram, its run over files, and the binary.

use js_docs::{SvgError, check, svg_run};
use std::path::PathBuf;
use std::process::Command;

/// A diagram that passes: the form of the files of docs/design/diagrams/.
const GOOD: &str = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 10 10\" role=\"img\" aria-label=\"Two boxes.\">\n\
<title>two boxes</title>\n<style>.box{fill:#FFFFFF}</style>\n<rect class=\"box\" width=\"4\" height=\"4\"/>\n</svg>\n";

/// A scratch directory of this test binary's own, named for the test, made empty.
fn scratch(name: &str) -> PathBuf {
    let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR"))
        .join("svg")
        .join(name);
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).expect("make the scratch directory");
    dir
}

/// Writes `text` to `name` in `dir`, and gives its path as a string.
fn put(dir: &std::path::Path, name: &str, text: &str) -> String {
    let path = dir.join(name);
    std::fs::write(&path, text).expect("write the file");
    path.to_str().expect("a UTF-8 path").to_owned()
}

/// The run of `files`: its status and what it wrote.
fn run(files: &[String]) -> (u8, String) {
    let mut err = Vec::new();
    let status = svg_run(files, &mut err);
    (status, String::from_utf8(err).expect("UTF-8"))
}

#[test]
fn a_whole_named_diagram_passes() {
    assert_eq!(check(GOOD), Ok(()));
    assert_eq!(check(&format!("\n  {GOOD}  \n")), Ok(()));
}

#[test]
fn a_file_that_is_not_one_svg_document_fails() {
    assert_eq!(
        check("<?xml version=\"1.0\"?>\n<svg></svg>"),
        Err(SvgError::NoRoot)
    );
    assert_eq!(check("<html><svg></svg></html>"), Err(SvgError::NoRoot));
    assert_eq!(check(&GOOD.replace("</svg>\n", "")), Err(SvgError::NoEnd));
}

#[test]
fn a_root_without_the_namespace_role_or_label_fails() {
    let no_namespace = GOOD.replace(" xmlns=\"http://www.w3.org/2000/svg\"", "");
    assert_eq!(
        check(&no_namespace),
        Err(SvgError::RootAttribute(
            "`xmlns=\"http://www.w3.org/2000/svg\"`"
        ))
    );
    let no_role = GOOD.replace(" role=\"img\"", "");
    assert_eq!(
        check(&no_role),
        Err(SvgError::RootAttribute("`role=\"img\"`"))
    );
    let no_label = GOOD.replace(" aria-label=\"Two boxes.\"", "");
    assert_eq!(
        check(&no_label),
        Err(SvgError::RootAttribute("`aria-label` with text"))
    );
    let blank_label = GOOD.replace("aria-label=\"Two boxes.\"", "aria-label=\" \"");
    assert_eq!(
        check(&blank_label),
        Err(SvgError::RootAttribute("`aria-label` with text"))
    );
}

#[test]
fn an_attribute_on_a_child_element_does_not_name_the_root() {
    let moved = GOOD
        .replace(" role=\"img\"", "")
        .replace("<rect ", "<rect role=\"img\" ");
    assert_eq!(
        check(&moved),
        Err(SvgError::RootAttribute("`role=\"img\"`"))
    );
}

#[test]
fn a_diagram_without_a_title_with_text_fails() {
    assert_eq!(
        check(&GOOD.replace("<title>two boxes</title>\n", "")),
        Err(SvgError::NoTitle)
    );
    assert_eq!(
        check(&GOOD.replace("two boxes", "  ")),
        Err(SvgError::NoTitle)
    );
    assert_eq!(check(&GOOD.replace("</title>", "")), Err(SvgError::NoTitle));
}

#[test]
fn a_script_foreign_html_or_another_origin_fails() {
    for (markup, insert) in [
        ("<script", "<script>alert(1)</script>"),
        ("<foreignObject", "<foreignObject><p>x</p></foreignObject>"),
        ("href=\"http", "<a href=\"https://example.com/\">x</a>"),
    ] {
        let bad = GOOD.replace("<rect ", &format!("{insert}<rect "));
        assert_eq!(check(&bad), Err(SvgError::Forbidden(markup)), "{insert}");
    }
}

#[test]
fn the_errors_say_what_is_wrong() {
    assert_eq!(
        SvgError::NoRoot.to_string(),
        "it does not start with `<svg `"
    );
    assert_eq!(SvgError::NoEnd.to_string(), "it does not end with `</svg>`");
    assert_eq!(
        SvgError::RootAttribute("`role=\"img\"`").to_string(),
        "its root element has no `role=\"img\"`"
    );
    assert_eq!(
        SvgError::NoTitle.to_string(),
        "it holds no `<title>` with text"
    );
    assert_eq!(
        SvgError::Forbidden("<script").to_string(),
        "it holds `<script`"
    );
}

#[test]
fn a_run_passes_when_every_file_passes() {
    let dir = scratch("pass");
    let files = [put(&dir, "a.svg", GOOD), put(&dir, "b.svg", GOOD)];
    assert_eq!(run(&files), (0, String::new()));
}

#[test]
fn a_run_names_every_file_that_fails_and_exits_1() {
    let dir = scratch("fail");
    let bad = put(&dir, "bad.svg", "<svg role=\"img\"></svg>");
    let good = put(&dir, "good.svg", GOOD);
    let untitled = put(
        &dir,
        "untitled.svg",
        &GOOD.replace("<title>two boxes</title>\n", ""),
    );
    let (status, err) = run(&[bad.clone(), good, untitled.clone()]);
    assert_eq!(status, 1);
    assert_eq!(
        err,
        format!(
            "{bad}: its root element has no `xmlns=\"http://www.w3.org/2000/svg\"`\n{untitled}: it holds no `<title>` with text\n"
        )
    );
}

#[test]
fn a_run_with_no_file_or_a_file_it_cannot_read_exits_2() {
    assert_eq!(run(&[]), (2, "usage: js-docs-svg FILE...\n".to_owned()));
    let dir = scratch("missing");
    let missing = dir
        .join("missing.svg")
        .to_str()
        .expect("a UTF-8 path")
        .to_owned();
    let (status, err) = run(std::slice::from_ref(&missing));
    assert_eq!(status, 2);
    assert!(
        err.starts_with(&format!("{missing}: cannot read it: ")),
        "{err}"
    );
}

#[test]
fn the_binary_forwards_its_arguments_and_status() {
    let dir = scratch("binary");
    let good = put(&dir, "good.svg", GOOD);
    let bad = put(&dir, "bad.svg", "<svg role=\"img\"></svg>");
    let exe = env!("CARGO_BIN_EXE_js-docs-svg");
    let passed = Command::new(exe)
        .arg(&good)
        .output()
        .expect("run js-docs-svg");
    assert_eq!(passed.status.code(), Some(0));
    assert_eq!(passed.stderr, b"");
    let failed = Command::new(exe)
        .arg(&bad)
        .output()
        .expect("run js-docs-svg");
    assert_eq!(failed.status.code(), Some(1));
    assert_eq!(
        String::from_utf8(failed.stderr).expect("UTF-8"),
        format!("{bad}: its root element has no `xmlns=\"http://www.w3.org/2000/svg\"`\n")
    );
}
