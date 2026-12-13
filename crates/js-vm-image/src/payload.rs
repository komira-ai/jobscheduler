//! The Linux VM files of js-agent's amd64 package: what a Linux host's VM backend runs on
//! (docs/design/vm-leases-linux.md, sections 1.4, 2.2 and 2.7; packaging/js-agent-vm/README.md).
//! [`build`] writes them as one directory, laid out as the package installs them, which the
//! release's `cargo xtask release deb --vm <dir>` puts in js-agent's amd64 package;
//! [`crate::payload_read::check`] reads that package back.
//!
//! ```text
//! /usr/bin/js-vmm                               the driver helper, the agent's --vm-driver
//! /var/lib/js-vm/                               the VM store, the agent's --vm-store
//!     base/manifest.json, rootfs.ext4, vmlinux  the guest image (crate::manifest)
//!     bin/firecracker, bin/jailer               Firecracker's release binaries
//!     bin/manifest.json                         {"firecracker": "<sha256>", "jailer": "<sha256>"}
//! /usr/share/js-agent/vm/SHA256SUMS             the SHA-256 of every store file, for the postinst
//! /usr/share/js-agent/licenses/firecracker/    Firecracker's LICENSE, NOTICE and THIRD-PARTY
//! ```
//!
//! The files hold no `runs/` and no `jail/`: the helper makes them in the store when a VM
//! starts. The package owns every file by `root`; the store's files are readable by every user,
//! which the VM user needs of the kernel and the root disk the helper links into each jail.
//!
//! js-agent's postinst checks every store file against `SHA256SUMS` when the package is
//! configured ([`SUMS_CHECK`]), and fails the install on a difference; the agent checks the
//! binaries against `bin/manifest.json` again when it starts.
//!
//! The directory is the same bytes for the same inputs: every file is copied or written whole,
//! with the mode of [`files`]. No file of the image is held in memory.

use std::collections::BTreeSet;
use std::fs::{self, File};
use std::io::{self as stdio, BufReader, Read};
use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};

use sha2::{Digest as _, Sha256};

use crate::manifest::{self, KERNEL, MANIFEST, ROOTFS};
use crate::{Error, fresh, io};

/// The package that carries the files: js-agent's, for [`ARCHITECTURE`].
pub const PACKAGE: &str = "js-agent";

/// The Debian architecture of the package that carries the files: Firecracker's release and the
/// guest image are x86_64's.
pub const ARCHITECTURE: &str = "amd64";

/// The package that shipped the files before js-agent's did, which js-agent's package conflicts
/// with and replaces (Debian policy 7.6.2), so a host that ever had it ends with js-agent's.
pub const RETIRED: &str = "js-vm-payload";

/// Where the package installs the driver helper: the agent's `--vm-driver`.
pub const DRIVER: &str = "/usr/bin/js-vmm";

/// Where the package installs the VM store: the agent's `--vm-store`.
pub const STORE: &str = "/var/lib/js-vm";

/// Firecracker's binary, in the store's `bin`.
pub const FIRECRACKER: &str = "firecracker";

/// The jailer, in the store's `bin`.
pub const JAILER: &str = "jailer";

/// The file of `SHA256SUMS` lines the postinst checks the store against.
pub const SUMS: &str = "/usr/share/js-agent/vm/SHA256SUMS";

/// The line of js-agent's postinst that checks the store against [`SUMS`], with `$1` the root
/// dpkg installs into (`DPKG_ROOT`, empty for the host's own), run in the store. `sha256sum`
/// names each file that differs, and the install fails.
pub const SUMS_CHECK: &str =
    "sha256sum --check --strict --quiet \"$1/usr/share/js-agent/vm/SHA256SUMS\"";

/// The directory of Firecracker's licence files, which the package installs with its own data
/// and not under `/usr/share/doc`: Ubuntu's minimized images, such as the one release.yml's
/// `check-apt` installs in, keep only the `copyright` files and changelogs under `/usr/share/doc`
/// and drop every other file there.
pub const LICENSES: &str = "/usr/share/js-agent/licenses/firecracker";

/// The files of Firecracker's release that the package carries in [`LICENSES`].
pub const FIRECRACKER_LICENSES: [&str; 3] = ["LICENSE", "NOTICE", "THIRD-PARTY"];

/// What the package with the files depends on beyond js-agent's own needs: `e2fsprogs`, whose
/// `mkfs.ext4` the helper makes each run's disks with.
pub const DEPENDS: &str = "e2fsprogs";

/// One file: its absolute path and its mode.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub struct Packaged {
    /// The absolute path the package installs it at.
    pub path: String,
    /// Its mode.
    pub mode: u32,
}

/// The store's files, relative to [`STORE`], with their modes, in path order: what the agent's
/// start check and the helper read.
#[must_use]
pub fn store_files() -> Vec<(String, u32)> {
    let mut files = vec![
        (format!("base/{MANIFEST}"), 0o644),
        (format!("base/{ROOTFS}"), 0o644),
        (format!("base/{KERNEL}"), 0o644),
        (format!("bin/{FIRECRACKER}"), 0o755),
        (format!("bin/{JAILER}"), 0o755),
        (format!("bin/{MANIFEST}"), 0o644),
    ];
    files.sort();
    files
}

