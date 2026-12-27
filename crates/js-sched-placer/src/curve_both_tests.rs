//! Both curves bind under `--placement-curves on`: a job is placed on a curve host only when its
//! CPU curve fits the host's CPU sum at every point and its memory curve fits the host's memory
//! sum at every point. Each pass is one walk over host `a`, 88 cores and 256 GiB held to
//! [`ROOM`] of memory, read once 1 s before the walk (a fresh memory reading, and no CPU window
//! yet, so the CPU is judged by the jobs' curves alone). The host holds one job of nothing that
//! started before the reading ([`keeper`]: no CPU, no memory, no class), so the reading has a job
//! in it and its [`USED`] counts in full as the host term; with no job running a reading is the
//! host's own use and never raises the sum.
//!
//! Two classes are taught 24 runs of 60 s that each record both series, flat:
//! - `cpu-heavy` uses 8 cores and holds 1 GiB;
//! - `mem-heavy` uses a quarter core and holds 20 GiB.

use std::collections::BTreeMap;

use js_jobs::{AllocationId, Booked, Capacity, JobId, JobRecord};
use js_sched::RefusalKind;
use js_sizing::{JobCurve, faded};
use js_types::HostId;
use js_types::sched::usage::NodeLoad;

use super::LiveJob;
use super::tests::{NOW_MS, declaring, forwarding, port_held};
use crate::curves::CurveSettings;
use crate::engine::jobs::OpenHost;
use crate::engine::rig::{Tables, at, capped_shape, host};
use crate::engine::{Engine, Settings};
use crate::room::Room;
use crate::sizes::Curves;
use crate::sizes::curve_rig::{queued_of, queued_spec, teach_both};

const GIB: u64 = 1 << 30;
const MIB: u64 = 1 << 20;

/// The memory the room holds host `a` to: its schedulable memory.
const ROOM: u64 = 100 * GIB;

/// What host `a` reads in use before the walk: 1 GiB, which no job accounts for (its one job,
/// [`keeper`], holds nothing).
const USED: u64 = GIB;

/// The CPU host `a` may be summed to: its 88 cores.
const LIMIT: u64 = 88_000;

/// The CPU a job of `cpu-heavy` books at every slot, and of `mem-heavy`.
const HEAVY_CPU: u64 = 8_000;
const LIGHT_CPU: u64 = 250;

/// A live job on `a` that books and holds nothing and has no class, started 10 s before
/// [`NOW_MS`] (before the reading, 1 s before it): its curves are 0 at every point, and it is a job
/// that ran when the host was read, so the host's reading counts in full beyond the jobs.
fn keeper(engine: &mut Engine) {
    let (job, on) = (JobId::parse("keeper").unwrap(), host("a"));
    let booked = Booked::Shape {
        cpu_millis: 0,
        memory_bytes: 0,
        disk_bytes: 0,
        accelerators: 0,
        open_files: 0,
    };
    engine.take_job(&job, &on, booked, Vec::new(), false);
    let held = LiveJob {
        allocation: AllocationId::from_bits([7; 16]),
        host: on,
        flat_millis: 0,
        memory_bytes: 0,
        memory_key: None,
        mean_keys: None,
        started_ms: Some(NOW_MS - 10_000),
        ended: None,
        cpu_keys: None,
    };
    engine.book.live.insert(job, held);
}

/// Host `a` under `--placement-curves on`, taught both classes, holding [`keeper`] and read once:
/// the engine, its job tables and the host as the walk offers it.
fn host_a() -> (Engine, Tables, BTreeMap<HostId, OpenHost>) {
    let settings = Settings {
        curves: Curves::On,
        ..Settings::default()
    };
    let mut engine = Engine::build(settings, at(0)).with_curve_settings(CurveSettings::default());
    let shape = capped_shape(88_000, 256 * GIB);
    engine.host_up(&host("a"), &shape, at(0));
    let tables = Tables::new();
    teach_both(engine.sizes(), &tables, ("cpu-heavy", 24), (128, 1_024, 60));
    teach_both(engine.sizes(), &tables, ("mem-heavy", 24), (4, 20_480, 60));
    let reading = NodeLoad {
        seq: 1,
        mono_usec: 5_000_000,
        memory_working_set_bytes: USED,
        ..NodeLoad::default()
    };
    engine.heard(&host("a"), Some(&reading), at(NOW_MS - 1_000));
    keeper(&mut engine);
    let capacity = Capacity {
        cpu_millis: 88_000,
        memory_bytes: ROOM,
        disk_bytes: 0,
        accelerators: 0,
        open_files: None,
    };
    let offer = OpenHost {
        capacity: Some(capacity),
        ..OpenHost::default()
    };
    (engine, tables, BTreeMap::from([(host("a"), offer)]))
}

