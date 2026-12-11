//! Tests of [`LinuxDriver`] over a scripted host ([`FakeHost`]): no process is started and
//! no VM boots. The store is a real directory, the guest is a thread on the other end of
//! the vsock socket, and the outputs disk is a fixture image.

use std::fmt::Debug;
use std::io::Read;
use std::os::unix::fs::MetadataExt;
use std::sync::OnceLock;

use flate2::read::GzDecoder;
use js_testkit::dir::TestDir;
use serde_json::{Value, json};

use super::*;
use crate::lease_linux_disks::{BOOT_ARGS, SEED_BYTES, check_name};
use crate::lease_linux_fake::{Ev, FakeHost, PID};

/// A store with a base image, short enough for the socket path in the jail.
struct Rig {
    dir: TestDir,
    driver: LinuxDriver<FakeHost>,
    vm: VmName,
}

impl Rig {
    fn new() -> Self {
        let dir = TestDir::under(std::env::temp_dir(), "jvl");
        let base = dir.join("base");
        std::fs::create_dir_all(&base).expect("base");
        std::fs::write(base.join(KERNEL), "kernel").expect("kernel");
        std::fs::write(base.join(ROOTFS), "root disk").expect("root disk");
        let driver =
            LinuxDriver::new(FakeHost::new(), dir.path().to_owned()).with_timing(DriverTiming {
                ready: Duration::from_secs(1),
                tick: Duration::from_millis(10),
                stop_grace: Duration::from_secs(1),
            });
        Self {
            dir,
            driver,
            vm: VmName::new("run-1").expect("name"),
        }
    }

    fn host(&self) -> &FakeHost {
        &self.driver.host
    }

    fn layout(&self) -> Layout {
        self.driver.layout(&self.vm)
    }

    fn size() -> VmSize {
        VmSize {
            cpus: 4,
            memory_mib: 8192,
            disk_bytes: None,
        }
    }

    fn cgroup() -> PathBuf {
        PathBuf::from("/sys/fs/cgroup/jobscheduler/lease-1/vmm")
    }

    fn cloned(&self) {
        self.driver.clone_base(&self.vm).expect("clone");
    }

    /// Clones and boots with the lease's cgroup.
    fn booted(&self) {
        self.cloned();
        self.driver
            .boot(&self.vm, Self::size(), Some(&Self::cgroup()), &[])
            .expect("boot");
    }

    fn vm_json(&self) -> Value {
        let text = std::fs::read(self.layout().root_file(VM_JSON)).expect("vm.json");
        serde_json::from_slice(&text).expect("json")
    }

    fn jailer_argv(&self) -> Vec<String> {
        self.host()
            .events()
            .into_iter()
            .find_map(|e| match e {
                Ev::Jailer(argv) => Some(argv),
                _ => None,
            })
            .expect("the jailer was started")
    }
}

fn err_of<T: Debug>(result: Result<T, VmError>) -> String {
    result.unwrap_err().to_string()
}

fn gunzip(compressed: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    GzDecoder::new(compressed)
        .read_to_end(&mut out)
        .expect("gunzip");
    out
}

/// The ext4 fixture whose `stdout` holds two lines and whose `stderr` is 20480 bytes.
fn outputs_image() -> &'static [u8] {
    static IMAGE: OnceLock<Vec<u8>> = OnceLock::new();
    IMAGE.get_or_init(|| gunzip(include_bytes!("../tests/fixtures/ext4/ext4.img.gz")))
}

/// What the fixture's `stderr` holds.
fn stderr_text() -> Vec<u8> {
    let mut text: Vec<u8> = (0..700)
        .flat_map(|i| format!("line {i:05}: stderr filler text\n").into_bytes())
        .collect();
    text.truncate(20480);
    text
}

/// Asserts a clone makes the run's directory with the inputs directory, a sparse 4 GiB
/// overlay that `mkfs.ext4` was run on and a sparse 1 GiB outputs disk that was not
/// formatted, and that the VM is listed. Catches a clone that formats the outputs disk
/// (the guest does) or leaves the overlay unformatted.
#[test]
fn a_clone_makes_the_run_files_and_formats_only_the_overlay() {
    let r = Rig::new();
    r.cloned();
    let run = r.layout().run();
    assert!(run.join("inputs").is_dir());
    assert_eq!(
        std::fs::metadata(run.join(OVERLAY)).expect("overlay").len(),
        4 << 30
    );
    assert_eq!(
        std::fs::metadata(run.join(OUTPUTS)).expect("outputs").len(),
        1 << 30
    );
    assert_eq!(r.host().events(), [Ev::Mkfs(run.join(OVERLAY), None)]);
    assert_eq!(r.driver.leftovers(), Ok(vec![r.vm.clone()]));
}