/// Every file, in path order.
#[must_use]
pub fn files() -> Vec<Packaged> {
    let mut all: Vec<Packaged> = store_files()
        .into_iter()
        .map(|(path, mode)| Packaged {
            path: format!("{STORE}/{path}"),
            mode,
        })
        .collect();
    let docs = FIRECRACKER_LICENSES
        .iter()
        .map(|name| format!("{LICENSES}/{name}"));
    all.extend(
        docs.chain([SUMS.to_owned()])
            .map(|path| Packaged { path, mode: 0o644 }),
    );
    all.push(Packaged {
        path: DRIVER.to_owned(),
        mode: 0o755,
    });
    all.sort();
    all
}

/// Whether `version` can be a package's version: a digit, then digits, letters, `.`, `+`, `~`
/// and `-` (Debian's upstream version, with no epoch).
#[must_use]
pub fn is_version(version: &str) -> bool {
    version.bytes().next().is_some_and(|b| b.is_ascii_digit())
        && version
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'+' | b'~' | b'-'))
}

/// `bin/manifest.json`: the SHA-256 of each binary, as the agent's start check reads it.
#[must_use]
pub fn bin_manifest(firecracker: &str, jailer: &str) -> Vec<u8> {
    format!("{{\n  \"{FIRECRACKER}\": \"{firecracker}\",\n  \"{JAILER}\": \"{jailer}\"\n}}\n")
        .into_bytes()
}

/// `SHA256SUMS` of `(path relative to the store, SHA-256)`, as `sha256sum` writes it, in path
/// order.
#[must_use]
pub fn sums(digests: &[(String, String)]) -> String {
    let mut sorted: Vec<&(String, String)> = digests.iter().collect();
    sorted.sort();
    sorted
        .iter()
        .map(|(path, sha)| format!("{sha}  {path}\n"))
        .collect()
}

/// What the files are made from.
#[derive(Debug, Clone)]
pub struct Inputs {
    /// The built `js-vmm`.
    pub driver: PathBuf,
    /// Firecracker's release archive for x86_64, `firecracker-<version>-x86_64.tgz`.
    pub firecracker: PathBuf,
    /// The release's version, as its file names spell it: `v1.18.0`.
    pub firecracker_version: String,
    /// The guest image directory (crate::manifest).
    pub image: PathBuf,
    /// A working directory, emptied first and left empty.
    pub work: PathBuf,
}

/// What [`build`] wrote.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Built {
    /// The guest image's reference, `<name>@sha256:<digest>`.
    pub reference: String,
    /// The SHA-256 of Firecracker's binary.
    pub firecracker: String,
    /// The SHA-256 of the jailer.
    pub jailer: String,
}

/// Where a file's bytes come from.
enum Content {
    /// A file on disk, copied.
    Path(PathBuf),
    /// Bytes made here.
    Bytes(Vec<u8>),
}

/// The files from `inputs`, written to the directory `out`, which must not exist (its parent
/// must), each at its path without the leading slash and with its mode.
///
/// # Errors
///
/// [`Error::Malformed`] for a Firecracker version that is not one, or a release archive that
/// lacks a file the package needs; [`Error::Check`] for an image that is not one
/// ([`manifest::verify`]); [`Error::Io`] when a file cannot be read or written, `out` included.
pub fn build(inputs: &Inputs, out: &Path) -> Result<Built, Error> {
    let version = &inputs.firecracker_version;
    if !version.strip_prefix('v').is_some_and(is_version) {
        return Err(Error::Malformed {
            what: format!("--firecracker-version {version:?}"),
            why: "Firecracker's version is 'v', then a digit, then digits, letters, '.', '+', \
                  '~' and '-'"
                .to_owned(),
        });
    }
    let (_, reference) = manifest::verify(&inputs.image)?;
    fresh(&inputs.work)?;
    let release = unpack_release(&inputs.firecracker, version, &inputs.work)?;
    let digest = |name: &str| manifest::entry_of(&release.join(name)).map(|entry| entry.sha256);
    let built = Built {
        reference,
        firecracker: digest(FIRECRACKER)?,
        jailer: digest(JAILER)?,
    };
    let mut store: Vec<(String, Content)> = vec![
        (
            format!("bin/{MANIFEST}"),
            Content::Bytes(bin_manifest(&built.firecracker, &built.jailer)),
        ),
        (
            format!("bin/{FIRECRACKER}"),
            Content::Path(release.join(FIRECRACKER)),
        ),
        (format!("bin/{JAILER}"), Content::Path(release.join(JAILER))),
    ];
    for name in [MANIFEST, ROOTFS, KERNEL] {
        store.push((
            format!("base/{name}"),
            Content::Path(inputs.image.join(name)),
        ));
    }
    let mut digests = Vec::new();
    for (path, content) in &store {
        digests.push((path.clone(), sha256_of(content)?));
    }
    let mut all: Vec<(String, Content)> = store
        .into_iter()
        .map(|(path, content)| (format!("{STORE}/{path}"), content))
        .collect();
    all.push((SUMS.to_owned(), Content::Bytes(sums(&digests).into_bytes())));
    for name in FIRECRACKER_LICENSES {
        all.push((
            format!("{LICENSES}/{name}"),
            Content::Path(release.join(name)),
        ));
    }
    all.push((DRIVER.to_owned(), Content::Path(inputs.driver.clone())));
    // Every input is opened before anything is written, so a missing one leaves no `out`.
    for (_, content) in &all {
        if let Content::Path(from) = content {
            File::open(from).map_err(io(format!("read {}", from.display())))?;
        }
    }
    fs::create_dir(out).map_err(io(format!("make {}", out.display())))?;
    let modes = files();
    for (path, content) in &all {
        let mode = modes
            .iter()
            .find(|file| file.path == *path)
            .map_or(0o644, |file| file.mode);
        write_file(&out.join(path.trim_start_matches('/')), content, mode)?;
    }
    fresh(&inputs.work)?;
    Ok(built)
}

