//! A profile with mount grants under the real `sandbox-exec` on a macOS runner, as the
//! runner's own user, laid out as the agent lays out a job start's mounts
//! (`docs/design/job-rootfs.md` 5.2 and 5.4): two mount roots are read denies, a read-only
//! `no_exec` tree and a read-write `no_exec` output below them are granted, and the run
//! reaches each through a link in its own directory. The same scene also holds the local-mounts
//! test: a file system mounted below the run directory under a policy with local mounts, and
//! refused everywhere else. Each refusal has a control: the same step without the sandbox must
//! succeed, or the refusal proves nothing.

#![cfg(target_os = "macos")]

use std::ffi::OsString;
use std::os::unix::fs::{PermissionsExt as _, symlink};
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

use js_mac_pool::seatbelt::{
    AbsPath, Caps, MountGrant, Net, Policy, Profile, ReadModel, SlotLayout,
};

/// A scratch tree under the build's own target directory, removed when dropped:
///
/// - `run/` the run's directory (writable), with `run/tree` and `run/out` links to the
///   mounts, as the agent makes `exec/<rest>`;
/// - `roots/ro/tree/` the read-only mount, holding `input` and the script `tool`;
/// - `roots/ro/other/` a tree below the same root that this run was not given, holding
///   `secret`;
/// - `roots/rw/out/` the read-write mount, holding the script `tool`.
struct Scene {
    base: PathBuf,
    run: PathBuf,
    ro_root: PathBuf,
    rw_root: PathBuf,
    tree: PathBuf,
    other: PathBuf,
    out: PathBuf,
}

/// A script that prints `ran`: what a `no_exec` mount must not let a job start.
const TOOL: &str = "#!/bin/sh\necho ran\n";

impl Scene {
    fn new(tag: &str) -> Self {
        let root = Path::new(env!("CARGO_TARGET_TMPDIR"));
        let base = root.join(format!("mac-pool-mounts-{tag}-{}", std::process::id()));
        let made = |path: &Path| {
            std::fs::create_dir_all(path).expect("scratch directory");
            path.canonicalize().expect("canonical scratch directory")
        };
        let base = made(&base);
        let run = made(&base.join("run"));
        let ro_root = made(&base.join("roots/ro"));
        let rw_root = made(&base.join("roots/rw"));
        let tree = made(&ro_root.join("tree"));
        let other = made(&ro_root.join("other"));
        let out = made(&rw_root.join("out"));
        std::fs::write(tree.join("input"), "the input\n").expect("input");
        std::fs::write(other.join("secret"), "not this run's\n").expect("secret");
        for dir in [&tree, &out] {
            let tool = dir.join("tool");
            std::fs::write(&tool, TOOL).expect("tool");
            std::fs::set_permissions(&tool, std::fs::Permissions::from_mode(0o755)).expect("mode");
        }
        symlink(&tree, run.join("tree")).expect("tree link");
        symlink(&out, run.join("out")).expect("out link");
        Self {
            base,
            run,
            ro_root,
            rw_root,
            tree,
            other,
            out,
        }
    }

    /// The policy of a run given the two mounts, with both mount roots denied, as the agent
    /// builds it.
    fn policy(&self) -> Policy {
        let abs = |path: &Path| AbsPath::new(path).expect("absolute path");
        let layout = SlotLayout {
            trees: None,
            run: abs(&self.run),
            uid_entry: None,
            inputs: vec![abs(&self.run.join("tree"))],
            read_denies: vec![abs(&self.ro_root), abs(&self.rw_root)],
            mounts: vec![
                MountGrant {
                    path: abs(&self.tree),
                    write: false,
                    no_exec: true,
                },
                MountGrant {
                    path: abs(&self.out),
                    write: true,
                    no_exec: true,
                },
            ],
        };
        let caps = Caps {
            net: Net::Off,
            read_model: ReadModel::Open,
        };
        Policy::base(layout, caps).expect("policy")
    }