/// Asserts a second clone of a name is refused and the first clone is untouched. Catches a
/// clone that replaces the files of a VM that exists.
#[test]
fn a_name_that_has_a_clone_is_refused_and_keeps_it() {
    let r = Rig::new();
    r.cloned();
    let marker = r.layout().run_file("marker");
    std::fs::write(&marker, "mine").expect("marker");
    let err = err_of(r.driver.clone_base(&r.vm));
    assert!(err.starts_with("VM run-1: clone failed: make "), "{err}");
    assert_eq!(std::fs::read_to_string(marker).expect("kept"), "mine");
}

/// Asserts a clone whose `mkfs.ext4` fails leaves nothing, and the name can be cloned
/// again. Catches half a clone left in the store.
#[test]
fn a_failed_clone_leaves_nothing() {
    let r = Rig::new();
    lock(&r.host().script).mkfs_fails = Some("overlay.ext4");
    assert_eq!(
        err_of(r.driver.clone_base(&r.vm)),
        "VM run-1: clone failed: mkfs refused"
    );
    assert!(!r.layout().run().exists());
    assert_eq!(r.driver.leftovers(), Ok(vec![]));
    lock(&r.host().script).mkfs_fails = None;
    assert_eq!(r.driver.clone_base(&r.vm), Ok(()));
}

/// Asserts a name the jailer would refuse, with a dot, an underscore or 65 bytes, is
/// refused by the clone with the rule named and nothing made. Catches a clone that makes the
/// disks of a VM that can never boot.
#[test]
fn a_name_the_jailer_refuses_is_refused_before_anything_is_made() {
    let r = Rig::new();
    for name in ["run.1", "run_1", "a".repeat(65).as_str()] {
        let vm = VmName::new(name).expect("a name the protocol allows");
        let err = err_of(r.driver.clone_base(&vm));
        assert!(
            err.starts_with(&format!(
                "VM {name}: clone failed: the jailer takes a name of at most 64 bytes"
            )),
            "{err}"
        );
        assert_eq!(
            std::fs::read_dir(r.dir.path()).expect("store").count(),
            1,
            "only base"
        );
    }
    assert_eq!(r.driver.leftovers(), Ok(vec![]));
}

/// Asserts a store whose socket path would not fit `sun_path` makes the clone fail with the
/// length named and nothing made. Catches a boot that fails only when it binds the socket.
#[test]
fn a_store_whose_socket_path_does_not_fit_is_refused_before_anything_is_made() {
    let r = Rig::new();
    let store = r.dir.join("s".repeat(100));
    let driver = LinuxDriver::new(FakeHost::new(), store.clone());
    let err = err_of(driver.clone_base(&r.vm));
    assert!(
        err.starts_with("VM run-1: clone failed: the socket path "),
        "{err}"
    );
    assert!(err.contains("must be shorter than 108"), "{err}");
    assert!(!store.exists());
}

/// Asserts the name check accepts a name of exactly 64 bytes in a short store, and judges
/// the socket path at its boundary: 107 bytes fit and 108 do not. Catches an off-by-one in
/// either limit.
#[test]
fn the_name_check_accepts_the_longest_name_and_the_longest_path() {
    let long =
        VmName::new(&"a-9".repeat(21).chars().chain(['Z']).collect::<String>()).expect("64 bytes");
    assert_eq!(long.as_str().len(), 64);
    assert_eq!(check_name(Path::new("/s"), &long), Ok(()));
    let vm = VmName::new("run-1").expect("name");
    // "<store>/jail/firecracker/run-1/root/v.sock_5002" is the store plus 40 bytes.
    let fits = "/".to_owned() + &"s".repeat(107 - 40 - 1);
    assert_eq!(check_name(Path::new(&fits), &vm), Ok(()));
    let too_long = fits + "s";
    let err = check_name(Path::new(&too_long), &vm).unwrap_err();
    assert!(err.contains("is 108 bytes"), "{err}");
}

/// Asserts a store path that cannot hold a run makes the clone fail. Catches a clone that
/// ignores the file system.
#[test]
fn a_clone_in_a_store_that_is_a_file_fails() {
    let r = Rig::new();
    std::fs::write(r.dir.join("runs"), "not a directory").expect("file");
    assert!(err_of(r.driver.clone_base(&r.vm)).starts_with("VM run-1: clone failed: make "));
}

