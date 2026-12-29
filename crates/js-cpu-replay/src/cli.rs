//! The command line.

use std::collections::BTreeMap;
use std::fs;
use std::io::{self, Read as _, Write};
use std::path::{Path, PathBuf};

use clap::{Parser, Subcommand};
use flate2::Compression;
use flate2::read::GzDecoder;
use flate2::write::GzEncoder;

use crate::convert::{ConvertError, convert, results};
use crate::gate::{MIN_LEARN_DAYS, gate};
use crate::predicted::{self, PredictedError};
use crate::pressure::{self, PressureError};
use crate::report::report;
use crate::rows::{self, RowsError};
use crate::runs;
use crate::runs_rows::{self, Span};
use crate::shadow::{self, ShadowError};
use crate::sim::Farm;
use crate::spans;
use crate::trace::{self, TraceError};

/// `js-cpu-replay`: replays the job service's recorded jobs against ways of packing CPU on a
/// host.
#[derive(Clone, Debug, Parser)]
#[command(name = "js-cpu-replay", version, about)]
pub struct Cli {
    /// What to do.
    #[command(subcommand)]
    pub command: Command,
}

/// The commands.
#[derive(Clone, Debug, Subcommand)]
pub enum Command {
    /// Turns an export of job records into an anonymous trace.
    Convert {
        /// The records `GetUsage` returned, one JSON object per line.
        #[arg(long)]
        records: PathBuf,
        /// The agents' result lines (`job: result run=...`), one per job.
        #[arg(long)]
        results: Option<PathBuf>,
        /// The job store's rows, one per line as `key<TAB>base64(value)`.
        #[arg(long, requires = "scratch")]
        rows: Option<PathBuf>,
        /// The directory the rows are read through a scratch store in.
        #[arg(long)]
        scratch: Option<PathBuf>,
        /// Leave out the jobs that started before this time, in milliseconds since the Unix
        /// epoch.
        #[arg(long)]
        since_ms: u64,
        /// The trace to write; a name ending in `.gz` is written compressed.
        #[arg(long)]
        out: PathBuf,
    },
    /// Turns an export of the job store's rows (`job/`, `alloc/` and `node/`) into the runs of a
    /// placement replay.
    Runs {
        /// The job store's rows, one per line as `key<TAB>base64(value)`; a name ending in `.gz`
        /// is read compressed.
        #[arg(long)]
        rows: PathBuf,
        /// The directory the rows are read through a scratch store in.
        #[arg(long)]
        scratch: PathBuf,
        /// The first submit the runs keep, in milliseconds since the Unix epoch: the runs before
        /// the window teach the placer.
        #[arg(long)]
        from_ms: u64,
        /// The start of the window the replay measures, in milliseconds since the Unix epoch.
        #[arg(long)]
        window_ms: u64,
        /// The end of the window, in milliseconds since the Unix epoch.
        #[arg(long)]
        to_ms: u64,
        /// Of the runs that ended before `--keep-before-ms`, keeps only the last this many to end
        /// of each class, target class and kind: what a placer that keeps a class's last runs
        /// learns from them.
        #[arg(long, requires = "keep_before_ms")]
        keep_taught: Option<usize>,
        /// The time before which `--keep-taught` thins the runs, in milliseconds since the Unix
        /// epoch.
        #[arg(long, requires = "keep_taught")]
        keep_before_ms: Option<u64>,
        /// Keeps only these hosts, by their number in the runs (from 1), and the runs that ran on
        /// them: a sample of the farm whose every host carries the load it really carried.
        #[arg(long, value_delimiter = ',', value_parser = clap::value_parser!(u32).range(1..))]
        hosts: Vec<u32>,
        /// The runs to write; a name ending in `.gz` is written compressed.
        #[arg(long)]
        out: PathBuf,
    },
    /// Replays a trace on six hosts of 88 threads and prints the report.
    Run {
        /// The trace; a name ending in `.gz` is read compressed.
        trace: PathBuf,
        /// Adds the gate before the curves place jobs: the curve mode against the flat step on
        /// the jobs that arrived after the trace's first this many days (of 24 h), its classes
        /// learning from the jobs before. At least 2.
        #[arg(long, value_parser = clap::value_parser!(u32).range(i64::from(MIN_LEARN_DAYS)..))]
        learn_days: Option<u32>,
    },
    /// Prints, per class, how close the job service's shadow profiles came to its runs, from
    /// the server's log (`--placement-curves shadow`).
    Shadow {
        /// The server's log; a name ending in `.gz` is read compressed.
        log: PathBuf,
        /// The fewest check lines a class needs for a row.
        #[arg(long, default_value_t = 16)]
        min_runs: usize,
        /// Names the classes `class 1`, `class 2` and so on instead of as logged.
        #[arg(long)]
        hide_classes: bool,
    },
    /// Lays what the job service predicted at each placement against the CPU and memory its
    /// agents recorded, from the records `js usage --json` prints.
    Predicted {
        /// The records, one `GetUsage` page or one usage record per line; a name ending in
        /// `.gz` is read compressed.
        records: PathBuf,
        /// How many rows each table of the largest misses keeps.
        #[arg(long, default_value_t = 20)]
        top: usize,
        /// Names the classes `class 1`, `class 2` and so on instead of as recorded.
        #[arg(long)]
        hide_classes: bool,
    },
    /// Prints, per class and memory slot, the largest second less the mean of the slot's seconds
    /// over the runs that reached it, and the runs whose memory a class would not learn, from the
    /// records `js usage --json` prints.
    Spans {
        /// The records, one `GetUsage` page or one usage record per line; a name ending in
        /// `.gz` is read compressed.
        records: PathBuf,
        /// Names the classes `class 1`, `class 2` and so on instead of as recorded.
        #[arg(long)]
        hide_classes: bool,
    },
    /// Judges each host's CPU pressure against the host-load bound from a recorded series and,
    /// with `--records`, names the classes of work that ran on a host over it. Fails when a
    /// host does not pass or no host has a row.
    Pressure {
        /// The series: tab-separated, a header line naming the columns, one row per host per
        /// sample; a name ending in `.gz` is read compressed.
        samples: PathBuf,
        /// The records `js usage --json` printed for the same window, one `GetUsage` page or
        /// one usage record per line; a name ending in `.gz` is read compressed.
        #[arg(long)]
        records: Option<PathBuf>,
        /// How many classes the table of each host over the bound keeps.
        #[arg(long, default_value_t = 10)]
        top: usize,
    },
}

