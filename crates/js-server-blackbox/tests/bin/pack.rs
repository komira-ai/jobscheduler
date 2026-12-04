//! The packer of the black-box test's packages, a build action of the Buck2 rules in
//! `packages.bzl` (beside Cargo.toml):
//!
//! ```text
//! js-server-blackbox-pack server --archive FILE --out FILE
//! js-server-blackbox-pack postgres --prefix DIR --pg-run FILE --out FILE
//! ```
//!
//! `server` reads `js-lease-server` out of a release's archive and writes the package that
//! holds it at `usr/bin/js-lease-server`; `postgres` writes the package that holds the Postgres
//! tree `pg_prefix` made under `usr/lib/js-server-blackbox/postgres` (files, directories and
//! links as they are) and `pg_run` at `usr/lib/js-server-blackbox/pg_run`. The packages are
//! written by the library (`js_server_blackbox::deb`). A wrong command line is exit 2, a
//! failure exit 1.

use std::path::Path;
use std::process::ExitCode;

use js_server_blackbox::deb::{Control, Entry, archive_member, deb};

/// What a wrong command line says.
const USAGE: &str = "usage: js-server-blackbox-pack server --archive FILE --out FILE | postgres --prefix DIR --pg-run FILE --out FILE";

/// Where the Postgres package puts its files.
const POSTGRES_HOME: &str = "usr/lib/js-server-blackbox";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let words: Vec<&str> = args.iter().map(String::as_str).collect();
    let made = match words.as_slice() {
        ["server", "--archive", archive, "--out", out] => {
            server(Path::new(archive), Path::new(out))
        }
        [
            "postgres",
            "--prefix",
            prefix,
            "--pg-run",
            pg_run,
            "--out",
            out,
        ] => postgres(Path::new(prefix), Path::new(pg_run), Path::new(out)),
        _ => {
            eprintln!("js-server-blackbox-pack: {USAGE}");
            return ExitCode::from(2);
        }
    };
    match made {
        Ok(()) => ExitCode::SUCCESS,
        Err(why) => {
            eprintln!("js-server-blackbox-pack: {why}");
            ExitCode::FAILURE
        }
    }
}

/// Reads `path`.
fn read(path: &Path) -> Result<Vec<u8>, String> {
    std::fs::read(path).map_err(|e| format!("{}: {e}", path.display()))
}

/// The directories of `path` (`a/b/c` gives `a` and `a/b`), each a directory entry.
fn parents(path: &str) -> Vec<Entry> {
    let parts: Vec<&str> = path.split('/').collect();
    (1..parts.len())
        .map(|n| Entry::Dir {
            path: parts[..n].join("/"),
        })
        .collect()
}

/// Writes the package of `control` holding `entries` to `out`.
fn write(out: &Path, control: Control, entries: &[Entry]) -> Result<(), String> {
    let bytes = deb(&control, entries).map_err(|e| e.to_string())?;
    std::fs::write(out, bytes).map_err(|e| format!("{}: {e}", out.display()))
}

/// The server's package, from the release archive `archive`.
fn server(archive: &Path, out: &Path) -> Result<(), String> {
    let program = archive_member(&read(archive)?, "js-lease-server").map_err(|e| e.to_string())?;
    let path = "usr/bin/js-lease-server";
    let mut entries = parents(path);
    entries.push(Entry::File {
        path: path.to_owned(),
        mode: 0o755,
        bytes: program,
    });
    let control = Control {
        package: "js-lease-server".to_owned(),
        version: "0".to_owned(),
        description: "the released js-lease-server, read out of its release archive".to_owned(),
    };
    write(out, control, &entries)
}

/// Every entry under `dir`, as entries under `under`, in name order, a directory before what it
/// holds.
fn walk(dir: &Path, under: &str, entries: &mut Vec<Entry>) -> Result<(), String> {
    let mut names: Vec<_> = std::fs::read_dir(dir)
        .map_err(|e| format!("{}: {e}", dir.display()))?
        .map(|entry| entry.map(|e| e.file_name()))
        .collect::<Result<_, _>>()
        .map_err(|e| format!("{}: {e}", dir.display()))?;
    names.sort();
    for name in names {
        let from = dir.join(&name);
        let path = format!("{under}/{}", name.to_string_lossy());
        let meta =
            std::fs::symlink_metadata(&from).map_err(|e| format!("{}: {e}", from.display()))?;
        if meta.file_type().is_symlink() {
            let target =
                std::fs::read_link(&from).map_err(|e| format!("{}: {e}", from.display()))?;
            entries.push(Entry::Link {
                path,
                target: target.to_string_lossy().into_owned(),
            });
        } else if meta.is_dir() {
            entries.push(Entry::Dir { path: path.clone() });
            walk(&from, &path, entries)?;
        } else {
            let executable =
                std::os::unix::fs::PermissionsExt::mode(&meta.permissions()) & 0o111 != 0;
            entries.push(Entry::File {
                path,
                mode: if executable { 0o755 } else { 0o644 },
                bytes: read(&from)?,
            });
        }
    }
    Ok(())
}

/// The Postgres package, of the tree `prefix` and the program `pg_run`.
fn postgres(prefix: &Path, pg_run: &Path, out: &Path) -> Result<(), String> {
    let tree = format!("{POSTGRES_HOME}/postgres");
    let mut entries = parents(&tree);
    entries.push(Entry::Dir { path: tree.clone() });
    walk(prefix, &tree, &mut entries)?;
    entries.push(Entry::File {
        path: format!("{POSTGRES_HOME}/pg_run"),
        mode: 0o755,
        bytes: read(pg_run)?,
    });
    let control = Control {
        package: "js-server-blackbox-postgres".to_owned(),
        version: "0".to_owned(),
        description:
            "buildrules' pinned Postgres and its pg_run, for the black-box test of js-lease-server"
                .to_owned(),
    };
    write(out, control, &entries)
}
