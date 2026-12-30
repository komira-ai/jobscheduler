//! The recorded load the `recorded` test plays: a part of the farm's recorded runs, read from the
//! file of runs that js-cpu-replay's placement replay gate is checked in with
//! (`crates/js-cpu-replay/tests/fixtures/placement.runs.gz`, `docs/design/placement-replay.md`),
//! by that crate's own reader ([`js_cpu_replay::runs`]).
//!
//! The file names no job, host, target or person: its hosts are indices, played here as
//! `host-1` to `host-N` in index order, each with the cores, memory and swap the file records;
//! its classes are indices, named here `class-<n>` as the replay names them. A part
//! ([`Part`]) opens and closes at two times of the file, and the plan of it ([`Plan`]) is:
//!
//! - the **teaching**: the runs that ended before the opening, of the classes, target classes
//!   and kinds that a run of the part has, at most [`Part::keep`] of each (the last to end;
//!   [`js_cpu_replay::runs::Runs::keep_last_taught`]), in the order they ended. Each is held for
//!   no time and reports its recorded usage and series, so the server learns its classes before
//!   the part as it had on the farm;
//! - the **play**: every run that arrived from the opening to the close, in arrival order, each
//!   submitted at its recorded time after the opening, held for its recorded wall time and
//!   reporting the memory its recorded series says it holds at each age, then its usage and
//!   series.
//!
//! A run that arrived before the opening and ended after it is in neither: the hosts open
//! empty. A job's id names its part of the plan and its place in it (`teach-00007`,
//! `run-00012`).

use std::collections::BTreeMap;
use std::io::Read;

use flate2::read::GzDecoder;
use js_cpu_replay::runs::{self, Run, Runs, RunsError};

use crate::measured::Measured;

/// The file of runs, as js-cpu-replay's gate has it checked in.
pub const RECORDED: &[u8] = include_bytes!("../../js-cpu-replay/tests/fixtures/placement.runs.gz");

/// The labels a recorded run is submitted with: its class (or its target's), and its kind as its
/// fallback, as the server reads them.
pub use js_types::{SIZE_CLASS_LABEL, SIZE_FALLBACK_LABEL};

/// A part of a file of runs: when it opens and closes, in milliseconds since the file's origin,
/// and how many runs of each class, target class and kind teach the server before it opens.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Part {
    /// The opening: the first arrival played, and the time the part's clock counts from.
    pub open_ms: u64,
    /// The close: no run arriving at or after it is played, and the test ends there.
    pub close_ms: u64,
    /// How many of the runs ending before the opening teach each class, target class and kind.
    pub keep: usize,
}

/// The recorded day's evening burst: 2026-12-28 19:19Z to 19:36Z (the file's origin is
/// 2026-12-27 16:00Z), the 1,458 runs that arrived in it, about forty of them new test targets
/// sized by their kind and holding 6 to 22 GB for up to 17 minutes. Placed as the farm placed
/// them, every host held more than its memory, two of them for four minutes or more, at 19:27Z
/// to 19:34Z. The farm had next to nothing running at the opening (three runs, which the plan
/// leaves out). The last 64 runs of each class, target class and kind that ran in it teach the
/// server first.
pub const EVENING_BURST: Part = Part {
    open_ms: 98_340_000,
    close_ms: 99_360_000,
    keep: 64,
};

/// Why the file of runs does not read.
#[derive(Debug, thiserror::Error)]
pub enum ReadError {
    /// It is not gzip'd text.
    #[error("the file of runs does not unpack: {0}")]
    Unpack(std::io::Error),
    /// Its text is not a file of runs.
    #[error("the file of runs does not read: {0}")]
    Runs(#[from] RunsError),
}

/// The runs of the gzip'd file `gz`.
///
/// # Errors
///
/// [`ReadError::Unpack`] when it is not gzip'd UTF-8 text; [`ReadError::Runs`] when its text is
/// not a file of runs.
pub fn read(gz: &[u8]) -> Result<Runs, ReadError> {
    let mut text = String::new();
    GzDecoder::new(gz)
        .read_to_string(&mut text)
        .map_err(ReadError::Unpack)?;
    Ok(runs::parse(&text)?)
}

/// A host the stand-ins play, as the file records it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Host {
    /// Its name: `host-<its index in the file, from 1>`.
    pub name: String,
    /// Its CPU, in thousandths of a core.
    pub cpu_millis: u64,
    /// Its memory, in bytes: what the farm's pool booked of it.
    pub memory_bytes: u64,
    /// Its swap, in bytes.
    pub swap_bytes: u64,
    /// The memory cap its agent reported on its jobs, when it reported one.
    pub memory_cap_bytes: Option<u64>,
}

/// A job of the plan: its id and its recorded run.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Job {
    /// Its id.
    pub id: String,
    /// Its run.
    pub run: Run,
}

impl Job {
    /// When it is submitted, in milliseconds after the part's opening: its recorded arrival
    /// (0 for a teaching run).
    #[must_use]
    pub fn at_ms(&self, part: Part) -> u64 {
        self.run.arrive_ms.saturating_sub(part.open_ms)
    }
}

