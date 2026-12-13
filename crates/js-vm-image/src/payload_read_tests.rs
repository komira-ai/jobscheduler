//! The check of js-agent's amd64 package, against packages made wrong one way at a time from a
//! good one (js-agent's control file and postinst lines, one file of its own, and the VM files
//! built from the stand-ins of [`crate::payload::tests`]), and the reader against files that are
//! not packages.

use std::fs;
use std::path::PathBuf;

use tar::EntryType;

use super::*;
use crate::archive::tests::{E, ar_of, tar_of};
use crate::payload::tests::{Fixture, file, gz, tree};

/// A file of js-agent's own, which the check reads for its owner alone.
const AGENT: &str = "/usr/bin/js-agent";

/// The control file of the good package.
const CONTROL: &str = "Package: js-agent\nVersion: 1.2.3\nArchitecture: amd64\n\
                       Depends: systemd | systemd-standalone-sysusers, e2fsprogs\n\
                       Conflicts: js-vm-payload\nReplaces: js-vm-payload\n";

/// The postinst of the good package: js-agent's checks the store with this line.
fn postinst() -> String {
    format!("#!/bin/sh\nset -e\nvm_store() (\n\tcd \"$1/var/lib/js-vm\"\n\t{SUMS_CHECK}\n)\n")
}

/// The gzip-compressed tar of the control archive: `control`, and `postinst` when there is one.
fn control_tar(control: &str, postinst: Option<&str>) -> Vec<u8> {
    let mut entries = vec![file("./control", control.as_bytes())];
    if let Some(text) = postinst {
        let mut script = file("./postinst", text.as_bytes());
        script.mode = 0o755;
        entries.push(script);
    }
    gz(&tar_of(&entries))
}

/// A good package and what it holds.
struct Base {
    fixture: Fixture,
    deb: PathBuf,
    /// The files of its data archive, every one owned by root.
    items: Vec<(Item, Vec<u8>)>,
}

impl Base {
    fn new(name: &str) -> Base {
        let fixture = Fixture::new(name);
        let vm = fixture.build("vm");
        let mut items: Vec<(Item, Vec<u8>)> = tree(&vm)
            .into_iter()
            .map(|(path, mode, bytes)| (file_item(&path, mode), bytes))
            .collect();
        items.push((file_item(AGENT, 0o755), b"js-agent".to_vec()));
        items.sort_by(|a, b| a.0.path.cmp(&b.0.path));
        let mut base = Base {
            fixture,
            deb: PathBuf::new(),
            items,
        };
        base.deb = base.pack(
            "good.deb",
            &control_tar(CONTROL, Some(&postinst())),
            &base.items,
        );
        base
    }

    /// The bytes of the file at `path`.
    fn bytes(&self, path: &str) -> Vec<u8> {
        let found = self.items.iter().find(|(item, _)| item.path == path);
        found.map(|(_, bytes)| bytes.clone()).expect(path)
    }

    /// Writes the package `name` of the control archive `control` and `items`, after a directory
    /// entry `/usr` owned by root.
    fn pack(&self, name: &str, control: &[u8], items: &[(Item, Vec<u8>)]) -> PathBuf {
        let paths: Vec<String> = items
            .iter()
            .map(|(item, _)| format!(".{}", item.path))
            .collect();
        let mut entries = vec![E {
            path: "./usr/",
            kind: EntryType::Directory,
            mode: 0o755,
            owner: (0, 0),
            data: &[],
            pax: &[],
        }];
        for ((item, bytes), path) in items.iter().zip(&paths) {
            let mut entry = file(path, bytes);
            entry.mode = item.mode;
            entry.owner = item.owner;
            entries.push(entry);
        }
        let data = gz(&tar_of(&entries));
        let out = self.fixture.dir.join(name);
        let members = [
            ("debian-binary", &b"2.0\n"[..]),
            ("control.tar.gz", control),
            ("data.tar.gz", &data[..]),
        ];
        fs::write(&out, ar_of(&members)).unwrap();
        out
    }

