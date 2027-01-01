//! The runs of a placement replay: the farm's recorded jobs with what the placer needs to place
//! them again (their class keys, what they asked for) and what they really used over their life
//! (their CPU and memory series), with the hosts they ran on (`docs/design/placement-replay.md`).
//!
//! The file follows the conventions of the CPU trace ([`crate::trace`]): no job id, host name,
//! label, command or person; hosts are indices `0..`, a class (an action's class, a target class,
//! a kind) is a dense index in order of first appearance, and times are milliseconds since the
//! file's origin. It is header lines, each opening with `#`, then one line per run in arrival
//! order, its fields separated by tabs in the order of the fields of [`Run`]: a number in
//! decimal, an absent value as `-`. A line of one field fewer, without the last (`waited_usec`),
//! is a run written before that field was: its waiting is not known. The header lines are, in
//! this order:
//!
//! - [`HEADER`];
//! - `# origin-ms <n>`: the origin, in milliseconds since the Unix epoch (the placer's days are
//!   counted from it);
//! - `# window-ms <from> <to>`: the window the replay measures, in milliseconds since the origin;
//!   the runs that arrive before it teach the placer before it opens;
//! - one `# host <cpu_millis> <memory_bytes> <swap_bytes> <memory_cap_bytes or ->` per host, in
//!   index order;
//! - any number of `# name <class> <text>`, the readable name of a class that is a generic kind
//!   (such as `mojo_compile`).
//!
//! A series is written as the CPU trace writes one: its granularity, its run in microseconds,
//! `whole` or `partial`, then (memory only) `swap` or `noswap`, then its points separated by
//! commas, the fields separated by colons.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write as _;

use js_types::{CpuSeries, MemorySeries};

use crate::trace::{absent_or, number, series_of, series_text, shown};

/// The first line of a file of runs.
pub const HEADER: &str = "# js-cpu-replay runs 1";

/// How a run ended, as far as the placer's history is concerned.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RunEnd {
    /// It exited with code 0: it teaches its classes.
    Ok,
    /// A non-zero exit, its wall limit or a failed input: it teaches its classes nothing.
    Failed,
    /// It was stopped at its own memory limit: it raises its classes' memory.
    Memory,
    /// It was stopped because its host ran out of memory: it teaches its classes a peak.
    HostMemory,
    /// It was cancelled while it ran.
    Cancelled,
}

impl RunEnd {
    /// Every end, in the order of their words.
    pub const ALL: [RunEnd; 5] = [
        RunEnd::Ok,
        RunEnd::Failed,
        RunEnd::Memory,
        RunEnd::HostMemory,
        RunEnd::Cancelled,
    ];

    /// The word of the end in a run's line.
    #[must_use]
    pub fn word(self) -> &'static str {
        match self {
            RunEnd::Ok => "ok",
            RunEnd::Failed => "failed",
            RunEnd::Memory => "memory",
            RunEnd::HostMemory => "host-memory",
            RunEnd::Cancelled => "cancelled",
        }
    }

    /// The end a line's word names.
    fn of(word: &str) -> Option<RunEnd> {
        RunEnd::ALL.into_iter().find(|end| end.word() == word)
    }
}

/// A host the runs ran on, as the pool booked it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Host {
    /// Its CPU, in millicores.
    pub cpu_millis: u64,
    /// Its whole memory, in bytes, before the pool's schedulable share.
    pub memory_bytes: u64,
    /// The swap its agent reported, in bytes.
    pub swap_bytes: u64,
    /// The memory cap its agent reported on its jobs (`memory-cap-bytes`), when it reported one.
    pub memory_cap_bytes: Option<u64>,
}

