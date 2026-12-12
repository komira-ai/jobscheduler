//! The amd64 js-agent package with the VM files (`release deb --vm`): what it holds, its control
//! file, the check of its VM files once written, and its refusals. The VM files are built by
//! `js-vm-image`'s own builder from small stand-ins of its inputs.

use std::io::{Read as _, Write as _};
use std::path::{Path, PathBuf};

use js_testkit::dir::TestDir;
use js_vm_image::payload::{self, Inputs};
use js_vm_image::payload_read::{Checked, read_package};

use super::*;

const VERSION: Version = Version {
    major: 1,
    minor: 2,
    patch: 3,
};

/// The Firecracker release the stand-in archive is laid out as.
const FC: &str = "v1.18.0";

/// A scratch directory of its own for one test.
fn scratch(name: &str) -> TestDir {
    TestDir::under(std::env::temp_dir(), name)
}

/// The gzip-compressed tar of `members`, each a regular file.
fn tgz(members: &[(String, &[u8])]) -> Vec<u8> {
    let mut tar = tar::Builder::new(Vec::new());
    for (path, bytes) in members {
        let mut header = tar::Header::new_gnu();
        header.set_size(bytes.len() as u64);
        header.set_mode(0o755);
        header.set_cksum();
        tar.append_data(&mut header, path, *bytes).expect("member");
    }
    let mut gz = flate2::write::GzEncoder::new(Vec::new(), Compression::fast());
    gz.write_all(&tar.into_inner().expect("tar")).expect("gzip");
    gz.finish().expect("gzip")
}

/// The stand-in inputs of the VM files under `dir`, the directory `js-vm-image` builds of them
/// (`<dir>/vm`, laid out as `//packaging/js-agent-vm:files` is), and the image's reference.
fn vm_dir(dir: &TestDir) -> (PathBuf, String) {
    let kernel = dir.join("kernel");
    let rootfs = dir.join("rootfs");
    std::fs::write(&kernel, b"vmlinux, built").expect("kernel");
    std::fs::write(&rootfs, b"rootfs.ext4, built and shrunk").expect("rootfs");
    let image = dir.join("image");
    let reference =
        js_vm_image::manifest::write("blackbox", &kernel, &rootfs, &image).expect("image");
    let driver = dir.join("js-vmm");
    std::fs::write(&driver, b"js-vmm, built").expect("driver");
    let release = format!("release-{FC}-x86_64");
    let members = [
        (
            format!("{release}/firecracker-{FC}-x86_64"),
            &b"firecracker"[..],
        ),
        (format!("{release}/jailer-{FC}-x86_64"), &b"jailer"[..]),
        (format!("{release}/LICENSE"), &b"Apache License"[..]),
        (format!("{release}/NOTICE"), &b"notice"[..]),
        (format!("{release}/THIRD-PARTY"), &b"third party"[..]),
    ];
    let firecracker = dir.join("firecracker.tgz");
    std::fs::write(&firecracker, tgz(&members)).expect("release");
    let inputs = Inputs {
        driver,
        firecracker,
        firecracker_version: FC.to_owned(),
        image,
        work: dir.join("work"),
    };
    let out = dir.join("vm");
    payload::build(&inputs, &out).expect("the VM files");
    (out, reference)
}

/// A js-agent binary that holds the marker of [`VERSION`], written to `<dir>/js-agent`.
fn binary(dir: &TestDir) -> PathBuf {
    let path = dir.join("js-agent");
    let mut bytes = b"\x7fELF....".to_vec();
    bytes.extend_from_slice(version_marker(VERSION).as_bytes());
    std::fs::write(&path, bytes).expect("binary");
    path
}

/// The arguments of a run in `dir` for `platform` with the VM files `vm`.
fn args(dir: &TestDir, platform: Platform, vm: Option<PathBuf>) -> DebArgs {
    DebArgs {
        binary: binary(dir),
        version: VERSION,
        platform,
        vm,
        out: dir.join("out"),
    }
}

/// Every file of the package `deb` with its mode and bytes, in the archive's order, and the
/// package's control archive.
fn contents(
    deb: &Path,
) -> (
    Vec<(String, u32, Vec<u8>)>,
    js_vm_image::payload_read::Control,
) {
    let mut all = Vec::new();
    let control = read_package(deb, &mut |item, reader| {
        assert_eq!(item.owner, (0, 0), "{}", item.path);
        if !item.directory {
            let mut bytes = Vec::new();
            reader.read_to_end(&mut bytes).expect("read");
            all.push((item.path.clone(), item.mode, bytes));
        }
        Ok(())
    })
    .expect("the package reads back");
    (all, control)
}

