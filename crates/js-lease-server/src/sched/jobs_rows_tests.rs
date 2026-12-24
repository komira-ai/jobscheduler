//! The hosts a pass offers, read from the job store ([`Agents::offered`]) and the bindings the
//! store holds ([`BindingStore::scan_stored`]), over a fake store: every reason a host with a
//! row, a host the registry holds, or both, is or is not offered. Every clock is manual;
//! nothing sleeps.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;
use std::time::Duration;

use js_agent_wire::{HeldRun, HeldState, LOAD_ADMISSION_CAPABILITY, Phase, Taint};
use js_jobs::interfere::{INJECTED, Interfere, Read};
use js_jobs::{Capacity, JobId, NodeHello, NodeRow, NodeState, ScaleMark, StartStreak};
use js_registry::{Credential, HostState};
use js_sched_placer::place::SchedPlacer;
use js_state::fake::{Fake, Flaw};
use js_state::{Cond, ManualClock as StoreClock, Store, Txn};
use js_testkit::dir::TestDir;
use js_types::cordon::Asker;
use js_types::{CordonHolder, ManualClock, Resources, Shape, Timestamp};
use serde_json::json;

use super::tests::{booked, host, on_the_machine, shape};
use crate::agent_api::job_rig::placed;
use crate::agents::{Agents, assemble_placed};
use crate::clock::SharedClock;
use crate::job_store::{ServerIds, ServerJobs};
use crate::sched::engine_rig::{GIB, T0, hello_of, pool};
use crate::sched::rank::STATIC;
use crate::sched::wiring_tests::{JOIN, config_of, scratch};

/// A server over a fake store: its agent side (the registry holds no host yet), its placer,
/// the store and the job tables over it.
struct World {
    agents: Agents,
    clock: ManualClock,
    placer: Arc<SchedPlacer>,
    store: Arc<Interfere<Fake>>,
    jobs: Arc<ServerJobs>,
    _dir: TestDir,
}

/// A server named `name` of a pool of up to twelve machines, placing with `js-sched`. It keeps
/// its host bindings in the store when `bindings_in_store`, and then ranks only the hosts of
/// the `static` provider.
fn world(name: &str, bindings_in_store: bool) -> World {
    let dir = scratch(name);
    let config = config_of(
        dir.path(),
        &pool(12, 8000, "memory_schedulable_percent = 90"),
        &["--placement", "js-sched"],
    );
    let manual = ManualClock::new(Timestamp::from_millis(T0));
    let clock = SharedClock::new(manual.clone());
    let assembled = assemble_placed(
        config.agents,
        config.usage,
        &clock,
        &config.state_file,
        None,
    );
    let (agents, placer) = assembled.unwrap();
    let agents = Arc::try_unwrap(agents).ok().unwrap();
    let store = Arc::new(Interfere::new(Fake::with_flaw(
        Arc::new(StoreClock::default()),
        Flaw::None,
    )));
    let dynamic: Arc<dyn Store> = store.clone();
    let jobs = js_jobs::JobStore::new(Arc::new(Arc::clone(&dynamic)), ServerIds::random());
    let jobs = Arc::new(jobs.unwrap());
    let agents = match bindings_in_store {
        true => agents.kept_in(dynamic),
        false => agents,
    };
    let mut agents = agents.with_jobs(Arc::clone(&jobs));
    agents.providers = vec![STATIC];
    World {
        agents,
        clock: manual,
        placer,
        store,
        jobs,
        _dir: dir,
    }
}

impl World {
    /// `host` says hello to the registry (past the route, so no row is written).
    fn register(&self, host: &str) {
        let hello = hello_of(host, 16_000, 32 * GIB);
        let welcome = self
            .agents
            .registry
            .hello(&hello, &Credential::of_token(JOIN));
        welcome.unwrap();
    }

    /// The row of `host` as another server's hello wrote it: in `pool`, of `shape` when it has
    /// one, announcing `phase`.
    fn row(&self, host_name: &str, pool: &str, shape: Option<Shape>, phase: Phase) -> NodeRow {
        let hello = NodeHello {
            session: None,
            pool: pool.to_owned(),
            claim: shape.clone(),
            shape,
            labels: Default::default(),
            phase,
            agent_process: None,
            agent_version: None,
            swap_bytes: None,
            agent_start_secs: None,
            silence_limit_ms: None,
        };
        self.jobs.hello_node(&host(host_name), &hello).unwrap()
    }

