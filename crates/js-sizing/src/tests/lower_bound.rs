//! The lower bound of a run that ended for an outside reason (`docs/design/sizing.md`, "A run
//! cancelled or lost"): a cancelled or lost run whose memory was measured gives its key its peak
//! plus its swap peak, below the host, as the least its runs need
//! ([`Summaries::memory_lower_bound`]), and nothing else: no sample, mean, estimate, CPU or life.

use super::*;

/// A run of `outcome` that held `peak` (`None`: not measured) and swapped `swap`, for 90 s at a
/// mean of two cores.
fn ended(outcome: Outcome, peak: Option<u64>, swap: u64) -> Run {
    Run {
        outcome,
        wall_us: 90_000_000,
        peak_memory_bytes: peak,
        swap_peak_bytes: swap,
        cpu_usage_us: 180_000_000,
        node_cpu_pressure_permille: Some(0),
        ..success(0)
    }
}

/// A cancelled run that held `peak` and did not swap.
fn cancelled(peak: u64) -> Run {
    ended(Outcome::Cancelled, Some(peak), 0)
}

/// The bare key of the class these tests feed.
fn bare() -> Key {
    key(Basis::Cgroup, None)
}

/// Asserts a key whose only run was cancelled at a peak of 23,437 MiB reads that peak as its lower
/// bound, exactly (no margin, step or least booking), and still has no sample: no mean, no peak
/// figure, no estimate. Catches a cancelled run dropped as if the class had never run (no bound),
/// a bound with the booking's margin (`1.2 x + 128 MiB`), and a cancelled run taken as a sample.
#[test]
fn a_class_whose_one_run_was_cancelled_reads_its_peak_as_a_lower_bound() {
    let mut s = Summaries::default();
    let peak = 23_437 * MIB;
    let observed = s.observe(&bare(), &cancelled(peak), DAY, &Bounds::default());
    assert_eq!(observed.memory, Err(Discard::NotASample));
    assert_eq!(s.memory_lower_bound(&bare(), DAY), Some(peak));
    assert_eq!(s.mean_memory(&bare(), DAY), None);
    assert_eq!(s.peak_memory(&bare(), DAY, &Bounds::default()), None);
    assert_eq!(s.get(&bare()).map(Summary::samples), Some(0));
    assert_eq!(estimate(&s, &bare()), Err(Fallback::Cold));
}

/// Asserts a lost run is read as a cancelled one is: its peak is the key's lower bound. Catches
/// the bound taken from cancelled runs alone.
#[test]
fn a_lost_run_with_a_measured_peak_gives_a_lower_bound_too() {
    let mut s = Summaries::default();
    let lost = ended(Outcome::Lost, Some(9 * GIB), 0);
    assert_eq!(
        s.observe(&bare(), &lost, DAY, &Bounds::default()).memory,
        Err(Discard::NotASample)
    );
    assert_eq!(s.memory_lower_bound(&bare(), DAY), Some(9 * GIB));
}

/// Asserts the bound is the run's peak plus its swap peak, as a node-pressure kill's held sample
/// is, and is kept a byte below the host when that sum reaches it, so a host of no memory gives
/// none. Catches the swap left out (a run whose memory was pushed out reads short of its need), a
/// bound that books a whole host, and a bound of 0 kept as one.
#[test]
fn the_lower_bound_adds_the_swap_peak_and_stays_below_the_host() {
    let mut s = Summaries::default();
    let swapped = ended(Outcome::Cancelled, Some(20 * GIB), 3 * GIB);
    s.observe(&bare(), &swapped, DAY, &Bounds::default());
    assert_eq!(s.memory_lower_bound(&bare(), DAY), Some(23 * GIB));
    let small = Bounds {
        host_memory: 16 * GIB,
        ..Bounds::default()
    };
    let mut s = Summaries::default();
    s.observe(&bare(), &swapped, DAY, &small);
    assert_eq!(s.memory_lower_bound(&bare(), DAY), Some(16 * GIB - 1));
    let none = Bounds {
        host_memory: 1,
        ..Bounds::default()
    };
    let mut s = Summaries::default();
    s.observe(&bare(), &swapped, DAY, &none);
    assert_eq!(
        s.memory_lower_bound(&bare(), DAY),
        None,
        "a host of no memory"
    );
}

