//! Unit tests of the layout, library and version rules, on archives held in memory.

use crate::archive::{File, Files};
use crate::testutil::Elf;
use crate::{Error, climb, inspect, join, version_problem};
use std::io;
use std::os::unix::process::ExitStatusExt;
use std::process::{ExitStatus, Output};

fn put(files: &mut Files, path: &str, mode: u32, bytes: Vec<u8>) {
    files.insert(path.to_owned(), File { mode, bytes });
}

/// The shape of komira's bundle: a launcher, the program library under glibc-hwcaps, and the
/// vendor runtime libraries.
fn bundle() -> Files {
    let mut files = Files::new();
    put(
        &mut files,
        "VERSION",
        0o644,
        b"name=js\nversion=1.2.3\n".to_vec(),
    );
    let launcher = Elf::new(&["libc.so.6", "libdl.so.2"]).runpath("$ORIGIN/../lib");
    put(&mut files, "bin/js", 0o755, launcher.build());
    let program = Elf::new(&["libKGENCompilerRTShared.so", "libstdc++.so.6", "libm.so.6"])
        .runpath("$ORIGIN/../..");
    put(
        &mut files,
        "lib/glibc-hwcaps/x86-64-v3/libjs.so",
        0o755,
        program.build(),
    );
    let kgen = Elf::new(&["libAsyncRTRuntimeGlobals.so", "libMSupportGlobals.so"]);
    put(
        &mut files,
        "lib/libKGENCompilerRTShared.so",
        0o755,
        kgen.build(),
    );
    put(
        &mut files,
        "lib/libAsyncRTRuntimeGlobals.so",
        0o755,
        b"runtime".to_vec(),
    );
    put(
        &mut files,
        "lib/libMSupportGlobals.so",
        0o755,
        b"runtime".to_vec(),
    );
    put(
        &mut files,
        "lib/libstdc++.so.6",
        0o755,
        Elf::new(&["libgcc_s.so.1"]).build(),
    );
    put(
        &mut files,
        "lib/libgcc_s.so.1",
        0o755,
        Elf::new(&["libc.so.6"]).build(),
    );
    files
}

fn problems(files: &Files) -> Vec<String> {
    inspect(files, "js", "1.2.3").0
}

fn output(code: i32, stdout: &str, stderr: &str) -> Output {
    Output {
        status: ExitStatus::from_raw(code << 8),
        stdout: stdout.as_bytes().to_vec(),
        stderr: stderr.as_bytes().to_vec(),
    }
}

/// The realistic bundle passes, and the summary says what each ELF file needs.
#[test]
fn a_bundle_that_ships_what_it_needs_passes() {
    let (problems, summary) = inspect(&bundle(), "js", "1.2.3");
    assert_eq!(problems, Vec::<String>::new());
    assert_eq!(
        summary,
        [
            "bin/js: needs libc.so.6, libdl.so.2",
            "lib/glibc-hwcaps/x86-64-v3/libjs.so: needs libKGENCompilerRTShared.so, libstdc++.so.6, libm.so.6",
            "lib/libKGENCompilerRTShared.so: needs libAsyncRTRuntimeGlobals.so, libMSupportGlobals.so",
            "lib/libgcc_s.so.1: needs libc.so.6",
            "lib/libstdc++.so.6: needs libgcc_s.so.1",
        ]
    );
}

/// A library the program needs and the archive does not ship is named with the file that needs it.
#[test]
fn names_a_library_the_archive_does_not_ship() {
    let mut files = bundle();
    let program = Elf::new(&["libKGENCompilerRTShared.so", "libstdc++.so.6", "libz.so.1"])
        .runpath("$ORIGIN/../..");
    put(
        &mut files,
        "lib/glibc-hwcaps/x86-64-v3/libjs.so",
        0o755,
        program.build(),
    );
    assert_eq!(
        problems(&files),
        ["lib/glibc-hwcaps/x86-64-v3/libjs.so needs libz.so.1, which the archive does not ship"]
    );
}

/// A run path entry that is not under `$ORIGIN` is refused.
#[test]
fn refuses_a_run_path_outside_the_archive() {
    let mut files = bundle();
    let launcher = Elf::new(&["libc.so.6"]).runpath("$ORIGIN/../lib:/usr/lib");
    put(&mut files, "bin/js", 0o755, launcher.build());
    assert_eq!(
        problems(&files),
        ["bin/js: run path /usr/lib is outside the archive"]
    );
}

/// A run path that only starts like `$ORIGIN` is refused.
#[test]
fn refuses_a_run_path_that_only_looks_like_origin() {
    let mut files = bundle();
    put(
        &mut files,
        "bin/js",
        0o755,
        Elf::new(&["libc.so.6"]).runpath("$ORIGINAL/lib").build(),
    );
    assert_eq!(
        problems(&files),
        ["bin/js: run path $ORIGINAL/lib is outside the archive"]
    );
}

