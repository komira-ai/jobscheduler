//! `gen-job-surface --out <dir> [--descriptor <path>]`: writes the job commands of `js`, the
//! methods of `js_client::jobs::JobClient`, the same calls and commands as Mojo tables and the
//! page that says how they are generated (crate js-job-surface: `client.rs`, `cli.rs`,
//! `calls.mojo`, `commands.mojo` and `job-surface.md`) into `<dir>`, to read them. The builds
//! of js-client and js-cli write the same files into their own output directories and compile
//! the Rust ones from there, and the Buck2 target `//crates/js-job-surface:mojo_tables` writes
//! the Mojo tables the package `src/js_job_surface` is compiled from; nothing here or there
//! writes into the source tree, and js-job-surface refuses an `<dir>` inside it ([`ROOT`], but
//! for its `target` and `buck-out`).
//!
//! Without `--descriptor` the verb reads the set js-proto builds
//! ([`js_proto::FILE_DESCRIPTOR_SET`]), the one the builds read.

use std::path::{Path, PathBuf};

/// The repository root this program was built from: the source tree the verb writes nothing
/// into.
pub const ROOT: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../..");

/// Why the files could not be written.
#[derive(Debug, thiserror::Error)]
pub enum Error {
    /// The descriptor set file could not be read.
    #[error("cannot read {}: {source}", path.display())]
    Read {
        /// The file.
        path: PathBuf,
        /// Why.
        source: std::io::Error,
    },
    /// The surface could not be rendered, `--out` is inside the source tree, or a file could
    /// not be written.
    #[error(transparent)]
    Gen(#[from] js_job_surface::GenError),
}

/// The flags of `gen-job-surface`.
#[derive(Debug, clap::Args)]
pub struct Args {
    /// The encoded `FileDescriptorSet` to read (default: the set js-proto builds from its
    /// `.proto` files).
    #[arg(long)]
    pub descriptor: Option<PathBuf>,
    /// The directory the files are written into, made when it is missing: outside the source
    /// tree, or below its `target` or `buck-out`.
    #[arg(long)]
    pub out: PathBuf,
}

/// Runs the verb: the line to print when it passed, naming the files written.
///
/// # Errors
///
/// [`Error::Read`] for a `--descriptor` that cannot be read, and the errors of
/// [`js_job_surface::write`]: a set that does not render, an `--out` inside the source tree,
/// a directory or file that cannot be written.
pub fn run(args: &Args) -> Result<String, Error> {
    let descriptor = match &args.descriptor {
        Some(path) => std::fs::read(path).map_err(|source| Error::Read {
            path: path.clone(),
            source,
        })?,
        None => js_proto::FILE_DESCRIPTOR_SET.to_vec(),
    };
    let written = js_job_surface::write(&descriptor, &args.out, Path::new(ROOT))?;
    let names: Vec<String> = written
        .iter()
        .map(|path| path.display().to_string())
        .collect();
    Ok(format!("wrote {}", names.join(", ")))
}
