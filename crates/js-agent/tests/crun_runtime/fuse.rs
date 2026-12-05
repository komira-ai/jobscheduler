//! A FUSE job over a real `crun`, as the job user: a job given the FUSE device (`fuse` in its
//! run) mounts a FUSE file system in its own mount namespace and reads the kernel's first
//! request from its descriptor, with the capabilities, network and privileges the design
//! allows it and no more; a job of the same image without it has no device and cannot mount.
//! A job given the device alone (`fuse_device`) holds no capability, makes a user and mount
//! namespace of its own and mounts there.
//!
//! The two job tests need what every test of this target needs (root in a `Delegate=yes` unit,
//! the job user `JS_JOB_USER`, the image `JS_TEST_IMAGE`) and `/dev/fuse` on the host; hosted
//! runners have it. Two more ask the agent's own probes ([`js_agent::fuse_env`]) whether this
//! host can offer the device: alone (kernel 4.18 or later, which the runners have), and with
//! the capability (`this_host_offers_fuse_jobs`, kernel 6.14 or later: the ubuntu-24.04
//! runners have 6.8, so the `js-agent-crun-runtime` workflow skips it by name, and it is run
//! on a farm node: the target's binary, as that workflow runs it, with `--ignored
//! this_host_offers_fuse_jobs`).

use js_agent::crun::read_node;
use js_agent::fuse_env::{device, probe};
use js_agent::lifecycle::{Body, Exit, Runtime, Status};

use crate::runtime_suite::{Program, Subject, spec_of};
use crate::subject;

/// What the job prints, one line for each check: the node `/dev/fuse` (or `nodev`), its
/// effective capabilities, `NoNewPrivs`, the interfaces of its network namespace, whether a
/// FUSE mount at `/tmp/m` over the descriptor it opened on `/dev/fuse` succeeded, and, when it
/// did, the length and opcode of the kernel's first request on that descriptor (opcode 26 is
/// `FUSE_INIT`), after which the mount is detached.
const SCRIPT: &str = r#"
if [ -e /dev/fuse ]; then echo "node $(stat -c '%F %t %T' /dev/fuse)"; else echo "node nodev"; fi
echo "capeff $(awk '/^CapEff:/ {print $2}' /proc/self/status)"
echo "nnp $(awk '/^NoNewPrivs:/ {print $2}' /proc/self/status)"
echo "net $(awk 'NR>2 {sub(/:.*/, "", $1); n = n (n == "" ? "" : " ") $1} END {print n}' /proc/net/dev)"
mkdir /tmp/m
if [ -e /dev/fuse ]; then exec 3<>/dev/fuse; fi
mount -t fuse -o fd=3,rootmode=40000,user_id=$(id -u),group_id=$(id -g) tenv /tmp/m 2>/dev/null
if grep -q ' /tmp/m fuse' /proc/self/mounts; then
  echo "mounted yes"
  set -- $(dd bs=1048576 count=1 <&3 2>/dev/null | od -An -tu4 -N8)
  echo "init $1 $2"
  umount -l /tmp/m
else
  echo "mounted no"
fi
echo ran
"#;

/// What a job given the FUSE device alone prints: the node, its effective capabilities,
/// `NoNewPrivs` and its interfaces as [`SCRIPT`] does, then, in a user and mount namespace it
/// makes itself (`unshare -r -m`, its id mapped to 0 there), whether a FUSE mount at `/tmp/m`
/// over a descriptor it opened on `/dev/fuse` inside that namespace succeeded, and the length
/// and opcode of the kernel's first request (`unshare failed` when the namespace could not be
/// made).
const DEVICE_SCRIPT: &str = r#"
if [ -e /dev/fuse ]; then echo "node $(stat -c '%F %t %T' /dev/fuse)"; else echo "node nodev"; fi
echo "capeff $(awk '/^CapEff:/ {print $2}' /proc/self/status)"
echo "nnp $(awk '/^NoNewPrivs:/ {print $2}' /proc/self/status)"
echo "net $(awk 'NR>2 {sub(/:.*/, "", $1); n = n (n == "" ? "" : " ") $1} END {print n}' /proc/net/dev)"
mkdir /tmp/m
unshare -r -m sh -c '
if [ -e /dev/fuse ]; then exec 3<>/dev/fuse; fi
mount -t fuse -o fd=3,rootmode=40000,user_id=0,group_id=0 tenv /tmp/m 2>/dev/null
if grep -q " /tmp/m fuse" /proc/self/mounts; then
  echo "mounted yes"
  set -- $(dd bs=1048576 count=1 <&3 2>/dev/null | od -An -tu4 -N8)
  echo "init $1 $2"
  umount -l /tmp/m
