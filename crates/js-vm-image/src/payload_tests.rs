//! The VM files of js-agent's amd64 package, built from small stand-ins of their inputs: a
//! `js-vmm`, a release archive laid out as Firecracker's, and a guest image made by
//! [`manifest::write`].

use std::fs;
use std::io::Write as _;
use std::path::{Path, PathBuf};

use flate2::Compression;
use js_testkit::dir::TestDir;
use tar::EntryType;

use super::*;
use crate::archive::tests::{E, tar_of};

/// The Firecracker release the stand-in archive is laid out as.
pub(crate) const FC: &str = "v1.18.0";

/// The stand-in `js-vmm`.
pub(crate) const DRIVER_BYTES: &[u8] = b"js-vmm, built";

/// The stand-in Firecracker and jailer.
pub(crate) const FIRECRACKER_BYTES: &[u8] = b"firecracker, released";
pub(crate) const JAILER_BYTES: &[u8] = b"jailer, released";

/// `bytes`, gzip-compressed.
pub(crate) fn gz(bytes: &[u8]) -> Vec<u8> {
    let mut gz = flate2::write::GzEncoder::new(Vec::new(), Compression::fast());
    gz.write_all(bytes).expect("gzip");
    gz.finish().expect("gzip")
}

/// A regular file of a tar for [`tar_of`].
pub(crate) fn file<'a>(path: &'a str, data: &'a [u8]) -> E<'a> {
    E {
        path,
        kind: EntryType::Regular,
        mode: 0o644,
        owner: (0, 0),
        data,
        pax: &[],
    }
}

/// The members of a release archive of [`FC`], as `(path, bytes)`: the two binaries, the three
/// documents and a file the package leaves out.
pub(crate) fn release_members() -> Vec<(String, Vec<u8>)> {
    let dir = format!("release-{FC}-x86_64");
    vec![
        (format!("{dir}/SHA256SUMS"), b"left out".to_vec()),
        (
            format!("{dir}/firecracker-{FC}-x86_64"),
            FIRECRACKER_BYTES.to_vec(),
        ),
        (format!("{dir}/jailer-{FC}-x86_64"), JAILER_BYTES.to_vec()),
        (format!("{dir}/LICENSE"), b"Apache License".to_vec()),
        (format!("{dir}/NOTICE"), b"notice".to_vec()),
        (format!("{dir}/THIRD-PARTY"), b"third party".to_vec()),
    ]
}

/// The gzip-compressed tar of `members`, every one a regular file.
pub(crate) fn release_of(members: &[(String, Vec<u8>)]) -> Vec<u8> {
    let entries: Vec<E<'_>> = members
        .iter()
        .map(|(path, data)| file(path, data))
        .collect();
    gz(&tar_of(&entries))
}

/// A scratch directory holding the stand-in inputs, the inputs that name them, and the image's
/// reference.
pub(crate) struct Fixture {
    pub(crate) dir: TestDir,
    pub(crate) inputs: Inputs,
    pub(crate) reference: String,
}

impl Fixture {
    /// The stand-in inputs under a scratch directory named `name`.
    pub(crate) fn new(name: &str) -> Fixture {
        let dir = TestDir::under(std::env::temp_dir(), name);
        let kernel = dir.join("kernel");
        let rootfs = dir.join("rootfs");
        fs::write(&kernel, b"vmlinux, built").expect("kernel");
        fs::write(&rootfs, b"rootfs.ext4, built and shrunk").expect("rootfs");
        let image = dir.join("image");
        let reference = manifest::write("blackbox", &kernel, &rootfs, &image).expect("image");
        let driver = dir.join("js-vmm");
        fs::write(&driver, DRIVER_BYTES).expect("driver");
        let firecracker = dir.join("firecracker.tgz");
        fs::write(&firecracker, release_of(&release_members())).expect("release");
        let inputs = Inputs {
            driver,
            firecracker,
            firecracker_version: FC.to_owned(),
            image,
            work: dir.join("work"),
        };
        Fixture {
            dir,
            inputs,
            reference,
        }
    }