    /// The package `name`: the good one with its items changed by `change`, and `SHA256SUMS`
    /// written again for the changed store when `resum`.
    fn changed(
        &self,
        name: &str,
        resum: bool,
        change: impl FnOnce(&mut Vec<(Item, Vec<u8>)>),
    ) -> PathBuf {
        let mut items = self.items.clone();
        change(&mut items);
        if resum {
            let store = format!("{STORE}/");
            let digests: Vec<(String, String)> = items
                .iter()
                .filter_map(|(item, bytes)| {
                    let path = item.path.strip_prefix(&store)?;
                    (path != "runs/x").then(|| (path.to_owned(), manifest::sha256(bytes)))
                })
                .collect();
            let listed = sums(&digests).into_bytes();
            set(&mut items, SUMS, listed);
        }
        self.pack(name, &control_tar(CONTROL, Some(&postinst())), &items)
    }
}

/// A regular file of the data archive at `path`, with `mode`, owned by root.
fn file_item(path: &str, mode: u32) -> Item {
    Item {
        path: path.to_owned(),
        mode,
        directory: false,
        owner: (0, 0),
    }
}

/// Puts `bytes` in the file at `path` of `items`.
fn set(items: &mut [(Item, Vec<u8>)], path: &str, bytes: Vec<u8>) {
    let found = items.iter_mut().find(|(item, _)| item.path == path);
    found.expect(path).1 = bytes;
}

/// The check's failure of `deb`, without the package's path.
fn failure(deb: &Path) -> String {
    let text = check(deb).unwrap_err().to_string();
    let prefix = format!("{}: ", deb.display());
    text.strip_prefix(&prefix).expect("named").to_owned()
}

/// The line the check gives for a `SHA256SUMS` that does not match.
const SUMS_WRONG: &str =
    "/usr/share/js-agent/vm/SHA256SUMS does not name every store file by its SHA-256";

/// Asserts that a package that lacks a store file, the guest image's kernel, or the manifests, or
/// holds a file that is not one of the VM files in the store, beside `SHA256SUMS` or among
/// Firecracker's licences, or a VM file in another mode, fails the check naming each; and that
/// js-agent's own files elsewhere are left alone. Catches a package the agent would refuse to
/// start VMs from, or that lays a file into the store that nothing owns.
#[test]
fn a_missing_extra_or_wrong_mode_file_fails_the_check() {
    let base = Base::new("payload-check-files");
    assert!(check(&base.deb).is_ok());
    let deb = base.changed("own.deb", false, |items| {
        let mut own = items[0].clone();
        own.0.path = "/usr/share/js-agent/tmpfiles.conf".to_owned();
        items.push(own.clone());
        own.0.path = "/usr/share/doc/js-agent/copyright".to_owned();
        items.push(own);
    });
    assert!(check(&deb).is_ok());
    let jailer = "/var/lib/js-vm/bin/jailer";

    let deb = base.changed("missing.deb", false, |items| {
        items.retain(|(item, _)| item.path != jailer);
    });
    assert_eq!(failure(&deb), format!("it has no {jailer}; {SUMS_WRONG}"));

    let deb = base.changed("no-manifests.deb", true, |items| {
        items.retain(|(item, _)| !item.path.ends_with(MANIFEST));
    });
    assert_eq!(
        failure(&deb),
        "it has no /var/lib/js-vm/base/manifest.json; it has no \
         /var/lib/js-vm/bin/manifest.json"
    );

    let deb = base.changed("extra.deb", true, |items| {
        let mut extra = items[0].clone();
        extra.0.mode = 0o644;
        for path in [
            format!("{STORE}/runs/x"),
            "/usr/share/js-agent/vm/extra".to_owned(),
            "/usr/share/js-agent/licenses/firecracker/extra".to_owned(),
        ] {
            extra.0.path = path;
            items.push(extra.clone());
        }
    });
    assert_eq!(
        failure(&deb),
        "it holds /usr/share/js-agent/licenses/firecracker/extra, which is not one of the VM files; \
         it holds /usr/share/js-agent/vm/extra, which is not one of the VM files; it holds \
         /var/lib/js-vm/runs/x, which is not one of the VM files"
    );

    let kernel = "/var/lib/js-vm/base/vmlinux";
    let deb = base.changed("no-kernel.deb", true, |items| {
        items.retain(|(item, _)| item.path != kernel);
    });
    let image: Manifest =
        serde_json::from_slice(&base.bytes("/var/lib/js-vm/base/manifest.json")).unwrap();
    let mut real = image.files.clone();
    real.remove(KERNEL);
    assert_eq!(
        failure(&deb),
        format!(
            "it has no {kernel}; base/manifest.json names {:?}, the files are {real:?}",
            image.files
        )
    );

    let deb = base.changed("mode.deb", false, |items| {
        let found = items.iter_mut().find(|(item, _)| item.path == jailer);
        found.unwrap().0.mode = 0o644;
    });
    assert_eq!(failure(&deb), format!("{jailer} has mode 644, not 755"));
}