else
  echo "mounted no"
fi
' || echo "unshare failed"
echo ran
"#;

/// The FUSE mode of a job: the capability mode (`fuse`), the device alone (`fuse_device`), or
/// neither.
#[derive(Clone, Copy)]
enum Mode {
    Plain,
    Fuse,
    Device,
}

/// Runs `script` in a job of the subject's image, given the FUSE device as `mode` says, and
/// returns the lines it printed.
fn run_script(
    s: &mut subject::CrunSubject,
    runtime: &mut js_agent::crun::CrunRuntime,
    run_id: &str,
    (script, mode): (&str, Mode),
) -> Vec<String> {
    let mut spec = spec_of(s, run_id, Program::Exit(0));
    spec.fuse = matches!(mode, Mode::Fuse);
    spec.fuse_device = matches!(mode, Mode::Device);
    spec.body = Body::Container {
        image: s.image(),
        args: vec!["/bin/sh".to_owned(), "-c".to_owned(), script.to_owned()],
    };
    let id = runtime.create_and_start(&spec).expect("create and start");
    runtime.wait_ended(&id);
    let ended = runtime.poll(&id).expect("poll");
    let tail = runtime.log_tail(&id).expect("a tail").expect("the tail");
    assert_eq!(
        ended,
        Status::Exited(Exit {
            code: 0,
            oom_killed: false
        }),
        "{tail:?}"
    );
    runtime.remove(&id).expect("remove");
    tail.stdout.lines().map(str::to_owned).collect()
}

/// Proves, over a real `crun` and as the job user, that a job run with `fuse` sees
/// `/dev/fuse` as a character device 10:229 (`a e5`), holds `CAP_SYS_ADMIN` alone (effective
/// set `0000000000200000`) with `NoNewPrivs` on, has a network namespace with loopback only,
/// can mount a FUSE file system at a path of its own with `mount(2)` over the descriptor it
/// opened on the device, and reads `FUSE_INIT` (opcode 26, a header of more than 40 bytes)
/// as the kernel's first request on it; and that a job of the same image without `fuse` has
/// no `/dev/fuse`, an empty effective set, and a refused mount. Catches a device or a
/// capability that never reaches the container, a seccomp filter or device rule that keeps
/// the mount from working, a network namespace given more than loopback, and a plain job
/// given the device.
#[test]
#[ignore = "real crun as root for a job user: run by the js-agent-crun-runtime workflow"]
fn a_fuse_job_mounts_fuse_in_its_own_namespace_and_reads_init() {
    let mut s = subject::crun_subject("a_fuse_job_mounts_fuse");
    s.prepared();
    let mut runtime = s.open_as("crun-suite-fuse");
    let listed = run_script(&mut s, &mut runtime, "f1", (SCRIPT, Mode::Fuse));
    for want in [
        "node character special file a e5",
        "capeff 0000000000200000",
        "nnp 1",
        "net lo",
        "mounted yes",
        "ran",
    ] {
        assert!(
            listed.iter().any(|line| line == want),
            "{want} not in {listed:?}"
        );
    }
    let init = listed
        .iter()
        .find_map(|line| line.strip_prefix("init "))
        .unwrap_or_else(|| panic!("no init line in {listed:?}"));
    let numbers: Vec<u32> = init
        .split_whitespace()
        .map(|number| number.parse().expect("a number"))
        .collect();
    assert_eq!(numbers.len(), 2, "{init:?}");
    assert_eq!(numbers[1], 26, "the opcode of the first request: {init:?}");
    assert!(numbers[0] > 40, "the length of FUSE_INIT: {init:?}");

    let listed = run_script(&mut s, &mut runtime, "f2", (SCRIPT, Mode::Plain));
    for want in ["node nodev", "capeff 0000000000000000", "mounted no", "ran"] {
        assert!(
            listed.iter().any(|line| line == want),
            "{want} not in {listed:?}"
        );
    }
    assert!(
        !listed.iter().any(|line| line.starts_with("init ")),
        "{listed:?}"
    );
}

