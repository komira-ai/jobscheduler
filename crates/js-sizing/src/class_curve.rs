//! A class's curve, for CPU and for memory alike: what a job of the class is predicted to use at
//! each offset ahead of it, given the age the job has reached.
//!
//! A [`ClassCurve`] is read from a [`Profile`] and the [`TailSpans`] kept beside it. It keeps, for
//! each kept run, its decay weight, how long it lasted and what it used at each slot of the one
//! layout ([`crate::slot_of`]) it reached. [`ClassCurve::ahead`] conditions the class on the job
//! having reached its age: the population is the kept runs that lasted at least that long, each
//! at its weight (every run weighs alike when all of them weigh 0), and a run that had ended by
//! an age counts 0 there. All arithmetic is integer, so every architecture agrees.

use crate::MIB;
use crate::profile::{Combine, Profile};
use crate::slots::{offset_slots_before, slot_ms, slot_of};
use crate::tail_spans::TailSpans;

/// One kept run of a class as the curve reads it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct KeptRun {
    /// The run's decay weight in Q32.
    pub(crate) weight: u64,
    /// How long the run lasted, in milliseconds, at most 24 hours.
    pub(crate) lasted_ms: u64,
    /// What the run used at each slot of the layout it reached: thousandths of a sixteenth of a
    /// core (1000 a sixteenth) for CPU, MiB for memory.
    pub(crate) values: Vec<u32>,
}

/// The weights of a class's kept runs and what each used, slot by slot, read as one resource.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ClassCurve {
    combine: Combine,
    runs: Vec<KeptRun>,
}

/// `num / den` rounded half up; `den` is never 0 where this is used.
fn rounded(num: u128, den: u128) -> u64 {
    u64::try_from((num * 2 + den) / (den * 2)).unwrap_or(u64::MAX)
}

impl ClassCurve {
    /// The curve of `profile` and `spans` at `at_ms`; `None` for a profile with no kept run. A
    /// profile of [`crate::CPU_UNIT`] reads in millicores, one of [`crate::MEMORY_UNIT`] in bytes.
    ///
    /// `spans` made with another combine than the profile's (memory's with a CPU profile, or the
    /// reverse) hold what the profile does not measure, so they are not read: the class reads as if
    /// it had none.
    #[must_use]
    pub fn of((profile, spans): (&Profile, &TailSpans), at_ms: u64) -> Option<Self> {
        let none = TailSpans::new(profile.combine());
        let spans = if spans.combine() == profile.combine() {
            spans
        } else {
            &none
        };
        let runs = profile.curve_runs(at_ms, spans);
        (!runs.is_empty()).then(|| Self {
            combine: profile.combine(),
            runs,
        })
    }

    /// What a job `age_ms` old is predicted to use at each offset slot ahead of it (the slots of
    /// [`crate::slot_ms`]): the job's term of a host's sum.
    ///
    /// The population is the kept runs that lasted at least `age_ms`. At each age slot `j` the
    /// class's figure is the mean of what each run of the population used there, at the run's
    /// weight, a run that had ended by then counting 0. Offset slot `k` covers the ages from
    /// `age_ms` plus its start to `age_ms` plus its end. For CPU its figure is the mean of the
    /// age slots' figures it covers, each by the milliseconds of the slot it covers, in
    /// millicores from the thousandths of a sixteenth of a core it is read in, rounded half up once; for memory it is the largest
    /// of them, in bytes, rounded half up once. The row ends at the first offset slot whose age
    /// is at or past the longest run of the population: the term is 0 from there on, and the row
    /// is empty for a job as old as the longest run. `None` when the population is empty (the job
    /// has outlived every kept run). Nothing is added and nothing is floored.
    #[must_use]
    pub fn ahead(&self, age_ms: u64) -> Option<Vec<u64>> {
        self.read(age_ms, false)
    }

    /// What [`ClassCurve::ahead`] would read if a run that had ended did not count at all: the
    /// figure of an age slot is the mean over the runs of the population that reached it, not over
    /// all of them. Kept to measure the two definitions against what hosts showed; placement does
    /// not read it. The figure of each age slot is taken to 2^-32 of a unit, so it differs
    /// from an exact mean by less than that.
    #[must_use]
    pub fn ahead_survivors(&self, age_ms: u64) -> Option<Vec<u64>> {
        self.read(age_ms, true)
    }

    /// Where the row of a job `age_ms` old ends, in milliseconds ahead of it: the end of its last
    /// offset slot; 0 when the row is empty or the job has outlived every kept run.
    #[must_use]
    pub fn end_ms(&self, age_ms: u64) -> u64 {
        let longest = self.longest(age_ms).unwrap_or(0);
        offset_slots_before(age_ms, longest)
            .checked_sub(1)
            .map_or(0, |last| slot_ms(last).1)
    }

    /// The longest any run of the population of a job `age_ms` old lasted; `None` when it is empty.
    fn longest(&self, age_ms: u64) -> Option<u64> {
        let lasted = self.runs.iter().map(|run| run.lasted_ms);
        lasted.filter(|lasted| *lasted >= age_ms).max()
    }

    /// The row of a job `age_ms` old; `survivors` reads the mean over the runs that reached each age
    /// slot ([`ClassCurve::ahead_survivors`]).
    fn read(&self, age_ms: u64, survivors: bool) -> Option<Vec<u64>> {
        let longest = self.longest(age_ms)?;
        let population: Vec<&KeptRun> = self
            .runs
            .iter()
            .filter(|run| run.lasted_ms >= age_ms)
            .collect();
        let alike = population.iter().all(|run| run.weight == 0);
        let weight = |run: &KeptRun| if alike { 1 } else { u128::from(run.weight) };
        let slots = population.iter().map(|run| run.values.len()).max();
        let mut sum = vec![0u128; slots.unwrap_or_default()];
        let mut weighed = vec![0u128; sum.len()];
        for run in &population {
            for (slot, &value) in run.values.iter().enumerate() {
                sum[slot] += weight(run) * u128::from(value);
                weighed[slot] += weight(run);
            }
        }
        let (figure, whole) = if survivors {
            let scaled = sum.iter().zip(&weighed);
            let fixed = scaled.map(|(sum, weighed)| (sum << 32).checked_div(*weighed).unwrap_or(0));
            (fixed.collect(), 1u128 << 32)
        } else {
            (sum, population.iter().map(|run| weight(run)).sum())
        };
        let rows = (0..offset_slots_before(age_ms, longest)).map(|k| {
            let (from, to) = slot_ms(k);
            let (from, to) = (age_ms.saturating_add(from), age_ms.saturating_add(to));
            let ages = slot_of(from)..=slot_of(to - 1);
            let at = |age: usize| figure.get(age).copied().unwrap_or(0);
            match self.combine {
                Combine::Max => rounded(ages.map(at).fold(0, u128::max) * u128::from(MIB), whole),
                Combine::Mean => {
                    let covered = |age: usize| {
                        let (begin, end) = slot_ms(age);
                        u128::from(to.min(end) - from.max(begin))
                    };
                    let total: u128 = ages.map(|age| at(age) * covered(age)).sum();
                    rounded(total, whole * 16 * u128::from(to - from))
                }
            }
        });
        Some(rows.collect())
    }
}
