//! The runs of a placement replay from rows of a real job store (`job/`, `alloc/` and `node/`),
//! exported as `key<TAB>base64(value)` lines and read back: which jobs become runs, what each run
//! says, and which are counted out and why.

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use clap::Parser as _;
use js_agent_wire::Phase;
use js_cpu_replay::rows::RowsError;
use js_cpu_replay::runs::{Host, Run, RunEnd};
use js_cpu_replay::runs_rows::{Span, convert, readable};
use js_jobs::{
    Booked, ClientName, Constraints, EndReason, JobEnd, JobFiles, JobId, JobSpec, JobState,
    JobStore, Needs, NetworkPolicy, NewJob, NodeHello, Output, RandomIds, ResourceUsage,
};
use js_state::sqlite::{Options, SqliteStore};
use js_state::{ManualClock, Store as _};
use js_types::{
    CpuSeries, HistoryKey, HostId, ImageDigestRef, Labels, MemorySeries, Resources,
    SIZE_CLASS_LABEL, SIZE_FALLBACK_LABEL, Shape,
};

/// A scratch directory of one test, removed when dropped.
struct Scratch(PathBuf);

impl Scratch {
    fn new(test: &str) -> Self {
        let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR"))
            .join(format!("runs_rows_{test}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        Self(dir)
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

const GIB: u64 = 1 << 30;

/// The job store the rows are exported from, over a SQLite file in `dir`, and its clock.
struct Source {
    store: Arc<SqliteStore>,
    jobs: JobStore<SqliteStore, RandomIds>,
    clock: Arc<ManualClock>,
}

impl Source {
    fn new(dir: &std::path::Path) -> Self {
        let clock = Arc::new(ManualClock::default());
        let store = SqliteStore::open(
            &dir.join("source.sqlite"),
            clock.clone(),
            Options::default(),
        )
        .unwrap();
        let store = Arc::new(store);
        let jobs = JobStore::new(Arc::clone(&store), RandomIds).unwrap();
        Self { store, jobs, clock }
    }

    /// Moves the clock on by `ms`.
    fn advance(&self, ms: u64) {
        self.clock.advance(Duration::from_millis(ms));
    }

    /// Writes the host row of `host`: a hello whose pool books `shape` and whose agent claimed
    /// `claim`, with `swap` reported in the hello.
    fn host(&self, host: &str, (shape, claim): (Option<Shape>, Option<Shape>), swap: Option<u64>) {
        let hello = NodeHello {
            session: None,
            pool: "linux".to_owned(),
            claim,
            shape,
            labels: BTreeMap::new(),
            phase: Phase::Serving,
            agent_process: None,
            agent_version: None,
            swap_bytes: swap,
            agent_start_secs: None,
            silence_limit_ms: None,
        };
        self.jobs
            .hello_node(&HostId::new(host).unwrap(), &hello)
            .unwrap();
    }

    /// Queues the job `id` of `spec` from `client`.
    fn queue(&self, id: &str, spec: JobSpec, client: Option<&str>) -> JobId {
        let id = JobId::parse(id).unwrap();
        self.jobs
            .insert_queued(NewJob {
                id: Some(id.clone()),
                spec,
                priority: 3,
                client: client.map(|client| ClientName::parse(client).unwrap()),
            })
            .unwrap();
        id
    }

    /// Places `id` on `host` booked `booked`, and starts it `start_ms` later.
    fn start(&self, id: &JobId, host: &str, booked: Booked, start_ms: u64) {
        self.jobs
            .place(id, HostId::new(host).unwrap(), booked)
            .unwrap();
        self.advance(start_ms);
        self.jobs
            .transition(id, JobState::Placed, JobState::Starting)
            .unwrap();
        self.jobs
            .transition(id, JobState::Starting, JobState::Running)
            .unwrap();
    }

    /// Runs `id` on `host` booked `booked`: placed now, started `start_ms` later, ended `end`
    /// `wall_ms` after that.
    fn run(
        &self,
        id: &JobId,
        host: &str,
        booked: Booked,
        (start_ms, wall_ms): (u64, u64),
        end: JobEnd,
    ) {
        self.start(id, host, booked, start_ms);
        self.advance(wall_ms);
        let reason = match &end {
            JobEnd::Memory { .. } => EndReason::Memory,
            _ => EndReason::Exited,
        };
        self.jobs.end_and_free(id, end, reason).unwrap();
    }

    /// The export lines of every `job/`, `alloc/` and `node/` row.
    fn export(&self) -> String {
        let mut lines = Vec::new();
        for prefix in ["job/", "alloc/", "node/"] {
            for (key, row) in self.store.scan_prefix(prefix).unwrap() {
                lines.push(format!("{key}\t{}", STANDARD.encode(row.value)));
            }
        }
        lines.join("\n")
    }
}

/// A shape of `cpu_millis` and `memory_bytes` whose capabilities are `caps`.
fn shape(cpu_millis: u64, memory_bytes: u64, caps: &[(&str, &str)]) -> Shape {
    let caps = caps
        .iter()
        .map(|(key, value)| ((*key).to_owned(), (*value).to_owned()))
        .collect();
    Shape::new(
        Resources::new(cpu_millis, memory_bytes, 0, None).unwrap(),
        caps,
    )
}

/// The capabilities of a Linux x86-64 host.
const LINUX: [(&str, &str); 2] = [("os", "linux"), ("arch", "x86_64")];

/// A job that asks for `needs`, with the history key `key` and the labels `labels`.
fn spec(needs: Needs, key: Option<&str>, labels: &[(&str, &str)]) -> JobSpec {
    let labels: BTreeMap<String, String> = labels
        .iter()
        .map(|(key, value)| ((*key).to_owned(), (*value).to_owned()))
        .collect();
    JobSpec {
        image: ImageDigestRef::parse(&format!("team/app@sha256:{}", "a".repeat(64))).ok(),
        command: vec!["run".to_owned()],
        args: Vec::new(),
        env: BTreeMap::new(),
        needs,
        constraints: Constraints::default(),
        wall_limit_secs: 900,
        network: NetworkPolicy::None,
        ports: Vec::new(),
        files: JobFiles::default(),
        labels: Labels::from_caller(&labels).unwrap(),
        layers: Vec::new(),
        mounts: Vec::new(),
        host_ports: Vec::new(),
        history_key: key.map(|key| HistoryKey::parse(key).unwrap()),
        retry: None,
        callback: None,
        vm: None,
    }
}

/// A job that asks for nothing.
fn nothing() -> Needs {
    Needs::Shape(Resources::new(0, 0, 0, None).unwrap())
}

/// A booking of `cpu_millis` and `memory_bytes`.
fn booked(cpu_millis: u64, memory_bytes: u64) -> Booked {
    Booked::Shape {
        cpu_millis,
        memory_bytes,
        disk_bytes: 0,
        accelerators: 0,
        open_files: 0,
    }
}

/// An exit with `code` that used `usage` and recorded `series`.
fn exited(
    code: i32,
    usage: Option<ResourceUsage>,
    series: (Option<CpuSeries>, Option<MemorySeries>),
) -> JobEnd {
    JobEnd::Exited {
        exit_code: code,
        output: Output {
            usage,
            cpu_series: series.0,
            memory_series: series.1,
            ..Output::default()
        },
    }
}

/// The span of the tests: teaching from 1 s, the window from 100 s, to 1000 s.
const SPAN: Span = Span {
    from_ms: 1_000,
    window_ms: 100_000,
    to_ms: 1_000_000,
};

/// The action whose runs the tests follow: a compile of a target of the engine.
const ACTION: &str = "//sql/shell:run_sql_tests#mojo_compile/out";
const TARGET: &str = "sql.shell.run-sql-tests.mojo-compile";

#[test]
fn an_exports_runs_carry_their_classes_times_series_and_hosts() {
    let scratch = Scratch::new("runs");
    let source = Source::new(&scratch.0);
    let capped = shape(88_000, 256 * GIB, &LINUX);
    let claim = shape(
        88_000,
        256 * GIB,
        &[
            ("swap-bytes", "68719476736"),
            ("memory-cap-bytes", "250000000000"),
        ],
    );
    source.host("node-b", (Some(capped), Some(claim)), None);
    source.host(
        "node-a",
        (Some(shape(112_000, 384 * GIB, &LINUX)), None),
        Some(GIB),
    );
    source.host(
        "mac-1",
        (
            Some(shape(
                24_000,
                64 * GIB,
                &[("os", "macos"), ("arch", "arm64")],
            )),
            None,
        ),
        None,
    );
    // Linux, but not x86-64: outside the pool as the Mac is.
    source.host(
        "arm-1",
        (
            Some(shape(
                64_000,
                128 * GIB,
                &[("os", "linux"), ("arch", "aarch64")],
            )),
            None,
        ),
        None,
    );
    source.host("node-z", (None, None), None);
    // In the pool, and runs nothing: left out, and the hosts after it numbered without it.
    source.host("node-0", (Some(shape(8_000, 16 * GIB, &LINUX)), None), None);

    // Before the span: counted out.
    let early = source.queue("early", spec(nothing(), None, &[]), None);
    source.run(
        &early,
        "node-a",
        booked(1000, GIB),
        (0, 1000),
        exited(0, None, (None, None)),
    );
    source.advance(50_000);
    // An action of a target and a kind, which teaches before the window.
    let compile = source.queue(
        "compile-1",
        spec(
            nothing(),
            Some(ACTION),
            &[
                (SIZE_CLASS_LABEL, TARGET),
                (SIZE_FALLBACK_LABEL, "mojo_compile"),
            ],
        ),
        Some("farm"),
    );
    let usage = ResourceUsage {
        cpu_time: Duration::from_secs(40),
        peak_memory_bytes: 6 * GIB + 1,
        cpu_throttle: None,
        cpu_pressure_some: Some(Duration::from_millis(2500)),
        cpu_peak: None,
        peak_swap_bytes: Some(3 << 20),
        peak_open_files: None,
    };
    let cpu = CpuSeries::new(4, vec![16, 64, 32], 10_000_000, false);
    let memory = MemorySeries::new(4, vec![512, 6144, 2048], 10_000_000, false);
    source.advance(2_000);
    source.run(
        &compile,
        "node-b",
        booked(8000, 4 * GIB),
        (500, 10_000),
        exited(0, Some(usage), (cpu.clone(), memory.clone())),
    );
    source.advance(60_000);
    // A job of a class that names no target, killed at its memory limit, asking for its size.
    let asked = Needs::Shape(Resources::new(2000, GIB + 1, 0, None).unwrap());
    let link = source.queue(
        "link-1",
        spec(
            asked,
            None,
            &[
                (SIZE_CLASS_LABEL, "lib"),
                (SIZE_FALLBACK_LABEL, "rust-link"),
            ],
        ),
        None,
    );
    let memory_end = JobEnd::Memory {
        exit_code: None,
        output: Output::default(),
    };
    source.run(
        &link,
        "node-a",
        booked(2000, 2 * GIB),
        (0, 3000),
        memory_end,
    );
    // The same action again, its history key and label naming one class: no target.
    let same = source.queue(
        "same-1",
        spec(nothing(), Some(TARGET), &[(SIZE_CLASS_LABEL, TARGET)]),
        Some("farm"),
    );
    source.run(
        &same,
        "node-b",
        booked(1000, GIB),
        (0, 2000),
        exited(3, None, (None, None)),
    );
    // Ended by its host's memory, cancelled.
    let host_memory = source.queue("host-memory-1", spec(nothing(), None, &[]), None);
    let ended = JobEnd::HostMemory {
        exit_code: None,
        output: Output::default(),
    };
    source.run(&host_memory, "node-a", booked(1000, GIB), (0, 1000), ended);
    let cancelled = source.queue("cancelled-1", spec(nothing(), None, &[]), None);
    let ended = JobEnd::Cancelled {
        exit_code: None,
        output: Output::default(),
    };
    source.run(&cancelled, "node-a", booked(1000, GIB), (0, 1000), ended);
    // Counted out: on the Mac, booked the whole host, needing the whole host, still running,
    // still queued.
    let mac = source.queue("mac-job", spec(nothing(), None, &[]), None);
    source.run(
        &mac,
        "mac-1",
        booked(1000, GIB),
        (0, 1000),
        exited(0, None, (None, None)),
    );
    let whole = source.queue("whole-booked", spec(nothing(), None, &[]), None);
    source.run(
        &whole,
        "node-a",
        Booked::WholeHost,
        (0, 1000),
        exited(0, None, (None, None)),
    );
    let needs_whole = source.queue("whole-needed", spec(Needs::WholeHost, None, &[]), None);
    source.run(
        &needs_whole,
        "node-b",
        booked(1000, GIB),
        (1000, 1000),
        exited(0, None, (None, None)),
    );
    let running = source.queue("running", spec(nothing(), None, &[]), None);
    source.start(&running, "node-a", booked(1000, GIB), 0);
    source.queue("queued", spec(nothing(), None, &[]), None);
    // At the end of the span: counted out.
    source.advance(1_000_000);
    let late = source.queue("late", spec(nothing(), None, &[]), None);
    source.run(
        &late,
        "node-a",
        booked(1000, GIB),
        (0, 1000),
        exited(0, None, (None, None)),
    );

    let converted = convert(&source.export(), &scratch.0, SPAN).unwrap();
    assert_eq!(converted.read, 12);
    assert_eq!(
        (
            converted.not_run,
            converted.whole_host,
            converted.other_host,
            converted.outside,
            converted.idle_hosts
        ),
        (2, 2, 1, 2, 1)
    );
    let runs = &converted.runs;
    assert_eq!(runs.origin_ms, 1_000);
    assert_eq!(runs.window_ms, (99_000, 999_000));
    assert_eq!(
        runs.hosts,
        [
            Host {
                cpu_millis: 112_000,
                memory_bytes: 384 * GIB,
                swap_bytes: GIB,
                memory_cap_bytes: None,
            },
            Host {
                cpu_millis: 88_000,
                memory_bytes: 256 * GIB,
                swap_bytes: 64 * GIB,
                memory_cap_bytes: Some(250_000_000_000),
            },
        ]
    );
    // The kind is named: a generic word. The other fallback is not.
    assert_eq!(runs.names, BTreeMap::from([(2, "mojo_compile".to_owned())]));
    let compile = &runs.runs[0];
    assert_eq!(
        compile,
        &Run {
            arrive_ms: 50_000,
            wait_ms: 2_000,
            start_ms: 500,
            wall_ms: 10_000,
            end: RunEnd::Ok,
            class: 0,
            target: Some(1),
            kind: Some(2),
            client: 0,
            priority: 3,
            asked_milli: 0,
            asked_mib: 0,
            wall_limit_secs: 900,
            booked_milli: 8000,
            booked_mib: 4096,
            host: 1,
            cpu_usec: 40_000_000,
            peak_mib: 6145,
            peak_swap_mib: Some(3),
            cpu_series: cpu,
            memory_series: memory,
            waited_usec: Some(2_500_000),
        }
    );
    let link = &runs.runs[1];
    assert_eq!((link.class, link.target, link.kind), (3, None, Some(4)));
    assert_eq!(
        (link.asked_milli, link.asked_mib, link.client),
        (2000, 1025, 1)
    );
    assert_eq!(
        (
            link.end,
            link.host,
            link.cpu_usec,
            link.peak_swap_mib,
            link.waited_usec
        ),
        (RunEnd::Memory, 0, 0, None, None)
    );
    let same = &runs.runs[2];
    assert_eq!(
        (same.class, same.target, same.client, same.end),
        (1, None, 0, RunEnd::Failed)
    );
    let ends: Vec<RunEnd> = runs.runs[3..].iter().map(|run| run.end).collect();
    assert_eq!(ends, [RunEnd::HostMemory, RunEnd::Cancelled]);
    assert_eq!(runs.runs.len(), 5);
}

/// Asserts that `runs --hosts` keeps the hosts it names, numbered again from 1 with their runs,
/// and refuses by name a host the pool does not have.
#[test]
fn the_runs_command_keeps_the_hosts_it_names_and_refuses_one_the_pool_lacks() {
    let scratch = Scratch::new("hosts");
    let source = Source::new(&scratch.0);
    source.host("node-a", (Some(shape(8_000, 16 * GIB, &LINUX)), None), None);
    source.host("node-b", (Some(shape(8_000, 16 * GIB, &LINUX)), None), None);
    source.advance(SPAN.window_ms);
    for (id, host) in [("a-1", "node-a"), ("b-1", "node-b")] {
        let job = source.queue(id, spec(nothing(), None, &[]), None);
        source.run(
            &job,
            host,
            booked(1000, GIB),
            (0, 1000),
            exited(0, None, (None, None)),
        );
    }
    let rows = scratch.0.join("rows.tsv");
    std::fs::write(&rows, source.export()).unwrap();
    let out = scratch.0.join("runs.txt");
    let said = |hosts: &str| {
        let line = [
            "js-cpu-replay",
            "runs",
            "--rows",
            rows.to_str().unwrap(),
            "--scratch",
            scratch.0.to_str().unwrap(),
            "--from-ms",
            "1000",
            "--window-ms",
            "100000",
            "--to-ms",
            "1000000",
            "--hosts",
            hosts,
            "--out",
            out.to_str().unwrap(),
        ];
        let mut said = Vec::new();
        js_cpu_replay::run(
            &js_cpu_replay::Cli::try_parse_from(line).unwrap(),
            &mut said,
        )
        .map(|()| String::from_utf8(said).unwrap())
    };
    assert_eq!(
        said("2").unwrap(),
        "2 job rows: 1 runs on 1 hosts; 0 did not run, 0 needed the whole host, 0 ran outside \
         the Linux x86-64 pool, 0 were submitted outside the span; 0 hosts of the pool ran none\n"
    );
    let runs = js_cpu_replay::runs::parse(&std::fs::read_to_string(&out).unwrap()).unwrap();
    assert_eq!(runs.hosts.len(), 1);
    assert_eq!(runs.runs.len(), 1);
    assert_eq!(runs.runs[0].host, 0);
    // node-b's run: submitted at 101 s, after node-a's ran its second, 100 s after the origin.
    assert_eq!(runs.runs[0].arrive_ms, 100_000);
    assert_eq!(
        said("3").unwrap_err().to_string(),
        "--hosts 3: the pool has 2 hosts"
    );
}

#[test]
fn rows_that_do_not_read_are_named() {
    let scratch = Scratch::new("errors");
    assert_eq!(
        convert("job/a", &scratch.0, SPAN).unwrap_err(),
        RowsError::Line {
            line: 1,
            what: "no tab"
        }
    );
    assert!(matches!(
        convert("job/not an id\tAAAA", &scratch.0, SPAN),
        Err(RowsError::Row { .. })
    ));
    let garbage = format!("job/a-1\t{}", STANDARD.encode([1, 2, 3]));
    assert!(
        matches!(convert(&garbage, &scratch.0, SPAN), Err(RowsError::Row { job, .. }) if job == "a-1")
    );
    let missing = scratch.0.join("missing");
    assert!(matches!(
        convert("", &missing, SPAN),
        Err(RowsError::Store(_))
    ));
}

#[test]
fn an_allocation_row_that_does_not_read_is_named_by_its_job() {
    let scratch = Scratch::new("allocation");
    let source = Source::new(&scratch.0);
    source.queue("a-1", spec(nothing(), None, &[]), None);
    let job = source.export();
    let text = format!("{job}\nalloc/a-1\t{}", STANDARD.encode([1, 2, 3]));
    assert!(
        matches!(convert(&text, &scratch.0, SPAN), Err(RowsError::Row { job, .. }) if job == "a-1")
    );
}

#[test]
fn only_a_short_lowercase_word_is_readable() {
    assert!(readable("mojo_compile"));
    assert!(readable("a"));
    assert!(readable("x86_64"));
    assert!(readable(&"a".repeat(40)));
    assert!(!readable(&"a".repeat(41)));
    assert!(!readable(""));
    assert!(!readable("1st"));
    assert!(!readable("Rust"));
    assert!(!readable("rust-link"));
    assert!(!readable("//sql/shell:run"));
}
