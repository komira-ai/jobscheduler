//! The held script `tools/held/vm-probe/vm_probe.sh`, run by `bash` with stand-ins first on
//! `PATH` and a directory of the test as its `--sysroot` (the CPU, the kernel, `/dev/kvm`, the
//! cgroup file system and the VMM's `/proc` entry are files there): an `id` that answers the uid
//! it is told, a `getent` that finds no user unless told to, a `chown` and an `rmdir` that log
//! their arguments, a `debugfs` that logs the commands it would write and lists the probe's
//! guest script, a `socat` that writes the nonce of the seed disk (or the one it is told) where
//! the host's listener would, and a `jailer` that logs its arguments, puts a VMM process in the
//! probe's cgroup with the memory, uid and seccomp it is told, waits for the listener's nonce and
//! prints the guest's console lines; it empties the cgroup once the script writes `cgroup.kill`.
//! So each test pins what the script runs, that a dry run is the default and changes nothing,
//! each check's verdict, and what it refuses. Nothing boots and no host is read: the real
//! `jailer` and Firecracker are never started.
//!
//! The script uses GNU `date`, `sed` and `cp`, so the tests run on Linux.
#![cfg(target_os = "linux")]

use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use js_testkit::spawn::install_script;

/// The script under test, relative to the repository root.
const SCRIPT: &str = "tools/held/vm-probe/vm_probe.sh";

/// The guest's console when every check passes.
const CONSOLE_OK: &str = "VMPROBE ready\nVMPROBE root ok\nVMPROBE systemd ok\nVMPROBE vsock ok\n\
VMPROBE cgroup2 ok\nVMPROBE fuse ok\nVMPROBE overlay ok\nVMPROBE userns ok\nVMPROBE crun ok\n\
VMPROBE filled 540000000\nVMPROBE done";

/// The repository root.
fn root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../..")
        .canonicalize()
        .unwrap()
}

/// What one run of the script did.
#[derive(Debug)]
struct Ran {
    status: i32,
    stdout: String,
    stderr: String,
}

/// A scratch directory of its own for each test: the stand-ins in `bin/`, the sysroot in
/// `sys/`, the files the probe is given in `files/`, its `--out-dir` in `out/`, and the
/// stand-ins' logs at the top.
struct Rig {
    dir: PathBuf,
    /// Extra environment of the stand-ins.
    env: Vec<(String, String)>,
    /// Removes the directory when the rig is dropped.
    _scratch: js_testkit::dir::TestDir,
}

