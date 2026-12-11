//! The Linux VM payload: the Debian package `js-vm-payload_<version>_amd64.deb` that holds what a
//! Linux host's VM backend runs on (docs/design/vm-leases-linux.md, sections 1.4, 2.2 and 2.7;
//! packaging/js-vm-payload/README.md). [`build`] writes it; [`crate::payload_read::check`]
//! reads one back.
//!
//! ```text
//! /usr/bin/js-vmm                               the driver helper, the agent's --vm-driver
//! /var/lib/js-vm/                               the VM store, the agent's --vm-store
//!     base/manifest.json, rootfs.ext4, vmlinux  the guest image (crate::manifest)
//!     bin/firecracker, bin/jailer               Firecracker's release binaries
//!     bin/manifest.json                         {"firecracker": "<sha256>", "jailer": "<sha256>"}
//! /usr/share/js-vm-payload/SHA256SUMS           the SHA-256 of every store file, for the postinst
//! /usr/share/doc/js-vm-payload/                 copyright, and Firecracker's LICENSE, NOTICE and THIRD-PARTY
//! ```
//!
//! The package holds no `runs/` and no `jail/`: the helper makes them in the store when a VM
//! starts. Every file is owned by `root`; the store's files are readable by every user, which the
//! VM user needs of the kernel and the root disk the helper links into each jail.
//!
//! The postinst ([`POSTINST`]) checks every store file against `SHA256SUMS` when the package is
//! configured, and fails the install on a difference; the agent checks the binaries against
//! `bin/manifest.json` again when it starts.
//!
//! The file is the same bytes for the same inputs: an `ar` archive of `debian-binary`,
//! `control.tar.gz` and `data.tar.gz`, every member and entry owned by `root` and dated
//! [`MTIME`], the entries sorted by path with each directory before what is in it, in gzip
//! streams with no file name and the same time. The data archive is written to a file of the
//! work directory and copied into the package, so no file of the image is held in memory.

use std::collections::BTreeSet;
use std::fs::{self, File};
use std::io::{self as stdio, BufReader, BufWriter, Read, Write};
use std::path::{Path, PathBuf};

use flate2::Compression;
use sha2::{Digest as _, Sha256};

use crate::manifest::{self, KERNEL, MANIFEST, ROOTFS};
use crate::{Error, fresh, io};

/// The package's name.
pub const NAME: &str = "js-vm-payload";

/// The package's Debian architecture: Firecracker's release and the guest image are x86_64's.
pub const ARCHITECTURE: &str = "amd64";

/// Where the package installs the driver helper: the agent's `--vm-driver`.
pub const DRIVER: &str = "/usr/bin/js-vmm";

/// Where the package installs the VM store: the agent's `--vm-store`.
pub const STORE: &str = "/var/lib/js-vm";

/// Firecracker's binary, in the store's `bin`.
pub const FIRECRACKER: &str = "firecracker";

/// The jailer, in the store's `bin`.
pub const JAILER: &str = "jailer";

/// The file of `SHA256SUMS` lines the postinst checks the store against.
pub const SUMS: &str = "/usr/share/js-vm-payload/SHA256SUMS";

/// The package's documentation directory.
pub const DOC: &str = "/usr/share/doc/js-vm-payload";

/// The files of Firecracker's release that the package carries in [`DOC`]`/firecracker`.
pub const FIRECRACKER_DOCS: [&str; 3] = ["LICENSE", "NOTICE", "THIRD-PARTY"];

/// The time of every member and entry: 2026-09-01T00:00:00Z, as the js-agent package's.
pub const MTIME: u32 = 1_788_220_800;

/// The maintainer field: the project, as a noreply address.
pub const MAINTAINER: &str = "komira-ai <noreply@komira.com>";

/// The project's home page.
pub const HOMEPAGE: &str = "https://github.com/komira-ai/jobscheduler";

/// The `Depends` field: `mkfs.ext4`, which the helper makes each run's disks with.
pub const DEPENDS: &str = "e2fsprogs";

