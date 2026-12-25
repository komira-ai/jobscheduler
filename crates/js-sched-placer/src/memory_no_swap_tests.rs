//! A host refused every queued job for want of swap, through the registry the server runs and
//! whole passes over the job tables on the in-memory fake: the host says hello with a swap of
//! 8 GiB and no zswap, as an agent that started before its host's swap setup does, and the
//! heartbeats of its session then report the swap and zswap it has since (`swap_bytes`, `zswap`).
//! The placer's settings are the server's under `--placement-curves on`, with every host booked by
//! curve, so the host, which reports the cap of its jobs, has its memory judged and needs a swap
//! behind it.

use std::cell::RefCell;
use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;
use std::time::Duration;

use js_agent_wire::{Heartbeat, Hello, Phase, ProtocolRange, WireShape};
use js_jobs::{Capacity, JobId};
use js_registry::{Credential, Placer, PoolConfig, Registry, SequentialSessions};
use js_types::{
    Admission, ClassId, HostId, ManualClock, ProviderId, ResourceClass, Resources, Shape, Timestamp,
};

use crate::engine::jobs::{JobHosts, JobStarts, NoStarts, OpenHost, PassMetrics};
use crate::engine::rig::{Tables, host};
use crate::place::SchedPlacer;
use crate::sizes::Curves;
use crate::sizes::curve_rig::{capture, queued_of};

/// The farm time of the passes, in milliseconds.
const NOW_MS: u64 = 5_000_000;

const GIB: u64 = 1 << 30;

/// The swap the host's hello reports: the 8 GiB file the image ships with.
const SMALL: u64 = 8 * GIB;

/// The swap the host's setup makes: a 64 GiB file.
const BIG: u64 = 64 * GIB;

/// The warning a host gets when the walks start to refuse it every job for want of swap.
const REFUSED: &str = "a host is refused every queued job: its agent reports no swap to take what \
    its jobs hold beyond their memory charge";

/// The line a host gets when the walks stop refusing it so.
const NO_LONGER: &str = "a host is no longer refused queued jobs for want of swap";