/// What one pass over `a` showed: the jobs it placed with their bookings, and how often it refused
/// a job as `cpu-curve` and as `memory-curve` there.
struct Pass {
    placed: Vec<(JobId, Booked)>,
    cpu_refused: u64,
    memory_refused: u64,
}

/// One pass of a burst of `count` queued jobs of `class` over host `a`.
fn burst(
    engine: &mut Engine,
    tables: &Tables,
    open: &BTreeMap<HostId, OpenHost>,
    (class, count): (&str, usize),
) -> Pass {
    let queued: Vec<JobRecord> = (0..count)
        .map(|at| queued_of(tables, &format!("{class}-q{at:02}"), class))
        .collect();
    engine.set_room(Room::of(open, &[]));
    engine.heard(&host("a"), None, at(NOW_MS));
    let (decided, _) = engine.walk_jobs(&queued, open, at(NOW_MS));
    let refused = engine.take_refused();
    Pass {
        placed: decided
            .into_iter()
            .map(|(job, _, booked, _)| (job, booked))
            .collect(),
        cpu_refused: refused.count(&host("a"), RefusalKind::CpuCurve),
        memory_refused: refused.count(&host("a"), RefusalKind::MemoryCurve),
    }
}

/// The CPU and the memory `booked` books.
fn shape_of(booked: Booked) -> (u64, u64) {
    match booked {
        Booked::Shape {
            cpu_millis,
            memory_bytes,
            ..
        } => (cpu_millis, memory_bytes),
        Booked::WholeHost => (0, 0),
    }
}

/// Asserts that a burst stops at whichever of the two curves the host fills first, the other
/// keeping room, on the same host, one pass each.
///
/// A burst of 20 jobs of `cpu-heavy` (8000 m and a little memory each) is limited by CPU: the
/// host's CPU table takes 11 of them (88 000 m for their 60 s) and refuses the 12th as `cpu-curve`
/// (96 000 m would pass its 88 000 m); its memory is not what stops it: no job is refused as
/// `memory-curve`, and the host's memory charge with the 11 placed has room for another job of
/// the class at every slot. The jobs behind the refused one, the same size, wait without being
/// offered the host.
///
/// A burst of 20 jobs of `mem-heavy` (a quarter core, and 20 GiB held for the first 30 slots, 60 s,
/// then nothing) is limited by memory: a queued job is tested by its mean charge from age 0, its
/// 20 GiB (20 480 MiB, no margin) at memory slots 0 to 29 and 0 from slot 30, and once placed it is
/// charged its remaining charge from age 0, the most it still holds from each slot on (the same
/// 20 GiB at slots 0 to 29 and 0 from slot 30, the runs being flat), so the host takes as many as
/// its 100 GiB less the 1 GiB it reads in use hold at slot 0 (4: 81 GiB held, and a fifth would
/// make 101 GiB), and refuses the next as `memory-curve`; the host's charge then reads the 1 GiB
/// plus the 4 charges at slot 0 and the 1 GiB alone from slot 30 on. Its CPU is not what stops
/// it: no job is refused as `cpu-curve`, and the CPU table with the 4 placed has room for another
/// job of the class at every slot. Catches a placement that judges a curve host by one of the two
/// curves alone: the CPU burst would pass the cores were the CPU table skipped, and the memory
/// burst the schedulable memory were the memory charge.
#[test]
fn a_burst_stops_at_the_cpu_curve_or_the_memory_curve_whichever_the_host_fills_first() {
    let (mut engine, tables, open) = host_a();
    let cpu = burst(&mut engine, &tables, &open, ("cpu-heavy", 20));
    let fits = usize::try_from(LIMIT / HEAVY_CPU).unwrap();
    assert_eq!(cpu.placed.len(), fits, "the CPU table takes 11");
    assert!(
        cpu.placed
            .iter()
            .all(|(_, booked)| shape_of(*booked).0 == HEAVY_CPU)
    );
    assert_eq!((cpu.cpu_refused, cpu.memory_refused), (1, 0));
    let table = engine.book.tables[&host("a")].clone();
    assert_eq!(table.total_at(0), HEAVY_CPU * 11);
    let (_, heavy_memory) = shape_of(cpu.placed[0].1);
    let charge = &engine.remaining.charges[&host("a")];
    let another = JobCurve::held(heavy_memory, 60_000);
    assert!(charge.fits(&another), "memory has room: {charge:?}");

    let (mut engine, tables, open) = host_a();
    let memory = burst(&mut engine, &tables, &open, ("mem-heavy", 20));
    let (light, _) = shape_of(memory.placed[0].1);
    assert_eq!(light, LIGHT_CPU);
    let charged = 20_480 * MIB;
    let fits = usize::try_from((ROOM - USED) / charged).unwrap();
    assert_eq!(fits, 4, "100 GiB less 1 GiB in use holds four of 20 GiB");
    assert_eq!(memory.placed.len(), fits);
    assert_eq!((memory.cpu_refused, memory.memory_refused), (0, 1));
    let charge = &engine.remaining.charges[&host("a")];
    let read = i64::try_from(USED).unwrap();
    let left = |ms: u64| u64::try_from(faded(read, ms)).unwrap();
    assert_eq!(charge.total_at(0), USED + 4 * charged);
    assert_eq!(charge.total_at(59_999), 4 * charged + left(59_999));
    assert_eq!(charge.total_at(60_000), left(60_000));
    assert_eq!(charge.total_at(62_000), 0);
    let table = engine.book.tables[&host("a")].clone();
    let room = table.peak().total + LIGHT_CPU <= LIMIT;
    assert!(room, "CPU has room at every offset: {}", table.total_at(0));
}