/// Asserts the boot moves the helper into the lease's cgroup before it does anything else,
/// the jailer included: the first call of the host is the move. Catches a VMM that starts
/// outside the lease's cgroup and is charged to the host.
#[test]
fn boot_enters_the_cgroup_before_anything_starts() {
    let r = Rig::new();
    r.booted();
    let events = r.host().events();
    let enter = events
        .iter()
        .position(|e| *e == Ev::Enter(Rig::cgroup()))
        .expect("entered");
    let jailer = events
        .iter()
        .position(|e| matches!(e, Ev::Jailer(_)))
        .expect("jailer");
    // Index 0 is the clone's `mkfs`, which makes nothing start.
    assert_eq!(enter, 1);
    assert!(enter < jailer);
    assert!(
        events[..enter]
            .iter()
            .all(|e| matches!(e, Ev::Mkfs(_, None)))
    );
}

/// Asserts a boot with no cgroup enters none and compares none. Catches the Mac's and a
/// test's boot reading cgroup files.
#[test]
fn boot_without_a_cgroup_enters_and_checks_none() {
    let r = Rig::new();
    r.cloned();
    r.driver.boot(&r.vm, Rig::size(), None, &[]).expect("boot");
    assert!(r.host().position(|e| matches!(e, Ev::Enter(_))).is_none());
    assert!(
        r.host()
            .position(|e| matches!(e, Ev::CgroupOf(_)))
            .is_none()
    );
}

/// Asserts the whole sequence of host calls of a clone, a boot with a cgroup and a stop of a
/// running Firecracker: the order, the paths and the pid. Catches a call dropped, repeated or
/// made on another file, which the tests of one call each do not see.
#[test]
fn a_clone_a_boot_and_a_stop_call_the_host_in_one_order() {
    let r = Rig::new();
    r.booted();
    assert_eq!(r.driver.stop(&r.vm), Ok(()));
    let (run, root) = (r.layout().run(), r.layout().root());
    let want = vec![
        Ev::Mkfs(run.join(OVERLAY), None),
        Ev::Enter(Rig::cgroup()),
        Ev::User,
        Ev::Token,
        Ev::Mkfs(run.join(INPUTS_IMAGE), Some(run.join(INPUTS_DIR))),
        Ev::Chown(root.join(OVERLAY)),
        Ev::Chown(root.join(SEED)),
        Ev::Chown(root.join(INPUTS_IMAGE)),
        Ev::Chown(root.join(OUTPUTS)),
        Ev::Chown(root.join(VM_JSON)),
        Ev::Chown(root.clone()),
        Ev::Chown(root.join("v.sock_5002")),
        Ev::Jailer(r.jailer_argv()),
        Ev::CgroupOf(Some(PID)),
        Ev::CgroupOf(None),
        Ev::Alive(PID),
        Ev::Kill(PID),
        Ev::Alive(PID),
        Ev::Remove(r.layout().jail()),
    ];
    assert_eq!(r.host().events(), want);
}

/// Asserts a Firecracker whose cgroup is not the helper's makes the boot fail with the
/// text `vm-clone-failed`, SIGKILLs it and deletes the jail, so nothing of the VM runs or
/// stays. Catches a VMM that escaped the lease's cgroup and goes on running unbooked.
#[test]
fn a_firecracker_outside_the_vmm_cgroup_fails_the_boot_and_leaves_no_jail() {
    let r = Rig::new();
    r.cloned();
    lock(&r.host().script).theirs = "0::/firecracker/run-1\n".to_owned();
    let err = r
        .driver
        .boot(&r.vm, Rig::size(), Some(&Rig::cgroup()), &[])
        .unwrap_err();
    let VmError::Step { step, why, .. } = &err else {
        panic!("{err}");
    };
    assert_eq!(*step, Step::Boot);
    assert!(
        why.starts_with("vm-clone-failed: Firecracker is not in the lease's vmm cgroup"),
        "{why}"
    );
    assert!(r.host().events().contains(&Ev::Kill(PID)));
    assert!(!r.layout().jail().exists());
    // The check compared the cgroup of the VMM with the helper's own.
    let events = r.host().events();
    assert!(events.contains(&Ev::CgroupOf(Some(PID))));
    assert!(events.contains(&Ev::CgroupOf(None)));
}