    /// Runs `program args` under the generated profile of [`Scene::policy`].
    fn sandboxed(&self, program: &str, args: &[OsString]) -> Output {
        let profile = Profile::for_policy(&self.policy()).expect("profile");
        let argv = profile.argv(AbsPath::parse(program).expect("program"), args);
        Command::new(&argv[0])
            .args(&argv[1..])
            .output()
            .expect("sandbox-exec starts")
    }
}

impl Drop for Scene {
    fn drop(&mut self) {
        // Best effort: the runner is discarded anyway.
        let _ = std::fs::remove_dir_all(&self.base);
    }
}

fn os(path: &Path) -> OsString {
    path.as_os_str().to_owned()
}

fn control(program: &str, args: &[OsString]) -> Output {
    Command::new(program)
        .args(args)
        .output()
        .expect("control starts")
}

fn describe(out: &Output) -> String {
    format!(
        "{:?} {} {}",
        out.status,
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    )
}

/// Asserts that a run reads its read-only mount through its link and directly, though the
/// mount's root is a read deny, and does not read a tree below the same root that it was not
/// given. Catches a grant that does not reopen the mount under its root's deny (the job could
/// not read its inputs) and one that reopens the whole root (a job could read another run's
/// mount).
#[test]
fn a_run_reads_its_mount_under_a_denied_root_and_nothing_else_there() {
    let scene = Scene::new("read");
    for path in [scene.run.join("tree/input"), scene.tree.join("input")] {
        let out = scene.sandboxed("/bin/cat", &[os(&path)]);
        assert!(out.status.success(), "{path:?}: {}", describe(&out));
        assert_eq!(String::from_utf8_lossy(&out.stdout), "the input\n");
    }
    let secret = scene.other.join("secret");
    let out = control("/bin/cat", &[os(&secret)]);
    assert!(out.status.success(), "control: {}", describe(&out));
    let out = scene.sandboxed("/bin/cat", &[os(&secret)]);
    assert!(!out.status.success(), "{}", describe(&out));
}

/// Asserts that a run writes into its read-write mount through its link, and cannot write
/// into its read-only mount by either path, nor replace the read-only mount's link. Catches
/// a write grant missing from the read-write mount (the job's output could not be
/// committed), and one given to the read-only mount (a job could change its inputs on the
/// host).
#[test]
fn a_run_writes_only_its_read_write_mount() {
    let scene = Scene::new("write");
    let made = scene.run.join("out/made");
    let out = scene.sandboxed("/usr/bin/touch", &[os(&made)]);
    assert!(out.status.success(), "{}", describe(&out));
    assert!(scene.out.join("made").exists());

    let probe = scene.tree.join("probe");
    let out = control("/usr/bin/touch", &[os(&probe)]);
    assert!(out.status.success(), "control: {}", describe(&out));
    std::fs::remove_file(&probe).expect("control's file");
    for path in [scene.run.join("tree/new"), scene.tree.join("new")] {
        let out = scene.sandboxed("/usr/bin/touch", &[os(&path)]);
        assert!(!out.status.success(), "{path:?}: {}", describe(&out));
    }
    assert!(!scene.tree.join("new").exists());
    let out = scene.sandboxed("/bin/rm", &[os(&scene.run.join("tree"))]);
    assert!(!out.status.success(), "{}", describe(&out));
    assert!(scene.run.join("tree").symlink_metadata().is_ok());
}

/// Asserts that a program in a `no_exec` mount, read-only or read-write, is not started from
/// inside the sandbox, while the same program starts without it. Catches a `no_exec` mount
/// whose files a job can run, such as a tool planted in the output directory.
#[test]
fn nothing_in_a_no_exec_mount_runs() {
    let scene = Scene::new("exec");
    for tool in [scene.tree.join("tool"), scene.out.join("tool")] {
        let out = control("/bin/sh", &[OsString::from("-c"), os(&tool)]);
        assert!(out.status.success(), "control {tool:?}: {}", describe(&out));
        assert_eq!(String::from_utf8_lossy(&out.stdout), "ran\n");
        let out = scene.sandboxed("/bin/sh", &[OsString::from("-c"), os(&tool)]);
        assert!(!out.status.success(), "{tool:?}: {}", describe(&out));
        assert!(!String::from_utf8_lossy(&out.stdout).contains("ran"));
    }
}

