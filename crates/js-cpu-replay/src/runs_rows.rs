//! The runs of a placement replay ([`crate::runs`]) from an export of the job service's store:
//! its job rows (`job/<id>`), its allocation rows (`alloc/<id>`) and its host rows (`node/<host>`),
//! one row per line as `key<TAB>base64(value)`, read through a scratch store with the job store's
//! own reader, as [`crate::rows`] reads them.
//!
//! A job becomes a run when it ran (its row holds a result with a start and an end, and its
//! allocation names the host it ran on), it shared its host (it neither needed nor was booked the
//! whole host), it ran on a host of the Linux x86-64 pool (a host row whose shape names `os` as
//! `linux` and `arch` as `x86_64`), and it was submitted from the start of the teaching to the end
//! of the window. The hosts of the runs are those host rows, numbered in the order of their names.
//!
//! The runs name no job, host, client or class: a class is the dense index of its name (the
//! action's history key, its `size-class` label or its `size-fallback` label) in the order the
//! runs first name it, and a client the dense index of its name. Only a kind whose name is a
//! generic word ([`readable`], such as `mojo_compile`) keeps its name, as a `# name` line.

use std::collections::BTreeMap;
use std::path::Path;

use js_jobs::{Booked, JobRecord, JobStore, Needs, ResultReason};
use js_sched_placer::sizes::class_name;
use js_state::sqlite::SqliteStore;
use js_types::{SIZE_CLASS_LABEL, SIZE_FALLBACK_LABEL};

use crate::rows::{RowsError, ms, row_error, scratch_store, usec};
use crate::runs::{Host, Run, RunEnd, Runs};

/// The span of an export the runs are taken from, in milliseconds since the Unix epoch.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Span {
    /// The first submit the runs keep: the runs before the window teach the placer.
    pub from_ms: u64,
    /// The start of the window the replay measures.
    pub window_ms: u64,
    /// The end of the window: the runs keep no job submitted at or after it.
    pub to_ms: u64,
}

/// The runs of an export and how its job rows were counted.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Converted {
    /// The runs.
    pub runs: Runs,
    /// Job rows read.
    pub read: usize,
    /// Job rows of a job that did not run, or whose allocation is not in the export.
    pub not_run: usize,
    /// Job rows of a job that needed or was booked the whole host.
    pub whole_host: usize,
    /// Job rows of a job that ran on a host outside the Linux x86-64 pool.
    pub other_host: usize,
    /// Job rows of a job submitted before the span or at or after its end.
    pub outside: usize,
    /// Hosts of the pool that ran none of the runs, which the runs leave out.
    pub idle_hosts: usize,
}

/// One MiB.
const MIB: u64 = 1 << 20;

/// `bytes` in MiB, rounded up.
fn mib(bytes: u64) -> u64 {
    bytes.div_ceil(MIB)
}

/// Whether `name` is a generic word a file of runs may keep: 1 to 40 lowercase letters, digits
/// and underscores, opening with a letter.
#[must_use]
pub fn readable(name: &str) -> bool {
    let mut chars = name.chars();
    chars.next().is_some_and(|first| first.is_ascii_lowercase())
        && name.len() <= 40
        && chars.all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '_')
}