/// Asserts the jailer gets exactly the fixed command line: the run name, the store's
/// binaries, the VM user's ids, the store's jail directory, cgroup version 2, a new PID
/// namespace and Firecracker's own flags. Catches a changed flag (a unique uid, no PID
/// namespace, an API socket).
#[test]
fn the_jailer_is_started_with_the_fixed_command_line() {
    let r = Rig::new();
    r.booted();
    let store = r.dir.path().display().to_string();
    assert_eq!(
        r.jailer_argv(),
        [
            format!("{store}/bin/jailer"),
            "--id".to_owned(),
            "run-1".to_owned(),
            "--exec-file".to_owned(),
            format!("{store}/bin/firecracker"),
            "--uid".to_owned(),
            "901".to_owned(),
            "--gid".to_owned(),
            "902".to_owned(),
            "--chroot-base-dir".to_owned(),
            format!("{store}/jail"),
            "--cgroup-version".to_owned(),
            "2".to_owned(),
            "--new-pid-ns".to_owned(),
            "--".to_owned(),
            "--no-api".to_owned(),
            "--config-file".to_owned(),
            "vm.json".to_owned(),
        ]
    );
}

/// Asserts `vm.json` is the fixed configuration: the kernel and its command line, the five
/// drives in order with the root and the seed and inputs read-only and the overlay and
/// outputs writable, the size asked for, the vsock device, and neither a network interface
/// nor a balloon. Catches a drive out of order (the guest finds them by name), a writable
/// root and a device the design leaves out.
#[test]
fn vm_json_is_the_fixed_configuration() {
    let r = Rig::new();
    r.booted();
    let drive = |id: &str, file: &str, root: bool, read_only: bool| {
        json!({"drive_id": id, "path_on_host": file, "is_root_device": root,
               "is_read_only": read_only})
    };
    assert_eq!(
        r.vm_json(),
        json!({
            "boot-source": {"kernel_image_path": "vmlinux", "boot_args": BOOT_ARGS},
            "drives": [
                drive("rootfs", "rootfs.ext4", true, true),
                drive("overlay", "overlay.ext4", false, false),
                drive("seed", "seed.img", false, true),
                drive("inputs", "inputs.ext4", false, true),
                drive("outputs", "outputs.ext4", false, false),
            ],
            "machine-config": {"vcpu_count": 4, "mem_size_mib": 8192},
            "vsock": {"guest_cid": 3, "uds_path": "v.sock"},
        })
    );
    let config = r.vm_json();
    for key in ["network-interfaces", "balloon"] {
        assert!(config.get(key).is_none(), "{key}");
    }
    assert!(
        BOOT_ARGS.starts_with(
            "console=ttyS0 reboot=k panic=1 pci=off quiet loglevel=1 root=/dev/vda ro "
        )
    );
}

/// Asserts the seed disk is one block of the 64 hex digits of the token, a newline and
/// zeros, and the token is nowhere else: not in `vm.json`, not on the kernel command line,
/// not in the jailer's arguments. Catches a token that any guest process reads from
/// `/proc/cmdline` or that the host's process list shows.
#[test]
fn the_token_is_in_the_seed_disk_alone() {
    let r = Rig::new();
    r.booted();
    let token = hex::encode(r.host().token().expect("token"));
    assert_eq!(token.len(), 64);
    let seed = std::fs::read(r.layout().run_file(SEED)).expect("seed");
    assert_eq!(seed.len(), SEED_BYTES);
    assert_eq!(&seed[..64], token.as_bytes());
    assert_eq!(seed[64], b'\n');
    assert!(seed[65..].iter().all(|b| *b == 0));
    let config = std::fs::read_to_string(r.layout().root_file(VM_JSON)).expect("vm.json");
    assert!(!config.contains(&token));
    assert!(!BOOT_ARGS.contains(&token));
    assert!(r.jailer_argv().iter().all(|a| !a.contains(&token)));
    assert_eq!(
        std::fs::read(r.layout().root_file(SEED)).expect("linked seed"),
        seed
    );
}

/// Asserts the inputs image is made by `mkfs.ext4 -d` of the run's inputs directory and is
/// attached read-only, while the outputs disk is writable and not formatted by the host.
/// Catches inputs the guest could change and an outputs disk the host formatted.
#[test]
fn the_inputs_image_is_made_from_the_inputs_directory_and_attached_read_only() {
    let r = Rig::new();
    r.cloned();
    std::fs::write(r.layout().run_file("inputs").join("a.txt"), "x").expect("input");
    r.driver.boot(&r.vm, Rig::size(), None, &[]).expect("boot");
    let run = r.layout().run();
    let mkfs: Vec<_> = r
        .host()
        .events()
        .into_iter()
        .filter(|e| matches!(e, Ev::Mkfs(..)))
        .collect();
    assert_eq!(
        mkfs,
        [
            Ev::Mkfs(run.join(OVERLAY), None),
            Ev::Mkfs(run.join(INPUTS_IMAGE), Some(run.join("inputs"))),
        ]
    );
    let config = r.vm_json();
    let drives = config["drives"].as_array().expect("drives");
    let by_id = |id: &str| drives.iter().find(|d| d["drive_id"] == id).expect("drive");
    assert_eq!(by_id("inputs")["is_read_only"], json!(true));
    assert_eq!(by_id("outputs")["is_read_only"], json!(false));
}

