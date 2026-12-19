//! Why a host was not given a queued job: what the walk books of the scheduler's refusals,
//! what a pass logs of them, and what it tells the metrics.

use std::collections::{BTreeMap, BTreeSet};
use std::io;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use js_jobs::{JobId, Needs};
use js_registry::Placer;
use js_sched::{LoadConfig, Refusal, RefusalKind};
use js_types::{HostId, ManualClock, Resources, Shape, Timestamp};

use crate::engine::jobs::{JobHosts, NoStarts, OpenHost, PassMetrics};
use crate::engine::rig::{Tables, at, engine_with, every, host};
use crate::engine::{Engine, Settings};
use crate::place::SchedPlacer;

const GIB: u64 = 1 << 30;

fn need(cpu_millis: u64, memory_bytes: u64) -> Needs {
    Needs::Shape(Resources::new(cpu_millis, memory_bytes, 0, None).unwrap())
}

/// The host `a` offered to a walk.
fn open() -> BTreeMap<HostId, OpenHost> {
    BTreeMap::from([(host("a"), OpenHost::default())])
}

/// Walks one new job of `needs` named `id` on `e`; whether it was placed.
fn walk(e: &mut Engine, tables: &Tables, id: &str, needs: Needs) -> bool {
    let job = tables.submit_with(id, needs, 600);
    let (decided, _) = e.walk_jobs(&[job], &open(), at(0));
    decided.len() == 1
}

/// An engine over the host `a` of 8 cores and 16 GiB, under `load`.
fn engine(load: LoadConfig) -> Engine {
    let settings = Settings {
        load,
        ..Settings::default()
    };
    engine_with(settings, &every(&[("a", &[])]))
}

/// Behaviour: a host that holds a job booking eight cores refuses a job of two cores for the
/// CPU slack, and the walk books it for the host with the job's name and the figures:
/// 8000 m charged, 2000 m new, 8800 m allowed (the default slack of 1.1).
#[test]
fn a_host_full_of_cpu_books_a_cpu_refusal_with_its_figures() {
    let (mut e, tables) = (engine(LoadConfig::default()), Tables::new());
    assert!(walk(&mut e, &tables, "j1", need(8_000, GIB)));
    assert!(!walk(&mut e, &tables, "j2", need(2_000, GIB)));
    let refused = e.take_refused();
    assert_eq!(refused.count(&host("a"), RefusalKind::Cpu), 1);
    let (job, latest) = refused.latest(&host("a"), RefusalKind::Cpu).unwrap();
    assert_eq!(job.to_string(), "j2");
    assert_eq!(
        *latest,
        Refusal {
            kind: RefusalKind::Cpu,
            counted: 8_000,
            new: 2_000,
            limit: 8_800,
            measured_cpu_millis: None,
            terms: None,
        }
    );
    assert_eq!(refused.count(&host("a"), RefusalKind::PredictedMemory), 0);
    assert!(e.take_refused().is_empty(), "taking empties the book");
}

/// Behaviour: a host holding a job of 12 GiB refuses one of 8 GiB for predicted memory, with
/// the memory counted and the job's as the figures.
#[test]
fn a_host_full_of_memory_books_a_predicted_memory_refusal() {
    let (mut e, tables) = (engine(LoadConfig::default()), Tables::new());
    assert!(walk(&mut e, &tables, "j1", need(1_000, 12 * GIB)));
    assert!(!walk(&mut e, &tables, "j2", need(1_000, 8 * GIB)));
    let refused = e.take_refused();
    let (_, latest) = refused
        .latest(&host("a"), RefusalKind::PredictedMemory)
        .unwrap();
    assert_eq!((latest.counted, latest.new), (12 * GIB, 8 * GIB));
    assert_eq!(refused.count(&host("a"), RefusalKind::Cpu), 0);
}

/// Behaviour: with memory slack on the predicate, the flat memory guard is what refuses the
/// second job, and the walk books it as booked memory with the flat sum held.
#[test]
fn a_host_over_the_flat_guard_books_a_booked_memory_refusal() {
    let load = LoadConfig {
        s_mem_permille: 500,
        ..LoadConfig::default()
    };
    let (mut e, tables) = (engine(load), Tables::new());
    assert!(walk(&mut e, &tables, "j1", need(1_000, 12 * GIB)));
    assert!(!walk(&mut e, &tables, "j2", need(1_000, 8 * GIB)));
    let refused = e.take_refused();
    let (_, latest) = refused
        .latest(&host("a"), RefusalKind::BookedMemory)
        .unwrap();
    assert_eq!((latest.counted, latest.new), (12 * GIB, 8 * GIB));
    assert_eq!(refused.count(&host("a"), RefusalKind::PredictedMemory), 0);
}