    /// The row of `host` as a hello wrote it, of the usual shape and serving.
    fn serving_row(&self, host_name: &str) -> NodeRow {
        self.row(host_name, "burst", Some(shape()), Phase::Serving)
    }

    /// Stores `value` as the bytes of the binding row of `host`.
    fn bind(&self, host_name: &str, value: &[u8]) {
        let key = format!("hosts/binding/{host_name}");
        let put = self
            .store
            .txn(Txn::new().put(key, value.to_vec(), Cond::Any));
        put.unwrap().unwrap();
    }

    /// Stores a readable binding of `host` that `extra` adds fields to.
    fn bind_with(&self, host_name: &str, extra: serde_json::Value) {
        let mut value = json!({ "version": 1, "credential": "a".repeat(64) });
        for (key, field) in extra.as_object().unwrap() {
            value[key] = field.clone();
        }
        self.bind(host_name, &serde_json::to_vec(&value).unwrap());
    }

    /// Runs a pass's read of the hosts at the registry's time.
    fn offered(&self) -> Result<super::super::jobs_rows::Offered, String> {
        let now = Timestamp::from_millis(T0);
        self.agents.offered(&self.jobs, &self.placer, now)
    }
}

/// A taint by the registry's own record.
fn taint() -> Taint {
    Taint {
        reason: "residue".to_owned(),
        run_id: None,
        check: None,
    }
}

