//! What the recorder keeps of a curve host's CPU sum and what its newest window later shows
//! ([`super::super::super::recorder`]): hosts of 88 cores walked at [`NOW_MS`] under
//! `--placement-curves on`, read over 5 s windows the tests feed, one second a window of the
//! scheduler's. A host's CPU prediction is made only when the walk finds its newest window usable,
//! and a window met after it is the reading the prediction is compared with, as the memory's is
//! ([`super::super::super::recorder`]).

use js_types::sched::usage::NodeLoad;

use super::super::HostTable;
use super::{CurveSettings, Curves, NOW_MS, engine_in, live, mode, reading, teach_bursts, walk};
use crate::curves::{Errors, HostErrors, RecordDefinition, RecordResource};
use crate::engine::Engine;
use crate::engine::rig::{Tables, at, host};
use crate::sizes::curve_rig::{GRANULARITY, queued_of, run_booking, series_run};

/// The cores `a` is read busy over its window at [`NOW_MS`], in millicores.
const READ: u64 = 30_000;

/// The host's sum now: the reading, and what the job started 1 s before the window closed adds to
/// it that the window did not see (its quarter core, 250 m, less the fifth of it the window held,
/// 50 m).
const NOW_SUM: u64 = READ + 200;

/// The host's sum 60 s ahead: the host term faded to 20 thousandths (the reading 30 000 m less the
/// 50 m of the job the window saw, 29 950 m, is 599 m) and the job's term at the age of 61 s,
/// which its class holds at the quarter core (250 m) the rest of its 140 s.
const AT_60: u64 = 849;

/// The host's pressure counter (the `some` total of `/proc/pressure/cpu`, counting from boot) at the
/// readings of [`walked_pressed`]: what it held at boot.
const SINCE_BOOT_USEC: u64 = 7_000_000_000;

/// An engine over host `a` with a job of `early` a second old (a quarter core, bursting to 22 000
/// m from its 20th second for 4 s), whose newest window (the 5 s closing at [`NOW_MS`]) shows
/// [`READ`] millicores busy if `read`, and that has walked at [`NOW_MS`].
fn walked(read: bool) -> Engine {
    walked_with(read, 0)
}

/// [`walked`], read with the host's pressure counter at [`SINCE_BOOT_USEC`] at both readings: no
/// task waited over the newest window, so the sum is the same.
fn walked_pressed() -> Engine {
    walked_with(true, SINCE_BOOT_USEC)
}

/// [`walked`], its readings carrying the pressure counter `pressure` (0: not measured).
fn walked_with(read: bool, pressure: u64) -> Engine {
    let tables = Tables::new();
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    teach_bursts(&mut engine, &tables);
    let early = queued_of(&tables, "model", "early");
    live(
        &mut engine,
        "a",
        ("running", 1_000),
        (Some(&early), Some(1_000)),
    );
    if read {
        let pressed = |seq, used| NodeLoad {
            cpu_pressure_some_total_usec: pressure,
            ..reading(seq, used)
        };
        engine.heard(&host("a"), Some(&pressed(1, 0)), at(NOW_MS - 5_000));
        engine.heard(&host("a"), Some(&pressed(2, READ)), at(NOW_MS));
    }
    walk(&mut engine, &[], (&["a"], NOW_MS));
    engine
}

/// The table of host `a` as the walk at [`NOW_MS`] builds it from what the engine holds now.
fn table_of(engine: &mut Engine) -> HostTable {
    let bounds = crate::sizes::bounds_of(engine.capacities());
    engine.sizes().set_bounds(bounds);
    engine.book.curves.clear();
    engine.table_of(&host("a"), at(NOW_MS))
}

/// What the records of host `a` hold for CPU at the offset numbered `offset`, as `(ended0,
/// survivor)`.
fn cpu_of(engine: &Engine, offset: usize) -> (Errors, Errors) {
    let view = engine.curve_view().unwrap();
    let errors: HostErrors = view
        .predictions
        .get(&host("a"))
        .cloned()
        .unwrap_or_default();
    let of = |definition| errors.of(RecordResource::Cpu, offset, definition);
    (of(RecordDefinition::Ended0), of(RecordDefinition::Survivor))
}

/// Feeds host `a` the readings numbered `from` to `to`, the one numbered `n` heard `n - 2` windows
/// of 5 s after [`NOW_MS`], each showing `busy` millicores busy over its window: the first of them
/// has the cumulative figure `used + busy`.
fn feed(engine: &mut Engine, (from, to): (u64, u64), (used, busy): (u64, u64)) {
    for seq in from..=to {
        let total = used + (seq - from + 1) * busy;
        let at_ms = NOW_MS + (seq - 2) * 5_000;
        engine.heard(&host("a"), Some(&reading(seq, total)), at(at_ms));
    }
}

