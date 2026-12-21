//! What a pass tells of the oldest queued job: its wait by its submit on the store's clock,
//! read before the pass places anything, and whether an open host had room on its booked CPU
//! for it; nothing for an empty queue, a clock that cannot be read or a pass that is skipped.

use std::cell::RefCell;
use std::collections::BTreeMap;
use std::time::Duration;

use js_jobs::{AllocationRecord, Booked, Capacity, JobId, JobRecord, JobState, Needs, NewJob};
use js_types::{HostId, ManualClock, Resources, Shape, Timestamp};

use super::{Oldest, OldestQueued};
use crate::engine::Settings;
use crate::engine::curve_oldest::OldestRoom;
use crate::engine::jobs::{JobHosts, JobStarts, NoStarts, OpenHost, PassMetrics};
use crate::engine::jobs_seen::Tables;
use crate::engine::rig::{Tables as Store, at, host, spec_of, store};
use crate::place::SchedPlacer;
use crate::room::Room;

const GIB: u64 = 1 << 30;

/// A pass's metrics that keep what each pass told of the oldest queued job.
#[derive(Default)]
struct Told(RefCell<Vec<OldestQueued>>);

impl PassMetrics for Told {
    fn job_placed(&self, _: Duration) {}

    fn store_write_failed(&self) {}

    fn oldest_queued(&self, oldest: OldestQueued) {
        self.0.borrow_mut().push(oldest);
    }
}

/// A placer whose engine knows the hosts `a` and `b`, of 8 cores and 16 GiB each, over job
/// tables on a store clock at 5 s.
struct Rig {
    placer: SchedPlacer,
    tables: Store,
}

impl Rig {
    fn new() -> Self {
        let clock = ManualClock::new(Timestamp::from_millis(0));
        let placer = SchedPlacer::new(Settings::default(), clock);
        let caps = [("arch".to_owned(), "x86_64".to_owned())];
        let resources = Resources::new(8000, 16 * GIB, 0, None).unwrap();
        for name in ["a", "b"] {
            let shape = Shape::new(resources.clone(), caps.clone().into_iter().collect());
            placer.engine().host_up(&host(name), &shape, at(0));
        }
        let tables = Store::new();
        tables.set_ms(5_000);
        Self { placer, tables }
    }

    /// Records the queued job `id` asking for `cpu` millicores and 1 GiB, at `priority`.
    fn submit(&self, id: &str, cpu: u64, priority: i32) -> JobRecord {
        let resources = Resources::new(cpu, GIB, 0, None).unwrap();
        let new = NewJob {
            id: Some(JobId::parse(id).unwrap()),
            spec: spec_of(Needs::Shape(resources), 600),
            priority,
            client: None,
        };
        self.tables.jobs.insert_queued(new).unwrap().record
    }

    /// Records the job `id` as placed on `on`, booking `booked`.
    fn hold(&self, id: &str, on: &str, booked: Booked) -> AllocationRecord {
        self.submit(id, 1000, 0);
        let id = JobId::parse(id).unwrap();
        self.tables.jobs.place(&id, host(on), booked).unwrap().1
    }

    /// A pass over `open`, telling `told`.
    fn pass(&self, open: &BTreeMap<HostId, OpenHost>, told: &Told) -> Vec<JobId> {
        let sinks: (&dyn JobStarts, &dyn PassMetrics) = (&NoStarts, told);
        self.placer
            .place_jobs(&self.tables.jobs, open, sinks)
            .unwrap()
    }

    fn state(&self, id: &str) -> JobState {
        let job = self.tables.jobs.get_job(&JobId::parse(id).unwrap());
        job.unwrap().unwrap().state
    }
}

/// A share of `cpu` millicores and 1 GiB.
fn share(cpu: u64) -> Booked {
    Booked::Shape {
        cpu_millis: cpu,
        memory_bytes: GIB,
        disk_bytes: 0,
        accelerators: 0,
        open_files: 0,
    }
}

/// The offer of a host that books up to `cpu` millicores and 16 GiB.
fn offer(cpu: u64) -> OpenHost {
    let capacity = Capacity {
        cpu_millis: cpu,
        memory_bytes: 16 * GIB,
        disk_bytes: 0,
        accelerators: 0,
        open_files: None,
    };
    OpenHost {
        capacity: Some(capacity),
        ..OpenHost::default()
    }
}

