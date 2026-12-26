//! Jobs of a class whose runs burst briefly, placed together on hosts of 88 cores with no reading:
//! the class's CPU curve holds each burst where its runs recorded it, the host's sum adds the jobs'
//! curves at their own ages, and so the jobs placed together on a host stop where their summed
//! burst would pass its cores; the rest go to another host or wait. The class's runs are those of
//! [`teach_brief_burst`]: a run of 4 s points makes the class's period 4 s, and the runs of 2 s
//! points burst in one 2 s point of each 4 s point from 20 s to 28 s. Walked at [`NOW_MS`], each
//! host heard with no reading.

use std::collections::BTreeMap;

use js_jobs::{JobId, JobRecord};
use js_sched::RefusalKind;
use js_types::HostId;

use super::tests::{LIMIT, NOW_MS, engine_in, live, mode, refusal, walk};
use crate::curves::CurveSettings;
use crate::engine::Engine;
use crate::engine::rig::{Tables, host};
use crate::sizes::Curves;
use crate::sizes::curve_rig::{queued_of, teach_brief_burst};

/// The burst of a job of the class, in millicores: 40 cores.
const BURST_MILLIS: u64 = 40_000;

/// What a job of the class uses outside its burst, in millicores: a quarter core.
const IDLE_MILLIS: u64 = 250;

/// An engine under `--placement-curves on` over the hosts `names`, with the class `compile` taught
/// the runs of [`teach_brief_burst`], and `jobs` queued jobs of it, `compile-job-<n>`.
fn compiles(names: &[&str], jobs: usize) -> (Engine, Vec<JobRecord>) {
    let tables = Tables::new();
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), names);
    teach_brief_burst(engine.sizes(), &tables, "compile");
    let queued = (0..jobs).map(|n| queued_of(&tables, &format!("compile-job-{n}"), "compile"));
    (engine, queued.collect())
}

/// The jobs a walk placed on `on`, by name.
fn on_host(placed: &BTreeMap<JobId, HostId>, on: &str) -> Vec<String> {
    let on = host(on);
    let placed = placed.iter().filter(|(_, at)| **at == on);
    placed.map(|(job, _)| job.to_string()).collect()
}

/// The names of the jobs a walk left waiting.
fn names(waiting: &[(JobId, bool)]) -> Vec<String> {
    waiting.iter().map(|(job, _)| job.to_string()).collect()
}

/// Asserts that jobs of the class placed in one walk on one host stop where their summed burst
/// passes the host's cores: three queued jobs, each predicted at 40 000 m from 20 s to 28 s and
/// 250 m around it. The first two are placed (80 000 m from 20 s to 28 s, within the 88 000 m), the
/// third waits, refused as `cpu-curve` with 80 000 m counted at its first point over, its own
/// 40 000 m and the limit, and the host's sum then holds the two bursts at 20 s and the two idle
/// figures before and after. Catches a class curve that averages each run's burst with the idle
/// second beside it to about 20 000 m a job, which takes all three together.
#[test]
fn jobs_placed_in_one_walk_on_one_host_stop_where_their_summed_burst_passes_the_cores() {
    let (mut engine, queued) = compiles(&["a"], 3);
    let (placed, waiting) = walk(&mut engine, &queued, (&["a"], NOW_MS));
    assert_eq!(on_host(&placed, "a"), ["compile-job-0", "compile-job-1"]);
    assert_eq!(names(&waiting), ["compile-job-2"]);
    let refused = refusal(&mut engine, "a", RefusalKind::CpuCurve);
    let counted = 2 * BURST_MILLIS;
    let want = ("compile-job-2".to_owned(), counted, BURST_MILLIS, LIMIT);
    assert_eq!(refused, Some(want));
    let table = &engine.book.tables[&host("a")];
    let offsets = [0, 19_999, 20_000, 27_999, 28_000];
    let found: Vec<u64> = offsets.iter().map(|at| table.total_at(*at)).collect();
    let idle = 2 * IDLE_MILLIS;
    assert_eq!(found, [idle, idle, counted, counted, idle]);
}