/// Asserts the base kernel and root disk are hard links to the shared files and are never
/// given to the VM user, while the per-run disks, `vm.json`, the jail's root and the socket
/// are. Catches a chown of the shared root disk (every VM would then share a file the
/// guest's VMM owns) and a disk the VMM cannot open.
#[test]
fn run_disks_are_linked_and_given_to_the_vm_user_but_the_base_is_not() {
    let r = Rig::new();
    r.booted();
    let layout = r.layout();
    let ino = |p: PathBuf| std::fs::metadata(p).expect("metadata").ino();
    for name in [KERNEL, ROOTFS] {
        assert_eq!(ino(layout.base_file(name)), ino(layout.root_file(name)));
    }
    for name in [OVERLAY, SEED, INPUTS_IMAGE, OUTPUTS] {
        assert_eq!(ino(layout.run_file(name)), ino(layout.root_file(name)));
    }
    let chowned: Vec<PathBuf> = r
        .host()
        .events()
        .into_iter()
        .filter_map(|e| match e {
            Ev::Chown(p) => Some(p),
            _ => None,
        })
        .collect();
    let mut want: Vec<PathBuf> = [OVERLAY, SEED, INPUTS_IMAGE, OUTPUTS, VM_JSON, "v.sock_5002"]
        .map(|n| layout.root_file(n))
        .into();
    want.push(layout.root());
    let (mut got, mut want_sorted) = (chowned, want);
    got.sort();
    want_sorted.sort();
    assert_eq!(got, want_sorted);
    assert!(layout.root_file("v.sock_5002").exists());
}

/// Asserts a jailer that fails, one that leaves no pid file and a base without a root disk
/// each fail the boot with the cause and leave no jail and no seed. Catches a failed boot
/// that leaves the VM's device nodes or the token on disk.
#[test]
fn a_boot_that_fails_after_it_began_leaves_no_jail() {
    let r = Rig::new();
    r.cloned();
    lock(&r.host().script).jailer_error = Some("the jailer failed (exit status: 1)".to_owned());
    std::fs::write(r.layout().run_file(JAILER_LOG), "bad chroot base\n").expect("log");
    let err = err_of(r.driver.boot(&r.vm, Rig::size(), None, &[]));
    assert_eq!(
        err,
        "VM run-1: boot failed: the jailer failed (exit status: 1); jailer log: bad chroot base"
    );
    assert!(!r.layout().jail().exists());
    assert!(!r.layout().run_file(SEED).exists());

    {
        let mut script = lock(&r.host().script);
        script.jailer_error = None;
        script.pid_file = false;
    }
    let err = err_of(r.driver.boot(&r.vm, Rig::size(), None, &[]));
    assert!(err.contains("the jailer left no pid file"), "{err}");
    assert!(!r.layout().jail().exists());

    lock(&r.host().script).pid_file = true;
    std::fs::remove_file(r.layout().base_file(ROOTFS)).expect("remove");
    let err = err_of(r.driver.boot(&r.vm, Rig::size(), None, &[]));
    assert!(err.starts_with("VM run-1: boot failed: link "), "{err}");
    assert!(!r.layout().jail().exists());
}

/// Asserts a boot whose abort cannot end Firecracker or delete the jail says so in its
/// error. Catches an abort that hides a VM it failed to remove.
#[test]
fn an_abort_that_cannot_clean_up_says_so() {
    let r = Rig::new();
    r.cloned();
    {
        let mut script = lock(&r.host().script);
        script.theirs = "0::/elsewhere\n".to_owned();
        script.kill_works = false;
    }
    let err = err_of(r.driver.boot(&r.vm, Rig::size(), Some(&Rig::cgroup()), &[]));
    assert!(err.contains("vm-clone-failed"), "{err}");
    assert!(
        err.contains(
            "; and Firecracker is left: Firecracker (4242) is still running after SIGKILL"
        ),
        "{err}"
    );
    assert!(r.layout().jail().exists());

    let r = Rig::new();
    r.cloned();
    {
        let mut script = lock(&r.host().script);
        script.theirs = "0::/elsewhere\n".to_owned();
        script.remove_fails = Some(PathBuf::from("firecracker/run-1"));
    }
    let err = err_of(r.driver.boot(&r.vm, Rig::size(), Some(&Rig::cgroup()), &[]));
    assert!(err.contains("; and the jail is left: remove "), "{err}");
}

