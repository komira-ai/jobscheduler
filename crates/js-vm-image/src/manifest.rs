//! The image's manifest and digest (docs/design/vm-leases-linux.md, section 2.7).
//!
//! An image is one directory holding exactly [`KERNEL`], [`ROOTFS`] and [`MANIFEST`]. The
//! manifest names the image and each of the two files by its SHA-256 and size:
//!
//! ```json
//! {
//!   "files": {
//!     "rootfs.ext4": { "sha256": "<64 hex>", "size": 123 },
//!     "vmlinux": { "sha256": "<64 hex>", "size": 456 }
//!   },
//!   "name": "blackbox"
//! }
//! ```
//!
//! The image's digest is the SHA-256 of the manifest's bytes, and an image is named
//! `<name>@sha256:<digest>` ([`reference`]), the form a host reports in `vm.image` and a job
//! names (js-caps). [`write`] makes the directory; [`verify`] reads one back and refuses any
//! difference between the manifest and the files.

use std::collections::BTreeMap;
use std::fs;
use std::io::Read as _;
use std::path::Path;

use serde::{Deserialize, Serialize};
use sha2::{Digest as _, Sha256};

use crate::{Error, io};

/// The kernel's file name in the image.
pub const KERNEL: &str = "vmlinux";
/// The root file system's file name in the image.
pub const ROOTFS: &str = "rootfs.ext4";
/// The manifest's file name in the image.
pub const MANIFEST: &str = "manifest.json";

/// One file of the image, as the manifest names it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Entry {
    /// The SHA-256 of the file's bytes, 64 lower-case hex digits.
    pub sha256: String,
    /// The file's length in bytes.
    pub size: u64,
}

/// The manifest.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Manifest {
    /// The image's files by name: [`KERNEL`] and [`ROOTFS`].
    pub files: BTreeMap<String, Entry>,
    /// The image's name: the `<name>` of `<name>@sha256:<digest>`.
    pub name: String,
}

impl Manifest {
    /// The manifest's bytes: its JSON, keys in order, indented, with a final newline. The same
    /// manifest always gives the same bytes, so the same files give the same digest.
    #[must_use]
    pub fn bytes(&self) -> Vec<u8> {
        let mut out = serde_json::to_vec_pretty(&serde_json::json!({
            "files": self.files,
            "name": self.name,
        }))
        .unwrap_or_default();
        out.push(b'\n');
        out
    }
}

/// The SHA-256 of `bytes`, as 64 lower-case hex digits.
#[must_use]
pub fn sha256(bytes: &[u8]) -> String {
    hex::encode(Sha256::digest(bytes))
}

/// The SHA-256 and size of the file at `path`, read in pieces.
///
/// # Errors
///
/// [`Error::Io`] when the file cannot be opened or read.
pub fn entry_of(path: &Path) -> Result<Entry, Error> {
    let what = || format!("read {}", path.display());
    let mut file = fs::File::open(path).map_err(io(what()))?;
    let mut hash = Sha256::new();
    let mut buf = vec![0_u8; 1 << 20];
    let mut size = 0_u64;
    loop {
        let n = file.read(&mut buf).map_err(io(what()))?;
        if n == 0 {
            break;
        }
        hash.update(&buf[..n]);
        size += n as u64;
    }
    Ok(Entry {
        sha256: hex::encode(hash.finalize()),
        size,
    })
}

/// The image's reference, `<name>@sha256:<SHA-256 of manifest>`.
#[must_use]
pub fn reference(name: &str, manifest: &[u8]) -> String {
    format!("{name}@sha256:{}", sha256(manifest))
}

/// Whether `name` can name an image: one or more of `a-z`, `0-9`, `.`, `_` and `-`, starting
/// with a letter or digit (so never empty, never holding `@` or white space).
#[must_use]
pub fn is_name(name: &str) -> bool {
    name.bytes()
        .next()
        .is_some_and(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
        && name.bytes().all(|b| {
            b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'.' | b'_' | b'-')
        })
}

/// Makes the image directory `out` (it must not exist): copies `kernel` and `rootfs` into it
/// under [`KERNEL`] and [`ROOTFS`] and writes the manifest naming both. Returns the image's
/// reference ([`reference`]).
///
/// # Errors
///
/// [`Error::Malformed`] when `name` cannot name an image; [`Error::Io`] when a file cannot be
/// read, copied or written.
pub fn write(name: &str, kernel: &Path, rootfs: &Path, out: &Path) -> Result<String, Error> {
    if !is_name(name) {
        return Err(Error::Malformed {
            what: format!("image name {name:?}"),
            why: "an image name is a-z, 0-9, '.', '_' and '-', starting with a letter or digit"
                .to_owned(),
        });
    }
    fs::create_dir(out).map_err(io(format!("make {}", out.display())))?;
    let mut files = BTreeMap::new();
    for (file, from) in [(KERNEL, kernel), (ROOTFS, rootfs)] {
        let to = out.join(file);
        fs::copy(from, &to).map_err(io(format!("copy {} to {}", from.display(), to.display())))?;
        files.insert(file.to_owned(), entry_of(&to)?);
    }
    let manifest = Manifest {
        files,
        name: name.to_owned(),
    }
    .bytes();
    let path = out.join(MANIFEST);
    fs::write(&path, &manifest).map_err(io(format!("write {}", path.display())))?;
    Ok(reference(name, &manifest))
}

