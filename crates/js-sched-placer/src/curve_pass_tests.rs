//! The curve mode through whole passes over the job tables on the in-memory fake: what a pass
//! reads of the live jobs, what it commits to the store, and what it tells the server's metrics.
//! The store's clock and the placer's are the test's, both at [`NOW_MS`] when a pass runs.

use std::collections::{BTreeMap, BTreeSet};
use std::time::Duration;

use js_jobs::{
    AllocationId, AllocationRecord, AllocationStep, Booked, Capacity, EndReason, JobId, JobState,
    NewJob,
};
use js_registry::Placer;
use js_types::{ManualClock, Timestamp};

use crate::curves::{CurveHosts, CurveSettings};
use crate::engine::Settings;
use crate::engine::jobs::{JobHosts, JobStarts, OpenHost, PassMetrics};
use crate::engine::rig::{Tables, at, capped_shape, host};
use crate::place::SchedPlacer;
use crate::sizes::Curves;
use crate::sizes::curve_rig::{
    booking, burst_at, busy_until, capture_targets, queued_of, spec_of_class, teach,
};

/// The farm time of the passes, in milliseconds.
const NOW_MS: u64 = 5_000_000;

const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;

/// A sink that ignores whatever a pass tells it.
struct Silent;

impl PassMetrics for Silent {
    fn job_placed(&self, _: Duration) {}
    fn store_write_failed(&self) {}
}

impl JobStarts for Silent {
    fn placed(&self, _: &JobId, _: &js_types::HostId) {}
    fn tainted(&self, _: &js_types::HostId, _: &JobId) {}
}

/// A placer in mode `curves` that books by curve as `curve` says, over the host `a` of 88 cores,
/// and its clock, at [`NOW_MS`].
fn placer_in(curves: Curves, curve: CurveSettings) -> (SchedPlacer, ManualClock) {
    let clock = ManualClock::new(Timestamp::from_millis(NOW_MS));
    let settings = Settings {
        curves,
        ..Settings::default()
    };
    let placer = SchedPlacer::new(settings, clock.clone()).with_curve_settings(curve);
    let shape = capped_shape(88_000, 256 * GIB);
    placer.engine().host_up(&host("a"), &shape, at(NOW_MS));
    (placer, clock)
}

/// Records the job `id` of `class`, which leaves its CPU to its class's history, booked `cpu`
/// millicores and 64 MiB, placed on `a`, and starts it at the store's time now when `started`
/// says so (else it is only starting): its allocation.
fn running(
    tables: &Tables,
    (id, class): (&str, &str),
    (cpu, started): (u64, bool),
) -> AllocationRecord {
    running_named(tables, (id, class), (0, cpu), started)
}

/// [`running`], the job naming `named` millicores of CPU in its needs (0: none, sized by the
/// history) and booked `cpu`.
fn running_named(
    tables: &Tables,
    (id, class): (&str, &str),
    (named, cpu): (u64, u64),
    started: bool,
) -> AllocationRecord {
    let id = JobId::parse(id).unwrap();
    let new = NewJob {
        id: Some(id.clone()),
        spec: spec_of_class(class, named, 64 * MIB),
        priority: 0,
        client: None,
    };
    tables.jobs.insert_queued(new).unwrap();
    let (_, row) = tables
        .jobs
        .place(&id, host("a"), booking(cpu, 64 * MIB))
        .unwrap();
    tables
        .jobs
        .transition(&id, JobState::Placed, JobState::Starting)
        .unwrap();
    if started {
        tables
            .jobs
            .transition(&id, JobState::Starting, JobState::Running)
            .unwrap();
    }
    row
}

/// One pass of `placer` over `tables` with `a` open as `offer` says: the jobs it placed.
fn pass(placer: &SchedPlacer, tables: &Tables, offer: OpenHost, told: &Silent) -> Vec<JobId> {
    pass_with(placer, tables, offer, (told, told))
}

/// [`pass`], telling `sinks`.
fn pass_with(
    placer: &SchedPlacer,
    tables: &Tables,
    offer: OpenHost,
    sinks: (&dyn JobStarts, &dyn PassMetrics),
) -> Vec<JobId> {
    placer.heard(&host("a"), None);
    let open = BTreeMap::from([(host("a"), offer)]);
    let none = BTreeSet::new();
    let hosts = JobHosts {
        open: &open,
        hello: &none,
        tainted: &none,
        whole: None,
    };
    placer.place_jobs_with(&tables.jobs, &hosts, sinks).unwrap()
}