/// Starts `/sbin/mount_devfs devfs AT` as root through `sudo`: under `policy`'s profile, or
/// without a sandbox when `policy` is `None` (the control). Root starts `sandbox-exec`, so the
/// mount runs as root inside the profile, as in `mounting_is_refused` of `runner.rs`: the
/// refusal is the profile's `file-mount`, never the owner check of an unprivileged mount.
fn mount_devfs(policy: Option<&Policy>, at: &Path) -> Output {
    let mount = [OsString::from("devfs"), os(at)];
    let mut argv = vec![OsString::from("-n")];
    match policy {
        Some(policy) => {
            let profile = Profile::for_policy(policy).expect("profile");
            let program = AbsPath::parse("/sbin/mount_devfs").expect("program");
            argv.extend(profile.argv(program, &mount));
        }
        None => {
            argv.push(OsString::from("/sbin/mount_devfs"));
            argv.extend(mount);
        }
    }
    control("/usr/bin/sudo", &argv)
}

/// Unmounts `at` as root; the result is ignored by a caller that only cleans up.
fn unmount(at: &Path) -> Output {
    let argv = [
        OsString::from("-n"),
        OsString::from("/sbin/umount"),
        os(at),
    ];
    control("/usr/bin/sudo", &argv)
}

/// Whether `/sbin/mount` lists a file system mounted at `at`.
fn is_mounted(at: &Path) -> bool {
    let listed = control("/sbin/mount", &[]).stdout;
    let line = format!(" on {} (", at.display());
    String::from_utf8_lossy(&listed).contains(&line)
}

/// Asserts, under `sandbox-exec` started as root, that a policy with local mounts lets a run
/// mount a file system at a directory below its run directory (the mount is listed, and
/// unmounting it as root removes it), and refuses the mount at the run directory itself, at a
/// directory beside it, and below the run directory under the same policy without local mounts,
/// each with `EPERM` and nothing mounted. The control mounts the same directory without a
/// sandbox. Catches a mount grant that reaches the run directory or places outside it, one
/// missing so that a run cannot mount where it may, and a grant that is on by default.
#[test]
fn local_mounts_allow_a_mount_below_the_run_directory_and_nowhere_else() {
    let scene = Scene::new("local-mounts");
    let probe = [OsString::from("-n"), OsString::from("true")];
    let sudo = control("/usr/bin/sudo", &probe);
    assert!(
        sudo.status.success(),
        "the runner has passwordless sudo: {}",
        describe(&sudo)
    );
    let below = scene.run.join("mountpoint");
    let beside = scene.base.join("beside");
    for dir in [&below, &beside] {
        std::fs::create_dir_all(dir).expect("mount point");
    }

    let free = mount_devfs(None, &below);
    let landed = is_mounted(&below);
    let _ = unmount(&below);
    assert!(free.status.success(), "control mount: {}", describe(&free));
    assert!(landed, "the control's mount is listed");
    assert!(!is_mounted(&below), "control mount is gone");

    let local = scene.policy().with_local_mounts();
    let plain = scene.policy();
    let cases: [(&str, &Policy, &Path, bool); 4] = [
        ("below the run dir", &local, below.as_path(), true),
        ("the run dir itself", &local, scene.run.as_path(), false),
        ("beside the run dir", &local, beside.as_path(), false),
        ("no local mounts", &plain, below.as_path(), false),
    ];
    for (name, policy, at, expected) in cases {
        let out = mount_devfs(Some(policy), at);
        let listed = is_mounted(at);
        let _ = unmount(at);
        let ok = out.status.success();
        assert_eq!(ok, expected, "{name}: {}", describe(&out));
        assert_eq!(listed, expected, "{name}: listed");
        assert!(!is_mounted(at), "{name}: still mounted");
        if !expected {
            let stderr = String::from_utf8_lossy(&out.stderr).into_owned();
            assert!(stderr.contains("not permitted"), "{name}: {stderr}");
        }
    }
}