/// Asserts that a pass tells once the wait of the job submitted first, by the store's clock
/// read before it placed anything, though a younger job of a higher priority is first in the
/// queue order, and that both are then placed: the wait told is the 700 s the older job
/// waited, not the 0 a read after the placements would give, nor the younger job's 640 s.
/// Catches a wait read after the pass, from the head of the queue order, or from the placer's
/// clock in place of the store's.
#[test]
fn a_pass_tells_the_wait_of_the_job_submitted_first_before_it_places_it() {
    let rig = Rig::new();
    let old = rig.submit("old", 1000, 0);
    rig.tables.set_ms(65_000);
    rig.submit("young", 1000, 10);
    rig.tables.set_ms(705_000);
    assert_eq!(old.submitted_at, store(5_000));
    let told = Told::default();
    let open = BTreeMap::from([(host("a"), offer(8000))]);
    let placed = rig.pass(&open, &told);
    let ids = ["young", "old"].map(|id| JobId::parse(id).unwrap());
    assert_eq!(placed, ids.to_vec());
    let oldest = OldestQueued {
        waited: Duration::from_secs(700),
        cpu_room: true,
    };
    assert_eq!(told.0.into_inner(), vec![oldest]);
}

/// Asserts that a pass over an empty queue tells nothing, that the read of an empty queue has the
/// store's clock and no oldest job, that a queue with no reading of the store's clock has no
/// oldest job, and that the oldest job of a queue is told once with its wait by the store's clock:
/// a job submitted at 5 s, read at 65 s, waited 60 s, with room on the open host. Catches a zero
/// wait told for an empty queue, a wait measured from a clock read that failed, and one measured
/// from a clock other than the store's.
#[test]
fn nothing_is_told_of_an_empty_queue_or_without_the_stores_clock_and_the_oldest_is_told_once() {
    let rig = Rig::new();
    let open = BTreeMap::from([(host("a"), offer(8000))]);
    let told = Told::default();
    assert!(rig.pass(&open, &told).is_empty());
    assert!(told.0.borrow().is_empty());
    let (now, oldest) = super::read(&rig.tables.jobs, &Tables::default());
    assert!(now.is_some());
    assert!(oldest.is_none());
    let tables = Tables {
        queued: vec![rig.submit("waits", 1000, 0)],
        ..Tables::default()
    };
    assert!(super::oldest_of(&tables, None).is_none());
    rig.tables.set_ms(65_000);
    let (now, oldest) = super::read(&rig.tables.jobs, &tables);
    assert_eq!(now, Some(store(65_000)));
    let oldest = oldest.unwrap();
    assert_eq!(oldest.job(), &JobId::parse("waits").unwrap());
    oldest.told((&open, &[]), None, &told);
    let waited = Duration::from_secs(60);
    let expected = OldestQueued {
        waited,
        cpu_room: true,
    };
    assert_eq!(told.0.into_inner(), vec![expected]);
}

/// Asserts what a pass is told when the walk tested the job against the hosts it judges by their
/// sums: with host `a` booked full by its allocations and a curve that fits, there is room; with a
/// curve that does not fit, host `a`'s booked CPU is not read (it leaves none here, and an empty
/// `a` would leave room, which is not counted either) and host `b`, a flat host with its CPU
/// free, is room; with both hosts judged by their sums and no fit, there is none though no host
/// books anything; with no curve found, the booked CPU of every host decides. Catches a curve host
/// counted by its flat bookings, a flat host left out of the room, and a curve fit that does not
/// count.
#[test]
fn the_room_of_a_curve_host_is_its_sum_and_that_of_any_other_its_booked_cpu() {
    let rig = Rig::new();
    let full: Vec<AllocationRecord> = (0..8)
        .map(|n| rig.hold(&format!("held-{n}"), "a", share(1000)))
        .collect();
    let both = BTreeMap::from([(host("a"), offer(8000)), (host("b"), offer(8000))]);
    let only_a = BTreeMap::from([(host("a"), offer(8000))]);
    let one_core = Needs::Shape(Resources::new(1000, GIB, 0, None).unwrap());
    let room = |open: &BTreeMap<HostId, OpenHost>, live: &[AllocationRecord], curved| {
        let oldest = Oldest {
            waited: Duration::from_secs(9),
            job: JobId::parse("oldest").unwrap(),
            needs: one_core.clone(),
        };
        let told = Told::default();
        oldest.told((open, live), curved, &told);
        let told = told.0.into_inner();
        assert_eq!(told.len(), 1);
        told[0].cpu_room
    };
    let curved = |fits, hosts: &[&str]| {
        Some(OldestRoom {
            fits,
            hosts: hosts.iter().map(|name| host(name)).collect(),
        })
    };
    assert!(room(&only_a, &full, curved(true, &["a"])));
    assert!(!room(&only_a, &[], curved(false, &["a"])));
    assert!(room(&both, &full, curved(false, &["a"])));
    assert!(!room(&both, &[], curved(false, &["a", "b"])));
    assert!(room(&both, &full, None));
    assert!(!room(&only_a, &full, None));
}