/// A host that holds its bookings to `cpu_millis` of CPU, as the store does for a host that
/// reports load admission, and to the memory and disk of its hello.
fn offering(cpu_millis: u64) -> OpenHost {
    let capacity = Capacity {
        cpu_millis,
        memory_bytes: 256 * GIB,
        disk_bytes: 0,
        accelerators: 0,
        open_files: None,
    };
    OpenHost {
        capacity: Some(capacity),
        ..OpenHost::default()
    }
}

/// The curve settings that name the hosts `named`.
fn naming(named: &[&str]) -> CurveSettings {
    CurveSettings {
        hosts: CurveHosts::new(named.iter().map(|name| host(name)).collect()),
        ..CurveSettings::default()
    }
}

/// Asserts the commit of a placement on a curve host end to end: 32 running jobs of `steady`,
/// each of 3000 m and 110 s old, fill a host whose store offers 96 800 m of CPU to 96 000 m; a
/// job of `steady` whose curve fits every point is placed on it, committed with its 3000 m, and
/// the store's allocation shows 99 000 m booked against the 96 800 m it offers (its CPU not held
/// to the store's figure); the same pass over a host the settings do not name leaves the job
/// queued. Catches a commit still held to the store's CPU, and a lift on a host not named.
#[test]
fn a_pass_commits_a_job_past_the_stores_cpu_on_a_curve_host_and_not_on_another() {
    for (named, placed) in [("a", true), ("z", false)] {
        let tables = Tables::new();
        let (placer, _) = placer_in(Curves::On, naming(&[named]));
        teach(
            placer.engine().sizes(),
            &tables,
            ("steady", 24),
            &busy_until(100, 64, 140),
        );
        tables.set_ms(NOW_MS - 110_000);
        for at in 0..32 {
            let id = format!("old-{at:02}");
            running(&tables, (&id, "steady"), (3_000, true));
        }
        tables.set_ms(NOW_MS);
        queued_of(&tables, "next", "steady");
        let told = Silent;
        let done = pass(&placer, &tables, offering(96_800), &told);
        assert_eq!(
            done,
            if placed {
                vec![JobId::parse("next").unwrap()]
            } else {
                Vec::new()
            },
            "{named}"
        );
        let record = tables
            .jobs
            .get_job(&JobId::parse("next").unwrap())
            .unwrap()
            .unwrap();
        assert_eq!(
            record.state,
            if placed {
                JobState::Placed
            } else {
                JobState::Queued
            }
        );
        if placed {
            let booked = tables
                .jobs
                .get_allocation(&record.id)
                .unwrap()
                .unwrap()
                .booked;
            assert!(
                matches!(
                    booked,
                    Booked::Shape {
                        cpu_millis: 3_000,
                        ..
                    }
                ),
                "{booked:?}"
            );
        }
    }
}

/// A host `a` whose three running jobs of 28 000 m (84 000 m, predicted for 62 s) leave a job of
/// `early` (1000 m flat) room by its flat number only (its burst of 22 000 m from 20 s does not
/// fit the 88 000 m of the host), and that job queued as `next`; with the clock the passes read.
fn crowded() -> (SchedPlacer, Tables, ManualClock) {
    let tables = Tables::new();
    let (placer, clock) = placer_in(Curves::On, naming(&[]));
    let early = burst_at(20, 352, 140);
    teach(placer.engine().sizes(), &tables, ("early", 24), &early);
    for at in 0..3 {
        running_named(
            &tables,
            (&format!("fill-{at}"), "fill"),
            (28_000, 28_000),
            true,
        );
    }
    queued_of(&tables, "next", "early");
    (placer, tables, clock)
}

/// Sets the store's clock and the placer's to `ms`.
fn now_at(tables: &Tables, clock: &ManualClock, ms: u64) {
    tables.set_ms(ms);
    clock.set(Timestamp::from_millis(ms));
}

/// Frees the allocation of the job `id`: its host confirmed the job is gone.
fn free(tables: &Tables, id: &str) {
    let id = JobId::parse(id).unwrap();
    tables.jobs.free(&id, EndReason::Exited).unwrap();
}