/// Asserts that a Firecracker or a root disk that differs from its manifest, a `SHA256SUMS` that
/// differs from the files, and manifests that are not manifests or not in their one form, each
/// fail the check naming the file and both values. Catches a package whose binaries the agent's
/// start check would refuse, or whose image a host would report under another digest.
#[test]
fn a_file_that_differs_from_its_manifest_fails_the_check() {
    let base = Base::new("payload-check-digests");
    let fc = base.bytes("/var/lib/js-vm/bin/firecracker");
    let named = manifest::sha256(&fc);

    let deb = base.changed("firecracker.deb", true, |items| {
        set(items, "/var/lib/js-vm/bin/firecracker", b"another".to_vec());
    });
    assert_eq!(
        failure(&deb),
        format!(
            "bin/firecracker: bin/manifest.json says sha256 {named}, the file is {}",
            manifest::sha256(b"another")
        )
    );

    let deb = base.changed("sums.deb", false, |items| {
        set(items, "/var/lib/js-vm/bin/firecracker", b"another".to_vec());
    });
    assert!(failure(&deb).ends_with(&format!("; {SUMS_WRONG}")));

    let manifest_bytes = base.bytes("/var/lib/js-vm/base/manifest.json");
    let image: Manifest = serde_json::from_slice(&manifest_bytes).unwrap();
    let deb = base.changed("rootfs.deb", true, |items| {
        set(items, "/var/lib/js-vm/base/rootfs.ext4", b"x".to_vec());
    });
    let mut real = image.files.clone();
    real.insert(
        ROOTFS.to_owned(),
        manifest::Entry {
            sha256: manifest::sha256(b"x"),
            size: 1,
        },
    );
    assert_eq!(
        failure(&deb),
        format!(
            "base/manifest.json names {:?}, the files are {real:?}",
            image.files
        )
    );

    let jailer = manifest::sha256(&base.bytes("/var/lib/js-vm/bin/jailer"));
    let compact = format!("{{\"firecracker\":\"{named}\",\"jailer\":\"{jailer}\"}}");
    let deb = base.changed("bin-form.deb", true, |items| {
        set(
            items,
            "/var/lib/js-vm/bin/manifest.json",
            compact.into_bytes(),
        );
    });
    assert_eq!(
        failure(&deb),
        "bin/manifest.json is not in the package's form"
    );

    let deb = base.changed("bin-json.deb", true, |items| {
        set(items, "/var/lib/js-vm/bin/manifest.json", b"{}".to_vec());
    });
    assert_eq!(
        failure(&deb),
        "bin/manifest.json is not the binaries' manifest: missing field `firecracker` at line 1 \
         column 2"
    );

    let compact = serde_json::to_vec(&image).unwrap();
    let deb = base.changed("base-form.deb", true, |items| {
        set(items, "/var/lib/js-vm/base/manifest.json", compact);
    });
    assert_eq!(
        failure(&deb),
        "base/manifest.json is not in the manifest's own form"
    );

    let deb = base.changed("base-json.deb", true, |items| {
        set(items, "/var/lib/js-vm/base/manifest.json", b"1".to_vec());
    });
    assert!(
        failure(&deb)
            .starts_with("base/manifest.json is not an image manifest: invalid type: integer `1`")
    );
}

