//! Reads a Debian package back ([`read_package`]) and checks the VM files of js-agent's amd64
//! package ([`check`]): what `cargo xtask release deb --vm` runs on the package it made.
//!
//! Nothing is unpacked to disk and no file is held in memory but the small ones the check parses
//! (the two manifests and `SHA256SUMS`): the data archive is read as a stream.

use std::collections::BTreeMap;
use std::fs::File;
use std::io::{self as stdio, BufReader, Read};
use std::path::Path;

use serde::Deserialize;

use crate::manifest::{self, KERNEL, MANIFEST, Manifest, ROOTFS};
use crate::payload::{
    self, ARCHITECTURE, DEPENDS, FIRECRACKER, JAILER, LICENSES, PACKAGE, RETIRED, STORE, SUMS,
    SUMS_CHECK, bin_manifest, hash_reader, sums,
};
use crate::{Error, io};

/// The most bytes of `control.tar.gz` that are read.
const CONTROL_MAX: u64 = 1 << 20;

/// The most bytes of a file the check keeps to parse.
const SMALL_MAX: u64 = 1 << 16;

/// One entry of the data archive.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Item {
    /// Its absolute path, with no `./` and no trailing slash (`/` for the archive's root).
    pub path: String,
    /// Its mode.
    pub mode: u32,
    /// Whether it is a directory; otherwise it is a regular file (anything else is refused).
    pub directory: bool,
    /// Its owner's uid and gid.
    pub owner: (u64, u64),
}

/// The control archive of a package.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Control {
    /// The `control` file.
    pub control: String,
    /// The `postinst`, when there is one.
    pub postinst: Option<String>,
}

impl Control {
    /// The value of the field `name` of the control file.
    #[must_use]
    pub fn field(&self, name: &str) -> Option<&str> {
        self.control
            .lines()
            .find_map(|line| line.strip_prefix(name)?.strip_prefix(": "))
    }
}

/// What a visit of a file of the data archive is given: the entry and a reader of its bytes.
pub type Visit<'a> = dyn FnMut(&Item, &mut dyn Read) -> Result<(), Error> + 'a;

/// A [`Error::Malformed`] of the package `deb`.
fn malformed(deb: &Path, why: impl Into<String>) -> Error {
    Error::Malformed {
        what: deb.display().to_string(),
        why: why.into(),
    }
}

/// The next `ar` member's header from `reader`: its name and length; `None` at the end.
fn next_member(reader: &mut dyn Read) -> stdio::Result<Option<(String, u64)>> {
    let mut header = [0_u8; 60];
    let mut got = 0;
    while got < header.len() {
        match reader.read(&mut header[got..])? {
            0 if got == 0 => return Ok(None),
            0 => return Err(stdio::ErrorKind::UnexpectedEof.into()),
            n => got += n,
        }
    }
    let text =
        |range: std::ops::Range<usize>| String::from_utf8_lossy(&header[range]).trim().to_owned();
    let len = text(48..58)
        .parse::<u64>()
        .ok()
        .filter(|_| header[58..60] == *b"`\n")
        .ok_or_else(|| {
            stdio::Error::new(stdio::ErrorKind::InvalidData, "not an ar member header")
        })?;
    // GNU ar ends a name with `/`; dpkg-deb writes none.
    Ok(Some((text(0..16).trim_end_matches('/').to_owned(), len)))
}

/// Skips the padding byte after a member of odd length `len`.
fn skip_pad(reader: &mut dyn Read, len: u64) -> stdio::Result<()> {
    if len % 2 == 1 {
        reader.read_exact(&mut [0_u8; 1])?;
    }
    Ok(())
}

/// The control archive's `control` and `postinst`, from its gzip-compressed tar `bytes`.
fn control_of(bytes: &[u8]) -> stdio::Result<Control> {
    let mut tar = tar::Archive::new(flate2::read::GzDecoder::new(bytes));
    let mut control = Control::default();
    for entry in tar.entries()? {
        let mut entry = entry?;
        let path = entry.path_bytes().into_owned();
        let mut text = String::new();
        match path.as_slice() {
            b"./control" => {
                entry.read_to_string(&mut text)?;
                control.control = text;
            }
            b"./postinst" => {
                entry.read_to_string(&mut text)?;
                control.postinst = Some(text);
            }
            _ => {}
        }
    }
    Ok(control)
}

