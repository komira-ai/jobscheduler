//! The open-file budget of a Mac's native jobs: the `RLIMIT_NOFILE` each process of a job
//! starts with, and the share all of a job's processes hold together, from the host's own
//! limits.
//!
//! A Mac has one table of open files for the whole system, `kern.maxfiles` entries, and no
//! per-user limit on it; once it is full, every `open` on the Mac fails with `ENFILE`, the
//! agent's and the system's included. A process that is not root is held to its
//! `RLIMIT_NOFILE` (and to `kern.maxfilesperproc`). So the jobs together get half of the table
//! and the host keeps the other half: the agent, whose own limit its plist sets, the
//! supervisors and the system's services. The jobs' half is shared out evenly over the account
//! pool's slots, which bound how many jobs run at once (a run holds one slot), and each process
//! of a job is held to its slot's share ([`budget`]). The sum of the shares over every slot
//! then fits the jobs' half: one process of each slot can never fill the table.
//!
//! The `RLIMIT_NOFILE` is per process: a job that opens files in many processes at once could
//! hold up to its processes (`RLIMIT_NPROC`) times it, and macOS has no limit on a user's or
//! a job's total. So the budget also names each job's share of the table
//! ([`OpenFiles::per_job`]), its slot's share of half of `kern.maxfiles`, which the agent holds
//! the sum over the job's processes to: past it, the agent stops the job.
//!
//! The server books each job's open files out of the jobs' half ([`OpenFiles::jobs_budget`]):
//! a job is charged what it asks for, else what its class's runs held, else its slot's share
//! ([`OpenFiles::per_process`]), and the agent sets each process of the job to its charge and
//! stops the job when its processes together hold more. A charge is never above
//! [`OpenFiles::most_per_job`], which `setrlimit` would refuse.
//!
//! A share is never above `kern.maxfilesperproc`, which `setrlimit` refuses, nor above the
//! agent's own hard limit, which the supervisor inherits and, once it has dropped root, cannot
//! raise. A share below [`MIN_PER_PROCESS`] is refused: the host has more slots than its table
//! can serve.

use std::fmt;
use std::num::NonZeroU32;

/// The fewest open files a process of a job may be given: launchd's default soft limit, the
/// most a macOS program can count on without raising its own.
pub const MIN_PER_PROCESS: u64 = 256;

/// The host's limits on open files, as `sysctl` reads them ([`HostFiles::parse`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct HostFiles {
    /// `kern.maxfiles`: the entries of the system's open-file table.
    pub max_files: u64,
    /// `kern.maxfilesperproc`: the most open files any one process may hold.
    pub max_files_per_proc: u64,
}

impl HostFiles {
    /// The two limits from what `sysctl -n kern.maxfiles kern.maxfilesperproc` prints: two
    /// unsigned decimal numbers, one a line, in that order (spaces around each are ignored).
    ///
    /// # Errors
    ///
    /// [`ParseError`]: anything else, with the text it was given.
    pub fn parse(text: &str) -> Result<Self, ParseError> {
        let refused = || ParseError(text.to_owned());
        let mut lines = text.lines().map(|line| line.trim().parse::<u64>());
        match (lines.next(), lines.next(), lines.next()) {
            (Some(Ok(max_files)), Some(Ok(max_files_per_proc)), None) => Ok(Self {
                max_files,
                max_files_per_proc,
            }),
            _ => Err(refused()),
        }
    }
}

/// `sysctl` printed something other than the two limits [`HostFiles::parse`] reads.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[error("not kern.maxfiles and kern.maxfilesperproc, two numbers on two lines: {0:?}")]
pub struct ParseError(pub String);

/// What holds a process's share where it is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Bound {
    /// Its slot's share of half of `kern.maxfiles`.
    Share,
    /// `kern.maxfilesperproc`, below the slot's share.
    PerProcess,
    /// The agent's own hard limit, below both.
    Agent,
}

impl fmt::Display for Bound {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Self::Share => "the slots' share of half of kern.maxfiles",
            Self::PerProcess => "kern.maxfilesperproc",
            Self::Agent => "the agent's own hard limit",
        })
    }
}

/// The open files each process of a job starts with, and what the slots hold together.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OpenFiles {
    per_process: u64,
    per_job: u64,
    most_per_job: u64,
    bound: Bound,
    slots: NonZeroU32,
    max_files: u64,
}

impl OpenFiles {
    /// The `RLIMIT_NOFILE`, soft and hard, of each process of a job.
    #[must_use]
    pub fn per_process(&self) -> u64 {
        self.per_process
    }