/// Asserts a cancelled run with no measured peak, or a peak of 0 (zero is not a measurement),
/// gives no bound, nor does a failed run whatever it held, which is still not a sample. Catches a
/// bound of 0 read as one, a missing peak read as one, and failed runs taken as bounds.
#[test]
fn a_run_with_no_measured_peak_or_a_failed_run_gives_no_bound() {
    for run in [
        ended(Outcome::Cancelled, None, 0),
        ended(Outcome::Cancelled, Some(0), 2 * GIB),
        ended(Outcome::Lost, None, 0),
        ended(Outcome::Failed, Some(20 * GIB), 0),
    ] {
        let mut s = Summaries::default();
        let observed = s.observe(&bare(), &run, DAY, &Bounds::default());
        assert_eq!(observed.memory, Err(Discard::NotASample), "{run:?}");
        assert_eq!(s.memory_lower_bound(&bare(), DAY), None, "{run:?}");
    }
}

/// Asserts a class with samples keeps every figure of them whatever bound beside them: three
/// successes of 2 GiB and a cancelled run at 24 GiB have the mean, the peak figure and the
/// estimate of the three successes alone, and read 24 GiB as their bound; a cancelled run below
/// the samples (1 GiB) changes nothing of them either. Catches a bound counted as a sample (the
/// mean of 2, 2, 2 and 24 GiB is 7.5 GiB) or as a held sample (the peak figure would follow it).
#[test]
fn a_bound_beside_samples_changes_none_of_their_figures() {
    let bounds = Bounds::default();
    let mut plain = Summaries::default();
    feed(&mut plain, &bare(), &success(2 * GIB), 3);
    for bound in [24 * GIB, GIB] {
        let mut s = Summaries::default();
        feed(&mut s, &bare(), &success(2 * GIB), 2);
        feed(&mut s, &bare(), &cancelled(bound), 1);
        feed(&mut s, &bare(), &success(2 * GIB), 1);
        assert_eq!(s.memory_lower_bound(&bare(), DAY), Some(bound));
        assert_eq!(s.mean_memory(&bare(), DAY), Some(2 * GIB));
        assert_eq!(
            s.peak_memory(&bare(), DAY, &bounds),
            plain.peak_memory(&bare(), DAY, &bounds)
        );
        assert_eq!(
            s.median_memory(&bare(), DAY, &bounds),
            plain.median_memory(&bare(), DAY, &bounds)
        );
        assert_eq!(estimate(&s, &bare()), estimate(&plain, &bare()));
        assert_eq!(s.get(&bare()).map(Summary::samples), Some(3));
    }
}

/// Asserts the highest measured memory of a key is the larger of its samples' largest and its
/// lower bound: a key whose only run was cancelled at 24 GiB reads 24 GiB; beside successes of
/// 2 GiB it reads 24 GiB, and 2 GiB beside a cancel at 1 GiB. Catches a class whose runs were all
/// cancelled read as one that never measured its memory, and a bound that lowers the most its
/// samples held.
#[test]
fn the_highest_measured_memory_is_the_larger_of_the_samples_and_the_bound() {
    let mut s = Summaries::default();
    feed(&mut s, &bare(), &cancelled(24 * GIB), 1);
    assert_eq!(s.max_memory(&bare(), DAY), Some(24 * GIB));
    for (bound, most) in [(24 * GIB, 24 * GIB), (GIB, 2 * GIB)] {
        let mut s = Summaries::default();
        feed(&mut s, &bare(), &success(2 * GIB), 2);
        feed(&mut s, &bare(), &cancelled(bound), 1);
        assert_eq!(s.max_memory(&bare(), DAY), Some(most), "{bound}");
    }
    assert_eq!(Summaries::default().max_memory(&bare(), DAY), None);
}