/// Records the queued job `id` of the class `small`, which names `cpu` millicores and 64 MiB.
fn queued_named(tables: &Tables, id: &str, cpu: u64) {
    let new = NewJob {
        id: Some(JobId::parse(id).unwrap()),
        spec: spec_of_class("small", cpu, 64 * MIB),
        priority: 0,
        client: None,
    };
    tables.jobs.insert_queued(new).unwrap();
}

/// The state of the job `id` in the store.
fn state_of(tables: &Tables, id: &str) -> JobState {
    let id = JobId::parse(id).unwrap();
    tables.jobs.get_job(&id).unwrap().unwrap().state
}

/// Asserts that a job whose curve does not fit waits for room by its curve, however long: the
/// job of `early` on the crowded host (its flat 1000 m fits, its burst of 22 000 m does not) is
/// placed by no pass at once, 29.999 s, 30 s (the old wait bound), 31 s, ten minutes or an hour
/// after it was first refused, and stays queued; the pass right after one of the running jobs is
/// freed (56 000 m left, 78 000 m at its burst) places it, committed with its flat 1000 m as every
/// stored booking is. Catches a job tested with its flat number after a wait, which would place
/// it at 30 s where its burst does not fit, and a job never placed once room frees.
#[test]
fn a_job_whose_curve_does_not_fit_is_never_placed_by_its_flat_number_and_is_placed_once_room_frees()
{
    let (placer, tables, clock) = crowded();
    let told = Silent;
    for waited in [0, 29_999, 30_000, 31_000, 600_000, 3_600_000] {
        now_at(&tables, &clock, NOW_MS + waited);
        let done = pass(&placer, &tables, offering(96_800), &told);
        assert_eq!(done, Vec::new(), "after {waited} ms");
        assert_eq!(
            state_of(&tables, "next"),
            JobState::Queued,
            "after {waited} ms"
        );
    }
    free(&tables, "fill-0");
    let done = pass(&placer, &tables, offering(96_800), &told);
    assert_eq!(done, vec![JobId::parse("next").unwrap()]);
    let next = JobId::parse("next").unwrap();
    let booked = tables.jobs.get_allocation(&next).unwrap().unwrap().booked;
    assert!(
        matches!(
            booked,
            Booked::Shape {
                cpu_millis: 1_000,
                ..
            }
        ),
        "{booked:?}"
    );
}

/// Asserts that smaller jobs submitted after a job waiting for room by its curve take only the
/// room its held start leaves: on the crowded host, `next` (of `early`, submitted first) waits and
/// holds the host from 42 s, where its burst of 22 000 m at its 20th second comes as the running
/// jobs' 84 000 m (predicted for 62 s from every pass) end. The jobs `small-1` to `small-3`, each
/// naming 1000 m, submitted after it, one before each pass, are each placed at their pass: beside
/// the running jobs now and beside `next` from 42 s they take the host to 88 000 m at most, its
/// cores, with the third. `small-4`, which would take it to 89 000 m from 42 s, waits, and `next`
/// waits at every pass; once two of the running jobs are freed, one pass places `next` and then
/// `small-4`. Catches a walk that lets later small jobs take the room a waiting curve job needs at
/// its start, which would keep the host from ever having room for its burst, and one that keeps
/// them off the held host whatever room the held start leaves.
#[test]
fn smaller_jobs_submitted_after_a_waiting_curve_job_take_only_the_room_its_start_leaves() {
    let (placer, tables, clock) = crowded();
    let told = Silent;
    let small = |at: usize| JobId::parse(&format!("small-{at}")).unwrap();
    let passes = [60_000, 120_000, 3_600_000, 3_660_000];
    for (at, waited) in passes.into_iter().enumerate() {
        now_at(&tables, &clock, NOW_MS + waited);
        queued_named(&tables, small(at + 1).as_str(), 1_000);
        let done = pass(&placer, &tables, offering(96_800), &told);
        let placed: Vec<JobId> = (at < 3).then(|| small(at + 1)).into_iter().collect();
        assert_eq!(done, placed, "after {waited} ms");
        assert_eq!(
            state_of(&tables, "next"),
            JobState::Queued,
            "after {waited} ms"
        );
    }
    free(&tables, "fill-0");
    free(&tables, "fill-1");
    let done = pass(&placer, &tables, offering(96_800), &told);
    assert_eq!(done, vec![JobId::parse("next").unwrap(), small(4)]);
}

