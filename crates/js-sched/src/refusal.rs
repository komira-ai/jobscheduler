//! Why the load predicate refused a host a request, with the figures it compared.
//!
//! The predicate ([`crate::LoadConfig`]) answers yes or no per host. Here a no carries
//! its kind and the numbers behind it, so a caller can say why a host is not filled.
//! The scheduler keeps the refusals of a round in a bounded buffer
//! ([`crate::Scheduler::take_refusals`]) and counts them by kind in
//! [`crate::LoadCounters`]. The kinds [`RefusalKind::CpuCurve`] and [`RefusalKind::UnreadCpu`]
//! are the caller's alone: the scheduler makes no CPU test on a worker whose CPU the caller
//! judges, and holds no bound on the work no reading shows yet. The same holds for
//! [`RefusalKind::MemoryCurve`] on a worker whose memory the caller judges, and for
//! [`RefusalKind::BookedOpenFiles`] on a host whose open files the caller books.

use js_types::sched::WorkerId;

/// Which inequality of the predicate refused.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum RefusalKind {
    /// The CPU side of the load predicate: what the host is charged plus the request's
    /// cores is above the capacity times the CPU slack.
    Cpu,
    /// The memory side of the load predicate: the memory counted on the host plus the
    /// request's is above the capacity times the memory slack.
    PredictedMemory,
    /// The flat memory guard: the sum of the flat memory costs of every lease on the
    /// host plus the request's is above the capacity times one plus the guard's slack.
    BookedMemory,
    /// The cold cap: the cold leases admitted in this window reach the cap.
    ColdCap,
    /// The slot-by-slot CPU check a caller makes on a worker whose CPU it judges
    /// ([`crate::Scheduler::set_cpu_judged`]); the scheduler itself never makes it.
    CpuCurve,
    /// The bound a caller holds a host to on the work no reading shows yet: the CPU predicted
    /// for the leases no reading covers ([`crate::LoadView::uncovered_cpu_millis`]), plus the
    /// request's, is above the caller's bound (`counted` is that CPU, `limit` the bound); the
    /// scheduler itself never makes it.
    UnreadCpu,
    /// The caller's check of a host that books its jobs' open files (a Mac): the open files
    /// its allocations are charged plus the request's charge is above the host's open-file
    /// budget; the scheduler never makes it.
    BookedOpenFiles,
    /// The caller's check of a host whose memory it judges
    /// ([`crate::Scheduler::set_memory_judged`]): the host's memory charge plus the
    /// request's flat memory is above the memory it can book; the scheduler never makes it.
    MemoryCurve,
}

impl RefusalKind {
    /// Every kind, in a fixed order.
    pub const ALL: [Self; 8] = [
        Self::Cpu,
        Self::PredictedMemory,
        Self::BookedMemory,
        Self::ColdCap,
        Self::CpuCurve,
        Self::UnreadCpu,
        Self::BookedOpenFiles,
        Self::MemoryCurve,
    ];

    /// The kind's name as logs and metrics spell it.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Cpu => "cpu",
            Self::PredictedMemory => "predicted-memory",
            Self::BookedMemory => "booked-memory",
            Self::ColdCap => "cold-cap",
            Self::CpuCurve => "cpu-curve",
            Self::UnreadCpu => "unread-cpu",
            Self::BookedOpenFiles => "booked-open-files",
            Self::MemoryCurve => "memory-curve",
        }
    }
}

/// One refusal: the kind and the figures of the inequality that failed
/// (`counted + new > limit`). CPU is in millicores, memory in bytes; for the cold cap
/// `counted` is the cold leases admitted this window, `new` is 1 and `limit` is the cap.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Refusal {
    /// Which inequality failed.
    pub kind: RefusalKind,
    /// What the host is charged before the request: for the CPU kind the larger of the
    /// measurement and the covered leases' charge, plus the other leases' charge.
    pub counted: u64,
    /// What the request adds.
    pub new: u64,
    /// The most the inequality allows.
    pub limit: u64,
    /// The cores the host's newest windows measured demanded (busy and waiting for a CPU,
    /// [`crate::LoadView::measured_cpu_millis`]), in millicores, for the CPU kind on a
    /// host charged by measurement; `None` for a host charged by prediction alone (it has no
    /// fresh reading: none yet, a dropped one, a stale one or a CPU-limited actions cgroup)
    /// and for the kinds other than CPU.
    pub measured_cpu_millis: Option<u64>,
    /// For [`RefusalKind::CpuCurve`], what filled the host's CPU table at the slot `counted` was
    /// read at; `None` for the other kinds. The caller that judges the host by curve sets it.
    pub terms: Option<CurveTerms>,
}

