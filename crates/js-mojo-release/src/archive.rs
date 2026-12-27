//! Reads the release archive, a gzip'd tar, from memory.

use crate::Error;
use flate2::read::GzDecoder;
use std::collections::BTreeMap;
use std::io::Read;
use tar::EntryType;

/// A regular file of the archive.
#[derive(Debug, PartialEq, Eq)]
pub struct File {
    /// The permission bits the archive records.
    pub mode: u32,
    /// The file's contents.
    pub bytes: Vec<u8>,
}

/// The regular files of an archive by their path under the archive's top directory.
pub type Files = BTreeMap<String, File>;

/// Reads the regular files of `archive` (the bytes of a gzip'd tar) that sit under the top
/// directory `dir`, with a problem line for every entry that does not belong: one outside `dir`,
/// one with a `.` or `..` component, and one that is neither a regular file nor a directory
/// (symlinks, hard links and devices, which an archive that has to stand alone does not hold).
pub fn read(archive: &[u8], dir: &str) -> Result<(Files, Vec<String>), Error> {
    let mut archive = tar::Archive::new(GzDecoder::new(archive));
    let mut files = Files::new();
    let mut problems = Vec::new();
    // `entries` fails only for an archive already partly read, so its error arm cannot happen;
    // a failure of the stream shows in the first entry.
    for entry in archive.entries().into_iter().flatten() {
        let mut entry = entry?;
        let name = String::from_utf8_lossy(&entry.path_bytes()).into_owned();
        let mode = entry.header().mode()?;
        match place(&name, dir, entry.header().entry_type()) {
            Err(problem) => problems.push(problem),
            Ok(None) => {}
            Ok(Some(rel)) => {
                let mut bytes = Vec::new();
                entry.read_to_end(&mut bytes)?;
                files.insert(rel, File { mode, bytes });
            }
        }
    }
    Ok((files, problems))
}

/// Where an entry goes: its path under `dir` for a regular file, nothing for a directory, and
/// the problem line for an entry that does not belong.
fn place(name: &str, dir: &str, kind: EntryType) -> Result<Option<String>, String> {
    if !(kind.is_file() || kind.is_dir()) {
        return Err(format!(
            "{name}: is a {kind:?}, not a regular file or a directory"
        ));
    }
    let rel = name
        .trim_end_matches('/')
        .strip_prefix(dir)
        .and_then(|rest| {
            // The top directory itself is an entry only as a directory.
            rest.strip_prefix('/')
                .or_else(|| (rest.is_empty() && kind.is_dir()).then_some(rest))
        })
        .ok_or_else(|| format!("{name}: is outside {dir}/"))?;
    if rel.split('/').any(|part| [".", ".."].contains(&part)) {
        return Err(format!("{name}: has a . or .. component"));
    }
    Ok(kind.is_file().then(|| rel.to_owned()))
}

#[cfg(test)]
mod tests {
    use super::{File, read};
    use flate2::Compression;
    use flate2::write::GzEncoder;
    use std::io::Write;
    use tar::{EntryType, Header};

    /// One 512-byte tar header block for `name`, with `edit` applied before the checksum.
    fn block(name: &[u8], kind: EntryType, mode: u32, size: u64, edit: fn(&mut Header)) -> Vec<u8> {
        let mut header = Header::new_gnu();
        header.as_old_mut().name[..name.len()].copy_from_slice(name);
        header.set_entry_type(kind);
        header.set_mode(mode);
        header.set_size(size);
        edit(&mut header);
        header.set_cksum();
        header.as_bytes().to_vec()
    }

    fn keep(_: &mut Header) {}

    /// A file entry: its header block, then the contents padded to a block.
    fn file(name: &str, mode: u32, body: &[u8]) -> Vec<u8> {
        let mut out = block(
            name.as_bytes(),
            EntryType::Regular,
            mode,
            body.len() as u64,
            keep,
        );
        out.extend_from_slice(body);
        out.resize(512 + body.len().div_ceil(512) * 512, 0);
        out
    }

    /// An entry of `kind` with no contents.
    fn bare(name: &str, kind: EntryType) -> Vec<u8> {
        block(name.as_bytes(), kind, 0o755, 0, keep)
    }

    /// The tar made of `entries`, closed by the two empty blocks, gzip'd.
    fn archive(entries: &[Vec<u8>]) -> Vec<u8> {
        let mut tar = entries.concat();
        tar.extend_from_slice(&[0u8; 1024]);
        gzip(&tar)
    }

    fn gzip(tar: &[u8]) -> Vec<u8> {
        let mut gz = GzEncoder::new(Vec::new(), Compression::fast());
        gz.write_all(tar).unwrap();
        gz.finish().unwrap()
    }

