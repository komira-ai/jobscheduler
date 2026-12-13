//! The start check against the VM files of js-agent's amd64 package: a directory built by
//! `js-vm-image`'s `payload` action (the code the release builds the package's VM files with)
//! from stand-ins of its inputs, its files read from the directory and put on a host made of maps
//! at the paths the package installs them. The host passes the check with the driver and the
//! store the package names, and each file the check reads, taken away, fails the check naming it.

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use js_testkit::dir::TestDir;
use js_vm_image::payload::{self, DRIVER, Inputs, STORE};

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

/// The VM files built from stand-ins under `dir`, by the path the package installs them at.
fn package(dir: &TestDir) -> BTreeMap<PathBuf, Vec<u8>> {
    let (kernel, rootfs) = (dir.join("kernel"), dir.join("rootfs"));
    fs::write(&kernel, b"vmlinux").unwrap();
    fs::write(&rootfs, b"rootfs.ext4").unwrap();
    let image = dir.join("image");
    js_vm_image::manifest::write("guest", &kernel, &rootfs, &image).unwrap();
    let (driver, firecracker) = (dir.join("js-vmm"), dir.join("firecracker.tgz"));
    fs::write(&driver, b"js-vmm").unwrap();
    fs::write(&firecracker, release()).unwrap();
    let inputs = Inputs {
        driver,
        firecracker,
        firecracker_version: FC.to_owned(),
        image,
        work: dir.join("work"),
    };
    let out = dir.join("out");
    payload::build(&inputs, &out).unwrap();
    payload::files()
        .into_iter()
        .map(|file| {
            let at = out.join(file.path.trim_start_matches('/'));
            (PathBuf::from(file.path), fs::read(at).unwrap())
        })
        .collect()
}

/// [`good`] with no driver and no store of its own, holding the package's `files` instead.
fn host_of(files: &BTreeMap<PathBuf, Vec<u8>>) -> Host {
    let mut host = good();
    host.files
        .retain(|path, _| !path.starts_with("/store") && path != Path::new(DRIVER));
    host.files.extend(files.clone());
    host
}

/// Asserts that a host holding the VM files of js-agent's amd64 package at the paths it installs
/// them passes the start check with the driver and store the package names, and that each file
/// the check reads (the driver, the guest image's manifest, kernel and root disk, the binaries'
/// manifest, Firecracker and the jailer), taken away alone, fails the check with a line that
/// names that file. Catches a package that leaves out, or puts elsewhere, a file the agent
/// needs, and an agent whose refusal does not say which VM file it lacks.
#[test]
fn the_vm_files_js_agents_amd64_package_carries_are_every_file_the_start_check_reads() {
    let dir = TestDir::under(std::env::temp_dir(), "vm-check-files");
    let files = package(&dir);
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