/// Asserts, over a server that keeps bindings in the store, which hosts a read offers and why
/// the others are left out: a host with a row that is open and serving with a clean listing is
/// offered, as is a host the registry holds live that has no row; a row with no booked shape,
/// of a pool this server does not serve, whose phase is not serving, or whose last listing was
/// not clean, is left out; so is a host with a `taint/` row, a `hostmark/` row, or a stored
/// binding that holds a taint; a host of a provider the platform does not list is not
/// offered; and a host the registry holds, with a row, is left out for its own record's taint,
/// scale-down mark, cordon, release under way or unclean listing, and without a row for its
/// taint. A `taint/` row of a host the registry holds is put on the registry's record and
/// returned, once, and not for a record that holds a taint already or a host it does not
/// hold. The hosts heard from are the rows' hosts and the hosts the registry holds live, and a
/// binding that cannot be read is skipped. The tainted hosts are offered apart: each host a
/// `taint/` row, a binding's taint or the registry's record taints, and none closed only for a
/// passing cause. It catches an offer that drops a host another
/// server took the hello of, one that keeps offering a host a row, a binding or the
/// registry's own record closes, a taint row of a held host that is never carried to the
/// binding, a tainted host left out of the tainted hosts or a host closed for a passing cause
/// put in them, and a pass that stops on one binding it cannot read.
#[test]
fn a_read_offers_the_open_hosts_of_the_rows_and_the_registry_and_no_closed_one() {
    let w = world("rows_offered", true);
    for name in [
        "held-open",
        "held-taint",
        "held-adopted",
        "held-adopted-twice",
        "held-mark",
        "held-cordon",
        "held-unclean",
        "held-norow",
        "held-norow-tainted",
    ] {
        w.register(name);
    }
    let mut busy = hello_of("held-releasing", 16_000, 32 * GIB);
    busy.held = vec![HeldRun {
        run_id: "run-1".to_owned(),
        state: HeldState::Running,
    }];
    let welcome = w.agents.registry.hello(&busy, &Credential::of_token(JOIN));
    welcome.unwrap();
    let registry = &w.agents.registry;
    registry.taint_host(&host("held-taint"), taint());
    registry.taint_host(&host("held-adopted-twice"), taint());
    registry.taint_host(&host("held-norow-tainted"), taint());
    registry.drain(&host("held-mark")).unwrap();
    let lease = Duration::from_secs(600);
    let holder = Asker::Holder(CordonHolder::new("ops-1").unwrap());
    registry
        .cordon(&host("held-cordon"), lease, &holder)
        .unwrap();
    for name in [
        "held-open",
        "held-taint",
        "held-adopted",
        "held-adopted-twice",
        "held-mark",
        "held-cordon",
        "held-releasing",
        "held-unclean",
    ] {
        w.serving_row(name);
    }
    // Rows that no registry of this server holds.
    for name in [
        "far-open",
        "far-bound-taint",
        "far-unranked",
        "far-taint",
        "far-marked",
    ] {
        w.serving_row(name);
    }
    w.row("far-no-shape", "burst", None, Phase::Serving);
    w.row("far-other-pool", "elsewhere", Some(shape()), Phase::Serving);
    w.row("far-draining", "burst", Some(shape()), Phase::Draining);
    w.serving_row("far-unclean");
    // Rows whose last listing was not clean, as the beat that applied it settles them.
    for name in ["held-unclean", "far-unclean"] {
        let row = w.jobs.read_node(&host(name)).unwrap().unwrap();
        let state = NodeState {
            last_listing_clean: false,
            ..row.record.state.clone()
        };
        assert!(w.jobs.settle_node(&row, state).unwrap().is_some());
    }
    // Taints and marks the rows hold.
    placed(
        &w.jobs,
        "job-t1",
        "held-adopted",
        on_the_machine(1),
        booked(1),
    );
    placed(
        &w.jobs,
        "job-t2",
        "held-adopted-twice",
        on_the_machine(1),
        booked(1),
    );
    placed(&w.jobs, "job-t3", "far-taint", on_the_machine(1), booked(1));
    let marked = w
        .jobs
        .mark_host(&host("far-marked"), ScaleMark::Releasing, None);
    assert!(marked.unwrap());
    // Bindings the store holds: open, tainted, naming an instance (of a provider the platform
    // does not list), and two that cannot be read.
    w.bind_with("far-open", json!({}));
    w.bind_with("far-bound-taint", json!({ "taint_reason": "residue" }));
    w.bind_with(
        "far-unranked",
        json!({ "instance_provider": "cloud", "instance_id": "i-1" }),
    );
    w.bind("far-garbage", b"not json");
    w.bind_with("far-bad-credential", json!({ "credential": "short" }));

    // A read that fails at any read of the hosts (the `node/`, `taint/` and `hostmark/` rows,
    // the unclean hosts and the stored bindings, five reads or more) says so, and the pass
    // places nothing; the read past the last one is the first that answers.
    let mut reads_before = 0;
    let offered = loop {
        w.store.fail_read_after(reads_before);
        match w.offered() {
            Ok(offered) => break offered,
            Err(error) => assert!(error.contains(INJECTED), "{reads_before}: {error}"),
        }
        reads_before += 1;
    };
    w.store.fail_read_after(usize::MAX);
    assert!(reads_before >= 5, "{reads_before}");
    // Once the unclean hosts were read whole, a pass reads only the rows that changed since;
    // a failure at any of those reads, the changed row's included, places nothing either.
    let changed = w.jobs.read_node(&host("far-open")).unwrap().unwrap();
    let state = changed.record.state.clone();
    assert!(w.jobs.settle_node(&changed, state).unwrap().is_some());
    let mut again = 0;
    while let Err(error) = {
        w.store.fail_read_after(again);
        w.offered()
    } {
        assert!(error.contains(INJECTED), "{again}: {error}");
        again += 1;
    }
    w.store.fail_read_after(usize::MAX);
    assert!(again >= 5, "{again}");

    let names = |hosts: &mut dyn Iterator<Item = String>| hosts.collect::<BTreeSet<String>>();
    let open = names(&mut offered.open.keys().map(ToString::to_string));
    assert_eq!(
        open,
        ["far-open", "held-norow", "held-open"]
            .map(String::from)
            .into()
    );
    let heard = names(&mut offered.hello.iter().map(ToString::to_string));
    let expected: BTreeSet<String> = [
        "far-bound-taint",
        "far-draining",
        "far-marked",
        "far-no-shape",
        "far-open",
        "far-other-pool",
        "far-taint",
        "far-unclean",
        "far-unranked",
        "held-adopted",
        "held-adopted-twice",
        "held-cordon",
        "held-mark",
        "held-norow",
        "held-norow-tainted",
        "held-open",
        "held-releasing",
        "held-taint",
        "held-unclean",
    ]
    .map(String::from)
    .into();
    assert_eq!(heard, expected);
    // The hosts a taint closes: by a `taint/` row alone (`far-taint`), a stored binding's taint
    // alone (`far-bound-taint`), the registry's record (with a row or without one) and a row
    // taken on by the record; not a host closed only by a mark, a cordon, a release under way,
    // an unclean listing or a phase that is not serving.
    let tainted = names(&mut offered.tainted.iter().map(ToString::to_string));
    let expected: BTreeSet<String> = [
        "far-bound-taint",
        "far-taint",
        "held-adopted",
        "held-adopted-twice",
        "held-norow-tainted",
        "held-taint",
    ]
    .map(String::from)
    .into();
    assert_eq!(tainted, expected);
    assert_eq!(
        offered.adopted,
        [(host("held-adopted"), JobId::parse("job-t1").unwrap())],
        "only a taint row the registry's record does not hold yet is taken on"
    );
    let views = w.agents.registry.hosts();
    let adopted = views.iter().find(|view| view.id == host("held-adopted"));
    assert_eq!(
        adopted
            .unwrap()
            .taint
            .as_ref()
            .and_then(|t| t.run_id.as_deref()),
        Some("job-t1")
    );
}

