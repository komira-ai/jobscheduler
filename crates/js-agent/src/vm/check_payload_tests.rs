//! The start check against the VM payload package itself: a package built by `js-vm-image`'s
//! `payload` action (the code the release's package is built with) from stand-ins of its inputs,
//! its files put on a host made of maps at the paths the package installs them. The host passes
//! the check with the driver and the store the package names; each file of the package the check
//! reads, taken away, fails the check naming it; and the package's postinst, run as dpkg runs it,
//! accepts the files it installed and refuses a changed one.

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use js_testkit::dir::TestDir;
use js_vm_image::payload::{self, DRIVER, Inputs, POSTINST, STORE};
use js_vm_image::payload_read::read_package;

use super::start_check;
use super::tests::{Host, good};

/// The Firecracker release the stand-in archive is laid out as.
const FC: &str = "v1.18.0";

/// A gzip-compressed tar laid out as Firecracker's release archive of [`FC`].
fn release() -> Vec<u8> {
    let dir = format!("release-{FC}-x86_64");
    let gzip = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
    let mut tar = tar::Builder::new(gzip);
    let members = [
        (format!("{dir}/firecracker-{FC}-x86_64"), "firecracker"),
        (format!("{dir}/jailer-{FC}-x86_64"), "jailer"),
        (format!("{dir}/LICENSE"), "license"),
        (format!("{dir}/NOTICE"), "notice"),
        (format!("{dir}/THIRD-PARTY"), "third party"),
    ];
    for (path, text) in members {
        let mut header = tar::Header::new_gnu();
        header.set_size(text.len() as u64);
        header.set_mode(0o755);
        header.set_cksum();
        tar.append_data(&mut header, path, text.as_bytes()).unwrap();
    }
    tar.into_inner().unwrap().finish().unwrap()
}

/// The package built from stand-ins under `dir`, and its files by the path it installs them at.
fn package(dir: &TestDir) -> (PathBuf, BTreeMap<PathBuf, Vec<u8>>) {
    let (kernel, rootfs) = (dir.join("kernel"), dir.join("rootfs"));
    fs::write(&kernel, b"vmlinux").unwrap();
    fs::write(&rootfs, b"rootfs.ext4").unwrap();
    let image = dir.join("image");
    js_vm_image::manifest::write("guest", &kernel, &rootfs, &image).unwrap();
    let (driver, firecracker) = (dir.join("js-vmm"), dir.join("firecracker.tgz"));
    fs::write(&driver, b"js-vmm").unwrap();
    fs::write(&firecracker, release()).unwrap();
    let inputs = Inputs {
        version: "1.2.3".to_owned(),
        driver,
        firecracker,
        firecracker_version: FC.to_owned(),
        image,
        work: dir.join("work"),
    };
    let deb = dir.join("js-vm-payload.deb");
    payload::build(&inputs, &deb).unwrap();
    let mut files = BTreeMap::new();
    read_package(&deb, &mut |item, reader| {
        if !item.directory {
            let mut bytes = Vec::new();
            reader.read_to_end(&mut bytes).unwrap();
            files.insert(PathBuf::from(&item.path), bytes);
        }
        Ok(())
    })
    .unwrap();
    (deb, files)
}

/// [`good`] with no driver and no store of its own, holding the package's `files` instead.
fn host_of(files: &BTreeMap<PathBuf, Vec<u8>>) -> Host {
    let mut host = good();
    host.files
        .retain(|path, _| !path.starts_with("/store") && path != Path::new(DRIVER));
    host.files.extend(files.clone());
    host
}

/// Asserts that a host holding the package's files at the paths it installs them passes the
/// start check with the driver and store the package names, and that each file of the package
/// the check reads (the driver, the guest image's manifest, kernel and root disk, the binaries'
/// manifest, Firecracker and the jailer), taken away alone, fails the check with a line that
/// names that file. Catches a package that leaves out, or puts elsewhere, a file the agent
/// needs, and an agent whose refusal does not say which payload file it lacks.
#[test]
fn the_payload_package_holds_every_file_the_start_check_reads() {
    let dir = TestDir::under(std::env::temp_dir(), "vm-check-payload");
    let (_, files) = package(&dir);
    let (driver, store) = (Path::new(DRIVER), Path::new(STORE));
    assert!(start_check(&host_of(&files), driver, store).is_ok());
    let read: Vec<String> = payload::store_files()
        .into_iter()
        .map(|(path, _)| format!("{STORE}/{path}"))
        .chain([DRIVER.to_owned()])
        .collect();
    for path in &read {
        let mut host = host_of(&files);
        host.remove(path);
        let why = start_check(&host, driver, store).unwrap_err().to_string();
        assert!(why.contains(path.as_str()), "{path}: {why}");
    }
}

/// Runs the package's postinst with `arg` under `sh`, as dpkg runs it for a package installed
/// into `root`; returns its exit code and what it printed.
fn postinst(root: &Path, script: &Path, arg: &str) -> (Option<i32>, String) {
    let ran = Command::new("/bin/sh")
        .arg(script)
        .arg(arg)
        .env("DPKG_ROOT", root)
        .output()
        .unwrap();
    (
        ran.status.code(),
        String::from_utf8_lossy(&ran.stdout).into_owned(),
    )
}

/// Asserts that the package's postinst, run for `configure` over the package's files unpacked
/// into a root, exits 0; that once the jailer is changed it exits 1 naming that file alone; and
/// that it checks nothing for another step of dpkg. Catches an install that leaves the host
/// with store files that differ from the ones the package was built with.
#[test]
fn the_postinst_checks_the_store_against_the_packaged_sums() {
    let dir = TestDir::under(std::env::temp_dir(), "vm-payload-postinst");
    let (_, files) = package(&dir);
    let root = dir.join("root");
    for (path, bytes) in &files {
        let at = root.join(path.strip_prefix("/").unwrap());
        fs::create_dir_all(at.parent().unwrap()).unwrap();
        fs::write(at, bytes).unwrap();
    }
    let script = dir.join("postinst");
    fs::write(&script, POSTINST).unwrap();
    assert_eq!(
        postinst(&root, &script, "configure"),
        (Some(0), String::new())
    );
    fs::write(root.join("var/lib/js-vm/bin/jailer"), b"another jailer").unwrap();
    assert_eq!(
        postinst(&root, &script, "configure"),
        (Some(1), "bin/jailer: FAILED\n".to_owned())
    );
    assert_eq!(
        postinst(&root, &script, "abort-upgrade"),
        (Some(0), String::new())
    );
}