/// Reads the image directory `dir` back: it holds exactly the three files, its manifest is a
/// manifest, names exactly [`KERNEL`] and [`ROOTFS`], and each file's SHA-256 and size are what
/// the manifest says. Returns the manifest and the image's reference.
///
/// # Errors
///
/// [`Error::Check`] naming every difference found; [`Error::Io`] when a file cannot be read.
pub fn verify(dir: &Path) -> Result<(Manifest, String), Error> {
    let mut found: Vec<String> = fs::read_dir(dir)
        .map_err(io(format!("list {}", dir.display())))?
        .map(|e| e.map(|e| e.file_name().to_string_lossy().into_owned()))
        .collect::<Result<_, _>>()
        .map_err(io(format!("list {}", dir.display())))?;
    found.sort();
    let mut wrong = Vec::new();
    let want = [MANIFEST, ROOTFS, KERNEL];
    if found != want {
        wrong.push(format!("the image holds {found:?}, not {want:?}"));
    }
    let path = dir.join(MANIFEST);
    let bytes = fs::read(&path).map_err(io(format!("read {}", path.display())))?;
    let manifest: Manifest = serde_json::from_slice(&bytes)
        .map_err(|e| Error::Check(format!("{MANIFEST} is not a manifest: {e}")))?;
    let named: Vec<&str> = manifest.files.keys().map(String::as_str).collect();
    if named != [ROOTFS, KERNEL] {
        wrong.push(format!(
            "{MANIFEST} names {named:?}, not [{ROOTFS:?}, {KERNEL:?}]"
        ));
    }
    for (file, entry) in &manifest.files {
        let path = dir.join(file);
        if !path.is_file() {
            if path.exists() {
                wrong.push(format!("{file} is not a regular file"));
            }
            continue;
        }
        let real = entry_of(&path)?;
        if real != *entry {
            wrong.push(format!(
                "{file}: {MANIFEST} says sha256 {} size {}, the file is sha256 {} size {}",
                entry.sha256, entry.size, real.sha256, real.size
            ));
        }
    }
    if manifest.bytes() != bytes {
        wrong.push(format!(
            "{MANIFEST} is not in its one form (keys in order, indented, a final newline)"
        ));
    }
    if wrong.is_empty() {
        let reference = reference(&manifest.name, &bytes);
        Ok((manifest, reference))
    } else {
        Err(Error::Check(wrong.join("; ")))
    }
}

#[cfg(test)]
mod tests {
    use js_testkit::dir::TestDir;

    use super::*;

    fn scratch(name: &str) -> TestDir {
        TestDir::under(std::env::temp_dir(), name)
    }

    /// The SHA-256 of `abc` (FIPS 180-2, appendix B.1).
    const ABC: &str = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";

    fn image(dir: &Path) -> (std::path::PathBuf, String) {
        let kernel = dir.join("k");
        let rootfs = dir.join("r");
        fs::write(&kernel, b"abc").expect("kernel");
        fs::write(&rootfs, b"").expect("rootfs");
        let out = dir.join("image");
        let reference = write("blackbox", &kernel, &rootfs, &out).expect("write");
        (out, reference)
    }

    /// Catches a manifest that names a file by the wrong digest or size, names other files, or
    /// is not byte for byte the same for the same files (its digest is the image's name).
    #[test]
    fn write_makes_the_three_files_and_names_both_by_digest() {
        let dir = scratch("manifest-write");
        let (out, reference) = image(&dir);
        let bytes = fs::read(out.join(MANIFEST)).expect("manifest");
        let empty = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";
        let want = format!(
            "{{\n  \"files\": {{\n    \"rootfs.ext4\": {{\n      \"sha256\": \"{empty}\",\n      \"size\": 0\n    }},\n    \
             \"vmlinux\": {{\n      \"sha256\": \"{ABC}\",\n      \"size\": 3\n    }}\n  }},\n  \"name\": \"blackbox\"\n}}\n"
        );
        assert_eq!(String::from_utf8(bytes.clone()).expect("utf-8"), want);
        assert_eq!(reference, format!("blackbox@sha256:{}", sha256(&bytes)));
        assert_eq!(fs::read(out.join(KERNEL)).expect("kernel"), b"abc");
        let (manifest, again) = verify(&out).expect("verify");
        assert_eq!(again, reference);
        assert_eq!(manifest.name, "blackbox");
    }

