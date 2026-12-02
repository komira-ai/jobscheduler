//! `--host-memory-reserve`: a crun agent whose unit runs in `jobscheduler.slice` caps that slice
//! at the host's memory less the reserve before it says hello, so the jobs together leave the
//! rest of the host (the storage daemons, the update service, the kernel) the reserve whatever
//! the host's size; and the hello reports the cap the slice was given as `memory-cap-bytes`, so
//! the server books against it. Each agent runs on a fake build node of 251.75 GiB whose slice
//! starts at the js-agent package's `MemoryMax=93%`, with a scripted `systemctl` that writes
//! the slice's `memory.max` as systemd does. (Linux only: only the crun runtime runs in the
//! slice.)

use serde_json::Value;

use crate::crun_default::start_edited;
use crate::crun_host::Fixture;
use crate::support::{Host, Written};

const GIB: u64 = 1 << 30;

/// The memory of a build node: 251.75 GiB, `MemTotal: 263979008 kB`.
const NODE: u64 = 263_979_008 * 1024;

/// The `memory.max` the package's `MemoryMax=93%` gives that node's slice.
const NINETY_THREE: u64 = 251_392_487_424;

/// The slice's `memory.max`.
const SLICE_MAX: &str = "/sys/fs/cgroup/jobscheduler.slice/memory.max";

/// The node as an agent of the js-agent package sees it: its unit in `jobscheduler.slice`, the
/// slice at 93%, and a `systemctl set-property` that gives the slice `cap` bytes, writing them
/// to `written`.
fn node(cap: u64, written: &Written) -> impl Fn(Host) -> Host {
    move |mut host: Host| {
        host.commands.written = written.clone();
        let line = format!(
            "/usr/bin/systemctl set-property --runtime jobscheduler.slice MemoryMax={cap}"
        );
        host.commands = host
            .commands
            .with_effect(&line, SLICE_MAX, &format!("{cap}\n"));
        host.files = host
            .files
            .with("/proc/meminfo", "MemTotal:       263979008 kB\n")
            .with(
                "/proc/self/cgroup",
                "0::/jobscheduler.slice/js-agent-crun.service/supervisor\n",
            )
            .with(SLICE_MAX, &format!("{NINETY_THREE}\n"))
            .with(
                "/sys/fs/cgroup/jobscheduler.slice/js-agent-crun.service/memory.max",
                "max\n",
            )
            .sharing(&host.commands);
        host
    }
}

/// Starts a crun agent with `extra` on the node whose `systemctl` gives the slice `cap`; returns
/// the slice's `memory.max` after the start and the agent's hello.
fn start(name: &str, extra: &[&str], cap: u64) -> (Option<String>, Value) {
    let fixture = Fixture::with_ids(name, 990, 991);
    let written = Written::default();
    let (started, sent) = start_edited(&fixture, extra, &node(cap, &written));
    let hello = sent.first().cloned();
    let hello = hello.unwrap_or_else(|| panic!("{extra:?}: no hello: {}", started.ran.err));
    let slice = written.borrow().get(SLICE_MAX).cloned();
    (slice, hello)
}

/// Proves the slice of a 251.75 GiB node is capped at its memory less the reserve: 40 GiB by
/// default (211.75 GiB for the jobs), and 60 GiB on a host whose flags file says
/// `--host-memory-reserve 64424509440` (191.75 GiB), whatever the package's 93% gave it before.
/// Catches a slice left at a share of the host that leaves the daemons beside the jobs less
/// than they use, so a host-wide OOM fires before the slice's own.
#[test]
fn the_slice_is_capped_at_the_hosts_memory_less_the_reserve() {
    let default = NODE - 40 * GIB;
    assert_eq!(default, 227_364_831_232);
    let (slice, _) = start("reserve-default", &[], default);
    assert_eq!(slice, Some(format!("{default}\n")));
    let reserve = (60 * GIB).to_string();
    let given = NODE - 60 * GIB;
    let (slice, _) = start("reserve-given", &["--host-memory-reserve", &reserve], given);
    assert_eq!(slice, Some(format!("{given}\n")));
}

/// Proves the hello reports the cap the slice was given, as `memory-cap-bytes` and as the
/// memory the host offers, for the default reserve and for one the flags give. Catches a server
/// that books against the slice's old cap after the reserve lowered it.
#[test]
fn the_hello_reports_the_cap_the_slice_was_given() {
    for (name, extra, cap) in [
        ("hello-default", vec![], NODE - 40 * GIB),
        (
            "hello-given",
            vec!["--host-memory-reserve", "64424509440"],
            NODE - 60 * GIB,
        ),
    ] {
        let (_, hello) = start(name, &extra, cap);
        let reported = &hello["capabilities"]["memory-cap-bytes"];
        assert_eq!(reported.as_str(), Some(cap.to_string().as_str()), "{name}");
        assert_eq!(hello["shape"]["memory_bytes"], cap, "{name}");
    }
}
