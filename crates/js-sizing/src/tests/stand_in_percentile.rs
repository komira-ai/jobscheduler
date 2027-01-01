//! A key read for a job of another key with no run of its own (a stand-in: a kind for a new
//! target, a client's whole history) is read at the nearest-rank 90th percentile of its runs
//! ([`STAND_IN_PERMILLE`]: the `ceil(0.9 x n)`-th smallest), and never below what the key books
//! for a job of its own at the same place (its median, or its mean for the flat charge): its
//! memory booking ([`Summaries::stand_in_memory`]), its flat memory charge
//! ([`Summaries::stand_in_memory_charge`]), its CPU booking ([`Summaries::stand_in_cpu`]) and its
//! flat CPU charge ([`Summaries::stand_in_curve_cpu_millis`]).

use super::*;

fn stand_in(s: &Summaries, k: &Key) -> Option<u64> {
    s.stand_in_memory(k, DAY, &Bounds::default())
}

/// `light` samples of `small` then `heavy` samples of `large`, each one success, on `k`.
fn mixed(k: &Key, (light, small): (usize, u64), (heavy, large): (usize, u64)) -> Summaries {
    let mut s = Summaries::default();
    feed(&mut s, k, &success(small), light);
    feed(&mut s, k, &success(large), heavy);
    s
}

/// Asserts the constant is the 90th percentile, in thousandths. Catches another percentile.
#[test]
fn the_stand_in_percentile_is_the_90th() {
    assert_eq!(STAND_IN_PERMILLE, 900);
}

/// Asserts a kind whose last 32 peaks are 28 at 2 GiB and 4 at 20 GiB books 20 GiB with the margin
/// for a new target (the 29th smallest of 32): `1.2 x 20 GiB + 128 MiB`, rounded up to 256 MiB,
/// 24.25 GiB, where its median books 2.75 GiB; and that 29 at 2 GiB and 3 at 20 GiB book 2.75 GiB
/// (the 29th smallest is 2 GiB). Catches the median booked, a rank one too low (the 28th) or one
/// too high (the 30th), and a percentile over all of the key's samples rather than its last 32.
#[test]
fn a_stand_in_books_the_29th_smallest_of_its_last_32_peaks() {
    let k = linux(1);
    let four = mixed(&k, (28, 2 * GIB), (4, 20 * GIB));
    assert_eq!(stand_in(&four, &k), Some(97 * 256 * MIB));
    assert_eq!(
        four.median_memory(&k, DAY, &Bounds::default()),
        Some(11 * 256 * MIB)
    );
    let three = mixed(&k, (29, 2 * GIB), (3, 20 * GIB));
    assert_eq!(stand_in(&three, &k), Some(11 * 256 * MIB));
    let mut older = mixed(&k, (0, 0), (4, 20 * GIB));
    feed(&mut older, &k, &success(2 * GIB), 32);
    assert_eq!(
        stand_in(&older, &k),
        Some(11 * 256 * MIB),
        "heavy runs aged out"
    );
}

/// Asserts the rank on few samples: one sample answers with it and the margin (at least 1 GiB),
/// two answer with the larger (`ceil(1.8)`, the 2nd), ten with the 9th smallest and eleven with the
/// 10th; no sample, no answer. Catches a floor in place of the ceiling of the rank.
#[test]
fn the_stand_in_rank_is_the_ceiling_of_nine_tenths_of_the_count() {
    let k = linux(1);
    assert_eq!(stand_in(&Summaries::default(), &k), None);
    assert_eq!(
        stand_in(&mixed(&k, (1, 3 * GIB), (0, 0)), &k),
        Some(15 * 256 * MIB)
    );
    assert_eq!(
        stand_in(&mixed(&k, (1, 100 * MIB), (0, 0)), &k),
        Some(MIN_MEMORY)
    );
    assert_eq!(
        stand_in(&mixed(&k, (1, GIB), (1, 3 * GIB)), &k),
        Some(15 * 256 * MIB)
    );
    let nine_of_ten = mixed(&k, (9, GIB), (1, 3 * GIB));
    assert_eq!(
        stand_in(&nine_of_ten, &k),
        Some(6 * 256 * MIB),
        "the 9th of 10"
    );
    let ten_of_eleven = mixed(&k, (9, GIB), (2, 3 * GIB));
    assert_eq!(
        stand_in(&ten_of_eleven, &k),
        Some(15 * 256 * MIB),
        "the 10th of 11"
    );
}

