//! `release blackbox-package --dist <dir> --repo <owner/repo> --version <X.Y.Z> [--output <file>]`:
//! the release's own js-agent package and js-lease-server tarball as the black-box tests take them
//! in place of their pins (the `blackbox-package` job of `.github/workflows/release.yml`,
//! docs/release.md "The gate before the farm").
//!
//! Each `blackbox_test` of the suite `//:blackbox` pins a js-agent .deb as its candidate
//! `js_agent`; `buck2 test` given `-c blackbox.js_agent_url=... -c blackbox.js_agent_sha256=...
//! -c blackbox.js_agent_size=...` runs it on that package instead, which the farm downloads and
//! holds to the digest and the size. The js-lease-server tests pin a server tarball the same way
//! and take `-c blackbox.js_lease_server_url=...`, `_sha256` and `_size` in its place. This verb
//! gives the six values for the release's linux-amd64 package, `js-agent_<version>_amd64.deb`, and
//! its linux-x86_64 server tarball, `js-lease-server-<version>-x86_64-unknown-linux-musl.tar.gz`,
//! read from the files the release published.
//!
//! In `--dist`, the directory that holds the release's files as `publish` uploaded them,
//! `SHA256SUMS` lists the package exactly once and the package is that file, byte for byte, and
//! the same holds for the tarball. Only then it prints `url=` (the
//! `https://github.com/<repo>/releases/download/v<version>/<file>` of the package), `sha256=` and
//! `size=` (in bytes), and `lease_server_url=`, `lease_server_sha256=` and `lease_server_size=`
//! for the tarball, and appends the six lines to `--output` (on Actions, `GITHUB_OUTPUT`). Both
//! files are checked before anything is appended, so a refusal writes nothing: the workflow never
//! gets half a set. The refusals are `release image-digest`'s ([`super::image_digest::Error`]):
//! the repository is held to the same plain names, and `SHA256SUMS` is read the same way.

use std::path::{Path, PathBuf};

use super::Version;
use super::image_digest::{Error, SUMS, append, check_repo, listed_digest, read, sha256_hex};
use crate::channels::apt::state::file_name;

#[cfg(test)]
mod tests;

/// The package's architecture: the build farm's workers are linux-x86_64.
const ARCHITECTURE: &str = "amd64";

/// The name of the release's server tarball for `version`: the farm's workers are linux-x86_64.
fn tarball_name(version: &str) -> String {
    format!("js-lease-server-{version}-x86_64-unknown-linux-musl.tar.gz")
}

/// A published file held to `SHA256SUMS`: its name, its bytes' SHA-256 and its size.
struct Held {
    /// The file's name in `--dist`.
    name: String,
    /// The SHA-256 of its bytes, which `SHA256SUMS` lists.
    sha256: String,
    /// Its size in bytes.
    size: usize,
}

/// Reads `name` from `dist` and holds it to `sums`: listed exactly once, and the file's bytes.
fn hold(dist: &Path, sums: &str, name: String) -> Result<Held, Error> {
    let listed = listed_digest(sums, &name)?;
    let bytes = read(&dist.join(&name))?;
    let actual = sha256_hex(&bytes);
    if actual != listed {
        return Err(Error::NotTheListedFile {
            name,
            listed,
            actual,
        });
    }
    Ok(Held {
        name,
        sha256: actual,
        size: bytes.len(),
    })
}

/// The arguments of `release blackbox-package`.
#[derive(clap::Args)]
pub struct PackageArgs {
    /// The directory holding the release's files: `SHA256SUMS`, the package and the server tarball.
    #[arg(long)]
    pub dist: PathBuf,
    /// `<owner>/<name>` of the repository the release is published in (on Actions,
    /// `GITHUB_REPOSITORY`).
    #[arg(long)]
    pub repo: String,
    /// The release version, `MAJOR.MINOR.PATCH`; the tag is `v` and the version.
    #[arg(long)]
    pub version: Version,
    /// Append the six lines to this file (on Actions, `GITHUB_OUTPUT`).
    #[arg(long)]
    pub output: Option<PathBuf>,
}

/// Runs `release blackbox-package`: the six lines, one per line.
///
/// # Errors
/// [`Error::BadRepo`] before anything is read; [`Error::Sums`] and [`Error::NotListedOnce`] for a
/// `SHA256SUMS` that does not list the package or the tarball once; [`Error::NotTheListedFile`]
/// for a package or tarball that is not the listed file; [`Error::Release`] for a file that
/// cannot be read or the output that cannot be written. Nothing is appended on any of them.
pub fn run(args: &PackageArgs) -> Result<String, Error> {
    check_repo(&args.repo)?;
    let version = args.version.to_string();
    let sums = read(&args.dist.join(SUMS))?;
    let sums = String::from_utf8_lossy(&sums);
    let package = hold(&args.dist, &sums, file_name(&version, ARCHITECTURE))?;
    let tarball = hold(&args.dist, &sums, tarball_name(&version))?;
    let base = format!(
        "https://github.com/{}/releases/download/{}",
        args.repo,
        args.version.tag()
    );
    let lines = format!(
        "url={base}/{}\nsha256={}\nsize={}\nlease_server_url={base}/{}\nlease_server_sha256={}\nlease_server_size={}",
        package.name, package.sha256, package.size, tarball.name, tarball.sha256, tarball.size
    );
    if let Some(output) = &args.output {
        append(output, &lines)?;
    }
    Ok(lines)
}
