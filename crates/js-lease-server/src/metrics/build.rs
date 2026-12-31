//! What the running server program is: its version and the commit its source is, written as one
//! series after the server's own work ([`super::work`]), `js_build_info{version="...",commit="..."}
//! 1`, so a scrape says which release of the server answered it.
//!
//! Both are fixed when the program is compiled: the version is the package's, which the release
//! workflow stamps into the workspace before it builds (`cargo xtask release stamp`), and the
//! commit is the one GitHub Actions checked out for that build (its `GITHUB_SHA`, read by the
//! compiler); a program built anywhere else names the commit `unknown`. Nothing is read at run
//! time.

use std::fmt::Write;

use super::render::{family, label};

/// The name of the series.
const NAME: &str = "js_build_info";

/// What a server program is: its version and the commit its source is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Build {
    /// The program's version.
    pub(crate) version: &'static str,
    /// The commit the program was built from, `unknown` when its build did not say.
    pub(crate) commit: &'static str,
}

/// This program, as it was compiled (the module's doc).
pub(crate) const THIS: Build = Build {
    version: env!("CARGO_PKG_VERSION"),
    commit: match option_env!("GITHUB_SHA") {
        Some(commit) => commit,
        None => "unknown",
    },
};

/// Writes the family of `build` to `out`: its `HELP` and `TYPE` lines and its one sample of 1.
pub(crate) fn write(out: &mut String, build: Build) {
    let help = "The server program answering: its version and the commit it was built from (unknown for a build outside the release workflow), as labels of a sample of 1.";
    family(out, NAME, "gauge", help);
    let (version, commit) = (label(build.version), label(build.commit));
    let _ = writeln!(out, "{NAME}{{version=\"{version}\",commit=\"{commit}\"}} 1");
}