/// The host port the job at the front of the queue declares in the test of a hold at start 0.
const PORT: u16 = 9_000;

/// Asserts a job held at start 0 on a host whose memory the walk judges by its sum is in that sum
/// from 0, and a job behind it is placed when its memory curve fits the sum with it and refused as
/// `memory-curve` when it does not: a job of `mem-heavy` that declares host port 9000, which a job
/// on `a` holds, has no start the walk can tell on `a` (its curves fit there now), so it holds `a`
/// at start 0 with its 20 GiB in `a`'s memory sum from 0. Of four jobs of `mem-heavy` behind it,
/// which all fit `a` with no job held there (the burst of 20 places four), three are placed (the
/// 1 GiB read in use, the held job and three: 81 GiB), and the fourth is refused as
/// `memory-curve` with 81 GiB counted at offset 0, 20 GiB new and the 100 GiB `a` is held to,
/// and as `cpu-curve` none is. Catches a held host whose memory sum leaves the held job out, and
/// a hold at start 0 that closes the host to every job behind it.
#[test]
fn a_job_held_at_start_0_is_in_the_memory_sum_the_jobs_behind_it_are_judged_by() {
    let (mut engine, tables, mut open) = host_a();
    let capacity = open[&host("a")].capacity;
    open.insert(host("a"), forwarding(PORT, capacity));
    port_held(&mut engine, "a", PORT);
    let held = queued_of(&tables, "mem-heavy-model", "mem-heavy").spec;
    let held = declaring(held, PORT);
    let mut queued = vec![queued_spec(&tables, "mem-heavy-held", held)];
    let behind = (0..4).map(|at| format!("mem-heavy-q{at:02}"));
    queued.extend(behind.map(|id| queued_of(&tables, &id, "mem-heavy")));
    engine.set_room(Room::of(&open, &[]));
    engine.heard(&host("a"), None, at(NOW_MS));
    let (decided, waiting) = engine.walk_jobs(&queued, &open, at(NOW_MS));
    let placed: Vec<String> = decided.iter().map(|(job, ..)| job.to_string()).collect();
    assert_eq!(placed, ["mem-heavy-q00", "mem-heavy-q01", "mem-heavy-q02"]);
    let waiting: Vec<String> = waiting.iter().map(|(job, _)| job.to_string()).collect();
    assert_eq!(waiting, ["mem-heavy-held", "mem-heavy-q03"]);
    let refused = engine.take_refused();
    assert_eq!(refused.count(&host("a"), RefusalKind::CpuCurve), 0);
    let latest = refused.latest(&host("a"), RefusalKind::MemoryCurve);
    let found = latest.map(|(job, figures)| {
        let offset = figures.terms.as_ref().map(|terms| terms.offset_ms);
        (
            job.to_string(),
            [figures.counted, figures.new, figures.limit],
            offset,
        )
    });
    let figures = [81 * GIB, 20 * GIB, ROOM];
    assert_eq!(found, Some(("mem-heavy-q03".to_owned(), figures, Some(0))));
}