impl Rig {
    fn new(name: &str) -> Rig {
        let scratch = js_testkit::dir::TestDir::under(
            env!("CARGO_TARGET_TMPDIR"),
            &format!("vm-probe-{name}"),
        );
        let dir = scratch.path().to_path_buf();
        for sub in [
            "bin",
            "out",
            "files",
            "sys/proc/sys/kernel",
            "sys/dev",
            "sys/sys/fs/cgroup",
        ] {
            fs::create_dir_all(dir.join(sub)).unwrap();
        }
        fs::write(
            dir.join("sys/proc/cpuinfo"),
            "processor\t: 0\nmodel name\t: Intel(R) Xeon(R) CPU E5-4669 v4 @ 2.20GHz\n\
             processor\t: 1\nmodel name\t: Intel(R) Xeon(R) CPU E5-4669 v4 @ 2.20GHz\n",
        )
        .unwrap();
        fs::write(
            dir.join("sys/proc/sys/kernel/osrelease"),
            "7.0.0-43-generic\n",
        )
        .unwrap();
        fs::write(dir.join("sys/dev/kvm"), "").unwrap();
        fs::write(
            dir.join("sys/sys/fs/cgroup/cgroup.controllers"),
            "cpu memory pids\n",
        )
        .unwrap();
        fs::write(
            dir.join("sys/sys/fs/cgroup/cgroup.subtree_control"),
            "cpu memory pids\n",
        )
        .unwrap();
        for file in ["firecracker", "vmlinux", "rootfs.ext4"] {
            fs::write(dir.join("files").join(file), format!("{file}\n")).unwrap();
        }
        let bin = dir.join("bin");
        install_script(
            &bin.join("id"),
            "#!/bin/sh\necho \"${FAKE_UID:-0}\"\n",
            "755",
        );
        install_script(
            &bin.join("getent"),
            "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$FAKE_DIR/getent.log\"\n\
             [ -n \"${FAKE_USER:-}\" ] && { echo \"$FAKE_USER\"; exit 0; }\nexit 2\n",
            "755",
        );
        install_script(
            &bin.join("chown"),
            "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$FAKE_DIR/chown.log\"\n",
            "755",
        );
        install_script(
            &bin.join("rmdir"),
            "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$FAKE_DIR/rmdir.log\"\n",
            "755",
        );
        install_script(
            &bin.join("debugfs"),
            "#!/bin/sh\nif [ \"$1\" = -w ]; then cp \"$3\" \"$FAKE_DIR/debugfs.cmds\"; exit 0; fi\n\
             [ -n \"${FAKE_UNWRITTEN:-}\" ] || echo vmprobe-guest\n",
            "755",
        );
        install_script(
            &bin.join("socat"),
            "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$FAKE_DIR/socat.log\"\n\
             a=${1#UNIX-LISTEN:}; a=${a%%,*}; f=${2#SYSTEM:tee }\n\
             nonce=${FAKE_NONCE:-$(head -c 64 \"$(dirname \"$a\")/seed.img\")}\n\
             printf '%s\\n' \"$nonce\" > \"$f.part\"; mv \"$f.part\" \"$f\"\n",
            "755",
        );
        install_script(
            &bin.join("jailer"),
            "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$FAKE_DIR/jailer.log\"\n\
             while [ \"$#\" -gt 0 ]; do case \"$1\" in --chroot-base-dir) base=$2;; \
             --parent-cgroup) parent=$2;; --uid) uid=$2;; esac; shift; done\n\
             leaf=\"$FAKE_DIR/sys/sys/fs/cgroup/$parent\"\n\
             echo 4242 > \"$leaf/cgroup.procs\"\n\
             echo \"${FAKE_MEM_CURRENT:-600000000}\" > \"$leaf/memory.current\"\n\
             echo 620000000 > \"$leaf/memory.peak\"\n\
             mkdir -p \"$FAKE_DIR/sys/proc/4242\"\n\
             echo firecracker > \"$FAKE_DIR/sys/proc/4242/comm\"\n\
             printf 'Name:\\tfirecracker\\nUid:\\t%s\\t%s\\t%s\\t%s\\nSeccomp:\\t%s\\n' \
             \"$uid\" \"$uid\" \"$uid\" \"$uid\" \"${FAKE_SECCOMP:-2}\" > \"$FAKE_DIR/sys/proc/4242/status\"\n\
             run=$(dirname \"$base\")\n\
             n=0; while [ ! -s \"$run/vsock-host.txt\" ]; do n=$((n + 1)); \
             [ \"$n\" -le 4000 ] || exit 3; sleep 0.05; done\n\
             printf '%s\\n' \"$FAKE_CONSOLE\" | sed 's/$/\\r/'\n\
             [ -z \"${FAKE_VMM_DIED:-}\" ] || { : > \"$leaf/cgroup.procs\"; exit 0; }\n\
             ( while [ ! -e \"$leaf/cgroup.kill\" ]; do sleep 0.05; done; : > \"$leaf/cgroup.procs\" ) &\n",
            "755",
        );
        Rig {
            dir,
            env: vec![("FAKE_CONSOLE".to_owned(), CONSOLE_OK.to_owned())],
            _scratch: scratch,
        }
    }

    /// Sets an environment variable of the stand-ins.
    fn set(&mut self, key: &str, value: &str) {
        self.env.retain(|(k, _)| k != key);
        self.env.push((key.to_owned(), value.to_owned()));
    }

    /// The flags every run needs, then `more`.
    fn args(&self, more: &[&str]) -> Vec<String> {
        let path = |p: &str| self.dir.join(p).display().to_string();
        let mut args = vec![
            "--out-dir".to_owned(),
            path("out"),
            "--firecracker".to_owned(),
            path("files/firecracker"),
            "--jailer".to_owned(),
            path("bin/jailer"),
            "--kernel".to_owned(),
            path("files/vmlinux"),
            "--rootfs".to_owned(),
            path("files/rootfs.ext4"),
            "--uid".to_owned(),
            "5000".to_owned(),
            "--gid".to_owned(),
            "5001".to_owned(),
            "--sysroot".to_owned(),
            path("sys"),
        ];
        args.extend(more.iter().map(|s| (*s).to_owned()));
        args
    }

