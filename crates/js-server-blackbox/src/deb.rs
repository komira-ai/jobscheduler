//! A gzip'd tarball written again as a Debian package, which a `blackbox_test` unpacks onto the
//! farm's base image (buildrules' runner reads a Debian package's data member and nothing else).
//! The released js-lease-server is published as such a tarball, and so is the Postgres the
//! restart test stores in.
//!
//! The package is an `ar` archive of `debian-binary`, `control.tar.gz` and `data.tar.gz`. Its
//! data holds every entry of the tarball under `prefix`, with the tarball's first `strip` path
//! parts dropped (an entry with none left, the tarball's top directory, is dropped too): each
//! directory, each file with its mode, and each symbolic link as it is. A hard link becomes a
//! copy of the file it names, which an earlier entry must be: the runner unpacks no hard link.
//! An entry that would land outside the prefix (an absolute path, a `..`, a link to an absolute
//! path) is refused, and so is any other kind of entry. Every entry is owned by `root` and
//! dated [`MTIME`], so the same tarball gives the same package.

use std::collections::BTreeMap;
use std::io::{Read, Write};
use std::path::{Component, Path, PathBuf};

use flate2::Compression;
use flate2::read::GzDecoder;
use flate2::write::GzEncoder;
use tar::{Archive, Builder, EntryType, Header};

/// The time of every entry and member: 2026-09-01T00:00:00Z.
pub const MTIME: u64 = 1_788_220_800;

/// An entry of the package's data, in the tarball's order.
enum Entry {
    Directory { mode: u32 },
    File { mode: u32, bytes: Vec<u8> },
    Link { target: PathBuf },
}

/// The Debian package `package` (its control file's name) of the gzip'd tarball `tarball`, its
/// entries under `prefix` with their first `strip` path parts dropped.
///
/// # Errors
///
/// One line naming the entry, or the read, that failed.
pub fn repack(
    tarball: &[u8],
    strip: usize,
    prefix: &str,
    package: &str,
) -> Result<Vec<u8>, String> {
    let entries = read(tarball, strip)?;
    let data = gzip(&data_tar(&entries, Path::new(prefix))?)?;
    let control = format!(
        "Package: {package}\nVersion: 0\nArchitecture: amd64\nMaintainer: komira-ai <noreply@komira.com>\nDescription: {package}, unpacked by a black-box test\n"
    );
    let mut tar = Builder::new(Vec::new());
    let mut header = header(EntryType::Regular, 0o644, control.len() as u64);
    tar.append_data(&mut header, "./control", control.as_bytes())
        .map_err(|e| format!("the control member: {e}"))?;
    let control = gzip(
        &tar.into_inner()
            .map_err(|e| format!("the control member: {e}"))?,
    )?;
    let mut ar = b"!<arch>\n".to_vec();
    for (name, bytes) in [
        ("debian-binary", &b"2.0\n"[..]),
        ("control.tar.gz", &control),
        ("data.tar.gz", &data),
    ] {
        member(&mut ar, name, bytes);
    }
    Ok(ar)
}

/// The entries of the tarball, by their path below the prefix, in order.
fn read(tarball: &[u8], strip: usize) -> Result<Vec<(PathBuf, Entry)>, String> {
    let mut archive = Archive::new(GzDecoder::new(tarball));
    let mut out: Vec<(PathBuf, Entry)> = Vec::new();
    let mut files: BTreeMap<PathBuf, (u32, Vec<u8>)> = BTreeMap::new();
    let entries = archive.entries().map_err(|e| format!("the tarball: {e}"))?;
    for entry in entries {
        let mut entry = entry.map_err(|e| format!("the tarball: {e}"))?;
        let raw = entry
            .path()
            .map_err(|e| format!("an entry's path: {e}"))?
            .into_owned();
        let kind = entry.header().entry_type();
        let Some(path) = below(&raw, strip)? else {
            continue;
        };
        let mode = entry.header().mode().unwrap_or(0o644) & 0o777;
        let item = match kind {
            EntryType::Directory => Entry::Directory { mode },
            EntryType::Regular => {
                let mut bytes = Vec::new();
                entry
                    .read_to_end(&mut bytes)
                    .map_err(|e| format!("{}: {e}", raw.display()))?;
                files.insert(path.clone(), (mode, bytes.clone()));
                Entry::File { mode, bytes }
            }
            EntryType::Symlink => {
                let target = link_of(&entry, &raw)?;
                if target.has_root() {
                    return Err(format!(
                        "{}: a link to the absolute path {}",
                        raw.display(),
                        target.display()
                    ));
                }
                Entry::Link { target }
            }
            EntryType::Link => {
                let named = link_of(&entry, &raw)?;
                let source = below(&named, strip)?.unwrap_or_default();
                let (mode, bytes) = files.get(&source).cloned().ok_or_else(|| {
                    format!(
                        "{}: a hard link to {}, which no file before it is",
                        raw.display(),
                        named.display()
                    )
                })?;
                files.insert(path.clone(), (mode, bytes.clone()));
                Entry::File { mode, bytes }
            }
            other => {
                return Err(format!(
                    "{}: an entry of a kind not unpacked ({other:?})",
                    raw.display()
                ));
            }
        };
        out.push((path, item));
    }
    Ok(out)
}

