//! What the release holds a Mojo program to before it ships it.
//!
//! The Rust programs of the release are static. The Mojo `js` is not: komira's bundle ships it
//! as a launcher, the program's library and the vendor runtime libraries in one tarball, laid out
//! under `<program>-<version>/`. This checker reads that tarball and refuses it unless
//!
//! * every entry is a regular file or a directory under the top directory,
//! * `bin/<program>` is executable and `VERSION` has the line `version=<version>`,
//! * every run path entry of every ELF file stays inside the archive, and every library an ELF
//!   file needs is one the archive ships or one of glibc's own ([`SYSTEM`]), and
//! * the unpacked program, run with an empty environment, prints `<program> <version>`.
//!
//! Every defect is named in one run. Only an archive that passes is copied to the output file.

mod archive;
pub mod compare;
pub mod elf;
#[cfg(test)]
mod tests;
#[cfg(test)]
mod testutil;

use archive::Files;
use clap::Parser;
use std::ffi::OsString;
use std::fs;
use std::io;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode, Output, Stdio};

/// The libraries glibc itself provides. The bundle needs them from the host, as komira's does
/// (glibc 2.34 or newer); every other library, the C++ runtime included, ships in the archive.
pub const SYSTEM: [&str; 8] = [
    "ld-linux-x86-64.so.2",
    "libc.so.6",
    "libdl.so.2",
    "libm.so.6",
    "libpthread.so.0",
    "libresolv.so.2",
    "librt.so.1",
    "libutil.so.1",
];

/// The command line.
#[derive(Debug, Parser)]
#[command(name = "js-mojo-release")]
pub struct Args {
    /// The program's archive, a gzip'd tar.
    #[arg(long)]
    pub tarball: PathBuf,
    /// The program's name, as in `bin/<program>` and the archive's top directory.
    #[arg(long)]
    pub program: String,
    /// The release's version, as in the archive's top directory and `<program> --version`.
    #[arg(long)]
    pub version: String,
    /// A directory to unpack the archive into; what is written there is removed again.
    #[arg(long)]
    pub scratch: PathBuf,
    /// The file to copy the archive to once it passed.
    #[arg(long)]
    pub out: PathBuf,
}