/// Reads the package `deb`: `visit` is called with each entry of its data archive, in order, and
/// a reader of the entry's bytes (nothing, for a directory). Returns its control archive.
///
/// # Errors
///
/// [`Error::Malformed`] when `deb` is not a package of `debian-binary` `2.0`, `control.tar.gz` and
/// `data.tar.gz` in that order, or its data archive holds an entry that is neither a directory nor
/// a regular file; [`Error::Io`] when it cannot be read; and the errors of `visit`.
pub fn read_package(deb: &Path, visit: &mut Visit<'_>) -> Result<Control, Error> {
    let reading = || format!("read {}", deb.display());
    let file = File::open(deb).map_err(io(reading()))?;
    let mut reader = BufReader::new(file);
    let mut magic = [0_u8; 8];
    reader.read_exact(&mut magic).map_err(io(reading()))?;
    if magic != *b"!<arch>\n" {
        return Err(malformed(deb, "not an ar archive"));
    }
    let mut members = Vec::new();
    let mut control = None;
    while let Some((name, len)) = next_member(&mut reader).map_err(io(reading()))? {
        members.push(name.clone());
        let mut body = (&mut reader).take(len);
        match (members.len(), name.as_str()) {
            (1, "debian-binary") => {
                let mut text = Vec::new();
                body.read_to_end(&mut text).map_err(io(reading()))?;
                if text != b"2.0\n" {
                    return Err(malformed(deb, "debian-binary is not 2.0"));
                }
            }
            (2, "control.tar.gz") if len <= CONTROL_MAX => {
                let mut bytes = Vec::new();
                body.read_to_end(&mut bytes).map_err(io(reading()))?;
                control =
                    Some(control_of(&bytes).map_err(io(format!("{}: control.tar.gz", reading())))?);
            }
            (3, "data.tar.gz") => {
                data(deb, &mut body, visit)?;
                stdio::copy(&mut body, &mut stdio::sink()).map_err(io(reading()))?;
            }
            _ => {
                return Err(malformed(
                    deb,
                    format!(
                        "its members are {members:?}, not debian-binary, control.tar.gz (of at \
                         most {CONTROL_MAX} bytes) and data.tar.gz"
                    ),
                ));
            }
        }
        skip_pad(&mut reader, len).map_err(io(reading()))?;
    }
    match (members.len(), control) {
        (3, Some(control)) => Ok(control),
        _ => Err(malformed(
            deb,
            format!(
                "its members are {members:?}, not debian-binary, control.tar.gz and data.tar.gz"
            ),
        )),
    }
}

/// Visits each entry of the data archive read from `body`.
fn data(deb: &Path, body: &mut dyn Read, visit: &mut Visit<'_>) -> Result<(), Error> {
    let reading = || format!("read {}: data.tar.gz", deb.display());
    let mut tar = tar::Archive::new(flate2::read::GzDecoder::new(body));
    for entry in tar.entries().map_err(io(reading()))? {
        let mut entry = entry.map_err(io(reading()))?;
        let raw = String::from_utf8_lossy(&entry.path_bytes()).into_owned();
        let header = entry.header();
        let directory = match header.entry_type() {
            tar::EntryType::Directory => true,
            tar::EntryType::Regular => false,
            other => {
                return Err(malformed(
                    deb,
                    format!("data.tar.gz: {raw} is a {other:?}, not a directory or a regular file"),
                ));
            }
        };
        let owner = (
            header.uid().map_err(io(reading()))?,
            header.gid().map_err(io(reading()))?,
        );
        let path = format!("/{}", raw.trim_start_matches("./").trim_end_matches('/'));
        let item = Item {
            path,
            mode: header.mode().map_err(io(reading()))?,
            directory,
            owner,
        };
        visit(&item, &mut entry)?;
    }
    // The rest of the stream, so a truncated or corrupt gzip trailer is found.
    let mut rest = tar.into_inner();
    stdio::copy(&mut rest, &mut stdio::sink()).map_err(io(reading()))?;
    Ok(())
}

/// What [`check`] found in a package that passed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Checked {
    /// The package's version.
    pub version: String,
    /// The guest image's reference, `<name>@sha256:<digest>`.
    pub reference: String,
}

/// What the check records of a file of the data archive.
struct Seen {
    mode: u32,
    sha256: String,
    size: u64,
    /// Its bytes, when it is one of the files the check parses.
    small: Option<Vec<u8>>,
}

/// `bin/manifest.json`, as the agent reads it.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct BinManifest {
    firecracker: String,
    jailer: String,
}

