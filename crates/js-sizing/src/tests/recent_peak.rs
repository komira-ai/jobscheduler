//! `Summaries::peak_memory`, what a key's own runs book: the nearest-rank 95th percentile of
//! its last 32 samples (the largest under 20 samples, the second largest from 20 on) with the
//! margin, at least the heavy mode that came back over the last 256 or more runs (what runs in
//! two different chunks of 32 reached), its largest held sample of those runs and its kill
//! floor. One outlier run no longer holds the key up, nor does a heavy run older than the last
//! 32 that no run of another chunk matched.

use super::*;

fn peak(s: &Summaries, k: &Key) -> Option<u64> {
    s.peak_memory(k, DAY, &Bounds::default())
}

/// Rule, the farm's measured case: the `sql` `mojo_compile` target booked 15.0 GiB in the
/// window, from a run at 12.39 GiB (`1.2 x 12,690 MiB + 128 MiB` is 15 GiB) still in its
/// last 256, while its runs there peaked at 2.2 to 4.34 GiB. One such run among 30 books
/// nothing, and after the 70 runs it made in the window it books 5.5 GiB (`1.2 x 4,444 MiB +
/// 128 MiB`, rounded up to 256 MiB). Catches the largest peak of the last 256 runs (15 GiB,
/// as booked before).
#[test]
fn the_farms_sql_compile_books_its_recent_runs_not_an_old_outlier() {
    let mut s = Summaries::default();
    let k = linux(1);
    let runs = [2250, 2560, 3070, 3480, 3990, 4444].map(|mib| success(mib * MIB));
    for run in runs.iter().cycle().take(30) {
        feed(&mut s, &k, run, 1);
    }
    feed(&mut s, &k, &success(12_690 * MIB), 1);
    assert_eq!(
        peak(&s, &k),
        Some(11 * GIB / 2),
        "one outlier among 31 runs"
    );
    for run in runs.iter().cycle().take(70) {
        feed(&mut s, &k, run, 1);
    }
    assert_eq!(
        s.get(&k).unwrap().long_max(),
        12_690 * MIB,
        "still in the span"
    );
    assert_eq!(peak(&s, &k), Some(11 * GIB / 2));
}

/// Rule, boundary: under 20 samples the percentile is the largest, so a young key books its
/// heaviest run; from 20 on it is the second largest, so one outlier no longer books and two
/// do. Catches a percentile that drops an outlier of 19 runs, or keeps one of 20.
#[test]
fn one_outlier_among_20_runs_books_nothing_and_two_do() {
    let k = linux(1);
    for (light, books) in [(18, 39 * GIB / 4), (19, 3 * GIB / 2)] {
        let mut s = Summaries::default();
        feed(&mut s, &k, &success(GIB), light);
        feed(&mut s, &k, &success(8 * GIB), 1);
        assert_eq!(
            peak(&s, &k),
            Some(books),
            "{light} light runs and one outlier"
        );
        feed(&mut s, &k, &success(8 * GIB), 1);
        assert_eq!(peak(&s, &k), Some(39 * GIB / 4), "two outliers");
    }
}

/// Rule: only the last 32 samples count: once 32 light runs follow a heavy one, the heavy
/// run is out of the window, though still in the last 256. Catches the largest measured
/// sample of the last 256 runs (it booked 8.75 GiB for 256 runs).
#[test]
fn a_run_older_than_the_last_32_no_longer_books() {
    let mut s = Summaries::default();
    let k = linux(1);
    feed(&mut s, &k, &success(7 * GIB), 1);
    feed(&mut s, &k, &success(GIB), 32);
    assert_eq!(s.get(&k).unwrap().long_max(), 7 * GIB);
    assert_eq!(peak(&s, &k), Some(3 * GIB / 2));
}

