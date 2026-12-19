//! The info line a pass says for a host refused as `memory-curve` or as `cpu-curve`
//! ([`super::TERMS_EVERY_MS`]): the latest refusal's figures and, for memory, what filled the
//! host's memory charge at its slot and, for CPU, the offset of the sum that failed and the
//! readings' correction there, said for a host and kind at most once a minute of farm time. The
//! refusals are booked as the walk books them ([`Engine::book_memory_refusal`]), and the engine's
//! time is moved by walks that offer nothing.

use std::collections::BTreeMap;
use std::time::Duration;

use js_jobs::JobId;
use js_sched::{CurveTerms, Refusal, RefusalKind};
use js_types::HostId;

use crate::engine::jobs::{OpenHost, PassMetrics};
use crate::engine::memory_terms::MemoryTerms;
use crate::engine::rig::{at, candidate, engine_with, every, host};
use crate::engine::{Engine, Settings};
use crate::map;
use crate::sizes::curve_rig::capture_targets;

const GIB: u64 = 1 << 30;

/// What the info line says before its fields.
const SAID: &str = "INFO js_sched_placer::engine::refusals: a host refused queued jobs as \
                    memory-curve; what filled its memory charge";

/// What the info line of a `cpu-curve` refusal says before its fields.
const SAID_CPU: &str = "INFO js_sched_placer::engine::refusals: a host refused queued jobs as \
                        cpu-curve; what filled its CPU sum";

/// Metrics that keep nothing.
struct Quiet;

impl PassMetrics for Quiet {
    fn job_placed(&self, _: Duration) {}

    fn store_write_failed(&self) {}
}

/// An engine over hosts `a` and `b`, at farm time 0.
fn engine() -> Engine {
    engine_with(Settings::default(), &every(&[("a", &[]), ("b", &[])]))
}

/// Moves `engine`'s time to `ms` by a walk over `a` and `b` that offers no job.
fn tick(engine: &mut Engine, ms: u64) {
    let open: BTreeMap<HostId, OpenHost> = ["a", "b"]
        .into_iter()
        .map(|name| (host(name), OpenHost::default()))
        .collect();
    let (decided, _) = engine.walk_jobs(&[], &open, at(ms));
    assert!(decided.is_empty());
}

/// Books that host `on` refused `job` as `memory-curve`: 30 GiB counted (2 GiB of leases and
/// a residual of 28 GiB, the reading 30 GiB, no job), 4 GiB new, a limit of 32 GiB, at slot 0.
fn refuse(engine: &mut Engine, on: &str, job: &str) {
    let refusal = Refusal {
        kind: RefusalKind::MemoryCurve,
        counted: 30 * GIB,
        new: 4 * GIB,
        limit: 32 * GIB,
        measured_cpu_millis: None,
        terms: None,
    };
    let terms = MemoryTerms::at(0, &[], (2 * GIB, 28 * GIB, 30 * GIB));
    let job = JobId::parse(job).unwrap();
    engine.book_memory_refusal(&job, map::worker(&host(on)), refusal, Some(terms));
}

/// Books that host `on` refused `job` as `cpu-curve`: 84 000 m counted at 40.25 s, 12 000 m new, a
/// limit of 88 000 m, the readings' correction there -6 000 m.
fn refuse_cpu(engine: &mut Engine, on: &str, job: &str) {
    let refusal = Refusal {
        kind: RefusalKind::CpuCurve,
        counted: 84_000,
        new: 12_000,
        limit: 88_000,
        measured_cpu_millis: None,
        terms: Some(CurveTerms {
            offset_ms: 40_250,
            correction: -6_000,
        }),
    };
    let job = JobId::parse(job).unwrap();
    engine.book_refusal(&job, map::worker(&host(on)), refusal);
}

/// The pass's info lines of memory-curve terms, each without its leading padding.
fn said(engine: &mut Engine) -> Vec<String> {
    said_pair(engine).0
}

/// The pass's info lines of cpu-curve figures, each without its leading padding.
fn said_cpu(engine: &mut Engine) -> Vec<String> {
    said_pair(engine).1
}

/// The pass's info lines of memory-curve terms and of cpu-curve figures, each without its leading
/// padding, from one take of the refusals.
fn said_pair(engine: &mut Engine) -> (Vec<String>, Vec<String>) {
    let (lines, guard) = capture_targets();
    engine.take_refused().announce(&Quiet);
    drop(guard);
    let lines: Vec<String> = lines
        .taken()
        .into_iter()
        .map(|line| line.trim_start().to_owned())
        .collect();
    let only = |start: &str| {
        lines
            .iter()
            .filter(|line| line.starts_with(start))
            .cloned()
            .collect()
    };
    (only(SAID), only(SAID_CPU))
}

