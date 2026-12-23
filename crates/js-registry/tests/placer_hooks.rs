//! What a placer is told of the registry's hosts: a host that says hello
//! (`Placer::host_up`), an accepted heartbeat with the reading it brought (`Placer::heard`) and
//! what its running jobs hold (`Placer::jobs_memory`), a host that is forgotten or given back
//! (`Placer::host_gone`), and what it is asked (`Placer::holds_work_on`).

mod support;

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use js_agent_wire::DEFAULT_GRACE_MS;
use js_agent_wire::limits::MAX_MEMORY_BYTES;
use js_agent_wire::{HeldJob, HeldState, LoadDrops, NodeLoad as Wire};
use js_registry::{DEFAULT_LOST_RETENTION_MS, Placer};
use js_types::sched::usage::NodeLoad;
use js_types::{HostId, Shape};
use support::*;

/// A placer that writes down what it is told.
#[derive(Default)]
struct Told {
    said: Mutex<Vec<String>>,
    /// The memory of the shape each host was listed with.
    memory: Mutex<Vec<u64>>,
}

impl Told {
    fn note(&self, line: String) {
        self.said.lock().unwrap().push(line);
    }

    fn said(&self) -> Vec<String> {
        std::mem::take(&mut *self.said.lock().unwrap())
    }
}

impl Placer for Told {
    fn host_up(&self, host: &HostId, shape: &Shape) {
        let cpu = shape.resources().cpu_millis();
        self.memory
            .lock()
            .unwrap()
            .push(shape.resources().memory_bytes());
        self.note(format!("up {} {cpu}", host.as_str()));
    }

    fn heard(&self, host: &HostId, load: Option<&NodeLoad>) {
        let seq = load.map_or("-".to_owned(), |load| load.seq.to_string());
        self.note(format!("heard {} {seq}", host.as_str()));
    }

    fn host_gone(&self, host: &HostId) {
        self.note(format!("gone {}", host.as_str()));
    }
}

/// A pool of up to four hosts with the placer `told` set.
fn pool(told: Arc<Told>) -> Fixture {
    with_placer(config(4), told)
}

/// A load reading numbered `seq`; `bad` makes its working set one byte past the most the
/// vet takes, so the vet drops it.
fn reading(seq: u64, bad: bool) -> Wire {
    Wire {
        seq,
        mono_usec: seq * 5_000_000,
        cpu_usage_usec: seq * 1_000_000,
        host_cpu_usec: None,
        host_cpu_pressure_some_usec: None,
        actions_oom_events: None,
        working_set_bytes: if bad { MAX_MEMORY_BYTES + 1 } else { 1 << 30 },
        active_file_bytes: 0,
        host_nonfile_bytes: None,
        host_swap_used_bytes: None,
        jobs_memory_bytes: None,
        nonjob_memory_bytes: None,
        agent_rss_bytes: None,
        actions_cpu_limited: false,
        covered: Vec::new(),
        clocks: Vec::new(),
        minutes: Vec::new(),
        second_cpu_millis: Vec::new(),
        second_cpu_pressure_some_permille: Vec::new(),
        dropped: LoadDrops::default(),
    }
}

/// Catches: a hook that is not called where the registry changes its hosts, called with the
/// claim's cores, or handed a reading that is not new (a repeated `seq` handed again would
/// read to a placer as a counter that went back). The placer hears the hello with the 8
/// cores the agent claims (the pool lists 4), each accepted beat with the reading
/// only when it brought a new one that passed the vet, and nothing of a beat the registry
/// refuses.
#[test]
fn the_placer_is_told_of_hellos_and_beats() {
    let told = Arc::new(Told::default());
    let fx = pool(told.clone());
    let epoch = fx.join("a", "t");
    assert_eq!(told.said(), ["up a 8000"]);
    let beat = |load: Option<Wire>| {
        let heartbeat = js_agent_wire::Heartbeat {
            load,
            ..fx.heartbeat("a", epoch)
        };
        fx.registry.heartbeat(&heartbeat, &cred("t"))
    };
    beat(None).unwrap();
    beat(Some(reading(1, false))).unwrap();
    beat(Some(reading(1, false))).unwrap();
    beat(Some(reading(2, true))).unwrap();
    beat(Some(reading(3, false))).unwrap();
    let said = [
        "heard a -",
        "heard a 1",
        "heard a -",
        "heard a -",
        "heard a 3",
    ];
    assert_eq!(told.said(), said);
    let stale = js_agent_wire::Heartbeat {
        session: "not-the-session".to_owned(),
        ..fx.heartbeat("a", epoch)
    };
    assert!(fx.registry.heartbeat(&stale, &cred("t")).is_err());
    assert!(told.said().is_empty());
}

/// Catches: a pool that books the whole memory for its placer still telling it the cut, showing
/// its hosts with the whole memory (a reader of the host listing would take it as bookable),
/// or no longer reporting the percent. At 90 the placer is told the host's whole claimed 16
/// GiB (the pool lists 8), which it cuts itself, while the host listing shows the cut of the
/// claim and 90 percent.
#[test]
fn a_pool_that_books_whole_memory_tells_the_placer_the_whole_and_reports_the_percent() {
    let percent = js_types::MemoryPercent::new(90).unwrap();
    let config = config(4)
        .with_memory_percent(percent)
        .booking_whole_memory();
    let told = Arc::new(Told::default());
    let fx = with_placer(config, told.clone());
    fx.join("a", "t");
    assert_eq!(*told.memory.lock().unwrap(), [16 << 30]);
    let shown = fx.registry.hosts();
    assert_eq!(shown[0].shape.resources().memory_bytes(), 15_461_882_265);
    assert_eq!(shown[0].memory.percent(), percent);
    assert_eq!(shown[0].memory.bookable_bytes(), 15_461_882_265);
}