/// What a host's CPU table held at the first slot a [`RefusalKind::CpuCurve`] refusal found
/// over the limit, in millicores: `charges + booked + reading` is the refusal's `counted`. The
/// rest say what the reading is made of (`seen`, `unseen`, `overlap` and `measured`), are not
/// part of that sum, and decide nothing.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CurveTerms {
    /// The slot, counted from now in steps of 2 s: slot `k` is `2k` seconds ahead.
    pub slot: usize,
    /// The running jobs' charges at the slot, as the reading lowers them where it shows less
    /// than they are charged.
    pub charges: u64,
    /// What the scheduler books on the host beyond the jobs (leases and VMs), at every slot.
    pub booked: u64,
    /// What the reading added at the slot: what it shows beyond the charges of the jobs it
    /// holds, faded to the slot, less `booked` (the table takes the larger of the two); 0 when
    /// `booked` is the larger.
    pub reading: u64,
    /// The slot-0 charges of the jobs the newest reading holds (they had started when its window
    /// opened and their leases ran all of it): the only charges netted from the reading, which
    /// shows beyond them what `reading` is read from.
    pub seen: u64,
    /// The slot-0 charges of the jobs not in `seen` that had started by the time the newest
    /// reading's window closed: charged in full beside the reading, which holds some of their use.
    pub unseen: u64,
    /// Each job of `unseen`'s slot-0 charge times the share of the newest reading's window it ran,
    /// summed: what of the reading those jobs' charges would be, were each using its charge.
    pub overlap: u64,
    /// The demand the host's reading measured, split into its busy and its pressure part; `None`
    /// when the host had no usable reading.
    pub measured: Option<MeasuredSplit>,
}

/// The cores a host's reading measured demanded ([`crate::LoadView::measured_cpu_millis`]), in
/// millicores, split into what a CPU ran and what waited: `busy + pressure` is the demand. Each is
/// a `u32`, as the load view's figures are, which keeps a [`Refusal`] small enough to return by
/// value.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct MeasuredSplit {
    /// The cores busy over the window the demand was read from
    /// ([`crate::LoadView::measured_busy_cpu_millis`]).
    pub busy: u32,
    /// The busy cores times the share of that window in which some task of the host waited for a
    /// CPU: the rest of the demand.
    pub pressure: u32,
}

impl Refusal {
    pub(crate) const fn new(kind: RefusalKind, counted: u64, new: u64, limit: u64) -> Self {
        Self {
            kind,
            counted,
            new,
            limit,
            measured_cpu_millis: None,
            terms: None,
        }
    }

    pub(crate) const fn measured(self, measured_cpu_millis: Option<u64>) -> Self {
        Self {
            measured_cpu_millis,
            ..self
        }
    }
}

/// A refusal of one host.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HostRefusal {
    /// The host that was refused the request.
    pub worker: WorkerId,
    /// Why, with the figures.
    pub refusal: Refusal,
}

/// The refusals since the last [`crate::Scheduler::take_refusals`].
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Refusals {
    /// The refusals kept, oldest first; at most [`MAX_KEPT`].
    pub kept: Vec<HostRefusal>,
    /// Refusals that did not fit the buffer and were only counted.
    pub dropped: u64,
}

/// The most refusals the scheduler keeps between two takes.
pub const MAX_KEPT: usize = 1024;

/// The bounded buffer behind [`Refusals`].
#[derive(Clone, Debug, Default)]
pub(crate) struct RefusalLog {
    kept: Vec<HostRefusal>,
    dropped: u64,
}

impl RefusalLog {
    pub(crate) fn push(&mut self, worker: &WorkerId, refusal: Refusal) {
        if self.kept.len() < MAX_KEPT {
            self.kept.push(HostRefusal {
                worker: worker.clone(),
                refusal,
            });
        } else {
            self.dropped += 1;
        }
    }

    pub(crate) fn take(&mut self) -> Refusals {
        Refusals {
            kept: std::mem::take(&mut self.kept),
            dropped: std::mem::take(&mut self.dropped),
        }
    }
}
