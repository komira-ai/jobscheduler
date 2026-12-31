//! `release promote --repo <owner/name> --tag <tag> --dir <dir> --asset <name>...
//! [--gh <program>]`: adds files of `--dir` to the published release `--tag`. It is the job
//! `promote-arm64` of `.github/workflows/release.yml`, which adds js-agent's arm64 package and
//! its bundle once the package's tests on arm64 passed. `gh` reads its token from the
//! environment; this verb reads none.
//!
//! In order:
//!
//! 1. every `--asset` is a plain file name, and `SHA256SUMS` lists every one but the bundles
//!    (`.sigstore.json`), so a package is always held to its SHA-256 and to the release's copy;
//! 2. every line of `<dir>/SHA256SUMS` is `<sha256>  <name>` and names a file of `--dir` with
//!    that SHA-256 (as `sha256sum --check --strict` does): the files are the ones `publish`
//!    checked;
//! 3. the release is read by its tag (`gh api repos/<repo>/releases/tags/<tag>`): its id, and
//!    the id and name of each asset uploaded to it;
//! 4. each `--asset`, in the order given:
//!    - one the release lacks is uploaded;
//!    - one it has that SHA256SUMS lists is downloaded and compared with the file. A published
//!      release is never changed, so a different one is an error, and nothing after it is
//!      uploaded;
//!    - one it has that SHA256SUMS does not list (the bundle of a file's provenance, which each
//!      run's attestation makes anew) is kept as it is.
//!
//! A run that failed part-way can be run again: what it uploaded is then on the release, and is
//! compared or kept.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::process::Command;

use serde_json::Value;
use sha2::{Digest, Sha256};

use super::desired::strings;
use super::io_error;

#[cfg(test)]
mod tests;

/// The file of `--dir` that gives the SHA-256 of each file `publish` checked.
pub const SUMS: &str = "SHA256SUMS";

/// The end of the name of a bundle of a file's provenance, the one kind of `--asset`
/// `SHA256SUMS` does not list.
pub const BUNDLE_SUFFIX: &str = ".sigstore.json";

/// The arguments of `release promote`.
#[derive(clap::Args)]
pub struct PromoteArgs {
    /// `owner/name` of the repository.
    #[arg(long)]
    pub repo: String,
    /// The tag of the published release the files are added to.
    #[arg(long)]
    pub tag: String,
    /// The directory of the files, which holds their `SHA256SUMS`.
    #[arg(long)]
    pub dir: PathBuf,
    /// A file of `--dir` to add to the release (repeatable).
    #[arg(long = "asset", required = true)]
    pub assets: Vec<String>,
    /// The GitHub CLI.
    #[arg(long, default_value = "gh")]
    pub gh: String,
}

/// Why `release promote` did not add the files.
#[derive(Debug, PartialEq, Eq, thiserror::Error)]
pub enum Error {
    /// An `--asset` that is not a plain file name.
    #[error(
        "--asset {0:?} is not a file name: ASCII letters, digits, `.`, `_`, `+` and `-`, starting with a letter or digit"
    )]
    BadAsset(String),
    /// A line of `SHA256SUMS` that is not `<sha256>  <name>`.
    #[error("SHA256SUMS line {line} is not `<sha256>  <name>`: {text:?}")]
    SumsLine {
        /// The line's number, from 1.
        line: usize,
        /// The line.
        text: String,
    },
    /// A `SHA256SUMS` that lists no file.
    #[error("SHA256SUMS lists no file")]
    NoSums,
    /// An `--asset` that is not a bundle (`.sigstore.json`) and that `SHA256SUMS` does not list.
    #[error(
        "--asset {0} is not listed in SHA256SUMS, and only a bundle (.sigstore.json) may be unlisted"
    )]
    Unlisted(String),
    /// A file whose SHA-256 is not the one `SHA256SUMS` gives.
    #[error("{name}: its SHA-256 is {got}, and SHA256SUMS says {want}")]
    SumsMismatch {
        /// The file.
        name: String,
        /// Its SHA-256.
        got: String,
        /// The SHA-256 `SHA256SUMS` gives.
        want: String,
    },
    /// An answer of `gh` that is not the release asked for.
    #[error("{0}")]
    Answer(String),
    /// The release holds a file of the name with other bytes.
    #[error(
        "the release {tag} holds a {name} that differs from this run's; a published release is never changed (docs/release.md)"
    )]
    Differs {
        /// The release's tag.
        tag: String,
        /// The file.
        name: String,
    },
    /// `gh` did not run or failed, or a file could not be read.
    #[error(transparent)]
    Release(#[from] super::Error),
}

/// Whether `name` is a plain file name: ASCII letters, digits, `.`, `_`, `+` and `-`, starting
/// with a letter or digit (so never a path, and never `.` or `..`).
fn is_file_name(name: &str) -> bool {
    name.bytes()
        .next()
        .is_some_and(|b| b.is_ascii_alphanumeric())
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'+' | b'-'))
}