    /// Builds the files into the directory `<dir>/<name>` and returns its path.
    pub(crate) fn build(&self, name: &str) -> PathBuf {
        let out = self.dir.join(name);
        build(&self.inputs, &out).expect("build");
        out
    }
}

/// Every file under `dir`, by its absolute path in the package (`/` and its path under `dir`),
/// with its mode and bytes, in path order.
pub(crate) fn tree(dir: &Path) -> Vec<(String, u32, Vec<u8>)> {
    use std::os::unix::fs::PermissionsExt as _;
    let mut all = Vec::new();
    let mut todo = vec![dir.to_path_buf()];
    while let Some(at) = todo.pop() {
        for entry in fs::read_dir(&at).expect("read dir") {
            let path = entry.expect("entry").path();
            let meta = fs::metadata(&path).expect("metadata");
            if meta.is_dir() {
                todo.push(path);
                continue;
            }
            let rel = path.strip_prefix(dir).expect("under dir");
            all.push((
                format!("/{}", rel.display()),
                meta.permissions().mode() & 0o7777,
                fs::read(&path).expect("read"),
            ));
        }
    }
    all.sort();
    all
}

/// Asserts the layout: the paths and modes of every file, which the agent's start check, the
/// helper, js-agent's package and its check all take from here. Catches a file moved or renamed
/// in one of them only, and a path too long for the package's tar names.
#[test]
fn the_layout_is_the_driver_the_store_the_sums_and_firecrackers_licences() {
    let listed: Vec<(String, u32)> = files()
        .into_iter()
        .map(|file| (file.path, file.mode))
        .collect();
    let want = [
        ("/usr/bin/js-vmm", 0o755),
        ("/usr/share/js-agent/licenses/firecracker/LICENSE", 0o644),
        ("/usr/share/js-agent/licenses/firecracker/NOTICE", 0o644),
        (
            "/usr/share/js-agent/licenses/firecracker/THIRD-PARTY",
            0o644,
        ),
        ("/usr/share/js-agent/vm/SHA256SUMS", 0o644),
        ("/var/lib/js-vm/base/manifest.json", 0o644),
        ("/var/lib/js-vm/base/rootfs.ext4", 0o644),
        ("/var/lib/js-vm/base/vmlinux", 0o644),
        ("/var/lib/js-vm/bin/firecracker", 0o755),
        ("/var/lib/js-vm/bin/jailer", 0o755),
        ("/var/lib/js-vm/bin/manifest.json", 0o644),
    ]
    .map(|(path, mode)| (path.to_owned(), mode));
    assert_eq!(listed, want);
    let store: Vec<String> = store_files().into_iter().map(|(path, _)| path).collect();
    assert_eq!(
        store,
        [
            "base/manifest.json",
            "base/rootfs.ext4",
            "base/vmlinux",
            "bin/firecracker",
            "bin/jailer",
            "bin/manifest.json"
        ]
    );
    assert!(SUMS_CHECK.contains(&format!("\"$1{SUMS}\"")));
    for file in files() {
        assert!(
            file.path.len() + 1 < 100,
            "{}: longer than a tar name",
            file.path
        );
    }
}