/// Asserts that a server that keeps its bindings in files has no stored bindings to scan, and
/// that its read of the hosts still offers a host with a row. It catches a scan that reads
/// the store of a server that has none, or a read that fails when there is nothing stored.
#[test]
fn a_server_with_its_bindings_in_files_scans_no_stored_binding() {
    let w = world("rows_files", false);
    assert!(w.agents.store.scan_stored().unwrap().is_none());
    w.serving_row("far-open");
    let offered = w.offered().unwrap();
    assert_eq!(offered.open.keys().collect::<Vec<_>>(), [&host("far-open")]);
}

/// Asserts that the scan of the stored bindings returns every binding it can read, by host,
/// with its taint, and leaves out the ones it cannot read (not JSON, a credential that is not
/// a credential). It catches a scan that fails whole on one bad value, or one that returns a
/// binding without its taint.
#[test]
fn the_scan_of_stored_bindings_returns_the_readable_ones() {
    let w = world("rows_scan", true);
    w.bind_with("bound", json!({ "taint_reason": "residue" }));
    w.bind_with("plain", json!({}));
    w.bind("garbage", b"not json");
    w.bind_with("bad-credential", json!({ "credential": "short" }));
    let found = w.agents.store.scan_stored().unwrap().unwrap();
    let hosts: Vec<String> = found.keys().map(ToString::to_string).collect();
    assert_eq!(hosts, ["bound", "plain"]);
    assert!(found[&host("bound")].taint().is_some());
    assert!(found[&host("plain")].taint().is_none());
    w.store.fail_read_after(0);
    let error = w.agents.store.scan_stored().unwrap_err();
    assert!(error.to_string().contains(INJECTED), "{error}");
}

/// Asserts what a read offers of the capacity and load admission of a host by what its hello
/// claimed: a host whose claim lacks `load-admission` is offered with `load_admission` false,
/// what its claim reports on each axis without the CPU slack, and the quota default its claim
/// reports; a host whose claim reports it is offered with `load_admission` true, the slacked
/// capacity of its claim and no quota default when its claim reports none. Each host's memory
/// is its claim's cut to the pool's percent (90, which the pool sets), though its row was written with
/// the pool's whole 16 GiB. It catches a host packed by load that its agent refuses by the
/// summed bookings, a booking that leaves out the disk its agent books, and a capacity read
/// from the share the row was written at rather than the pool's.
#[test]
fn a_read_offers_a_host_by_the_rule_its_agent_enforces() {
    let w = world("rows_admission", false);
    let claim = |cores: u64, gib: u64, extra: &[(&str, &str)]| {
        let mut caps: BTreeMap<String, String> = extra
            .iter()
            .map(|(key, value)| ((*key).to_owned(), (*value).to_owned()))
            .collect();
        caps.insert("arch".to_owned(), "x86_64".to_owned());
        let resources = Resources::new(cores * 1000, gib * GIB, 0, None).unwrap();
        Shape::new(resources, caps)
    };
    let old = claim(
        4,
        8,
        &[("scratch-quota", "project"), ("scratch-default-gib", "3")],
    );
    let new = claim(8, 16, &[(LOAD_ADMISSION_CAPABILITY, "true")]);
    for (name, claimed) in [("far-new", new), ("far-old", old)] {
        let hello = NodeHello {
            session: None,
            pool: "burst".to_owned(),
            claim: Some(claimed),
            shape: Some(shape()),
            labels: Default::default(),
            phase: Phase::Serving,
            agent_process: None,
            agent_version: None,
            swap_bytes: None,
            agent_start_secs: None,
            silence_limit_ms: None,
        };
        w.jobs.hello_node(&host(name), &hello).unwrap();
    }
    let offered = w.offered().unwrap();
    let old = &offered.open[&host("far-old")];
    assert!(!old.load_admission);
    assert_eq!(old.quota_disk_bytes, Some(3 * GIB));
    let ninety = js_types::MemoryPercent::new(90).unwrap();
    let booked = Capacity {
        cpu_millis: 4000,
        memory_bytes: ninety.of(8 * GIB),
        disk_bytes: 0,
        accelerators: 0,
        open_files: None,
    };
    assert_eq!(old.capacity, Some(booked));
    let new = &offered.open[&host("far-new")];
    assert!(new.load_admission);
    assert_eq!(new.quota_disk_bytes, None);
    let slacked = Capacity {
        cpu_millis: 8800,
        memory_bytes: ninety.of(16 * GIB),
        ..booked
    };
    assert_eq!(new.capacity, Some(slacked));
}

