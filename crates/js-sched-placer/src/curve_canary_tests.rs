//! Where a job of a curve class goes when the curve hosts are a canary (`server.curve_hosts`
//! names some hosts, not all): to a curve host its curve fits, before any other host, and to the
//! other hosts only when none of those takes it ([`super::Curved::rest`]). Hosts of 88 cores
//! (96 800 m under the default slack), with the classes `early` and `late` of the curve room's
//! tests: 22 cores from their 20th and 60th second, a quarter core otherwise, 1000 m flat.

use std::collections::BTreeMap;

use js_jobs::JobId;
use js_sched::RefusalKind;
use js_types::Resources;
use js_types::sched::usage::NodeLoad;

use super::tests::{NOW_MS, engine_in, live, mode, teach_bursts, walk};
use crate::curves::{CurveHosts, CurveSettings};
use crate::engine::Engine;
use crate::engine::rig::{Tables, at, host};
use crate::sizes::Curves;
use crate::sizes::curve_rig::queued_of;

const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;

/// The settings that book by curve on `a` alone, with the default wait bound.
fn canary() -> CurveSettings {
    CurveSettings {
        hosts: CurveHosts::new([host("a")].into_iter().collect()),
        ..CurveSettings::default()
    }
}

/// An engine in mode `curves` over `a` (the curve host under [`canary`]) holding 60 000 m of jobs
/// with no class and `b` holding 50 000 m, both past the pack limit's half; `early` and `late`
/// taught.
fn two_hosts(curves: Curves, tables: &Tables) -> Engine {
    let mut engine = engine_in(mode(curves), canary(), &["a", "b"]);
    teach_bursts(&mut engine, tables);
    for (on, name, flat) in [
        ("a", "a-0", 20_000),
        ("a", "a-1", 20_000),
        ("a", "a-2", 20_000),
        ("b", "b-0", 20_000),
        ("b", "b-1", 20_000),
        ("b", "b-2", 10_000),
    ] {
        live(&mut engine, on, (name, flat), (None, None));
    }
    engine
}

/// A queued job `id` that names `cpu` millicores of CPU and 1 MiB, so books no curve.
fn named(tables: &Tables, id: &str, cpu: u64) -> js_jobs::JobRecord {
    let needs = js_jobs::Needs::Shape(Resources::new(cpu, MIB, 0, None).unwrap());
    tables.submit_with(id, needs, 600)
}

/// Asserts that the canary host takes the jobs it is named to pack: with `a` (the curve host)
/// holding 60 000 m and `b` 50 000 m, a job of `late` whose curve fits `a` (82 000 m at its
/// fullest slot, under the 96 800 m limit) is placed on `a`, though `b`, which books it its flat
/// 1000 m (51 000 m), is the less full and is where the pack limit sends it otherwise; a job that
/// names its 1000 m, which books no curve, still goes to the less full `b`, as does the job of
/// `late` in shadow and off. Catches a plain host that takes a curve job its curve host fits, a
/// preference given to a job with no curve, and one outside `on`.
#[test]
fn a_job_whose_curve_fits_the_curve_host_is_placed_there_though_a_plain_host_is_less_full() {
    for (curves, late_on) in [(Curves::On, "a"), (Curves::Shadow, "b"), (Curves::Off, "b")] {
        let tables = Tables::new();
        let mut engine = two_hosts(curves, &tables);
        let late = queued_of(&tables, "new-late", "late");
        let (placed, waiting) = walk(&mut engine, &[late], (&["a", "b"], NOW_MS));
        let id = JobId::parse("new-late").unwrap();
        assert_eq!(placed, BTreeMap::from([(id, host(late_on))]), "{curves:?}");
        assert_eq!(waiting, Vec::new(), "{curves:?}");

        let tables = Tables::new();
        let mut engine = two_hosts(curves, &tables);
        let flat = named(&tables, "new-flat", 1_000);
        let (placed, _) = walk(&mut engine, &[flat], (&["a", "b"], NOW_MS));
        let id = JobId::parse("new-flat").unwrap();
        assert_eq!(placed, BTreeMap::from([(id, host("b"))]), "{curves:?}");
    }
}