/// Whether `text` is a SHA-256 as `sha256sum` prints it: 64 lowercase hex digits.
fn is_sha256(text: &str) -> bool {
    text.len() == 64 && text.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

/// The bytes of the file at `path`.
fn read(path: &Path) -> Result<Vec<u8>, super::Error> {
    std::fs::read(path).map_err(|e| io_error(path, &e))
}

/// The files `<dir>/SHA256SUMS` lists, each checked against its SHA-256.
fn checked_sums(dir: &Path) -> Result<BTreeSet<String>, Error> {
    let text = String::from_utf8_lossy(&read(&dir.join(SUMS))?).into_owned();
    let mut listed = BTreeSet::new();
    for (index, line) in text.lines().enumerate() {
        let Some((want, name)) = line
            .split_once("  ")
            .filter(|(want, name)| is_sha256(want) && is_file_name(name))
        else {
            return Err(Error::SumsLine {
                line: index + 1,
                text: line.to_owned(),
            });
        };
        let got = hex::encode(Sha256::digest(read(&dir.join(name))?));
        if got != want {
            return Err(Error::SumsMismatch {
                name: name.to_owned(),
                got,
                want: want.to_owned(),
            });
        }
        listed.insert(name.to_owned());
    }
    if listed.is_empty() {
        return Err(Error::NoSums);
    }
    Ok(listed)
}

/// A release as `gh api repos/<repo>/releases/tags/<tag>` gives it.
struct Release {
    /// The release's id.
    id: u64,
    /// The id of each asset uploaded to it, by its name.
    assets: BTreeMap<String, u64>,
}

/// The release in `value`, the answer of `gh api <path>`. An asset whose upload did not end
/// (its `state` is not `uploaded`) is not on the release.
fn release(value: &Value, path: &str) -> Result<Release, Error> {
    let id = value
        .get("id")
        .and_then(Value::as_u64)
        .ok_or_else(|| Error::Answer(format!("gh api {path} gave no release id")))?;
    let listed = value
        .get("assets")
        .and_then(Value::as_array)
        .ok_or_else(|| Error::Answer(format!("gh api {path} gave no list of assets")))?;
    let mut assets = BTreeMap::new();
    for asset in listed {
        if asset.get("state").and_then(Value::as_str) != Some("uploaded") {
            continue;
        }
        let name = asset.get("name").and_then(Value::as_str);
        let Some((name, asset_id)) = name.zip(asset.get("id").and_then(Value::as_u64)) else {
            return Err(Error::Answer(format!(
                "gh api {path} gave an asset with no name or id: {asset}"
            )));
        };
        assets.insert(name.to_owned(), asset_id);
    }
    Ok(Release { id, assets })
}

/// How the verb runs the GitHub CLI: its arguments in, its stdout out.
pub type Gh<'a> = dyn FnMut(&[String]) -> Result<Vec<u8>, super::Error> + 'a;

/// Adds the files of `args` to the release, running `gh` through `gh` (its arguments, its
/// stdout): one line for each file, saying what was done.
///
/// # Errors
/// [`Error`] as the module docs say; nothing after the first error is uploaded.
pub fn promote(args: &PromoteArgs, gh: &mut Gh<'_>) -> Result<Vec<String>, Error> {
    if let Some(bad) = args.assets.iter().find(|name| !is_file_name(name)) {
        return Err(Error::BadAsset(bad.clone()));
    }
    let listed = checked_sums(&args.dir)?;
    if let Some(unlisted) = args
        .assets
        .iter()
        .find(|name| !name.ends_with(BUNDLE_SUFFIX) && !listed.contains(*name))
    {
        return Err(Error::Unlisted(unlisted.clone()));
    }
    let path = format!("repos/{}/releases/tags/{}", args.repo, args.tag);
    let answer = gh(&strings(&["api", path.as_str()]))?;
    let value: Value = serde_json::from_slice(&answer)
        .map_err(|e| Error::Answer(format!("gh api {path} did not print JSON: {e}")))?;
    let release = release(&value, &path)?;
    let mut done = Vec::new();
    for name in &args.assets {
        let file = args.dir.join(name);
        let ours = read(&file)?;
        match release.assets.get(name) {
            None => {
                let url = format!(
                    "https://uploads.github.com/repos/{}/releases/{}/assets?name={name}",
                    args.repo, release.id
                );
                let input = file.display().to_string();
                gh(&strings(&[
                    "api",
                    "--method",
                    "POST",
                    "-H",
                    "Content-Type: application/octet-stream",
                    url.as_str(),
                    "--input",
                    input.as_str(),
                    "--silent",
                ]))?;
                done.push(format!("{name}: uploaded to the release {}", args.tag));
            }
            Some(asset_id) if listed.contains(name) => {
                let asset = format!("repos/{}/releases/assets/{asset_id}", args.repo);
                let theirs = gh(&strings(&[
                    "api",
                    "-H",
                    "Accept: application/octet-stream",
                    asset.as_str(),
                ]))?;
                if theirs != ours {
                    return Err(Error::Differs {
                        tag: args.tag.clone(),
                        name: name.clone(),
                    });
                }
                done.push(format!(
                    "{name} is on the release {} already, with the same bytes: kept",
                    args.tag
                ));
            }
            Some(_) => done.push(format!(
                "{name} is on the release {} already: kept",
                args.tag
            )),
        }
    }
    Ok(done)
}

/// Runs `program args`: its stdout, when it succeeded.
fn output(program: &str, args: &[String]) -> Result<Vec<u8>, super::Error> {
    let out = Command::new(program)
        .args(args)
        .output()
        .map_err(|e| super::Error::Spawn {
            program: program.to_owned(),
            why: e.to_string(),
        })?;
    if !out.status.success() {
        return Err(super::Error::Failed {
            command: format!("{program} {}", args.join(" ")),
            status: out.status.to_string(),
            stderr: String::from_utf8_lossy(&out.stderr).trim_end().to_owned(),
        });
    }
    Ok(out.stdout)
}

/// Adds the files of `args` to the release with the program `--gh`: the lines saying what was
/// done.
///
/// # Errors
/// As [`promote`].
pub fn run(args: &PromoteArgs) -> Result<String, Error> {
    let done = promote(args, &mut |gh_args: &[String]| output(&args.gh, gh_args))?;
    Ok(done.join("\n"))
}