/// The info line of host `on` that refused `count` jobs as `cpu-curve`, the latest `job`, by
/// [`refuse_cpu`].
fn line_cpu(on: &str, count: u64, job: &str) -> String {
    format!(
        "{SAID_CPU} host={on} refused={count} job={job} detail=counted 84000m + new 12000m > \
         limit 88000m s=40.250s correction=-6000m"
    )
}

/// The info line of host `on` that refused `count` jobs, the latest `job`, by [`refuse`].
fn line(on: &str, count: u64, job: &str) -> String {
    format!(
        "{SAID} host={on} refused={count} job={job} detail=counted 30720MiB + new 4096MiB > \
         limit 32768MiB slot=0 ahead=0s jobs=0MiB leases=2048MiB residual=28672MiB \
         reading=30720MiB reported=0/0 held=0MiB above_held=0MiB top=[] classes=[] \
         undercharged=[]"
    )
}

/// Asserts a pass in which host `a` refused two jobs as `memory-curve` says at info, in full,
/// the count, the latest job, its figures and every term of the host's memory charge at the
/// slot it names, in one line for the host. Catches the terms left at debug, which the server
/// does not log, so a stretch of refusals shows no figures.
#[test]
fn a_memory_curve_refusal_says_its_figures_and_terms_at_info() {
    let mut engine = engine();
    tick(&mut engine, 1_000);
    refuse(&mut engine, "a", "j1");
    refuse(&mut engine, "a", "j2");
    assert_eq!(said(&mut engine), [line("a", 2, "j2")]);
}

/// Asserts a host's terms are said again only once a minute of farm time has passed since they
/// were last said: said at 1 s, not at 60.999 s (refused again), said at 61 s exactly, with
/// the count and latest job of that pass alone. Catches a line at every pass (hundreds a
/// minute in a stretch) and a host never said again once said.
#[test]
fn a_hosts_terms_are_said_again_only_a_minute_later() {
    let mut engine = engine();
    tick(&mut engine, 1_000);
    refuse(&mut engine, "a", "j1");
    assert_eq!(said(&mut engine), [line("a", 1, "j1")]);
    tick(&mut engine, 60_999);
    refuse(&mut engine, "a", "j2");
    assert!(said(&mut engine).is_empty());
    tick(&mut engine, 61_000);
    refuse(&mut engine, "a", "j3");
    assert_eq!(said(&mut engine), [line("a", 1, "j3")]);
}

/// Asserts each host keeps its own minute: `a` said at 1 s, `b` first refused at 30 s is said
/// then while `a`, refused again, is not; at 61 s `a` is said and `b` is not. A pass that
/// refused `a` on another kind alone says nothing and does not restart its minute. Catches one
/// minute shared by every host (so a second host's terms wait, or are lost) and a minute
/// restarted by a pass that said nothing.
#[test]
fn each_host_keeps_its_own_minute() {
    let mut engine = engine();
    tick(&mut engine, 1_000);
    refuse(&mut engine, "a", "j1");
    assert_eq!(said(&mut engine), [line("a", 1, "j1")]);
    tick(&mut engine, 30_000);
    refuse(&mut engine, "a", "j2");
    refuse(&mut engine, "b", "j3");
    assert_eq!(said(&mut engine), [line("b", 1, "j3")]);
    tick(&mut engine, 45_000);
    let cpu = Refusal {
        kind: RefusalKind::Cpu,
        counted: 8_000,
        new: 2_000,
        limit: 8_800,
        measured_cpu_millis: None,
        terms: None,
    };
    let job = JobId::parse("j4").unwrap();
    engine.book_refusal(&job, map::worker(&host("a")), cpu);
    assert!(said(&mut engine).is_empty());
    tick(&mut engine, 61_000);
    refuse(&mut engine, "a", "j5");
    refuse(&mut engine, "b", "j6");
    assert_eq!(said(&mut engine), [line("a", 1, "j5")]);
}