/// Catches: a host the registry forgets not told to the placer, so that a placer keeping
/// a picture of the hosts keeps every host it ever heard of. A host lost past the pool's
/// retention with no booking is told gone at the next call, once; a host given back is told
/// gone when it is removed, and not before.
#[test]
fn a_host_the_registry_forgets_is_told_gone() {
    let told = Arc::new(Told::default());
    let fx = pool(told.clone());
    fx.join("a", "t");
    let epoch = fx.join("b", "t");
    told.said();
    let silent = DEFAULT_GRACE_MS + DEFAULT_LOST_RETENTION_MS + 1;
    for _ in 0..4 {
        fx.clock.advance(Duration::from_millis(silent / 4 + 1));
        fx.beat("b", epoch);
    }
    let _ = fx.registry.hosts();
    let said = told.said();
    assert_eq!(
        said.iter().filter(|line| *line == "gone a").count(),
        1,
        "{said:?}"
    );
    assert!(!said.iter().any(|line| line == "gone b"), "{said:?}");
    let b = HostId::new("b").unwrap();
    fx.registry.drain(&b).unwrap();
    fx.registry.release_host(&b).unwrap();
    assert!(!told.said().iter().any(|line| line == "gone b"));
    fx.registry.remove(&b).unwrap();
    assert!(told.said().contains(&"gone b".to_owned()));
}

/// Catches: a registry that stops forgetting a host when its placer ignores the news (the
/// default of the call): with a placer that keeps no picture of the hosts, a host given
/// back is still removed.
#[test]
fn a_placer_that_ignores_gone_hosts_leaves_their_removal_as_it_was() {
    let fx = with_placer(config(4), Arc::new(Holding::default()));
    fx.join("a", "t");
    let a = HostId::new("a").unwrap();
    fx.registry.drain(&a).unwrap();
    fx.registry.release_host(&a).unwrap();
    assert_eq!(fx.registry.remove(&a), Ok(()));
    assert!(fx.registry.hosts().is_empty());
}

/// A placer that writes down what each beat told it of its jobs' memory.
#[derive(Default)]
struct Jobs {
    told: Mutex<Vec<(String, BTreeMap<String, u64>)>>,
}

impl Placer for Jobs {
    fn jobs_memory(&self, host: &HostId, memory: &BTreeMap<String, u64>) {
        let told = (host.as_str().to_owned(), memory.clone());
        self.told.lock().unwrap().push(told);
    }
}

/// The job `job_id` listed in `state` with `memory_bytes`.
fn listed(job_id: &str, state: HeldState, memory_bytes: Option<u64>) -> HeldJob {
    HeldJob {
        job_id: job_id.to_owned(),
        state,
        result: None,
        memory_bytes,
    }
}

/// Catches: the memory of a job that is not running (one starting, one that ended) handed to
/// the placer as held now, a running job the agent sent no memory of handed as 0, and a late
/// beat (its sequence number not newer than one already taken) handing older readings over
/// newer ones. A beat of `a` listing a running job with 30 GiB, a running one with none, one
/// starting and one ended (each of those with a figure) tells the placer the first alone; a
/// beat with no job tells it an empty map; the beat numbered 5 tells it, and the late beat
/// numbered 4 that follows tells it nothing, though both are accepted.
#[test]
fn the_placer_is_told_the_memory_of_the_running_jobs_of_each_beat_that_is_not_late() {
    let jobs = Arc::new(Jobs::default());
    let fx = with_placer(config(4), jobs.clone());
    let epoch = fx.join("a", "t");
    let beat = |seq: Option<u64>, listing: Vec<HeldJob>| {
        let heartbeat = js_agent_wire::Heartbeat {
            seq,
            jobs: listing,
            ..fx.heartbeat("a", epoch)
        };
        fx.registry.heartbeat(&heartbeat, &cred("t")).unwrap();
    };
    beat(
        None,
        vec![
            listed("job-1", HeldState::Running, Some(30 << 30)),
            listed("job-2", HeldState::Running, None),
            listed("job-3", HeldState::Starting, Some(1 << 30)),
            listed("job-4", HeldState::ExitedUnacked, Some(2 << 30)),
        ],
    );
    beat(None, Vec::new());
    beat(
        Some(5),
        vec![listed("job-1", HeldState::Running, Some(31 << 30))],
    );
    beat(
        Some(4),
        vec![listed("job-1", HeldState::Running, Some(29 << 30))],
    );
    let told = std::mem::take(&mut *jobs.told.lock().unwrap());
    let a = "a".to_owned();
    assert_eq!(
        told,
        [
            (a.clone(), BTreeMap::from([("job-1".to_owned(), 30 << 30)])),
            (a.clone(), BTreeMap::new()),
            (a, BTreeMap::from([("job-1".to_owned(), 31 << 30)])),
        ]
    );
}