/// A run path climbing to the archive's top directory finds a file there, and one climbing
/// above it names nothing.
#[test]
fn a_run_path_climbing_above_the_archive_names_nothing() {
    let mut files = bundle();
    put(&mut files, "libtop.so", 0o644, b"top".to_vec());
    let at = "lib/glibc-hwcaps/x86-64-v3/libjs.so";
    let needs = ["libKGENCompilerRTShared.so", "libtop.so"];
    put(
        &mut files,
        at,
        0o755,
        Elf::new(&needs).runpath("$ORIGIN/../../..").build(),
    );
    assert_eq!(problems(&files), Vec::<String>::new());
    put(
        &mut files,
        at,
        0o755,
        Elf::new(&needs).runpath("$ORIGIN/../../../..").build(),
    );
    assert_eq!(
        problems(&files),
        ["lib/glibc-hwcaps/x86-64-v3/libjs.so needs libtop.so, which the archive does not ship"]
    );
}

/// DT_RPATH names the search directories when the file has no DT_RUNPATH.
#[test]
fn a_library_is_found_through_rpath_when_there_is_no_runpath() {
    let mut files = bundle();
    put(
        &mut files,
        "lib/glibc-hwcaps/libmid.so",
        0o644,
        b"mid".to_vec(),
    );
    let at = "lib/glibc-hwcaps/x86-64-v3/libjs.so";
    let needs = ["libKGENCompilerRTShared.so", "libmid.so"];
    put(
        &mut files,
        at,
        0o755,
        Elf::new(&needs).rpath("$ORIGIN/..").build(),
    );
    assert_eq!(problems(&files), Vec::<String>::new());
    put(&mut files, at, 0o755, Elf::new(&needs).build());
    assert_eq!(
        problems(&files),
        ["lib/glibc-hwcaps/x86-64-v3/libjs.so needs libmid.so, which the archive does not ship"]
    );
}

/// `$ORIGIN` alone, and with a `.` component, name the file's own directory.
#[test]
fn origin_names_the_directory_of_the_needing_file() {
    let mut files = bundle();
    put(&mut files, "bin/libside.so", 0o644, b"side".to_vec());
    let launcher = Elf::new(&["libc.so.6", "libside.so"]).runpath("$ORIGIN:$ORIGIN/./");
    put(&mut files, "bin/js", 0o755, launcher.build());
    assert_eq!(problems(&files), Vec::<String>::new());
}

/// A directory of the file's run path that holds the name as a file satisfies a need that
/// `lib/` does not.
#[test]
fn a_library_next_to_the_needing_file_is_found() {
    let mut files = Files::new();
    put(
        &mut files,
        "bin/js",
        0o755,
        Elf::new(&["libnext.so"]).runpath("$ORIGIN").build(),
    );
    put(&mut files, "VERSION", 0o644, b"version=1.2.3\n".to_vec());
    assert_eq!(
        problems(&files),
        ["bin/js needs libnext.so, which the archive does not ship"]
    );
    put(&mut files, "bin/libnext.so", 0o644, b"next".to_vec());
    assert_eq!(problems(&files), Vec::<String>::new());
}

/// The system libraries need not ship; each name of the glibc list is accepted.
#[test]
fn glibc_libraries_are_taken_from_the_host() {
    let mut files = bundle();
    let names = crate::SYSTEM;
    put(&mut files, "bin/js", 0o755, Elf::new(&names).build());
    assert_eq!(problems(&files), Vec::<String>::new());
}

/// A missing program, and one that is not executable, are each a problem.
#[test]
fn refuses_a_program_that_is_missing_or_not_executable() {
    let mut files = bundle();
    put(
        &mut files,
        "bin/js",
        0o644,
        Elf::new(&["libc.so.6"]).build(),
    );
    assert_eq!(problems(&files), ["bin/js is not executable"]);
    files.remove("bin/js");
    assert_eq!(problems(&files), ["bin/js is missing"]);
}

/// A missing VERSION, and one without the release's line, are each a problem.
#[test]
fn refuses_a_version_file_that_is_missing_or_wrong() {
    let mut files = bundle();
    put(
        &mut files,
        "VERSION",
        0o644,
        b"name=js\nversion=1.2.4\n".to_vec(),
    );
    assert_eq!(problems(&files), ["VERSION has no line version=1.2.3"]);
    files.remove("VERSION");
    assert_eq!(problems(&files), ["VERSION is missing"]);
}