/// Asserts that the files built from the stand-ins are exactly the layout's, with its modes and
/// the inputs' bytes; that `bin/manifest.json` names the SHA-256 of both binaries and
/// `SHA256SUMS` every store file, as `sha256sum --check` reads it; and that the build reports the
/// image's reference and both binaries' digests. Catches files the agent would refuse, or whose
/// check at install would fail, from the first host.
#[test]
fn the_files_hold_the_inputs_at_the_layout() {
    let fixture = Fixture::new("payload-build");
    let out = fixture.dir.join("files");
    let built = build(&fixture.inputs, &out).expect("build");
    let all = tree(&out);
    let listed: Vec<(&str, u32)> = all
        .iter()
        .map(|(path, mode, _)| (path.as_str(), *mode))
        .collect();
    let packaged = files();
    let want: Vec<(&str, u32)> = packaged
        .iter()
        .map(|file| (file.path.as_str(), file.mode))
        .collect();
    assert_eq!(listed, want);

    let bytes = |path: &str| -> Vec<u8> {
        let found = all.iter().find(|(at, _, _)| at == path);
        found.map(|(_, _, bytes)| bytes.clone()).expect(path)
    };
    let fc = manifest::sha256(FIRECRACKER_BYTES);
    let jailer = manifest::sha256(JAILER_BYTES);
    assert_eq!(
        built,
        Built {
            reference: fixture.reference.clone(),
            firecracker: fc.clone(),
            jailer: jailer.clone(),
        }
    );
    assert_eq!(bytes(DRIVER), DRIVER_BYTES);
    assert_eq!(bytes("/var/lib/js-vm/bin/firecracker"), FIRECRACKER_BYTES);
    assert_eq!(bytes("/var/lib/js-vm/bin/jailer"), JAILER_BYTES);
    assert_eq!(
        String::from_utf8(bytes("/var/lib/js-vm/bin/manifest.json")).unwrap(),
        format!("{{\n  \"firecracker\": \"{fc}\",\n  \"jailer\": \"{jailer}\"\n}}\n")
    );
    let image = &fixture.inputs.image;
    for name in [MANIFEST, ROOTFS, KERNEL] {
        let path = format!("/var/lib/js-vm/base/{name}");
        assert_eq!(bytes(&path), fs::read(image.join(name)).unwrap(), "{name}");
    }
    assert_eq!(
        bytes("/usr/share/js-agent/licenses/firecracker/LICENSE"),
        b"Apache License"
    );
    assert_eq!(
        bytes("/usr/share/js-agent/licenses/firecracker/NOTICE"),
        b"notice"
    );
    assert_eq!(
        bytes("/usr/share/js-agent/licenses/firecracker/THIRD-PARTY"),
        b"third party"
    );
    let sha = |name: &str| manifest::sha256(&fs::read(image.join(name)).unwrap());
    assert_eq!(
        String::from_utf8(bytes(SUMS)).unwrap(),
        format!(
            "{}  base/manifest.json\n{}  base/rootfs.ext4\n{}  base/vmlinux\n\
             {fc}  bin/firecracker\n{jailer}  bin/jailer\n{}  bin/manifest.json\n",
            sha(MANIFEST),
            sha(ROOTFS),
            sha(KERNEL),
            manifest::sha256(&bin_manifest(&fc, &jailer)),
        )
    );
}

/// Asserts that two builds of the same inputs, in other work directories, are the same files with
/// the same modes and bytes, and that the work directory is left empty. Catches a release whose
/// package differs from one built again of the same commit, and a build that keeps a second copy
/// of the image in its outputs.
#[test]
fn the_same_inputs_make_the_same_files() {
    let mut fixture = Fixture::new("payload-same");
    let first = tree(&fixture.build("first"));
    fixture.inputs.work = fixture.dir.join("other-work");
    let second = tree(&fixture.build("second"));
    assert_eq!(first, second);
    assert_eq!(fs::read_dir(&fixture.inputs.work).unwrap().count(), 0);
}

