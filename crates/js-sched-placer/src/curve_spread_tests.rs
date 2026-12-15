//! Five equal hosts under `--placement-curves on`, both curves judged, fed a steady stream of two
//! classes pass after pass: does a class that holds much memory and little CPU spread over the
//! hosts, or pile on one of them while its cores idle? Farm time is the test's own: each second
//! the jobs that ran their time end, every [`READ_EVERY_S`] seconds each host reads the CPU and
//! the memory its jobs used, and every [`PASS_EVERY_S`] seconds new jobs arrive and one pass walks
//! the queue; each job it places starts at once.
//!
//! Two classes are taught 24 runs that each record both series, flat:
//! - `big` uses a quarter core and holds 40 GiB for 100 s (a compile of a large binary);
//! - `small` uses 4 cores and holds 1 GiB for 20 s.
//!
//! A host has 88 cores (96 800 m under the default slack) and 219 119 MiB, which its agent
//! reports as the cap of its jobs, so its memory is judged by curve.

use std::collections::BTreeMap;

use js_jobs::{AllocationId, Booked, Capacity, JobId, JobRecord};
use js_types::HostId;
use js_types::sched::LeaseId;
use js_types::sched::usage::NodeLoad;

use super::LiveJob;
use super::burst_tests::slack;
use super::tests::NOW_MS;
use crate::curves::CurveSettings;
use crate::engine::Engine;
use crate::engine::jobs::OpenHost;
use crate::engine::rig::{Tables, at, capped_shape, host};
use crate::room::Room;
use crate::sizes::curve_rig::{queued_of, teach_both};
use crate::sizes::{JobSizes, class_name};

const MIB: u64 = 1 << 20;

/// The memory of a host of the farm, and of the room's capacity for it.
const MEMORY: u64 = 219_119 * MIB;

/// The cores of a host, in millicores.
const CORES: u64 = 88_000;

/// The hosts, in the walk's order.
const HOSTS: [&str; 5] = ["a", "b", "c", "d", "e"];

/// Seconds between two passes.
const PASS_EVERY_S: u64 = 2;

/// Seconds between two readings of a host.
const READ_EVERY_S: u64 = 5;

/// Seconds the stream runs.
const HORIZON_S: u64 = 600;

/// A `big` job arrives every this many seconds.
const BIG_EVERY_S: u64 = 2;

/// `small` jobs that arrive at each pass.
const SMALL_PER_PASS: usize = 6;

/// A class of the stream: its name, the sixteenths of a core it uses, the MiB it holds and the
/// seconds it runs.
struct Class {
    name: &'static str,
    sixteenths: u16,
    mib: u32,
    run_s: u64,
}

const BIG: Class = Class {
    name: "big",
    sixteenths: 4,
    mib: 40_960,
    run_s: 100,
};

const SMALL: Class = Class {
    name: "small",
    sixteenths: 64,
    mib: 1_024,
    run_s: 20,
};

impl Class {
    /// The millicores a job of the class uses while it runs.
    fn millis(&self) -> u64 {
        u64::from(self.sixteenths) * 1000 / 16
    }

    /// The bytes a job of the class holds while it runs.
    fn bytes(&self) -> u64 {
        u64::from(self.mib) * MIB
    }
}

/// A running job: its class, its host and the second it started.
struct Running {
    class: &'static Class,
    on: HostId,
    start_s: u64,
}

/// What the stream showed of one host: the jobs of each class placed there, the CPU its jobs
/// used summed over every second (millicore-seconds), and the most memory its jobs held at once.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
struct Host {
    big: usize,
    small: usize,
    cpu_used: u64,
    held_most: u64,
}

/// An engine under `--placement-curves on` at the default slack over the [`HOSTS`], each of 88
/// cores and [`MEMORY`] capped, with both classes taught.
fn farm(tables: &Tables) -> Engine {
    let mut engine = Engine::build(slack(100), at(0)).with_curve_settings(CurveSettings::default());
    for name in HOSTS {
        engine.host_up(&host(name), &capped_shape(CORES, MEMORY), at(0));
    }
    for class in [&BIG, &SMALL] {
        let shape = (
            class.sixteenths,
            class.mib,
            usize::try_from(class.run_s).unwrap(),
        );
        teach_both(engine.sizes(), tables, (class.name, 24), shape);
    }
    engine
}

