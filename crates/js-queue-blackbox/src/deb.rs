//! The Debian packages the test's inputs are wrapped in. A buildrules `blackbox_test` puts
//! `.deb` packages onto its image (their data member's files at the paths they name, with no
//! maintainer script), and the server is released as an archive (`js-lease-server-<version>-
//! <target>.tar.gz`), not a package; so the packer (tests/bin/pack.rs) reads the server out of
//! the release's archive ([`archive_member`]) and writes it, and the Postgres the test runs,
//! into packages of their own ([`deb`]).
//!
//! A package here is an `ar` archive of `debian-binary` (`2.0`), `control.tar.gz` (the
//! `control` file) and `data.tar.gz` (the files), each tar entry owned by root with no time, as
//! `dpkg-deb` lays one out.

use std::io::{Read, Write};

use flate2::Compression;
use flate2::read::GzDecoder;
use flate2::write::GzEncoder;
use tar::{Archive, Builder, EntryType, Header};

/// Why a package or a release archive could not be made or read.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum DebError {
    /// An archive could not be read or written.
    #[error("an archive cannot be read or written: {0}")]
    Io(String),
    /// The release archive holds no regular file of that name.
    #[error("the release archive holds no file named {0}")]
    NoMember(String),
    /// An entry cannot be put into a package (its path climbs out with a `..`).
    #[error("{path} cannot be put into a package: {why}")]
    Entry {
        /// The entry's path.
        path: String,
        /// What the archive writer said.
        why: String,
    },
}

/// The [`DebError`] of a failed read or write.
fn io(err: std::io::Error) -> DebError {
    DebError::Io(err.to_string())
}

/// One entry of a package's files, its path relative to the root (`usr/bin/x`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Entry {
    /// A directory, mode 0755.
    Dir {
        /// Its path.
        path: String,
    },
    /// A regular file.
    File {
        /// Its path.
        path: String,
        /// Its permission bits.
        mode: u32,
        /// What it holds.
        bytes: Vec<u8>,
    },
    /// A symbolic link.
    Link {
        /// Its path.
        path: String,
        /// What it points to, as the link holds it.
        target: String,
    },
}

impl Entry {
    /// The entry's path.
    #[must_use]
    pub fn path(&self) -> &str {
        match self {
            Entry::Dir { path } | Entry::File { path, .. } | Entry::Link { path, .. } => path,
        }
    }
}

/// The directories that hold `path`, outermost first, each a directory entry: `a/b/c` gives
/// `a` and `a/b`, and a path of one component gives none.
#[must_use]
pub fn parents(path: &str) -> Vec<Entry> {
    let parts: Vec<&str> = path.split('/').collect();
    (1..parts.len())
        .map(|n| Entry::Dir {
            path: parts[..n].join("/"),
        })
        .collect()
}

/// What a package's `control` file says.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Control {
    /// `Package`.
    pub package: String,
    /// `Version`.
    pub version: String,
    /// `Description`, one line.
    pub description: String,
}

/// The tar archive of `entries`, in their order.
fn tar_of(entries: &[Entry]) -> Result<Vec<u8>, DebError> {
    let mut builder = Builder::new(Vec::new());
    for entry in entries {
        let mut header = Header::new_gnu();
        header.set_mtime(0);
        header.set_uid(0);
        header.set_gid(0);
        let written = match entry {
            Entry::Dir { path } => {
                header.set_entry_type(EntryType::Directory);
                header.set_mode(0o755);
                header.set_size(0);
                builder.append_data(&mut header, path, std::io::empty())
            }
            Entry::File { path, mode, bytes } => {
                header.set_entry_type(EntryType::Regular);
                header.set_mode(*mode);
                header.set_size(bytes.len() as u64);
                builder.append_data(&mut header, path, bytes.as_slice())
            }
            Entry::Link { path, target } => {
                header.set_entry_type(EntryType::Symlink);
                header.set_mode(0o777);
                header.set_size(0);
                builder.append_link(&mut header, path, target)
            }
        };
        written.map_err(|e| DebError::Entry {
            path: entry.path().to_owned(),
            why: e.to_string(),
        })?;
    }
    builder.into_inner().map_err(io)
}

/// `bytes` compressed with gzip.
fn gz(bytes: &[u8]) -> Result<Vec<u8>, DebError> {
    let mut encoder = GzEncoder::new(Vec::new(), Compression::default());
    encoder.write_all(bytes).map_err(io)?;
    encoder.finish().map_err(io)
}

/// Appends the `ar` member `name` holding `data` to `out`.
fn member(out: &mut Vec<u8>, name: &str, data: &[u8]) {
    let header = format!(
        "{name:<16}{:<12}{:<6}{:<6}{:<8}{:<10}`\n",
        0,
        0,
        0,
        "100644",
        data.len()
    );
    out.extend_from_slice(header.as_bytes());
    out.extend_from_slice(data);
    if !data.len().is_multiple_of(2) {
        out.push(b'\n');
    }
}

/// The package `control` says, of the files `entries` (their directories given before them).
///
/// # Errors
///
/// [`DebError::Entry`] for an entry whose path cannot be in an archive (one with a `..`).
pub fn deb(control: &Control, entries: &[Entry]) -> Result<Vec<u8>, DebError> {
    let text = format!(
        "Package: {}\nVersion: {}\nArchitecture: amd64\nMaintainer: komira-ai/jobscheduler\nDescription: {}\n",
        control.package, control.version, control.description
    );
    let control_file = Entry::File {
        path: "control".to_owned(),
        mode: 0o644,
        bytes: text.into_bytes(),
    };
    let control_tar = gz(&tar_of(&[control_file])?)?;
    let data_tar = gz(&tar_of(entries)?)?;
    let mut out = b"!<arch>\n".to_vec();
    member(&mut out, "debian-binary", b"2.0\n");
    member(&mut out, "control.tar.gz", &control_tar);
    member(&mut out, "data.tar.gz", &data_tar);
    Ok(out)
}

/// The regular file named `name` (its last path component) in the gzip'd tar archive `gz`:
/// the first one, wherever it is in the archive.
///
/// # Errors
///
/// [`DebError::Io`] for an archive that cannot be read, [`DebError::NoMember`] when it holds
/// no such file.
pub fn archive_member(gz: &[u8], name: &str) -> Result<Vec<u8>, DebError> {
    let mut archive = Archive::new(GzDecoder::new(gz));
    for entry in archive.entries().map_err(io)? {
        let mut entry = entry.map_err(io)?;
        let named = entry
            .path()
            .map_err(io)?
            .file_name()
            .is_some_and(|f| f == name);
        if named && entry.header().entry_type().is_file() {
            let mut bytes = Vec::new();
            entry.read_to_end(&mut bytes).map_err(io)?;
            return Ok(bytes);
        }
    }
    Err(DebError::NoMember(name.to_owned()))
}
