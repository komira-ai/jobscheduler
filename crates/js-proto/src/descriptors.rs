//! The command `js-proto-descriptors`: writes [`crate::FILE_DESCRIPTOR_SET`], the encoded
//! descriptor set of package `jobscheduler.v1` with the files it imports, their comments
//! (source info) and their options, the custom ones among them, to the one file its command
//! line names.
//!
//! The bytes are the build script's, written as they are: the same build writes the same
//! file on every run. The command reads no environment variable and no other file, so it
//! runs with an empty environment, as the Buck2 target `proto_descriptors` of this package
//! runs it to capture `descriptors.binpb`.

use std::ffi::OsString;
use std::path::PathBuf;
use std::process::ExitCode;

/// The command line the command takes, printed when it is given another.
pub const USAGE: &str = "usage: js-proto-descriptors <out.binpb>";

/// Why the command wrote no descriptor set.
#[derive(Debug, thiserror::Error)]
pub enum DumpError {
    /// The command line named no file, or more than one.
    #[error("{}", USAGE)]
    Usage,
    /// The file could not be written.
    #[error("cannot write {}: {source}", path.display())]
    Write {
        /// The file the command line named.
        path: PathBuf,
        /// What writing it answered.
        #[source]
        source: std::io::Error,
    },
}

/// Writes [`crate::FILE_DESCRIPTOR_SET`] to the one path of `args` (the command line without
/// the program's name), replacing the file if it exists, and answers that path.
///
/// # Errors
///
/// [`DumpError::Usage`] when `args` holds no path or more than one, and [`DumpError::Write`]
/// when the file cannot be written; in both cases no file is written.
pub fn run(args: impl IntoIterator<Item = OsString>) -> Result<PathBuf, DumpError> {
    let mut args = args.into_iter();
    let (Some(path), None) = (args.next(), args.next()) else {
        return Err(DumpError::Usage);
    };
    let path = PathBuf::from(path);
    std::fs::write(&path, crate::FILE_DESCRIPTOR_SET).map_err(|source| DumpError::Write {
        path: path.clone(),
        source,
    })?;
    Ok(path)
}

/// Runs the command line: nothing on success, a failure to standard error with exit status 1.
#[must_use]
pub fn main() -> ExitCode {
    match run(std::env::args_os().skip(1)) {
        Ok(_) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("js-proto-descriptors: {error}");
            ExitCode::FAILURE
        }
    }
}