/// What a test's own subscriber writes.
#[derive(Clone, Default)]
struct Lines(Arc<Mutex<Vec<u8>>>);

impl io::Write for Lines {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        let mut held = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        held.extend_from_slice(bytes);
        Ok(bytes.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

impl<'a> tracing_subscriber::fmt::MakeWriter<'a> for Lines {
    type Writer = Lines;

    fn make_writer(&'a self) -> Lines {
        self.clone()
    }
}

impl Lines {
    fn take(&self) -> String {
        let mut held = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        String::from_utf8(std::mem::take(&mut *held)).unwrap()
    }
}

/// Installs once per process a global subscriber that wants every line and writes it
/// nowhere, so no thread settles a line as never wanted before the capturing test reaches it.
fn process_sink() {
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(|| {
        let _ = tracing_subscriber::fmt()
            .with_max_level(tracing::Level::TRACE)
            .with_writer(io::sink)
            .try_init();
    });
}

/// What a pass told the metrics of the refusals.
#[derive(Default)]
struct Told(Mutex<Vec<(HostId, &'static str)>>);

impl PassMetrics for Told {
    fn job_placed(&self, _: Duration) {}

    fn store_write_failed(&self) {}

    fn refused(&self, host: &HostId, reason: &'static str) {
        self.0.lock().unwrap().push((host.clone(), reason));
    }
}

/// Behaviour: in a pass where a host refuses a queued job for CPU (the job behind it, the same
/// size, is not offered the host: it would wait too), the pass logs one debug line for the refusal
/// naming the job, the host, the reason and the figures, one debug line for the host with the
/// count and the figures of the latest refusal, one info line for the pass with the count (so
/// the default log level says that and why hosts are not full, in one line whatever the number
/// of hosts), and tells the metrics the refusal by host and reason. A second pass logs its own
/// lines and tells the metrics again.
#[test]
fn a_pass_logs_one_line_per_host_and_counts_each_refusal() {
    process_sink();
    let lines = Lines::default();
    let subscriber = tracing_subscriber::fmt()
        .with_writer(lines.clone())
        .with_max_level(tracing::Level::DEBUG)
        .with_ansi(false)
        .without_time()
        .with_target(false)
        .finish();
    let _guard = tracing::subscriber::set_default(subscriber);
    let clock = ManualClock::new(Timestamp::from_millis(0));
    let placer = SchedPlacer::new(Settings::default(), clock);
    let caps = BTreeMap::from([("arch".to_owned(), "x86_64".to_owned())]);
    let shape = Shape::new(Resources::new(8_000, 16 * GIB, 0, None).unwrap(), caps);
    placer.engine().host_up(&host("a"), &shape, at(0));
    placer.heard(&host("a"), None);
    let tables = Tables::new();
    let (open, hello) = (open(), BTreeSet::from([host("a")]));
    let on = JobHosts {
        open: &open,
        hello: &hello,
        tainted: &std::collections::BTreeSet::new(),
        whole: None,
    };
    let told = Told::default();
    let pass = || {
        placer
            .place_jobs_with(&tables.jobs, &on, (&NoStarts, &told))
            .unwrap()
    };
    tables.submit_with("j1", need(8_000, GIB), 600);
    assert_eq!(pass(), vec![JobId::parse("j1").unwrap()]);
    assert!(told.0.lock().unwrap().is_empty(), "nothing refused yet");
    let _ = lines.take();
    tables.submit_with("j2", need(2_000, GIB), 600);
    tables.submit_with("j3", need(2_000, GIB), 600);
    for round in 1..=2 {
        assert!(pass().is_empty());
        let logged = lines.take();
        let summary: Vec<&str> = logged
            .lines()
            .filter(|line| line.contains("a host refused queued jobs in this pass"))
            .collect();
        assert_eq!(summary.len(), 1, "{logged}");
        assert!(summary[0].starts_with("DEBUG "), "{}", summary[0]);
        assert!(summary[0].contains("host=a"), "{}", summary[0]);
        assert!(
            summary[0].contains(
                "cpu x1 (latest job j2: counted 8000m + new 2000m > limit 8800m (no fresh load reading: charged by bookings))"
            ),
            "{}",
            summary[0]
        );
        let each: Vec<&str> = logged
            .lines()
            .filter(|line| line.contains("a host refused a queued job"))
            .collect();
        assert_eq!(each.len(), 1, "{logged}");
        assert!(each[0].starts_with("DEBUG "), "{}", each[0]);
        assert!(
            each[0].contains("job=j2 host=a reason=\"cpu\" detail=counted 8000m"),
            "{}",
            each[0]
        );
        let pass_lines: Vec<&str> = logged
            .lines()
            .filter(|line| line.contains("queued jobs were refused in this pass"))
            .collect();
        let pass_line = " INFO queued jobs were refused in this pass hosts=1 reasons=cpu x1 \
                         refusals=a: cpu x1";
        assert_eq!(pass_lines, [pass_line], "{logged}");
        assert_eq!(told.0.lock().unwrap().len(), round);
    }
    assert_eq!(told.0.lock().unwrap()[0], (host("a"), "cpu"));
}

/// Behaviour: a host whose live bookings fill the memory it offers (3 of 4 GiB booked by a job
/// that fit and was placed, a job of 2 GiB queued, its CPU free) is refused the job by the
/// walk's ledger before the scheduler sees it, and the pass says so as it says the scheduler's
/// refusals: one info line for the host, whose refusals read in full
/// `booked-memory x1 (latest job j2: counted 3072MiB + new 2048MiB > limit 4096MiB)`, and the
/// metrics told the refusal by host and reason. Catches a host full by memory dropped with
/// nothing said, so that every refusal the log shows is a CPU one although memory is what
/// filled the host.
#[test]
fn a_host_full_by_memory_bookings_is_refused_for_memory_and_says_so() {
    process_sink();
    let lines = Lines::default();
    let subscriber = tracing_subscriber::fmt()
        .with_writer(lines.clone())
        .with_max_level(tracing::Level::DEBUG)
        .with_ansi(false)
        .without_time()
        .with_target(false)
        .finish();
    let _guard = tracing::subscriber::set_default(subscriber);
    let clock = ManualClock::new(Timestamp::from_millis(0));
    let placer = SchedPlacer::new(Settings::default(), clock);
    let caps = BTreeMap::from([("arch".to_owned(), "x86_64".to_owned())]);
    let shape = Shape::new(Resources::new(8_000, 4 * GIB, 0, None).unwrap(), caps);
    placer.engine().host_up(&host("a"), &shape, at(0));
    placer.heard(&host("a"), None);
    let tables = Tables::new();
    let offer = OpenHost {
        capacity: Some(js_jobs::Capacity {
            cpu_millis: 8_000,
            memory_bytes: 4 * GIB,
            disk_bytes: 0,
            accelerators: 0,
            open_files: None,
        }),
        ..OpenHost::default()
    };
    let (open, hello) = (
        BTreeMap::from([(host("a"), offer)]),
        BTreeSet::from([host("a")]),
    );
    let on = JobHosts {
        open: &open,
        hello: &hello,
        tainted: &std::collections::BTreeSet::new(),
        whole: None,
    };
    let told = Told::default();
    let pass = || {
        placer
            .place_jobs_with(&tables.jobs, &on, (&NoStarts, &told))
            .unwrap()
    };
    tables.submit_with("j1", need(1_000, 3 * GIB), 600);
    assert_eq!(pass(), vec![JobId::parse("j1").unwrap()]);
    let _ = lines.take();
    tables.submit_with("j2", need(1_000, 2 * GIB), 600);
    assert!(pass().is_empty());
    let logged = lines.take();
    let summary: Vec<&str> = logged
        .lines()
        .filter(|line| line.contains("a host refused queued jobs in this pass"))
        .collect();
    assert_eq!(summary.len(), 1, "{logged}");
    let refusals = summary[0].split("refusals=").nth(1).unwrap();
    assert_eq!(
        refusals,
        "booked-memory x1 (latest job j2: counted 3072MiB + new 2048MiB > limit 4096MiB)"
    );
    assert_eq!(*told.0.lock().unwrap(), vec![(host("a"), "booked-memory")]);
}

/// Behaviour: refusals the scheduler's buffer could not keep are said once in a warning that
/// gives their number, and a pass that saw none says nothing.
#[test]
fn dropped_refusals_are_announced_with_their_number() {
    process_sink();
    let lines = Lines::default();
    let subscriber = tracing_subscriber::fmt()
        .with_writer(lines.clone())
        .with_ansi(false)
        .without_time()
        .with_target(false)
        .finish();
    let _guard = tracing::subscriber::set_default(subscriber);
    let told = Told::default();
    super::Refused::default().announce(&told);
    assert_eq!(lines.take(), "");
    let dropped = super::Refused {
        dropped: 7,
        ..super::Refused::default()
    };
    assert!(!dropped.is_empty());
    dropped.announce(&told);
    let logged = lines.take();
    assert!(logged.starts_with(" WARN "), "{logged}");
    assert!(logged.contains("dropped=7"), "{logged}");
    assert!(told.0.lock().unwrap().is_empty());
}

/// Behaviour: a host refused for two kinds in one pass has one debug line that names both,
/// each with its count and its latest figures in its own unit (a cold cap counts cold
/// placements), the metrics are told each refusal, and a book with a host in it is not empty.
#[test]
fn a_host_refused_for_two_kinds_says_both_on_one_line() {
    process_sink();
    let lines = Lines::default();
    let subscriber = tracing_subscriber::fmt()
        .with_writer(lines.clone())
        .with_max_level(tracing::Level::DEBUG)
        .with_ansi(false)
        .without_time()
        .with_target(false)
        .finish();
    let _guard = tracing::subscriber::set_default(subscriber);
    let refusal = |kind, counted, new, limit| js_sched::Refusal {
        kind,
        counted,
        new,
        limit,
        measured_cpu_millis: None,
        terms: None,
    };
    let job = JobId::parse("j9").unwrap();
    let kinds = BTreeMap::from([
        (
            js_sched::RefusalKind::BookedMemory,
            (
                2,
                (
                    job.clone(),
                    refusal(
                        js_sched::RefusalKind::BookedMemory,
                        20 * GIB,
                        16 * GIB,
                        32 * GIB,
                    ),
                ),
            ),
        ),
        (
            js_sched::RefusalKind::ColdCap,
            (
                1,
                (
                    job.clone(),
                    refusal(js_sched::RefusalKind::ColdCap, 3, 1, 3),
                ),
            ),
        ),
    ]);
    let refused = super::Refused {
        hosts: BTreeMap::from([(host("a"), kinds)]),
        ..super::Refused::default()
    };
    assert!(!refused.is_empty());
    let told = Told::default();
    refused.announce(&told);
    let logged = lines.take();
    assert!(
        logged.contains(
            "booked-memory x2 (latest job j9: counted 20480MiB + new 16384MiB > limit 32768MiB); \
             cold-cap x1 (latest job j9: counted 3cold + new 1cold > limit 3cold)"
        ),
        "{logged}"
    );
    assert_eq!(told.0.lock().unwrap().len(), 3);
}

/// Behaviour: at the info level a pass in which three hosts refused queued jobs, for the
/// scheduler's kinds and for a provider down, logs exactly one line: the number of hosts, the
/// count of each reason over them by the reason's name, and each host's count of each reason in
/// its debug line's order; nothing per host. Catches a pass that writes a line per host at
/// info, which grows the log with the fleet on every pass.
#[test]
fn a_pass_says_its_refusals_in_one_info_line_with_the_counts() {
    process_sink();
    let lines = Lines::default();
    let subscriber = tracing_subscriber::fmt()
        .with_writer(lines.clone())
        .with_max_level(tracing::Level::INFO)
        .with_ansi(false)
        .without_time()
        .with_target(false)
        .finish();
    let _guard = tracing::subscriber::set_default(subscriber);
    let job = JobId::parse("j9").unwrap();
    let latest = |kind, count: u64| {
        let refusal = Refusal {
            kind,
            counted: 8_000,
            new: 2_000,
            limit: 8_800,
            measured_cpu_millis: None,
            terms: None,
        };
        (kind, (count, (job.clone(), refusal)))
    };
    let tierstore = BTreeSet::from(["tierstore".to_owned()]);
    let refused = super::Refused {
        hosts: BTreeMap::from([
            (
                host("a"),
                BTreeMap::from([
                    latest(RefusalKind::BookedMemory, 1),
                    latest(RefusalKind::Cpu, 2),
                ]),
            ),
            (host("b"), BTreeMap::from([latest(RefusalKind::Cpu, 1)])),
        ]),
        down: BTreeMap::from([
            (host("b"), (1, job.clone(), tierstore.clone())),
            (host("c"), (3, job.clone(), tierstore)),
        ]),
        ..super::Refused::default()
    };
    let told = Told::default();
    refused.announce(&told);
    assert_eq!(
        lines.take(),
        " INFO queued jobs were refused in this pass hosts=3 \
         reasons=booked-memory x1, cpu x3, provider-down x4 \
         refusals=a: cpu x2, booked-memory x1; b: cpu x1, provider-down x1; c: provider-down x3\n"
    );
    assert_eq!(told.0.lock().unwrap().len(), 8);
}

/// Behaviour: on a host whose fresh readings measure 9000 m while its one job books 4000 m,
/// a job of 200 m is refused for CPU, and the host's debug line of the pass carries the figures the
/// predicate used: the measurement counted (9000 m) and the measurement itself, where a host
/// with no fresh reading says it was charged by its bookings (see
/// [`a_pass_logs_one_line_per_host_and_counts_each_refusal`]). Catches a refusal line that
/// prints a measurement of 0 m for a host whose load was measured.
#[test]
fn a_measured_hosts_refusal_line_carries_the_measurement_it_used() {
    process_sink();
    let lines = Lines::default();
    let subscriber = tracing_subscriber::fmt()
        .with_writer(lines.clone())
        .with_max_level(tracing::Level::DEBUG)
        .with_ansi(false)
        .without_time()
        .with_target(false)
        .finish();
    let _guard = tracing::subscriber::set_default(subscriber);
    let (mut e, tables) = (engine(LoadConfig::default()), Tables::new());
    assert!(walk(&mut e, &tables, "j1", need(4_000, GIB)));
    let reading = |seq: u64| js_types::sched::usage::NodeLoad {
        seq,
        mono_usec: seq * 5_000_000,
        cpu_usage_usec: seq * 45_000_000,
        memory_working_set_bytes: GIB,
        ..Default::default()
    };
    e.heard(&host("a"), Some(&reading(1)), at(0));
    e.heard(&host("a"), Some(&reading(2)), at(0));
    assert!(!walk(&mut e, &tables, "j2", need(200, GIB)));
    e.take_refused().announce(&Told::default());
    let logged = lines.take();
    assert!(
        logged.contains(
            "refusals=cpu x1 (latest job j2: counted 9000m + new 200m > limit 8800m \
             (measured 9000m))"
        ),
        "{logged}"
    );
}

/// Behaviour: a refusal of the kind a caller reports for a worker whose CPU it judges
/// (`cpu-curve`) is spelled in millicores as a CPU refusal is, with no reading note: the
/// figures read `counted 9000m + new 2000m > limit 10000m` and nothing else.
#[test]
fn a_cpu_curve_refusal_is_spelled_in_millicores() {
    let refusal = Refusal {
        kind: RefusalKind::CpuCurve,
        counted: 9_000,
        new: 2_000,
        limit: 10_000,
        measured_cpu_millis: None,
        terms: None,
    };
    assert_eq!(
        super::figures(&refusal),
        "counted 9000m + new 2000m > limit 10000m"
    );
}

/// Behaviour: a `cpu-curve` refusal that names the offset at which the sum was largest and the readings'
/// correction in the sum there says them after its figures, which read as they did without them, the offset to the millisecond:
/// `counted 9000m + new 2000m > limit 10000m s=6.250s correction=+1500m`, and a correction
/// below 0 says its sign (`correction=-400m`), and one of 0 says `correction=+0m`. A refusal of
/// another kind that carried the terms (no caller sets them on one) says its own figures alone:
/// `counted 9000m + new 2000m > limit 10000m (measured 9500m)` for a measured `cpu` refusal.
/// Catches terms printed before or among the figures, a missing unit, a sign dropped from a
/// negative correction, a millisecond part dropped from the offset, and terms said on a
/// kind they do not belong to.
#[test]
fn a_cpu_curve_refusal_says_its_offset_and_correction_after_its_figures() {
    let terms = js_sched::CurveTerms {
        offset_ms: 6_250,
        correction: 1_500,
    };
    let curve = Refusal {
        kind: RefusalKind::CpuCurve,
        counted: 9_000,
        new: 2_000,
        limit: 10_000,
        measured_cpu_millis: None,
        terms: Some(terms),
    };
    assert_eq!(
        super::figures(&curve),
        "counted 9000m + new 2000m > limit 10000m s=6.250s correction=+1500m"
    );
    for (correction, said) in [(-400, "-400m"), (0, "+0m")] {
        let moved = Refusal {
            terms: Some(js_sched::CurveTerms {
                correction,
                ..terms
            }),
            ..curve
        };
        assert_eq!(
            super::figures(&moved),
            format!("counted 9000m + new 2000m > limit 10000m s=6.250s correction={said}")
        );
    }
    let cpu = Refusal {
        kind: RefusalKind::Cpu,
        measured_cpu_millis: Some(9_500),
        ..curve
    };
    assert_eq!(
        super::figures(&cpu),
        "counted 9000m + new 2000m > limit 10000m (measured 9500m)"
    );
    let memory = Refusal {
        kind: RefusalKind::MemoryCurve,
        counted: 9 << 30,
        new: 2 << 30,
        limit: 10 << 30,
        terms: Some(js_sched::CurveTerms {
            offset_ms: 6_250,
            correction: -(3 << 30),
        }),
        ..curve
    };
    assert_eq!(
        super::figures(&memory),
        "counted 9216MiB + new 2048MiB > limit 10240MiB s=6.250s correction=-3072MiB"
    );
}

/// Behaviour: a host whose agent reports a provider down that a queued job names, and that
/// could run the job but for it, is refused the job as `provider-down`, and the pass says so
/// on the host's debug line as it says the scheduler's refusals, naming the job and the providers
/// down there that it names: `provider-down x1 (latest job j1: tierstore down on the host)`,
/// and counts it on the pass's info line (`refusals=a: provider-down x1`),
/// and tells the metrics the refusal by host and reason. The refusal itself is one debug line,
/// as each of the scheduler's is: `job=j1 host=a reason="provider-down" detail=tierstore down on
/// the host`. A host that reports the provider down but could not run the job anyway (too small
/// for it), and one with every provider serving, are not refused for it. Catches a host kept off every job for a provider down with no line that
/// says so (the host stays live and its jobs go elsewhere in silence).
#[test]
fn a_host_with_a_provider_down_is_refused_for_it_and_says_so() {
    process_sink();
    let lines = Lines::default();
    let subscriber = tracing_subscriber::fmt()
        .with_writer(lines.clone())
        .with_max_level(tracing::Level::DEBUG)
        .with_ansi(false)
        .without_time()
        .with_target(false)
        .finish();
    let _guard = tracing::subscriber::set_default(subscriber);
    let reporting = |name: &str, cpu_millis: u64| {
        let mut made = crate::engine::rig::candidate(name, &[]);
        let mut caps = made.shape.capabilities().clone();
        for provider in ["cache", "tierstore"] {
            caps.insert(js_caps::mount_provider_key(provider), "true".to_owned());
        }
        let resources = Resources::new(cpu_millis, 16 * GIB, 0, None).unwrap();
        made.shape = Shape::new(resources, caps);
        made
    };
    let mut e = crate::engine::rig::engine_over(&[
        reporting("a", 8_000),
        reporting("b", 1_000),
        reporting("c", 8_000),
    ]);
    let tables = Tables::new();
    let mut job = tables.submit_with("j1", need(2_000, GIB), 600);
    let caps = &mut job.spec.constraints.capabilities;
    caps.insert(js_caps::mount_provider_key("tierstore"), "true".to_owned());
    let down = BTreeSet::from(["cache".to_owned(), "tierstore".to_owned()]);
    let offer = |providers_down: BTreeSet<String>| OpenHost {
        providers_down,
        ..OpenHost::default()
    };
    let open = BTreeMap::from([
        (host("a"), offer(down.clone())),
        (host("b"), offer(down)),
        (host("c"), offer(BTreeSet::new())),
    ]);
    let (decided, _) = e.walk_jobs(&[job], &open, at(0));
    assert_eq!(decided.len(), 1);
    assert_eq!(decided[0].1, host("c"));
    let told = Told::default();
    let refused = e.take_refused();
    assert!(
        !refused.is_empty(),
        "a book with a provider down is not empty"
    );
    refused.announce(&told);
    let logged = lines.take();
    let said: Vec<&str> = logged
        .lines()
        .filter(|line| line.contains("a host refused queued jobs in this pass"))
        .collect();
    assert_eq!(said.len(), 1, "{logged}");
    assert!(said[0].starts_with("DEBUG "), "{}", said[0]);
    assert!(said[0].contains("host=a"), "{}", said[0]);
    assert!(
        said[0].contains("refusals=provider-down x1 (latest job j1: tierstore down on the host)"),
        "{}",
        said[0]
    );
    let each: Vec<&str> = logged
        .lines()
        .filter(|line| line.contains("a host refused a queued job"))
        .collect();
    let line = "DEBUG a host refused a queued job job=j1 host=a reason=\"provider-down\" \
                detail=tierstore down on the host";
    assert_eq!(each, [line], "{logged}");
    let pass_lines: Vec<&str> = logged
        .lines()
        .filter(|line| line.contains("queued jobs were refused in this pass"))
        .collect();
    let pass_line = " INFO queued jobs were refused in this pass hosts=1 \
                     reasons=provider-down x1 refusals=a: provider-down x1";
    assert_eq!(pass_lines, [pass_line], "{logged}");
    assert_eq!(*told.0.lock().unwrap(), [(host("a"), "provider-down")]);
}

/// Behaviour: a host refused two queued jobs because its agent reported no swap behind its jobs'
/// memory charge (`book_no_swap`, called as the walk does) is a refusal in the book (`is_empty`
/// is false) with its count, latest job and the swap facts it stated, and the pass says it as it
/// says a provider down: one debug line per refusal (`reason="memory-no-swap"` and the detail),
/// one debug line for the host (`memory-no-swap x2 (latest job j2: ...)`), one info line for the
/// pass (`refusals=a: memory-no-swap x2`), and tells the metrics the refusal by host and reason
/// once for each of the two. Catches a host kept off every job for want of swap with nothing in
/// the book or the logs that says so, and a count or a latest job that is not the book's.
#[test]
fn a_host_refused_for_want_of_swap_is_said_and_counted_as_memory_no_swap() {
    process_sink();
    let lines = Lines::default();
    let subscriber = tracing_subscriber::fmt()
        .with_writer(lines.clone())
        .with_max_level(tracing::Level::DEBUG)
        .with_ansi(false)
        .without_time()
        .with_target(false)
        .finish();
    let _guard = tracing::subscriber::set_default(subscriber);
    let mut e = engine(LoadConfig::default());
    let facts = "swap-bytes=0 zswap=none compressor=none";
    for id in ["j1", "j2"] {
        let job = JobId::parse(id).unwrap();
        e.book_no_swap(&job, &host("a"), facts.to_owned());
    }
    let refused = e.take_refused();
    assert!(
        !refused.is_empty(),
        "a book with a host without swap is not empty"
    );
    let latest = (2, JobId::parse("j2").unwrap(), facts.to_owned());
    assert_eq!(refused.no_swap(&host("a")), Some(&latest));
    assert_eq!(refused.no_swap(&host("b")), None);
    assert!(e.take_refused().is_empty(), "taking empties the book");
    let told = Told::default();
    refused.announce(&told);
    let logged = lines.take();
    let detail = "not schedulable for memory: its agent reported no swap to take what its jobs \
                  hold beyond their charge (swap-bytes=0 zswap=none compressor=none)";
    let each: Vec<&str> = logged
        .lines()
        .filter(|line| line.contains("a host refused a queued job"))
        .collect();
    let line = |job: &str| {
        format!(
            "DEBUG a host refused a queued job job={job} host=a reason=\"memory-no-swap\" \
             detail={detail}"
        )
    };
    assert_eq!(each, [line("j1"), line("j2")], "{logged}");
    let host_lines: Vec<&str> = logged
        .lines()
        .filter(|line| line.contains("a host refused queued jobs in this pass"))
        .collect();
    let host_line = format!(
        "DEBUG a host refused queued jobs in this pass host=a \
         refusals=memory-no-swap x2 (latest job j2: {detail})"
    );
    assert_eq!(host_lines, [host_line], "{logged}");
    let pass_lines: Vec<&str> = logged
        .lines()
        .filter(|line| line.contains("queued jobs were refused in this pass"))
        .collect();
    let pass_line = " INFO queued jobs were refused in this pass hosts=1 \
                     reasons=memory-no-swap x2 refusals=a: memory-no-swap x2";
    assert_eq!(pass_lines, [pass_line], "{logged}");
    let expected = [(host("a"), "memory-no-swap"), (host("a"), "memory-no-swap")];
    assert_eq!(*told.0.lock().unwrap(), expected);
}
