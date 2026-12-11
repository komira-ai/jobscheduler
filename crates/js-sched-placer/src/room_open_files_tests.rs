//! What a pass books of the open-file table of a host that reports one (a Mac): each job is
//! charged its ask, else its host's default, it is placed only when its charge fits what the
//! host's budget has left, it waits with the host's refusal named when it does not, and a job
//! that asks for more than one job may hold there is not capable of the host.

use std::collections::BTreeMap;
use std::sync::Mutex;
use std::time::Duration;

use js_caps::HostOpenFiles;
use js_jobs::{Booked, Capacity, JobId, Needs};
use js_types::{HostId, Resources};

use super::tests::Rig;
use super::{OpenHost, Room};
use crate::engine::jobs::{JobStarts, NoStarts, PassMetrics};
use crate::engine::rig::{at, host};

const GIB: u64 = 1 << 30;
/// The open-file budget of the host: half a `kern.maxfiles` of 491520.
const BUDGET: u64 = 245_760;
/// The most one job may hold there.
const PER_JOB: u64 = 65_536;
/// What a job that asks for none is charged: today's share of one of 100 slots.
const DEFAULT: u64 = 2_457;

/// The open-file table of the host.
fn table() -> HostOpenFiles {
    HostOpenFiles::new(BUDGET, PER_JOB, DEFAULT).unwrap()
}

/// The offer of a host of 16 cores and 16 GiB that reports [`table`].
fn mac() -> OpenHost {
    OpenHost {
        capacity: Some(Capacity {
            cpu_millis: 16_000,
            memory_bytes: 16 * GIB,
            disk_bytes: 0,
            accelerators: 0,
            open_files: Some(table().budget()),
        }),
        open_files: Some(table()),
        ..OpenHost::default()
    }
}

/// The hosts a pass is offered: `a`, the Mac of [`mac`].
fn open() -> BTreeMap<HostId, OpenHost> {
    BTreeMap::from([(host("a"), mac())])
}

/// A booking of a tenth of a core and 64 MiB charged `open_files`.
fn charged(open_files: u64) -> Booked {
    Booked::Shape {
        cpu_millis: 100,
        memory_bytes: 64 << 20,
        disk_bytes: 0,
        accelerators: 0,
        open_files,
    }
}

/// The needs of a tenth of a core and 64 MiB that ask for `open_files` (none for 0).
fn asking(open_files: u64) -> Needs {
    let resources = Resources::new(100, 64 << 20, 0, None).unwrap();
    Needs::Shape(resources.with_open_files(open_files))
}

