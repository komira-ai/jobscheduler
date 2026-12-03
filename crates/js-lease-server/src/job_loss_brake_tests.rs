//! The brake on mass absence, alone, over the job tables: the rule's counting, the first way
//! of losing a job held or not by it, and an operator's settlement of one host by name.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};

use js_jobs::{AllocationStep, EndReason, JobId, JobSpec, JobState, NodeHello};
use js_types::{HostId, RetryPolicy};

use super::{AbsentPass, Observe, RowRead, Seen, Settlement, brakes, lose_absent, settle_absent};
use crate::agent_api::job_rig::{BOOKED, placed, spec, tables};
use crate::job_store::ServerJobs;
use crate::metrics::{NoMetrics, Recorder};

/// A provider whose reading of each host the test sets: present unless set.
#[derive(Default)]
struct Provider(Mutex<BTreeMap<String, Result<Seen, String>>>);

impl Provider {
    /// Reads each of `hosts` as `seen`.
    fn read(&self, hosts: &[HostId], seen: Seen) {
        let mut reads = self.0.lock().unwrap();
        for host in hosts {
            reads.insert(host.as_str().to_owned(), Ok(seen));
        }
    }
}

impl Observe for Provider {
    fn observe(&self, host: &HostId, _: &RowRead) -> Result<Seen, String> {
        let read = self.0.lock().unwrap().get(host.as_str()).cloned();
        read.unwrap_or(Ok(Seen::Present))
    }
}

/// The spec of the tests' jobs: a retry policy of one attempt, the opt-out of the farm's
/// default requeue, so a job whose host is settled is lost rather than queued again.
fn once() -> JobSpec {
    let one = RetryPolicy {
        max_attempts: 1,
        initial_backoff: None,
        max_backoff: None,
    };
    JobSpec {
        retry: Some(one),
        ..spec()
    }
}

/// `count` hosts, `host-0` to `host-<count - 1>`, each holding one placed job named after it,
/// over fresh job tables: the tables, the hosts and their jobs, in the same order.
fn farm(count: usize) -> (ServerJobs, Vec<HostId>, Vec<JobId>) {
    let (_, jobs) = tables();
    let mut hosts = Vec::new();
    let mut ids = Vec::new();
    for at in 0..count {
        let host = format!("host-{at}");
        let job = placed(&jobs, &format!("job-{at}"), &host, once(), BOOKED).0;
        hosts.push(HostId::new(&host).unwrap());
        ids.push(job.id);
    }
    (jobs, hosts, ids)
}

/// The jobs of `ids` that are lost with their allocation freed for the host's absence, and
/// asserts that every other is placed with its allocation booked.
fn lost_of(jobs: &ServerJobs, ids: &[JobId]) -> Vec<JobId> {
    let mut lost = Vec::new();
    for id in ids {
        let job = jobs.get_job(id).unwrap().unwrap();
        let allocation = jobs.get_allocation(id).unwrap().unwrap();
        match job.state {
            JobState::Lost => {
                assert_eq!(allocation.step, AllocationStep::Freed);
                assert_eq!(allocation.end_reason, Some(EndReason::HostAbsent));
                lost.push(id.clone());
            }
            state => {
                assert_eq!(
                    (state, allocation.step),
                    (JobState::Placed, AllocationStep::Booked),
                    "{id}"
                );
            }
        }
    }
    lost
}

// The rule at its boundaries. One absent host is never held, whatever the farm (a farm of one
// host is never held); two or more are held only when they are more than half of the hosts
// that hold an allocation: of two hosts both, of ten six, never five. Catches a rule that
// holds one host, one that holds exactly half, and one that lets most hosts through.
#[test]
fn the_brake_holds_more_than_one_host_and_more_than_half() {
    let cases = [
        ((0, 0), false),
        ((0, 10), false),
        ((1, 1), false),
        ((1, 2), false),
        ((1, 10), false),
        ((2, 2), true),
        ((2, 3), true),
        ((2, 4), false),
        ((3, 4), true),
        ((5, 10), false),
        ((6, 10), true),
        ((10, 10), true),
    ];
    for ((absent, holding), held) in cases {
        assert_eq!(brakes(absent, holding), held, "{absent} of {holding}");
    }
}