/// One recorded run.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Run {
    /// When it was submitted, in milliseconds since the origin.
    pub arrive_ms: u64,
    /// How long it waited before it was placed, as recorded.
    pub wait_ms: u64,
    /// How long it took from its placement to its start, as recorded.
    pub start_ms: u64,
    /// How long it ran, as recorded.
    pub wall_ms: u64,
    /// How it ended.
    pub end: RunEnd,
    /// Its class: the action's own class (its history key), else its target class, as an index.
    pub class: u32,
    /// Its target class (its `size-class` label) when its class is an action's own and the label
    /// names another class, as an index.
    pub target: Option<u32>,
    /// Its kind (its `size-fallback` label) when it names one other than its class, as an index.
    pub kind: Option<u32>,
    /// Its client, as an index.
    pub client: u32,
    /// Its priority.
    pub priority: i32,
    /// The CPU it asked for, in millicores; 0 when it left its CPU to its classes' history.
    pub asked_milli: u64,
    /// The memory it asked for, in MiB; 0 when it left its memory to its classes' history.
    pub asked_mib: u64,
    /// Its wall limit, in seconds.
    pub wall_limit_secs: u64,
    /// The CPU it was booked, as recorded, in millicores.
    pub booked_milli: u64,
    /// The memory it was booked, as recorded, in MiB.
    pub booked_mib: u64,
    /// The host it ran on, as an index.
    pub host: u32,
    /// The CPU time it used, in microseconds.
    pub cpu_usec: u64,
    /// The most memory it held, as its usage recorded it, in MiB.
    pub peak_mib: u64,
    /// The most swap it held, as its usage recorded it, in MiB, when recorded.
    pub peak_swap_mib: Option<u64>,
    /// Its CPU over its run, as its host recorded it.
    pub cpu_series: Option<CpuSeries>,
    /// Its memory over its run, as its host recorded it.
    pub memory_series: Option<MemorySeries>,
    /// How long some task of it waited for a CPU over its run, in microseconds (the `some` total
    /// of its group's `cpu.pressure`, as its usage recorded it), when recorded.
    pub waited_usec: Option<u64>,
}

/// A file of runs.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Runs {
    /// The origin of its times, in milliseconds since the Unix epoch.
    pub origin_ms: u64,
    /// The window the replay measures, from and to, in milliseconds since the origin.
    pub window_ms: (u64, u64),
    /// The hosts, by index.
    pub hosts: Vec<Host>,
    /// The readable names of the classes that have one, by class.
    pub names: BTreeMap<u32, String>,
    /// The runs, in arrival order.
    pub runs: Vec<Run>,
}

impl Run {
    /// When it ended, in milliseconds since the origin: its arrival, wait, start delay and wall
    /// time. A run [`parse`] reads always ends at or before `u64::MAX`, as it refuses one whose
    /// end would pass it; a run made in code whose end would pass it ends at `u64::MAX`, after
    /// every other run.
    #[must_use]
    pub fn end_ms(&self) -> u64 {
        self.checked_end_ms().unwrap_or(u64::MAX)
    }

    /// When it ended, as [`Run::end_ms`]; else the field whose addition takes its end past
    /// `u64::MAX`, as a file of runs refuses it.
    fn checked_end_ms(&self) -> Result<u64, &'static str> {
        self.arrive_ms
            .checked_add(self.wait_ms)
            .ok_or("wait_ms takes its end past u64::MAX ms")?
            .checked_add(self.start_ms)
            .ok_or("start_ms takes its end past u64::MAX ms")?
            .checked_add(self.wall_ms)
            .ok_or("wall_ms takes its end past u64::MAX ms")
    }

    /// The classes it teaches: its class, its target class and its kind.
    fn keys(&self) -> impl Iterator<Item = u32> {
        std::iter::once(self.class)
            .chain(self.target)
            .chain(self.kind)
    }
}

impl Runs {
    /// Of the runs that ended before `cut_ms`, keeps only those among the last `keep` to end of
    /// their class, of their target class or of their kind, for a class, target class or kind
    /// that a run ending at or after `cut_ms` has: all a placer that keeps a class's last `keep`
    /// runs learns from them for the runs it then places. Every run that ends at or after
    /// `cut_ms` stays, and the runs kept stay in arrival order.
    pub fn keep_last_taught(&mut self, cut_ms: u64, keep: usize) {
        let later: BTreeSet<u32> = self
            .runs
            .iter()
            .filter(|run| run.end_ms() >= cut_ms)
            .flat_map(Run::keys)
            .collect();
        let mut taught: Vec<usize> = (0..self.runs.len())
            .filter(|index| self.runs[*index].end_ms() < cut_ms)
            .collect();
        // The last to end first; of two that end together, the later in the file first.
        taught.sort_by_key(|index| std::cmp::Reverse((self.runs[*index].end_ms(), *index)));
        let mut seen: BTreeMap<u32, usize> = BTreeMap::new();
        let mut dropped = vec![false; self.runs.len()];
        for index in taught {
            let run = &self.runs[index];
            let wanted = run
                .keys()
                .any(|key| later.contains(&key) && seen.get(&key).copied().unwrap_or(0) < keep);
            for key in run.keys() {
                *seen.entry(key).or_insert(0) += 1;
            }
            dropped[index] = !wanted;
        }
        let mut index = 0;
        self.runs.retain(|_| {
            index += 1;
            !dropped[index - 1]
        });
    }

    /// Keeps only the hosts of `hosts` (by index) and the runs that ran on them, the hosts
    /// numbered again in their order.
    pub fn keep_hosts(&mut self, hosts: &BTreeSet<u32>) {
        let mut index = 0u32;
        self.hosts.retain(|_| {
            index += 1;
            hosts.contains(&(index - 1))
        });
        self.runs.retain(|run| hosts.contains(&run.host));
        for run in &mut self.runs {
            // Its new number: how many kept hosts come before it.
            run.host = hosts.range(..run.host).fold(0, |count, _| count + 1);
        }
    }

