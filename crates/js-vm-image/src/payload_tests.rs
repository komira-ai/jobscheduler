//! The VM payload package, built from small stand-ins of its inputs: a `js-vmm`, a release archive
//! laid out as Firecracker's, and a guest image made by [`manifest::write`].

use std::fs;
use std::io::Write as _;
use std::path::Path;

use js_testkit::dir::TestDir;
use tar::EntryType;

use super::*;
use crate::archive::tests::{E, tar_of};
use crate::payload_read::{Item, check, read_package};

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
            version: "1.2.3".to_owned(),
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

    /// Builds the package to `<dir>/<name>` and returns its path.
    pub(crate) fn build(&self, name: &str) -> std::path::PathBuf {
        let out = self.dir.join(name);
        build(&self.inputs, &out).expect("build");
        out
    }
}

/// Every entry of the data archive of `deb`, with the bytes of each file.
pub(crate) fn items(deb: &Path) -> Vec<(Item, Vec<u8>)> {
    let mut all = Vec::new();
    read_package(deb, &mut |item, reader| {
        let mut bytes = Vec::new();
        reader.read_to_end(&mut bytes).expect("read");
        all.push((item.clone(), bytes));
        Ok(())
    })
    .expect("read package");
    all
}

/// Asserts the package's layout: the paths and modes of every file, which the agent's start check
/// and the helper read and the build and the check both take from here. Catches a file moved or
/// renamed in one of them only.
#[test]
fn the_package_layout_is_the_driver_the_store_and_their_documents() {
    let listed: Vec<(String, u32)> = files()
        .into_iter()
        .map(|file| (file.path, file.mode))
        .collect();
    let want = [
        ("/usr/bin/js-vmm", 0o755),
        ("/usr/share/doc/js-vm-payload/copyright", 0o644),
        ("/usr/share/doc/js-vm-payload/firecracker/LICENSE", 0o644),
        ("/usr/share/doc/js-vm-payload/firecracker/NOTICE", 0o644),
        (
            "/usr/share/doc/js-vm-payload/firecracker/THIRD-PARTY",
            0o644,
        ),
        ("/usr/share/js-vm-payload/SHA256SUMS", 0o644),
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
    assert_eq!(file_name("1.2.3"), "js-vm-payload_1.2.3_amd64.deb");
    for file in files() {
        assert!(
            file.path.len() + 1 < 100,
            "{}: longer than a tar name",
            file.path
        );
    }
}

/// Asserts that a package built from the stand-ins holds every file of the layout under its
/// directories, all owned by root, with the inputs' bytes; that `bin/manifest.json` names the
/// SHA-256 of both binaries and `SHA256SUMS` every store file; that the control file and the
/// postinst are the package's; and that the package passes its own check, which reports the
/// version and the image's reference. Catches a package that the agent would refuse, or whose
/// postinst would fail the install, from the first host.
#[test]
fn the_package_holds_the_inputs_at_the_layout_and_passes_its_check() {
    let fixture = Fixture::new("payload-build");
    let deb = fixture.build("payload.deb");
    let all = items(&deb);
    let listed: Vec<(&str, u32, bool)> = all
        .iter()
        .map(|(item, _)| (item.path.as_str(), item.mode, item.directory))
        .collect();
    let dirs = [
        "/",
        "/usr",
        "/usr/bin",
        "/usr/share",
        "/usr/share/doc",
        "/usr/share/doc/js-vm-payload",
        "/usr/share/doc/js-vm-payload/firecracker",
        "/usr/share/js-vm-payload",
        "/var",
        "/var/lib",
        "/var/lib/js-vm",
        "/var/lib/js-vm/base",
        "/var/lib/js-vm/bin",
    ];
    let mut want: Vec<(&str, u32, bool)> = dirs.iter().map(|dir| (*dir, 0o755, true)).collect();
    let packaged = files();
    want.extend(
        packaged
            .iter()
            .map(|file| (file.path.as_str(), file.mode, false)),
    );
    want.sort_by_key(|(path, _, _)| *path);
    assert_eq!(listed, want);
    assert!(all.iter().all(|(item, _)| item.owner == (0, 0)));

    let bytes = |path: &str| -> Vec<u8> {
        let found = all.iter().find(|(item, _)| item.path == path);
        found.map(|(_, bytes)| bytes.clone()).expect(path)
    };
    let fc = manifest::sha256(FIRECRACKER_BYTES);
    let jailer = manifest::sha256(JAILER_BYTES);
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
        bytes("/usr/share/doc/js-vm-payload/firecracker/LICENSE"),
        b"Apache License"
    );
    assert_eq!(
        bytes("/usr/share/doc/js-vm-payload/copyright"),
        COPYRIGHT.as_bytes()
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

    let control = read_package(&deb, &mut |_, _| Ok(())).unwrap();
    assert_eq!(control.postinst.as_deref(), Some(POSTINST));
    let size: usize = packaged.iter().map(|file| bytes(&file.path).len()).sum();
    assert_eq!(
        control.control,
        format!(
            "Package: js-vm-payload\nVersion: 1.2.3\nArchitecture: amd64\n\
             Maintainer: komira-ai <noreply@komira.com>\nInstalled-Size: {}\n\
             Depends: e2fsprogs\nSection: admin\nPriority: optional\n\
             Homepage: https://github.com/komira-ai/jobscheduler\n\
             Description: what js-agent runs VM leases with on Linux\n \
             The driver helper js-vmm (/usr/bin/js-vmm, the agent's --vm-driver) and the VM \
             store\n (/var/lib/js-vm, the agent's --vm-store): Firecracker v1.18.0 and its \
             jailer with\n their manifest, and the guest image {}.\n .\n It starts nothing, \
             and a host whose agent is not given both flags does not use it.\n",
            size.div_ceil(1024),
            fixture.reference,
        )
    );
    assert_eq!(
        check(&deb).unwrap(),
        crate::payload_read::Checked {
            version: "1.2.3".to_owned(),
            reference: fixture.reference.clone(),
        }
    );
}

/// Asserts that two builds of the same inputs, in other work directories, are the same bytes, and
/// that the package's `ar` members are `debian-binary`, `control.tar.gz` and `data.tar.gz`, in
/// that order, dated [`MTIME`] and owned by root; and that the work directory is left empty.
/// Catches a release whose package differs from the one its digest was taken of, a package
/// dpkg would refuse, and a build that keeps a second copy of the image in its outputs.
#[test]
fn the_same_inputs_make_the_same_package() {
    let mut fixture = Fixture::new("payload-same");
    let first = fs::read(fixture.build("first.deb")).unwrap();
    fixture.inputs.work = fixture.dir.join("other-work");
    let second = fs::read(fixture.build("second.deb")).unwrap();
    assert_eq!(first, second);
    assert_eq!(fs::read_dir(&fixture.inputs.work).unwrap().count(), 0);
    assert_eq!(&first[..8], b"!<arch>\n");
    assert_eq!(
        String::from_utf8_lossy(&first[8..68]),
        "debian-binary   1788220800  0     0     100644  4         `\n"
    );
    assert_eq!(&first[68..72], b"2.0\n");
    assert!(
        String::from_utf8_lossy(&first[72..132])
            .starts_with("control.tar.gz  1788220800  0     0     100644  ")
    );
}

/// Asserts each refusal of the build, with its exact text: a version that is not Debian's, a
/// Firecracker version without its `v`, an image whose manifest does not match its files, a
/// release archive that is not one, that lacks a file the package needs or holds one as a link,
/// a driver that is not there, and a package file that is already there; and that nothing is
/// written in place of the package. Catches a package made of a wrong or partial input.
#[test]
fn a_wrong_input_is_refused_naming_it() {
    let fixture = Fixture::new("payload-refused");
    let out = fixture.dir.join("out.deb");
    let refused = |inputs: &Inputs| build(inputs, &out).unwrap_err().to_string();

    let mut inputs = fixture.inputs.clone();
    inputs.version = "v1.2.3".to_owned();
    assert_eq!(
        refused(&inputs),
        "--version \"v1.2.3\": a version is a digit, then digits, letters, '.', '+', '~' and \
         '-'; Firecracker's starts with 'v'"
    );
    let mut inputs = fixture.inputs.clone();
    inputs.firecracker_version = "1.18.0".to_owned();
    assert!(refused(&inputs).starts_with("--firecracker-version \"1.18.0\": "));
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

    fs::write(&out, b"there").unwrap();
    assert!(refused(&fixture.inputs).starts_with(&format!("write {}: ", out.display())));
    assert_eq!(fs::read(&out).unwrap(), b"there");
}

/// Asserts that an `ar` member whose content ends before its length is refused, naming both,
/// rather than written short, that a sink that takes nothing fails the member, that a member of
/// odd length is padded to an even one, and that a data path too long for a tar name is refused
/// rather than cut. Catches a
/// package whose header promises more than it holds, and one whose next member starts a byte
/// early.
#[test]
fn a_short_member_is_refused() {
    let mut sink = Vec::new();
    let err = member(&mut sink, "data.tar.gz", 5, &mut &b"abc"[..]).unwrap_err();
    assert_eq!(err.to_string(), "data.tar.gz: 3 bytes of 5");
    let long = format!("./{}", "a".repeat(98));
    let err = tar_header(&long, 0o644).unwrap_err();
    assert_eq!(
        err.to_string(),
        format!("{long}: a tar name holds fewer than 100 bytes")
    );
    let mut full: &mut [u8] = &mut [];
    let err = member(&mut full, "odd", 3, &mut &b"abc"[..]).unwrap_err();
    assert_eq!(err.kind(), std::io::ErrorKind::WriteZero);
    let mut sink = Vec::new();
    member(&mut sink, "odd", 3, &mut &b"abc"[..]).unwrap();
    assert_eq!(
        String::from_utf8(sink).unwrap(),
        "odd             1788220800  0     0     100644  3         `\nabc\n"
    );
}

/// Asserts the versions the package takes: a digit first, then Debian's characters. Catches a
/// version dpkg would refuse reaching the control file.
#[test]
fn a_version_is_debians_without_an_epoch() {
    for good in ["1.2.3", "0.1.0+ci~1", "2026.12.1-1"] {
        assert!(is_version(good), "{good}");
    }
    for bad in ["", "v1", "1:2.3", "1 2", "1_2"] {
        assert!(!is_version(bad), "{bad}");
    }
}
