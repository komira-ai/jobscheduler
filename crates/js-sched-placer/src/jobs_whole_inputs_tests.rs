//! The pass for a whole-host job that carries its inputs (layers and mounts, a benchmark's
//! tree and its results): held to the hosts that report what it needs, marked through a
//! stream of small jobs, and committed alone on its host. Kept apart from `jobs_tests.rs`,
//! which is near its line limit, over the same rig.

use js_agent_wire::{HostPort, JobMount, Layer, MountMode, MountSource, PortProtocol, Propagation};
use js_jobs::{EndReason, JobEnd, Output};

use super::*;

/// An edit of a job spec.
type Edit = fn(&mut JobSpec);

/// The capabilities a host reports, as key and value.
type Reports = &'static [(&'static str, &'static str)];

/// A mount at `/data` of `source`, read-only.
fn mount_of(source: MountSource) -> JobMount {
    JobMount {
        source,
        target: "/data".to_owned(),
        mode: MountMode::default(),
        sub_path: None,
        no_exec: false,
        propagation: Propagation::default(),
    }
}

/// Adds the capability `key=true` to the job, as a submit records it for a layer or mount.
fn needs_flag(spec: &mut JobSpec, key: &str) {
    let caps = &mut spec.constraints.capabilities;
    caps.insert(key.to_owned(), "true".to_owned());
}

/// The tree of a job as a provider's mount, with the capabilities a submit records for it.
fn provider_tree(spec: &mut JobSpec) {
    spec.mounts = vec![mount_of(MountSource::Provider {
        provider: "tierstore".to_owned(),
        reference: "tree".to_owned(),
    })];
    needs_flag(spec, "layered-rootfs");
    needs_flag(spec, "mount-provider.tierstore");
}

/// The capabilities a host reports that can run [`provider_tree`].
const PROVIDER_HOST: Reports = &[
    ("layered-rootfs", "true"),
    ("mount-provider.tierstore", "true"),
];

