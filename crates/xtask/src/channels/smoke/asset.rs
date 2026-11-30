//! The published assets of one release, as `channels install-smoke` takes them: which release the
//! directory holds, that every file the run installs is the one `SHA256SUMS` lists, what the
//! js-agent `.deb` declares for the directories a job's ids walk down, and the archives unpacked.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use flate2::read::GzDecoder;

use super::super::sums::{self, SUMS};
use super::super::{Error, is_plain_version};
use super::Platform;
use crate::fetch::Sha256;

/// The package's tmpfiles.d file: the one boot applies (`packaging/js-agent/deb/tmpfiles.conf`).
pub const TMPFILES: &str = "/usr/lib/tmpfiles.d/js-agent-crun.conf";

/// The directories a crun job's ids walk down to the run directory below the scratch root,
/// which the package's tmpfiles file declares: each must let others search it (`o+x`).
pub const WALK: [&str; 3] = [
    "/var/lib/js-agent",
    "/var/lib/js-agent/scratch",
    "/var/lib/js-agent/scratch/runs",
];

/// The release the assets are of: the version in the name of the js-agent archive of the
/// platform's target that `SHA256SUMS` lists, the one such name.
///
/// # Errors
/// [`Error::Spawn`] or [`Error::Refused`] for a sums file that cannot be read or is off its form,
/// [`Error::Failed`] when it names no such archive, or more than one.
pub fn version(assets: &Path, platform: Platform) -> Result<String, Error> {
    let lines = sums::read_sums(&assets.join(SUMS))?;
    let suffix = format!("-{}.tar.gz", platform.target());
    let found: Vec<&str> = lines
        .iter()
        .filter_map(|line| line.name.strip_prefix("js-agent-")?.strip_suffix(&suffix))
        .filter(|version| is_plain_version(version))
        .collect();
    match found[..] {
        [version] => Ok(version.to_owned()),
        _ => Err(Error::Failed(format!(
            "{SUMS} names {} js-agent archives for {}, not one: {found:?}",
            found.len(),
            platform.target()
        ))),
    }
}

/// The files of release `version` the run installs on `platform`, by name: the agent (the `.deb`
/// on Linux, the archive on macOS), the client, and the lease server unless one is given.
#[must_use]
pub fn needed(version: &str, platform: Platform, own_server: bool) -> Vec<String> {
    let target = platform.target();
    let mut names = vec![match platform.deb_arch() {
        Some(arch) => format!("js-agent_{version}_{arch}.deb"),
        None => format!("js-agent-{version}-{target}.tar.gz"),
    }];
    names.push(format!("js-{version}-{target}.tar.gz"));
    if !own_server {
        names.push(format!("js-lease-server-{version}-{target}.tar.gz"));
    }
    names
}

/// Each of `names` is in `assets` with the digest `SHA256SUMS` gives it.
///
/// # Errors
/// [`Error::Refused`] with one line per file that the sums file does not list, that is not
/// there, or whose bytes differ.
pub fn verify(assets: &Path, names: &[String]) -> Result<(), Error> {
    let lines = sums::read_sums(&assets.join(SUMS))?;
    let listed: BTreeMap<&str, &Sha256> = lines
        .iter()
        .map(|line| (line.name.as_str(), &line.sha256))
        .collect();
    let problems: Vec<String> = names
        .iter()
        .filter_map(|name| {
            let Some(want) = listed.get(name.as_str()) else {
                return Some(format!("{name}: not listed in {SUMS}"));
            };
            match std::fs::read(assets.join(name)) {
                Ok(bytes) if Sha256::of(&bytes) == **want => None,
                Ok(bytes) => Some(format!(
                    "{name}: sha256 {}, {SUMS} says {want}",
                    Sha256::of(&bytes)
                )),
                Err(e) => Some(format!("{name}: {e}")),
            }
        })
        .collect();
    if problems.is_empty() {
        Ok(())
    } else {
        Err(Error::Refused(problems))
    }
}

/// The `d` lines of a tmpfiles.d file: each path with the mode of the first line that names it
/// (systemd-tmpfiles applies the first and ignores the rest). A mode that is not octal is `None`.
#[must_use]
pub fn directories(text: &str) -> BTreeMap<String, Option<u32>> {
    let mut found = BTreeMap::new();
    for line in text.lines() {
        let fields: Vec<&str> = line.split_whitespace().collect();
        if let ["d", path, mode, ..] = fields[..] {
            found
                .entry(path.to_owned())
                .or_insert_with(|| u32::from_str_radix(mode, 8).ok());
        }
    }
    found
}

/// Whether a directory of `mode` lets others search it.
#[must_use]
pub const fn searchable(mode: u32) -> bool {
    mode & 0o001 != 0
}

/// What the package's tmpfiles file (`text`) gets wrong about [`WALK`]: one line per directory it
/// does not declare, or declares with a mode the job's ids cannot search through.
#[must_use]
pub fn walk_problems(text: &str) -> Vec<String> {
    let declared = directories(text);
    WALK.iter()
        .filter_map(|path| match declared.get(*path) {
            Some(Some(mode)) if searchable(*mode) => None,
            Some(Some(mode)) => Some(format!(
                "{TMPFILES} gives {path} mode {mode:04o}: a job's ids cannot search it on the way to the run directory (others need x)"
            )),
            Some(None) => Some(format!("{TMPFILES} gives {path} a mode that is not octal")),
            None => Some(format!("{TMPFILES} does not declare {path}")),
        })
        .collect()
}

/// The package at `deb` holds a tmpfiles file that lets a job's ids walk to its run directory.
///
/// # Errors
/// [`Error::Spawn`] for a package that cannot be read, [`Error::Failed`] for one that is not a
/// package or has no tmpfiles file, [`Error::Refused`] with [`walk_problems`].
pub fn check_deb(deb: &Path) -> Result<(), Error> {
    let bytes = std::fs::read(deb).map_err(Error::spawn(format!("read {}", deb.display())))?;
    let text = super::super::apt::deb::data_file_of(&bytes, TMPFILES)?;
    let problems = walk_problems(&text);
    if problems.is_empty() {
        Ok(())
    } else {
        Err(Error::Refused(problems))
    }
}

/// Unpacks the `.tar.gz` at `archive` into `into`: the release's archives each hold one
/// directory named like the archive without `.tar.gz`. That directory.
///
/// # Errors
/// [`Error::Spawn`] for an archive that cannot be read or unpacked.
pub fn unpack(archive: &Path, into: &Path) -> Result<PathBuf, Error> {
    let what = || format!("unpack {}", archive.display());
    let file = std::fs::File::open(archive).map_err(Error::spawn(what()))?;
    tar::Archive::new(GzDecoder::new(file))
        .unpack(into)
        .map_err(Error::spawn(what()))?;
    let name = archive
        .file_name()
        .and_then(|name| name.to_str())
        .and_then(|name| name.strip_suffix(".tar.gz"))
        .unwrap_or_default();
    Ok(into.join(name))
}

#[cfg(test)]
pub(crate) mod tests;