/// Asserts a stand-in's own kill floor counts only while its kills are frequent, as the median
/// stand-in's did: two kill events within 256 runs book the 16 GiB floor through the sixth day,
/// and the 90th percentile of the samples (500 MiB, so 1 GiB) on the seventh. Catches a floor
/// that never lapses and one dropped while the kills are frequent.
#[test]
fn a_stand_in_books_its_floor_only_while_its_kills_are_frequent() {
    let mut s = Summaries::default();
    let k = linux(1);
    feed(&mut s, &k, &success(500 * MIB), 10);
    feed(&mut s, &k, &kill(4 * GIB, GIB, Some(8 * GIB)), 1);
    feed(&mut s, &k, &success(500 * MIB), 10);
    feed(&mut s, &k, &kill(8 * GIB, GIB, Some(16 * GIB)), 1);
    let on = |day: Day| s.stand_in_memory(&k, day, &Bounds::default());
    assert_eq!(on(DAY), Some(16 * GIB));
    assert_eq!(on(Day(DAY.0 + RAISE_ONLY_DAYS - 1)), Some(16 * GIB));
    assert_eq!(
        on(Day(DAY.0 + RAISE_ONLY_DAYS)),
        Some(GIB),
        "the window lapsed"
    );
}

/// Asserts a stand-in is the larger of its fresh levels and none once stale, and its flat charge
/// is the 90th percentile of the first fresh level's last 32 samples with no margin: 20 GiB of 28
/// at 2 GiB and 4 at 20 GiB, where their mean is 4.25 GiB; none without a sample or once stale.
/// Catches the mean alone in the charge, a margin added to it, and a stale level read.
#[test]
fn a_stand_in_reads_its_fresh_levels_and_its_charge_has_no_margin() {
    let mut s = mixed(&linux(1), (3, 500 * MIB), (0, 0));
    feed(&mut s, &linux(2), &success(3 * GIB), 4);
    // L1 of config 1 books 1 GiB; L2 holds 3 small and 4 large runs: the 7th smallest, 3 GiB.
    assert_eq!(stand_in(&s, &linux(1)), Some(15 * 256 * MIB));
    let stale = Day(DAY.0 + STALE_DAYS + 1);
    assert_eq!(
        s.stand_in_memory(&linux(1), stale, &Bounds::default()),
        None
    );

    let k = linux(1);
    let four = mixed(&k, (28, 2 * GIB), (4, 20 * GIB));
    assert_eq!(four.stand_in_memory_charge(&k, DAY), Some(20 * GIB));
    assert_eq!(four.mean_memory(&k, DAY), Some(17 * GIB / 4));
    assert_eq!(Summaries::default().stand_in_memory_charge(&k, DAY), None);
    assert_eq!(four.stand_in_memory_charge(&k, stale), None);
}

/// Asserts a stand-in's CPU is the 29th smallest of its last 32 runs' means: of 28 runs at one
/// core and 4 at eight, eight cores booked (where its own CPU, the median, is one core) and 8,000 m
/// charged flat by a curve host; of 8 runs at one core and 2 at 7.3, 7.3 cores (the 9th smallest
/// of 10) booked as 7.5 cores and charged as sampled; none
/// without a CPU sample or once stale. Catches the median of the means read for a stand-in, and a
/// stand-in booking that is not rounded up to a quarter core.
#[test]
fn a_stand_in_books_the_90th_percentile_of_its_runs_mean_cpu() {
    let (k, b) = (linux(1), Bounds::default());
    let mut s = Summaries::default();
    assert_eq!(s.stand_in_cpu(&k, DAY, &b), None);
    assert_eq!(s.stand_in_curve_cpu_millis(&k, DAY, &b), None);
    feed(&mut s, &k, &busy(1_000, Some(0)), 28);
    feed(&mut s, &k, &busy(8_000, Some(0)), 4);
    assert_eq!(s.stand_in_cpu(&k, DAY, &b), Some(8_000));
    assert_eq!(s.cpu(&k, DAY, &b), Some(1_000));
    assert_eq!(s.stand_in_curve_cpu_millis(&k, DAY, &b), Some(8_000));
    assert_eq!(s.curve_cpu_millis(&k, DAY, &b), Some(1_000));
    let stale = Day(DAY.0 + STALE_DAYS + 1);
    assert_eq!(s.stand_in_cpu(&k, stale, &b), None);

    let mut odd = Summaries::default();
    feed(&mut odd, &k, &busy(1_000, Some(0)), 8);
    feed(&mut odd, &k, &busy(7_300, Some(0)), 2);
    assert_eq!(
        odd.stand_in_cpu(&k, DAY, &b),
        Some(7_500),
        "the 9th of 10, rounded up"
    );
    assert_eq!(odd.stand_in_curve_cpu_millis(&k, DAY, &b), Some(7_300));
}