    /// The hosts (by index) that a run ran on.
    #[must_use]
    pub fn hosts_run_on(&self) -> BTreeSet<u32> {
        self.runs.iter().map(|run| run.host).collect()
    }
}

/// Why a file of runs does not read.
#[derive(Debug, PartialEq, Eq, thiserror::Error)]
pub enum RunsError {
    /// The first line is not [`HEADER`].
    #[error("the first line is not {HEADER:?}")]
    Header,
    /// A line does not hold what its place says.
    #[error("line {line}: {what}")]
    Line {
        /// The 1-based line number.
        line: usize,
        /// What is wrong with it.
        what: &'static str,
    },
}

/// The fields of a run's line; a line of the first version has one fewer, without `waited_usec`.
const FIELDS: usize = 22;

/// What a line that is no run is refused as.
const NOT_A_RUN: &str = "not a run of 21 or 22 fields";

/// The runs of `text`.
///
/// # Errors
/// [`RunsError`] for a wrong header, a header line out of its place or not well formed, a line
/// that is not a run (a series of granularity 0 is not well formed), a run whose end would pass
/// `u64::MAX` milliseconds, or a run that arrives before the one above it.
pub fn parse(text: &str) -> Result<Runs, RunsError> {
    const ORIGIN: &str = "not `# origin-ms <n>`";
    const WINDOW: &str = "not `# window-ms <from> <to>` with from at or before to";
    let lines: Vec<&str> = text.lines().collect();
    if lines.first() != Some(&HEADER) {
        return Err(RunsError::Header);
    }
    let bad = |line, what| RunsError::Line { line, what };
    let numbers = |at: usize, prefix: &str, what| {
        let fields = lines.get(at).and_then(|line| line.strip_prefix(prefix));
        let numbers = fields.and_then(|fields| {
            fields
                .split(' ')
                .map(number::<u64>)
                .collect::<Option<Vec<u64>>>()
        });
        numbers.ok_or(bad(at + 1, what))
    };
    let origin_ms = match numbers(1, "# origin-ms ", ORIGIN)?.as_slice() {
        [origin] => *origin,
        _ => return Err(bad(2, ORIGIN)),
    };
    let window_ms = match numbers(2, "# window-ms ", WINDOW)?.as_slice() {
        [from, to] if from <= to => (*from, *to),
        _ => return Err(bad(3, WINDOW)),
    };
    let mut runs = Runs {
        origin_ms,
        window_ms,
        ..Runs::default()
    };
    for (at, line) in lines.iter().enumerate().skip(3) {
        let line_no = at + 1;
        if let Some(host) = line.strip_prefix("# host ") {
            if !runs.names.is_empty() || !runs.runs.is_empty() {
                return Err(bad(line_no, "a host after a name or a run"));
            }
            runs.hosts
                .push(host_of(host).ok_or(bad(line_no, "not a host"))?);
        } else if let Some(name) = line.strip_prefix("# name ") {
            if !runs.runs.is_empty() {
                return Err(bad(line_no, "a name after a run"));
            }
            let (class, name) = name
                .split_once(' ')
                .and_then(|(class, name)| Some((number::<u32>(class)?, name.to_owned())))
                .ok_or(bad(line_no, "not a name"))?;
            runs.names.insert(class, name);
        } else {
            let run = run_of(line).ok_or(bad(line_no, NOT_A_RUN))?;
            run.checked_end_ms().map_err(|what| bad(line_no, what))?;
            if runs
                .runs
                .last()
                .is_some_and(|last| last.arrive_ms > run.arrive_ms)
            {
                return Err(bad(line_no, "it arrives before the line above it"));
            }
            runs.runs.push(run);
        }
    }
    Ok(runs)
}

/// The host of a `# host` line's fields.
fn host_of(fields: &str) -> Option<Host> {
    let fields: Vec<&str> = fields.split(' ').collect();
    let [cpu, memory, swap, cap] = fields.as_slice() else {
        return None;
    };
    Some(Host {
        cpu_millis: number(cpu)?,
        memory_bytes: number(memory)?,
        swap_bytes: number(swap)?,
        memory_cap_bytes: absent_or(cap)?,
    })
}