/// What a pass told the metrics of the refusals.
#[derive(Default)]
struct Told(RefCell<Vec<(HostId, &'static str)>>);

impl PassMetrics for Told {
    fn job_placed(&self, _: Duration) {}
    fn store_write_failed(&self) {}
    fn refused(&self, host: &HostId, reason: &'static str) {
        self.0.borrow_mut().push((host.clone(), reason));
    }
}

/// The pool `builders` of Linux hosts on x86_64, booking each host's whole memory, as the server
/// sets it up.
fn pool() -> PoolConfig {
    let caps = BTreeMap::from([
        ("os".to_owned(), "linux".to_owned()),
        ("arch".to_owned(), "x86_64".to_owned()),
    ]);
    let shape = Shape::new(Resources::new(1_000, GIB, 0, None).unwrap(), caps);
    let class = ResourceClass::new(ClassId::new("linux").unwrap(), Admission::BookAll, 0);
    let name = ProviderId::new("builders").unwrap();
    PoolConfig::new(name, class, shape, 8).booking_whole_memory()
}

/// The hello of host `a`, 8 cores and 16 GiB, whose agent reports 16 GiB as the cap of its jobs
/// and the swap facts `swap_bytes` and `zswap`.
fn hello(swap_bytes: u64, zswap: bool) -> Hello {
    let capabilities = BTreeMap::from([
        ("os".to_owned(), "linux".to_owned()),
        ("arch".to_owned(), "x86_64".to_owned()),
        (js_caps::MEMORY_CAP_BYTES.to_owned(), (16 * GIB).to_string()),
    ]);
    Hello {
        agent_process: None,
        protocol: ProtocolRange::THIS,
        host_id: "a".into(),
        pool: "builders".into(),
        agent_version: "0.1.0".into(),
        swap_bytes: Some(swap_bytes),
        zswap: Some(zswap),
        compressor: None,
        agent_start_secs: None,
        instance: None,
        shape: WireShape {
            cpu_millis: 8_000,
            memory_bytes: 16 * GIB,
            gpus: 0,
            disk_bytes: 0,
            gpu_class: None,
            max_leases: None,
            accelerator: None,
        },
        capabilities,
        gpu_devices: Vec::new(),
        labels: BTreeMap::new(),
        phase: Phase::Serving,
        held: Vec::new(),
        identity: None,
    }
}

/// A server's registry over [`pool`] whose placer is the placer under `on`, every host booked by
/// curve, with host `a` admitted by [`hello`] reporting `swap_bytes` and `zswap`: the placer, the
/// registry, the session (its epoch and secret) and the job tables, the clock at [`NOW_MS`].
struct World {
    placer: Arc<SchedPlacer>,
    registry: Registry,
    session: (u64, String),
    tables: Tables,
}

impl World {
    fn new(swap_bytes: u64, zswap: bool) -> World {
        let clock = ManualClock::new(Timestamp::from_millis(NOW_MS));
        let settings = crate::engine::Settings {
            curves: Curves::On,
            ..crate::engine::Settings::default()
        };
        let placer = Arc::new(SchedPlacer::new(settings, clock.clone()));
        let told: Arc<dyn Placer> = placer.clone();
        let registry = Registry::with_sessions(pool(), clock, SequentialSessions::new(), told);
        let credential = Credential::of_token("t");
        let welcome = registry.hello(&hello(swap_bytes, zswap), &credential);
        let welcome = welcome.unwrap();
        let tables = Tables::new();
        tables.set_ms(NOW_MS);
        let session = (welcome.epoch, welcome.session);
        World {
            placer,
            registry,
            session,
            tables,
        }
    }

    /// A heartbeat of `a` in its session with the sequence `seq`, reporting the swap size and
    /// zswap of `facts`, taken by the registry.
    fn beat(&self, seq: u64, (swap_bytes, zswap): (Option<u64>, Option<bool>)) {
        let (epoch, secret) = &self.session;
        let beat = Heartbeat {
            seq: Some(seq),
            host_id: "a".into(),
            epoch: *epoch,
            session: secret.clone(),
            phase: Phase::Serving,
            held: Vec::new(),
            results: Vec::new(),
            taint: None,
            taint_cleared: None,
            tainted: None,
            exclusive_ready: None,
            exclusive_refused: None,
            load: None,
            disk_gib: None,
            providers_down: None,
            jobs: Vec::new(),
            retired_jobs: Vec::new(),
            swap_bytes,
            zswap,
            log_grant_state: None,
        };
        let credential = Credential::of_token("t");
        self.registry.heartbeat(&beat, &credential).unwrap();
    }

    /// One pass with `a` open (8 cores and 16 GiB bookable) when `open` says so, else no host
    /// open: the jobs it placed, the refusals it told the metrics, and the lines it logged of
    /// the host's refusal for want of swap.
    fn pass(&self, open: bool) -> (Vec<String>, Vec<(HostId, &'static str)>, Vec<String>) {
        let (lines, _guard) = capture();
        let offer = OpenHost {
            capacity: Some(Capacity {
                cpu_millis: 8_000,
                memory_bytes: 16 * GIB,
                disk_bytes: 0,
                accelerators: 0,
                open_files: None,
            }),
            ..OpenHost::default()
        };
        let open: BTreeMap<HostId, OpenHost> =
            open.then(|| (host("a"), offer)).into_iter().collect();
        let none = BTreeSet::new();
        let hosts = JobHosts {
            open: &open,
            hello: &none,
            tainted: &none,
            whole: None,
        };
        let told = Told::default();
        let sinks: (&dyn JobStarts, &dyn PassMetrics) = (&NoStarts, &told);
        let placed = self
            .placer
            .place_jobs_with(&self.tables.jobs, &hosts, sinks);
        let placed = placed.unwrap().iter().map(JobId::to_string).collect();
        let said = lines.taken().into_iter();
        let said = said.filter(|line| line.contains(REFUSED) | line.contains(NO_LONGER));
        (placed, told.0.take(), said.collect())
    }
}

/// Whether the memory view the server's `/metrics` renders (`js_host_memory_no_swap`) shows `a`
/// refused every queued job for want of swap after the last pass; `None` when it lists no `a`.
fn shown_no_swap(world: &World) -> Option<bool> {
    let view = world.placer.memory_shadow_view().expect("a view under on");
    view.hosts.get(&host("a")).map(|seen| seen.no_swap)
}

/// The warning of a host refused for want of swap with the facts `facts`.
fn refused_line(facts: &str) -> String {
    format!(" WARN {REFUSED} host=a facts={facts}")
}

/// Asserts a host whose swap is set up after its agent said hello is placed on without a new
/// hello or a restart: the hello says 8 GiB of swap and zswap off, so the pass refuses the queued
/// job there as `memory-no-swap` (told to the metrics once) and places nothing; a heartbeat of the
/// session then reports 64 GiB and zswap on, and the next pass places the job on the host, with no
/// refusal. The registry lists the host with the new swap size, and the shape it places the host
/// by names both facts. The memory view `/metrics` renders shows the host refused for want of swap
/// after the first pass and no longer after the second. Catches swap facts the server takes from
/// the hello alone (the job would wait for the agent's next start), a beat's facts kept by the
/// registry but not told to the placer, a placer told them but still judging the shape of the
/// hello, and a gauge that does not follow the walk's refusal.
#[test]
fn a_host_whose_swap_is_set_up_after_its_hello_takes_jobs_from_the_next_beat() {
    let world = World::new(SMALL, false);
    queued_of(&world.tables, "next-1", "fall");
    let (placed, refusals, _) = world.pass(true);
    assert_eq!(placed, Vec::<String>::new());
    assert_eq!(refusals, vec![(host("a"), "memory-no-swap")]);
    assert_eq!(
        shown_no_swap(&world),
        Some(true),
        "the view of the refusing pass"
    );
    world.beat(1, (Some(BIG), Some(true)));
    let (placed, refusals, _) = world.pass(true);
    assert_eq!(placed, vec!["next-1".to_owned()]);
    assert_eq!(refusals, Vec::new());
    assert_eq!(
        shown_no_swap(&world),
        Some(false),
        "the view of the placing pass"
    );
    let listed = world.registry.hosts().remove(0);
    assert_eq!(listed.swap_bytes, Some(BIG));
    let caps = listed.placement_shape().capabilities().clone();
    let facts = (caps.get("swap-bytes").cloned(), caps.get("zswap").cloned());
    assert_eq!(facts, (Some(BIG.to_string()), Some("true".to_owned())));
}

/// Asserts the start and the end of a host's refusal for want of swap are each said once at the
/// default log level: the first pass that refuses the host warns, naming the facts its hello
/// stated (`swap-bytes=8589934592 zswap=none compressor=none`), and a second pass that refuses it
/// the same way says nothing more; once a heartbeat reports 64 GiB and zswap on, the next pass
/// says once that the host is no longer refused, with the facts it states now
/// (`swap-bytes=68719476736 zswap=true compressor=none`), and the pass after says nothing. Catches
/// a refusal said at every pass (a line per host per pass), one never said, and an end that is not
/// said.
#[test]
fn a_host_entering_and_leaving_the_no_swap_set_is_said_once_each_way() {
    let world = World::new(SMALL, false);
    for id in ["next-1", "next-2", "next-3"] {
        queued_of(&world.tables, id, "fall");
    }
    let small = "swap-bytes=8589934592 zswap=none compressor=none";
    assert_eq!(world.pass(true).2, vec![refused_line(small)]);
    assert_eq!(world.pass(true).2, Vec::<String>::new(), "refused again");
    world.beat(1, (Some(BIG), Some(true)));
    let big = "swap-bytes=68719476736 zswap=true compressor=none";
    let (placed, _, said) = world.pass(true);
    assert!(!placed.is_empty());
    assert_eq!(said, vec![format!(" INFO {NO_LONGER} host=a facts={big}")]);
    assert_eq!(world.pass(true).2, Vec::<String>::new(), "placed again");
}

/// Asserts the boundaries of the set: a pass the host is not offered in (cordoned, draining or
/// held) says nothing of it and leaves it where it stood, so the pass after, which refuses it the
/// same way, says nothing either; a beat that changes the facts while the host is still refused
/// (its swap turned off: 0 bytes) warns again with the new facts; a beat that repeats facts the
/// host's claim already states, and a late beat (a sequence no newer than the last one taken)
/// that reports a swap, change nothing; and a host the engine forgot that says hello again with
/// no swap (told as a reshape of a host the engine no longer knows, which takes it up as a hello
/// does) is warned of again. Catches a host said to leave when it is only not offered, facts
/// that change unsaid, a stale beat that moves the host, and a forgotten host kept as if still
/// said.
#[test]
fn a_host_not_offered_keeps_its_place_and_changed_facts_are_said_again() {
    let world = World::new(SMALL, false);
    queued_of(&world.tables, "next-1", "fall");
    let small = "swap-bytes=8589934592 zswap=none compressor=none";
    assert_eq!(world.pass(true).2, vec![refused_line(small)]);
    assert_eq!(world.pass(false).2, Vec::<String>::new(), "not offered");
    assert_eq!(world.pass(true).2, Vec::<String>::new(), "offered again");
    world.beat(2, (Some(0), None));
    let none = "swap-bytes=0 zswap=none compressor=none";
    assert_eq!(world.pass(true).2, vec![refused_line(none)]);
    world.beat(3, (Some(0), Some(false)));
    world.beat(1, (Some(BIG), Some(true)));
    let (placed, refusals, said) = world.pass(true);
    assert_eq!(placed, Vec::<String>::new(), "a late beat");
    assert_eq!(refusals, vec![(host("a"), "memory-no-swap")]);
    assert_eq!(said, Vec::<String>::new());
    assert_eq!(world.registry.hosts().remove(0).swap_bytes, Some(0));
    world.placer.host_gone(&host("a"));
    let caps = BTreeMap::from([
        ("arch".to_owned(), "x86_64".to_owned()),
        (js_caps::MEMORY_CAP_BYTES.to_owned(), (16 * GIB).to_string()),
        (js_caps::SWAP_BYTES.to_owned(), "0".to_owned()),
    ]);
    let shape = Shape::new(Resources::new(8_000, 16 * GIB, 0, None).unwrap(), caps);
    world.placer.host_reshaped(&host("a"), &shape);
    assert_eq!(world.pass(true).2, vec![refused_line(none)], "forgotten");
}

/// Asserts a host told a shape that does not describe a node (one with no `arch`, which the
/// scheduler cannot take) keeps that shape for the walks, as a hello's such shape is kept.
/// Catches a reshape that is lost when the scheduler cannot take it.
#[test]
fn a_reshape_the_scheduler_cannot_take_is_kept_for_the_walks() {
    let world = World::new(SMALL, false);
    let caps = BTreeMap::from([(js_caps::SWAP_BYTES.to_owned(), BIG.to_string())]);
    let shape = Shape::new(Resources::new(8_000, 16 * GIB, 0, None).unwrap(), caps);
    world.placer.host_reshaped(&host("a"), &shape);
    let kept = world.placer.engine().hosts.get(&host("a")).cloned();
    assert_eq!(kept, Some(shape));
}