/// Asserts a step of a VM the driver did not clone, a boot of a booted VM and a boot into a
/// jail that exists are refused. Catches a second boot that starts a second Firecracker and
/// a boot over another run's jail.
#[test]
fn a_boot_needs_a_clone_and_happens_once() {
    let r = Rig::new();
    for err in [
        err_of(r.driver.boot(&r.vm, Rig::size(), None, &[])),
        err_of(r.driver.wait_ready(&r.vm)),
        err_of(r.driver.run_command(&r.vm, &shell("exit 0"))),
    ] {
        assert!(err.ends_with("this driver made no clone of it"), "{err}");
    }
    r.cloned();
    assert_eq!(
        err_of(r.driver.wait_ready(&r.vm)),
        "VM run-1: wait for the guest failed: it was not booted"
    );
    std::fs::create_dir_all(r.layout().jail()).expect("jail");
    let err = err_of(r.driver.boot(&r.vm, Rig::size(), None, &[]));
    assert!(err.starts_with("VM run-1: boot failed: make "), "{err}");
    std::fs::remove_dir_all(r.layout().jail()).expect("remove");
    r.driver.boot(&r.vm, Rig::size(), None, &[]).expect("boot");
    assert_eq!(
        err_of(r.driver.boot(&r.vm, Rig::size(), None, &[])),
        "VM run-1: boot failed: it is already booted"
    );
}

/// Asserts a store whose jail directory cannot be made fails the boot before the jailer
/// starts. Catches a boot that starts a VMM it has no jail for.
#[test]
fn a_boot_that_cannot_prepare_its_jail_starts_nothing() {
    let r = Rig::new();
    r.cloned();
    std::fs::create_dir_all(r.dir.join("jail")).expect("jail base");
    std::fs::write(r.dir.join("jail").join("firecracker"), "a file").expect("file");
    let err = err_of(r.driver.boot(&r.vm, Rig::size(), None, &[]));
    assert!(err.starts_with("VM run-1: boot failed: make "), "{err}");
    assert!(r.host().position(|e| matches!(e, Ev::Jailer(_))).is_none());
}

/// Asserts a stop sends SIGKILL at once to a Firecracker that runs, waits for it to end and
/// deletes the jail. Catches a stop that leaves the jail's device nodes, one that waits for
/// the guest again, and one that signals a process that is gone.
#[test]
fn stop_kills_a_running_firecracker_and_deletes_the_jail() {
    let r = Rig::new();
    r.booted();
    assert!(r.layout().jail().exists());
    assert_eq!(r.driver.stop(&r.vm), Ok(()));
    let events = r.host().events();
    assert_eq!(events.iter().filter(|e| **e == Ev::Kill(PID)).count(), 1);
    assert!(!r.layout().jail().exists());
    assert_eq!(r.driver.stop(&r.vm), Ok(()));
    assert_eq!(
        r.host()
            .events()
            .iter()
            .filter(|e| **e == Ev::Kill(PID))
            .count(),
        1
    );
}

/// Asserts a stop of a Firecracker that already exited signals nothing and deletes the
/// jail. Catches a SIGKILL sent to a pid that is gone or was reused.
#[test]
fn stop_of_a_firecracker_that_has_exited_kills_nothing() {
    let r = Rig::new();
    r.booted();
    lock(&r.host().script).alive_polls = Some(0);
    assert_eq!(r.driver.stop(&r.vm), Ok(()));
    assert!(r.host().position(|e| matches!(e, Ev::Kill(_))).is_none());
    assert!(!r.layout().jail().exists());
}

/// Asserts a jail that cannot be deleted is a failed stop, and the jail stays for a later
/// try. Catches a stop that reports success while a device node of the VM user is left.
#[test]
fn a_jail_that_cannot_be_deleted_is_a_failed_stop() {
    let r = Rig::new();
    r.booted();
    lock(&r.host().script).remove_fails = Some(PathBuf::from("firecracker/run-1"));
    let err = r.driver.stop(&r.vm).unwrap_err();
    assert!(
        matches!(
            err,
            VmError::Step {
                step: Step::Stop,
                ..
            }
        ),
        "{err}"
    );
    assert!(err.to_string().contains("remove "), "{err}");
    assert!(r.layout().jail().exists());
    lock(&r.host().script).remove_fails = None;
    assert_eq!(r.driver.stop(&r.vm), Ok(()));
    assert!(!r.layout().jail().exists());
}

