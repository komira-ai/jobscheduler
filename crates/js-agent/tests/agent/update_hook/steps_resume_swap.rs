//! `resume` and a host whose swap or zswap changed during a maintenance run (hostkeeper's
//! maintenance-updates design, 5.2): the host facts are read by [`host_facts`] over the files of
//! a Linux host (`/proc/meminfo` and `/sys/module/zswap/parameters/enabled`), as the agent reads
//! them, so the swap size and the zswap state are part of what a changed host restarts the agent
//! for. The lease server learns both only from the agent's hello, which the agent builds once at
//! start.

use std::cell::RefCell;

use js_agent::update_hook::{Done, host_facts};
use js_agent::usage::{PROC_MEMINFO, ZSWAP_ENABLED};

use super::maintain_rig::{Probe, Rig, hello, note_text, set_job, succeeded, succeeded_with};
use crate::support::{
    Host, MEMINFO, NVIDIA_CMD, code, linux_host, mac_host, run_scripted, welcome,
};

/// 64 GiB of swap, as `/proc/meminfo` gives it in KiB.
const SWAP_64_GIB_KIB: u64 = 64 << 20;

/// What the changes of a resume that restarts the agent are, in order.
const RESTARTED: [&str; 6] = [
    "units.stop",
    "units.start",
    "hello",
    "hold.release",
    "lease.uncordon",
    "hold.released",
];

/// What the changes of a resume that restarts nothing are, in order.
const PUT_BACK: [&str; 3] = ["hold.release", "lease.uncordon", "hold.released"];

/// What a resume that does not restart a busy agent says.
const NOT_RESTARTED: &str = "the host facts changed and the host is not idle: the agent was not \
                             restarted, and says hello with the facts it read when it started";

/// The swap and zswap of a host's files: `swap_kib` the `SwapTotal` line in KiB (no line when
/// `None`), `zswap` the text of the zswap parameter (no file when `None`).
#[derive(Clone, Copy)]
struct Swap {
    swap_kib: Option<u64>,
    zswap: Option<&'static str>,
}

/// A Linux host with no GPU (so the line is short) whose files hold `swap`.
fn host_with(swap: Swap) -> Host {
    let mut host = linux_host();
    host.commands = host.commands.with(NVIDIA_CMD, Err("no driver"));
    let meminfo = match swap.swap_kib {
        Some(kib) => format!("{MEMINFO}SwapTotal: {kib:>14} kB\nSwapFree: {kib:>15} kB\n"),
        None => MEMINFO.to_owned(),
    };
    host.files = host.files.with(PROC_MEMINFO, &meminfo);
    host.files = match swap.zswap {
        Some(text) => host.files.with(ZSWAP_ENABLED, text),
        None => host.files.without(ZSWAP_ENABLED),
    };
    host
}

/// The facts line of the host with `swap`.
fn line_of(swap: Swap) -> String {
    let host = host_with(swap);
    host_facts(&host.platform, &host.commands, &host.files, host.metal).unwrap()
}

/// A drained host whose facts are read from its files, which hold `before` at the drain: the
/// rig, and the cell that holds what the files hold now (the resume's probe logs its own changes). The drain notes the line of `before`
/// and changes no unit.
fn drained_with(name: &str, before: Swap) -> (Rig, RefCell<Swap>) {
    let rig = Rig::new(name);
    let now = RefCell::new(before);
    let drained = {
        let probe = Probe::new(&rig);
        probe.read_facts_with(|| {
            let host = host_with(*now.borrow());
            host_facts(&host.platform, &host.commands, &host.files, host.metal)
        });
        assert_eq!(probe.drain(&rig.params), succeeded());
        probe.changes()
    };
    assert_eq!(
        rig.hold_text(),
        Some(note_text(false, Some(&line_of(before))))
    );
    assert_eq!(
        drained.iter().filter(|c| c.starts_with("units.")).count(),
        0
    );
    (rig, now)
}