/// Checks the VM files of js-agent's amd64 package `deb`: the package is [`PACKAGE`] for
/// [`ARCHITECTURE`], depends on [`DEPENDS`], conflicts with and replaces [`RETIRED`], and its
/// postinst runs [`SUMS_CHECK`]; it holds every file of [`payload::files`], with its mode, and no
/// other file in the store, beside `SHA256SUMS` or among Firecracker's licences; every entry is
/// owned by `root`; `bin/manifest.json` names the SHA-256 of `bin/firecracker` and `bin/jailer`
/// in its own form; `base` is a guest image whose manifest names each of its files by its
/// SHA-256 and size, in the manifest's own form; and `SHA256SUMS` names every store file by its
/// SHA-256. js-agent's other files are not looked at but for their owner.
///
/// # Errors
///
/// [`Error::Check`] naming every difference found, and the errors of [`read_package`].
pub fn check(deb: &Path) -> Result<Checked, Error> {
    let mut seen: BTreeMap<String, Seen> = BTreeMap::new();
    let mut wrong = Vec::new();
    let parsed = [
        format!("{STORE}/bin/{MANIFEST}"),
        format!("{STORE}/base/{MANIFEST}"),
        SUMS.to_owned(),
    ];
    let control = read_package(deb, &mut |item, reader| {
        if item.owner != (0, 0) {
            wrong.push(format!(
                "{} is owned by {}:{}, not root",
                item.path, item.owner.0, item.owner.1
            ));
        }
        if item.directory {
            return Ok(());
        }
        let reading = || format!("read {}: {}", deb.display(), item.path);
        let (sha256, size, small) = match parsed.contains(&item.path) {
            true => {
                let mut bytes = Vec::new();
                reader
                    .take(SMALL_MAX)
                    .read_to_end(&mut bytes)
                    .map_err(io(reading()))?;
                (manifest::sha256(&bytes), bytes.len() as u64, Some(bytes))
            }
            false => {
                let (sha256, size) = hash_reader(reader).map_err(io(reading()))?;
                (sha256, size, None)
            }
        };
        seen.insert(
            item.path.clone(),
            Seen {
                mode: item.mode,
                sha256,
                size,
                small,
            },
        );
        Ok(())
    })?;
    check_control(&control, &mut wrong);
    check_files(&seen, &mut wrong);
    let reference = check_store(&seen, &mut wrong);
    match (wrong.is_empty(), reference) {
        (true, Some(reference)) => Ok(Checked {
            version: control.field("Version").unwrap_or_default().to_owned(),
            reference,
        }),
        _ => Err(Error::Check(format!(
            "{}: {}",
            deb.display(),
            wrong.join("; ")
        ))),
    }
}

/// Whether the control field `value`, a comma-separated list, names the package `name` as one of
/// its items (alone, or as one alternative of an item).
fn names(value: Option<&str>, name: &str) -> bool {
    value.is_some_and(|value| {
        value
            .split([',', '|'])
            .any(|item| item.split_whitespace().next() == Some(name))
    })
}

/// The control file names js-agent for amd64, depends on [`DEPENDS`], conflicts with and replaces
/// [`RETIRED`], and the postinst checks the store.
fn check_control(control: &Control, wrong: &mut Vec<String>) {
    for (field, want) in [("Package", PACKAGE), ("Architecture", ARCHITECTURE)] {
        let got = control.field(field);
        if got != Some(want) {
            wrong.push(format!("control: {field} is {got:?}, not {want:?}"));
        }
    }
    match control.field("Version") {
        Some(version) if payload::is_version(version) => {}
        got => wrong.push(format!("control: Version is {got:?}, not a Debian version")),
    }
    for (field, want) in [
        ("Depends", DEPENDS),
        ("Conflicts", RETIRED),
        ("Replaces", RETIRED),
    ] {
        let got = control.field(field);
        if !names(got, want) {
            wrong.push(format!(
                "control: {field} is {got:?}, which does not name {want}"
            ));
        }
    }
    let checks = control
        .postinst
        .as_deref()
        .is_some_and(|text| text.lines().any(|line| line.trim() == SUMS_CHECK));
    if !checks {
        wrong.push(format!("postinst does not run `{SUMS_CHECK}`"));
    }
}

/// The directories only the VM files are in: a file the package holds there must be one of them.
fn vm_only(path: &str) -> bool {
    let sums_dir = SUMS.rsplit_once('/').map_or(SUMS, |(dir, _)| dir);
    [STORE, sums_dir, LICENSES].iter().any(|dir| {
        path.strip_prefix(dir)
            .is_some_and(|rest| rest.starts_with('/'))
    })
}

