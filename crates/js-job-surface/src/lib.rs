//! The job commands of `js` and the methods of `js_client::jobs::JobClient`, generated from
//! the job service's descriptor set, so that a call added to the definition appears in both
//! with no hand-written code (design section 3.6), and the page that says how ([`PAGE`]).
//!
//! [`generate`] reads the descriptor set into a typed surface (per call its name, its request
//! with every field and the field's comment, its response, whether the response streams,
//! the idempotency level) and renders four files from it and from nothing else:
//!
//! - [`CLIENT_FILE`]: one method of `JobClient` per call, taking and returning the
//!   messages of `js-proto`, and the reader of a streamed answer when a call streams.
//! - [`CLI_FILE`]: `SURFACE`, the table of commands (the words of each command, one flag per
//!   request field, the call), and `dispatch`, which sends a request through the client.
//!   The interpreter in `js-cli` builds the commands from the table and names no call.
//! - [`MOJO_CALLS_FILE`] and [`MOJO_COMMANDS_FILE`]: the same calls and the same command table
//!   as Mojo values of the package `js_job_surface` (design D12: the generator stays Rust and
//!   writes Mojo). Unlike the Rust files these are committed, in [`MOJO_DIR`], where the Mojo
//!   build reads them; this crate's test `mojo_tables_are_fresh` holds them to what [`generate`]
//!   renders now.
//!
//! [`write`] writes the four, and the page as [`PAGE_FILE`], into a build's output directory.
//! The build scripts of js-client and js-cli call it with their `OUT_DIR` and the
//! repository root, and include the file each needs from there, so neither file is in the
//! source tree: every build renders them from the definition it compiles.
//! `cargo xtask gen-job-surface --out <dir>` writes the same five files into a directory of
//! the caller's, to read them. [`write`] refuses an output directory inside the source tree
//! (the repository root or a directory below it, but for those below one of [`OUTPUT_DIRS`]).
//!
//! How a call becomes a command and a field a flag is in the module docs of `cli` (private)
//! and, for users, in the crate docs of js-cli.

use std::path::{Component, Path, PathBuf};

use prost::Message as _;
use prost_types::FileDescriptorSet;

mod cli;
mod client;
mod mojo;
mod surface;
mod words;

#[cfg(test)]
mod tests;

/// The generated client methods, in the output directory: js-client includes it in its
/// `jobs` module.
pub const CLIENT_FILE: &str = "client.rs";

/// The generated command table and dispatcher, in the output directory: js-cli includes it
/// in its `jobs` module.
pub const CLI_FILE: &str = "cli.rs";

/// The page, in the output directory.
pub const PAGE_FILE: &str = "job-surface.md";

/// The calls of the job service as a Mojo table (`calls()`), in the output directory and,
/// committed, in [`MOJO_DIR`].
pub const MOJO_CALLS_FILE: &str = "calls.mojo";

/// The command table of `js` as a Mojo table (`commands()`), in the output directory and,
/// committed, in [`MOJO_DIR`].
pub const MOJO_COMMANDS_FILE: &str = "commands.mojo";

/// The directory, from the repository root, of the committed [`MOJO_CALLS_FILE`] and
/// [`MOJO_COMMANDS_FILE`]: the sources of the Mojo package `js_job_surface`.
pub const MOJO_DIR: &str = "src/js_job_surface/js_job_surface";

/// The page that says how the job commands and the client are generated, how a call is
/// added, and the rules by which a call becomes a command.
pub const PAGE: &str = include_str!("page.md");

/// The directories at the top of the repository that hold build outputs (cargo's and
/// Buck2's), the only places below the repository root [`write`] writes into.
pub const OUTPUT_DIRS: [&str; 2] = ["target", "buck-out"];

/// Why the surface could not be generated or written.
#[derive(Debug, thiserror::Error)]
pub enum GenError {
    /// The bytes are not an encoded `FileDescriptorSet`.
    #[error("the descriptor set does not decode: {0}")]
    Decode(#[from] prost::DecodeError),
    /// The set does not hold exactly one service with calls.
    #[error("the descriptor set must hold one service with calls, not {0}")]
    Services(usize),
    /// A type name names no message or enum of the set.
    #[error("the descriptor set has no type {0}")]
    Unresolved(String),
    /// An entry of `surface::RETRY_KEYS` names a call or a field the definition does not
    /// have.
    #[error("{rpc} {why}, which the generator's retry-key entry names")]
    RetryKey {
        /// The call, with its service.
        rpc: String,
        /// What is missing.
        why: String,
    },
    /// A call's request or response is a message of another package, which the client
    /// cannot name: js-proto exposes the messages of the service's own package.
    #[error("{rpc}: {message} is not in the service's package")]
    Foreign {
        /// The call.
        rpc: String,
        /// The message's full name.
        message: String,
    },
    /// A call streams its requests, which a command line cannot send.
    #[error("{0} streams its requests; a generated command sends one request")]
    ClientStreaming(String),
    /// A call's command has no words of its own, or lands where another command is.
    #[error("{rpc}: {why}")]
    Path {
        /// The call.
        rpc: String,
        /// What is wrong with its command.
        why: String,
    },
    /// A call's request has a field whose flag is taken.
    #[error("{rpc}: the flag --{flag} {why}")]
    Flag {
        /// The call.
        rpc: String,
        /// The flag, without its dashes.
        flag: String,
        /// Who has it.
        why: String,
    },
    /// The output directory or a file in it could not be written.
    #[error("cannot write {}: {source}", path.display())]
    Write {
        /// The directory or the file.
        path: PathBuf,
        /// Why.
        source: std::io::Error,
    },
    /// The output directory is inside the source tree, where no generated file goes.
    #[error(
        "{} is inside the source tree {}: generated files go to a build's output directory",
        out.display(),
        root.display()
    )]
    SourceTree {
        /// The output directory.
        out: PathBuf,
        /// The repository root.
        root: PathBuf,
    },
}