/// Asserts that the amd64 package made with `--vm` holds js-agent's own files and every VM file,
/// at its path and mode, with the bytes the VM directory holds, and nothing else; that its
/// control file depends on e2fsprogs and conflicts with and replaces js-vm-payload, exactly as
/// written here; that its postinst is js-agent's, which checks the store; and that it passes the
/// check of its VM files, which reports the version and the guest image's reference. Catches a
/// release whose amd64 package lacks a file the hosts' `--vm-driver` and `--vm-store` name, puts
/// one at another path, or would not install beside a js-vm-payload package.
#[test]
fn an_amd64_package_with_the_vm_files_holds_them_and_passes_their_check() {
    let dir = scratch("deb-vm");
    let (vm, reference) = vm_dir(&dir);
    let line = run(&args(&dir, Platform::LinuxX86_64, Some(vm.clone()))).expect("the run passes");
    let deb = dir.join("out/js-agent_1.2.3_amd64.deb");
    assert!(
        line.starts_with("js-agent_1.2.3_amd64.deb: sha256 "),
        "{line}"
    );

    let (all, control) = contents(&deb);
    let mut want: Vec<(String, u32, Vec<u8>)> = FILES
        .iter()
        .map(|file| {
            let bytes = file.text.map_or_else(
                || std::fs::read(dir.join("js-agent")).expect("binary"),
                |text| text.as_bytes().to_vec(),
            );
            (file.path.to_owned(), file.mode, bytes)
        })
        .collect();
    for file in payload::files() {
        let bytes = std::fs::read(vm.join(file.path.trim_start_matches('/'))).expect("VM file");
        want.push((file.path, file.mode, bytes));
    }
    want.sort();
    assert_eq!(all, want);

    let size: usize = want.iter().map(|(_, _, bytes)| bytes.len()).sum();
    assert_eq!(
        control.control,
        format!(
            "Package: js-agent\nVersion: 1.2.3\nArchitecture: amd64\n\
             Maintainer: komira-ai <noreply@komira.com>\nInstalled-Size: {}\n\
             Depends: systemd | systemd-standalone-sysusers, e2fsprogs\n\
             Conflicts: js-vm-payload\nReplaces: js-vm-payload\n\
             Section: admin\nPriority: optional\n\
             Homepage: https://github.com/komira-ai/jobscheduler\n\
             Description: job scheduler agent: runs the jobs a lease server leases to this host\n \
             js-agent joins a js-lease-server pool and runs the jobs it is leased in containers.\n \
             .\n \
             The package installs the program, the systemd units of a host that runs jobs with crun, their\n \
             job user and the host setup script. It starts and enables nothing: place the host's files, then start a unit.\n",
            size.div_ceil(1024)
        )
    );
    assert_eq!(control.postinst.as_deref(), Some(POSTINST));
    assert_eq!(
        js_vm_image::payload_read::check(&deb).expect("the check passes"),
        Checked {
            version: "1.2.3".to_owned(),
            reference,
        }
    );
}

/// Asserts that without `--vm` neither package holds a VM file or names e2fsprogs or
/// js-vm-payload, so the pull request check's amd64 package and the arm64 package are js-agent
/// alone. Catches VM relations on a package that carries no VM file, which would make apt fetch
/// e2fsprogs or remove a package for nothing.
#[test]
fn without_vm_files_a_package_names_none_of_their_relations() {
    for platform in Platform::ALL {
        let dir = scratch(&format!("deb-no-vm-{}", platform.name()));
        run(&args(&dir, platform, None)).expect("the run passes");
        let deb = dir.join("out").join(file_name(VERSION, platform));
        let (all, control) = contents(&deb);
        let paths: Vec<&str> = all.iter().map(|(path, _, _)| path.as_str()).collect();
        let mut own: Vec<&str> = FILES.iter().map(|file| file.path).collect();
        own.sort_unstable();
        assert_eq!(paths, own, "{}", platform.name());
        assert_eq!(
            control.field("Depends"),
            Some("systemd | systemd-standalone-sysusers")
        );
        assert_eq!(control.field("Conflicts"), None);
        assert_eq!(control.field("Replaces"), None);
    }
}

/// Asserts the refusals of `--vm`, each before anything is written: with `linux-arm64`, whose
/// package carries no VM files, by name; and a VM directory that lacks a file, naming it. Catches
/// an arm64 package with x86_64 binaries in it, and an amd64 package short of a VM file.
#[test]
fn vm_files_for_arm64_or_short_of_a_file_are_refused_and_nothing_is_written() {
    let dir = scratch("deb-vm-refused");
    let (vm, _) = vm_dir(&dir);
    let result = run(&args(&dir, Platform::LinuxArm64, Some(vm.clone())));
    assert_eq!(
        result,
        Err(Error::VmNotForPlatform {
            platform: "linux-arm64"
        })
    );
    assert_eq!(
        result.unwrap_err().to_string(),
        "--vm is for linux-x86_64 alone: the linux-arm64 package carries no VM files"
    );
    let jailer = vm.join("var/lib/js-vm/bin/jailer");
    std::fs::remove_file(&jailer).expect("remove");
    let Err(Error::Io { path, .. }) = run(&args(&dir, Platform::LinuxX86_64, Some(vm))) else {
        panic!("a missing VM file must fail");
    };
    assert_eq!(path, jailer.display().to_string());
    assert!(!dir.join("out").exists());
}

/// Asserts that a package whose VM files fail their check, here a store file that differs from
/// the `SHA256SUMS` laid beside it, is an error naming the package and the file, and that the
/// package is removed. Catches a release that publishes an amd64 package whose postinst would
/// fail every install.
#[test]
fn a_package_whose_vm_files_fail_their_check_is_removed() {
    let dir = scratch("deb-vm-check");
    let (vm, _) = vm_dir(&dir);
    std::fs::write(vm.join("var/lib/js-vm/base/vmlinux"), b"another kernel").expect("write");
    let deb = dir.join("out/js-agent_1.2.3_amd64.deb");
    let Err(Error::VmFilesCheck { path, why }) = run(&args(&dir, Platform::LinuxX86_64, Some(vm)))
    else {
        panic!("the check must fail");
    };
    assert_eq!(path, deb.display().to_string());
    assert!(
        why.contains("/usr/share/js-agent/vm/SHA256SUMS does not name every store file"),
        "{why}"
    );
    assert!(!deb.exists());
    let error = Error::VmFilesCheck {
        path: "p.deb".to_owned(),
        why: "w".to_owned(),
    };
    assert_eq!(
        error.to_string(),
        "the VM files of p.deb fail their check, so it was removed: w"
    );
}
