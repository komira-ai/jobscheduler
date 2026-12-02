//! `check-report [--root <dir>]`: the check that holds the technical report ([`REPORT`]) to
//! the tree ([`check`]). The report is hand-written; the verb reads it and the files it
//! quotes and writes nothing. The test `cargo test -p xtask --test report` runs the check on
//! this tree.

use std::path::{Path, PathBuf};

mod check;

pub use check::{Stale, check};

/// The report, from the repository root.
pub const REPORT: &str = "docs/report/jobscheduler.html";

/// Why the report could not be checked.
#[derive(Debug, thiserror::Error)]
pub enum ReportError {
    /// A file could not be read.
    #[error("{}: {source}", path.display())]
    File {
        /// The file.
        path: PathBuf,
        /// Why.
        source: std::io::Error,
    },
    /// The report does not hold to the tree.
    #[error("{REPORT} does not hold to the tree: {}", .0.iter().map(ToString::to_string).collect::<Vec<_>>().join("; "))]
    Stale(Vec<Stale>),
}

/// The flags of `check-report`.
#[derive(Debug, clap::Args)]
pub struct Args {
    /// The repository root.
    #[arg(long, default_value = ".")]
    pub root: PathBuf,
}

/// Runs the verb: the line to print when the report holds to the tree.
///
/// # Errors
///
/// [`ReportError::File`] for a file that cannot be read and [`ReportError::Stale`] for each
/// place the report does not hold to the tree.
pub fn run(args: &Args) -> Result<String, ReportError> {
    let stale = check(&args.root)?;
    match stale.is_empty() {
        true => Ok(format!("{REPORT} holds to the tree")),
        false => Err(ReportError::Stale(stale)),
    }
}

/// Reads `file` under `root`.
fn read(root: &Path, file: &str) -> Result<String, ReportError> {
    let path = root.join(file);
    std::fs::read_to_string(&path).map_err(file_error(&path))
}

/// The error of `path` from the error of reading it.
fn file_error(path: &Path) -> impl FnOnce(std::io::Error) -> ReportError + '_ {
    move |source| ReportError::File {
        path: path.to_path_buf(),
        source,
    }
}