/// Asserts that a host with no claim is offered the pool shape's capacity without the slack:
/// what its agent would offer is unknown, so the shape stands. It catches a host with no
/// claim given the slack, which only a host that reports load admission is.
#[test]
fn a_host_with_no_claim_is_offered_the_shapes_capacity_without_slack() {
    let w = world("rows_no_claim", false);
    let hello = NodeHello {
        session: None,
        pool: "burst".to_owned(),
        claim: None,
        shape: Some(shape()),
        labels: Default::default(),
        phase: Phase::Serving,
        agent_process: None,
        agent_version: None,
        swap_bytes: None,
        agent_start_secs: None,
        silence_limit_ms: None,
    };
    w.jobs.hello_node(&host("far-bare"), &hello).unwrap();
    let offered = w.offered().unwrap();
    let bare = &offered.open[&host("far-bare")];
    assert!(!bare.load_admission);
    assert_eq!(bare.quota_disk_bytes, None);
    assert_eq!(bare.capacity.map(|c| c.cpu_millis), Some(8000));
}

/// The memory of a production Linux host as its agent reports it, which is also its jobs' cap:
/// 90% of it is 226 249 743 974.4 bytes, booked as 226 249 743 974, and that taken back up by
/// the percent is 251 388 604 415, a byte short, so a memory rebuilt from the cut share would
/// call this host's cap one byte above its memory.
const WHOLE: u64 = 251_388_604_416;

/// What a pool booking 90% of a host books of [`WHOLE`].
const CUT: u64 = 226_249_743_974;

/// A claim of 88 cores and [`WHOLE`], whose agent reports [`WHOLE`] as its jobs' memory cap.
fn capped_claim() -> Shape {
    let caps = [("arch", "x86_64"), ("memory-cap-bytes", "251388604416")];
    let caps = caps.map(|(key, value)| (key.to_owned(), value.to_owned()));
    Shape::new(
        Resources::new(88_000, WHOLE, 0, None).unwrap(),
        caps.into_iter().collect(),
    )
}

/// `shape` with its memory set to `memory_bytes`.
fn with_memory(shape: &Shape, memory_bytes: u64) -> Shape {
    let resources = shape.resources();
    let resources = Resources::new(resources.cpu_millis(), memory_bytes, 0, None).unwrap();
    Shape::new(resources, shape.capabilities().clone())
}

/// Asserts that a host this server knows by its `node/` row alone (another server took its
/// hello), whose claim reports [`WHOLE`] with a memory cap of [`WHOLE`], is told to the engine
/// at its whole memory, exactly, with the cap: the shape a hello tells it, and not the 90% share
/// the row books it at; and that the scheduler books 90% of it, [`CUT`], once. It catches the
/// row's path telling the engine the cut share, under which the engine judged the host's cap
/// above its memory and the host by the flat memory test, and the scheduler cut the share
/// again to 81%.
#[test]
fn a_host_known_by_its_row_is_told_to_the_engine_at_its_whole_memory() {
    let w = world("rows_whole_memory", false);
    let booked = with_memory(&capped_claim(), CUT);
    let hello = NodeHello {
        session: None,
        pool: "burst".to_owned(),
        claim: Some(capped_claim()),
        shape: Some(booked.clone()),
        labels: Default::default(),
        phase: Phase::Serving,
        agent_process: None,
        agent_version: None,
        swap_bytes: None,
        agent_start_secs: None,
        silence_limit_ms: None,
    };
    w.jobs.hello_node(&host("far-capped"), &hello).unwrap();
    let offered = w.offered().unwrap();
    assert!(offered.open.contains_key(&host("far-capped")));
    let engine = w.placer.engine();
    assert!(engine.knows(&host("far-capped"), &capped_claim()));
    assert!(!engine.knows(&host("far-capped"), &booked));
    let worker = js_sched_placer::map::worker(&host("far-capped"));
    let capacity = engine.sched().capacity(&worker).unwrap();
    assert_eq!(capacity.memory_bytes, CUT);
}

