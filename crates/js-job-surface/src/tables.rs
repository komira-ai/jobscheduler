//! The command `js-job-surface-mojo`: renders [`crate::MOJO_CALLS_FILE`] and
//! [`crate::MOJO_COMMANDS_FILE`], the Mojo tables of the package `js_job_surface`, from the
//! encoded descriptor set in the file its first argument names, into the directory its second
//! names, made when it is missing.
//!
//! The Buck2 target `mojo_tables` of this package (tables.bzl) runs it as a build action over
//! the descriptor set js-proto's target `proto_descriptors` writes, the set the Rust builds
//! read, and the Mojo package `src/js_job_surface` is compiled from what it writes: the tables
//! are build outputs, rendered by every build that needs them, and nothing of them is in the
//! source tree. The command reads no environment variable and no other file, so the action
//! runs with an empty environment.

use std::ffi::OsString;
use std::path::PathBuf;
use std::process::ExitCode;

use crate::{GenError, MOJO_CALLS_FILE, MOJO_COMMANDS_FILE, failed, generate};

/// The command line the command takes, printed when it is given another.
pub const USAGE: &str = "usage: js-job-surface-mojo <descriptors.binpb> <out-dir>";

/// Why the command wrote no tables.
#[derive(Debug, thiserror::Error)]
pub enum TablesError {
    /// The command line did not name exactly a descriptor set and a directory.
    #[error("{}", USAGE)]
    Usage,
    /// The descriptor set file could not be read.
    #[error("cannot read {}: {source}", path.display())]
    Read {
        /// The file the command line named.
        path: PathBuf,
        /// What reading it answered.
        #[source]
        source: std::io::Error,
    },
    /// The set does not render, or the directory or a table could not be written.
    #[error(transparent)]
    Gen(#[from] GenError),
}

/// Renders the two tables from the descriptor set in the first path of `args` (the command
/// line without the program's name) and writes them into the directory of the second, making
/// it when it is missing and replacing a table already there. Answers the paths written, the
/// calls first.
///
/// # Errors
///
/// [`TablesError::Usage`] when `args` holds other than two paths, [`TablesError::Read`] when
/// the set cannot be read, and [`TablesError::Gen`] with the errors of [`generate`] or a
/// [`GenError::Write`] for the directory or a table; nothing is written but for the last.
pub fn run(args: impl IntoIterator<Item = OsString>) -> Result<Vec<PathBuf>, TablesError> {
    let mut args = args.into_iter();
    let (Some(descriptor), Some(out), None) = (args.next(), args.next(), args.next()) else {
        return Err(TablesError::Usage);
    };
    let descriptor = PathBuf::from(descriptor);
    let out = PathBuf::from(out);
    let bytes = std::fs::read(&descriptor).map_err(|source| TablesError::Read {
        path: descriptor,
        source,
    })?;
    let generated = generate(&bytes)?;
    std::fs::create_dir_all(&out).map_err(failed(&out))?;
    let mut written = Vec::with_capacity(2);
    for (name, text) in [
        (MOJO_CALLS_FILE, generated.mojo_calls.as_str()),
        (MOJO_COMMANDS_FILE, generated.mojo_commands.as_str()),
    ] {
        let path = out.join(name);
        std::fs::write(&path, text).map_err(failed(&path))?;
        written.push(path);
    }
    Ok(written)
}

/// Runs the command line: nothing on success, a failure to standard error with exit status 1.
#[must_use]
pub fn main() -> ExitCode {
    match run(std::env::args_os().skip(1)) {
        Ok(_) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("js-job-surface-mojo: {error}");
            ExitCode::FAILURE
        }
    }
}