/// The runs of the rows of `text` in `span`, read through a scratch store made in the directory
/// `scratch` (its file [`crate::rows::SCRATCH_FILE`] is written over).
///
/// # Errors
/// [`RowsError`] for a line that is not a row, a scratch store that fails, or a row the job
/// store does not read.
pub fn convert(text: &str, scratch: &Path, span: Span) -> Result<Converted, RowsError> {
    let kept = [
        js_jobs::keys::JOB,
        js_jobs::keys::ALLOCATION,
        js_jobs::keys::NODE,
    ];
    let (jobs, ids) = scratch_store(text, scratch, &kept)?;
    let hosts = pool(&jobs)?;
    let mut converted = Converted {
        read: ids.len(),
        ..Converted::default()
    };
    let mut ran = Vec::new();
    for id in &ids {
        let job = jobs.get_job(id).map_err(|e| row_error(id, &e))?;
        let allocation = jobs.get_allocation(id).map_err(|e| row_error(id, &e))?;
        let (Some(job), Some(allocation)) = (job, allocation) else {
            converted.not_run += 1;
            continue;
        };
        let Some(times) = Times::of(&job) else {
            converted.not_run += 1;
            continue;
        };
        let Booked::Shape {
            cpu_millis,
            memory_bytes,
            ..
        } = allocation.booked
        else {
            converted.whole_host += 1;
            continue;
        };
        let Needs::Shape(asked) = &job.spec.needs else {
            converted.whole_host += 1;
            continue;
        };
        let Some(host) = hosts.keys().position(|host| *host == allocation.host) else {
            converted.other_host += 1;
            continue;
        };
        if times.submitted < span.from_ms || times.submitted >= span.to_ms {
            converted.outside += 1;
            continue;
        }
        let asked = (asked.cpu_millis(), mib(asked.memory_bytes()));
        let booked = (cpu_millis, mib(memory_bytes));
        ran.push((times, job, (asked, booked), host));
    }
    ran.sort_by(|(a, job_a, ..), (b, job_b, ..)| {
        (a.submitted, &job_a.id).cmp(&(b.submitted, &job_b.id))
    });
    let mut names = Names::default();
    let runs = ran
        .into_iter()
        .map(|(times, job, (asked, booked), host)| {
            let host = u32::try_from(host).unwrap_or(u32::MAX);
            names.run_of(&job, times, span.from_ms, (asked, booked, host))
        })
        .collect();
    converted.runs = Runs {
        origin_ms: span.from_ms,
        window_ms: (
            span.window_ms.saturating_sub(span.from_ms),
            span.to_ms.saturating_sub(span.from_ms),
        ),
        hosts: hosts.into_values().collect(),
        names: names.readable,
        runs,
    };
    let pool_size = converted.runs.hosts.len();
    let run_on = converted.runs.hosts_run_on();
    converted.runs.keep_hosts(&run_on);
    converted.idle_hosts = pool_size - run_on.len();
    Ok(converted)
}

/// The hosts of the Linux x86-64 pool the host rows of `jobs` name, by name.
fn pool(jobs: &JobStore<SqliteStore>) -> Result<BTreeMap<js_types::HostId, Host>, RowsError> {
    let unread = RowsError::Store("the host rows did not read from the scratch store".to_owned());
    let (_, rows) = jobs.nodes().ok().ok_or(unread)?;
    let mut hosts = BTreeMap::new();
    for row in rows {
        let record = row.record;
        let Some(shape) = record.shape.as_ref().or(record.claim.as_ref()) else {
            continue;
        };
        let caps = shape.capabilities();
        let linux = caps.get("os").map(String::as_str) == Some("linux");
        let x86 = caps.get("arch").map(String::as_str) == Some("x86_64");
        if !(linux && x86) {
            continue;
        }
        let claimed = record.claim.as_ref().map(js_types::Shape::capabilities);
        let cap = |key: &str| {
            let value = claimed.and_then(|caps| caps.get(key)).or(caps.get(key));
            value.and_then(|value| value.parse::<u64>().ok())
        };
        let host = Host {
            cpu_millis: shape.resources().cpu_millis(),
            memory_bytes: shape.resources().memory_bytes(),
            swap_bytes: cap(js_types::SWAP_BYTES_KEY)
                .or(record.swap_bytes)
                .unwrap_or(0),
            memory_cap_bytes: cap("memory-cap-bytes"),
        };
        hosts.insert(record.host, host);
    }
    Ok(hosts)
}

/// When a job was submitted, placed, started and ended, in milliseconds of the store's clock.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Times {
    submitted: u64,
    placed: u64,
    started: u64,
    ended: u64,
}