/// The target an entry of a link names.
fn link_of<R: Read>(entry: &tar::Entry<'_, R>, raw: &Path) -> Result<PathBuf, String> {
    entry
        .link_name()
        .map_err(|e| format!("{}: {e}", raw.display()))?
        .map(std::borrow::Cow::into_owned)
        .ok_or_else(|| format!("{}: a link that names nothing", raw.display()))
}

/// `path` with its first `strip` parts dropped: `None` when none is left.
///
/// # Errors
///
/// One line for a path that is absolute or climbs with `..`.
fn below(path: &Path, strip: usize) -> Result<Option<PathBuf>, String> {
    let mut parts = Vec::new();
    for part in path.components() {
        match part {
            Component::Normal(name) => parts.push(name),
            Component::CurDir => {}
            _ => return Err(format!("{}: a path outside the package", path.display())),
        }
    }
    let kept: PathBuf = parts.into_iter().skip(strip).collect();
    Ok((!kept.as_os_str().is_empty()).then_some(kept))
}

/// The data member's tar: the prefix's directories, then every entry below it.
fn data_tar(entries: &[(PathBuf, Entry)], prefix: &Path) -> Result<Vec<u8>, String> {
    let mut tar = Builder::new(Vec::new());
    let mut made = PathBuf::from(".");
    for part in prefix.components() {
        made.push(part);
        let mut header = header(EntryType::Directory, 0o755, 0);
        tar.append_data(&mut header, &made, std::io::empty())
            .map_err(|e| format!("{}: {e}", made.display()))?;
    }
    for (path, entry) in entries {
        let at = made.join(path);
        let written = match entry {
            Entry::Directory { mode } => {
                let mut header = header(EntryType::Directory, *mode, 0);
                tar.append_data(&mut header, &at, std::io::empty())
            }
            Entry::File { mode, bytes } => {
                let mut header = header(EntryType::Regular, *mode, bytes.len() as u64);
                tar.append_data(&mut header, &at, bytes.as_slice())
            }
            Entry::Link { target } => {
                let mut header = header(EntryType::Symlink, 0o777, 0);
                tar.append_link(&mut header, &at, target)
            }
        };
        written.map_err(|e| format!("{}: {e}", at.display()))?;
    }
    tar.into_inner()
        .map_err(|e| format!("the data member: {e}"))
}

/// A header of `kind` owned by `root`, with `mode` and `size`, dated [`MTIME`].
fn header(kind: EntryType, mode: u32, size: u64) -> Header {
    let mut header = Header::new_gnu();
    header.set_entry_type(kind);
    header.set_mode(mode);
    header.set_size(size);
    header.set_uid(0);
    header.set_gid(0);
    header.set_mtime(MTIME);
    header
}

/// `bytes` gzip'd.
fn gzip(bytes: &[u8]) -> Result<Vec<u8>, String> {
    let mut out = GzEncoder::new(Vec::new(), Compression::default());
    out.write_all(bytes).map_err(|e| format!("gzip: {e}"))?;
    out.finish().map_err(|e| format!("gzip: {e}"))
}

/// Appends the `ar` member `name` holding `bytes` to `ar`: a 60-byte header (the name, the time,
/// owner and group 0, mode 644, the size), the bytes, and a newline when they are of odd length.
fn member(ar: &mut Vec<u8>, name: &str, bytes: &[u8]) {
    let size = bytes.len();
    let head = format!("{name:<16}{MTIME:<12}0     0     100644  {size:<10}`\n");
    ar.extend_from_slice(head.as_bytes());
    ar.extend_from_slice(bytes);
    ar.extend(std::iter::repeat_n(b'\n', size % 2));
}
