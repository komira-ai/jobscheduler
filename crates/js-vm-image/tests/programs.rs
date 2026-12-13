//! The two programs run as the build and the guest run them: `js-vm-overlay-init` with stand-ins
//! for `mount`, `pivot_root` and `/sbin/init` under `--root`, and `js-vm-image` on its command
//! line.

use std::fs;
use std::path::Path;
use std::process::Command;

use js_testkit::dir::TestDir;

const INIT: &str = env!("CARGO_BIN_EXE_js-vm-overlay-init");
const IMAGE: &str = env!("CARGO_BIN_EXE_js-vm-image");
const FAKE: &str = env!("CARGO_BIN_EXE_js-vm-image-fake-init");

/// A root holding the stand-ins at the guest's paths, each a symbolic link to the fake: the fake
/// records each run by the path it was run by, so it need not be copied. A copy would hold the
/// file open for writing while another test's `Command` forks, and the child keeps that
/// descriptor until it execs, so running the copy can fail with "Text file busy" (ETXTBSY).
fn guest(dir: &Path) {
    for program in ["usr/bin/mount", "usr/sbin/pivot_root", "usr/sbin/init"] {
        let at = dir.join(program);
        fs::create_dir_all(at.parent().expect("parent")).expect("dir");
        std::os::unix::fs::symlink(FAKE, &at).expect("link");
    }
    std::os::unix::fs::symlink("usr/sbin", dir.join("sbin")).expect("sbin");
}

fn ran(path: &Path) -> String {
    fs::read_to_string(path.with_extension("ran")).unwrap_or_default()
}

/// Catches an init that mounts in another order, starts systemd before the pivot, starts it
/// outside the root, or returns instead of putting init in its place.
#[test]
fn overlay_init_mounts_pivots_and_becomes_init() {
    let dir = TestDir::under(env!("CARGO_TARGET_TMPDIR"), "overlay-init");
    guest(&dir);
    let root = dir.display().to_string();
    let status = Command::new(INIT)
        .args(["--overlay", "/dev/vdb", "--root", &root])
        .status()
        .expect("run");
    assert!(status.success(), "{status}");
    let mount = ran(&dir.join("usr/bin/mount"));
    let lines: Vec<&str> = mount.lines().collect();
    assert_eq!(lines.len(), 2, "{mount}");
    assert!(
        lines[0].ends_with(&format!(" -t ext4 /dev/vdb {root}/overlay")),
        "{mount}"
    );
    assert!(lines[1].contains(&format!(" -t overlay -o lowerdir={root},upperdir={root}/overlay/root,workdir={root}/overlay/work overlay {root}/mnt")), "{mount}");
    assert!(
        ran(&dir.join("usr/sbin/pivot_root")).ends_with(&format!(" {root}/mnt {root}/mnt/rom\n"))
    );
    assert_eq!(ran(&dir.join("sbin/init")), format!("{root} \n"));
}

/// Catches an init that, on a bad command line or a missing init, hangs or exits 0 (the kernel
/// would then not stop the VM), and one that mounts when it is given no device.
#[test]
fn overlay_init_fails_loudly() {
    let dir = TestDir::under(env!("CARGO_TARGET_TMPDIR"), "overlay-init-fails");
    let out = Command::new(INIT).arg("quiet").output().expect("run");
    assert_eq!(out.status.code(), Some(1));
    assert!(
        String::from_utf8_lossy(&out.stderr)
            .starts_with("js-vm-overlay-init: js-vm-overlay-init quiet: ")
    );
    let root = dir.display().to_string();
    let out = Command::new(INIT)
        .args(["--root", &root])
        .output()
        .expect("run");
    assert_eq!(out.status.code(), Some(1));
    assert!(
        String::from_utf8_lossy(&out.stderr)
            .starts_with(&format!("js-vm-overlay-init: start {root}/sbin/init: "))
    );
    guest(&dir);
    let status = Command::new(INIT)
        .args(["--root", &root])
        .status()
        .expect("run");
    assert!(status.success());
    assert_eq!(ran(&dir.join("usr/bin/mount")), "");
    assert_eq!(ran(&dir.join("sbin/init")), format!("{root} \n"));
}

/// Catches a command line that does not exit 2 when malformed, 0 for help, or 1 with the
/// reason when the action fails.
#[test]
fn js_vm_image_exit_statuses() {
    let dir = TestDir::under(env!("CARGO_TARGET_TMPDIR"), "js-vm-image");
    assert_eq!(
        Command::new(IMAGE)
            .arg("nonsense")
            .status()
            .expect("run")
            .code(),
        Some(2)
    );
    assert_eq!(
        Command::new(IMAGE)
            .arg("--help")
            .output()
            .expect("run")
            .status
            .code(),
        Some(0)
    );
    let out = Command::new(IMAGE)
        .args(["deb-tree", "--out"])
        .arg(dir.join("t"))
        .arg(dir.join("absent.deb"))
        .output()
        .expect("run");
    assert_eq!(out.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&out.stderr).starts_with("js-vm-image: read "));
    fs::write(dir.join("k"), b"ELF").expect("k");
    let out = Command::new(IMAGE)
        .args(["image", "--name", "blackbox", "--kernel"])
        .arg(dir.join("k"))
        .arg("--rootfs")
        .arg(dir.join("k"))
        .arg("--out")
        .arg(dir.join("image"))
        .arg("--reference")
        .arg(dir.join("ref"))
        .output()
        .expect("run");
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert!(
        fs::read_to_string(dir.join("ref"))
            .expect("ref")
            .starts_with("blackbox@sha256:")
    );
}