/// What a job is submitted with besides its id: its history key and labels, as the farm's
/// client named its classes, what it asks for, its wall limit and its priority.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Submit {
    /// Its history key: its own class, when it has a target class besides.
    pub history_key: Option<String>,
    /// Its labels: [`SIZE_CLASS_LABEL`] and, when it has a kind, [`SIZE_FALLBACK_LABEL`].
    pub labels: BTreeMap<String, String>,
    /// The CPU it asks for, in thousandths of a core; 0 leaves it to its classes.
    pub cpu_millis: u64,
    /// The memory it asks for, in bytes; 0 leaves it to its classes.
    pub memory_bytes: u64,
    /// Its wall limit, in seconds: at least 1.
    pub wall_limit_secs: u64,
    /// Its priority.
    pub priority: i32,
}

/// The name of class `class`: one namespace for a run's own class, its target class and its
/// kind, as the placement replay names them.
#[must_use]
pub fn class_name(class: u32) -> String {
    format!("class-{class}")
}

/// What `run` is submitted with: a run whose class has a target class is keyed by its own
/// class and labelled with its target's; one without is labelled with its class alone; its kind,
/// when it has one, is its fallback label.
#[must_use]
pub fn submit_of(run: &Run) -> Submit {
    let mut labels = BTreeMap::new();
    let history_key = match run.target {
        Some(target) => {
            labels.insert(SIZE_CLASS_LABEL.to_owned(), class_name(target));
            Some(class_name(run.class))
        }
        None => {
            labels.insert(SIZE_CLASS_LABEL.to_owned(), class_name(run.class));
            None
        }
    };
    if let Some(kind) = run.kind {
        labels.insert(SIZE_FALLBACK_LABEL.to_owned(), class_name(kind));
    }
    Submit {
        history_key,
        labels,
        cpu_millis: run.asked_milli,
        memory_bytes: run.asked_mib * crate::profile::MIB,
        wall_limit_secs: run.wall_limit_secs.max(1),
        priority: run.priority,
    }
}

/// The plan of a part: its hosts, the runs that teach the server before it, and the runs it plays.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Plan {
    /// The part.
    pub part: Part,
    /// The hosts, in index order.
    pub hosts: Vec<Host>,
    /// The teaching runs, in the order they ended.
    pub teach: Vec<Job>,
    /// The runs played, in arrival order.
    pub play: Vec<Job>,
    /// Each job's place: whether it teaches, and its index in its list.
    by_id: BTreeMap<String, (bool, usize)>,
}

impl Plan {
    /// The plan of `part` of `runs`.
    #[must_use]
    pub fn of(runs: &Runs, part: Part) -> Plan {
        let mut cut = runs.clone();
        cut.runs.retain(|run| run.arrive_ms < part.close_ms);
        cut.keep_last_taught(part.open_ms, part.keep);
        let mut teach: Vec<&Run> = cut
            .runs
            .iter()
            .filter(|run| run.end_ms() < part.open_ms)
            .collect();
        // Stable: of two that end together, the earlier in the file first.
        teach.sort_by_key(|run| run.end_ms());
        let job = |word: &str, at: usize, run: &Run| Job {
            id: format!("{word}-{at:05}"),
            run: run.clone(),
        };
        let teach: Vec<Job> = teach
            .into_iter()
            .enumerate()
            .map(|(at, run)| job("teach", at, run))
            .collect();
        let play: Vec<Job> = cut
            .runs
            .iter()
            .filter(|run| run.arrive_ms >= part.open_ms)
            .enumerate()
            .map(|(at, run)| job("run", at, run))
            .collect();
        let hosts = cut
            .hosts
            .iter()
            .enumerate()
            .map(|(at, host)| Host {
                name: format!("host-{}", at + 1),
                cpu_millis: host.cpu_millis,
                memory_bytes: host.memory_bytes,
                swap_bytes: host.swap_bytes,
                memory_cap_bytes: host.memory_cap_bytes,
            })
            .collect();
        let by_id = teach
            .iter()
            .enumerate()
            .map(|(at, job)| (job.id.clone(), (true, at)))
            .chain(
                play.iter()
                    .enumerate()
                    .map(|(at, job)| (job.id.clone(), (false, at))),
            )
            .collect();
        Plan {
            part,
            hosts,
            teach,
            play,
            by_id,
        }
    }

    /// The job `id`, and whether it teaches; `None` for an id the plan has not.
    #[must_use]
    pub fn job(&self, id: &str) -> Option<(&Job, bool)> {
        let (teaches, at) = *self.by_id.get(id)?;
        let list = if teaches { &self.teach } else { &self.play };
        Some((&list[at], teaches))
    }

    /// What the job `id` measures: its recorded run, held for no time when it teaches.
    #[must_use]
    pub fn measured(&self, id: &str) -> Option<Measured> {
        let (job, teaches) = self.job(id)?;
        let mut measured = Measured::of_run(&job.run);
        if teaches {
            measured.wall_ms = 0;
        }
        Some(measured)
    }

    /// The host named `name`.
    #[must_use]
    pub fn host(&self, name: &str) -> Option<&Host> {
        self.hosts.iter().find(|host| host.name == name)
    }

    /// How many of the runs played the farm had started `until_ms` after the opening, as it
    /// recorded them: their arrival, wait and start delay.
    #[must_use]
    pub fn farm_started_by(&self, until_ms: u64) -> usize {
        let until = self.part.open_ms + until_ms;
        self.play
            .iter()
            .filter(|job| job.run.arrive_ms + job.run.wait_ms + job.run.start_ms < until)
            .count()
    }
}
