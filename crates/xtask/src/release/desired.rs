//! `release desired --repo <owner/repo> --version <X.Y.Z or ""> --after-run <run id or ""> --dir
//! <dir> [--output <file>] [--apt-url <url>] [--pkg-url <url>] [--gh <program>] [--curl <program>]`: what
//! `.github/workflows/hostkeeper-desired.yml` sets as the desired version of the hostkeeper
//! service `js-agent`, or why it sets nothing. It runs before any step of that workflow can hold
//! a token, so a refusal here means the coordinator is never called.
//!
//! Which release:
//!
//! - `--version X.Y.Z` (a run by hand): the release `vX.Y.Z`, whichever it is, an older one
//!   included (a rollback).
//! - `--after-run <id>` (by hand; no workflow passes it since release.yml's `desired` gives the
//!   version): when the job `publish` of that run of `release.yml` succeeded, the newest
//!   published release of `<owner/repo>` (the highest `vX.Y.Z`, not a draft, not a pre-release),
//!   which is the release the run published or a newer one. When `publish` did not succeed
//!   (most runs plan no release, and their `publish` is skipped) nothing is set: the output is
//!   `set=false` and the verb succeeds.
//!
//! Exactly one of the two is given; an empty one counts as not given, and `--after-run` may be
//! left out. hostkeeper-desired.yml gives `--version` alone: release.yml's job `desired` starts it
//! with the version its run published.
//!
//! The release must be a published GitHub release (not a draft, not a pre-release). Its
//! `SHA256SUMS` is downloaded into `<dir>`, and then:
//!
//! - `SHA256SUMS` lists `js-agent_<X.Y.Z>_amd64.deb` and `js-agent_<X.Y.Z>_arm64.deb`;
//! - the `Packages` index of the suite `stable` for each architecture, read through the CDN as
//!   a host reads it (`--apt-url`), has a stanza whose `Filename` is
//!   `pool/jobscheduler/<that .deb>` with the SHA-256 `SHA256SUMS` gives. The stable suite is
//!   what hosts install from: the release promoted the package there after its install checks.
//!
//! Every problem found is reported, one line each. When there is none, `--output` (on Actions,
//! `GITHUB_OUTPUT`) gets `set=true`, `package-version=<X.Y.Z>` and `targets=<one-line JSON>`:
//! the proto3 JSON of hostkeeper's `TargetList` per platform ([`manifest`]).
//!
//! The VM payload package (`packaging/js-vm-payload/README.md`) is looked at after those checks.
//! When `SHA256SUMS` does not list `js-vm-payload_<X.Y.Z>_amd64.deb` (a release before the
//! package, a rollback by hand) the output is `set-vm-payload=false` and nothing else about it.
//! When it lists it, the stable `Packages` index of `amd64` (the file already downloaded for
//! js-agent) must list it at that digest, or the whole release is refused like a js-agent
//! `.deb` that is not promoted; then the output is `set-vm-payload=true` and
//! `vm-payload-targets=<one-line JSON>`: the `linux-x86_64` platform with one `apt` entry of the
//! package ([`manifest::vm_payload_targets`]), which hostkeeper's service `js-vm-payload` is set
//! to. The outputs come after the ones above, `set-mac` included.
//!
//! With `--pkg-url <base>` the Mac is looked at too ([`mac`]): when `<base>/<X.Y.Z>/SHA256SUMS`
//! exists, the package it lists is downloaded and held to that digest, `targets` gains the
//! `macos-arm64` entry of the installer `macos-pkg` and the output `set-mac=true` is written;
//! when it does not exist (`404`, or the `403` a CDN over a store it may not list answers for a
//! missing object), `targets` has the Linux platforms alone and `set-mac=false` is written. Any
//! other failure, or a package that is not the one the sums list, is an error.
//! Without `--pkg-url` there is no `macos-arm64` entry and no `set-mac`.

use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::str::FromStr;