// Ten hosts hold allocations and every row reads absent: nothing is ended or freed, the ten
// hosts are named as held, the pass is counted and the gauge is ten; a second pass holds them
// again and is counted again. Catches a brake that ends some hosts before it counts, one that
// counts nothing, and one that holds only the first pass.
#[test]
fn ten_of_ten_absent_ends_nothing_and_counts_the_pass() {
    let (jobs, hosts, ids) = farm(10);
    let provider = Provider::default();
    provider.read(&hosts, Seen::Absent);
    let recorder = Recorder::default();
    let held = AbsentPass {
        lost: Vec::new(),
        braked: hosts.clone(),
    };
    assert_eq!(lose_absent(&jobs, &provider, &recorder).unwrap(), held);
    assert_eq!(lost_of(&jobs, &ids), Vec::<JobId>::new());
    assert_eq!(recorder.absent_brakes(), (1, 10));
    assert_eq!(lose_absent(&jobs, &provider, &recorder).unwrap(), held);
    assert_eq!(recorder.absent_brakes(), (2, 10));
    assert_eq!(lost_of(&jobs, &ids), Vec::<JobId>::new());
}

// One of ten hosts reads absent: its job is lost and its allocation freed, once; the other
// nine keep theirs, and the brake neither counts nor shows. The next pass finds nothing to
// settle. Catches a brake that holds a single absent host among many (the case the
// settlement exists for), and one that settles a host twice.
#[test]
fn one_of_ten_absent_is_ended_once() {
    let (jobs, hosts, ids) = farm(10);
    let provider = Provider::default();
    provider.read(&hosts[3..4], Seen::Absent);
    let recorder = Recorder::default();
    let settled = lose_absent(&jobs, &provider, &recorder).unwrap();
    assert_eq!(settled.lost, [ids[3].clone()]);
    assert_eq!(settled.braked, Vec::<HostId>::new());
    assert_eq!(lost_of(&jobs, &ids), [ids[3].clone()]);
    assert_eq!(recorder.absent_brakes(), (0, 0));
    assert_eq!(
        lose_absent(&jobs, &provider, &recorder).unwrap(),
        AbsentPass::default()
    );
    assert_eq!(lost_of(&jobs, &ids), [ids[3].clone()]);
}

// Six of ten hosts read absent: nothing is ended and the six are held. Then the rows of five
// of them come back: one of ten is absent, so the next pass ends that host's job, and the
// gauge goes back to 0 while the counter keeps the one held pass. Catches a brake that does
// not release when rows come back, one whose gauge stays set after it released, and a release
// that ends the hosts whose rows came back.
#[test]
fn six_of_ten_absent_are_held_until_five_rows_come_back() {
    let (jobs, hosts, ids) = farm(10);
    let provider = Provider::default();
    provider.read(&hosts[..6], Seen::Absent);
    let recorder = Recorder::default();
    let settled = lose_absent(&jobs, &provider, &recorder).unwrap();
    assert_eq!(settled.lost, Vec::<JobId>::new());
    assert_eq!(settled.braked, hosts[..6]);
    assert_eq!(lost_of(&jobs, &ids), Vec::<JobId>::new());
    assert_eq!(recorder.absent_brakes(), (1, 6));

    provider.read(&hosts[..5], Seen::Present);
    let settled = lose_absent(&jobs, &provider, &recorder).unwrap();
    assert_eq!(settled.lost, [ids[5].clone()]);
    assert_eq!(settled.braked, Vec::<HostId>::new());
    assert_eq!(lost_of(&jobs, &ids), [ids[5].clone()]);
    assert_eq!(recorder.absent_brakes(), (1, 0));
}

// A host whose read failed, or that the provider cannot say of, holds an allocation and is
// counted among the hosts, but not among the absent ones: two absent of four (two unknown) is
// exactly half and is settled; three absent of four is held. Catches a rule that leaves the
// hosts read unknown out of the count, which would hold a farm that is mostly healthy.
#[test]
fn hosts_read_unknown_count_among_the_hosts_but_not_the_absent() {
    let (jobs, hosts, ids) = farm(4);
    let provider = Provider::default();
    provider.read(&hosts[..2], Seen::Absent);
    provider.read(&hosts[2..3], Seen::Unknown);
    provider
        .0
        .lock()
        .unwrap()
        .insert("host-3".to_owned(), Err("failed".to_owned()));
    let settled = lose_absent(&jobs, &provider, &NoMetrics).unwrap();
    assert_eq!(settled.lost, ids[..2]);
    assert_eq!(settled.braked, Vec::<HostId>::new());

    let (jobs, hosts, ids) = farm(4);
    provider.read(&hosts[..3], Seen::Absent);
    let settled = lose_absent(&jobs, &provider, &NoMetrics).unwrap();
    assert_eq!(settled.braked, hosts[..3]);
    assert_eq!(lost_of(&jobs, &ids), Vec::<JobId>::new());
}