/// Asserts a cancelled run teaches no CPU and no life, whatever it ran: a key whose only runs
/// were cancelled after 90 s at two cores on a quiet host has no CPU sample (it is counted at the
/// cold CPU) and a life of one minute, as a key that never ran. Catches a cancelled run's CPU or
/// wall time learned with its bound.
#[test]
fn a_cancelled_run_teaches_no_cpu_and_no_life() {
    let mut s = Summaries::default();
    feed(&mut s, &bare(), &cancelled(8 * GIB), 5);
    let summary = s.get(&bare()).unwrap();
    assert!(!summary.has_cpu_sample());
    assert_eq!(summary.life_minutes(), 1);
    assert_eq!(s.cpu_counts(), CpuCounts::default());
    assert_eq!(s.cpu(&bare(), DAY, &Bounds::default()), None);
}

/// Asserts the bound is the largest of the key's last 32 runs that gave a sample or a bound: a
/// 24 GiB cancel stands through 31 later successes and leaves with the 32nd; two cancels in a row
/// read the larger of them; and a bound of 24 GiB followed by 31 smaller bounds stands, and the
/// 32nd smaller one takes its place. Catches a bound kept for ever (an old cancel holding a class
/// up after it settled), the newest bound alone, and bounds that do not count as runs.
#[test]
fn a_bound_leaves_once_32_later_runs_gave_a_sample_or_a_bound() {
    let mut s = Summaries::default();
    feed(&mut s, &bare(), &cancelled(24 * GIB), 1);
    feed(&mut s, &bare(), &cancelled(4 * GIB), 1);
    assert_eq!(s.memory_lower_bound(&bare(), DAY), Some(24 * GIB));
    feed(&mut s, &bare(), &success(GIB), 30);
    assert_eq!(s.memory_lower_bound(&bare(), DAY), Some(24 * GIB));
    feed(&mut s, &bare(), &success(GIB), 1);
    assert_eq!(s.memory_lower_bound(&bare(), DAY), Some(4 * GIB));
    feed(&mut s, &bare(), &success(GIB), 1);
    assert_eq!(s.memory_lower_bound(&bare(), DAY), None);

    let mut s = Summaries::default();
    feed(&mut s, &bare(), &cancelled(24 * GIB), 1);
    feed(&mut s, &bare(), &cancelled(2 * GIB), 31);
    assert_eq!(s.memory_lower_bound(&bare(), DAY), Some(24 * GIB));
    feed(&mut s, &bare(), &cancelled(2 * GIB), 1);
    assert_eq!(s.memory_lower_bound(&bare(), DAY), Some(2 * GIB));
}

/// Asserts a failed run takes no slot of the bounds: a cancel followed by 31 successes and any
/// number of failed runs still reads its bound. Catches failed runs counted among the 32.
#[test]
fn a_failed_run_does_not_age_a_bound() {
    let mut s = Summaries::default();
    feed(&mut s, &bare(), &cancelled(24 * GIB), 1);
    feed(&mut s, &bare(), &success(GIB), 31);
    feed(&mut s, &bare(), &ended(Outcome::Failed, Some(GIB), 0), 40);
    assert_eq!(s.memory_lower_bound(&bare(), DAY), Some(24 * GIB));
}

/// Asserts a bound is read from the first fresh level that holds one, as the mean is: a key of a
/// configuration reads its own; a key of another configuration, whose own level holds none, reads
/// the bare level's, which every configuration teaches; a key idle past [`STALE_DAYS`] reads none,
/// and expiring the history forgets it with the samples. Catches a stale bound charged and a
/// bound that outlives its key's samples.
#[test]
fn a_bound_is_read_from_the_first_fresh_level_and_leaves_with_its_samples() {
    let mut s = Summaries::default();
    s.observe(&linux(1), &cancelled(12 * GIB), DAY, &Bounds::default());
    s.observe(&linux(2), &success(GIB), DAY, &Bounds::default());
    assert_eq!(s.memory_lower_bound(&linux(1), DAY), Some(12 * GIB));
    assert_eq!(s.memory_lower_bound(&linux(2), DAY), Some(12 * GIB));
    assert_eq!(s.memory_lower_bound(&bare(), DAY), Some(12 * GIB));
    let late = Day(DAY.0 + STALE_DAYS + 1);
    assert_eq!(s.memory_lower_bound(&bare(), late), None);
    assert_eq!(
        s.memory_lower_bound(&bare(), Day(DAY.0 + STALE_DAYS)),
        Some(12 * GIB)
    );
    s.expire(late);
    assert_eq!(s.memory_lower_bound(&bare(), Day(DAY.0)), None);
}