use serde_json::Value;

use super::deb::{Platform, file_name};
use super::{Version, io_error, latest};
use crate::channels::apt::state::VM_PAYLOAD;

pub mod mac;
pub mod manifest;
pub mod repo;

#[cfg(test)]
pub(super) mod tests;

/// The job of `release.yml` that publishes a release.
pub const PUBLISH_JOB: &str = "publish";

/// The release asset that lists the digest of every other.
pub const SUMS: &str = "SHA256SUMS";

/// The directory of the repository's pool that holds the package, as a `Packages` stanza's
/// `Filename` names it: the publisher's own.
pub use crate::channels::apt::state::POOL_DIR;

/// Why `release desired` set nothing.
#[derive(Debug, PartialEq, Eq, thiserror::Error)]
pub enum Error {
    /// Flags that do not fit together (exit status 2, like a clap error).
    #[error("{0}")]
    Usage(String),
    /// The release is refused, for each of these reasons.
    #[error("{}", .0.join("\n"))]
    Refused(Vec<String>),
    /// An answer from GitHub or the repository is not what was asked for.
    #[error("{0}")]
    Failed(String),
    /// A line of `SHA256SUMS` is not `<sha256>  <name>`.
    #[error("{SUMS} line {line} is not `<sha256>  <name>`: {text:?}")]
    Sums {
        /// The line number, from 1.
        line: usize,
        /// The line.
        text: String,
    },
    /// A program did not run, or failed, or a file could not be read or written.
    #[error(transparent)]
    Release(#[from] super::Error),
}

/// The arguments of `release desired`.
#[derive(clap::Args)]
pub struct DesiredArgs {
    /// `owner/name` of the repository whose release is set.
    #[arg(long)]
    pub repo: String,
    /// A released version, `X.Y.Z`; empty when `--after-run` is given.
    #[arg(long)]
    pub version: String,
    /// The id of a run of `release.yml`; empty (or left out) when `--version` is given.
    #[arg(long, default_value = "")]
    pub after_run: String,
    /// Where `SHA256SUMS` and the `Packages` files are downloaded.
    #[arg(long)]
    pub dir: PathBuf,
    /// The file the outputs are appended to (on Actions, `GITHUB_OUTPUT`).
    #[arg(long)]
    pub output: Option<PathBuf>,
    /// The apt repository's URL, as a host reads it.
    #[arg(long, default_value = "https://packages.komira.ai/apt")]
    pub apt_url: String,
    /// The base URL of the signed Mac packages, `<base>/<X.Y.Z>/SHA256SUMS` and the package
    /// below it; without it the Mac is not looked at and no `set-mac` is written.
    #[arg(long)]
    pub pkg_url: Option<String>,
    /// The GitHub CLI.
    #[arg(long, default_value = "gh")]
    pub gh: String,
    /// The program that downloads a file.
    #[arg(long, default_value = "curl")]
    pub curl: String,
}

/// Runs `program args`: its stdout, when it succeeded and printed UTF-8.
pub(super) fn capture(program: &str, args: &[String]) -> Result<String, super::Error> {
    let command = format!("{program} {}", args.join(" "));
    let out = Command::new(program)
        .args(args)
        .output()
        .map_err(|e| super::Error::Spawn {
            program: program.to_owned(),
            why: e.to_string(),
        })?;
    if !out.status.success() {
        return Err(super::Error::Failed {
            command,
            status: out.status.to_string(),
            stderr: String::from_utf8_lossy(&out.stderr).trim_end().to_owned(),
        });
    }
    String::from_utf8(out.stdout).map_err(|_| super::Error::NotUtf8 { command })
}

/// The arguments as owned strings.
pub(super) fn strings(args: &[&str]) -> Vec<String> {
    args.iter().map(|a| (*a).to_owned()).collect()
}

/// What `gh api <path>` answered, as JSON.
fn api(gh: &str, path: &str) -> Result<Value, Error> {
    let text = capture(gh, &strings(&["api", path]))?;
    serde_json::from_str(&text)
        .map_err(|e| Error::Failed(format!("gh api {path} did not print JSON: {e}")))
}

/// The elements of the array `value`, none for anything else.
fn array(value: &Value) -> &[Value] {
    value.as_array().map_or(&[], Vec::as_slice)
}

/// Whether the job [`PUBLISH_JOB`] of the run `run` of `repo` succeeded.
fn published(gh: &str, repo: &str, run: &str) -> Result<bool, Error> {
    let path = format!("repos/{repo}/actions/runs/{run}/jobs?per_page=100&filter=latest");
    let found = api(gh, &path)?;
    let jobs = array(&found["jobs"]);
    // One page holds every job of release.yml; a run with more is refused, not half read.
    if found["total_count"].as_u64() != Some(jobs.len() as u64) {
        return Err(Error::Failed(format!(
            "run {run} of {repo} has {} jobs; one page of {} was read",
            found["total_count"],
            jobs.len()
        )));
    }
    Ok(jobs
        .iter()
        .any(|j| j["name"] == PUBLISH_JOB && j["conclusion"] == "success"))
}

/// The highest version among the published releases of `repo` (their tags `vX.Y.Z`).
fn newest(gh: &str, repo: &str) -> Result<Version, Error> {
    let found = api(gh, &format!("repos/{repo}/releases?per_page=100"))?;
    latest(
        array(&found)
            .iter()
            .filter(|r| r["draft"] == false && r["prerelease"] == false)
            .filter_map(|r| r["tag_name"].as_str()),
    )
    .ok_or_else(|| Error::Failed(format!("{repo} has no published release vX.Y.Z")))
}

/// The version the request names: `--version`, or the newest release when the run of
/// `--after-run` published one; `None` when it published none.
fn chosen(args: &DesiredArgs) -> Result<Option<Version>, Error> {
    match (args.version.as_str(), args.after_run.as_str()) {
        (version, "") if !version.is_empty() => Version::from_str(version)
            .map(Some)
            .map_err(|_| {
                Error::Usage(format!(
                    "--version {version:?} is not <major>.<minor>.<patch>, a release tag without its v"
                ))
            }),
        ("", run) if !run.is_empty() => {
            if !run.bytes().all(|b| b.is_ascii_digit()) {
                return Err(Error::Usage(format!(
                    "--after-run {run:?} is not the id of a workflow run"
                )));
            }
            if published(&args.gh, &args.repo, run)? {
                newest(&args.gh, &args.repo).map(Some)
            } else {
                Ok(None)
            }
        }
        _ => Err(Error::Usage(
            "give one of --version and --after-run, not both and not neither".to_owned(),
        )),
    }
}

/// The names of the assets of the published release `tag` of `repo`.
fn assets(gh: &str, repo: &str, tag: &str) -> Result<Vec<String>, Error> {
    let found = api(gh, &format!("repos/{repo}/releases/tags/{tag}"))?;
    if found["draft"] == true || found["prerelease"] == true {
        return Err(Error::Failed(format!(
            "release {tag} of {repo} is a draft or a pre-release, not a released version"
        )));
    }
    Ok(array(&found["assets"])
        .iter()
        .filter_map(|a| a["name"].as_str().map(str::to_owned))
        .collect())
}

/// Appends `lines` to the file `path`, making it if needed.
fn append_output(path: &Path, lines: &[String]) -> Result<(), Error> {
    let mut text = lines.join("\n");
    text.push('\n');
    std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(path)
        .and_then(|mut file| file.write_all(text.as_bytes()))
        .map_err(|e| io_error(path, &e).into())
}

/// The arguments of the `curl` that reads `url` into `file`: HTTPS only, TLS 1.2 or later, a
/// failure on an HTTP error status and five retries, as a host's tooling reads a repository.
fn curl_args(file: &Path, url: &str) -> Vec<String> {
    let mut args = strings(&[
        "--proto",
        "=https",
        "--tlsv1.2",
        "--fail",
        "--silent",
        "--show-error",
        "--retry",
        "5",
        "--retry-delay",
        "20",
        "--retry-all-errors",
        "--max-time",
        "60",
        "--output",
    ]);
    args.push(file.display().to_string());
    args.push(url.to_owned());
    args
}

/// The `.deb` digests of the platforms, as `SHA256SUMS` gives them.
type Digests = Vec<(Platform, String)>;

/// The digests of the `.deb`s of `version` the stable suite holds, per platform, the problems
/// found and the text of the `amd64` index (empty when it was not read), which the check of the
/// VM payload reads again.
fn check_suite(
    args: &DesiredArgs,
    sums: &str,
    version: Version,
    tag: &str,
) -> Result<(Digests, Vec<String>, String), Error> {
    let mut digests = Vec::new();
    let mut problems = Vec::new();
    let mut amd64 = String::new();
    for platform in Platform::ALL {
        let arch = platform.architecture();
        let name = file_name(version, platform);
        let Some(digest) = repo::sums_digest(sums, &name)? else {
            problems.push(format!("{SUMS} of release {tag} lists no {name}"));
            continue;
        };
        let file = args.dir.join(format!("Packages-{arch}"));
        let url = format!("{}/dists/stable/main/binary-{arch}/Packages", args.apt_url);
        match capture(&args.curl, &curl_args(&file, &url)) {
            Ok(_) => {}
            Err(super::Error::Failed { stderr, .. }) => {
                problems.push(format!("{url} could not be read: {stderr}"));
                continue;
            }
            Err(e) => return Err(e.into()),
        }
        let text = std::fs::read_to_string(&file).map_err(|e| io_error(&file, &e))?;
        match stable_problem(&text, &name, &digest) {
            Some(problem) => problems.push(problem),
            None => digests.push((platform, digest)),
        }
        if platform == Platform::LinuxX86_64 {
            amd64 = text;
        }
    }
    Ok((digests, problems, amd64))
}

/// What is wrong with the stable `Packages` index `text` for the `.deb` `name` whose digest in
/// `SHA256SUMS` is `digest`; `None` when it lists it at that digest.
fn stable_problem(text: &str, name: &str, digest: &str) -> Option<String> {
    match repo::listed(text, &format!("{POOL_DIR}/{name}")) {
        repo::Listed::No => Some(format!(
            "the stable suite lists no {name}: the release is not promoted there"
        )),
        repo::Listed::Yes(None) => Some(format!(
            "the stable suite lists {name} with no SHA256 field"
        )),
        repo::Listed::Yes(Some(listed)) if listed != digest => Some(format!(
            "the stable suite lists {name} with sha256 {listed}, but {SUMS} lists {digest}"
        )),
        repo::Listed::Yes(Some(_)) => None,
    }
}

/// The digest of the VM payload `.deb` of `version` when `sums` lists it and the stable index
/// of `amd64`, `index` (the one [`check_suite`] read), lists it at that digest; `None` when
/// `sums` does not list it.
fn check_vm_payload(sums: &str, index: &str, version: Version) -> Result<Option<String>, Error> {
    let name = format!(
        "{VM_PAYLOAD}_{version}_{}.deb",
        Platform::LinuxX86_64.architecture()
    );
    let Some(digest) = repo::sums_digest(sums, &name)? else {
        return Ok(None);
    };
    match stable_problem(index, &name, &digest) {
        Some(problem) => Err(Error::Refused(vec![problem])),
        None => Ok(Some(digest)),
    }
}

/// Runs `release desired`: the lines to print, joined by newlines.
///
/// # Errors
/// [`Error::Usage`] for neither or both of `--version` and `--after-run`, a `--version` that is
/// not `<major>.<minor>.<patch>`, an `--after-run` that is not digits or an `--apt-url` that is
/// not an https URL without a trailing `/`; [`Error::Failed`] for a run GitHub lists in more
/// than one page, a repository with no published release or a release that is a draft or a
/// pre-release; [`Error::Refused`], with a line per problem, for a release without `SHA256SUMS`,
/// one whose sums do not list a `.deb`, or a stable suite that does not list a `.deb` with
/// the digest of the sums; [`Error::Release`] for a program that does not run or fails.
pub fn run(args: &DesiredArgs) -> Result<String, Error> {
    for (flag, url) in [
        ("--apt-url", Some(&args.apt_url)),
        ("--pkg-url", args.pkg_url.as_ref()),
    ] {
        if let Some(url) = url
            && (!url.starts_with("https://") || url.ends_with('/'))
        {
            return Err(Error::Usage(format!(
                "{flag} {url:?} is not an https URL without a trailing /"
            )));
        }
    }
    let Some(version) = chosen(args)? else {
        let lines = [
            format!(
                "run {} of {} did not publish a release ({PUBLISH_JOB} did not succeed): nothing is set",
                args.after_run, args.repo
            ),
            "set=false".to_owned(),
        ];
        if let Some(output) = &args.output {
            append_output(output, &lines[1..])?;
        }
        return Ok(lines.join("\n"));
    };
    let tag = version.tag();
    if !assets(&args.gh, &args.repo, &tag)?
        .iter()
        .any(|n| n == SUMS)
    {
        return Err(Error::Refused(vec![format!(
            "release {tag} has no {SUMS}: there are no digests to hold the stable suite to"
        )]));
    }
    std::fs::create_dir_all(&args.dir).map_err(|e| io_error(&args.dir, &e))?;
    let mut download = strings(&["release", "download", &tag, "--repo", &args.repo, "--dir"]);
    download.extend([
        args.dir.display().to_string(),
        "--pattern".to_owned(),
        SUMS.to_owned(),
    ]);
    capture(&args.gh, &download)?;
    let sums_path = args.dir.join(SUMS);
    let sums = std::fs::read_to_string(&sums_path).map_err(|e| io_error(&sums_path, &e))?;
    let (digests, problems, amd64) = check_suite(args, &sums, version, &tag)?;
    if !problems.is_empty() {
        return Err(Error::Refused(problems));
    }
    let payload = check_vm_payload(&sums, &amd64, version)?;
    let mut targets = manifest::targets(&version.to_string(), &digests);
    let mut lines = vec!["set=true".to_owned(), format!("package-version={version}")];
    let mut printed = vec![format!(
        "release {tag}: the stable suite lists js-agent {version} for each of {} architectures, each with the digest {SUMS} lists",
        digests.len()
    )];
    let mac = match &args.pkg_url {
        Some(base) => Some(mac::fetch(&args.curl, &args.dir, base, version)?),
        None => None,
    };
    if let Some(Some(package)) = &mac {
        let entry = manifest::mac_entry(&version.to_string(), &package.digest, package.bytes);
        targets = manifest::with_mac(targets, entry);
        printed.push(format!(
            "the Mac package {} is published with the digest its {SUMS} lists",
            mac::file_name(version)
        ));
    }
    lines.push(format!("targets={targets}"));
    if let Some(mac) = &mac {
        lines.push(format!("set-mac={}", mac.is_some()));
    }
    lines.push(format!("set-vm-payload={}", payload.is_some()));
    if let Some(digest) = &payload {
        printed.push(format!(
            "the stable suite lists {VM_PAYLOAD} {version} for amd64 with the digest {SUMS} lists"
        ));
        let targets = manifest::vm_payload_targets(&version.to_string(), digest);
        lines.push(format!("vm-payload-targets={targets}"));
    }
    if let Some(output) = &args.output {
        append_output(output, &lines)?;
    }
    printed.extend(lines);
    Ok(printed.join("\n"))
}