/// Asserts that a control file naming another package or architecture, with a version that is
/// not Debian's, or that does not depend on e2fsprogs or does not conflict with and replace the
/// retired package, and a package whose postinst does not check the store or that has none, fail
/// the check naming the field or the script; and that the fields are read as Debian lists, with
/// versions and alternatives. Catches a package apt would install as something else, one whose
/// helper finds no `mkfs.ext4`, one dpkg refuses beside a `js-vm-payload` that holds the same
/// files, and an install that does not check the store's files.
#[test]
fn a_wrong_control_file_or_postinst_fails_the_check() {
    let base = Base::new("payload-check-control");
    let other = CONTROL
        .replace("Package: js-agent", "Package: other")
        .replace("Architecture: amd64", "Architecture: arm64")
        .replace("Version: 1.2.3", "Version: 1:2.3")
        .replace(", e2fsprogs", "")
        .replace("Conflicts: js-vm-payload\n", "")
        .replace("Replaces: js-vm-payload", "Replaces: js-vm-payload-old");
    let deb = base.pack("control.deb", &control_tar(&other, None), &base.items);
    assert_eq!(
        failure(&deb),
        "control: Package is Some(\"other\"), not \"js-agent\"; control: Architecture is \
         Some(\"arm64\"), not \"amd64\"; control: Version is Some(\"1:2.3\"), not a Debian \
         version; control: Depends is Some(\"systemd | systemd-standalone-sysusers\"), which \
         does not name e2fsprogs; control: Conflicts is None, which does not name js-vm-payload; \
         control: Replaces is Some(\"js-vm-payload-old\"), which does not name js-vm-payload; \
         postinst does not run `sha256sum --check --strict --quiet \
         \"$1/usr/share/js-agent/vm/SHA256SUMS\"`"
    );
    let control = control_tar(CONTROL, Some("#!/bin/sh\n"));
    let deb = base.pack("postinst.deb", &control, &base.items);
    assert_eq!(
        failure(&deb),
        format!("postinst does not run `{SUMS_CHECK}`")
    );
    let listed = CONTROL
        .replace(", e2fsprogs", ", e2fsprogs (>= 1.47) | other")
        .replace(
            "Conflicts: js-vm-payload",
            "Conflicts: a, js-vm-payload (<< 1)",
        );
    let deb = base.pack(
        "lists.deb",
        &control_tar(&listed, Some(&postinst())),
        &base.items,
    );
    assert!(check(&deb).is_ok());
    let control = read_package(&base.deb, &mut |_, _| Ok(())).unwrap();
    assert_eq!(control.field("Version"), Some("1.2.3"));
    assert_eq!(control.field("Missing"), None);
}

/// The good package's control archive, gzip-compressed, of odd length (so its member is padded).
fn odd_control() -> Vec<u8> {
    let mut text = CONTROL.to_owned();
    loop {
        let control = gz(&tar_of(&[file("./control", text.as_bytes())]));
        if control.len() % 2 == 1 {
            return control;
        }
        text.push(' ');
    }
}

/// Asserts that an entry owned by another user fails the check naming it and the owner, and that
/// an entry that is neither a directory nor a regular file is refused by the reader. Catches a
/// store file the VM user, or anyone but root, could change.
#[test]
fn an_entry_not_owned_by_root_or_not_a_file_is_refused() {
    let base = Base::new("payload-check-owner");
    let control = odd_control();
    let mut entries: Vec<E<'_>> = Vec::new();
    for (item, bytes) in &base.items {
        let mut entry = file(&item.path[1..], bytes);
        entry.mode = item.mode;
        if item.path.ends_with("/jailer") {
            entry.owner = (1000, 1001);
        }
        entries.push(entry);
    }
    let deb = base.fixture.dir.join("owner.deb");
    let data = gz(&tar_of(&entries));
    let members = [
        ("debian-binary", &b"2.0\n"[..]),
        ("control.tar.gz", &control[..]),
        ("data.tar.gz", &data[..]),
    ];
    fs::write(&deb, ar_of(&members)).unwrap();
    assert_eq!(
        failure(&deb),
        format!(
            "/var/lib/js-vm/bin/jailer is owned by 1000:1001, not root; postinst does not run \
             `{SUMS_CHECK}`"
        )
    );

    let mut link = file("link", b"/etc/passwd");
    link.kind = EntryType::Symlink;
    let data = gz(&tar_of(&[link]));
    let members = [
        ("debian-binary", &b"2.0\n"[..]),
        ("control.tar.gz", &control[..]),
        ("data.tar.gz", &data[..]),
    ];
    fs::write(&deb, ar_of(&members)).unwrap();
    assert_eq!(
        check(&deb).unwrap_err().to_string(),
        format!(
            "{}: data.tar.gz: link is a Symlink, not a directory or a regular file",
            deb.display()
        )
    );
}