/// Asserts each refusal of the build, with its exact text: a Firecracker version without its `v`
/// or not Debian's, an image whose manifest does not match its files, a release archive that is
/// not one, that lacks a file the package needs or holds one as a link, a driver that is not
/// there, and an output directory that is already there; and that a refused input leaves no
/// output. Catches files made of a wrong or partial input.
#[test]
fn a_wrong_input_is_refused_naming_it() {
    let fixture = Fixture::new("payload-refused");
    let out = fixture.dir.join("out");
    let refused = |inputs: &Inputs| build(inputs, &out).unwrap_err().to_string();

    let mut inputs = fixture.inputs.clone();
    inputs.firecracker_version = "1.18.0".to_owned();
    assert_eq!(
        refused(&inputs),
        "--firecracker-version \"1.18.0\": Firecracker's version is 'v', then a digit, then \
         digits, letters, '.', '+', '~' and '-'"
    );
    inputs.firecracker_version = "v1/18".to_owned();
    assert!(refused(&inputs).starts_with("--firecracker-version \"v1/18\": "));

    let mut inputs = fixture.inputs.clone();
    let other = fixture.dir.join("other-image");
    fs::create_dir(&other).unwrap();
    for name in [MANIFEST, ROOTFS, KERNEL] {
        fs::copy(fixture.inputs.image.join(name), other.join(name)).unwrap();
    }
    fs::write(other.join(KERNEL), b"another kernel").unwrap();
    inputs.image = other;
    assert!(refused(&inputs).starts_with("vmlinux: manifest.json says sha256 "));

    let archive = fixture.dir.join("release.tgz");
    let mut inputs = fixture.inputs.clone();
    inputs.firecracker = archive.clone();
    assert!(refused(&inputs).starts_with(&format!("open {}: ", archive.display())));
    fs::write(&archive, b"not gzip").unwrap();
    assert!(refused(&inputs).starts_with(&format!("read {}: ", archive.display())));
    let dir = format!("release-{FC}-x86_64");
    let without: Vec<(String, Vec<u8>)> = release_members()
        .into_iter()
        .filter(|(path, _)| !path.contains("jailer") && !path.ends_with("NOTICE"))
        .collect();
    fs::write(&archive, release_of(&without)).unwrap();
    assert_eq!(
        refused(&inputs),
        format!(
            "{}: it holds no {dir}/jailer-{FC}-x86_64, no {dir}/NOTICE",
            archive.display()
        )
    );
    let link_path = format!("{dir}/jailer-{FC}-x86_64");
    let mut link = file(&link_path, b"firecracker");
    link.kind = EntryType::Symlink;
    fs::write(&archive, gz(&tar_of(&[link]))).unwrap();
    assert_eq!(
        refused(&inputs),
        format!(
            "{}: {dir}/jailer-{FC}-x86_64 is not a regular file",
            archive.display()
        )
    );
    let twice_path = format!("{dir}/NOTICE");
    let twice = [file(&twice_path, b"a"), file(&twice_path, b"b")];
    fs::write(&archive, gz(&tar_of(&twice))).unwrap();
    let notice = fixture.dir.join("work/release/NOTICE");
    assert!(refused(&inputs).starts_with(&format!("write {}: ", notice.display())));
    let whole = release_of(&release_members());
    fs::write(&archive, &whole[..whole.len() / 2]).unwrap();
    assert!(refused(&inputs).starts_with(&format!("read {}: ", archive.display())));

    let mut inputs = fixture.inputs.clone();
    inputs.driver = fixture.dir.join("no-js-vmm");
    assert!(refused(&inputs).starts_with(&format!("read {}: ", inputs.driver.display())));
    assert!(!out.exists());

    fs::create_dir(&out).unwrap();
    fs::write(out.join("there"), b"there").unwrap();
    assert!(refused(&fixture.inputs).starts_with(&format!("make {}: ", out.display())));
    assert_eq!(fs::read(out.join("there")).unwrap(), b"there");
}

/// Asserts that a file is not written over one that cannot be replaced: a path whose parent is a
/// file fails, naming the path. Catches a build that reports success with a file missing.
#[test]
fn a_file_that_cannot_be_written_is_an_error_naming_it() {
    let fixture = Fixture::new("payload-unwritable");
    let blocker = fixture.dir.join("blocker");
    fs::write(&blocker, b"a file").unwrap();
    let to = blocker.join("x");
    let bytes = write_file(&to, &Content::Bytes(b"x".to_vec()), 0o644).unwrap_err();
    assert!(
        bytes
            .to_string()
            .starts_with(&format!("write {}: ", to.display()))
    );
    let free = fixture.dir.join("free/x");
    let missing = fixture.dir.join("missing");
    let copied = write_file(&free, &Content::Path(missing.clone()), 0o644).unwrap_err();
    assert!(
        copied
            .to_string()
            .starts_with(&format!("read {}: ", missing.display()))
    );
}

/// Asserts the versions the build takes: a digit first, then Debian's characters. Catches a
/// version dpkg would refuse reaching a file name or a control file.
#[test]
fn a_version_is_debians_without_an_epoch() {
    for good in ["1.2.3", "0.1.0+ci~1", "2026.12.1-1"] {
        assert!(is_version(good), "{good}");
    }
    for bad in ["", "v1", "1:2.3", "1 2", "1_2"] {
        assert!(!is_version(bad), "{bad}");
    }
}
