//! `release blackbox-package --dist <dir> --repo <owner/repo> --version <X.Y.Z> [--output <file>]`:
//! the release's own js-agent package as the black-box tests take it in place of their pin (the
//! `blackbox-package` job of `.github/workflows/release.yml`, docs/release.md "The gate before the
//! farm").
//!
//! Each `blackbox_test` of the suite `//:blackbox` pins a js-agent .deb as its candidate
//! `js_agent`; `buck2 test` given `-c blackbox.js_agent_url=... -c blackbox.js_agent_sha256=...
//! -c blackbox.js_agent_size=...` runs it on that package instead, which the farm downloads and
//! holds to the digest and the size. This verb gives those three values for the release's
//! linux-amd64 package, `js-agent_<version>_amd64.deb`, read from the files the release published.
//!
//! In `--dist`, the directory that holds the release's files as `publish` uploaded them,
//! `SHA256SUMS` lists the package exactly once and the package is that file, byte for byte. Only
//! then it prints `url=` (the `https://github.com/<repo>/releases/download/v<version>/<file>` of the
//! package), `sha256=` and `size=` (in bytes) and appends the three lines to `--output` (on
//! Actions, `GITHUB_OUTPUT`). Any refusal writes nothing. The refusals are `release
//! image-digest`'s ([`super::image_digest::Error`]): the repository is held to the same plain
//! names, and `SHA256SUMS` is read the same way.

use std::path::PathBuf;

use super::Version;
use super::image_digest::{Error, SUMS, append, check_repo, listed_digest, read, sha256_hex};
use crate::channels::apt::state::file_name;

#[cfg(test)]
mod tests;

/// The package's architecture: the build farm's workers are linux-x86_64.
const ARCHITECTURE: &str = "amd64";

/// The arguments of `release blackbox-package`.
#[derive(clap::Args)]
pub struct PackageArgs {
    /// The directory holding the release's files: `SHA256SUMS` and the package.
    #[arg(long)]
    pub dist: PathBuf,
    /// `<owner>/<name>` of the repository the release is published in (on Actions,
    /// `GITHUB_REPOSITORY`).
    #[arg(long)]
    pub repo: String,
    /// The release version, `MAJOR.MINOR.PATCH`; the tag is `v` and the version.
    #[arg(long)]
    pub version: Version,
    /// Append the three lines to this file (on Actions, `GITHUB_OUTPUT`).
    #[arg(long)]
    pub output: Option<PathBuf>,
}

/// Runs `release blackbox-package`: the three lines, one per line.
///
/// # Errors
/// [`Error::BadRepo`] before anything is read; [`Error::Sums`] and [`Error::NotListedOnce`] for a
/// `SHA256SUMS` that does not list the package once; [`Error::NotTheListedFile`] for a package
/// that is not the listed file; [`Error::Release`] for a file that cannot be read or the output
/// that cannot be written.
pub fn run(args: &PackageArgs) -> Result<String, Error> {
    check_repo(&args.repo)?;
    let name = file_name(&args.version.to_string(), ARCHITECTURE);
    let sums = read(&args.dist.join(SUMS))?;
    let listed = listed_digest(&String::from_utf8_lossy(&sums), &name)?;
    let bytes = read(&args.dist.join(&name))?;
    let actual = sha256_hex(&bytes);
    if actual != listed {
        return Err(Error::NotTheListedFile {
            name,
            listed,
            actual,
        });
    }
    let lines = format!(
        "url=https://github.com/{}/releases/download/{}/{name}\nsha256={actual}\nsize={}",
        args.repo,
        args.version.tag(),
        bytes.len()
    );
    if let Some(output) = &args.output {
        append(output, &lines)?;
    }
    Ok(lines)
}