/// Asserts the figure handed to `/metrics` and the predictions are the corrected sum at its
/// start: a host read 30 000 m busy by its newest window, with a job of `early` a second old (a
/// quarter core, of which the window held the fifth it ran), has its sum now at 30 200 m (the
/// reading and the 200 m of the job the reading did not see), which is also its largest total (at
/// 20 s the job's burst of 22 000 m meets a correction faded to 15%, which is less), at offset 0;
/// the figure handed is the table's, and the host's peak is its largest total. The prediction kept
/// for now is the 30 200 m by both definitions: a window of 50 000 m that closes 5 s after the walk meets it
/// (recorded: 19 800 m above, one pair), and the window 60 s after the walk, which the windows
/// of 20 000 m each lead up to, meets the prediction for 60 s ahead: [`AT_60`] (849 m, pinned by
/// hand: the faded host term and the job's quarter core) against the 20 000 m, 19 151 m above. Catches a sum now that is the flat bookings, a prediction not made from
/// the table of the walk, and a window read for the wrong moment.
#[test]
fn a_curve_hosts_cpu_prediction_is_its_table_and_the_newest_window_meets_it() {
    let mut engine = walked(true);
    let view = engine.curve_view().unwrap();
    let sum = view.host_sums[&host("a")];
    assert_eq!(sum.now, NOW_SUM);
    assert_eq!((sum.max, sum.max_offset_ms), (NOW_SUM, 0));
    let table = table_of(&mut engine);
    assert_eq!(sum, table.view());
    assert_eq!(view.host_peaks[&host("a")], sum.max);
    assert_eq!(table.total_at(0), NOW_SUM);
    assert_eq!(table.total_at(60_000), AT_60);
    feed(&mut engine, (3, 3), (READ, 50_000));
    let mut now = Errors::default();
    now.add(50_000, NOW_SUM);
    assert_eq!(cpu_of(&engine, 0), (now, now));
    assert_eq!((now.pairs, now.signed), (1, 19_800));
    feed(&mut engine, (4, 14), (READ + 50_000, 20_000));
    let mut ahead = Errors::default();
    ahead.add(20_000, AT_60);
    assert_eq!(cpu_of(&engine, 1), (ahead, ahead));
    assert_eq!(ahead.signed, 19_151);
    assert_eq!(cpu_of(&engine, 2), (Errors::default(), Errors::default()));
}

/// Asserts the window that meets a CPU prediction is read as the host's table charges it: its busy
/// cores, and of what its tasks waited for a CPU only what is beyond the cores that stood idle. The
/// prediction for now is [`NOW_SUM`] (30 200 m, no task having waited over the walk's window). A
/// window 5 s later of 50 000 m busy on the 88 cores, some task waiting 900 thousandths of it
/// (45 000 m waiting, 38 000 m idle), meets it as 57 000 m: one pair, 26 800 m above, 26 800 m
/// apart. A window of 87 000 m busy with some task waiting 950 thousandths of it (82 650 m, 1000 m
/// idle) meets it as 168 650 m: one pair, 138 450 m above. Catches a recorder that compares the
/// prediction with the window's whole demand (95 000 m and 169 650 m), so its error disagrees with
/// what the sum charges, and one that drops the waiting beyond the idle cores.
#[test]
fn a_cpu_prediction_is_met_by_the_busy_cores_and_the_waiting_beyond_the_idle_ones() {
    for ((busy, waited_usec), read, above) in [
        ((50_000, 4_500_000), 57_000, 26_800_i128),
        ((87_000, 4_750_000), 168_650, 138_450),
    ] {
        let mut engine = walked_pressed();
        assert_eq!(
            engine.curve_view().unwrap().host_sums[&host("a")].now,
            NOW_SUM
        );
        let load = NodeLoad {
            cpu_pressure_some_total_usec: SINCE_BOOT_USEC + waited_usec,
            ..reading(3, READ + busy)
        };
        engine.heard(&host("a"), Some(&load), at(NOW_MS + 5_000));
        let mut met = Errors::default();
        met.add(read, NOW_SUM);
        assert_eq!(cpu_of(&engine, 0), (met, met), "{busy} m busy");
        assert_eq!(
            (met.pairs, met.signed, met.absolute),
            (1, above, above.unsigned_abs())
        );
    }
}

/// Asserts a host whose newest window is not read keeps no CPU prediction: a walk over a host
/// with no window (the walk only hears it, with no reading) keeps none, so a window heard after
/// meets nothing and the host's records of CPU are 0 at every offset. Catches a prediction made
/// for a host whose reading is not usable.
#[test]
fn a_host_with_no_newest_window_keeps_no_cpu_prediction() {
    let mut engine = walked(false);
    engine.heard(&host("a"), Some(&reading(1, 0)), at(NOW_MS + 1_000));
    engine.heard(&host("a"), Some(&reading(2, 40_000)), at(NOW_MS + 6_000));
    for offset in 0..4 {
        assert_eq!(
            cpu_of(&engine, offset),
            (Errors::default(), Errors::default())
        );
    }
}