/// A reading numbered `seq` of a host whose CPU counter stands at `cpu_usec`, whose jobs hold
/// `held` bytes and whose leases `covered` ran the whole window since the reading before.
fn reading(seq: u64, (cpu_usec, held): (u64, u64), covered: Vec<LeaseId>) -> NodeLoad {
    NodeLoad {
        seq,
        covered,
        mono_usec: seq * READ_EVERY_S * 1_000_000,
        cpu_usage_usec: cpu_usec,
        memory_working_set_bytes: held,
        ..NodeLoad::default()
    }
}

/// Holds `job` of `record`, placed on `on` with `booked` at `start_ms`, as the pass after its
/// placement reads it from the job table: of its class for both curves and for the mean memory
/// charge (as `read_live_curve` records a job that left its memory at 0), started at once.
fn started(
    engine: &mut Engine,
    (job, record): (&JobId, &JobRecord),
    (on, booked): (&HostId, Booked),
    start_ms: u64,
) {
    let Booked::Shape {
        cpu_millis,
        memory_bytes,
        ..
    } = booked
    else {
        panic!("a job of the stream books a share");
    };
    let mut bits = [0u8; 16];
    let bytes = job.as_str().as_bytes();
    bits[..bytes.len()].copy_from_slice(bytes);
    let held = LiveJob {
        allocation: AllocationId::from_bits(bits),
        host: on.clone(),
        flat_millis: cpu_millis,
        memory_bytes,
        key: Some(JobSizes::key_of(record)),
        kind: None,
        memory_key: Some(JobSizes::key_of(record)),
        memory_class: Some(class_name(record)),
        mean_keys: Some(JobSizes::mean_keys_of(record)),
        started_ms: Some(start_ms),
    };
    engine.book.live.insert(job.clone(), held);
}

