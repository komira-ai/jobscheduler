//! What a class's kept memory runs held after their 128th second, span by span ([`TailSpans`]),
//! and what a [`MemoryCurve`] read with them charges a job in its tail: what the runs that
//! reached each age ahead of it held there, not their peak after 128 s at every age.

use super::*;

/// When the runs of these tests end, and when every profile is read: each run weighs the same.
const E: u64 = 10 * HALF_LIFE_MS;

/// The flat memory booking of these tests' classes: above every run's peak with the margin.
const FLAT: u64 = 16 * GIB;

/// A series of points of `every` seconds, in MiB, whose run lasts exactly its points.
fn pts(points: &[u32], every: u32) -> RunSeries<'_> {
    RunSeries {
        granularity_secs: every,
        points,
        run_usec: points.len() as u64 * u64::from(every) * 1_000_000,
    }
}

/// `secs` seconds as the parts `(seconds, MiB)` in order.
fn series(parts: &[(usize, u32)]) -> Vec<u32> {
    parts
        .iter()
        .flat_map(|&(secs, mib)| std::iter::repeat_n(mib, secs))
        .collect()
}

/// `mib` with the margin of the flat memory booking, in bytes: `bytes + ceil(bytes / 5) +
/// 128 MiB`.
fn margined(mib: u64) -> u64 {
    let bytes = mib * MIB;
    bytes + bytes.div_ceil(5) + 128 * MIB
}

/// A memory profile and the spans that learned `runs` one-second series, each `n` clean runs
/// ending at `E`, in order; the spans learn a run only when `spans` is set.
fn class(runs: &[(&Vec<u32>, usize)], spans: bool) -> (Profile, TailSpans) {
    let mut profile = Profile::new(MEMORY_UNIT);
    let mut tail = TailSpans::default();
    for &(points, n) in runs {
        for _ in 0..n {
            let checked = profile.check_and_learn(pts(points, 1), E, true);
            if checked.learned && spans {
                tail.learn(pts(points, 1), E);
            }
        }
    }
    (profile, tail)
}

/// A compile that peaks early: 1 GiB to its 200th second, 10 GiB for the next 100 s, then 2 GiB
/// to its 700th second.
fn early_peak() -> Vec<u32> {
    series(&[(200, 1_024), (100, 10_240), (400, 2_048)])
}

/// Asserts the layout a memory charge is judged at: 2 s slots to 128 s, then spans of 32 s, the
/// last from 1888 s on, an age past it in the last. Catches an age at a slot's edge put in the
/// slot before it, and a slot past the last read as nothing.
#[test]
fn the_memory_slots_are_2_s_to_128_s_then_spans_of_32_s() {
    assert_eq!(MEMORY_SLOTS, 120);
    assert_eq!(memory_slot(0), 0);
    assert_eq!(memory_slot(1_999), 0);
    assert_eq!(memory_slot(2_000), 1);
    assert_eq!(memory_slot(127_999), 63);
    assert_eq!(memory_slot(128_000), 64);
    assert_eq!(memory_slot(159_999), 64);
    assert_eq!(memory_slot(160_000), 65);
    assert_eq!(memory_slot(1_887_999), 118);
    assert_eq!(memory_slot(1_888_000), 119);
    assert_eq!(memory_slot(u64::MAX), 119);
    assert_eq!(memory_slot_ms(0), (0, Some(2_000)));
    assert_eq!(memory_slot_ms(63), (126_000, Some(128_000)));
    assert_eq!(memory_slot_ms(64), (128_000, Some(160_000)));
    assert_eq!(memory_slot_ms(118), (1_856_000, Some(1_888_000)));
    assert_eq!(memory_slot_ms(119), (1_888_000, None));
    assert_eq!(memory_slot_ms(500), (1_888_000, None));
}

/// Asserts how a row over the memory slots reads in the slots of a CPU curve: its start slots as
/// they are, then the most of its tail spans in the one slot from 128 s on, wherever in the tail
/// that most is; a row with no tail spans gets 0 there. Catches the slot from 128 s on read as
/// the first tail span only, or as the last.
#[test]
fn a_memory_row_reads_in_curve_slots_as_its_start_then_its_most_from_128_s() {
    let mut row: Vec<u64> = (0..MEMORY_SLOTS as u64).collect();
    row[START_SLOTS + 7] = 1_000;
    let curve = in_curve_slots(&row);
    assert_eq!(curve.len(), CURVE_SLOTS);
    assert_eq!(&curve[..START_SLOTS], &row[..START_SLOTS]);
    assert_eq!(curve[START_SLOTS], 1_000);
    let start: Vec<u64> = vec![5; START_SLOTS];
    assert_eq!(in_curve_slots(&start), [start.clone(), vec![0]].concat());
}