/// Asserts a summary's stand-in CPU keeps the rules of its own CPU: the cold cost (at most the
/// node's CPUs) as its flat charge while it has no CPU sample, and the 90th percentile of its peaks
/// for a heavy tail over twice its 90th percentile of means. Catches a stand-in figure with no CPU
/// sample other than the cold cost, and a heavy tail left out of the stand-in booking.
#[test]
fn a_summarys_stand_in_cpu_keeps_the_cold_cost_and_the_heavy_tail() {
    let b = Bounds::default();
    let small = Bounds {
        node_cpu_millis: 1_000,
        ..Bounds::default()
    };
    let none = Summary::new(Basis::Cgroup, DAY);
    assert_eq!(none.stand_in_curve_cpu_millis(&b), COLD_CPU_MILLIS);
    assert_eq!(none.stand_in_curve_cpu_millis(&small), 1_000);

    let mut peaky = Summary::new(Basis::Cgroup, DAY);
    let run = Run {
        cpu_peak_millis: Some(40_000),
        ..busy(1_000, Some(0))
    };
    for _ in 0..32 {
        peaky.observe(&run, DAY, &b);
    }
    assert_eq!(peaky.stand_in_curve_cpu_millis(&b), 1_000);
    let mut s = Summaries::default();
    feed(&mut s, &linux(1), &run, 32);
    assert_eq!(s.stand_in_cpu(&linux(1), DAY, &b), Some(40_000));
}

/// Asserts a stand-in's flat charge is never below the mean of its samples: of 29 peaks at 1 GiB
/// and 3 at 40 GiB the 29th smallest is 1 GiB and the mean, 4.65625 GiB, is charged. Catches the
/// 90th percentile charged alone where one heavy run in eleven or more lifts the mean above it.
#[test]
fn a_stand_in_charge_is_the_mean_where_that_is_above_the_90th_percentile() {
    let k = linux(1);
    let three = mixed(&k, (29, GIB), (3, 40 * GIB));
    assert_eq!(three.mean_memory(&k, DAY), Some(149 * GIB / 32));
    assert_eq!(three.stand_in_memory_charge(&k, DAY), Some(149 * GIB / 32));
    assert_eq!(
        stand_in(&three, &k),
        Some(6 * 256 * MIB),
        "the booking: 1.2 x 1 GiB + 128 MiB, as the median books"
    );
}

/// Asserts a stand-in's CPU booking is never below the key's own: of 28 runs at one core and 4 at
/// eight, every one peaking at ten cores, the key's own booking is its heavy tail, ten cores (the
/// peaks are over twice the median, one core), while the tail is not over twice the 90th
/// percentile, eight cores; the stand-in books the ten cores, and is charged flat the eight
/// cores, the larger of the two percentiles of the means. Catches a stand-in whose higher base
/// switched off the heavy tail its own key books.
#[test]
fn a_stand_in_cpu_is_the_keys_own_booking_where_that_is_above_the_90th_percentile() {
    let (k, b) = (linux(1), Bounds::default());
    let peaking = |mean: u64| Run {
        cpu_peak_millis: Some(10_000),
        ..busy(mean, Some(0))
    };
    let mut s = Summaries::default();
    feed(&mut s, &k, &peaking(1_000), 28);
    feed(&mut s, &k, &peaking(8_000), 4);
    assert_eq!(s.cpu(&k, DAY, &b), Some(10_000));
    assert_eq!(s.stand_in_cpu(&k, DAY, &b), Some(10_000));
    assert_eq!(s.stand_in_curve_cpu_millis(&k, DAY, &b), Some(8_000));
}

/// Asserts every stand-in reading reads past a level it cannot read: a fresh L1 with no CPU sample
/// leaves the CPU booking and the flat CPU charge to L2 (four runs at four cores); an L1 last seen
/// past the stale window leaves the memory booking, the flat memory charge and the CPU to L2 (its
/// runs peaked at 1 GiB, booked 1.5 GiB with the margin; of its eight runs' means, four at one
/// core and four at four, the 8th smallest is four cores); and a key with no config reads its L2
/// alone. Catches a stand-in that read its first level whatever that level held.
#[test]
fn a_stand_in_reads_past_a_level_it_cannot_read() {
    let b = Bounds::default();
    let mut idle = Summaries::default();
    feed(&mut idle, &linux(1), &success(3 * GIB), 4);
    feed(&mut idle, &linux(2), &busy(4_000, Some(0)), 4);
    assert_eq!(idle.stand_in_cpu(&linux(1), DAY, &b), Some(4_000));
    assert_eq!(
        idle.stand_in_curve_cpu_millis(&linux(1), DAY, &b),
        Some(4_000)
    );

    let mut stale = Summaries::default();
    let old = Day(DAY.0 - STALE_DAYS - 1);
    feed_on(&mut stale, &linux(1), &busy(1_000, Some(0)), 4, old);
    feed(&mut stale, &linux(2), &busy(4_000, Some(0)), 4);
    for k in [linux(1), linux(1).l2()] {
        assert_eq!(stale.stand_in_memory(&k, DAY, &b), Some(6 * 256 * MIB));
        assert_eq!(stale.stand_in_memory_charge(&k, DAY), Some(GIB));
        assert_eq!(stale.stand_in_cpu(&k, DAY, &b), Some(4_000));
        assert_eq!(stale.stand_in_curve_cpu_millis(&k, DAY, &b), Some(4_000));
    }
}
