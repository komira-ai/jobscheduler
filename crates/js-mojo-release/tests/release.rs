//! The checker end to end: archives built here, the real `js-mojo-release` binary as the program
//! inside them, and the command line run both in this process and as a program.
//!
//! Linux only: the program inside the archives is this crate's own binary, read as the ELF file it
//! is on Linux (a Mach-O binary of the Apple silicon beta stage is not one), as the Mojo `js` the
//! checker exists for is built for Linux alone.
#![cfg(target_os = "linux")]

use flate2::Compression;
use flate2::write::GzEncoder;
use js_mojo_release::{Args, Error, SYSTEM, check_with, elf, main as release_main, run_version};
use js_testkit::dir::TestDir;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::{Command, ExitCode, ExitStatus, Output};
use std::sync::{Mutex, MutexGuard, PoisonError};

const BIN: &str = env!("CARGO_BIN_EXE_js-mojo-release");
const NAME: &str = "js-mojo-release";
const VERSION: &str = env!("CARGO_PKG_VERSION");

/// Held while a test writes an executable or starts a program, so that no other test's fork
/// holds a copy of a file still open for writing when this one starts it.
static SPAWN: Mutex<()> = Mutex::new(());

fn serial() -> MutexGuard<'static, ()> {
    SPAWN.lock().unwrap_or_else(PoisonError::into_inner)
}

/// An empty directory of the test's own under the test target's temporary directory, removed when
/// the test ends.
fn scratch(test: &str) -> TestDir {
    TestDir::under(env!("CARGO_TARGET_TMPDIR"), test)
}

/// A gzip'd tar of `files` under the top directory `top`.
fn tarball(top: &str, files: &[(&str, u32, Vec<u8>)]) -> Vec<u8> {
    let mut builder = tar::Builder::new(GzEncoder::new(Vec::new(), Compression::fast()));
    for (path, mode, bytes) in files {
        let mut header = tar::Header::new_gnu();
        header.set_size(bytes.len() as u64);
        header.set_mode(*mode);
        header.set_entry_type(tar::EntryType::Regular);
        builder
            .append_data(&mut header, format!("{top}/{path}"), &bytes[..])
            .unwrap();
    }
    builder.into_inner().unwrap().finish().unwrap()
}

/// The archive of this checker's own binary as program `js-mojo-release` of `version`, with a
/// placeholder in `lib/` for each library the binary needs beyond glibc's.
fn real_archive(version: &str) -> Vec<u8> {
    let binary = fs::read(BIN).unwrap();
    let needed = elf::read_dynamic(&binary).unwrap().needed;
    let version_file = format!("name={NAME}\nversion={version}\n").into_bytes();
    let placeholders: Vec<String> = needed
        .into_iter()
        .filter(|name| !SYSTEM.contains(&name.as_str()))
        .map(|name| format!("lib/{name}"))
        .collect();
    let mut files = vec![
        ("bin/js-mojo-release", 0o755, binary),
        ("VERSION", 0o644, version_file),
    ];
    for path in &placeholders {
        files.push((path.as_str(), 0o755, b"placeholder".to_vec()));
    }
    tarball(&format!("{NAME}-{version}"), &files)
}

/// The command line for `tarball`, as the strings `main` and the program take.
fn command_line(dir: &Path, program: &str, version: &str) -> Vec<String> {
    let flag = |name: &str, value: &Path| [format!("--{name}"), value.display().to_string()];
    let mut line = vec![NAME.to_owned()];
    line.extend(flag("tarball", &dir.join("in.tar.gz")));
    line.extend(["--program".to_owned(), program.to_owned()]);
    line.extend(["--version".to_owned(), version.to_owned()]);
    line.extend(flag("scratch", &dir.join("scratch")));
    line.extend(flag("out", &dir.join("out.tar.gz")));
    line
}

fn args(dir: &Path, program: &str, version: &str) -> Args {
    use clap::Parser;
    Args::try_parse_from(command_line(dir, program, version)).unwrap()
}

fn exit_text(code: ExitCode) -> String {
    format!("{code:?}")
}

fn stub_output(stdout: &str) -> std::io::Result<Output> {
    use std::os::unix::process::ExitStatusExt;
    Ok(Output {
        status: ExitStatus::from_raw(0),
        stdout: stdout.as_bytes().to_vec(),
        stderr: Vec::new(),
    })
}

/// A small archive of program `p` 1.0.0 whose program is not an ELF file.
fn stub_archive() -> Vec<u8> {
    tarball(
        "p-1.0.0",
        &[
            ("bin/p", 0o755, b"#!stub".to_vec()),
            ("VERSION", 0o644, b"version=1.0.0\n".to_vec()),
        ],
    )
}