/// The run of one line, or `None` when it is not one: a line of [`FIELDS`] fields, or of one fewer
/// without the last, whose waiting is not known.
fn run_of(line: &str) -> Option<Run> {
    let mut fields: Vec<&str> = line.split('\t').collect();
    if fields.len() == FIELDS - 1 {
        fields.push("-");
    }
    let fields: [&str; FIELDS] = fields.try_into().ok()?;
    let [
        arrive,
        wait,
        start,
        wall,
        end,
        class,
        target,
        kind,
        client,
        priority,
        asked_milli,
        asked_mib,
        wall_limit,
        booked_milli,
        booked_mib,
        host,
        cpu,
        peak,
        peak_swap,
        cpu_series,
        memory_series,
        waited,
    ] = fields;
    Some(Run {
        arrive_ms: number(arrive)?,
        wait_ms: number(wait)?,
        start_ms: number(start)?,
        wall_ms: number(wall)?,
        end: RunEnd::of(end)?,
        class: number(class)?,
        target: absent_or(target)?,
        kind: absent_or(kind)?,
        client: number(client)?,
        priority: number(priority)?,
        asked_milli: number(asked_milli)?,
        asked_mib: number(asked_mib)?,
        wall_limit_secs: number(wall_limit)?,
        booked_milli: number(booked_milli)?,
        booked_mib: number(booked_mib)?,
        host: number(host)?,
        cpu_usec: number(cpu)?,
        peak_mib: number(peak)?,
        peak_swap_mib: absent_or(peak_swap)?,
        cpu_series: series_of(cpu_series)?,
        memory_series: memory_series_of(memory_series)?,
        waited_usec: absent_or(waited)?,
    })
}

/// `Some(None)` for `-`, `Some(Some(series))` for a well-formed memory series as
/// [`memory_series_text`] writes it, `None` for anything else.
fn memory_series_of(text: &str) -> Option<Option<MemorySeries>> {
    if text == "-" {
        return Some(None);
    }
    let parts: Vec<&str> = text.split(':').collect();
    let [granularity, run, kind, swap, points] = parts.as_slice() else {
        return None;
    };
    let partial = match *kind {
        "whole" => false,
        "partial" => true,
        _ => return None,
    };
    let counts_swap = match *swap {
        "noswap" => false,
        "swap" => true,
        _ => return None,
    };
    let points = if points.is_empty() {
        Vec::new()
    } else {
        points
            .split(',')
            .map(number)
            .collect::<Option<Vec<u32>>>()?
    };
    let mut series = MemorySeries::new(number(granularity)?, points, number(run)?, partial)?;
    series.counts_swap = counts_swap;
    Some(Some(series))
}

/// A memory series as a file of runs writes it.
fn memory_series_text(series: Option<&MemorySeries>) -> String {
    series.map_or_else(
        || "-".to_owned(),
        |series| {
            let points: Vec<String> = series.points.iter().map(u32::to_string).collect();
            let kind = if series.partial { "partial" } else { "whole" };
            let swap = if series.counts_swap { "swap" } else { "noswap" };
            format!(
                "{}:{}:{kind}:{swap}:{}",
                series.granularity_secs,
                series.run_usec,
                points.join(",")
            )
        },
    )
}

/// The text of `runs`, which [`parse`] reads back.
#[must_use]
pub fn write(runs: &Runs) -> String {
    let mut text = format!("{HEADER}\n# origin-ms {}\n", runs.origin_ms);
    let (from, to) = runs.window_ms;
    let _ = writeln!(text, "# window-ms {from} {to}");
    for host in &runs.hosts {
        let _ = writeln!(
            text,
            "# host {} {} {} {}",
            host.cpu_millis,
            host.memory_bytes,
            host.swap_bytes,
            shown(host.memory_cap_bytes)
        );
    }
    for (class, name) in &runs.names {
        let _ = writeln!(text, "# name {class} {name}");
    }
    for run in &runs.runs {
        let fields = [
            run.arrive_ms.to_string(),
            run.wait_ms.to_string(),
            run.start_ms.to_string(),
            run.wall_ms.to_string(),
            run.end.word().to_owned(),
            run.class.to_string(),
            shown(run.target),
            shown(run.kind),
            run.client.to_string(),
            run.priority.to_string(),
            run.asked_milli.to_string(),
            run.asked_mib.to_string(),
            run.wall_limit_secs.to_string(),
            run.booked_milli.to_string(),
            run.booked_mib.to_string(),
            run.host.to_string(),
            run.cpu_usec.to_string(),
            run.peak_mib.to_string(),
            shown(run.peak_swap_mib),
            series_text(run.cpu_series.as_ref()),
            memory_series_text(run.memory_series.as_ref()),
            shown(run.waited_usec),
        ];
        let _ = writeln!(text, "{}", fields.join("\t"));
    }
    text
}

#[cfg(test)]
#[path = "runs_tests.rs"]
mod tests;