/// Asserts what a pass reads of the live jobs: a job of `early` that started 30 s ago (past its
/// burst) is charged a quarter core to the end of its class's runs and one that is allocated and
/// not started is charged as at age 0 (its burst of 22 000 m from its 20th second), so the host's
/// largest total is 22 250 m; and once that job has started and 30 s have passed, a pass reads its start
/// and both are past their burst (500 m). Catches live jobs all aged 0, all aged by the start of
/// another, and a start never read.
#[test]
fn a_pass_charges_each_live_job_at_the_age_its_record_shows() {
    let tables = Tables::new();
    let (placer, clock) = placer_in(Curves::On, CurveSettings::default());
    teach(
        placer.engine().sizes(),
        &tables,
        ("early", 24),
        &burst_at(20, 352, 140),
    );
    tables.set_ms(NOW_MS - 30_000);
    running(&tables, ("past", "early"), (1_000, true));
    tables.set_ms(NOW_MS);
    running(&tables, ("fresh", "early"), (1_000, false));
    let told = Silent;
    assert!(pass(&placer, &tables, offering(96_800), &told).is_empty());
    let peaks = placer.curve_view().unwrap().host_peaks;
    assert_eq!(peaks, BTreeMap::from([(host("a"), 22_250)]));

    let fresh = JobId::parse("fresh").unwrap();
    tables
        .jobs
        .transition(&fresh, JobState::Starting, JobState::Running)
        .unwrap();
    tables.set_ms(NOW_MS + 30_000);
    clock.set(Timestamp::from_millis(NOW_MS + 30_000));
    pass(&placer, &tables, offering(96_800), &told);
    let peaks = placer.curve_view().unwrap().host_peaks;
    assert_eq!(
        peaks,
        BTreeMap::from([(host("a"), 500)]),
        "both past their burst"
    );
}

/// Asserts that a running job is charged by its class's curve only when it left its CPU to the
/// history, as it was booked: a job of `early` that named its 1000 m (and was booked flat) is
/// charged 1000 m for 62 s, so the host's largest total is 1000 m; the same job leaving its
/// CPU at 0 is charged its class's burst at age 0 (22 000 m).
/// Catches a running job that named its CPU charged by its class's curve, which would let the
/// host take jobs onto the cores the named job uses.
#[test]
fn a_running_job_that_named_its_cpu_is_charged_its_flat_number_for_62_seconds() {
    for (named, peak) in [(1_000, 1_000), (0, 22_000)] {
        let tables = Tables::new();
        let (placer, _) = placer_in(Curves::On, CurveSettings::default());
        teach(
            placer.engine().sizes(),
            &tables,
            ("early", 24),
            &burst_at(20, 352, 140),
        );
        tables.set_ms(NOW_MS);
        running_named(&tables, ("held", "early"), (named, 1_000), true);
        assert!(pass(&placer, &tables, offering(96_800), &Silent).is_empty());
        let peaks = placer.curve_view().unwrap().host_peaks;
        assert_eq!(peaks, BTreeMap::from([(host("a"), peak)]), "named {named}");
    }
}