/// Rule, the safety kept: a run that reached its booking (a held sample) books a step above
/// that booking however alone it is among the last 32, and for the 256 runs after it; a kill
/// floor of the key's own books above every sample. Catches a held sample or a floor dropped
/// as an outlier.
#[test]
fn a_held_run_and_an_own_kill_floor_still_raise_the_key() {
    let mut s = Summaries::default();
    let k = linux(1);
    feed(&mut s, &k, &success(GIB), 31);
    let at_limit = Run {
        limit_hits: 1,
        booked_memory_bytes: 6 * GIB,
        ..success(6 * GIB)
    };
    feed(&mut s, &k, &at_limit, 1);
    // 6 GiB x 1.2 + 128 MiB = 7.325 GiB, rounded up to 7.5 GiB.
    assert_eq!(peak(&s, &k), Some(15 * GIB / 2), "the held booking");
    feed(&mut s, &k, &success(GIB), 200);
    assert_eq!(peak(&s, &k), Some(15 * GIB / 2), "held for 256 runs");
    s.observe(&k, &heavy_kill(), DAY, &Bounds::default());
    feed(&mut s, &k, &success(GIB), 40);
    assert_eq!(peak(&s, &k), Some(16 * GIB), "the kill's floor");
}

/// Rule, the farm's measured case: a target's compile actions share one class, and each build
/// runs its many small ones (2.2 to 4.34 GiB) before its few large ones (12 GiB). After two
/// builds of 100 small and 12 large runs and 40 small runs of the next, the last 32 runs are
/// all small, yet the next large compile books what the large ones of the builds before used
/// (`1.2 x 12 GiB + 128 MiB`, rounded up to 14.75 GiB). Catches a key that books the 95th
/// percentile of its last 32 runs alone: it booked every build's large compiles at 5.5 GiB.
#[test]
fn a_targets_large_compiles_book_what_they_used_on_the_builds_before() {
    let mut s = Summaries::default();
    let k = linux(1);
    let small = [2250, 2560, 3070, 3480, 3990, 4444].map(|mib| success(mib * MIB));
    for _ in 0..2 {
        for run in small.iter().cycle().take(100) {
            feed(&mut s, &k, run, 1);
        }
        feed(&mut s, &k, &success(12 * GIB), 12);
    }
    for run in small.iter().cycle().take(40) {
        feed(&mut s, &k, run, 1);
    }
    assert_eq!(peak(&s, &k), Some(59 * GIB / 4));
}

/// Rule, boundary: the heavy mode counts once runs in two different chunks of 32 reached it,
/// whatever their number: two heavy runs at the end of one chunk and the start of the next
/// book it after 40 light runs, and two in the middle of one chunk, once out of the last 32,
/// book nothing. Catches a mode counted from one chunk (one burst of outliers would hold a key
/// for 256 runs) or from the last 32 runs alone.
#[test]
fn a_heavy_mode_books_when_two_chunks_reached_it_not_one() {
    let k = linux(1);
    for (light_before, books, what) in [
        (31, 39 * GIB / 4, "two heavy runs in two chunks"),
        (10, 3 * GIB / 2, "two heavy runs in one chunk"),
    ] {
        let mut s = Summaries::default();
        feed(&mut s, &k, &success(GIB), light_before);
        feed(&mut s, &k, &success(8 * GIB), 2);
        feed(&mut s, &k, &success(GIB), 40);
        assert_eq!(peak(&s, &k), Some(books), "{what}");
    }
}

/// Rule, boundary: the heavy mode books for the span of nine chunks and no longer: heavy runs
/// in the first two chunks of 32 still book after the 288th run, and the 289th, which starts a
/// tenth chunk in the first one's place, leaves one chunk that reached them. Catches a span
/// that forgets the mode a chunk early or holds it past the nine chunks kept.
#[test]
fn a_heavy_mode_books_until_the_chunks_that_reached_it_leave_the_span() {
    let mut s = Summaries::default();
    let k = linux(1);
    feed(&mut s, &k, &success(GIB), 31);
    feed(&mut s, &k, &success(8 * GIB), 2);
    feed(&mut s, &k, &success(GIB), 288 - 33);
    assert_eq!(peak(&s, &k), Some(39 * GIB / 4), "after 288 runs");
    feed(&mut s, &k, &success(GIB), 1);
    assert_eq!(peak(&s, &k), Some(3 * GIB / 2), "after 289");
}
