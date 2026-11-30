//! The server process's own figures, the four families of the standard process collector
//! every Prometheus client exports: the CPU time, the open file descriptors, the resident
//! memory and the start time. They are read from the procfs of the host when a scrape is
//! answered, and written after the families of [`super::render`], so a scrape shows how the
//! server's memory grows and, by its start time, when it was restarted.
//!
//! The figures come from four places of the procfs mounted at the collector's root (`/proc` in
//! the server), as proc(5) describes them: `self/stat` (the CPU time in clock ticks, its fields
//! 14 and 15, and the start in clock ticks after boot, field 22), `self/status` (the resident
//! set, its `VmRSS` line, in KiB), `stat` (the boot time, its `btime` line) and the entries of
//! `self/fd`. A clock tick is Linux's user tick, [`USER_HZ`] a second on every architecture
//! the server is built for (as the Prometheus clients' procfs readers take it too).
//!
//! The start time is read once, when the collector starts: it is the process's, whenever the
//! collector started, so two collectors of one process give the same. A figure that cannot be
//! read (a host with no procfs, as macOS) is written as its `HELP` and `TYPE` lines with no
//! sample, and never as 0.

use std::fmt::Write;
use std::path::{Path, PathBuf};
use std::time::Duration;

use super::render::{family, seconds};

/// The procfs the server reads its own figures from.
const PROCFS: &str = "/proc";

/// The clock ticks a second of the times in `self/stat`: Linux's `USER_HZ`, which the kernel
/// keeps at 100 for what it shows user space whatever its own tick rate.
const USER_HZ: u64 = 100;

/// Reads the figures of the process whose procfs is at `root`.
#[derive(Debug)]
pub(crate) struct Process {
    root: PathBuf,
    /// When the process started, since the Unix epoch; `None` when it could not be read at
    /// the start of the collector.
    started: Option<Duration>,
}

/// What one read of a [`Process`] found; each figure `None` when it could not be read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Reading {
    /// The CPU time the process spent, user and system.
    pub(crate) cpu: Option<Duration>,
    /// The file descriptors the process holds open.
    pub(crate) open_fds: Option<u64>,
    /// The process's resident set, in bytes.
    pub(crate) resident_bytes: Option<u64>,
    /// When the process started, since the Unix epoch.
    pub(crate) started: Option<Duration>,
}

impl Process {
    /// The collector of this process, over the host's procfs.
    pub(crate) fn of_this_process() -> Self {
        Self::start(Path::new(PROCFS))
    }

    /// Starts the collector of the process whose procfs is at `root` (the directory that holds
    /// `stat` and `self`), reading the process's start time now.
    pub(crate) fn start(root: &Path) -> Self {
        let mut process = Self {
            root: root.to_owned(),
            started: None,
        };
        process.started = process.read_started();
        process
    }

    /// The figures of the process now, with the start time read when the collector started.
    pub(crate) fn read(&self) -> Reading {
        let cpu = self.stat().and_then(|fields| {
            let ticks = field(&fields, 14)?.checked_add(field(&fields, 15)?)?;
            in_ticks(ticks)
        });
        Reading {
            cpu,
            open_fds: self.open_fds(),
            resident_bytes: self.resident_bytes(),
            started: self.started,
        }
    }

    /// The boot time of the host and the process's start after it, from `stat` and
    /// `self/stat`.
    fn read_started(&self) -> Option<Duration> {
        let after_boot = in_ticks(field(&self.stat()?, 22)?)?;
        let boot = self.line("stat", "btime ")?.parse().ok()?;
        Duration::from_secs(boot).checked_add(after_boot)
    }

    /// The fields of `self/stat` from its third on (the state), past the command's name in
    /// parentheses, which may hold spaces and parentheses of its own.
    fn stat(&self) -> Option<Vec<String>> {
        let text = std::fs::read_to_string(self.root.join("self/stat")).ok()?;
        let (_, rest) = text.rsplit_once(')')?;
        Some(rest.split_whitespace().map(str::to_owned).collect())
    }

    /// The resident set of `self/status`, its `VmRSS` line in KiB, in bytes.
    fn resident_bytes(&self) -> Option<u64> {
        let line = self.line("self/status", "VmRSS:")?;
        let kib = line.strip_suffix(" kB")?.trim();
        kib.parse::<u64>().ok()?.checked_mul(1024)
    }

    /// The rest of the first line of the file `file` that starts with `key`, trimmed.
    fn line(&self, file: &str, key: &str) -> Option<String> {
        let text = std::fs::read_to_string(self.root.join(file)).ok()?;
        let rest = text.lines().find_map(|line| line.strip_prefix(key))?;
        Some(rest.trim().to_owned())
    }

    /// The entries of `self/fd`, each a descriptor the process holds open (the one this read
    /// opens on the directory among them, as every process collector counts it).
    fn open_fds(&self) -> Option<u64> {
        let entries = std::fs::read_dir(self.root.join("self/fd")).ok()?;
        Some(entries.fold(0, |count, _| count + 1))
    }
}

/// `ticks` clock ticks of [`USER_HZ`] as a duration; `None` past the longest one.
fn in_ticks(ticks: u64) -> Option<Duration> {
    Some(Duration::from_millis(ticks.checked_mul(1000 / USER_HZ)?))
}

/// The field numbered `number` in proc(5) of `fields`, the fields of `self/stat` from the
/// third on, as a number.
fn field(fields: &[String], number: usize) -> Option<u64> {
    fields.get(number - 3)?.parse().ok()
}

/// Writes the families of `reading` to `out`, in the order of the standard collector: each
/// with its `HELP` and `TYPE` lines, and its sample when the figure was read.
pub(crate) fn write(out: &mut String, reading: &Reading) {
    let name = "process_cpu_seconds_total";
    let help = "The CPU time the server process spent, user and system, in seconds, from its /proc/self/stat.";
    family(out, name, "counter", help);
    if let Some(cpu) = reading.cpu {
        let _ = writeln!(out, "{name} {}", seconds(cpu));
    }
    let name = "process_open_fds";
    let help =
        "The file descriptors the server process holds open, the entries of its /proc/self/fd.";
    family(out, name, "gauge", help);
    if let Some(open) = reading.open_fds {
        let _ = writeln!(out, "{name} {open}");
    }
    let name = "process_resident_memory_bytes";
    let help =
        "The resident memory of the server process, in bytes, the VmRSS of its /proc/self/status.";
    family(out, name, "gauge", help);
    if let Some(resident) = reading.resident_bytes {
        let _ = writeln!(out, "{name} {resident}");
    }
    let name = "process_start_time_seconds";
    let help = "When the server process started, in seconds since the Unix epoch, from the host's boot time and its /proc/self/stat. A change between two scrapes is a restart.";
    family(out, name, "gauge", help);
    if let Some(started) = reading.started {
        let _ = writeln!(out, "{name} {}", seconds(started));
    }
}