/// The `init <length> <opcode>` line of `listed`, as two numbers.
fn init_of(listed: &[String]) -> Vec<u32> {
    let init = listed
        .iter()
        .find_map(|line| line.strip_prefix("init "))
        .unwrap_or_else(|| panic!("no init line in {listed:?}"));
    init.split_whitespace()
        .map(|number| number.parse().expect("a number"))
        .collect()
}

/// Proves, over a real `crun` and as the job user, that a job run with `fuse_device` sees
/// `/dev/fuse` as a character device 10:229 (`a e5`), holds no capability (effective set
/// `0000000000000000`) with `NoNewPrivs` on and loopback only, and still mounts a FUSE file
/// system: in a user and mount namespace it makes itself, over a descriptor it opened on the
/// device there, reading `FUSE_INIT` (opcode 26) as the kernel's first request; and that a job
/// of the same image without the device makes the namespace but cannot mount. This is what a
/// black-box test's driver does on the farm (`devices = ["fuse"]`). Catches a device-only job
/// given a capability, a seccomp filter or a device rule that keeps the nested mount from
/// working, and a job that mounts FUSE without the device.
#[test]
#[ignore = "real crun as root for a job user: run by the js-agent-crun-runtime workflow"]
fn a_device_only_job_mounts_fuse_in_a_namespace_of_its_own_without_a_capability() {
    let mut s = subject::crun_subject("a_device_only_job_mounts_fuse");
    s.prepared();
    let mut runtime = s.open_as("crun-suite-fuse-device");
    let listed = run_script(&mut s, &mut runtime, "d1", (DEVICE_SCRIPT, Mode::Device));
    for want in [
        "node character special file a e5",
        "capeff 0000000000000000",
        "nnp 1",
        "net lo",
        "mounted yes",
        "ran",
    ] {
        assert!(
            listed.iter().any(|line| line == want),
            "{want} not in {listed:?}"
        );
    }
    let numbers = init_of(&listed);
    assert_eq!(numbers.len(), 2, "{listed:?}");
    assert_eq!(
        numbers[1], 26,
        "the opcode of the first request: {listed:?}"
    );
    assert!(numbers[0] > 40, "the length of FUSE_INIT: {listed:?}");

    let listed = run_script(&mut s, &mut runtime, "d2", (DEVICE_SCRIPT, Mode::Plain));
    for want in ["node nodev", "capeff 0000000000000000", "mounted no", "ran"] {
        assert!(
            listed.iter().any(|line| line == want),
            "{want} not in {listed:?}"
        );
    }
    assert!(
        !listed.iter().any(|line| line == "unshare failed"),
        "{listed:?}"
    );
}

/// Proves this host can give a job the FUSE device by the agent's own probe: its kernel is
/// at least 6.14 and `/dev/fuse` is the FUSE device. The answer for FUSE over io_uring is
/// printed and not asserted: the farm boots with `fuse.enable_uring` off until the node
/// image sets it. Catches a node the farm believes fit for FUSE kernel tests that the agent
/// would not report `fuse-jobs` on.
#[test]
#[ignore = "a node with kernel >= 6.14 and /dev/fuse: run on a farm node (see the module)"]
fn this_host_offers_fuse_jobs() {
    let env = probe(
        &|path| std::fs::read_to_string(path).map_err(|why| why.to_string()),
        read_node,
    );
    println!("fuse-uring: {:?}", env.uring);
    assert_eq!(
        env.jobs,
        Ok(()),
        "this host cannot give a job the FUSE device"
    );
}

/// Proves this host can give a job the FUSE device alone by the agent's own probe: its kernel
/// is at least 4.18 and `/dev/fuse` is the FUSE device, as on the hosted runners and the farm's
/// nodes. Catches a host the device-only job test runs on that the agent would not report
/// `fuse-device` on.
#[test]
#[ignore = "a host with /dev/fuse: run by the js-agent-crun-runtime workflow"]
fn this_host_offers_the_fuse_device_alone() {
    let found = device(
        &|path| std::fs::read_to_string(path).map_err(|why| why.to_string()),
        read_node,
    );
    assert_eq!(
        found,
        Ok(()),
        "this host cannot give a job the FUSE device alone"
    );
}
