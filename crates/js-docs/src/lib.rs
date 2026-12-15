//! The build tools of the documentation site (docs/docs.toml), each run by a doc_examples target of the root BUCK whose marker
//! the site's render waits for:
//!
//! - `js-docs-svg FILE...`, below, checks the SVG diagrams the pages show;
//! - `js-docs-api` ([`api`]) holds the API pages to the job service's descriptor set and the allow file of undocumented
//!   elements to what still has no comment;
//! - `js-docs-skill` ([`skill`]) runs the examples of the skill with `js` against a fake job service in memory ([`fake`]).
//!
//! `js-docs-svg FILE...` checks each SVG diagram a page of the site shows (docs/design/diagrams/, the example files of the
//! doc_examples target `diagrams` of the root BUCK). The site copies such a file beside the pages, and a reader's browser shows it
//! as an image, so each file must be one whole SVG document that names itself to a screen reader and reaches nothing outside
//! itself:
//!
//! - it is UTF-8, starts with `<svg ` and ends with `</svg>` (white space around them aside);
//! - its root element declares the SVG namespace, `role="img"` and an `aria-label` that is not empty;
//! - it holds a `<title>` element with text;
//! - it holds no `<script`, no `<foreignObject` and no link to another origin (`href="http`).
//!
//! It prints one line `FILE: what is wrong` for each file that fails, to stderr, and exits 1 when one failed, 0 when every file
//! passed and 2 when it was given no file or a file it cannot read.

use std::io::Write;
use std::process::ExitCode;

pub mod api;
pub mod fake;
pub mod skill;

/// What is wrong with an SVG file.
#[derive(Debug, PartialEq, Eq, thiserror::Error)]
pub enum SvgError {
    /// The file does not start with the root element `<svg `.
    #[error("it does not start with `<svg `")]
    NoRoot,
    /// The file does not end with `</svg>`.
    #[error("it does not end with `</svg>`")]
    NoEnd,
    /// The root element lacks an attribute, or gives it another value.
    #[error("its root element has no {0}")]
    RootAttribute(&'static str),
    /// The file holds no `<title>` with text.
    #[error("it holds no `<title>` with text")]
    NoTitle,
    /// The file holds markup that runs code or reaches another origin.
    #[error("it holds `{0}`")]
    Forbidden(&'static str),
}

/// The markup a diagram may not hold: a script, foreign HTML, and a link to another origin.
const FORBIDDEN: [&str; 3] = ["<script", "<foreignObject", "href=\"http"];

/// Checks the text of one SVG file (see the crate docs).
pub fn check(text: &str) -> Result<(), SvgError> {
    let text = text.trim();
    let root = text.strip_prefix("<svg ").ok_or(SvgError::NoRoot)?;
    if !text.ends_with("</svg>") {
        return Err(SvgError::NoEnd);
    }
    let tag = root.split('>').next().unwrap_or_default();
    for (attribute, what) in [
        (
            "xmlns=\"http://www.w3.org/2000/svg\"",
            "`xmlns=\"http://www.w3.org/2000/svg\"`",
        ),
        ("role=\"img\"", "`role=\"img\"`"),
    ] {
        if !tag.contains(attribute) {
            return Err(SvgError::RootAttribute(what));
        }
    }
    let label = tag
        .split("aria-label=\"")
        .nth(1)
        .and_then(|rest| rest.split('"').next());
    if label.is_none_or(|label| label.trim().is_empty()) {
        return Err(SvgError::RootAttribute("`aria-label` with text"));
    }
    let title = text
        .split("<title>")
        .nth(1)
        .and_then(|rest| rest.split_once("</title>"));
    if title.is_none_or(|(title, _)| title.trim().is_empty()) {
        return Err(SvgError::NoTitle);
    }
    match FORBIDDEN.into_iter().find(|markup| text.contains(markup)) {
        Some(markup) => Err(SvgError::Forbidden(markup)),
        None => Ok(()),
    }
}

/// `js-docs-svg FILE...` with the process's arguments and stderr (see the crate docs).
pub fn svg_main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    ExitCode::from(svg_run(&args, &mut std::io::stderr()))
}

/// The run of `js-docs-svg` on `files`, its lines written to `err`: the exit status.
pub fn svg_run(files: &[String], err: &mut dyn Write) -> u8 {
    if files.is_empty() {
        let _ = writeln!(err, "usage: js-docs-svg FILE...");
        return 2;
    }
    let mut status = 0;
    for file in files {
        match std::fs::read_to_string(file) {
            Err(e) => {
                let _ = writeln!(err, "{file}: cannot read it: {e}");
                return 2;
            }
            Ok(text) => {
                if let Err(e) = check(&text) {
                    let _ = writeln!(err, "{file}: {e}");
                    status = 1;
                }
            }
        }
    }
    status
}