    /// Runs the script with `args`.
    fn run_raw(&self, args: &[String]) -> Ran {
        let path = format!(
            "{}:{}",
            self.dir.join("bin").display(),
            std::env::var("PATH").unwrap_or_default()
        );
        let out = Command::new("bash")
            .arg(root().join(SCRIPT))
            .args(args)
            .current_dir(&self.dir)
            .env("PATH", path)
            .env("FAKE_DIR", &self.dir)
            .envs(self.env.iter().map(|(k, v)| (k.as_str(), v.as_str())))
            .output()
            .unwrap();
        Ran {
            status: out.status.code().unwrap(),
            stdout: String::from_utf8(out.stdout).unwrap(),
            stderr: String::from_utf8(out.stderr).unwrap(),
        }
    }

    /// Runs the script with the flags every run needs, then `more`.
    fn run(&self, more: &[&str]) -> Ran {
        self.run_raw(&self.args(more))
    }

    /// A log a stand-in wrote, one argument per line, or `None` when it was not run.
    fn log(&self, name: &str) -> Option<Vec<String>> {
        fs::read_to_string(self.dir.join(name))
            .ok()
            .map(|text| text.lines().map(str::to_owned).collect())
    }

    /// The names in `--out-dir`.
    fn out_entries(&self) -> Vec<String> {
        let mut names: Vec<String> = fs::read_dir(self.dir.join("out"))
            .unwrap()
            .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        names.sort();
        names
    }

    /// The one run directory a `--run` made in `--out-dir`.
    fn run_dir(&self) -> PathBuf {
        let names = self.out_entries();
        assert_eq!(names.len(), 1, "{names:?}");
        assert!(names[0].starts_with("vmprobe-"), "{names:?}");
        self.dir.join("out").join(&names[0])
    }

    /// The lines of the run's `summary.txt`.
    fn summary(&self) -> Vec<String> {
        fs::read_to_string(self.run_dir().join("summary.txt"))
            .unwrap()
            .lines()
            .map(str::to_owned)
            .collect()
    }
}

/// The summary line of check `prefix` (such as `4-guest`).
fn check<'a>(summary: &'a [String], prefix: &str) -> &'a str {
    summary
        .iter()
        .find(|line| line.starts_with(&format!("{prefix} ")))
        .unwrap_or_else(|| panic!("no line {prefix} in {summary:?}"))
}

/// With no `--run` the script reads the host, prints what it found and the VM it would boot,
/// and changes nothing: no file in `--out-dir`, and no jailer, chown or debugfs run.
#[test]
fn a_dry_run_reads_the_host_and_changes_nothing() {
    let rig = Rig::new("dry");
    let ran = rig.run(&[]);
    assert_eq!(ran.status, 0, "{ran:?}");
    let lines: Vec<&str> = ran.stdout.lines().collect();
    assert_eq!(lines[0], "cpu: Intel(R) Xeon(R) CPU E5-4669 v4 @ 2.20GHz");
    assert_eq!(lines[1], "kernel: 7.0.0-43-generic");
    assert!(
        lines.iter().any(|l| l.starts_with(&format!(
            "file: {} sha256 ",
            rig.dir.join("files/rootfs.ext4").display()
        ))),
        "{ran:?}"
    );
    assert_eq!(
        lines.last().copied(),
        Some("dry run: nothing was changed; run again with --run, as root, to boot one VM")
    );
    assert!(!ran.stdout.contains("missing:"), "{ran:?}");
    assert!(rig.out_entries().is_empty());
    assert_eq!(rig.log("jailer.log"), None);
    assert_eq!(rig.log("chown.log"), None);
    assert_eq!(rig.log("debugfs.cmds"), None);
    assert_eq!(rig.log("getent.log"), Some(vec!["passwd 5000".to_owned()]));
}