/// Asserts a host that is gone and comes back under its name has its terms said at its first
/// refusal: `a` said at 1 s, gone at 10 s, up again and refused at 20 s, said then. Catches a
/// gone host's minute kept, so the host's first stretch after it is back shows no terms.
#[test]
fn a_host_that_is_gone_and_back_is_said_at_its_first_refusal() {
    let mut engine = engine();
    tick(&mut engine, 1_000);
    refuse(&mut engine, "a", "j1");
    assert_eq!(said(&mut engine), [line("a", 1, "j1")]);
    engine.host_gone(&host("a"));
    let back = candidate("a", &[]);
    engine.host_up(&back.host, &back.shape, at(20_000));
    tick(&mut engine, 20_000);
    refuse(&mut engine, "a", "j2");
    assert_eq!(said(&mut engine), [line("a", 1, "j2")]);
}

/// Asserts a pass in which host `a` refused two jobs as `cpu-curve` says at info, in full, the
/// count, the latest job and its figures with the offset of the sum that failed and the readings'
/// correction there, in one line for the host, and no memory line. Catches the CPU figures left at
/// debug, which the server does not log, so a stretch of refusals for the cores shows no figures.
#[test]
fn a_cpu_curve_refusal_says_its_figures_offset_and_correction_at_info() {
    let mut engine = engine();
    tick(&mut engine, 1_000);
    refuse_cpu(&mut engine, "a", "j1");
    refuse_cpu(&mut engine, "a", "j2");
    refuse(&mut engine, "a", "j3");
    let (memory, cpu) = said_pair(&mut engine);
    assert_eq!(cpu, [line_cpu("a", 2, "j2")]);
    assert_eq!(memory, [line("a", 1, "j3")]);
}

/// Asserts a host's `cpu-curve` line is said again only once a minute of farm time has passed
/// since it was last said: said at 1 s, not at 60.999 s, said at 61 s exactly, with the count and
/// latest job of that pass alone. Catches a line at every pass and a host never said again.
#[test]
fn a_hosts_cpu_curve_figures_are_said_again_only_a_minute_later() {
    let mut engine = engine();
    tick(&mut engine, 1_000);
    refuse_cpu(&mut engine, "a", "j1");
    assert_eq!(said_cpu(&mut engine), [line_cpu("a", 1, "j1")]);
    tick(&mut engine, 60_999);
    refuse_cpu(&mut engine, "a", "j2");
    assert!(said_cpu(&mut engine).is_empty());
    tick(&mut engine, 61_000);
    refuse_cpu(&mut engine, "a", "j3");
    assert_eq!(said_cpu(&mut engine), [line_cpu("a", 1, "j3")]);
}

/// Asserts a host keeps a minute for each kind: its `memory-curve` line said at 1 s does not hold
/// back its `cpu-curve` line at 30 s, and the `cpu-curve` line said at 30 s does not restart the
/// memory kind's minute, which is said again at 61 s while the CPU kind's is not. Catches one
/// minute shared by both kinds of a host, so one kind's line hides the other's.
#[test]
fn a_host_keeps_its_own_minute_for_each_of_cpu_curve_and_memory_curve() {
    let mut engine = engine();
    tick(&mut engine, 1_000);
    refuse(&mut engine, "a", "j1");
    assert_eq!(said_pair(&mut engine), (vec![line("a", 1, "j1")], vec![]));
    tick(&mut engine, 30_000);
    refuse(&mut engine, "a", "j2");
    refuse_cpu(&mut engine, "a", "j3");
    assert_eq!(
        said_pair(&mut engine),
        (vec![], vec![line_cpu("a", 1, "j3")])
    );
    tick(&mut engine, 61_000);
    refuse(&mut engine, "a", "j4");
    refuse_cpu(&mut engine, "a", "j5");
    assert_eq!(said_pair(&mut engine), (vec![line("a", 1, "j4")], vec![]));
}

/// Asserts a host that is gone and comes back under its name has its `cpu-curve` line said at its
/// first refusal: `a` said at 1 s, gone, up again and refused at 20 s, said then. Catches a gone
/// host's minute kept for the CPU kind.
#[test]
fn a_host_that_is_gone_and_back_is_said_for_cpu_curve_at_its_first_refusal() {
    let mut engine = engine();
    tick(&mut engine, 1_000);
    refuse_cpu(&mut engine, "a", "j1");
    assert_eq!(said_cpu(&mut engine), [line_cpu("a", 1, "j1")]);
    engine.host_gone(&host("a"));
    let back = candidate("a", &[]);
    engine.host_up(&back.host, &back.shape, at(20_000));
    tick(&mut engine, 20_000);
    refuse_cpu(&mut engine, "a", "j2");
    assert_eq!(said_cpu(&mut engine), [line_cpu("a", 1, "j2")]);
}