/// A hello of `host` written to `jobs`, as an agent's writes the host's row.
fn hello(jobs: &ServerJobs, host: &HostId) {
    let hello = NodeHello {
        session: None,
        pool: "burst".to_owned(),
        claim: None,
        shape: None,
        labels: BTreeMap::new(),
        phase: js_agent_wire::Phase::Serving,
        agent_process: None,
        agent_version: None,
        swap_bytes: None,
        agent_start_secs: None,
        silence_limit_ms: None,
    };
    jobs.hello_node(host, &hello).unwrap();
}

// An operator's settlement of one host by name, whatever the brake reads: a host with no row
// has its job lost and its allocation freed, the loss counted; settling it again finds nothing
// held; a host with a row is present and nothing of it is written; a name no host holds work
// under is nothing held. Catches a settlement that ends a present host's jobs, one that
// answers a settled host as if it settled it again, and one that ends the other hosts' jobs.
#[test]
fn an_operator_settles_one_absent_host_and_never_a_present_one() {
    let (jobs, hosts, ids) = farm(3);
    hello(&jobs, &hosts[1]);
    let recorder = Recorder::default();
    assert_eq!(
        settle_absent(&jobs, &hosts[0], &recorder).unwrap(),
        Settlement::Lost(vec![ids[0].clone()])
    );
    assert_eq!(lost_of(&jobs, &ids), [ids[0].clone()]);
    assert_eq!(
        settle_absent(&jobs, &hosts[0], &recorder).unwrap(),
        Settlement::NothingHeld
    );
    assert_eq!(
        settle_absent(&jobs, &hosts[1], &recorder).unwrap(),
        Settlement::Present
    );
    let stranger = HostId::new("host-none").unwrap();
    assert_eq!(
        settle_absent(&jobs, &stranger, &recorder).unwrap(),
        Settlement::NothingHeld
    );
    assert_eq!(lost_of(&jobs, &ids), [ids[0].clone()]);
    assert_eq!(recorder.absent_brakes(), (0, 0));
    let text = crate::metrics::rendered(&recorder);
    assert!(text.contains("\njs_jobs_lost_total 1\n"), "{text}");
}

// An operator's settlement whose host says hello between the read of its row and the first
// commit: the commit checks the row still absent, so it conflicts, nothing of the host is
// written, and the settlement answers the moved row. Catches a settlement whose commits do
// not check the row.
#[test]
fn an_operator_settlement_that_meets_a_hello_ends_nothing() {
    let (store, jobs) = tables();
    let job = placed(&jobs, "job-a", "host-a", spec(), BOOKED).0;
    let host = HostId::new("host-a").unwrap();
    let dynamic: Arc<dyn js_state::Store> = store.inner();
    let other =
        js_jobs::JobStore::new(Arc::new(dynamic), crate::job_store::ServerIds::random()).unwrap();
    let returning = host.clone();
    store.before_next(move || hello(&other, &returning));
    let moved = settle_absent(&jobs, &host, &NoMetrics).unwrap_err();
    assert!(
        matches!(moved, js_jobs::JobStoreError::NodeMoved { .. }),
        "{moved:?}"
    );
    assert_eq!(
        lost_of(&jobs, std::slice::from_ref(&job.id)),
        Vec::<JobId>::new()
    );
}

// An operator's settlement whose read of the host's allocations fails, after the read of its
// row found none: the error is the store's, and the host's job keeps its state. Catches a
// settlement that answers a failed read as nothing held, or settles on what it did not read.
#[test]
fn an_operator_settlement_whose_read_fails_ends_nothing() {
    let (store, jobs) = tables();
    let job = placed(&jobs, "job-a", "host-a", spec(), BOOKED).0;
    store.fail_read_after(1);
    let host = HostId::new("host-a").unwrap();
    let failed = settle_absent(&jobs, &host, &NoMetrics).unwrap_err();
    assert!(
        !matches!(failed, js_jobs::JobStoreError::NodeMoved { .. }),
        "{failed:?}"
    );
    assert_eq!(
        lost_of(&jobs, std::slice::from_ref(&job.id)),
        Vec::<JobId>::new()
    );
}