/// The checker run as a program on this checker's own binary passes, copies the archive to
/// `--out`, leaves nothing under `--scratch`, and its last line says every library shipped.
#[test]
fn the_program_passes_an_archive_whose_program_prints_the_version() {
    let _guard = serial();
    let dir = scratch("program_passes");
    let archive = real_archive(VERSION);
    fs::write(dir.join("in.tar.gz"), &archive).unwrap();
    let ran = Command::new(BIN)
        .args(&command_line(&dir, NAME, VERSION)[1..])
        .output()
        .unwrap();
    assert!(
        ran.status.success(),
        "{}",
        String::from_utf8_lossy(&ran.stderr)
    );
    assert_eq!(fs::read(dir.join("out.tar.gz")).unwrap(), archive);
    assert!(
        !dir.join("scratch")
            .join(format!("{NAME}-{VERSION}"))
            .exists()
    );
    let stdout = String::from_utf8(ran.stdout).unwrap();
    assert_eq!(
        stdout.lines().last().unwrap(),
        format!("{NAME} {VERSION}: every library shipped, --version prints the version")
    );
}

/// An archive that says version 9.9.9 around a program that prints its own version is refused
/// with exit 1, the program's line named exactly, and no `--out`.
#[test]
fn the_program_refuses_a_program_that_prints_another_version() {
    let _guard = serial();
    let dir = scratch("program_refuses");
    fs::write(dir.join("in.tar.gz"), real_archive("9.9.9")).unwrap();
    let ran = Command::new(BIN)
        .args(&command_line(&dir, NAME, "9.9.9")[1..])
        .output()
        .unwrap();
    assert_eq!(ran.status.code(), Some(1));
    assert_eq!(
        String::from_utf8(ran.stderr).unwrap(),
        format!("{NAME}: bin/{NAME} --version prints '{NAME} {VERSION}', not '{NAME} 9.9.9'\n")
    );
    assert!(!dir.join("out.tar.gz").exists());
    assert!(!dir.join("scratch").join(format!("{NAME}-9.9.9")).exists());
}

/// `main` called in this process exits 0 for a passing archive.
#[test]
fn main_exits_zero_for_a_passing_archive() {
    let _guard = serial();
    let dir = scratch("main_passes");
    fs::write(dir.join("in.tar.gz"), real_archive(VERSION)).unwrap();
    let code = release_main(
        command_line(&dir, NAME, VERSION)
            .into_iter()
            .map(Into::into)
            .collect(),
    );
    assert_eq!(exit_text(code), exit_text(ExitCode::SUCCESS));
    assert!(dir.join("out.tar.gz").exists());
}

/// `main` called in this process exits 1 for an archive that is refused.
#[test]
fn main_exits_one_for_a_refused_archive() {
    let _guard = serial();
    let dir = scratch("main_refuses");
    fs::write(dir.join("in.tar.gz"), real_archive("9.9.9")).unwrap();
    let code = release_main(
        command_line(&dir, NAME, "9.9.9")
            .into_iter()
            .map(Into::into)
            .collect(),
    );
    assert_eq!(exit_text(code), exit_text(ExitCode::FAILURE));
}

/// `main` exits 2 when a flag is missing, and 0 for `--help`.
#[test]
fn main_follows_the_parser_for_usage_errors_and_help() {
    let usage = release_main(Vec::from([NAME, "--program", "js"].map(Into::into)));
    assert_eq!(exit_text(usage), exit_text(ExitCode::from(2)));
    let help = release_main(Vec::from([NAME, "--help"].map(Into::into)));
    assert_eq!(exit_text(help), exit_text(ExitCode::SUCCESS));
}

/// The bare `--version` prints this program's name and version, which is how the checker's own
/// binary answers when it is the program inside an archive.
#[test]
fn the_bare_version_flag_prints_the_name_and_version() {
    let _guard = serial();
    let ran = run_version(Path::new(BIN)).unwrap();
    assert!(ran.status.success());
    assert_eq!(
        String::from_utf8(ran.stdout).unwrap(),
        format!("{NAME} {VERSION}\n")
    );
    assert_eq!(
        exit_text(release_main(Vec::from([NAME, "--version"].map(Into::into)))),
        exit_text(ExitCode::SUCCESS)
    );
}

/// A program that cannot be started is an error of the standard library, not a panic.
#[test]
fn run_version_reports_a_program_that_does_not_exist() {
    let _guard = serial();
    let dir = scratch("run_version_missing");
    let error = run_version(&dir.join("nothing")).unwrap_err();
    assert_eq!(error.kind(), std::io::ErrorKind::NotFound);
}

/// A passing archive is checked with the unpacked program present and executable when `run`
/// is called, copied to `--out`, and unpacked no longer afterwards.
#[test]
fn check_unpacks_the_program_for_the_run_and_removes_the_tree() {
    let dir = scratch("check_unpacks");
    let archive = stub_archive();
    fs::write(dir.join("in.tar.gz"), &archive).unwrap();
    let args = args(&dir, "p", "1.0.0");
    let summary = check_with(&args, &|path| {
        assert_eq!(path, dir.join("scratch/p-1.0.0/bin/p"));
        assert_eq!(fs::read(path).unwrap(), b"#!stub");
        assert_eq!(
            fs::metadata(path).unwrap().permissions().mode() & 0o777,
            0o755
        );
        stub_output("p 1.0.0\n")
    })
    .unwrap();
    assert_eq!(
        summary,
        "p 1.0.0: every library shipped, --version prints the version"
    );
    assert_eq!(fs::read(dir.join("out.tar.gz")).unwrap(), archive);
    assert!(!dir.join("scratch/p-1.0.0").exists());
}

