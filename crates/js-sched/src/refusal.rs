//! Why the load predicate refused a host a request, with the figures it compared.
//!
//! The predicate ([`crate::LoadConfig`]) answers yes or no per host. Here a no carries
//! its kind and the numbers behind it, so a caller can say why a host is not filled.
//! The scheduler keeps the refusals of a round in a bounded buffer
//! ([`crate::Scheduler::take_refusals`]) and counts them by kind in
//! [`crate::LoadCounters`]. The kind [`RefusalKind::CpuCurve`] is the caller's alone: the
//! scheduler makes no CPU test on a worker whose CPU the caller judges. The same holds for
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
    /// The check of a host's CPU sum over time a caller makes on a worker whose CPU it judges
    /// ([`crate::Scheduler::set_cpu_judged`]); the scheduler itself never makes it.
    CpuCurve,
    /// The caller's check of a host that books its jobs' open files (a Mac): the open files
    /// its allocations are charged plus the request's charge is above the host's open-file
    /// budget; the scheduler never makes it.
    BookedOpenFiles,
    /// The caller's check of a host whose memory it judges
    /// ([`crate::Scheduler::set_memory_judged`]): the host's memory over time, at the first point
    /// of the request's memory curve that does not fit, plus the request's figure there is above
    /// the memory it can book; the scheduler never makes it.
    MemoryCurve,
}

impl RefusalKind {
    /// Every kind, in a fixed order.
    pub const ALL: [Self; 7] = [
        Self::Cpu,
        Self::PredictedMemory,
        Self::BookedMemory,
        Self::ColdCap,
        Self::CpuCurve,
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
    /// For [`RefusalKind::CpuCurve`] and [`RefusalKind::MemoryCurve`], where `counted` was read
    /// and the readings' correction there; `None` for the other kinds. The caller that judges the
    /// host by curve sets it.
    pub terms: Option<CurveTerms>,
}

/// Where a [`RefusalKind::CpuCurve`] or [`RefusalKind::MemoryCurve`] refusal found a host's sum
/// over the limit: at the first of the new job's points whose figure is above 0 and does not fit,
/// the start of the step of the sum that is largest over the point. The refusal's `counted` is the
/// sum there, its `new` the new job's figure at the point.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CurveTerms {
    /// How far ahead of now that step of the sum starts, in milliseconds: the offset `s` of the
    /// sum that failed.
    pub offset_ms: u64,
    /// What the readings added to the jobs' curves in the sum there, in millicores for the CPU
    /// kind and in bytes for the memory kind: the host's term and the jobs' own corrections, each
    /// faded to the offset; negative where the readings show the host below its jobs' curves.
    pub correction: i128,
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