/// The refusals a pass tells its metrics, by host and reason.
#[derive(Default)]
struct Told(Mutex<Vec<(HostId, &'static str)>>);

impl PassMetrics for Told {
    fn job_placed(&self, _: Duration) {}

    fn store_write_failed(&self) {}

    fn refused(&self, host: &HostId, reason: &'static str) {
        self.0.lock().unwrap().push((host.clone(), reason));
    }
}

impl Rig {
    /// A pass over [`open`] that tells `told` its refusals: the jobs it placed.
    fn pass_told(&self, told: &Told) -> Vec<JobId> {
        let starts: (&dyn JobStarts, &dyn PassMetrics) = (&NoStarts, told);
        self.placer
            .place_jobs(&self.tables.jobs, &open(), starts)
            .unwrap()
    }

    /// The open files the live allocations of the host `a` are charged together.
    fn charged_on_a(&self) -> u64 {
        let live = self.tables.jobs.live_allocations().unwrap();
        live.iter()
            .filter(|allocation| allocation.host == host("a"))
            .map(|allocation| match allocation.booked {
                Booked::Shape { open_files, .. } => open_files,
                Booked::WholeHost => 0,
            })
            .sum()
    }

    /// What the allocation of `id` is charged of its host's open files.
    fn charge_of(&self, id: &str) -> u64 {
        let id = JobId::parse(id).unwrap();
        let allocation = self.tables.jobs.get_allocation(&id).unwrap().unwrap();
        match allocation.booked {
            Booked::Shape { open_files, .. } => open_files,
            Booked::WholeHost => panic!("a share books a share"),
        }
    }
}

/// Asserts that on a host whose budget is 245760, with ten small jobs running charged 2457
/// each, a job that asks for 16384 open files is placed and its allocation is charged 16384,
/// the charge its host's agent limits it to; and that a job that asks for none is charged the
/// host's default. Catches a job held to an equal per-slot share whatever it asks, which could
/// never run a job that needs more than the share.
#[test]
fn a_job_that_asks_for_more_than_a_share_is_placed_and_charged_its_ask() {
    let rig = Rig::with_cores(16_000);
    for n in 0..10 {
        rig.hold(&format!("small-{n}"), "a", charged(DEFAULT));
    }
    rig.measure("a", 0);
    rig.tables.submit_with("big", asking(16_384), 600);
    rig.tables.submit_with("plain", asking(0), 600);
    let told = Told::default();
    assert_eq!(rig.pass_told(&told).len(), 2);
    assert_eq!(rig.charge_of("big"), 16_384);
    assert_eq!(rig.charge_of("plain"), DEFAULT);
    assert_eq!(rig.charged_on_a(), 11 * DEFAULT + 16_384);
}

/// Asserts that a job that needs 20640 open files at once (10240 files and 10400 held
/// connections) and asks for exactly that is placed beside ten small jobs and charged 20640,
/// more than eight times the default share and under the per-job ceiling of 65536. Catches an
/// ask held to a power of two, to the default, or to any ceiling below the host's own.
#[test]
fn a_job_that_asks_for_twenty_thousand_open_files_is_charged_them() {
    let rig = Rig::with_cores(16_000);
    for n in 0..10 {
        rig.hold(&format!("small-{n}"), "a", charged(DEFAULT));
    }
    rig.measure("a", 0);
    rig.tables.submit_with("check", asking(20_640), 600);
    assert_eq!(rig.pass_told(&Told::default()).len(), 1);
    assert_eq!(rig.charge_of("check"), 20_640);
    assert_eq!(rig.charged_on_a(), 10 * DEFAULT + 20_640);
}

/// Asserts that when the charges running on the host leave 16383 open files of its budget, a
/// job that asks for 16384 is not placed: it stays queued and the pass tells the host's
/// refusal as `booked-open-files`, and, as a job that waits for memory does, it holds the host,
/// so a job queued behind it that would fit waits too; and that on a host with the same 16383
/// left a job that asks for exactly that is placed, bringing the charges to the budget and no
/// further. Catches a host overbooked by one file, a job that waits for open files with no
/// reason given, and a big ask passed over for ever by smaller jobs queued after it.
#[test]
fn asks_past_the_budget_wait_with_the_open_files_named() {
    let rig = Rig::with_cores(16_000);
    rig.hold("held", "a", charged(BUDGET - 16_383));
    rig.measure("a", 0);
    rig.tables.submit_with("late", asking(16_384), 600);
    let told = Told::default();
    assert!(rig.pass_told(&told).is_empty());
    assert!(rig.queued("late"));
    let said = told.0.lock().unwrap().clone();
    assert!(said.contains(&(host("a"), "booked-open-files")), "{said:?}");
    rig.tables.submit_with("behind", asking(16_383), 600);
    assert!(rig.pass_told(&Told::default()).is_empty());
    assert!(rig.queued("late"));
    assert!(rig.queued("behind"));
    assert_eq!(rig.charged_on_a(), BUDGET - 16_383);

    let rig = Rig::with_cores(16_000);
    rig.hold("held", "a", charged(BUDGET - 16_383));
    rig.measure("a", 0);
    rig.tables.submit_with("exact", asking(16_383), 600);
    let placed = rig.pass_told(&Told::default());
    assert_eq!(placed, vec![JobId::parse("exact").unwrap()]);
    assert_eq!(rig.charge_of("exact"), 16_383);
    assert_eq!(rig.charged_on_a(), BUDGET);
}

/// Asserts that the ledger names a host full by open files with what its allocations are
/// charged, the job's charge there (its ask, else the host's default) and the host's budget:
/// a share of one file more than is left is refused as `booked-open-files`, a share of exactly
/// what is left is not, and a whole host, a host with no open-file budget and one the ledger
/// does not know have no open-file refusal. Catches a host full by open files refused with
/// nothing said, a refusal that counts the ask where the host charges its default, and a whole
/// host refused for the open files it books none of.
#[test]
fn a_host_full_by_open_files_has_a_booked_open_files_refusal_and_no_other_does() {
    let rig = Rig::with_cores(16_000);
    let held = rig.hold("held", "a", charged(BUDGET - 2_000));
    let open = BTreeMap::from([(host("a"), mac()), (host("b"), OpenHost::default())]);
    let room = Room::of(&open, std::slice::from_ref(&held));
    let refused = |new| js_sched::Refusal {
        kind: js_sched::RefusalKind::BookedOpenFiles,
        counted: BUDGET - 2_000,
        new,
        limit: BUDGET,
        measured_cpu_millis: None,
        terms: None,
    };
    let a = host("a");
    assert_eq!(
        room.open_files_refusal(&a, charged(2_001)),
        Some(refused(2_001))
    );
    assert_eq!(room.open_files_refusal(&a, charged(2_000)), None);
    assert_eq!(
        room.open_files_refusal(&a, charged(0)),
        Some(refused(DEFAULT))
    );
    assert_eq!(room.full_refusal(&a, charged(2_001)), Some(refused(2_001)));
    assert_eq!(room.open_files_refusal(&a, Booked::WholeHost), None);
    assert_eq!(room.open_files_refusal(&host("b"), charged(u64::MAX)), None);
    assert_eq!(room.open_files_refusal(&host("c"), charged(u64::MAX)), None);
}

/// Asserts that a job that asks for more open files than one job may hold on the only host
/// offered is not capable of it (the walk names it waiting with no capable host), and one that
/// asks for exactly that much is. Catches a job queued as if a host could free room for it,
/// which none ever can.
#[test]
fn a_job_that_asks_for_more_than_one_job_may_hold_has_no_capable_host() {
    let rig = Rig::with_cores(16_000);
    rig.measure("a", 0);
    let over = rig.tables.submit_with("over", asking(PER_JOB + 1), 600);
    let most = rig.tables.submit_with("most", asking(PER_JOB), 600);
    let (decided, waiting) = rig.placer.engine().walk_jobs(&[over], &open(), at(10_000));
    assert!(decided.is_empty());
    assert_eq!(waiting, vec![(JobId::parse("over").unwrap(), false)]);
    let (decided, _) = rig.placer.engine().walk_jobs(&[most], &open(), at(10_000));
    assert_eq!(decided.len(), 1);
}

/// Asserts that over passes of jobs of many asks (none, small, large, the most one job may
/// hold), the open files the host's live allocations are charged never pass its budget, and
/// that the passes place the jobs in queue order until the first whose charge does not fit what
/// the budget has left: the twelve ahead of it are placed, their charges summed exactly, and it
/// waits holding the host, so none behind it is placed. Catches a walk that books a pass's
/// placements against the charges it read and not against what it placed since, which
/// overbooks within one pass, and a walk that stops placing while the next job still fits.
#[test]
fn the_charges_on_a_host_never_pass_its_budget() {
    let rig = Rig::with_cores(16_000);
    rig.measure("a", 0);
    let asks = [
        0, 16_384, PER_JOB, 300, 0, 40_000, PER_JOB, 1_000, 0, 20_000,
    ];
    let jobs: Vec<u64> = asks.iter().copied().cycle().take(40).collect();
    for (n, ask) in jobs.iter().enumerate() {
        rig.tables
            .submit_with(&format!("j{n:02}"), asking(*ask), 600);
    }
    let mut placed = 0;
    for _ in 0..4 {
        placed += rig.pass_told(&Told::default()).len();
        assert!(rig.charged_on_a() <= BUDGET, "{}", rig.charged_on_a());
    }
    let charge = |ask: u64| if ask == 0 { DEFAULT } else { ask };
    let ahead: u64 = jobs[..12].iter().map(|ask| charge(*ask)).sum();
    assert_eq!(placed, 12);
    assert_eq!(rig.charged_on_a(), ahead);
    assert!(charge(jobs[12]) > BUDGET - ahead);
    for n in 0..40 {
        assert_eq!(rig.queued(&format!("j{n:02}")), n >= 12, "j{n:02}");
    }
}