/// Asserts a walk that does not offer the host (cordoned, draining or held) drops the CPU
/// predictions it kept: the host of [`walked`] has its prediction for now (30 200 m) waiting, and a
/// walk 1 s later over no host drops it, so the window of 50 000 m heard 5 s after the first walk
/// meets nothing; where the host stays open that window is met, one pair 19 800 m above. Catches
/// a window compared with a prediction of a host whose jobs the walks no longer see.
#[test]
fn a_walk_that_does_not_offer_the_host_drops_its_cpu_predictions() {
    let mut kept = walked(true);
    walk(&mut kept, &[], (&["a"], NOW_MS + 1_000));
    feed(&mut kept, (3, 3), (READ, 50_000));
    assert_eq!(cpu_of(&kept, 0).0.pairs, 1);
    let mut dropped = walked(true);
    walk(&mut dropped, &[], (&[], NOW_MS + 1_000));
    feed(&mut dropped, (3, 3), (READ, 50_000));
    for offset in 0..4 {
        assert_eq!(
            cpu_of(&dropped, offset),
            (Errors::default(), Errors::default())
        );
    }
}

/// Asserts a walk keeps a CPU prediction at an offset only once the last it kept there is its
/// spacing old: a second walk 10 s after the first, over a host whose window is read, keeps none
/// (the spacing is 15 s at every offset but the farthest two), so the prediction for 60 s ahead of
/// it, whose moment 70 s a window then meets, is not there: the offset has the one pair of the
/// first walk's prediction, and so has the offset for now. Catches a walk that keeps a prediction
/// however soon after the last.
#[test]
fn a_second_cpu_walk_within_the_spacing_keeps_no_prediction() {
    let mut engine = walked(true);
    feed(&mut engine, (3, 3), (READ, 50_000));
    walk(&mut engine, &[], (&["a"], NOW_MS + 10_000));
    feed(&mut engine, (4, 16), (READ + 50_000, 20_000));
    assert_eq!(cpu_of(&engine, 0).0.pairs, 1);
    assert_eq!(cpu_of(&engine, 1).0.pairs, 1);
    assert_eq!(cpu_of(&engine, 1).1.pairs, 1);
}

/// Teaches `class` a run `id` of `points` sixteenths of a core, [`GRANULARITY`] seconds a point,
/// ending at `end_ms` on the clock of the history (the run is made in a store of its own, so that
/// its end is exactly `end_ms`).
fn teach_run(engine: &mut Engine, (id, class): (&str, &str), points: &[u16], end_ms: u64) {
    let secs = u64::try_from(points.len() * GRANULARITY).unwrap();
    let own = Tables::new();
    own.set_ms(end_ms - secs * 1_000);
    let granularity = u32::try_from(GRANULARITY).unwrap();
    let job = series_run(&own, (id, class), (points, granularity));
    assert!(engine.sizes().observe(&job, run_booking()), "{id}");
}

/// Asserts the two definitions differ for CPU where a class's runs end at different points:
/// `mixed` was run 12 times for 60 s at a core and 12 times for 120 s at two cores, all ending
/// within a step of the weight's decay (so they weigh the same). A job of it 10 s old, whose window
/// read 1500 m (what the mean of the two kinds of run holds at that age, so the host term is 0), is
/// predicted by `ended0` at 1500 m now and 1000 m 60 s ahead (the age of 70 s, which only the long
/// runs reached: 12 of 24 at 2000 m) and by `survivor` at 1500 m now and 2000 m 60 s ahead (the
/// mean of the runs that reached it). Windows of 1500 m now and 1800 m at 60 s give the pairs: at
/// 60 s `ended0` reads 800 m above and `survivor` 200 m below. Catches a survivor definition
/// that is the other's for CPU, and a run that ended counted by its last point.
#[test]
fn the_cpu_definitions_differ_where_the_runs_of_a_class_end_at_different_times() {
    let tables = Tables::new();
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    for n in 0..12u64 {
        let end = NOW_MS - 1_000 - n * 1_000;
        teach_run(
            &mut engine,
            (&format!("short-{n}"), "mixed"),
            &[16; 30],
            end,
        );
        teach_run(
            &mut engine,
            (&format!("long-{n}"), "mixed"),
            &[32; 60],
            end - 500,
        );
    }
    let class = queued_of(&tables, "model", "mixed");
    live(
        &mut engine,
        "a",
        ("running", 1_000),
        (Some(&class), Some(10_000)),
    );
    engine.heard(&host("a"), Some(&reading(1, 0)), at(NOW_MS - 5_000));
    engine.heard(&host("a"), Some(&reading(2, 1_500)), at(NOW_MS));
    walk(&mut engine, &[], (&["a"], NOW_MS));
    assert_eq!(
        engine.curve_view().unwrap().host_sums[&host("a")].now,
        1_500
    );
    feed(&mut engine, (3, 3), (1_500, 1_500));
    feed(&mut engine, (4, 14), (3_000, 1_800));
    let figures = |offset| {
        let (ended0, survivor) = cpu_of(&engine, offset);
        (ended0.signed, survivor.signed, ended0.pairs, survivor.pairs)
    };
    assert_eq!(figures(0), (0, 0, 1, 1));
    assert_eq!(figures(1), (800, -200, 1, 1));
}