/// An ELF file that cannot be read is named with the reason.
#[test]
fn names_an_elf_file_that_cannot_be_read() {
    let mut files = bundle();
    put(
        &mut files,
        "lib/a.so",
        0o644,
        Elf::new(&[]).class(1).build(),
    );
    put(&mut files, "lib/b.so", 0o644, b"\x7fELF".to_vec());
    assert_eq!(
        problems(&files),
        [
            "lib/a.so: is not a 64-bit little-endian ELF file",
            "lib/b.so: is not a 64-bit little-endian ELF file",
        ]
    );
}

/// A static ELF file needs nothing and a file without the ELF magic is not read at all.
#[test]
fn a_static_file_needs_nothing_and_other_files_are_not_read() {
    let mut files = bundle();
    put(
        &mut files,
        "lib/static",
        0o755,
        Elf::new(&[]).no_dynamic().build(),
    );
    put(
        &mut files,
        "share/notes",
        0o644,
        b"needs libz.so.1".to_vec(),
    );
    let (problems, summary) = inspect(&files, "js", "1.2.3");
    assert_eq!(problems, Vec::<String>::new());
    assert!(summary.contains(&"lib/static: needs ".to_owned()));
    assert_eq!(summary.len(), 6);
}

/// A program that prints its name and the version, and exits 0, has no problem; only the first
/// line counts.
#[test]
fn a_program_printing_its_version_has_no_problem() {
    let ran = Ok(output(0, "js 1.2.3\nmore\n", ""));
    assert_eq!(version_problem("js", "1.2.3", ran), None);
}

/// A non-zero exit is reported with its code and the program's stderr.
#[test]
fn reports_a_program_that_exits_non_zero() {
    let ran = Ok(output(3, "", "cannot load libz.so.1\n"));
    assert_eq!(
        version_problem("js", "1.2.3", ran).as_deref(),
        Some("bin/js --version exits 3: cannot load libz.so.1")
    );
}

/// A program killed by a signal is reported as such.
#[test]
fn reports_a_program_killed_by_a_signal() {
    let killed = Output {
        status: ExitStatus::from_raw(9),
        stdout: Vec::new(),
        stderr: Vec::new(),
    };
    assert_eq!(
        version_problem("js", "1.2.3", Ok(killed)).as_deref(),
        Some("bin/js --version exits by a signal: ")
    );
}

/// A first line that is not `<program> <version>` is reported with the line.
#[test]
fn reports_a_first_line_that_is_not_the_version() {
    let ran = Ok(output(0, "js 2.0.0\n", ""));
    assert_eq!(
        version_problem("js", "1.2.3", ran).as_deref(),
        Some("bin/js --version prints 'js 2.0.0', not 'js 1.2.3'")
    );
}

/// A program that prints nothing is reported with an empty line.
#[test]
fn reports_a_program_that_prints_nothing() {
    let ran = Ok(output(0, "", ""));
    assert_eq!(
        version_problem("js", "1.2.3", ran).as_deref(),
        Some("bin/js --version prints '', not 'js 1.2.3'")
    );
}

/// A program that cannot be started is reported with the system's reason.
#[test]
fn reports_a_program_that_cannot_be_started() {
    let ran = Err(io::Error::new(io::ErrorKind::NotFound, "gone"));
    assert_eq!(
        version_problem("js", "1.2.3", ran).as_deref(),
        Some("bin/js cannot be started: gone")
    );
}

/// Paths resolve by their words: `.` and empty parts vanish, `..` pops, and a climb above the
/// top is nothing.
#[test]
fn climb_resolves_words_alone() {
    assert_eq!(climb("a/b", "../c/./d//e").as_deref(), Some("a/c/d/e"));
    assert_eq!(climb("", "").as_deref(), Some(""));
    assert_eq!(climb("a", "../..").as_deref(), None);
    assert_eq!(join("", "x"), "x");
    assert_eq!(join("a/b", "x"), "a/b/x");
}

/// A refusal prints one defect per line.
#[test]
fn problems_display_one_per_line() {
    let error = Error::Problems(vec!["a".to_owned(), "b".to_owned()]);
    assert_eq!(error.to_string(), "a\nb");
}

/// An error of the system names that error as its source, and a refusal has none: the chain a
/// caller walks ends at the system's reason.
#[test]
fn system_errors_are_the_source_and_a_refusal_has_none() {
    use std::error::Error as _;
    let io = || io::Error::new(io::ErrorKind::NotFound, "gone");
    let read = Error::Read {
        path: "in.tar.gz".to_owned(),
        source: io(),
    };
    let write = Error::Write {
        path: "out".to_owned(),
        source: io(),
    };
    for error in [read, Error::Archive(io()), write] {
        assert_eq!(
            error.source().map(ToString::to_string).as_deref(),
            Some("gone"),
            "{error:?}"
        );
    }
    assert!(Error::Problems(vec!["a".to_owned()]).source().is_none());
}