/// Asserts a Firecracker that survives SIGKILL is a failed stop and its jail is kept.
/// Catches a stop that deletes the jail of a VM that still runs.
#[test]
fn a_firecracker_that_survives_sigkill_is_a_failed_stop() {
    let r = Rig::new();
    r.booted();
    lock(&r.host().script).kill_works = false;
    let err = r.driver.stop(&r.vm).unwrap_err();
    assert!(
        matches!(
            err,
            VmError::Step {
                step: Step::Stop,
                ..
            }
        ),
        "{err}"
    );
    assert!(
        err.to_string().contains("still running after SIGKILL"),
        "{err}"
    );
    assert!(r.layout().jail().exists());
}

/// Asserts a pid file that holds no pid is a failed stop. Catches a stop that deletes a
/// jail whose Firecracker it could not find.
#[test]
fn a_pid_file_without_a_pid_is_a_failed_stop() {
    let r = Rig::new();
    r.booted();
    std::fs::write(r.layout().root_file(PID_FILE), "garbage").expect("pid file");
    let err = err_of(r.driver.stop(&r.vm));
    assert!(err.contains("holds no pid"), "{err}");
    assert!(r.layout().jail().exists());
}

/// Asserts a fresh driver, which knows no VM (the helper the rescue starts), still kills
/// Firecracker from the pid file in the jail and deletes the jail. Catches a stop that
/// works only in the process that booted the VM.
#[test]
fn a_fresh_driver_stops_a_vm_from_the_pid_file_alone() {
    let r = Rig::new();
    r.booted();
    let rescue = LinuxDriver::new(FakeHost::new(), r.dir.path().to_owned());
    assert_eq!(rescue.stop(&r.vm), Ok(()));
    assert!(rescue.host.events().contains(&Ev::Kill(PID)));
    assert!(!r.layout().jail().exists());
    assert_eq!(rescue.destroy(&r.vm), Ok(()));
    assert!(!r.layout().run().exists());
}

/// Asserts a stop of a VM that has nothing, never cloned or with a jail that has no pid
/// file, succeeds. Catches a stop that fails on a VM that never booted.
#[test]
fn a_stop_of_a_vm_with_nothing_succeeds() {
    let r = Rig::new();
    assert_eq!(r.driver.stop(&r.vm), Ok(()));
    std::fs::create_dir_all(r.layout().root()).expect("jail");
    assert_eq!(r.driver.stop(&r.vm), Ok(()));
    assert!(!r.layout().jail().exists());
    assert!(r.host().position(|e| matches!(e, Ev::Kill(_))).is_none());
}

/// Asserts the leftovers are the sorted union of the runs and the jails, once each, that
/// names no VM can have are skipped, and a missing store has none. Catches a rescue that
/// misses a jail whose run is gone or lists a stray file.
#[test]
fn leftovers_are_the_runs_and_the_jails() {
    let r = Rig::new();
    assert_eq!(r.driver.leftovers(), Ok(vec![]));
    let make = |p: PathBuf| std::fs::create_dir_all(p).expect("dir");
    make(r.dir.join("runs").join("run-b"));
    make(r.dir.join("runs").join("run-a"));
    make(r.dir.join("runs").join(".hidden"));
    std::fs::write(r.dir.join("runs").join("run-file"), "x").expect("file");
    make(r.dir.join("jail").join("firecracker").join("run-a"));
    make(r.dir.join("jail").join("firecracker").join("run-0"));
    let names = |l: Vec<VmName>| l.iter().map(|n| n.to_string()).collect::<Vec<_>>();
    assert_eq!(
        names(r.driver.leftovers().expect("list")),
        ["run-0", "run-a", "run-b"]
    );
    std::fs::remove_dir_all(r.dir.join("jail")).expect("remove");
    std::fs::write(r.dir.join("jail"), "a file").expect("file");
    assert!(matches!(r.driver.leftovers(), Err(VmError::List(_))));
}

/// Asserts destroy removes the run's directory and the jail, a destroy of nothing is Ok and
/// the name can be cloned again. Catches a destroy that leaves the disks or the jail.
#[test]
fn destroy_removes_the_run_and_the_jail() {
    let r = Rig::new();
    r.booted();
    assert_eq!(r.driver.destroy(&r.vm), Ok(()));
    assert!(!r.layout().run().exists());
    assert!(!r.layout().jail().exists());
    assert_eq!(r.driver.leftovers(), Ok(vec![]));
    assert_eq!(r.driver.destroy(&r.vm), Ok(()));
    assert_eq!(r.driver.clone_base(&r.vm), Ok(()));
}