/// Runs `resume` over `rig`, the facts read from the files `now` holds, with the agent saying
/// hello at the first pause; gives how it ended and its changes.
fn resume_reading(rig: &Rig, now: &RefCell<Swap>) -> (Done, Vec<&'static str>) {
    let probe = Probe::new(rig);
    probe.read_facts_with(|| {
        let host = host_with(*now.borrow());
        host_facts(&host.platform, &host.commands, &host.files, host.metal)
    });
    probe.at_pause(|p, taken| {
        if taken == 1 {
            hello(p);
        }
    });
    let done = probe.resume(&rig.params);
    (done, probe.changes())
}

/// The `swap_bytes` and `zswap` of the hello an agent started on the host with `swap` sends.
fn hello_of(swap: Swap) -> (serde_json::Value, serde_json::Value) {
    let host = host_with(swap);
    let (ran, sent, _) = run_scripted(&["--host-id", "fine"], &host, vec![welcome(1)], 1);
    assert_eq!(ran.status(), code(0), "{}", ran.err);
    let sent = sent.borrow();
    let hello = &sent[0].1;
    (
        hello.get("swap_bytes").cloned().unwrap_or_default(),
        hello.get("zswap").cloned().unwrap_or_default(),
    )
}

/// Asserts that swap added to an idle host after the drain (`SwapTotal` 0 kB at the drain,
/// 64 GiB at the resume, zswap on throughout) restarts the agent at the resume: the unit is
/// stopped and started and the new session's hello is waited for before the hold ends and the
/// cordon is lifted; and that the hello an agent started then sends carries the 64 GiB. It
/// catches a facts line without the swap size, with which the agent would keep the hello that
/// says the host has no swap, and the lease server would go on refusing its jobs for that.
#[test]
fn swap_added_after_the_drain_restarts_an_idle_agent_whose_hello_then_carries_it() {
    let before = Swap {
        swap_kib: Some(0),
        zswap: Some("Y\n"),
    };
    let after = Swap {
        swap_kib: Some(SWAP_64_GIB_KIB),
        ..before
    };
    assert_eq!(hello_of(before).0, serde_json::json!(0));
    let (rig, now) = drained_with("hook-resume-swap-added", before);
    *now.borrow_mut() = after;

    let (done, changes) = resume_reading(&rig, &now);
    assert_eq!(done, succeeded());
    assert_eq!(changes, RESTARTED);
    assert_eq!(rig.hold_text(), None);
    assert_eq!(rig.expiry(), None);
    assert_eq!(
        hello_of(after),
        (serde_json::json!(64_u64 << 30), serde_json::json!(true))
    );
}

/// Asserts that swap added to a host that is running a job restarts nothing: the resume ends
/// the hold and lifts the cordon, and its success says by its exact detail that the agent was
/// not restarted. It catches a restart that cuts the job short.
#[test]
fn swap_added_on_a_busy_host_restarts_nothing_and_the_success_says_so() {
    let before = Swap {
        swap_kib: Some(0),
        zswap: None,
    };
    let (rig, now) = drained_with("hook-resume-swap-busy", before);
    *now.borrow_mut() = Swap {
        swap_kib: Some(SWAP_64_GIB_KIB),
        ..before
    };
    set_job(&rig.world, true);

    let (done, changes) = resume_reading(&rig, &now);
    assert_eq!(done, succeeded_with(NOT_RESTARTED));
    assert_eq!(changes, PUT_BACK);
    assert_eq!(rig.hold_text(), None);
}

/// Asserts that a host whose swap and zswap are as they were at the drain restarts nothing: the
/// facts read over the same files give the same line. It catches a line that differs between two
/// reads of the same host, which would restart every idle agent at every resume.
#[test]
fn unchanged_swap_and_zswap_restart_nothing() {
    let same = Swap {
        swap_kib: Some(SWAP_64_GIB_KIB),
        zswap: Some("Y\n"),
    };
    let (rig, now) = drained_with("hook-resume-swap-same", same);
    let (done, changes) = resume_reading(&rig, &now);
    assert_eq!(done, succeeded());
    assert_eq!(changes, PUT_BACK);
}