/// Asserts that a job whose curve fits no curve host is placed on a plain host in the same walk:
/// with `a` holding a job of `early` a second old beside its 60 000 m, a second job of `early`
/// would burst with it (82 000 m counted at the first slot over, 22 000 m new), so `a` refuses it
/// as `cpu-curve` and `b` takes it at its flat 1000 m, with no wait. Catches a preference that
/// holds a job off the plain hosts when its curve fits no curve host.
#[test]
fn a_job_whose_curve_fits_no_curve_host_goes_to_a_plain_host_at_once() {
    let tables = Tables::new();
    let mut engine = two_hosts(Curves::On, &tables);
    let model = queued_of(&tables, "model", "early");
    live(
        &mut engine,
        "a",
        ("a-early", 1_000),
        (Some(&model), Some(1_000)),
    );
    let early = queued_of(&tables, "new-early", "early");
    let (placed, waiting) = walk(&mut engine, &[early], (&["a", "b"], NOW_MS));
    let id = JobId::parse("new-early").unwrap();
    assert_eq!(placed, BTreeMap::from([(id, host("b"))]));
    assert_eq!(waiting, Vec::new());
    let refused = engine.take_refused();
    let (job, figures) = refused.latest(&host("a"), RefusalKind::CpuCurve).unwrap();
    assert_eq!(job.as_str(), "new-early");
    assert_eq!(
        (figures.counted, figures.new, figures.limit),
        (82_000, 22_000, 96_800)
    );
}

/// A reading numbered `seq` of a host whose working set is `working_set` bytes and whose CPU was
/// idle since its agent started.
fn holding(seq: u64, working_set: u64) -> NodeLoad {
    NodeLoad {
        seq,
        mono_usec: seq * 5_000_000,
        memory_working_set_bytes: working_set,
        ..NodeLoad::default()
    }
}

/// Asserts that a curve host the job's curve fits but the scheduler refuses for something else
/// does not keep it off a plain host: `a`'s readings show its 256 GiB of memory in use, so the
/// scheduler refuses the job of `late` there as `predicted-memory` though its curve fits, and the
/// same walk places it on `b`, the job not waiting; with `a`'s memory free again (a reading of
/// 1 GiB) the job goes to `a`; and with `b` full as well (a further 46 000 m of jobs, so its flat
/// 1000 m is over the limit) the job waits. `a`'s refusal for memory is counted once, though the
/// walk asked it twice. Catches a preference that leaves the job waiting while a plain host has
/// room, which no wait bound would end since its curve fits, a second try that places the job
/// where nothing has room, and a refusal counted for each try.
#[test]
fn a_job_the_curve_host_refuses_for_memory_goes_to_a_plain_host_in_the_same_walk() {
    for (working_set, b_full, goes_to) in [
        (256 * GIB, false, Some("b")),
        (GIB, false, Some("a")),
        (256 * GIB, true, None),
    ] {
        let tables = Tables::new();
        let mut engine = two_hosts(Curves::On, &tables);
        if b_full {
            live(&mut engine, "b", ("b-3", 46_000), (None, None));
        }
        for seq in [1, 2] {
            let at_ms = NOW_MS - 5_000 * (3 - seq);
            engine.heard(&host("a"), Some(&holding(seq, working_set)), at(at_ms));
        }
        let late = queued_of(&tables, "new-late", "late");
        let (placed, waiting) = walk(&mut engine, &[late], (&["a", "b"], NOW_MS));
        let id = JobId::parse("new-late").unwrap();
        let case = format!("{working_set} {b_full}");
        let expected: BTreeMap<JobId, js_types::HostId> = goes_to
            .map(|on| (id.clone(), host(on)))
            .into_iter()
            .collect();
        assert_eq!(placed, expected, "{case}");
        let waits = if goes_to.is_some() {
            Vec::new()
        } else {
            vec![(id, true)]
        };
        assert_eq!(waiting, waits, "{case}");
        let refused = engine.take_refused();
        let by_memory = refused.count(&host("a"), RefusalKind::PredictedMemory);
        assert_eq!(by_memory, u64::from(goes_to != Some("a")), "{case}");
        assert_eq!(
            refused.count(&host("a"), RefusalKind::CpuCurve),
            0,
            "{case}"
        );
    }
}