/// What can go wrong between the files and the report.
#[derive(Debug, thiserror::Error)]
pub enum Error {
    /// A file cannot be read.
    #[error("cannot read {}: {source}", path.display())]
    Read {
        /// The file.
        path: PathBuf,
        /// The reason.
        source: io::Error,
    },
    /// A file cannot be written.
    #[error("cannot write {}: {source}", path.display())]
    Write {
        /// The file.
        path: PathBuf,
        /// The reason.
        source: io::Error,
    },
    /// The trace does not read.
    #[error("the trace: {0}")]
    Trace(#[from] TraceError),
    /// The records do not convert.
    #[error(transparent)]
    Convert(#[from] ConvertError),
    /// The store's rows do not read.
    #[error(transparent)]
    Rows(#[from] RowsError),
    /// A check line of the server's log does not read.
    #[error("the log: {0}")]
    Shadow(#[from] ShadowError),
    /// A line of the usage records does not read.
    #[error("the records: {0}")]
    Predicted(#[from] PredictedError),
    /// A line of the pressure series or of its records does not read.
    #[error(transparent)]
    Pressure(#[from] PressureError),
    /// `runs --hosts` names a host the pool does not have.
    #[error("--hosts {host}: the pool has {hosts} hosts")]
    NoSuchHost {
        /// The host named, from 1.
        host: u32,
        /// The hosts of the pool.
        hosts: usize,
    },
    /// The host-load bound is not met: some hosts did not pass.
    #[error("the host-load bound is not met on {failed} of {hosts} hosts")]
    Unmet {
        /// The hosts that did not pass.
        failed: usize,
        /// The hosts judged.
        hosts: usize,
    },
    /// The host-load bound cannot be judged: the series has no row.
    #[error("the host-load bound is judged on no host: the series has no row")]
    Unjudged,
    /// The output cannot be written.
    #[error("cannot write the output: {0}")]
    Output(#[from] io::Error),
}

/// Whether `path` names a compressed file.
fn compressed(path: &Path) -> bool {
    path.extension().is_some_and(|extension| extension == "gz")
}

/// The text of `path`, uncompressed when its name ends in `.gz`.
fn read(path: &Path) -> Result<String, Error> {
    let failed = |source| Error::Read {
        path: path.to_owned(),
        source,
    };
    let bytes = fs::read(path).map_err(failed)?;
    let mut text = String::new();
    if compressed(path) {
        GzDecoder::new(bytes.as_slice())
            .read_to_string(&mut text)
            .map_err(failed)?;
    } else {
        text = String::from_utf8(bytes)
            .map_err(|error| failed(io::Error::new(io::ErrorKind::InvalidData, error)))?;
    }
    Ok(text)
}

/// Writes `text` to `path`, compressed when its name ends in `.gz`.
fn write(path: &Path, text: &str) -> Result<(), Error> {
    let failed = |source| Error::Write {
        path: path.to_owned(),
        source,
    };
    let bytes = if compressed(path) {
        let mut encoder = GzEncoder::new(Vec::new(), Compression::best());
        encoder.write_all(text.as_bytes()).map_err(failed)?;
        encoder.finish().map_err(failed)?
    } else {
        text.as_bytes().to_vec()
    };
    fs::write(path, bytes).map_err(failed)
}

/// Runs the command; what it says goes to `out`.
///
/// # Errors
/// Whatever stops a read, the conversion, the replay or a write.
pub fn run(cli: &Cli, out: &mut dyn Write) -> Result<(), Error> {
    match &cli.command {
        Command::Convert {
            records,
            results: lines,
            rows: stored,
            scratch,
            since_ms,
            out: to,
        } => {
            let usage = read(records)?;
            let lines = match lines {
                Some(path) => read(path)?,
                None => String::new(),
            };
            let facts = match stored {
                Some(path) => {
                    rows::read(&read(path)?, scratch.as_deref().unwrap_or(Path::new(".")))?
                }
                None => BTreeMap::new(),
            };
            let converted = convert(&usage, &results(&lines), &facts, *since_ms)?;
            write(to, &trace::write(&converted.jobs))?;
            writeln!(
                out,
                "{} records: {} jobs in the trace ({} with a store row, {} with a result line, {} \
                 with a CPU series); {} did not run, {} ran on a host of under a hundredth of \
                 them, {} started before the cut",
                converted.read,
                converted.jobs.len(),
                converted.with_row,
                converted.with_result,
                converted.with_series,
                converted.not_run,
                converted.other_host,
                converted.before_cut,
            )?;
        }
        Command::Runs {
            rows,
            scratch,
            from_ms,
            window_ms,
            to_ms,
            keep_taught,
            keep_before_ms,
            hosts,
            out: to,
        } => {
            let span = Span {
                from_ms: *from_ms,
                window_ms: *window_ms,
                to_ms: *to_ms,
            };
            let mut converted = runs_rows::convert(&read(rows)?, scratch, span)?;
            if !hosts.is_empty() {
                let pool = converted.runs.hosts.len();
                if let Some(&host) = hosts.iter().find(|host| **host as usize > pool) {
                    return Err(Error::NoSuchHost { host, hosts: pool });
                }
                let kept = hosts.iter().map(|host| host - 1).collect();
                converted.runs.keep_hosts(&kept);
            }
            if let Some((keep, before_ms)) = keep_taught.zip(*keep_before_ms) {
                let runs = &mut converted.runs;
                let had = runs.runs.len();
                runs.keep_last_taught(before_ms.saturating_sub(runs.origin_ms), keep);
                writeln!(
                    out,
                    "kept the last {keep} runs of each class, target and kind of those that ended \
                     before {before_ms}: {} dropped",
                    had - runs.runs.len()
                )?;
            }
            write(to, &runs::write(&converted.runs))?;
            writeln!(
                out,
                "{} job rows: {} runs on {} hosts; {} did not run, {} needed the whole host, {} ran \
                 outside the Linux x86-64 pool, {} were submitted outside the span; {} hosts of the \
                 pool ran none",
                converted.read,
                converted.runs.runs.len(),
                converted.runs.hosts.len(),
                converted.not_run,
                converted.whole_host,
                converted.other_host,
                converted.outside,
                converted.idle_hosts,
            )?;
        }
        Command::Run {
            trace: path,
            learn_days,
        } => {
            let jobs = trace::parse(&read(path)?)?;
            out.write_all(report(&jobs, Farm::OURS).as_bytes())?;
            if let Some(days) = learn_days {
                out.write_all(gate(&jobs, Farm::OURS, *days).as_bytes())?;
            }
        }
        Command::Shadow {
            log,
            min_runs,
            hide_classes,
        } => {
            let checks = shadow::parse(&read(log)?)?;
            out.write_all(shadow::table(&checks, *min_runs, *hide_classes).as_bytes())?;
        }
        Command::Predicted {
            records,
            top,
            hide_classes,
        } => {
            let input = predicted::parse(&read(records)?)?;
            out.write_all(predicted::report(&input, *top, *hide_classes).as_bytes())?;
        }
        Command::Spans {
            records,
            hide_classes,
        } => {
            let input = predicted::parse(&read(records)?)?;
            out.write_all(spans::report(&input, *hide_classes).as_bytes())?;
        }
        Command::Pressure {
            samples,
            records,
            top,
        } => {
            let records = records.as_deref().map(read).transpose()?;
            let checked = pressure::check(&read(samples)?, records.as_deref(), *top)?;
            out.write_all(checked.report.as_bytes())?;
            match (checked.hosts, checked.failed) {
                (0, _) => return Err(Error::Unjudged),
                (_, 0) => {}
                (hosts, failed) => return Err(Error::Unmet { failed, hosts }),
            }
        }
    }
    Ok(())
}