impl Times {
    /// The times of `job`, when it holds a result and was placed, started and ended.
    fn of(job: &JobRecord) -> Option<Times> {
        job.result.as_ref()?;
        let started = ms(job.started_at?);
        let placed = job.placed_at.map_or(started, ms);
        Some(Times {
            submitted: ms(job.submitted_at),
            placed,
            started,
            ended: ms(job.ended_at?),
        })
    }
}

/// The dense indices of the class and client names the runs name, and the readable names of the
/// kinds.
#[derive(Debug, Default)]
struct Names {
    classes: BTreeMap<String, u32>,
    clients: BTreeMap<String, u32>,
    readable: BTreeMap<u32, String>,
}

impl Names {
    /// The index of `name` in `table`, a new one when it names none yet.
    fn index(table: &mut BTreeMap<String, u32>, name: &str) -> u32 {
        let next = u32::try_from(table.len()).unwrap_or(u32::MAX);
        *table.entry(name.to_owned()).or_insert(next)
    }

    /// The index of the class `name`.
    fn class(&mut self, name: &str) -> u32 {
        Self::index(&mut self.classes, name)
    }

    /// The run of `job`, which ran on the host `host` at `times`, asked for `asked` and was booked
    /// `booked` (CPU in millicores, memory in MiB), its times since `origin`.
    fn run_of(
        &mut self,
        job: &JobRecord,
        times: Times,
        origin: u64,
        (asked, booked, host): ((u64, u64), (u64, u64), u32),
    ) -> Run {
        let labels = &job.spec.labels;
        let own = class_name(job);
        let class = self.class(&own);
        let target = job
            .spec
            .history_key
            .as_ref()
            .and(labels.get(SIZE_CLASS_LABEL))
            .map(|target| self.class(target))
            .filter(|target| *target != class);
        let kind = labels.get(SIZE_FALLBACK_LABEL).map(|kind| {
            let index = self.class(kind);
            if readable(kind) {
                self.readable.insert(index, kind.to_owned());
            }
            index
        });
        let client = job.client.as_ref().map_or("", |client| client.as_str());
        let result = job.result.as_ref();
        let usage = result.and_then(|result| result.usage);
        Run {
            arrive_ms: times.submitted.saturating_sub(origin),
            wait_ms: times.placed.saturating_sub(times.submitted),
            start_ms: times.started.saturating_sub(times.placed),
            wall_ms: times.ended.saturating_sub(times.started),
            end: end_of(result.map(|result| (result.reason, result.exit_code))),
            class,
            target,
            kind,
            client: Self::index(&mut self.clients, client),
            priority: job.priority,
            asked_milli: asked.0,
            asked_mib: asked.1,
            wall_limit_secs: job.spec.wall_limit_secs,
            booked_milli: booked.0,
            booked_mib: booked.1,
            host,
            cpu_usec: usage.map_or(0, |usage| usec(usage.cpu_time)),
            peak_mib: usage.map_or(0, |usage| mib(usage.peak_memory_bytes)),
            peak_swap_mib: usage.and_then(|usage| usage.peak_swap_bytes).map(mib),
            cpu_series: result.and_then(|result| result.cpu_series.clone()),
            memory_series: result.and_then(|result| result.memory_series.clone()),
            waited_usec: usage.and_then(|usage| usage.cpu_pressure_some).map(usec),
        }
    }
}

/// The end of a run that ended for `reason` with `exit_code`.
fn end_of(ended: Option<(ResultReason, Option<i32>)>) -> RunEnd {
    match ended {
        Some((ResultReason::Exit, Some(0))) => RunEnd::Ok,
        Some((ResultReason::Memory, _)) => RunEnd::Memory,
        Some((ResultReason::HostMemory, _)) => RunEnd::HostMemory,
        Some((ResultReason::Cancelled, _)) => RunEnd::Cancelled,
        _ => RunEnd::Failed,
    }
}