/// Asserts that zswap turned off while the swap stays the same restarts an idle agent, and that
/// the hello an agent started then says zswap is off. It catches a line that names the swap size
/// and not the zswap state.
#[test]
fn zswap_turned_off_alone_restarts_an_idle_agent() {
    let before = Swap {
        swap_kib: Some(SWAP_64_GIB_KIB),
        zswap: Some("Y\n"),
    };
    let after = Swap {
        zswap: Some("N\n"),
        ..before
    };
    let (rig, now) = drained_with("hook-resume-zswap-off", before);
    *now.borrow_mut() = after;
    let (done, changes) = resume_reading(&rig, &now);
    assert_eq!(done, succeeded());
    assert_eq!(changes, RESTARTED);
    assert_eq!(hello_of(after).1, serde_json::json!(false));
}

/// The facts line the previous release's `drain` noted for the host of [`host_with`]: no swap or
/// zswap part.
const PREVIOUS_LINE: &str = "os=linux arch=x86_64 os_version= cpu_millis=8000 \
                             memory_bytes=34359738368 gpus=0 gpu_class= gpu_devices=";

/// A host drained by the previous release, whose note holds [`PREVIOUS_LINE`], and whose files
/// hold `swap` at the resume.
fn drained_by_the_previous_release(name: &str, swap: Swap) -> (Rig, RefCell<Swap>) {
    let rig = Rig::new(name);
    {
        let probe = Probe::new(&rig);
        probe.read_facts_with(|| Ok(PREVIOUS_LINE.to_owned()));
        assert_eq!(probe.drain(&rig.params), succeeded());
    }
    assert_eq!(rig.hold_text(), Some(note_text(false, Some(PREVIOUS_LINE))));
    (rig, RefCell::new(swap))
}

/// Asserts what a resume of this release does with a hold the previous release's drain wrote,
/// whose facts line has no swap or zswap part: on a Linux host that reads a swap size (every
/// Linux host's `/proc/meminfo` has `SwapTotal`) the lines differ once, so an idle agent is
/// restarted once and a busy one is not (the success says so); a host whose files give neither
/// part reads the previous line exactly and restarts nothing; and a Mac's line is the previous
/// release's, with no swap or zswap part even when such files read. It catches a line whose
/// change of shape would restart a Mac or a host that reads no swap at its first resume after
/// the update, and a line of this release that still equals the previous one on a host with swap
/// (which would leave that host's hello stale).
#[test]
fn a_hold_the_previous_release_wrote_restarts_an_idle_linux_agent_with_swap_once() {
    let with_swap = Swap {
        swap_kib: Some(0),
        zswap: None,
    };
    let (rig, now) = drained_by_the_previous_release("hook-resume-previous", with_swap);
    let (done, changes) = resume_reading(&rig, &now);
    assert_eq!(done, succeeded());
    assert_eq!(changes, RESTARTED);

    let (rig, now) = drained_by_the_previous_release("hook-resume-previous-busy", with_swap);
    set_job(&rig.world, true);
    let (done, changes) = resume_reading(&rig, &now);
    assert_eq!(done, succeeded_with(NOT_RESTARTED));
    assert_eq!(changes, PUT_BACK);

    let neither = Swap {
        swap_kib: None,
        zswap: None,
    };
    assert_eq!(line_of(neither), PREVIOUS_LINE);
    let (rig, now) = drained_by_the_previous_release("hook-resume-previous-none", neither);
    let (done, changes) = resume_reading(&rig, &now);
    assert_eq!(done, succeeded());
    assert_eq!(changes, PUT_BACK);

    let mut mac = mac_host();
    let before = host_facts(&mac.platform, &mac.commands, &mac.files, mac.metal).unwrap();
    mac.files = mac
        .files
        .with(PROC_MEMINFO, &format!("{MEMINFO}SwapTotal: 1048576 kB\n"))
        .with(ZSWAP_ENABLED, "Y\n");
    let after = host_facts(&mac.platform, &mac.commands, &mac.files, mac.metal).unwrap();
    assert_eq!(after, before);
    assert!(!after.contains("swap"), "{after}");
}