/// Asserts a destroy whose stop failed keeps the run, and one whose run cannot be removed
/// is an error of the destroy step. Catches a destroy that drops the disks of a VM that may
/// still run.
#[test]
fn a_destroy_that_cannot_finish_says_so() {
    let r = Rig::new();
    r.booted();
    lock(&r.host().script).kill_works = false;
    let err = r.driver.destroy(&r.vm).unwrap_err();
    assert!(
        matches!(
            err,
            VmError::Step {
                step: Step::Stop,
                ..
            }
        ),
        "{err}"
    );
    assert!(r.layout().run().exists());
    {
        let mut script = lock(&r.host().script);
        script.kill_works = true;
        script.remove_fails = Some(PathBuf::from("runs/run-1"));
    }
    let err = r.driver.destroy(&r.vm).unwrap_err();
    assert!(
        matches!(
            err,
            VmError::Step {
                step: Step::Destroy,
                ..
            }
        ),
        "{err}"
    );
}

/// Asserts collect waits for Firecracker to exit (it is polled until it is gone), then
/// reads each stream's tail from the outputs image through the ext4 reader, with the
/// truncation flag. Catches a read of a disk the guest still has mounted.
#[test]
fn collect_waits_for_the_exit_and_reads_the_tails_from_the_image() {
    let r = Rig::new();
    r.booted();
    std::fs::write(r.layout().run_file(OUTPUTS), outputs_image()).expect("image");
    lock(&r.host().script).alive_polls = Some(3);
    let got = r.driver.collect(&r.vm, 40, None).expect("collect");
    assert_eq!(got.stdout, b"hello from stdout\nsecond line\n");
    let text = stderr_text();
    assert_eq!(got.stderr, text[text.len() - 40..]);
    assert!(got.truncated);
    let alive = r
        .host()
        .events()
        .iter()
        .filter(|e| matches!(e, Ev::Alive(_)))
        .count();
    // Three polls that found it running, and the one that found it gone.
    assert_eq!(alive, 4);
    let whole = r.driver.collect(&r.vm, 1 << 20, None).expect("collect");
    assert_eq!((whole.stderr, whole.truncated), (text, false));
}

/// Asserts a Firecracker that does not exit within the stop grace makes collect fail with
/// a message about the disk, and the image, which is readable, is not read. Catches a
/// collect that returns the output of a disk the guest never unmounted.
#[test]
fn collect_fails_when_firecracker_does_not_exit() {
    let r = Rig::new();
    r.booted();
    std::fs::write(r.layout().run_file(OUTPUTS), outputs_image()).expect("image");
    let err = err_of(r.driver.collect(&r.vm, 100, None));
    assert_eq!(
        err,
        "VM run-1: collect failed: Firecracker (4242) has not exited, so the outputs disk is not consistent"
    );
}

/// Asserts a collect with no jail (a VM that never booted, or one whose Firecracker is long
/// gone) reads the image directly, and a damaged image or a missing one is a collect error
/// of the step. Catches a collect that needs the jail, and one that panics on a bad disk.
#[test]
fn collect_without_a_jail_reads_the_image_and_reports_a_damaged_one() {
    let r = Rig::new();
    r.cloned();
    // The clone's outputs disk is sparse and unformatted: not an ext4 image.
    let err = err_of(r.driver.collect(&r.vm, 10, None));
    assert!(
        err.starts_with("VM run-1: collect failed: read stdout: "),
        "{err}"
    );
    std::fs::remove_file(r.layout().run_file(OUTPUTS)).expect("remove");
    assert!(
        err_of(r.driver.collect(&r.vm, 10, None)).starts_with("VM run-1: collect failed: read ")
    );
    std::fs::write(r.layout().run_file(OUTPUTS), outputs_image()).expect("image");
    let got = r.driver.collect(&r.vm, 5, None).expect("collect");
    assert_eq!(got.stdout, b"line\n");
}

/// Asserts a pid file that is unreadable text makes collect fail. Catches a collect that
/// reads a disk whose VM it cannot find.
#[test]
fn collect_with_a_bad_pid_file_fails() {
    let r = Rig::new();
    r.booted();
    std::fs::write(r.layout().root_file(PID_FILE), "0").expect("pid file");
    assert!(err_of(r.driver.collect(&r.vm, 10, None)).contains("holds no pid"));
}

fn shell(script: &str) -> ExecRequest {
    ExecRequest {
        argv: vec!["/bin/sh".to_owned(), "-c".to_owned(), script.to_owned()],
        env: vec![("PATH".to_owned(), "/usr/bin:/bin".to_owned())],
        timeout_ms: 30_000,
        outputs: Vec::new(),
    }
}

#[path = "lease_linux_budget_tests.rs"]
mod budget;

#[path = "lease_linux_guest_tests.rs"]
mod guest;

#[path = "lease_linux_mount_tests.rs"]
mod mounts;

#[path = "lease_linux_contract_tests.rs"]
mod contract;

#[path = "lease_linux_error_tests.rs"]
mod errors;