/// Asserts that a host whose hello this server took, and whose record here has gone lost while
/// its row stays live (its beats now land on another server), keeps the shape its hello told the
/// engine, its whole memory and cap, when a pass offers it by its row; and that the scheduler
/// still books 90% of that memory. It catches a pass that tells the engine the row's cut share
/// over the hello's shape, which a beat of the same session never puts back: the host then had
/// fresh readings here and a cap above the memory the engine held, so it was judged by the flat
/// memory test.
#[test]
fn a_lost_host_offered_by_its_row_keeps_the_shape_its_hello_told_the_engine() {
    let w = world("rows_lost_whole", false);
    let mut hello = hello_of("near-capped", 88_000, WHOLE);
    hello
        .capabilities
        .insert("memory-cap-bytes".to_owned(), WHOLE.to_string());
    let welcome = w.agents.registry.hello(&hello, &Credential::of_token(JOIN));
    welcome.unwrap();
    let told = capped_claim();
    assert!(w.placer.engine().knows(&host("near-capped"), &told));
    let row = NodeHello {
        session: None,
        pool: "burst".to_owned(),
        claim: Some(capped_claim()),
        shape: Some(with_memory(&capped_claim(), CUT)),
        labels: Default::default(),
        phase: Phase::Serving,
        agent_process: None,
        agent_version: None,
        swap_bytes: None,
        agent_start_secs: None,
        silence_limit_ms: None,
    };
    w.jobs.hello_node(&host("near-capped"), &row).unwrap();
    w.clock.advance(Duration::from_secs(60));
    let views = w.agents.registry.hosts();
    let view = views.iter().find(|view| view.id == host("near-capped"));
    assert_eq!(view.map(|view| view.state), Some(HostState::Lost));
    let offered = w.offered().unwrap();
    assert!(offered.open.contains_key(&host("near-capped")));
    let engine = w.placer.engine();
    assert!(engine.knows(&host("near-capped"), &told));
    let worker = js_sched_placer::map::worker(&host("near-capped"));
    let capacity = engine.sched().capacity(&worker).unwrap();
    assert_eq!(capacity.memory_bytes, CUT);
}