/// Asserts what a run is taken to hold span by span: a run of 24 s points from 120 s to 216 s
/// (300, 400, 200, 500 MiB) holds 400 MiB in the span from 128 s (its 120 s to 144 s point
/// straddles the start of the tail, then 144 s to 168 s), 400 MiB in the one from 160 s (the
/// point from 144 s straddles it) and 500 MiB in the one from 192 s (its last point, 192 s to
/// 216 s); a run that ended by 128 s
/// holds no span; and a run of 2000 s holds its most from 1888 s on in the last span. Catches a
/// point counted only in the span it starts in, a run's start slots counted in its tail, and a
/// run past the last span given more spans than the record keeps.
#[test]
fn a_run_is_taken_to_hold_its_most_in_each_span_of_32_s_after_128_s() {
    let points = [vec![100; 5], vec![300, 400, 200, 500]].concat();
    assert_eq!(tail_spans_of(pts(&points, 24)), vec![400, 400, 500]);
    assert_eq!(tail_spans_of(pts(&[700; 64], 2)), Vec::<u32>::new());
    let long = series(&[(1_888, 100), (100, 900), (12, 50)]);
    let spans = tail_spans_of(pts(&long, 1));
    assert_eq!(spans.len(), TAIL_SPANS);
    assert_eq!(spans[0], 100);
    assert_eq!(spans[TAIL_SPANS - 2], 100);
    assert_eq!(spans[TAIL_SPANS - 1], 900);
}

/// Asserts the rule the over-count of a host's memory broke: 24 runs of a compile hold 1 GiB to
/// their 200th second, 10 GiB for 100 s, then 2 GiB to their 700th. With their spans kept, a job
/// 400 s old (past the runs' peak) is charged the 2 GiB they held after it with the margin, at
/// every slot until the span in which they ended, and nothing after; a job 150 s old is charged
/// 1 GiB with the margin until the span the runs' peak began in, then the peak. Read without
/// spans (a class whose runs a build before them kept), the job 400 s old is charged the runs'
/// peak after 128 s in every span they reached. Catches a job in its tail charged its class's
/// peak after 128 s at every slot ahead, whatever its age.
#[test]
fn a_job_past_its_runs_peak_is_charged_what_they_held_after_it() {
    let early = early_peak();
    let (p, spans) = class(&[(&early, 24)], true);
    let curve = MemoryCurve::from_first_run((&p, &spans), FLAT, E).unwrap();
    // The runs reached the span from 672 s (they end at 700 s): the 64 slots of 2 s ahead (ages
    // to 528 s), then the 6 spans of 32 s ahead whose ages reach into it.
    let after = [vec![margined(2_048); 64 + 6], vec![0; MEMORY_SLOTS - 70]].concat();
    assert_eq!(curve.ahead(400_000), after);
    let young = curve.ahead(150_000);
    assert_eq!(young[0], margined(1_024));
    assert_eq!(young[20], margined(1_024), "ages 190 s to 192 s");
    assert_eq!(
        young[21],
        margined(10_240),
        "ages 192 s to 194 s, the span from 192 s"
    );
    let (p, none) = class(&[(&early, 24)], false);
    let unspanned = MemoryCurve::from_first_run((&p, &none), FLAT, E).unwrap();
    assert_eq!(unspanned.charge(400_000, 0), margined(10_240));
    assert_eq!(unspanned.charge(400_000, 69), margined(10_240));
    assert_eq!(unspanned.charge(400_000, 70), 0);
}

/// Asserts what a job of a class whose few long runs alone reach late ages is charged in its
/// tail: of twenty runs holding 1 GiB to their 128th second, eighteen then hold 3 GiB to their
/// 140th and two 10 GiB to their 900th. At age 0 a job is charged 1 GiB with the margin over the
/// start slots, the 90th percentile of the twenty, 3 GiB with the margin, in the span from 128 s
/// that all of them reach, and nothing after it, as nine in ten of the twenty had ended by then. A
/// job 200 s old, which only the two long runs reached, is charged their 10 GiB with the margin
/// at each slot ahead until the span they last reached (from 896 s of its age) and nothing after.
/// Catches a span charged by the runs still running there alone (the young job charged the two
/// long runs' 10 GiB from its 160th second), a span charged by the runs that ended before it for
/// a job that outlived them, and a span charged past the last one a run reached.
#[test]
fn a_job_is_charged_at_each_span_what_the_runs_that_reached_its_age_held() {
    let short = series(&[(128, 1_024), (12, 3_072)]);
    let long = series(&[(128, 1_024), (772, 10_240)]);
    let (p, spans) = class(&[(&long, 2), (&short, 18)], true);
    let curve = MemoryCurve::from_first_run((&p, &spans), FLAT, E).unwrap();
    let expected = [
        vec![margined(1_024); START_SLOTS],
        vec![margined(3_072)],
        vec![0; MEMORY_SLOTS - START_SLOTS - 1],
    ]
    .concat();
    assert_eq!(curve.ahead(0), expected);
    let age = 200_000;
    let last = memory_slot(896_000);
    let older: Vec<u64> = (0..MEMORY_SLOTS)
        .map(|k| {
            let from = memory_slot(age + memory_slot_ms(k).0);
            if from <= last { margined(10_240) } else { 0 }
        })
        .collect();
    assert_eq!(curve.ahead(age), older);
}