/// Asserts that jobs of the class placed in one walk over two hosts are spread by their bursts and
/// the one whose burst fits neither host waits: five queued jobs over `a` and `b`. Each host takes
/// two (80 000 m at 20 s on each), and the fifth is refused as `cpu-curve` on both, each with
/// 80 000 m counted and its 40 000 m. Catches a class curve that averages the bursts away, under
/// which one walk places all five, three on one host, whose bursts then ask 120 000 m of its
/// 88 000 m at once.
#[test]
fn jobs_placed_in_one_walk_over_two_hosts_are_spread_by_their_bursts_and_the_rest_wait() {
    let (mut engine, queued) = compiles(&["a", "b"], 5);
    let (placed, waiting) = walk(&mut engine, &queued, (&["a", "b"], NOW_MS));
    assert_eq!(on_host(&placed, "a").len(), 2, "{placed:?}");
    assert_eq!(on_host(&placed, "b").len(), 2, "{placed:?}");
    assert_eq!(names(&waiting), ["compile-job-4"]);
    let refused = engine.take_refused();
    for on in ["a", "b"] {
        let (job, figures) = refused.latest(&host(on), RefusalKind::CpuCurve).expect(on);
        let found = (job.to_string(), figures.counted, figures.new, figures.limit);
        let want = (
            "compile-job-4".to_owned(),
            2 * BURST_MILLIS,
            BURST_MILLIS,
            LIMIT,
        );
        assert_eq!(found, want, "{on}");
    }
}

/// Asserts that the jobs a host already holds are summed at their own ages: two live jobs of the
/// class on `a`. Placed by an earlier walk and not started (their agent is starting after a
/// restart), each is a term at age 0, its burst at 20 s as a new job's is: 80 000 m there, so a
/// queued job is refused as `cpu-curve` with 80 000 m counted and none is placed. Started 10 s
/// before the walk, their bursts are 10 s to 18 s ahead and a new job's at 20 s to 28 s: two of
/// three queued jobs are placed (80 000 m of bursts and 500 m of the two older jobs' idle), and the
/// third is refused with 80 500 m counted. Catches a live job charged a curve that averages its
/// burst away, under which a host holding two compiles starting together takes another whose
/// burst lands with theirs, and a sum that does not move a job's burst by its age.
#[test]
fn the_jobs_a_host_holds_are_summed_at_their_ages_with_the_bursts_of_the_jobs_placed_now() {
    for (age_ms, queued, placed, counted) in [
        (None, 1, Vec::<&str>::new(), 2 * BURST_MILLIS),
        (
            Some(10_000),
            3,
            vec!["compile-job-0", "compile-job-1"],
            2 * BURST_MILLIS + 2 * IDLE_MILLIS,
        ),
    ] {
        let tables = Tables::new();
        let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
        teach_brief_burst(engine.sizes(), &tables, "compile");
        for n in 0..2 {
            let name = format!("held-{n}");
            let record = queued_of(&tables, &name, "compile");
            live(&mut engine, "a", (&name, 2_000), (Some(&record), age_ms));
        }
        let jobs: Vec<JobRecord> = (0..queued)
            .map(|n| queued_of(&tables, &format!("compile-job-{n}"), "compile"))
            .collect();
        let (found, waiting) = walk(&mut engine, &jobs, (&["a"], NOW_MS));
        assert_eq!(on_host(&found, "a"), placed, "{age_ms:?}");
        let last = format!("compile-job-{}", queued - 1);
        assert_eq!(names(&waiting), std::slice::from_ref(&last), "{age_ms:?}");
        let refused = refusal(&mut engine, "a", RefusalKind::CpuCurve);
        assert_eq!(
            refused,
            Some((last, counted, BURST_MILLIS, LIMIT)),
            "{age_ms:?}"
        );
    }
}