/// Asserts how a pass offers a host whose row's start streak holds it back
/// ([`crate::host_starts`]): before its probe time it is heard from and not offered; from its
/// probe time it is offered for one job (`start_limit` 1) while a host with no streak is offered
/// with none; and once a job was placed there at or after its probe time (the probe), it is not
/// offered again. Catches a host whose starts all fail offered as free room, a probe offered for
/// every job its room holds, and a second probe sent before the first one's result.
#[test]
fn a_host_held_back_by_its_starts_is_offered_only_for_its_probe() {
    let w = world("rows_held_back", false);
    for name in ["far-open", "far-held"] {
        w.serving_row(name);
        w.bind_with(name, json!({}));
    }
    let now = w.jobs.now().unwrap();
    let hold = |next_probe| {
        let row = w.jobs.read_node(&host("far-held")).unwrap().unwrap();
        let starts = StartStreak {
            failed: 3,
            probes: 0,
            next_probe: Some(next_probe),
        };
        let state = NodeState {
            starts,
            ..row.record.state.clone()
        };
        assert!(w.jobs.settle_node(&row, state).unwrap().is_some());
    };
    hold(now.saturating_add(Duration::from_secs(30)));
    // A store whose clock cannot be read offers nothing: the pass places nothing.
    w.store.fail_clock(true);
    let failed = w.offered().map(drop).unwrap_err();
    assert!(failed.contains(INJECTED), "{failed}");
    w.store.fail_clock(false);
    let offered = w.offered().unwrap();
    assert!(offered.hello.contains(&host("far-held")));
    assert!(!offered.open.contains_key(&host("far-held")));
    assert_eq!(offered.open[&host("far-open")].start_limit, None);

    hold(now);
    let offered = w.offered().unwrap();
    assert_eq!(offered.open[&host("far-held")].start_limit, Some(1));
    assert_eq!(offered.open[&host("far-open")].start_limit, None);

    // A read of the probed host's allocations that fails offers nothing either.
    let mut reads_before = 0;
    while let Err(error) = {
        w.store.fail_read_after(reads_before);
        w.offered()
    } {
        assert!(error.contains(INJECTED), "{reads_before}: {error}");
        reads_before += 1;
    }
    w.store.fail_read_after(usize::MAX);
    assert!(reads_before >= 5, "{reads_before}");
    // Nor does a failed read of the allocations on the host due a probe, the read that says
    // whether its probe was sent: the pass fails rather than send a second probe.
    w.store.take_reads();
    w.offered().unwrap();
    let probe_read = w
        .store
        .take_reads()
        .iter()
        .position(|read| matches!(read, Read::Scan(prefix) if prefix.ends_with("/far-held/")));
    w.store.fail_read_after(probe_read.unwrap());
    let failed = w.offered().map(drop).unwrap_err();
    assert!(failed.contains(INJECTED), "{failed}");
    w.store.fail_read_after(usize::MAX);

    placed(
        &w.jobs,
        "job-probe",
        "far-held",
        on_the_machine(1),
        booked(1),
    );
    let offered = w.offered().unwrap();
    assert!(!offered.open.contains_key(&host("far-held")));
    assert!(offered.open.contains_key(&host("far-open")));
}

/// Asserts that a host whose claim reports an open-file table (a budget of 245760, at most
/// 65536 for one job and a default of 2457) is offered that table and a capacity whose open
/// files are the budget, and that a host whose claim reports none, or a table out of order (a
/// default above the most one job may hold), is offered no table and no open-file capacity, so
/// its jobs book no open files. Catches a Mac whose jobs the walk never holds to its table, and
/// a malformed report read as a budget of zero, which would hold every job of the host back.
#[test]
fn a_read_offers_a_host_the_open_file_table_its_claim_reports() {
    use js_caps::{HostOpenFiles, OPEN_FILES_BUDGET, OPEN_FILES_DEFAULT, OPEN_FILES_PER_JOB};

    let w = world("rows_open_files", false);
    let claim = |table: &[(&str, &str)]| {
        let mut caps: BTreeMap<String, String> = table
            .iter()
            .map(|(key, value)| ((*key).to_owned(), (*value).to_owned()))
            .collect();
        caps.insert("arch".to_owned(), "arm64".to_owned());
        Shape::new(Resources::new(8000, 16 * GIB, 0, None).unwrap(), caps)
    };
    let mac = claim(&[
        (OPEN_FILES_BUDGET, "245760"),
        (OPEN_FILES_PER_JOB, "65536"),
        (OPEN_FILES_DEFAULT, "2457"),
    ]);
    let odd = claim(&[
        (OPEN_FILES_BUDGET, "245760"),
        (OPEN_FILES_PER_JOB, "2000"),
        (OPEN_FILES_DEFAULT, "2457"),
    ]);
    for (name, claimed) in [("far-mac", mac), ("far-odd", odd), ("far-none", claim(&[]))] {
        let hello = NodeHello {
            session: None,
            pool: "burst".to_owned(),
            claim: Some(claimed),
            shape: Some(shape()),
            labels: Default::default(),
            phase: Phase::Serving,
            agent_process: None,
            agent_version: None,
            swap_bytes: None,
            agent_start_secs: None,
            silence_limit_ms: None,
        };
        w.jobs.hello_node(&host(name), &hello).unwrap();
    }
    let offered = w.offered().unwrap();
    let mac = &offered.open[&host("far-mac")];
    assert_eq!(mac.open_files, HostOpenFiles::new(245_760, 65_536, 2_457));
    assert_eq!(mac.capacity.and_then(|c| c.open_files), Some(245_760));
    for name in ["far-odd", "far-none"] {
        let offer = &offered.open[&host(name)];
        assert_eq!(offer.open_files, None, "{name}");
        assert_eq!(offer.capacity.and_then(|c| c.open_files), None, "{name}");
    }
}