/// Asserts how the engine follows the live allocations of the job table under the curve mode: a
/// share is taken up and read until its start is known (the started job once, the one only
/// starting at every pass); a whole-host booking and a freed allocation are no live job; a job
/// placed again (a new allocation) is taken up again and read again; and one the table no longer
/// holds live is dropped. Catches a start read at every pass, a whole host or a freed
/// allocation charged as a share, and a stale allocation kept.
#[test]
fn the_live_jobs_follow_the_live_allocations_and_are_read_until_they_start() {
    let tables = Tables::new();
    let (placer, _) = placer_in(Curves::On, CurveSettings::default());
    tables.set_ms(NOW_MS - 30_000);
    let started = running(&tables, ("started", "early"), (1_000, true));
    let starting = running(&tables, ("starting", "early"), (1_000, false));
    let mut whole = running(&tables, ("whole", "early"), (1_000, false));
    whole.booked = Booked::WholeHost;
    let mut freed = running(&tables, ("freed", "early"), (1_000, false));
    freed.step = AllocationStep::Freed;
    let live = [started.clone(), starting.clone(), whole, freed];
    let ids = |names: &[&str]| -> Vec<JobId> {
        names
            .iter()
            .map(|name| JobId::parse(name).unwrap())
            .collect()
    };
    let unread = placer.engine().sync_live_curves(&live);
    assert_eq!(unread, ids(&["started", "starting"]));
    placer.read_live_curves(&tables.jobs, &live);
    assert_eq!(placer.engine().sync_live_curves(&live), ids(&["starting"]));
    let held: Vec<(JobId, Option<u64>)> = {
        let engine = placer.engine();
        let held = engine.book.live.iter();
        held.map(|(job, held)| (job.clone(), held.started_ms))
            .collect()
    };
    let started_at = tables
        .jobs
        .get_job(&started.job)
        .unwrap()
        .unwrap()
        .started_at;
    let started_ms = started_at.map(|at| at.as_duration().as_millis());
    assert!(started_ms.is_some_and(|ms| ms >= u128::from(NOW_MS - 30_000)));
    assert_eq!(
        held,
        [
            (
                JobId::parse("started").unwrap(),
                started_ms.map(|ms| u64::try_from(ms).unwrap())
            ),
            (JobId::parse("starting").unwrap(), None)
        ]
    );

    let mut again = started;
    again.allocation_id = AllocationId::from_bits([9; 16]);
    let live = [again, starting];
    assert_eq!(
        placer.engine().sync_live_curves(&live),
        ids(&["started", "starting"])
    );
    assert_eq!(placer.engine().sync_live_curves(&[]), Vec::new());
    assert!(placer.engine().book.live.is_empty());
}

/// Asserts that nothing is read or kept of the live jobs under `off`: the pass reads no job
/// record (the store sees no read) and the engine keeps no live job. Catches a store read added
/// to the mode that learns nothing.
#[test]
fn off_reads_no_live_job() {
    let tables = Tables::new();
    let (placer, _) = placer_in(Curves::Off, CurveSettings::default());
    let row = running(&tables, ("started", "early"), (1_000, true));
    let _ = tables.store.take_reads();
    placer.read_live_curves(&tables.jobs, &[row]);
    assert_eq!(tables.store.take_reads(), Vec::new());
    assert!(placer.engine().book.live.is_empty());
    assert_eq!(placer.memory_shadow_view(), None);
}

/// Asserts what `shadow` keeps of a live job, for the memory shadow to project: its record is
/// read once, and the engine holds its flat CPU and memory, its class for its CPU (it left its
/// CPU at 0) and no key for its memory (it named 64 MiB, so it is projected at that), and its
/// start. Catches a shadow that projects no live job, one that keeps a job's memory as anything
/// but what its allocation booked, and one that projects a named memory by its class.
#[test]
fn shadow_keeps_each_live_jobs_memory_key_and_start() {
    let tables = Tables::new();
    let (placer, _) = placer_in(Curves::Shadow, CurveSettings::default());
    let row = running(&tables, ("started", "early"), (1_000, true));
    let _ = tables.store.take_reads();
    placer.read_live_curves(&tables.jobs, &[row]);
    assert_eq!(tables.store.take_reads().len(), 1);
    let engine = placer.engine();
    let held = &engine.book.live[&JobId::parse("started").unwrap()];
    assert_eq!((held.flat_millis, held.memory_bytes), (1_000, 64 * MIB));
    assert!(held.memory_key.is_none() & held.cpu_keys.is_some());
    assert!(held.started_ms.is_some());
    drop(engine);
    assert!(placer.memory_shadow_view().is_some());
}

/// Asserts the decide-in-shadow line through whole passes over the job tables: a host `a` whose
/// three running jobs of 28 000 m (84 000 m, read from the store) leave a job of `early` room by
/// its flat 1000 m but not by its burst of 22 000 m at 20 s; under `off` and `shadow` the pass
/// commits the job on `a` alike, and only `shadow` logs that its curve would place it on no host,
/// naming `a` as its flat host and the offset 20 000 ms. Catches a shadow pass that places or commits otherwise
/// than `off`, and one whose tables miss the live jobs the store holds.
#[test]
fn a_shadow_pass_commits_as_off_does_and_logs_a_job_its_curve_fits_on_no_host() {
    let mut passes = Vec::new();
    for curves in [Curves::Off, Curves::Shadow] {
        let tables = Tables::new();
        let (placer, _) = placer_in(curves, CurveSettings::default());
        let early = burst_at(20, 352, 140);
        teach(placer.engine().sizes(), &tables, ("early", 24), &early);
        for at in 0..3 {
            running_named(
                &tables,
                (&format!("fill-{at}"), "fill"),
                (28_000, 28_000),
                true,
            );
        }
        queued_of(&tables, "next", "early");
        let (lines, _guard) = capture_targets();
        let done = pass(&placer, &tables, offering(96_800), &Silent);
        let said = lines.taken().into_iter();
        let said: Vec<String> = said
            .filter(|line| line.contains("would place it differently"))
            .collect();
        passes.push((done, said));
    }
    let next = vec![JobId::parse("next").unwrap()];
    assert_eq!(passes[0], (next.clone(), Vec::new()));
    assert_eq!(
        passes[1],
        (
            next,
            vec![
                " INFO js_sched_placer::sizes::profile: a job's curve booking would place it differently job=next class=early flat_host=a offset_ms=20000".to_owned()
            ]
        )
    );
}

