//! The classes a job still names (a job queued, placed or running) and the bound on the bytes
//! the profiles hold: every class of a farm day keeps its curve, and a class a queued job names
//! is not let go when the bound is passed.

use std::collections::BTreeMap;

use js_sizing::{Basis, Instance, Key, PlatformClass, RunSeries, Shape};

use super::super::super::{ClassProfile, Profiles};
use super::super::class_bytes;
use crate::curves::CurveSettings;
use crate::engine::jobs::OpenHost;
use crate::engine::rig::{Tables, at, capped_shape, host};
use crate::engine::{Engine, Settings};
use crate::sizes::curve_rig::{burst_at, queued_of, teach};
use crate::sizes::{Curves, JobSizes};

/// Milliseconds in a day.
const DAY_MS: u64 = 86_400_000;

/// The farm time the classes of the day end before: day 20,000 since the epoch.
const NOW_MS: u64 = 20_000 * DAY_MS;

/// The key of the class of hash `n`.
fn key(n: u64) -> Key {
    Key::new(
        Instance::new("kbf"),
        PlatformClass::new("linux/x86_64"),
        Basis::Cgroup,
        Shape(n),
        None,
    )
}

/// A class taught `runs` runs of `secs` seconds of CPU and memory through the path a run's check
/// takes ([`Profiles::learn`]), the last ending at `ended_ms`; taken out of `profiles`.
fn taught(
    profiles: &mut Profiles,
    n: u64,
    (runs, secs): (u64, usize),
    ended_ms: u64,
) -> ClassProfile {
    let points = vec![16u32; secs];
    for at in 0..runs {
        let series = RunSeries {
            granularity_secs: 1,
            points: &points,
            run_usec: secs as u64 * 1_000_000,
        };
        let end = ended_ms - (runs - 1 - at);
        profiles.learn(key(n), end, |class| {
            class.cpu.check_and_learn(series, end, true);
            class.memory.check_and_learn(series, end, true);
        });
    }
    profiles.classes.take(&key(n)).expect("taught")
}

/// Asserts that a farm-shaped day of classes, about 400 MiB of profiles, all of them run within
/// the last day (so every one has a job the farm still names), keeps every class and its runs,
/// with the profiles as the placer builds them. The mix is the farm's
/// (`docs/design/placement-profiles-live.md`, question 10): about a fifth of the classes that ran
/// in a day keep 64 runs, half hold under 6 KB, most of those one run; here two classes in eleven
/// are mature, one keeps 16 runs, three keep four and five keep one. Catches a bound that lets go
/// classes the farm ran within the day because together they hold more than it does: the 256 MiB
/// of the incident, which dropped the classes whose last run ended earliest and with them their
/// curves.
#[test]
fn every_class_of_a_farm_day_keeps_its_runs_though_together_they_hold_400_mib() {
    let mut teacher = Profiles::default();
    let shapes = [
        taught(&mut teacher, 0, (70, 128), NOW_MS),
        taught(&mut teacher, 1, (16, 64), NOW_MS),
        taught(&mut teacher, 2, (4, 30), NOW_MS),
        taught(&mut teacher, 3, (1, 30), NOW_MS),
    ];
    let mix = [0, 0, 1, 2, 2, 2, 3, 3, 3, 3, 3];
    let mut profiles = Profiles::default();
    let mut counted = 0usize;
    let mut n = 0u64;
    while counted < 400 << 20 {
        let mut class = shapes[mix[n as usize % mix.len()]].clone();
        // Spread over the day before now, the earliest first.
        class.last_ended_ms = NOW_MS - DAY_MS + 1 + n;
        counted += class_bytes(&key(n + 10), &class);
        profiles.insert(key(n + 10), class);
        n += 1;
    }
    assert_eq!(profiles.len() as u64, n, "every class of the day is kept");
    for at in 0..n {
        let class = profiles.get(&key(at + 10)).expect("every class is kept");
        assert!(class.memory.runs() > 0, "class {at} keeps its runs");
    }
}

/// An engine under `--placement-curves on` over one host, taught each of `classes` 24 runs, and
/// a job of each of `named` queued and walked once: the placer has seen, when the walk ends, the
/// classes of the queued jobs. Answers the engine, the tables and the queued jobs' keys.
fn walked(classes: &[&str], named: &[&str]) -> (Engine, Tables, Vec<Key>) {
    let tables = Tables::new();
    let settings = Settings {
        curves: Curves::On,
        ..Settings::default()
    };
    let mut engine = Engine::build(settings, at(0)).with_curve_settings(CurveSettings::default());
    engine.host_up(&host("m"), &capped_shape(88_000, 256 << 30), at(0));
    for class in classes {
        let points = burst_at(20, 352, 140);
        teach(engine.sizes(), &tables, (*class, 24), &points);
    }
    let jobs: Vec<_> = named
        .iter()
        .map(|class| queued_of(&tables, &format!("waiting-{class}"), class))
        .collect();
    engine.heard(&host("m"), None, at(5_000_000));
    let open = BTreeMap::from([(host("m"), OpenHost::default())]);
    let _ = engine.walk_jobs(&jobs, &open, at(5_000_000));
    let keys = jobs.iter().map(JobSizes::key_of).collect();
    (engine, tables, keys)
}

/// Sets the bound of the engine's profiles to one byte, so that any class held is over it.
fn bound_below_every_class(engine: &mut Engine) {
    let profiles = engine.sizes().profiles.as_mut().expect("kept");
    profiles.classes.set_bound(1);
}

/// Asserts that the profiles of a class a queued job names are kept when another class is taught
/// a run and the bound is passed, while a class no job names goes: the classes `queued` and
/// `idle` are taught, a job of `queued` is queued and walked, the bound is set below any one
/// class, and a run of the class `other` is taught. Catches an eviction that drops the class of a
/// queued job because its last run ended earliest.
#[test]
fn the_class_a_queued_job_names_keeps_its_profiles_when_the_bound_is_passed() {
    let (mut engine, tables, queued) = walked(&["queued", "idle"], &["queued"]);
    bound_below_every_class(&mut engine);
    teach(
        engine.sizes(),
        &tables,
        ("other", 1),
        &burst_at(20, 352, 140),
    );
    let idle = JobSizes::key_of(&queued_of(&tables, "unused", "idle"));
    let profiles = engine.sizes().profiles.as_ref().expect("kept");
    let class = profiles
        .classes
        .get(&queued[0])
        .expect("the class a queued job names keeps its profiles");
    assert!(class.cpu.runs() > 0);
    assert!(profiles.classes.get(&idle).is_none(), "no job names idle");
}

/// Asserts that when every class held has a job queued, none is let go, whatever the bound: the
/// classes `a`, `b` and `c` each have a job queued and walked, `a` and `b` are taught, the bound
/// is set below any one class, and a run of `c` is taught. All three keep their profiles. Catches
/// an eviction that empties the profiles of classes the farm is waiting to run.
#[test]
fn when_every_class_has_a_job_queued_none_is_let_go_below_the_smallest_bound() {
    let (mut engine, tables, queued) = walked(&["a", "b"], &["a", "b", "c"]);
    bound_below_every_class(&mut engine);
    teach(engine.sizes(), &tables, ("c", 1), &burst_at(20, 352, 140));
    let profiles = engine.sizes().profiles.as_ref().expect("kept");
    for (key, name) in queued.iter().zip(["a", "b", "c"]) {
        let class = profiles.classes.get(key);
        assert!(class.is_some_and(|class| class.cpu.runs() > 0), "{name}");
    }
}