/// The inputs a whole-host job may carry, each with what a submit records for it and the
/// capabilities of a host that can run it.
fn inputs() -> [(&'static str, Edit, Reports); 3] {
    [
        (
            "a layer",
            |spec| {
                spec.layers = vec![Layer::HostPath {
                    path: "/srv/layer".to_owned(),
                }];
                spec.constraints.exec = Some(ExecMode::Container);
                needs_flag(spec, "layered-rootfs");
            },
            &[("layered-rootfs", "true"), ("exec", "container")],
        ),
        (
            "a host mount",
            |spec| {
                spec.mounts = vec![mount_of(MountSource::HostPath {
                    path: "/srv/data".to_owned(),
                })];
                needs_flag(spec, "layered-rootfs");
            },
            &[("layered-rootfs", "true")],
        ),
        ("a provider mount", provider_tree, PROVIDER_HOST),
    ]
}

/// Records the queued whole-host job `id`, of ten minutes, changed by `change`.
fn whole_with(rig: &Rig, id: &str, change: Edit) -> JobRecord {
    let mut spec = spec_of(Needs::WholeHost, 600);
    change(&mut spec);
    let new = NewJob {
        id: Some(JobId::parse(id).unwrap()),
        spec,
        priority: 0,
        client: None,
    };
    rig.tables.jobs.insert_queued(new).unwrap().record
}

/// Catches: a whole-host job with a layer or a mount that the pass leaves queued (its
/// benchmark never runs), or commits on a host that cannot make its root or serve its tree.
/// Of quiet `a`, reporting nothing, and `b`, reporting what the job needs, each such job is
/// committed on `b` with the whole host booked; with `a` and a `b` that reports only
/// `layered-rootfs` (no provider) or nothing, the provider's job and the others stay queued
/// with no mark and nothing started.
#[test]
fn a_whole_host_job_with_inputs_is_committed_only_on_a_host_that_reports_them() {
    for (name, change, reports) in inputs() {
        let rig = Rig::reporting([&[], reports]);
        let w = whole_with(&rig, "w", change);
        rig.at(1_000);
        let recorder = Recorder::default();
        assert_eq!(rig.go(&recorder), std::slice::from_ref(&w.id), "{name}");
        assert_eq!(read(&rig, &w.id).host, Some(host("b")), "{name}");
        let allocation = rig.tables.jobs.get_allocation(&w.id).unwrap().unwrap();
        assert_eq!(allocation.booked, Booked::WholeHost, "{name}");
        let started = recorder.started.lock().unwrap().clone();
        assert_eq!(started, [(w.id.clone(), host("b"))], "{name}");

        let short: &[(&str, &str)] = match name {
            "a provider mount" => &[("layered-rootfs", "true")],
            _ => &[],
        };
        let rig = Rig::reporting([&[], short]);
        let w = whole_with(&rig, "w", change);
        rig.at(1_000);
        let recorder = Recorder::default();
        assert!(rig.go(&recorder).is_empty(), "{name}");
        assert_eq!(read(&rig, &w.id).state, JobState::Queued, "{name}");
        assert_eq!(rig.tables.jobs.get_mark(&w.id).unwrap(), None, "{name}");
        assert!(recorder.started.lock().unwrap().is_empty(), "{name}");
    }
}

/// Catches: a whole-host job with a host port marked or committed by the whole-host pass,
/// which does not weigh a host's port ceiling (the job service refuses one at submit). On
/// quiet hosts that report `layered-rootfs` such a job `w` stays queued with no mark and
/// nothing is placed, while the same job without it is committed on `a`.
#[test]
fn a_whole_host_job_with_a_host_port_stays_queued() {
    let layered: &[(&str, &str)] = &[("layered-rootfs", "true")];
    let rig = Rig::reporting([layered, layered]);
    let w = whole_with(&rig, "w", |spec| {
        spec.host_ports = vec![HostPort {
            host_port: 8080,
            container_port: None,
            protocol: PortProtocol::Tcp,
        }];
        needs_flag(spec, "layered-rootfs");
    });
    rig.at(1_000);
    let recorder = Recorder::default();
    assert!(rig.go(&recorder).is_empty());
    assert_eq!(read(&rig, &w.id).state, JobState::Queued);
    assert_eq!(rig.tables.jobs.get_mark(&w.id).unwrap(), None);
    assert!(recorder.started.lock().unwrap().is_empty());

    let rig = Rig::quiet();
    let w = rig.tables.whole("w");
    rig.at(1_000);
    assert_eq!(rig.go(&Recorder::default()), std::slice::from_ref(&w.id));
    assert_eq!(read(&rig, &w.id).host, Some(host("a")));
}

/// A placer that backfills (bounds enforced, a day's ceiling, the default minute's margin)
/// over `a`, of 8 cores and 16 GiB, which reports [`PROVIDER_HOST`], and `b`, of 32 cores and
/// 64 GiB (room for every small job of the stream), which reports nothing.
fn backfilling() -> Rig {
    let clock = ManualClock::new(Timestamp::from_millis(0));
    let settings = Settings {
        backfill: Backfill::enforced(Duration::from_secs(86_400)),
        ..Settings::default()
    };
    let placer = SchedPlacer::new(settings, clock.clone());
    let hosts: [(&str, Reports, u64); 2] = [("a", PROVIDER_HOST, 8), ("b", &[], 32)];
    for (name, caps, cores) in hosts {
        let mut caps: BTreeMap<String, String> = caps
            .iter()
            .map(|(key, value)| ((*key).to_owned(), (*value).to_owned()))
            .collect();
        caps.insert("arch".to_owned(), "x86_64".to_owned());
        let resources = Resources::new(cores * 1000, cores * (2 << 30), 0, None).unwrap();
        placer
            .engine()
            .host_up(&host(name), &Shape::new(resources, caps), at(0));
    }
    Rig {
        placer,
        clock,
        tables: Tables::new(),
    }
}

/// A pass of `rig` with the pool's settings, both hosts having said hello and been heard from,
/// offering the hosts `names`: the jobs it placed.
fn pass_on(rig: &Rig, names: &[&str]) -> Vec<JobId> {
    for name in ["a", "b"] {
        rig.placer.heard(&host(name), None);
    }
    let open: BTreeMap<HostId, OpenHost> = rig
        .open()
        .into_iter()
        .filter(|(host, _)| names.contains(&host.as_str()))
        .collect();
    let hello = hosts(&["a", "b"]);
    let whole = settings();
    let on = JobHosts {
        open: &open,
        hello: &hello,
        tainted: &std::collections::BTreeSet::new(),
        whole: Some(&whole),
    };
    let recorder = Recorder::default();
    let placed = rig
        .placer
        .place_jobs_with(&rig.tables.jobs, &on, (&recorder, &recorder));
    placed.unwrap()
}

/// Records the queued share job `id` of one core and 1 GiB that may run `wall_secs`.
fn small(rig: &Rig, id: &str, wall_secs: u64) -> JobId {
    let resources = Resources::new(1000, 1 << 30, 0, None).unwrap();
    let needs = Needs::Shape(resources);
    rig.tables.submit_with(id, needs, wall_secs).id
}

/// Starts the placed job `id` and ends it with an exit, freeing its allocation.
fn finish(rig: &Rig, id: &JobId) {
    let jobs = &rig.tables.jobs;
    jobs.transition(id, JobState::Placed, JobState::Starting)
        .unwrap();
    jobs.transition(id, JobState::Starting, JobState::Running)
        .unwrap();
    let end = JobEnd::Exited {
        exit_code: 0,
        output: Output::default(),
    };
    jobs.end_and_free(id, end, EndReason::Exited).unwrap();
}

/// Catches: a whole-host job with a provider's tree that a stream of small jobs starves (no
/// mark, or a mark that small jobs which outlive it are placed under), a mark on a host that
/// cannot serve its tree because that host would drain sooner, a short job kept off the
/// marked host though it ends in time, and a job that lands on the host when it empties,
/// ahead of the whole-host job. `a` (which serves the tree) is busy until 600 s, `b` (which
/// does not) until 120 s; `w`, queued at 1 s, marks `a`. Through five rounds of an hour-long
/// and a one-minute job, every hour-long one is placed on `b` and `w` stays queued;
/// with only `a` offered a one-minute job is placed there and an hour-long one waits. When
/// `a` empties at 600 s `w` is committed on it whole, and the two hour-long jobs still queued
/// are placed on `b`.
#[test]
fn a_whole_host_job_with_its_tree_is_marked_and_started_through_a_stream_of_small_jobs() {
    let rig = backfilling();
    let busy_a = small(&rig, "busy-a", 600);
    assert_eq!(pass_on(&rig, &["a"]), std::slice::from_ref(&busy_a));
    let busy_b = small(&rig, "busy-b", 120);
    assert_eq!(pass_on(&rig, &["b"]), [busy_b]);
    rig.at(1_000);
    let w = whole_with(&rig, "w", provider_tree);
    assert!(pass_on(&rig, &["a", "b"]).is_empty());
    let mark = rig.tables.jobs.get_mark(&w.id).unwrap().unwrap();
    assert_eq!(mark.host, host("a"));

    let mut on_a = vec![busy_a];
    for round in 0..5_u64 {
        rig.at(2_000 + round * 10_000);
        let long = small(&rig, &format!("long-{round}"), 3_600);
        let short = small(&rig, &format!("short-{round}"), 60);
        pass_on(&rig, &["a", "b"]);
        assert_eq!(read(&rig, &long).host, Some(host("b")), "round {round}");
        assert_eq!(read(&rig, &w.id).state, JobState::Queued, "round {round}");
        if read(&rig, &short).host == Some(host("a")) {
            on_a.push(short);
        }
    }
    rig.at(60_000);
    let backfill = small(&rig, "backfill", 60);
    let outlives = small(&rig, "outlives", 3_600);
    assert_eq!(pass_on(&rig, &["a"]), std::slice::from_ref(&backfill));
    assert_eq!(read(&rig, &backfill).host, Some(host("a")));
    assert_eq!(read(&rig, &outlives).state, JobState::Queued);
    on_a.push(backfill);

    rig.at(600_000);
    for id in &on_a {
        finish(&rig, id);
    }
    let late = small(&rig, "late", 3_600);
    let placed = pass_on(&rig, &["a", "b"]);
    assert!(placed.contains(&w.id));
    assert_eq!(read(&rig, &w.id).host, Some(host("a")));
    let allocation = rig.tables.jobs.get_allocation(&w.id).unwrap().unwrap();
    assert_eq!(allocation.booked, Booked::WholeHost);
    assert_eq!(rig.tables.jobs.get_mark(&w.id).unwrap(), None);
    for id in [&outlives, &late] {
        assert_eq!(read(&rig, id).host, Some(host("b")), "{id}");
    }
}