/// Why the check ended without a pass.
#[derive(Debug, thiserror::Error)]
pub enum Error {
    /// The archive file could not be read.
    #[error("cannot read {path}: {source}")]
    Read {
        /// The file.
        path: String,
        /// The system's reason.
        source: io::Error,
    },
    /// The archive is not a gzip'd tar, or it ends early.
    #[error("the archive cannot be read: {0}")]
    Archive(#[from] io::Error),
    /// A file or directory could not be written or removed.
    #[error("cannot write {path}: {source}")]
    Write {
        /// The path.
        path: String,
        /// The system's reason.
        source: io::Error,
    },
    /// The archive does not meet the rules; one line per defect, sorted.
    #[error("{}", .0.join("\n"))]
    Problems(Vec<String>),
}

/// The error for a failed write at `path`.
fn write_error(path: &Path) -> impl FnOnce(io::Error) -> Error {
    let path = path.display().to_string();
    move |source| Error::Write { path, source }
}

/// The path `name` in directory `dir` of the archive (`dir` is empty for the top).
fn join(dir: &str, name: &str) -> String {
    format!("{dir}/{name}").trim_start_matches('/').to_owned()
}

/// The directory `rest` names from `dir`, with `.` and `..` resolved by the words alone; nothing
/// when it climbs above the archive's top directory.
fn climb(dir: &str, rest: &str) -> Option<String> {
    let mut parts: Vec<&str> = dir.split('/').filter(|part| !part.is_empty()).collect();
    for part in rest.split('/') {
        match part {
            "" | "." => {}
            ".." => {
                parts.pop()?;
            }
            _ => parts.push(part),
        }
    }
    Some(parts.join("/"))
}

/// The problems of one ELF file's run path and needs.
fn library_problems(files: &Files, rel: &str, dynamic: &elf::Dynamic) -> Vec<String> {
    let dir = rel.rsplit_once('/').map_or("", |(dir, _)| dir);
    let mut problems = Vec::new();
    let mut search = Vec::new();
    for entry in &dynamic.run_path {
        let (head, rest) = entry.split_once('/').unwrap_or((entry, ""));
        if head == "$ORIGIN" {
            search.extend(climb(dir, rest));
        } else {
            problems.push(format!("{rel}: run path {entry} is outside the archive"));
        }
    }
    for name in &dynamic.needed {
        // The launcher's run path is `$ORIGIN/../lib` and the program library's reaches `lib/`,
        // and the loader keeps a library it loaded by name for every later object, so the
        // runtime libraries, which carry no run path of their own, find each other in `lib/`.
        let shipped = SYSTEM.contains(&name.as_str())
            || search
                .iter()
                .any(|dir| files.contains_key(&join(dir, name)))
            || files.contains_key(&join("lib", name));
        if !shipped {
            problems.push(format!(
                "{rel} needs {name}, which the archive does not ship"
            ));
        }
    }
    problems
}

/// Checks the layout and the libraries of the archive's files; returns the problems and, for
/// every ELF file, a line saying what it needs.
fn inspect(files: &Files, program: &str, version: &str) -> (Vec<String>, Vec<String>) {
    let mut problems = Vec::new();
    let mut summary = Vec::new();
    match files.get(&format!("bin/{program}")) {
        None => problems.push(format!("bin/{program} is missing")),
        Some(file) if file.mode & 0o111 == 0 => {
            problems.push(format!("bin/{program} is not executable"));
        }
        Some(_) => {}
    }
    let want = format!("version={version}");
    match files.get("VERSION") {
        None => problems.push("VERSION is missing".to_owned()),
        Some(file)
            if !String::from_utf8_lossy(&file.bytes)
                .lines()
                .any(|line| line == want) =>
        {
            problems.push(format!("VERSION has no line {want}"));
        }
        Some(_) => {}
    }
    for (rel, file) in files
        .iter()
        .filter(|(_, file)| file.bytes.starts_with(b"\x7fELF"))
    {
        match elf::read_dynamic(&file.bytes) {
            Err(why) => problems.push(format!("{rel}: {why}")),
            Ok(dynamic) => {
                summary.push(format!("{rel}: needs {}", dynamic.needed.join(", ")));
                problems.extend(library_problems(files, rel, &dynamic));
            }
        }
    }
    (problems, summary)
}

/// What a run of `<program> --version` says about the program: the problem, or nothing when it
/// printed `<program> <version>` and exited with success.
fn version_problem(program: &str, version: &str, ran: io::Result<Output>) -> Option<String> {
    let want = format!("{program} {version}");
    match ran {
        Err(error) => Some(format!("bin/{program} cannot be started: {error}")),
        Ok(output) if !output.status.success() => Some(format!(
            "bin/{program} --version exits {}: {}",
            output
                .status
                .code()
                .map_or_else(|| "by a signal".to_owned(), |code| code.to_string()),
            String::from_utf8_lossy(&output.stderr).trim()
        )),
        Ok(output) => {
            let stdout = String::from_utf8_lossy(&output.stdout);
            let line = stdout.lines().next().unwrap_or("");
            (line != want).then(|| format!("bin/{program} --version prints '{line}', not '{want}'"))
        }
    }
}

/// Runs `<path> --version` with an empty environment, so nothing of the build host (no
/// `LD_LIBRARY_PATH`) reaches the loader, and no input.
pub fn run_version(path: &Path) -> io::Result<Output> {
    Command::new(path)
        .arg("--version")
        .env_clear()
        .stdin(Stdio::null())
        .output()
}

/// Writes the archive's files under `root` with the modes the archive records.
fn write_tree(root: &Path, files: &Files) -> Result<(), Error> {
    for (rel, file) in files {
        let path = root.join(rel);
        let parent = path.parent().unwrap_or(root);
        fs::create_dir_all(parent).map_err(write_error(parent))?;
        fs::write(&path, &file.bytes)
            .and_then(|()| fs::set_permissions(&path, fs::Permissions::from_mode(file.mode)))
            .map_err(write_error(&path))?;
    }
    Ok(())
}

/// Checks the archive named by `args`, running the unpacked program through `run`, and copies
/// it to `args.out` when it passed. Returns the summary to print. Nothing is copied when there
/// is a problem, and what was unpacked under `args.scratch` is removed again once the program
/// ran, or once writing it failed. `run` is a trait object, so every caller runs one copy of this
/// function.
pub fn check_with(args: &Args, run: &dyn Fn(&Path) -> io::Result<Output>) -> Result<String, Error> {
    let dir = format!("{}-{}", args.program, args.version);
    let bytes = fs::read(&args.tarball).map_err(|source| Error::Read {
        path: args.tarball.display().to_string(),
        source,
    })?;
    let (files, mut problems) = archive::read(&bytes, &dir)?;
    let (found, mut summary) = inspect(&files, &args.program, &args.version);
    problems.extend(found);
    if problems.is_empty() {
        let root = args.scratch.join(&dir);
        // The tree goes again whether or not it was written whole: a half-written one too.
        let ran = write_tree(&root, &files).map(|()| run(&root.join("bin").join(&args.program)));
        let removed = fs::remove_dir_all(&root).map_err(write_error(&root));
        let ran = ran?;
        removed?;
        problems.extend(version_problem(&args.program, &args.version, ran));
    }
    if !problems.is_empty() {
        problems.sort();
        problems.dedup();
        return Err(Error::Problems(problems));
    }
    fs::copy(&args.tarball, &args.out).map_err(write_error(&args.out))?;
    summary.push(format!(
        "{} {}: every library shipped, --version prints the version",
        args.program, args.version
    ));
    Ok(summary.join("\n"))
}

/// [`check_with`], running the unpacked program for real.
pub fn check(args: &Args) -> Result<String, Error> {
    check_with(args, &run_version)
}

/// The program's entry: parses `args` (the program's name first), checks the archive, prints
/// the summary on stdout or the problems on stderr, one `js-mojo-release: <line>` each. Exits
/// 0 on a pass, 1 on a refusal, and what the command line parser says (0 for help, 2 for a
/// usage error) when the arguments do not parse. `--version` alone prints this program's own
/// version, which is what the checker's own `--version` check of a program calls for. It takes a
/// `Vec`, not any iterator, so the program and the tests run one copy of it.
pub fn main(args: Vec<OsString>) -> ExitCode {
    // The checker's own `--version` flag takes a value, so the bare flag is answered here.
    if args
        .iter()
        .skip(1)
        .map(|arg| arg.to_str())
        .eq([Some("--version")])
    {
        println!("js-mojo-release {}", env!("CARGO_PKG_VERSION"));
        return ExitCode::SUCCESS;
    }
    let args = match Args::try_parse_from(args) {
        Ok(args) => args,
        Err(error) => {
            // A closed stdout or stderr leaves nowhere to say it; the exit code still tells.
            let _ = error.print();
            return ExitCode::from(u8::try_from(error.exit_code()).unwrap_or(2));
        }
    };
    match check(&args) {
        Ok(summary) => {
            println!("{summary}");
            ExitCode::SUCCESS
        }
        Err(error) => {
            for line in error.to_string().lines() {
                eprintln!("js-mojo-release: {line}");
            }
            ExitCode::FAILURE
        }
    }
}
