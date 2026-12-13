//! What filled a host's memory charge at the slot a `memory-curve` refusal names
//! (`docs/design/memory-over-time.md`, section 5): the pass's line says it after the refusal's
//! figures, so a host refused for memory shows which jobs, which classes and which terms of
//! `H(k) = S(k) + L + R` ([`super::memory_room`]) its `counted` is made of.
//!
//! The walk keeps, for each host whose memory it charges, each live job's part of `S`
//! ([`Part`]): its id, its class, its age, its charge at each slot ahead, the charge its curve
//! (or its flat booking) gave before the class's live floor and its own report raised it, and
//! what it reports holding. A job the walk places on the host is kept the same way from age 0.
//! On a host charged by the mean charge ([`super::memory_mean`]) no class floor raises a charge:
//! there a charge above its curve's is its own report, carried ahead.
//! At a refusal [`MemoryTerms::at`] reads them at the slot over the limit: `jobs + leases +
//! residual` is exactly the refusal's `counted`. Measurement only: nothing booked, admitted or
//! refused changes.

use std::collections::BTreeMap;
use std::fmt::{self, Write as _};

use js_jobs::JobId;
use js_sizing::memory_slot_ms;

/// How many jobs, and how many classes, a refusal's terms name: those charged the most at the
/// slot.
pub(super) const TOP: usize = 5;

/// The unit the terms are written in: MiB, as the refusal's figures.
const MIB: u64 = 1 << 20;

/// A live job's part in its host's memory charge, as the walk found it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Part {
    /// The job.
    pub(super) job: JobId,
    /// Its class's name, when it is charged by its class (`None`: it named its memory, or its
    /// record is not read yet).
    pub(super) class: Option<String>,
    /// How old it is, in milliseconds; `None` when it has not started (placed, or placed by this
    /// walk).
    pub(super) age_ms: Option<u64>,
    /// What it is charged at each slot ahead: its row of `S`.
    pub(super) ahead: Vec<u64>,
    /// What its curve charged at each slot ahead (its flat booking when it has none), before
    /// its class's live floor and its own report raised it.
    pub(super) base: Vec<u64>,
    /// Whether `base` is its class's curve (else its flat booking).
    pub(super) curved: bool,
    /// What it holds now, by a fresh report of its agent.
    pub(super) held: Option<u64>,
    /// Whether its class's live floor may raise it: today's charge. The mean charge has no
    /// floor, so there a charge above `base` is its report carried ahead.
    pub(super) floors: bool,
}

impl Part {
    /// Its charge at `slot`; a slot past the last reads the last.
    fn at(&self, slot: usize) -> u64 {
        row_at(&self.ahead, slot)
    }

    /// What set its charge at `slot`: `curve` (or `flat`) when the charge is what its curve (or
    /// flat booking) gave, `held` when its own report raised it (on a host with no class floor,
    /// any charge above its curve's), else `floor` (its class's live floor).
    fn by(&self, slot: usize) -> By {
        let charge = self.at(slot);
        if charge == row_at(&self.base, slot) {
            return if self.curved { By::Curve } else { By::Flat };
        }
        let floored = self.floors && self.held != Some(charge);
        if floored { By::Floor } else { By::Held }
    }
}

/// `row` at `slot`; a slot past the last reads the last, an empty row 0.
fn row_at(row: &[u64], slot: usize) -> u64 {
    let last = row.len().saturating_sub(1);
    row.get(slot.min(last)).copied().unwrap_or(0)
}

/// What set a job's charge at a slot.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum By {
    /// Its class's memory curve.
    Curve,
    /// Its flat memory booking: its class has no curve, no kept run reached its age, or it
    /// named its memory.
    Flat,
    /// What its agent reports it holds now, above its curve.
    Held,
    /// Its class's live floor: what an older live job of its class holds now.
    Floor,
}

impl By {
    const fn as_str(self) -> &'static str {
        match self {
            Self::Curve => "curve",
            Self::Flat => "flat",
            Self::Held => "held",
            Self::Floor => "floor",
        }
    }
}

/// One job a refusal's terms name: among the [`TOP`] charged the most at the slot.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct JobTerm {
    job: JobId,
    class: Option<String>,
    age_ms: Option<u64>,
    charge: u64,
    held: Option<u64>,
    by: By,
}

/// One class a refusal's terms name: among the [`TOP`] whose jobs on the host are charged the
/// most at the slot.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct ClassTerm {
    /// The class's name; `-` for the jobs that named their memory.
    class: String,
    /// Its jobs on the host.
    jobs: u64,
    /// What they are charged at the slot.
    charge: u64,
    /// What those of them with a fresh report hold now.
    held: u64,
}

/// What filled a host's memory charge at the slot a `memory-curve` refusal found over the limit.
/// `jobs + leases + residual` is the refusal's `counted`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct MemoryTerms {
    /// The slot, counted from now ([`js_sizing::memory_slot_ms`]).
    pub(super) slot: usize,
    /// `S` at the slot: what the host's jobs (and the walk's placements on it) are charged there.
    pub(super) jobs: u64,
    /// `L`: the leases that are not jobs, at their flat memory.
    pub(super) leases: u64,
    /// `R`: what the reading showed beyond `L` and what the jobs it saw hold.
    pub(super) residual: u64,
    /// The host's fresh reading: the memory it showed in use.
    pub(super) reading: u64,
    /// How many jobs the host's charge holds, and how many of them have a fresh report.
    pub(super) counts: (u64, u64),
    /// What the jobs with a fresh report hold now.
    pub(super) held: u64,
    /// What the jobs with a fresh report are charged at the slot beyond what they hold now.
    pub(super) above_held: u64,
    /// The jobs charged the most at the slot, the most first.
    pub(super) top: Vec<JobTerm>,
    /// The classes whose jobs are charged the most at the slot, the most first.
    pub(super) classes: Vec<ClassTerm>,
}