/// The package holds every file of [`payload::files`], with its mode, and no other file where
/// only they are.
fn check_files(seen: &BTreeMap<String, Seen>, wrong: &mut Vec<String>) {
    let want: BTreeMap<String, u32> = payload::files()
        .into_iter()
        .map(|file| (file.path, file.mode))
        .collect();
    for (path, mode) in &want {
        match seen.get(path) {
            None => wrong.push(format!("it has no {path}")),
            Some(file) if file.mode != *mode => {
                wrong.push(format!("{path} has mode {:o}, not {mode:o}", file.mode))
            }
            Some(_) => {}
        }
    }
    let extra = seen
        .keys()
        .filter(|path| vm_only(path) && !want.contains_key(*path));
    for path in extra {
        wrong.push(format!("it holds {path}, which is not one of the VM files"));
    }
}

/// The bytes of the store file `path` (relative to the store), when the package holds it whole.
fn small<'a>(seen: &'a BTreeMap<String, Seen>, path: &str) -> Option<&'a [u8]> {
    seen.get(&format!("{STORE}/{path}"))?.small.as_deref()
}

/// The SHA-256 of the store file `path` (relative to the store).
fn sha_of<'a>(seen: &'a BTreeMap<String, Seen>, path: &str) -> Option<&'a str> {
    seen.get(&format!("{STORE}/{path}"))
        .map(|file| file.sha256.as_str())
}

/// The manifests and `SHA256SUMS` agree with the files; returns the image's reference.
fn check_store(seen: &BTreeMap<String, Seen>, wrong: &mut Vec<String>) -> Option<String> {
    let bin = format!("bin/{MANIFEST}");
    if let Some(bytes) = small(seen, &bin) {
        match serde_json::from_slice::<BinManifest>(bytes) {
            Err(why) => wrong.push(format!("{bin} is not the binaries' manifest: {why}")),
            Ok(named) => {
                for (name, hash) in [(FIRECRACKER, &named.firecracker), (JAILER, &named.jailer)] {
                    let real = sha_of(seen, &format!("bin/{name}"));
                    if real.is_some_and(|real| real != hash.as_str()) {
                        wrong.push(format!(
                            "bin/{name}: {bin} says sha256 {hash}, the file is {}",
                            real.unwrap_or_default()
                        ));
                    }
                }
                if bytes != bin_manifest(&named.firecracker, &named.jailer) {
                    wrong.push(format!("{bin} is not in the package's form"));
                }
            }
        }
    }
    let base = format!("base/{MANIFEST}");
    let reference = small(seen, &base).and_then(|bytes| image(seen, bytes, wrong));
    let digests: Vec<(String, String)> = payload::store_files()
        .into_iter()
        .filter_map(|(path, _)| Some((path.clone(), sha_of(seen, &path)?.to_owned())))
        .collect();
    let listed = seen.get(SUMS).and_then(|file| file.small.as_deref());
    if listed.is_some_and(|listed| listed != sums(&digests).as_bytes()) {
        wrong.push(format!(
            "{SUMS} does not name every store file by its SHA-256"
        ));
    }
    reference
}

/// Checks the image's manifest `bytes` against the files of `base`; returns the reference.
fn image(seen: &BTreeMap<String, Seen>, bytes: &[u8], wrong: &mut Vec<String>) -> Option<String> {
    let base = format!("base/{MANIFEST}");
    let named: Manifest = match serde_json::from_slice(bytes) {
        Ok(named) => named,
        Err(why) => {
            wrong.push(format!("{base} is not an image manifest: {why}"));
            return None;
        }
    };
    let mut real = BTreeMap::new();
    for name in [ROOTFS, KERNEL] {
        if let Some(file) = seen.get(&format!("{STORE}/base/{name}")) {
            real.insert(
                name.to_owned(),
                manifest::Entry {
                    sha256: file.sha256.clone(),
                    size: file.size,
                },
            );
        }
    }
    if named.files != real {
        wrong.push(format!(
            "{base} names {:?}, the files are {real:?}",
            named.files
        ));
    }
    if named.bytes() != bytes {
        wrong.push(format!("{base} is not in the manifest's own form"));
    }
    Some(manifest::reference(&named.name, bytes))
}

#[cfg(test)]
#[path = "payload_read_tests.rs"]
mod tests;