/// Runs the stream for [`HORIZON_S`] seconds from [`NOW_MS`]: per host, what it showed.
fn stream((big_every_s, small_per_pass): (u64, usize)) -> BTreeMap<HostId, Host> {
    let tables = Tables::new();
    let mut engine = farm(&tables);
    let hosts: Vec<HostId> = HOSTS.iter().map(|name| host(name)).collect();
    let capacity = Capacity {
        cpu_millis: CORES,
        memory_bytes: MEMORY,
        disk_bytes: 0,
        accelerators: 0,
        open_files: None,
    };
    let offer = OpenHost {
        capacity: Some(capacity),
        ..OpenHost::default()
    };
    let open: BTreeMap<HostId, OpenHost> =
        hosts.iter().map(|on| (on.clone(), offer.clone())).collect();
    let mut queue: Vec<JobRecord> = Vec::new();
    let mut classes: BTreeMap<JobId, (&'static Class, JobRecord)> = BTreeMap::new();
    let mut running: BTreeMap<JobId, (Running, Booked)> = BTreeMap::new();
    let mut shown: BTreeMap<HostId, Host> = hosts
        .iter()
        .map(|on| (on.clone(), Host::default()))
        .collect();
    let mut counter: BTreeMap<HostId, u64> = hosts.iter().map(|on| (on.clone(), 0)).collect();
    let first_s = NOW_MS / 1000;
    let mut seq = 1;
    let mut arrived = 0;
    for on in &hosts {
        engine.heard(
            on,
            Some(&reading(seq, (0, 0), Vec::new())),
            at(NOW_MS - READ_EVERY_S * 1000),
        );
    }
    for now_s in first_s..first_s + HORIZON_S {
        let now_ms = now_s * 1000;
        let since = now_s - first_s;
        let ended: Vec<JobId> = running
            .iter()
            .filter(|(_, (job, _))| now_s - job.start_s >= job.class.run_s)
            .map(|(id, _)| id.clone())
            .collect();
        for id in ended {
            running.remove(&id);
            engine.book.live.remove(&id);
            engine.job_failed(&id);
        }
        if since.is_multiple_of(READ_EVERY_S) {
            seq += 1;
            for on in &hosts {
                let held = held_on(&running, on);
                let whole = running.iter().filter(|(_, (job, _))| {
                    (job.on == *on) & (job.start_s + READ_EVERY_S <= now_s)
                });
                let covered = whole.filter_map(|(id, _)| engine.job_lease(id)).collect();
                let read = reading(seq, (counter[on], held), covered);
                engine.heard(on, Some(&read), at(now_ms));
            }
        }
        if since.is_multiple_of(PASS_EVERY_S) {
            let mut arrivals: Vec<&'static Class> = vec![&SMALL; small_per_pass];
            if since.is_multiple_of(big_every_s) {
                arrivals.insert(0, &BIG);
            }
            for class in arrivals {
                let id = format!("{}-{arrived:05}", class.name);
                arrived += 1;
                let job = queued_of(&tables, &id, class.name);
                classes.insert(job.id.clone(), (class, job.clone()));
                queue.push(job);
            }
            let mut room = Room::of(&open, &[]);
            for (job, booked) in running.values() {
                room.add(&job.on, *booked);
            }
            engine.set_room(room);
            for on in &hosts {
                engine.heard(on, None, at(now_ms));
            }
            let (decided, _) = engine.walk_jobs(&queue, &open, at(now_ms));
            for (id, on, booked, _) in decided {
                let (class, record) = &classes[&id];
                started(&mut engine, (&id, record), (&on, booked), now_ms);
                let host = shown.get_mut(&on).unwrap();
                if class.name == BIG.name {
                    host.big += 1;
                } else {
                    host.small += 1;
                }
                let job = Running {
                    class,
                    on,
                    start_s: now_s,
                };
                running.insert(id, (job, booked));
            }
            queue.retain(|job| !running.contains_key(&job.id));
        }
        for on in &hosts {
            let used = used_on(&running, on);
            let host = shown.get_mut(on).unwrap();
            host.cpu_used += used;
            host.held_most = host.held_most.max(held_on(&running, on));
            *counter.get_mut(on).unwrap() += used * 1000;
        }
    }
    shown
}

/// The millicores the jobs of `running` on `on` use.
fn used_on(running: &BTreeMap<JobId, (Running, Booked)>, on: &HostId) -> u64 {
    let on_host = running.values().filter(|(job, _)| job.on == *on);
    on_host.map(|(job, _)| job.class.millis()).sum()
}

/// The bytes the jobs of `running` on `on` hold.
fn held_on(running: &BTreeMap<JobId, (Running, Booked)>, on: &HostId) -> u64 {
    let on_host = running.values().filter(|(job, _)| job.on == *on);
    on_host.map(|(job, _)| job.class.bytes()).sum()
}

/// Asserts that a stream of `big` jobs (a quarter core, 40 GiB) among `small` ones (4 cores,
/// 1 GiB) spreads over five equal hosts: no host takes more than half again the mean of the `big`
/// jobs, and no host's cores do less than three quarters of the mean work; and that no host's
/// jobs ever hold more than its memory. The `big` jobs come faster than the hosts' memory frees,
/// so one of them always waits for memory: the host it waits for must still take `small` jobs.
#[test]
fn a_class_that_holds_much_memory_spreads_over_equal_hosts_and_leaves_no_host_idle() {
    let shown = stream((BIG_EVERY_S, SMALL_PER_PASS));
    let big: usize = shown.values().map(|host| host.big).sum();
    let cpu: u64 = shown.values().map(|host| host.cpu_used).sum();
    let hosts = u64::try_from(HOSTS.len()).unwrap();
    for (on, host) in &shown {
        assert!(host.held_most <= MEMORY, "{on}: {shown:?}");
        let most_big = u64::try_from(big).unwrap() * 3 / (2 * hosts);
        assert!(
            u64::try_from(host.big).unwrap() <= most_big,
            "{on}: {shown:?}"
        );
        assert!(host.cpu_used * 4 >= cpu * 3 / hosts, "{on}: {shown:?}");
    }
}