/// Asserts that the spans hold a run only in step with the profile: of 64 runs kept, the spans
/// keep the last 63 (the first was learned before them), so the curve reads the first by its peak
/// after 128 s and the rest by their spans; a 65th run leaves the profile's oldest and fills the
/// spans to the same 64 runs, and a 66th leaves the oldest of both; and spans out of step
/// (another run's end time) are not read. Catches spans read against the wrong run, and
/// spans kept past the profile's last run.
#[test]
fn the_spans_are_read_only_in_step_with_the_profiles_runs() {
    let early = early_peak();
    let mut profile = Profile::new(MEMORY_UNIT);
    let mut spans = TailSpans::default();
    for n in 0..64u64 {
        profile.check_and_learn(pts(&early, 1), E + n, true);
        if n > 0 {
            spans.learn(pts(&early, 1), E + n);
        }
    }
    assert_eq!(spans.len(), 63);
    let curve = MemoryCurve::from_first_run((&profile, &spans), FLAT, E + 64).unwrap();
    // One run in 64 read at its peak is under the 90th percentile.
    assert_eq!(curve.charge(400_000, 0), margined(2_048));
    profile.check_and_learn(pts(&early, 1), E + 64, true);
    spans.learn(pts(&early, 1), E + 64);
    assert_eq!(spans.len(), 64);
    assert_eq!(profile.runs(), 64);
    profile.check_and_learn(pts(&early, 1), E + 65, true);
    spans.learn(pts(&early, 1), E + 65);
    assert_eq!((spans.len(), profile.runs()), (64, 64));
    let curve = MemoryCurve::from_first_run((&profile, &spans), FLAT, E + 65).unwrap();
    assert_eq!(curve.ahead(400_000)[69], margined(2_048));
    assert_eq!(curve.ahead(400_000)[70], 0);
    let mut stale = TailSpans::default();
    for n in 0..64u64 {
        stale.learn(pts(&early, 1), E + 1_000 + n);
    }
    let curve = MemoryCurve::from_first_run((&profile, &stale), FLAT, E + 64).unwrap();
    assert_eq!(curve.charge(400_000, 0), margined(10_240));
    assert!(!stale.is_empty());
    assert!(stale.heap_bytes() >= 64 * 18 * size_of::<u32>());
}

/// Asserts the stored spans round-trip and decode only when exactly a record of them: the bytes
/// of two runs decode to the same spans and encode to the same bytes; a record cut short or
/// followed by a byte, of another version, of 65 runs, with a run of 57 spans or a span past
/// `u32` decodes to `None`; 64 runs of 56 spans decode. Catches a decoder that loads part of a
/// row, or one longer than the spans keep, as if it were whole.
#[test]
fn stored_spans_round_trip_and_decode_only_whole() {
    let mut spans = TailSpans::default();
    spans.learn(pts(&early_peak(), 1), E);
    spans.learn(pts(&[512; 140], 1), E + 1);
    let stored = StoredTailSpans { spans };
    let bytes = stored.encode();
    assert_eq!(StoredTailSpans::decode(&bytes), Some(stored.clone()));
    assert_eq!(StoredTailSpans::decode(&[]), None);
    for len in 1..bytes.len() {
        assert_eq!(StoredTailSpans::decode(&bytes[..len]), None, "cut at {len}");
    }
    assert_eq!(
        StoredTailSpans::decode(&[bytes.clone(), vec![0]].concat()),
        None
    );
    let mut later = bytes.clone();
    later[0] = 2;
    assert_eq!(StoredTailSpans::decode(&later), None, "another version");
    let run = |spans: usize| [vec![0], vec![u8::try_from(spans).unwrap()], vec![1; spans]].concat();
    let record = |runs: usize, spans: usize| {
        [
            vec![1, u8::try_from(runs).unwrap()],
            run(spans).repeat(runs),
        ]
        .concat()
    };
    assert!(StoredTailSpans::decode(&record(64, 56)).is_some());
    assert_eq!(StoredTailSpans::decode(&record(65, 1)), None, "65 runs");
    assert_eq!(StoredTailSpans::decode(&record(1, 57)), None, "57 spans");
    let past_u32 = [vec![1, 1, 0, 1], vec![0x80, 0x80, 0x80, 0x80, 0x10]].concat();
    assert_eq!(StoredTailSpans::decode(&past_u32), None, "a span past u32");
    assert_eq!(StoredTailSpans::default().encode(), vec![1, 0]);
}