/// Every defect of an archive is named in one run, sorted, and nothing is written to `--out`
/// nor run.
#[test]
fn check_names_every_layout_defect_at_once() {
    let dir = scratch("check_layout");
    fs::write(
        dir.join("in.tar.gz"),
        tarball("p-1.0.0", &[("share/x", 0o644, vec![])]),
    )
    .unwrap();
    let error = check_with(&args(&dir, "p", "1.0.0"), &|_| panic!("not to run")).unwrap_err();
    assert!(matches!(error, Error::Problems(_)));
    assert_eq!(error.to_string(), "VERSION is missing\nbin/p is missing");
    assert!(!dir.join("out.tar.gz").exists());
    assert!(!dir.join("scratch").join("p-1.0.0").exists());
}

/// A version problem from the run is reported and `--out` stays unwritten.
#[test]
fn check_refuses_when_the_run_prints_another_line() {
    let dir = scratch("check_run_refuses");
    fs::write(dir.join("in.tar.gz"), stub_archive()).unwrap();
    let error = check_with(&args(&dir, "p", "1.0.0"), &|_| stub_output("q 2\n")).unwrap_err();
    assert_eq!(
        error.to_string(),
        "bin/p --version prints 'q 2', not 'p 1.0.0'"
    );
    assert!(!dir.join("out.tar.gz").exists());
}

/// An archive file that does not exist is a read error naming the path and the reason.
#[test]
fn check_reports_an_archive_file_that_does_not_exist() {
    let dir = scratch("check_no_file");
    let error = check_with(&args(&dir, "p", "1.0.0"), &|_| stub_output("")).unwrap_err();
    assert_eq!(
        error.to_string(),
        format!(
            "cannot read {}: No such file or directory (os error 2)",
            dir.join("in.tar.gz").display()
        )
    );
}

/// A file that is not a gzip'd tar is an archive error.
#[test]
fn check_reports_a_file_that_is_not_an_archive() {
    let dir = scratch("check_garbage");
    fs::write(dir.join("in.tar.gz"), b"not an archive").unwrap();
    let error = check_with(&args(&dir, "p", "1.0.0"), &|_| stub_output("")).unwrap_err();
    assert!(
        error
            .to_string()
            .starts_with("the archive cannot be read: "),
        "{error}"
    );
}

/// A scratch path that is a file cannot hold the tree: a write error naming the tree's directory.
#[test]
fn check_reports_a_scratch_directory_that_cannot_be_made() {
    let dir = scratch("check_scratch_file");
    fs::write(dir.join("in.tar.gz"), stub_archive()).unwrap();
    fs::write(dir.join("scratch"), b"a file").unwrap();
    let error = check_with(&args(&dir, "p", "1.0.0"), &|_| stub_output("")).unwrap_err();
    let bin = dir.join("scratch/p-1.0.0");
    assert!(
        error
            .to_string()
            .starts_with(&format!("cannot write {}: ", bin.display())),
        "{error}"
    );
}

/// A directory where a file of the archive should go is a write error naming that file.
#[test]
fn check_reports_a_file_that_cannot_be_written() {
    let dir = scratch("check_file_blocked");
    fs::write(dir.join("in.tar.gz"), stub_archive()).unwrap();
    fs::create_dir_all(dir.join("scratch/p-1.0.0/VERSION")).unwrap();
    let error = check_with(&args(&dir, "p", "1.0.0"), &|_| stub_output("")).unwrap_err();
    let version = dir.join("scratch/p-1.0.0/VERSION");
    assert!(
        error
            .to_string()
            .starts_with(&format!("cannot write {}: ", version.display())),
        "{error}"
    );
}

/// An unpacked tree that is gone when the check removes it is a write error naming the tree.
#[test]
fn check_reports_an_unpacked_tree_that_cannot_be_removed() {
    let dir = scratch("check_remove");
    fs::write(dir.join("in.tar.gz"), stub_archive()).unwrap();
    let root = dir.join("scratch/p-1.0.0");
    let error = check_with(&args(&dir, "p", "1.0.0"), &|_| {
        fs::remove_dir_all(&root).unwrap();
        stub_output("p 1.0.0\n")
    })
    .unwrap_err();
    assert!(
        error
            .to_string()
            .starts_with(&format!("cannot write {}: ", root.display())),
        "{error}"
    );
}

/// An output path in a directory that does not exist is a write error naming the output.
#[test]
fn check_reports_an_output_that_cannot_be_written() {
    let dir = scratch("check_out");
    fs::write(dir.join("in.tar.gz"), stub_archive()).unwrap();
    let mut args = args(&dir, "p", "1.0.0");
    args.out = dir.join("missing/out.tar.gz");
    let error = check_with(&args, &|_| stub_output("p 1.0.0\n")).unwrap_err();
    assert!(
        error
            .to_string()
            .starts_with(&format!("cannot write {}: ", args.out.display())),
        "{error}"
    );
}