/// Asserts what a job whose record cannot be read is charged: a read of the store that fails is
/// logged at warn with the job and the job is charged its flat number for its life (the class
/// and the start stay unknown); a job the store does not hold is charged the same without a line.
/// Catches a failed read that stops the pass or leaves the job uncharged.
#[test]
fn a_live_job_that_cannot_be_read_is_charged_its_flat_number() {
    let tables = Tables::new();
    let other = Tables::new();
    let (placer, _) = placer_in(Curves::On, CurveSettings::default());
    teach(
        placer.engine().sizes(),
        &tables,
        ("early", 24),
        &burst_at(20, 352, 140),
    );
    let unread = running(&tables, ("bad", "early"), (1_000, true));
    let elsewhere = running(&other, ("elsewhere", "early"), (2_000, true));
    let (lines, _guard) = capture_targets();
    tables.store.fail_read_after(0);
    placer.read_live_curves(&tables.jobs, &[unread, elsewhere]);
    let lines = lines.taken();
    assert_eq!(lines.len(), 1, "{lines:?}");
    assert!(
        lines[0].contains(" WARN js_sched_placer::engine::curve_room: a live job was not read; it is charged its flat number job=bad"),
        "{}",
        lines[0]
    );
    let mut engine = placer.engine();
    let table = engine.table_of(&host("a"), at(NOW_MS));
    assert_eq!(
        [0, 61_999, 62_000].map(|at_ms| table.total_at(at_ms)),
        [3_000, 3_000, 3_000]
    );
    assert!(
        engine
            .book
            .live
            .values()
            .all(|held| held.cpu_keys.is_none() & held.started_ms.is_none())
    );
}

/// Asserts that a pass commits the prediction with the allocation: under `on`, a job of a class
/// that passes its checks placed on a curve host that holds a live job is stored with a
/// prediction made at the pass's time, in mode `on`, with the class's curve as its CPU basis,
/// booked by curve, and the host's CPU table; under `off` the stored allocation has none.
/// Catches a prediction dropped between the walk and the commit, and one made under `off`.
#[test]
fn a_pass_commits_the_prediction_with_the_allocation() {
    for curves in [Curves::Off, Curves::On] {
        let tables = Tables::new();
        let (placer, _) = placer_in(curves, naming(&["a"]));
        teach(
            placer.engine().sizes(),
            &tables,
            ("steady", 24),
            &busy_until(100, 64, 140),
        );
        tables.set_ms(NOW_MS - 110_000);
        running(&tables, ("old", "steady"), (3_000, true));
        tables.set_ms(NOW_MS);
        queued_of(&tables, "next", "steady");
        let done = pass(&placer, &tables, offering(96_800), &Silent);
        assert_eq!(done, vec![JobId::parse("next").unwrap()]);
        let row = tables
            .jobs
            .get_allocation(&JobId::parse("next").unwrap())
            .unwrap()
            .unwrap();
        let Some(prediction) = row.prediction else {
            assert_eq!(curves, Curves::Off);
            continue;
        };
        assert_eq!(curves, Curves::On);
        assert_eq!(prediction.at_ms, NOW_MS);
        assert_eq!(prediction.mode, js_types::CurveMode::On);
        assert!(matches!(prediction.cpu.basis, js_types::CpuBasis::Curve(_)));
        assert!(prediction.cpu.booked_by_curve);
        assert!(prediction.host_cpu.is_some());
    }
}

#[path = "curve_ended_pass_tests.rs"]
mod ended;
#[path = "curve_peak_pass_tests.rs"]
mod peak;