    /// Files come back by their path under the top directory with their modes and bytes, and
    /// the directory entries, with or without a trailing slash, are accepted and dropped.
    #[test]
    fn reads_regular_files_under_the_top_directory() {
        let bytes = archive(&[
            bare("js-1.0.0", EntryType::Directory),
            bare("js-1.0.0/bin/", EntryType::Directory),
            file("js-1.0.0/bin/js", 0o755, b"program"),
            file("js-1.0.0/VERSION", 0o644, b"version=1.0.0\n"),
        ]);
        let (files, problems) = read(&bytes, "js-1.0.0").unwrap();
        assert_eq!(problems, Vec::<String>::new());
        assert_eq!(files.len(), 2);
        assert_eq!(
            files["bin/js"],
            File {
                mode: 0o755,
                bytes: b"program".to_vec()
            }
        );
        assert_eq!(files["VERSION"].bytes, b"version=1.0.0\n");
    }

    /// An entry outside the top directory, one whose first component only starts like it, an
    /// absolute path, and a file in the top directory's place are each a problem, and none of
    /// them is kept.
    #[test]
    fn refuses_entries_outside_the_top_directory() {
        let bytes = archive(&[
            file("other/x", 0o644, b""),
            file("js-1.0.0x/y", 0o644, b""),
            file("/js-1.0.0/bin/js", 0o755, b""),
            file("js-1.0.0", 0o644, b""),
        ]);
        let (files, problems) = read(&bytes, "js-1.0.0").unwrap();
        assert!(files.is_empty());
        assert_eq!(
            problems,
            [
                "other/x: is outside js-1.0.0/",
                "js-1.0.0x/y: is outside js-1.0.0/",
                "/js-1.0.0/bin/js: is outside js-1.0.0/",
                "js-1.0.0: is outside js-1.0.0/",
            ]
        );
    }

    /// A `..` or `.` component is a problem even under the top directory.
    #[test]
    fn refuses_dot_and_dot_dot_components() {
        let bytes = archive(&[
            file("js-1.0.0/../evil", 0o644, b""),
            file("js-1.0.0/lib/./x", 0o644, b""),
        ]);
        let (files, problems) = read(&bytes, "js-1.0.0").unwrap();
        assert!(files.is_empty());
        assert_eq!(
            problems,
            [
                "js-1.0.0/../evil: has a . or .. component",
                "js-1.0.0/lib/./x: has a . or .. component",
            ]
        );
    }

    /// Symlinks, hard links and devices are problems, named by their kind.
    #[test]
    fn refuses_links_and_devices() {
        let bytes = archive(&[
            bare("js-1.0.0/a", EntryType::Symlink),
            bare("js-1.0.0/b", EntryType::Link),
            bare("js-1.0.0/c", EntryType::Char),
        ]);
        let (files, problems) = read(&bytes, "js-1.0.0").unwrap();
        assert!(files.is_empty());
        assert_eq!(
            problems,
            [
                "js-1.0.0/a: is a Symlink, not a regular file or a directory",
                "js-1.0.0/b: is a Link, not a regular file or a directory",
                "js-1.0.0/c: is a Char, not a regular file or a directory",
            ]
        );
    }

    /// Bytes that are not gzip are an archive error.
    #[test]
    fn refuses_bytes_that_are_not_gzip() {
        let error = read(b"this is not an archive", "js-1.0.0").unwrap_err();
        assert!(
            error
                .to_string()
                .starts_with("the archive cannot be read: "),
            "{error}"
        );
    }

    /// A header whose mode is not octal is an archive error.
    #[test]
    fn refuses_an_entry_whose_mode_is_not_a_number() {
        let mut tar = block(b"js-1.0.0/x", EntryType::Regular, 0, 0, |h| {
            h.as_old_mut().mode = *b"zzzzzzz\0";
        });
        tar.extend_from_slice(&[0u8; 1024]);
        let error = read(&gzip(&tar), "js-1.0.0").unwrap_err();
        assert!(
            error
                .to_string()
                .starts_with("the archive cannot be read: "),
            "{error}"
        );
    }

    /// An entry whose contents stop before its recorded size is an archive error.
    #[test]
    fn refuses_an_entry_cut_short() {
        let mut tar = block(b"js-1.0.0/x", EntryType::Regular, 0o644, 1000, keep);
        tar.extend_from_slice(&[7u8; 10]);
        let error = read(&gzip(&tar), "js-1.0.0").unwrap_err();
        assert!(
            error
                .to_string()
                .starts_with("the archive cannot be read: "),
            "{error}"
        );
    }
}
