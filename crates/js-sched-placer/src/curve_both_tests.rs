//! Both curves bind under `--placement-curves on`: a job is placed on a curve host only when its
//! CPU curve fits the host's CPU sum at every point and its memory curve fits the host's memory
//! sum at every point. Each pass is one walk over host `a`, 88 cores and 256 GiB held to
//! [`ROOM`] of memory, read once 1 s before the walk (a fresh memory reading, and no CPU window
//! yet, so the CPU is judged by the jobs' curves alone).
//!
//! Two classes are taught 24 runs of 60 s that each record both series, flat:
//! - `cpu-heavy` uses 8 cores and holds 1 GiB;
//! - `mem-heavy` uses a quarter core and holds 20 GiB.

use std::collections::BTreeMap;

use js_jobs::{Booked, Capacity, JobId, JobRecord};
use js_sched::RefusalKind;
use js_sizing::{JobCurve, faded};
use js_types::HostId;
use js_types::sched::usage::NodeLoad;

use super::tests::NOW_MS;
use crate::curves::CurveSettings;
use crate::engine::jobs::OpenHost;
use crate::engine::rig::{Tables, at, capped_shape, host};
use crate::engine::{Engine, Settings};
use crate::room::Room;
use crate::sizes::Curves;
use crate::sizes::curve_rig::{queued_of, teach_both};

const GIB: u64 = 1 << 30;
const MIB: u64 = 1 << 20;

/// The memory the room holds host `a` to: its schedulable memory.
const ROOM: u64 = 100 * GIB;

/// What host `a` reads in use before the walk: 1 GiB, which no job accounts for.
const USED: u64 = GIB;

/// The CPU host `a` may be summed to: its 88 cores.
const LIMIT: u64 = 88_000;

/// The CPU a job of `cpu-heavy` books at every slot, and of `mem-heavy`.
const HEAVY_CPU: u64 = 8_000;
const LIGHT_CPU: u64 = 250;

/// Host `a` under `--placement-curves on`, taught both classes and read once: the engine, its
/// job tables and the host as the walk offers it.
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