    /// The open files all the processes of one job may hold together: its slot's share of
    /// half of `kern.maxfiles`, never below [`OpenFiles::per_process`] (which
    /// `kern.maxfilesperproc` and the agent's own limit may hold lower). The shares of every
    /// slot together fit half of `kern.maxfiles`.
    #[must_use]
    pub fn per_job(&self) -> u64 {
        self.per_job
    }

    /// The open files the server books its jobs' charges out of: half of `kern.maxfiles`.
    #[must_use]
    pub fn jobs_budget(&self) -> u64 {
        self.max_files / 2
    }

    /// The most open files one job may be charged, which each of its processes is limited to:
    /// half of `kern.maxfiles`, held to `kern.maxfilesperproc` and to the agent's own hard
    /// limit, never below [`OpenFiles::per_process`].
    #[must_use]
    pub fn most_per_job(&self) -> u64 {
        self.most_per_job
    }

    /// What holds it where it is.
    #[must_use]
    pub fn bound(&self) -> Bound {
        self.bound
    }

    /// The slots it was shared over.
    #[must_use]
    pub fn slots(&self) -> NonZeroU32 {
        self.slots
    }

    /// The sum of the shares over every slot: at most half of `kern.maxfiles`.
    #[must_use]
    pub fn jobs_total(&self) -> u64 {
        self.per_process * u64::from(self.slots.get())
    }

    /// What is left of `kern.maxfiles` for the host when every slot holds its share.
    #[must_use]
    pub fn host_keeps(&self) -> u64 {
        self.max_files - self.jobs_total()
    }
}

impl fmt::Display for OpenFiles {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "{per} open files for each process of a job (RLIMIT_NOFILE, soft and hard), held by \
             {bound}: {slots} slots x {per} = {total} of kern.maxfiles {max}; the host keeps \
             {keeps}",
            per = self.per_process,
            bound = self.bound,
            slots = self.slots,
            total = self.jobs_total(),
            max = self.max_files,
            keeps = self.host_keeps(),
        )
    }
}

/// Why no budget can be given.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum BudgetError {
    /// The share of each process is below [`MIN_PER_PROCESS`].
    #[error(
        "{slots} slots leave each process of a job {per_process} open files ({}), below the {} \
         launchd gives a program: give fewer slots",
        held(.bound, .max_files),
        MIN_PER_PROCESS
    )]
    BelowFloor {
        /// The share it would have been.
        per_process: u64,
        /// What held it there.
        bound: Bound,
        /// The slots it was shared over.
        slots: NonZeroU32,
        /// `kern.maxfiles`.
        max_files: u64,
    },
}

/// `bound` as an error says it: the share with the table it is taken from.
fn held(bound: &Bound, max_files: &u64) -> String {
    match bound {
        Bound::Share => format!("{bound} {max_files}"),
        other => other.to_string(),
    }
}

/// The open files each process of a job on `host` starts with, shared over `slots`: half of
/// `kern.maxfiles` divided by the slots (each job's share, [`OpenFiles::per_job`]), held to
/// `kern.maxfilesperproc` and to `agent_hard`,
/// the agent's own hard limit (`None` when it has none). Where two bounds are equal the first
/// of [`Bound::Share`], [`Bound::PerProcess`] and [`Bound::Agent`] is named.
///
/// # Errors
///
/// [`BudgetError::BelowFloor`]: the share is below [`MIN_PER_PROCESS`].
pub fn budget(
    host: HostFiles,
    agent_hard: Option<u64>,
    slots: NonZeroU32,
) -> Result<OpenFiles, BudgetError> {
    let half = host.max_files / 2;
    let share = half / u64::from(slots.get());
    let most_per_job = agent_hard.map_or(half, |hard| hard.min(half));
    let most_per_job = most_per_job.min(host.max_files_per_proc);
    let (mut per_process, mut bound) = (share, Bound::Share);
    if host.max_files_per_proc < per_process {
        (per_process, bound) = (host.max_files_per_proc, Bound::PerProcess);
    }
    if let Some(hard) = agent_hard.filter(|hard| *hard < per_process) {
        (per_process, bound) = (hard, Bound::Agent);
    }
    if per_process < MIN_PER_PROCESS {
        return Err(BudgetError::BelowFloor {
            per_process,
            bound,
            slots,
            max_files: host.max_files,
        });
    }
    Ok(OpenFiles {
        per_process,
        per_job: share,
        most_per_job,
        bound,
        slots,
        max_files: host.max_files,
    })
}