impl MemoryTerms {
    /// The terms at `slot` of a host whose jobs' parts are `parts`, with `leases` and `residual`
    /// the charge's other terms and `reading` its fresh reading.
    pub(super) fn at(
        slot: usize,
        parts: &[Part],
        (leases, residual, reading): (u64, u64, u64),
    ) -> Self {
        let sum = |of: &dyn Fn(&Part) -> u64| parts.iter().map(of).fold(0u64, u64::saturating_add);
        let jobs = sum(&|part| part.at(slot));
        let held = sum(&|part| part.held.unwrap_or(0));
        let above_held = sum(&|part| {
            part.held
                .map_or(0, |held| part.at(slot).saturating_sub(held))
        });
        let reported = parts.iter().filter(|part| part.held.is_some()).count();
        let mut order: Vec<(u64, &Part)> = parts.iter().map(|part| (part.at(slot), part)).collect();
        order.sort_by(|(a, x), (b, y)| b.cmp(a).then_with(|| x.job.cmp(&y.job)));
        let top = order.into_iter().take(TOP).map(|(charge, part)| JobTerm {
            job: part.job.clone(),
            class: part.class.clone(),
            age_ms: part.age_ms,
            charge,
            held: part.held,
            by: part.by(slot),
        });
        let top = top.collect();
        Self {
            slot,
            jobs,
            leases,
            residual,
            reading,
            counts: (count(parts.len()), count(reported)),
            held,
            above_held,
            top,
            classes: classes_of(parts, slot),
        }
    }
}

/// `n` as a `u64`: a count of the host's jobs, far below `u64::MAX`.
fn count(n: usize) -> u64 {
    (0..n).map(|_| 1u64).sum()
}

/// The [`TOP`] classes of `parts` whose jobs are charged the most at `slot`, the most first (by
/// name on a tie).
fn classes_of(parts: &[Part], slot: usize) -> Vec<ClassTerm> {
    let mut by_class: BTreeMap<&str, (u64, u64, u64)> = BTreeMap::new();
    for part in parts {
        let class = part.class.as_deref().unwrap_or("-");
        let (jobs, charge, held) = by_class.entry(class).or_default();
        *jobs = jobs.saturating_add(1);
        *charge = charge.saturating_add(part.at(slot));
        *held = held.saturating_add(part.held.unwrap_or(0));
    }
    let mut classes: Vec<ClassTerm> = by_class
        .into_iter()
        .map(|(class, (jobs, charge, held))| ClassTerm {
            class: class.to_owned(),
            jobs,
            charge,
            held,
        })
        .collect();
    classes.sort_by(|a, b| b.charge.cmp(&a.charge).then_with(|| a.class.cmp(&b.class)));
    classes.truncate(TOP);
    classes
}

/// `bytes` in whole MiB.
const fn mib(bytes: u64) -> u64 {
    bytes / MIB
}

impl fmt::Display for MemoryTerms {
    /// ` slot=70 ahead=320s jobs=…MiB leases=…MiB residual=…MiB reading=…MiB reported=…/…
    /// held=…MiB above_held=…MiB top=[…] classes=[…]`, each job of `top` as `<job> <class>
    /// age=<s>s charge=…MiB held=…MiB by=<curve|flat|held|floor>` and each class of `classes` as
    /// `<class> n=<jobs> charge=…MiB held=…MiB`, separated by `; `; `-` for a class, an age or a
    /// report the job has none of.
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        let ahead_s = memory_slot_ms(self.slot).0 / 1_000;
        let (all, reported) = self.counts;
        // Written to a `String`, which cannot fail, then to `out` once.
        let mut text = format!(
            " slot={} ahead={ahead_s}s jobs={}MiB leases={}MiB residual={}MiB reading={}MiB \
             reported={reported}/{all} held={}MiB above_held={}MiB top=[",
            self.slot,
            mib(self.jobs),
            mib(self.leases),
            mib(self.residual),
            mib(self.reading),
            mib(self.held),
            mib(self.above_held),
        );
        for (n, job) in self.top.iter().enumerate() {
            let sep = if n == 0 { "" } else { "; " };
            let class = job.class.as_deref().unwrap_or("-");
            let age = job
                .age_ms
                .map_or_else(|| "-".to_owned(), |age| format!("{}s", age / 1_000));
            let held = job
                .held
                .map_or_else(|| "-".to_owned(), |held| format!("{}MiB", mib(held)));
            let _ = write!(
                text,
                "{sep}{} {class} age={age} charge={}MiB held={held} by={}",
                job.job,
                mib(job.charge),
                job.by.as_str()
            );
        }
        text.push_str("] classes=[");
        for (n, class) in self.classes.iter().enumerate() {
            let sep = if n == 0 { "" } else { "; " };
            let _ = write!(
                text,
                "{sep}{} n={} charge={}MiB held={}MiB",
                class.class,
                class.jobs,
                mib(class.charge),
                mib(class.held)
            );
        }
        text.push(']');
        out.write_str(&text)
    }
}

#[cfg(test)]
#[path = "memory_terms_tests.rs"]
mod tests;