    /// Catches a digest that is not SHA-256 or that reads only the first piece of a long file.
    #[test]
    fn entry_of_hashes_the_whole_file() {
        let dir = scratch("manifest-entry");
        let path = dir.join("long");
        fs::write(&path, vec![b'a'; (1 << 20) + 5]).expect("write");
        let entry = entry_of(&path).expect("entry");
        assert_eq!(entry.size, (1 << 20) + 5);
        assert_eq!(entry.sha256, sha256(&vec![b'a'; (1 << 20) + 5]));
        assert_eq!(sha256(b"abc"), ABC);
        let err = entry_of(&dir.join("absent")).expect_err("absent");
        assert!(matches!(err, Error::Io { .. }), "{err}");
    }

    /// Catches an image named so that `vm.image` cannot carry it (empty, `@`, white space, upper
    /// case) and a write that makes the directory first.
    #[test]
    fn names_are_checked_before_anything_is_written() {
        for good in ["blackbox", "vm-guest.2", "0_a"] {
            assert!(is_name(good), "{good}");
        }
        for bad in ["", "-x", "a@b", "a b", "Blackbox"] {
            assert!(!is_name(bad), "{bad}");
        }
        let dir = scratch("manifest-name");
        let err = write("a b", &dir.join("k"), &dir.join("r"), &dir.join("out")).expect_err("name");
        assert_eq!(
            err.to_string(),
            "image name \"a b\": an image name is a-z, 0-9, '.', '_' and '-', starting with a letter or digit"
        );
        assert!(!dir.join("out").exists());
    }

    /// Catches a write over an existing directory and one that goes on when a file is missing.
    #[test]
    fn write_refuses_an_existing_directory_and_a_missing_file() {
        let dir = scratch("manifest-write-fails");
        fs::create_dir(dir.join("out")).expect("out");
        let err = write("x", &dir.join("k"), &dir.join("r"), &dir.join("out")).expect_err("exists");
        assert!(err.to_string().starts_with("make "), "{err}");
        let err =
            write("x", &dir.join("k"), &dir.join("r"), &dir.join("new")).expect_err("missing");
        assert!(err.to_string().starts_with("copy "), "{err}");
    }

    /// Catches a verify that passes a file changed after the manifest was written, a file too
    /// many, a file missing, a manifest naming other files, and a manifest rewritten in another
    /// form (another form is another digest).
    #[test]
    fn verify_names_every_difference() {
        let dir = scratch("manifest-verify");
        let (out, _) = image(&dir);
        fs::write(out.join(KERNEL), b"abd").expect("change");
        fs::write(out.join("extra"), b"").expect("extra");
        let err = verify(&out).expect_err("changed");
        assert_eq!(
            err.to_string(),
            format!(
                "the image holds [\"extra\", \"manifest.json\", \"rootfs.ext4\", \"vmlinux\"], not [\"manifest.json\", \"rootfs.ext4\", \"vmlinux\"]; \
                 vmlinux: manifest.json says sha256 {ABC} size 3, the file is sha256 {} size 3",
                sha256(b"abd")
            )
        );

        let dir2 = scratch("manifest-verify-2");
        let (out, _) = image(&dir2);
        fs::remove_file(out.join(ROOTFS)).expect("remove");
        let mut manifest: serde_json::Value =
            serde_json::from_slice(&fs::read(out.join(MANIFEST)).expect("read")).expect("json");
        manifest["files"]["other"] = manifest["files"]["vmlinux"].clone();
        fs::write(
            out.join(MANIFEST),
            serde_json::to_vec(&manifest).expect("json"),
        )
        .expect("write");
        let err = verify(&out).expect_err("renamed");
        assert_eq!(
            err.to_string(),
            "the image holds [\"manifest.json\", \"vmlinux\"], not [\"manifest.json\", \"rootfs.ext4\", \"vmlinux\"]; \
             manifest.json names [\"other\", \"rootfs.ext4\", \"vmlinux\"], not [\"rootfs.ext4\", \"vmlinux\"]; \
             manifest.json is not in its one form (keys in order, indented, a final newline)"
        );

        let dir3 = scratch("manifest-verify-3");
        let (out, _) = image(&dir3);
        fs::remove_file(out.join(ROOTFS)).expect("remove");
        fs::create_dir(out.join(ROOTFS)).expect("dir");
        let err = verify(&out).expect_err("a directory");
        assert_eq!(err.to_string(), "rootfs.ext4 is not a regular file");
    }

    /// Catches a verify that reads a manifest with an unknown field (a format it does not know)
    /// or that is not JSON, and one that goes on without the manifest.
    #[test]
    fn verify_refuses_a_manifest_it_cannot_read() {
        let dir = scratch("manifest-unknown");
        let (out, _) = image(&dir);
        fs::write(
            out.join(MANIFEST),
            b"{\"files\": {}, \"name\": \"x\", \"more\": 1}",
        )
        .expect("write");
        let err = verify(&out).expect_err("unknown");
        assert!(
            err.to_string()
                .starts_with("manifest.json is not a manifest: unknown field `more`"),
            "{err}"
        );
        fs::remove_file(out.join(MANIFEST)).expect("remove");
        let err = verify(&out).expect_err("missing");
        assert!(err.to_string().starts_with("read "), "{err}");
        let err = verify(&out.join("absent")).expect_err("no dir");
        assert!(err.to_string().starts_with("list "), "{err}");
    }
}