/// A dry run names each prerequisite it did not find, one `missing:` line each, and exits 1.
#[test]
fn a_dry_run_names_each_missing_prerequisite() {
    let mut rig = Rig::new("missing");
    fs::remove_file(rig.dir.join("sys/dev/kvm")).unwrap();
    fs::write(
        rig.dir.join("sys/sys/fs/cgroup/cgroup.subtree_control"),
        "cpu pids\n",
    )
    .unwrap();
    fs::remove_file(rig.dir.join("files/vmlinux")).unwrap();
    rig.set("FAKE_USER", "someone:x:5000:5000::/home/someone:/bin/sh");
    let ran = rig.run(&[]);
    assert_eq!(ran.status, 1, "{ran:?}");
    let missing: Vec<&str> = ran
        .stdout
        .lines()
        .filter(|l| l.starts_with("missing: "))
        .collect();
    let sys = rig.dir.join("sys").display().to_string();
    assert_eq!(
        missing,
        vec![
            format!("missing: {sys}/dev/kvm"),
            format!("missing: the controller memory in {sys}/sys/fs/cgroup/cgroup.subtree_control"),
            format!("missing: {}", rig.dir.join("files/vmlinux").display()),
            "missing: an unused --uid: 5000 belongs to a user".to_owned(),
        ]
    );
    assert_eq!(
        ran.stdout.lines().last(),
        Some("not ready: 4 prerequisites missing")
    );
    assert!(rig.out_entries().is_empty());
}

/// A host without cgroup v2 is one missing prerequisite, named.
#[test]
fn a_host_without_cgroup_v2_is_named() {
    let rig = Rig::new("nocgroup2");
    fs::remove_file(rig.dir.join("sys/sys/fs/cgroup/cgroup.controllers")).unwrap();
    let ran = rig.run(&[]);
    assert_eq!(ran.status, 1, "{ran:?}");
    let missing: Vec<&str> = ran
        .stdout
        .lines()
        .filter(|l| l.starts_with("missing: "))
        .collect();
    assert_eq!(
        missing,
        vec![format!(
            "missing: cgroup v2 at {}/sys/fs/cgroup",
            rig.dir.join("sys").display()
        )]
    );
}