/// Writes `content` to `to`, making its missing parents, and gives it `mode`.
fn write_file(to: &Path, content: &Content, mode: u32) -> Result<(), Error> {
    let writing = || format!("write {}", to.display());
    fs::create_dir_all(to.with_file_name("")).map_err(io(writing()))?;
    match content {
        Content::Path(from) => fs::copy(from, to)
            .map(drop)
            .map_err(io(format!("read {}", from.display())))?,
        Content::Bytes(bytes) => fs::write(to, bytes).map_err(io(writing()))?,
    }
    fs::set_permissions(to, fs::Permissions::from_mode(mode)).map_err(io(writing()))
}

/// The SHA-256 of `content`.
fn sha256_of(content: &Content) -> Result<String, Error> {
    match content {
        Content::Path(path) => manifest::entry_of(path).map(|entry| entry.sha256),
        Content::Bytes(bytes) => Ok(manifest::sha256(bytes)),
    }
}

/// Unpacks the binaries and the documents the package needs from Firecracker's release archive
/// `archive` (`release-<version>-x86_64/...`) into `<work>/release`, which is returned.
fn unpack_release(archive: &Path, version: &str, work: &Path) -> Result<PathBuf, Error> {
    let out = work.join("release");
    let what = |doing: &str| format!("{doing} {}", archive.display());
    fs::create_dir(&out).map_err(io(format!("make {}", out.display())))?;
    let dir = format!("release-{version}-x86_64");
    let mut wanted: Vec<(String, &str)> = vec![
        (format!("{dir}/firecracker-{version}-x86_64"), FIRECRACKER),
        (format!("{dir}/jailer-{version}-x86_64"), JAILER),
    ];
    wanted.extend(FIRECRACKER_LICENSES.map(|name| (format!("{dir}/{name}"), name)));
    let file = File::open(archive).map_err(io(what("open")))?;
    let mut tar = tar::Archive::new(flate2::read::GzDecoder::new(BufReader::new(file)));
    let mut found = BTreeSet::new();
    for entry in tar.entries().map_err(io(what("read")))? {
        let mut entry = entry.map_err(io(what("read")))?;
        let path = entry.path_bytes().into_owned();
        let Some((_, name)) = wanted.iter().find(|(want, _)| want.as_bytes() == path) else {
            continue;
        };
        if entry.header().entry_type() != tar::EntryType::Regular {
            return Err(Error::Malformed {
                what: archive.display().to_string(),
                why: format!("{} is not a regular file", String::from_utf8_lossy(&path)),
            });
        }
        let to = out.join(name);
        let mut sink = File::create_new(&to).map_err(io(format!("write {}", to.display())))?;
        stdio::copy(&mut entry, &mut sink).map_err(io(what("read")))?;
        found.insert(*name);
    }
    let missing: Vec<&str> = wanted
        .iter()
        .filter(|(_, name)| !found.contains(name))
        .map(|(path, _)| path.as_str())
        .collect();
    match missing.is_empty() {
        true => Ok(out),
        false => Err(Error::Malformed {
            what: archive.display().to_string(),
            why: format!("it holds no {}", missing.join(", no ")),
        }),
    }
}

/// The SHA-256 of what `reader` gives, as 64 lower-case hex digits, and its length, read in
/// pieces: the check of a package's files.
pub(crate) fn hash_reader(reader: &mut dyn Read) -> stdio::Result<(String, u64)> {
    let mut hash = Sha256::new();
    let mut buf = vec![0_u8; 1 << 20];
    let mut size = 0_u64;
    loop {
        let n = reader.read(&mut buf)?;
        if n == 0 {
            return Ok((hex::encode(hash.finalize()), size));
        }
        hash.update(&buf[..n]);
        size += n as u64;
    }
}

#[cfg(test)]
#[path = "payload_tests.rs"]
pub(crate) mod tests;