/// The generated files.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Generated {
    /// The text of [`CLIENT_FILE`].
    pub client: String,
    /// The text of [`CLI_FILE`].
    pub cli: String,
    /// The text of [`MOJO_CALLS_FILE`].
    pub mojo_calls: String,
    /// The text of [`MOJO_COMMANDS_FILE`].
    pub mojo_commands: String,
}

/// Renders the four files from the encoded `FileDescriptorSet` `descriptor`.
///
/// # Errors
///
/// [`GenError::Decode`] for bytes that are not a descriptor set; the errors of reading the
/// surface (no single service with calls, an unresolved type, a request that streams, a message of
/// another package, a retry-key entry that no longer matches); and those of the command
/// table (a command without words, on a taken word or where another is; a reserved or
/// doubled flag).
pub fn generate(descriptor: &[u8]) -> Result<Generated, GenError> {
    let set = FileDescriptorSet::decode(descriptor)?;
    let surface = surface::read(&set)?;
    let table = cli::table(&surface)?;
    Ok(Generated {
        client: client::render(&surface),
        cli: cli::render(&surface, &table),
        mojo_calls: mojo::calls(&surface),
        mojo_commands: mojo::commands(&surface, &table),
    })
}

/// Writes [`CLIENT_FILE`], [`CLI_FILE`], [`MOJO_CALLS_FILE`] and [`MOJO_COMMANDS_FILE`], rendered
/// from `descriptor`, and [`PAGE_FILE`] into the directory `out`, making it when it is missing;
/// `root` is the repository root. Returns the paths written, in that order.
///
/// # Errors
///
/// [`GenError::SourceTree`] for an `out` inside the source tree under `root` (see
/// [`OUTPUT_DIRS`]), the errors of [`generate`] (nothing is written then), and
/// [`GenError::Write`] for the directory or a file that cannot be written.
pub fn write(descriptor: &[u8], out: &Path, root: &Path) -> Result<Vec<PathBuf>, GenError> {
    if inside_source_tree(out, root) {
        return Err(GenError::SourceTree {
            out: out.to_path_buf(),
            root: root.to_path_buf(),
        });
    }
    let generated = generate(descriptor)?;
    std::fs::create_dir_all(out).map_err(failed(out))?;
    let files = [
        (CLIENT_FILE, generated.client.as_str()),
        (CLI_FILE, generated.cli.as_str()),
        (MOJO_CALLS_FILE, generated.mojo_calls.as_str()),
        (MOJO_COMMANDS_FILE, generated.mojo_commands.as_str()),
        (PAGE_FILE, PAGE),
    ];
    let mut written = Vec::with_capacity(files.len());
    for (name, text) in files {
        let path = out.join(name);
        std::fs::write(&path, text).map_err(failed(&path))?;
        written.push(path);
    }
    Ok(written)
}

/// The error of a directory or file `path` that could not be written.
fn failed(path: &Path) -> impl FnOnce(std::io::Error) -> GenError + '_ {
    move |source| GenError::Write {
        path: path.to_path_buf(),
        source,
    }
}

/// Whether `out` is inside the source tree under `root`: `root` itself or a directory below
/// it, unless the first part below `root` is one of [`OUTPUT_DIRS`]. Both are made absolute
/// from the working directory and read without their `.` and `..` parts, by their text (a
/// link is not followed).
fn inside_source_tree(out: &Path, root: &Path) -> bool {
    match lexical(out).strip_prefix(lexical(root)) {
        Ok(below) => !below
            .components()
            .next()
            .is_some_and(|first| OUTPUT_DIRS.iter().any(|dir| first.as_os_str() == *dir)),
        Err(_) => false,
    }
}

/// `path` made absolute from the working directory, each `..` taking away the part before it
/// (the parts of an absolute path hold no `.`).
fn lexical(path: &Path) -> PathBuf {
    let absolute = std::path::absolute(Path::new(".").join(path)).unwrap_or_default();
    let mut clean = PathBuf::new();
    for part in absolute.components() {
        match part {
            Component::ParentDir => {
                clean.pop();
            }
            other => clean.push(other),
        }
    }
    clean
}