/// Asserts that a pass whose open host is booked full on its CPU tells the oldest job's wait
/// with no room, that a pass after a heartbeat that is skipped, nothing having changed since
/// the last pass that ran, tells nothing, and that the tick's next pass tells again. Catches a
/// pass that tells room a full host does not have, and a skipped pass that tells a wait it
/// never read.
#[test]
fn a_full_host_is_told_as_no_room_and_a_skipped_pass_tells_nothing() {
    let rig = Rig::new();
    for n in 0..8 {
        rig.hold(&format!("held-{n}"), "a", share(1000));
    }
    let waits = rig.submit("waits", 1000, 0);
    rig.tables.set_ms(65_000);
    let open = BTreeMap::from([(host("a"), offer(8000))]);
    let told = Told::default();
    assert!(rig.pass(&open, &told).is_empty());
    assert_eq!(rig.state("waits"), JobState::Queued);
    let (hello, tainted) = Default::default();
    let hosts = JobHosts {
        open: &open,
        hello: &hello,
        tainted: &tainted,
        whole: None,
    };
    let sinks: (&dyn JobStarts, &dyn PassMetrics) = (&NoStarts, &told);
    // The first pass's own write of the job's queue status may make one more pass run.
    let mut ran = 0;
    while rig
        .placer
        .place_jobs_if_changed(&rig.tables.jobs, &hosts, sinks)
        .unwrap()
        .is_some()
    {
        ran += 1;
        assert!(ran < 3, "a pass after a heartbeat ran with nothing changed");
    }
    assert_eq!(told.0.borrow().len(), 1 + ran);
    rig.tables.set_ms(125_000);
    assert!(rig.pass(&open, &told).is_empty());
    let last = told.0.into_inner().pop();
    let waited = store(125_000).since(waits.submitted_at);
    assert_eq!(
        last,
        Some(OldestQueued {
            waited,
            cpu_room: false
        })
    );
    assert!(waited > Duration::from_secs(119), "{waited:?}");
}

/// Asserts which hosts have room on their booked CPU for a job: a share fits a host whose
/// bookings leave exactly its CPU and not one whose capacity is a millicore less; a host
/// booked whole has none for a share; a whole-host job has room only on a host that books
/// nothing; and a host with no capacity is never counted. Catches an off-by-one at the
/// capacity, a whole-host booking read as free CPU, and a whole-host job told room on a busy
/// host.
#[test]
fn room_on_the_booked_cpu_is_judged_per_host_at_the_capacity_and_for_the_whole_host() {
    let rig = Rig::new();
    let live: Vec<AllocationRecord> = (0..7)
        .map(|n| rig.hold(&format!("held-{n}"), "a", share(1000)))
        .collect();
    let one_core = Needs::Shape(Resources::new(1000, GIB, 0, None).unwrap());
    let room = |open: &[(&str, OpenHost)], live: &[AllocationRecord], needs: &Needs| {
        let open = open.iter().map(|(name, offer)| (host(name), offer.clone()));
        Room::of(&open.collect(), live).cpu_free_for(needs)
    };
    assert!(room(&[("a", offer(8000))], &live, &one_core));
    assert!(!room(&[("a", offer(7999))], &live, &one_core));
    assert!(!room(&[("a", OpenHost::default())], &[], &one_core));
    assert!(!room(&[("a", offer(8000))], &live, &Needs::WholeHost));
    assert!(room(
        &[("a", offer(8000)), ("b", offer(8000))],
        &live,
        &Needs::WholeHost
    ));
    let whole = rig.hold("whole", "b", Booked::WholeHost);
    assert!(!room(&[("b", offer(8000))], &[whole], &one_core));
}