/// Asserts that a file that is not a package is refused, naming why: no file, too short for an
/// `ar` archive, not an `ar` archive, a truncated or wrong member header, members out of order or
/// missing, a `debian-binary` of another version, a control archive over its size limit, and a
/// control or data archive that is not gzip. Catches a check that passes, or panics on, what dpkg would not install.
#[test]
fn a_file_that_is_not_a_package_is_refused() {
    let base = Base::new("payload-check-format");
    let deb = base.fixture.dir.join("x.deb");
    let read = |bytes: &[u8]| {
        fs::write(&deb, bytes).unwrap();
        let text = read_package(&deb, &mut |_, _| Ok(()))
            .unwrap_err()
            .to_string();
        let malformed = format!("{}: ", deb.display());
        let io = format!("read {}: ", deb.display());
        text.strip_prefix(&malformed)
            .or_else(|| text.strip_prefix(&io))
            .expect("named")
            .to_owned()
    };
    let missing = base.fixture.dir.join("none.deb");
    let err = read_package(&missing, &mut |_, _| Ok(())).unwrap_err();
    assert!(
        err.to_string()
            .starts_with(&format!("read {}: ", missing.display()))
    );
    assert_eq!(read(b"!<ar"), "failed to fill whole buffer");
    assert_eq!(read(b"not an archive at all"), "not an ar archive");
    assert_eq!(read(b"!<arch>\ndebian-binary   "), "unexpected end of file");
    let mut bad = ar_of(&[("debian-binary", b"2.0\n")]);
    bad[8 + 58] = b'x';
    assert_eq!(read(&bad), "not an ar member header");
    let control = odd_control();
    assert_eq!(
        read(&ar_of(&[("control.tar.gz", &control)])),
        "its members are [\"control.tar.gz\"], not debian-binary, control.tar.gz (of at most \
         1048576 bytes) and data.tar.gz"
    );
    let mut big = ar_of(&[("debian-binary", b"2.0\n")]);
    big.extend_from_slice(
        format!(
            "{:<16}{:<12}{:<6}{:<6}{:<8}{:<10}`\n",
            "control.tar.gz",
            0,
            0,
            0,
            100_644,
            (1 << 20) + 1
        )
        .as_bytes(),
    );
    assert_eq!(
        read(&big),
        "its members are [\"debian-binary\", \"control.tar.gz\"], not debian-binary, \
         control.tar.gz (of at most 1048576 bytes) and data.tar.gz"
    );
    assert_eq!(
        read(&ar_of(&[("debian-binary", b"3.0\n")])),
        "debian-binary is not 2.0"
    );
    assert_eq!(
        read(&ar_of(&[
            ("debian-binary", b"2.0\n"),
            ("control.tar.gz", &control)
        ])),
        "its members are [\"debian-binary\", \"control.tar.gz\"], not debian-binary, \
         control.tar.gz and data.tar.gz"
    );
    let bad_control = ar_of(&[("debian-binary", b"2.0\n"), ("control.tar.gz", b"nope")]);
    assert!(read(&bad_control).starts_with("control.tar.gz: "));
    let bad_data = ar_of(&[
        ("debian-binary", b"2.0\n"),
        ("control.tar.gz", &control),
        ("data.tar.gz", b"nope"),
    ]);
    assert!(read(&bad_data).starts_with("data.tar.gz: "));
    let good = fs::read(&base.deb).unwrap();
    assert!(!read(&good[..good.len() - 1]).is_empty());
}