/// The postinst: on `configure`, every store file is checked against [`SUMS`], under `DPKG_ROOT`
/// (empty unless dpkg installs into another root), and a difference fails the install.
pub const POSTINST: &str = "#!/bin/sh
# The js-vm-payload postinst: the files of the VM store must be the ones the package was built
# with. sha256sum names each file that differs, and the install fails.
set -e
if [ \"$1\" = configure ]; then
    cd \"${DPKG_ROOT:-}/var/lib/js-vm\"
    sha256sum --check --strict --quiet \"${DPKG_ROOT:-}/usr/share/js-vm-payload/SHA256SUMS\"
fi
";

/// The `copyright` file.
pub const COPYRIGHT: &str =
    "Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/
Upstream-Name: js-vm-payload
Source: https://github.com/komira-ai/jobscheduler

Files: usr/bin/js-vmm var/lib/js-vm/base/*
Copyright: komira-ai
License: Apache-2.0

Files: var/lib/js-vm/bin/firecracker var/lib/js-vm/bin/jailer
Copyright: Amazon.com, Inc. or its affiliates
License: Apache-2.0
Comment: Firecracker's release binaries, unchanged. Its LICENSE, NOTICE and THIRD-PARTY files
 are in /usr/share/doc/js-vm-payload/firecracker.

License: Apache-2.0
 On Debian systems the full text of the Apache License 2.0 is in
 /usr/share/common-licenses/Apache-2.0.
";

/// One file of the package: its absolute path and its mode.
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

/// Every file of the package, in path order.
#[must_use]
pub fn files() -> Vec<Packaged> {
    let mut all: Vec<Packaged> = store_files()
        .into_iter()
        .map(|(path, mode)| Packaged {
            path: format!("{STORE}/{path}"),
            mode,
        })
        .collect();
    let docs = FIRECRACKER_DOCS
        .iter()
        .map(|name| format!("{DOC}/firecracker/{name}"));
    let plain = [SUMS.to_owned(), format!("{DOC}/copyright")];
    all.extend(docs.chain(plain).map(|path| Packaged { path, mode: 0o644 }));
    all.push(Packaged {
        path: DRIVER.to_owned(),
        mode: 0o755,
    });
    all.sort();
    all
}

/// `js-vm-payload_<version>_amd64.deb`.
#[must_use]
pub fn file_name(version: &str) -> String {
    format!("{NAME}_{version}_{ARCHITECTURE}.deb")
}

/// Whether `version` can be the package's version: a digit, then digits, letters, `.`, `+`, `~`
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

/// What the package is made from.
#[derive(Debug, Clone)]
pub struct Inputs {
    /// The package's version.
    pub version: String,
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

/// What [`build`] put in the package.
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
#[derive(Debug, Clone)]
pub(crate) enum Content {
    /// A file on disk, read in pieces.
    Path(PathBuf),
    /// Bytes made here.
    Bytes(Vec<u8>),
}

/// One file of a package being written: path without the leading slash, mode and content.
pub(crate) type Item = (String, u32, Content);

/// The package from `inputs`, written to `out`, which must not exist.
///
/// # Errors
///
/// [`Error::Malformed`] for a version that cannot be the package's, or a release archive that
/// lacks a file the package needs; [`Error::Check`] for an image that is not one
/// ([`manifest::verify`]); [`Error::Io`] when a file cannot be read or written.
pub fn build(inputs: &Inputs, out: &Path) -> Result<Built, Error> {
    let firecracker = inputs.firecracker_version.strip_prefix('v');
    for (what, version, plain) in [
        ("--version", &inputs.version, Some(inputs.version.as_str())),
        (
            "--firecracker-version",
            &inputs.firecracker_version,
            firecracker,
        ),
    ] {
        if !plain.is_some_and(is_version) {
            return Err(Error::Malformed {
                what: format!("{what} {version:?}"),
                why: "a version is a digit, then digits, letters, '.', '+', '~' and '-'; \
                      Firecracker's starts with 'v'"
                    .to_owned(),
            });
        }
    }
    let (_, reference) = manifest::verify(&inputs.image)?;
    fresh(&inputs.work)?;
    let release = unpack_release(
        &inputs.firecracker,
        &inputs.firecracker_version,
        &inputs.work,
    )?;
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
    let mut files: Vec<Item> = store
        .into_iter()
        .map(|(path, content)| (in_store_rel(&path), 0, content))
        .collect();
    files.push((rel(SUMS), 0, Content::Bytes(sums(&digests).into_bytes())));
    files.push((
        rel(&format!("{DOC}/copyright")),
        0,
        Content::Bytes(COPYRIGHT.as_bytes().to_vec()),
    ));
    for name in FIRECRACKER_DOCS {
        files.push((
            rel(&format!("{DOC}/firecracker/{name}")),
            0,
            Content::Path(release.join(name)),
        ));
    }
    files.push((rel(DRIVER), 0, Content::Path(inputs.driver.clone())));
    let modes = files_modes();
    for file in &mut files {
        file.1 = modes.get(&file.0).copied().unwrap_or(0o644);
    }
    let control = control(&inputs.version, &inputs.firecracker_version, &built, &files)?;
    let control_entries = [
        ("./".to_owned(), 0o755, None),
        (
            "./control".to_owned(),
            0o644,
            Some(Content::Bytes(control.into_bytes())),
        ),
        (
            "./postinst".to_owned(),
            0o755,
            Some(Content::Bytes(POSTINST.as_bytes().to_vec())),
        ),
    ];
    write_package(out, &inputs.work, &control_entries, &data_entries(&files))?;
    fresh(&inputs.work)?;
    Ok(built)
}

/// A path without its leading slash.
fn rel(path: &str) -> String {
    path.trim_start_matches('/').to_owned()
}

/// A store path (relative to the store) as a package path without the leading slash.
fn in_store_rel(path: &str) -> String {
    rel(&format!("{STORE}/{path}"))
}

/// The mode of each file of [`files`], by path without the leading slash.
fn files_modes() -> std::collections::BTreeMap<String, u32> {
    files()
        .into_iter()
        .map(|file| (rel(&file.path), file.mode))
        .collect()
}

/// The SHA-256 of `content`.
fn sha256_of(content: &Content) -> Result<String, Error> {
    match content {
        Content::Path(path) => manifest::entry_of(path).map(|entry| entry.sha256),
        Content::Bytes(bytes) => Ok(manifest::sha256(bytes)),
    }
}

/// The length of `content`.
fn len_of(content: &Content) -> Result<u64, Error> {
    match content {
        Content::Path(path) => fs::metadata(path)
            .map(|meta| meta.len())
            .map_err(io(format!("read {}", path.display()))),
        Content::Bytes(bytes) => Ok(bytes.len() as u64),
    }
}

/// The `control` file.
fn control(
    version: &str,
    firecracker: &str,
    built: &Built,
    files: &[Item],
) -> Result<String, Error> {
    let mut bytes = 0_u64;
    for (_, _, content) in files {
        bytes += len_of(content)?;
    }
    Ok(format!(
        "Package: {NAME}\nVersion: {version}\nArchitecture: {ARCHITECTURE}\n\
         Maintainer: {MAINTAINER}\nInstalled-Size: {}\nDepends: {DEPENDS}\n\
         Section: admin\nPriority: optional\nHomepage: {HOMEPAGE}\n\
         Description: what js-agent runs VM leases with on Linux\n \
         The driver helper js-vmm ({DRIVER}, the agent's --vm-driver) and the VM store\n \
         ({STORE}, the agent's --vm-store): Firecracker {firecracker} and its jailer with\n \
         their manifest, and the guest image {}.\n \
         .\n \
         It starts nothing, and a host whose agent is not given both flags does not use it.\n",
        bytes.div_ceil(1024),
        built.reference,
    ))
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
    wanted.extend(FIRECRACKER_DOCS.map(|name| (format!("{dir}/{name}"), name)));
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

/// One entry of a tar: path, mode and content; a directory has none.
pub(crate) type Entry = (String, u32, Option<Content>);

/// The directories above `files` (every prefix of a path, each once) as `./a/b/` entries, and the
/// files as `./a/b/c`, sorted by path, each directory before what is in it.
pub(crate) fn data_entries(files: &[Item]) -> Vec<Entry> {
    let mut dirs = BTreeSet::new();
    for (path, _, _) in files {
        let mut end = 0;
        while let Some(slash) = path[end..].find('/') {
            end += slash;
            dirs.insert(path[..end].to_owned());
            end += 1;
        }
    }
    let mut entries: Vec<Entry> = vec![("./".to_owned(), 0o755, None)];
    entries.extend(
        dirs.into_iter()
            .map(|dir| (format!("./{dir}/"), 0o755, None)),
    );
    entries.extend(
        files
            .iter()
            .map(|(path, mode, content)| (format!("./{path}"), *mode, Some(content.clone()))),
    );
    entries.sort_by(|a, b| a.0.trim_end_matches('/').cmp(b.0.trim_end_matches('/')));
    entries
}

/// Writes the gzip-compressed tar of `entries` to `sink`, each owned by `root` and dated
/// [`MTIME`], and gives the sink back once the stream is finished.
fn tar_gz_to<W: Write>(sink: W, entries: &[Entry]) -> stdio::Result<W> {
    let gzip = flate2::GzBuilder::new()
        .mtime(MTIME)
        .write(sink, Compression::default());
    let mut tar = tar::Builder::new(gzip);
    for (path, mode, content) in entries {
        let mut header = tar_header(path, *mode)?;
        match content {
            None => {
                header.set_entry_type(tar::EntryType::Directory);
                header.set_size(0);
                header.set_cksum();
                tar.append(&header, stdio::empty())?;
            }
            Some(Content::Bytes(bytes)) => {
                header.set_entry_type(tar::EntryType::Regular);
                header.set_size(bytes.len() as u64);
                header.set_cksum();
                tar.append(&header, bytes.as_slice())?;
            }
            Some(Content::Path(from)) => {
                let file = File::open(from)?;
                header.set_entry_type(tar::EntryType::Regular);
                header.set_size(file.metadata()?.len());
                header.set_cksum();
                tar.append(&header, BufReader::new(file))?;
            }
        }
    }
    tar.into_inner()?.finish()
}

/// The ustar header of the entry `path` with `mode`, owned by root and dated [`MTIME`], before
/// its type and size. The name is written as it is, with its `./`, which `set_path` would drop.
/// Every path of the package is below the 100 bytes of the field (a test holds it to that); a
/// longer one is refused rather than cut.
fn tar_header(path: &str, mode: u32) -> stdio::Result<tar::Header> {
    let mut header = tar::Header::new_ustar();
    let name = &mut header.as_old_mut().name;
    if path.len() >= name.len() {
        return Err(stdio::Error::new(
            stdio::ErrorKind::InvalidInput,
            format!("{path}: a tar name holds fewer than {} bytes", name.len()),
        ));
    }
    name[..path.len()].copy_from_slice(path.as_bytes());
    header.set_mode(mode);
    header.set_uid(0);
    header.set_gid(0);
    header.set_username("root")?;
    header.set_groupname("root")?;
    header.set_mtime(u64::from(MTIME));
    Ok(header)
}

/// Writes the `ar` member `name` of `len` bytes read from `content` to `sink`, padded to an even
/// length.
fn member(sink: &mut dyn Write, name: &str, len: u64, content: &mut dyn Read) -> stdio::Result<()> {
    writeln!(
        sink,
        "{name:<16}{MTIME:<12}{:<6}{:<6}{:<8}{len:<10}`",
        0, 0, "100644"
    )?;
    let copied = stdio::copy(&mut content.take(len), sink)?;
    if copied != len {
        return Err(stdio::Error::new(
            stdio::ErrorKind::UnexpectedEof,
            format!("{name}: {copied} bytes of {len}"),
        ));
    }
    if len % 2 == 1 {
        sink.write_all(b"\n")?;
    }
    Ok(())
}

/// Writes the package `out` (which must not exist) of the control entries `control` and the data
/// entries `data`; the data archive is written to `<work>/data.tar.gz` first.
pub(crate) fn write_package(
    out: &Path,
    work: &Path,
    control: &[Entry],
    data: &[Entry],
) -> Result<(), Error> {
    let control_tar = tar_gz_to(Vec::new(), control).map_err(io("write control.tar.gz"))?;
    let data_tar = work.join("data.tar.gz");
    File::create_new(&data_tar)
        .and_then(|file| tar_gz_to(BufWriter::new(file), data))
        .and_then(|mut file| file.flush())
        .map_err(io(format!("write {}", data_tar.display())))?;
    let write = || -> stdio::Result<()> {
        let mut sink = BufWriter::new(File::create_new(out)?);
        sink.write_all(b"!<arch>\n")?;
        member(&mut sink, "debian-binary", 4, &mut &b"2.0\n"[..])?;
        let len = control_tar.len() as u64;
        member(
            &mut sink,
            "control.tar.gz",
            len,
            &mut control_tar.as_slice(),
        )?;
        let file = File::open(&data_tar)?;
        let len = file.metadata()?.len();
        member(&mut sink, "data.tar.gz", len, &mut BufReader::new(file))?;
        sink.flush()
    };
    write().map_err(io(format!("write {}", out.display())))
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