/// `--run` as root boots one VM: it writes the probe's unit into its copy of the root image,
/// chowns the jail to `--uid`, starts the jailer with the cgroup v2 placement in a new cgroup,
/// passes every check, ends the VMM through `cgroup.kill` and removes the cgroup.
#[test]
fn a_run_boots_one_vm_and_passes_every_check() {
    let rig = Rig::new("run");
    let parent = rig.dir.join("sys/sys/fs/cgroup/probe.slice");
    fs::create_dir_all(&parent).unwrap();
    fs::write(parent.join("cgroup.subtree_control"), "cpu memory pids\n").unwrap();
    let ran = rig.run(&[
        "--cgroup-parent",
        "probe.slice",
        "--cpus",
        "4",
        "--mem-mib",
        "4096",
        "--run",
    ]);
    assert_eq!(ran.status, 0, "{ran:?}");
    let run_dir = rig.run_dir();
    let id = run_dir.file_name().unwrap().to_string_lossy().into_owned();
    let chroot = run_dir.join("jail/firecracker").join(&id).join("root");
    let summary = rig.summary();
    assert_eq!(
        check(&summary, "1-boot"),
        "1-boot ok cpu 'Intel(R) Xeon(R) CPU E5-4669 v4 @ 2.20GHz' host kernel 7.0.0-43-generic"
    );
    assert_eq!(check(&summary, "2-systemd"), "2-systemd ok the guest PID 1");
    assert_eq!(
        check(&summary, "3-root-vsock"),
        "3-root-vsock ok root ok, round trip ok"
    );
    assert_eq!(
        check(&summary, "4-guest"),
        "4-guest ok crun ok fuse ok cgroup2 ok overlay ok userns ok"
    );
    assert!(check(&summary, "5-boot-time").ends_with(" ms to the guest's first line"));
    assert_eq!(
        check(&summary, "6-memory"),
        "6-memory ok memory.current 600000000 memory.peak 620000000 guest used 540000000 overhead 80000000"
    );
    assert_eq!(
        check(&summary, "7-jailer"),
        "7-jailer ok pid 4242 uid 5000 seccomp 2"
    );
    assert!(check(&summary, "8-disk").starts_with("8-disk measured avail "));
    assert_eq!(summary.len(), 8, "{summary:?}");
    assert_eq!(
        ran.stdout.lines().last(),
        Some(format!("probe passed; the readings are in {}", run_dir.display()).as_str())
    );

    let jail_base = run_dir.join("jail").display().to_string();
    let firecracker = rig.dir.join("files/firecracker").display().to_string();
    let leaf_rel = format!("probe.slice/{id}");
    assert_eq!(
        rig.log("jailer.log").unwrap(),
        [
            "--id",
            id.as_str(),
            "--exec-file",
            firecracker.as_str(),
            "--uid",
            "5000",
            "--gid",
            "5001",
            "--chroot-base-dir",
            jail_base.as_str(),
            "--cgroup-version",
            "2",
            "--parent-cgroup",
            leaf_rel.as_str(),
            "--new-pid-ns",
            "--",
            "--no-api",
            "--config-file",
            "config.json",
        ]
    );
    assert_eq!(
        rig.log("chown.log").unwrap(),
        ["-R", "5000:5001", chroot.display().to_string().as_str()]
    );
    let leaf = rig.dir.join("sys/sys/fs/cgroup").join(&leaf_rel);
    assert_eq!(rig.log("rmdir.log").unwrap(), [leaf.display().to_string()]);
    assert_eq!(fs::read_to_string(leaf.join("cgroup.kill")).unwrap(), "1\n");

    let guest = run_dir.join("vmprobe-guest").display().to_string();
    let unit = run_dir.join("vmprobe.service").display().to_string();
    assert_eq!(
        rig.log("debugfs.cmds").unwrap(),
        [
            "mkdir /usr/local/sbin".to_owned(),
            format!("write {guest} /usr/local/sbin/vmprobe-guest"),
            "sif /usr/local/sbin/vmprobe-guest mode 0100755".to_owned(),
            format!("write {unit} /etc/systemd/system/vmprobe.service"),
            "mkdir /etc/systemd/system/multi-user.target.wants".to_owned(),
            "symlink /etc/systemd/system/multi-user.target.wants/vmprobe.service /etc/systemd/system/vmprobe.service".to_owned(),
        ]
    );
    let config = fs::read_to_string(chroot.join("config.json")).unwrap();
    assert!(
        config.contains(r#""machine-config": { "vcpu_count": 4, "mem_size_mib": 4096 }"#),
        "{config}"
    );
    assert!(
        config.contains(r#""vsock": { "guest_cid": 3, "uds_path": "v.sock" }"#),
        "{config}"
    );
    assert!(
        config.contains(r#"{ "drive_id": "seed", "path_on_host": "seed.img", "is_root_device": false, "is_read_only": true }"#),
        "{config}"
    );
    let seed = fs::read(chroot.join("seed.img")).unwrap();
    assert_eq!(seed.len(), 4096);
    assert!(seed[..64].iter().all(u8::is_ascii_hexdigit), "{seed:?}");
    assert!(seed[64..].iter().all(|b| *b == 0));
    assert_eq!(
        fs::read(chroot.join("rootfs.ext4")).unwrap(),
        b"rootfs.ext4\n",
        "the copy of the root image"
    );
    assert_eq!(
        fs::read(rig.dir.join("files/rootfs.ext4")).unwrap(),
        b"rootfs.ext4\n"
    );
    let socat = rig.log("socat.log").unwrap();
    assert_eq!(
        socat,
        [
            format!(
                "UNIX-LISTEN:{}/v.sock_5002,user=5000,group=5001,mode=0600",
                chroot.display()
            ),
            format!("SYSTEM:tee {}/vsock-host.txt", run_dir.display()),
        ]
    );
}

/// A guest check that fails fails check 4 and the run (exit 1), and the summary names it.
#[test]
fn a_failed_guest_check_fails_the_run() {
    let mut rig = Rig::new("crun");
    rig.set("FAKE_CONSOLE", &CONSOLE_OK.replace("crun ok", "crun fail"));
    let ran = rig.run(&["--run"]);
    assert_eq!(ran.status, 1, "{ran:?}");
    let summary = rig.summary();
    assert_eq!(
        check(&summary, "4-guest"),
        "4-guest fail crun fail fuse ok cgroup2 ok overlay ok userns ok"
    );
    assert_eq!(check(&summary, "2-systemd"), "2-systemd ok the guest PID 1");
    assert!(
        ran.stdout
            .lines()
            .last()
            .unwrap()
            .starts_with("probe failed: checks failed: 1; "),
        "{ran:?}"
    );
}

/// A guest that says its round trip passed while the host's listener saw another nonce fails
/// check 3: the host's side is the evidence.
#[test]
fn a_round_trip_the_host_did_not_see_fails_check_3() {
    let mut rig = Rig::new("nonce");
    rig.set("FAKE_NONCE", "not-the-nonce");
    let ran = rig.run(&["--run"]);
    assert_eq!(ran.status, 1, "{ran:?}");
    assert_eq!(
        check(&rig.summary(), "3-root-vsock"),
        "3-root-vsock fail root ok, round trip fail"
    );
}

/// A guest whose command did not run as root fails check 3 even when its round trip passed.
#[test]
fn a_guest_unit_not_run_as_root_fails_check_3() {
    let mut rig = Rig::new("notroot");
    rig.set("FAKE_CONSOLE", &CONSOLE_OK.replace("root ok", "root fail"));
    let ran = rig.run(&["--run"]);
    assert_eq!(ran.status, 1, "{ran:?}");
    assert_eq!(
        check(&rig.summary(), "3-root-vsock"),
        "3-root-vsock fail root fail, round trip ok"
    );
}

/// Guest RAM that does not reach the lease cgroup's `memory.current` (less than the 512 MiB the
/// guest filled) fails check 6.
#[test]
fn guest_memory_not_charged_to_the_cgroup_fails_check_6() {
    let mut rig = Rig::new("memory");
    rig.set("FAKE_MEM_CURRENT", "1048576");
    let ran = rig.run(&["--run"]);
    assert_eq!(ran.status, 1, "{ran:?}");
    assert_eq!(
        check(&rig.summary(), "6-memory"),
        "6-memory fail memory.current 1048576 memory.peak 620000000 guest used 540000000 overhead 80000000"
    );
}

/// A VMM without seccomp fails check 7.
#[test]
fn a_vmm_without_seccomp_fails_check_7() {
    let mut rig = Rig::new("seccomp");
    rig.set("FAKE_SECCOMP", "0");
    let ran = rig.run(&["--run"]);
    assert_eq!(ran.status, 1, "{ran:?}");
    assert_eq!(
        check(&rig.summary(), "7-jailer"),
        "7-jailer fail pid 4242 uid 5000 seccomp 0"
    );
}

/// A VMM that ends before its guest printed a line fails the boot, and the boot time is
/// `none`; the run ends once the VMM's cgroup is empty and the jailer is gone.
#[test]
fn a_guest_that_prints_nothing_fails_the_boot() {
    let mut rig = Rig::new("silent");
    rig.set("FAKE_CONSOLE", "");
    rig.set("FAKE_VMM_DIED", "1");
    let ran = rig.run(&["--run"]);
    assert_eq!(ran.status, 1, "{ran:?}");
    let summary = rig.summary();
    assert!(
        check(&summary, "1-boot").starts_with("1-boot fail "),
        "{summary:?}"
    );
    assert_eq!(
        check(&summary, "5-boot-time"),
        "5-boot-time measured none ms to the guest's first line"
    );
    assert_eq!(
        check(&summary, "6-memory"),
        "6-memory fail memory.current none memory.peak none guest used none overhead unknown"
    );
}

/// A probe unit that did not land in the root image stops the run before the jailer starts.
#[test]
fn a_root_image_the_unit_was_not_written_into_stops_the_run() {
    let mut rig = Rig::new("unwritten");
    rig.set("FAKE_UNWRITTEN", "1");
    let ran = rig.run(&["--run"]);
    assert_eq!(ran.status, 1, "{ran:?}");
    assert!(
        ran.stdout
            .lines()
            .last()
            .unwrap()
            .starts_with("not run: the probe unit could not be written into the root image ("),
        "{ran:?}"
    );
    assert_eq!(rig.log("jailer.log"), None);
}

/// `--run` as another user than root is refused (exit 2) before anything is written.
#[test]
fn a_run_not_as_root_is_refused_before_any_change() {
    let mut rig = Rig::new("nonroot");
    rig.set("FAKE_UID", "1000");
    let ran = rig.run(&["--run"]);
    assert_eq!(ran.status, 2, "{ran:?}");
    assert_eq!(
        ran.stderr.lines().next(),
        Some("vm_probe.sh: --run needs root: the jailer builds the jail and drops to --uid")
    );
    assert!(rig.out_entries().is_empty());
    assert_eq!(rig.log("jailer.log"), None);
}

/// `--run` with a prerequisite missing is not run (exit 1) and writes nothing.
#[test]
fn a_run_with_a_missing_prerequisite_writes_nothing() {
    let rig = Rig::new("runmissing");
    fs::remove_file(rig.dir.join("sys/dev/kvm")).unwrap();
    let ran = rig.run(&["--run"]);
    assert_eq!(ran.status, 1, "{ran:?}");
    assert_eq!(
        ran.stdout.lines().last(),
        Some("not run: 1 prerequisites missing; nothing was changed")
    );
    assert!(rig.out_entries().is_empty());
    assert_eq!(rig.log("jailer.log"), None);
}

/// A wrong command line is refused with exit 2, naming the fault, and nothing is run.
#[test]
fn a_wrong_command_line_is_refused() {
    let rig = Rig::new("args");
    let cases: Vec<(Vec<String>, &str)> = vec![
        (
            rig.args(&["--bogus"]),
            "vm_probe.sh: unknown argument: --bogus",
        ),
        (rig.args(&["--cpus"]), "vm_probe.sh: --cpus needs a value"),
        (
            rig.args(&["--cpus", "two"]),
            "vm_probe.sh: --cpus must be a number: two",
        ),
        (
            rig.args(&["--mem-mib", "512"]),
            "vm_probe.sh: --mem-mib must be at least 1024: the guest fills 512 MiB",
        ),
        (
            rig.args(&["--uid", "0"]),
            "vm_probe.sh: --uid and --gid must not be 0",
        ),
        (
            rig.args(&["--cgroup-parent", "../escape"]),
            "vm_probe.sh: --cgroup-parent must be relative and must not climb: ../escape",
        ),
        (
            rig.args(&["--cgroup-parent", "/abs"]),
            "vm_probe.sh: --cgroup-parent must be relative and must not climb: /abs",
        ),
        (
            rig.args(&["--out-dir", "nowhere"]),
            "vm_probe.sh: --out-dir must be a directory that exists: nowhere",
        ),
        (
            rig.args(&["--sysroot", "nowhere"]),
            "vm_probe.sh: --sysroot must be a directory: nowhere",
        ),
        (
            vec!["--out-dir".to_owned(), "out".to_owned()],
            "vm_probe.sh: --firecracker is required",
        ),
    ];
    for (args, first) in cases {
        let ran = rig.run_raw(&args);
        assert_eq!(ran.status, 2, "{args:?}: {ran:?}");
        assert_eq!(ran.stderr.lines().next(), Some(first), "{args:?}: {ran:?}");
        assert_eq!(ran.stdout, "", "{args:?}: {ran:?}");
    }
    assert!(rig.out_entries().is_empty());
    assert_eq!(rig.log("jailer.log"), None);
}

/// The held scripts' README lists the probe, and the script removes no file of its own.
#[test]
fn the_probe_is_listed_and_removes_no_file() {
    let readme = fs::read_to_string(root().join("tools/held/README.md")).unwrap();
    assert!(
        readme.contains("| `vm-probe/vm_probe.sh` |"),
        "a row in the table of tools/held/README.md"
    );
    let script = fs::read_to_string(root().join(SCRIPT)).unwrap();
    assert!(
        !script.lines().any(|l| {
            let l = l.trim_start();
            l.starts_with("rm ") || l.contains(" rm ") || l.contains("rm -rf")
        }),
        "the script removes no file"
    );
}
