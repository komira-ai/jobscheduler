//! A class's kept runs held span by span for both resources ([`TailSpans`] with a combine) and the
//! stored forms: the full record ([`StoredRunSpans`]) and the earlier one ([`StoredTailSpans`]),
//! which keeps being written in its own shape.

use super::*;

/// When the runs of these tests end, and when every profile is read: each run weighs the same.
const E: u64 = 10 * HALF_LIFE_MS;

fn pts(points: &[u32], every: u32) -> RunSeries<'_> {
    RunSeries {
        granularity_secs: every,
        points,
        run_usec: points.len() as u64 * u64::from(every) * 1_000_000,
    }
}

/// `secs` seconds as the parts `(seconds, value)` in order.
fn series(parts: &[(usize, u32)]) -> Vec<u32> {
    parts
        .iter()
        .flat_map(|&(secs, value)| std::iter::repeat_n(value, secs))
        .collect()
}

/// Asserts the spans of a run for both combines: a run of 24 s points from 120 s to 216 s
/// (300, 400, 200 and 500) holds the most in a span, 400, 400 and 500, and the mean over the span's
/// 32 s in thousandths: 350 (16 s of 300 and 16 s of 400), 250 (8 s of 400 and 24 s of 200) and
/// 375 (24 s of 500, the run having ended 8 s into the span); two seconds after 128 s of 1 and 2
/// hold 2 as most and 93.75 (94 thousandths, half up) as mean; a run that ended by 128 s holds
/// none.
#[test]
fn a_run_holds_the_most_or_the_mean_of_its_seconds_in_each_span_after_128_s() {
    let points = [vec![100; 5], vec![300, 400, 200, 500]].concat();
    let run = pts(&points, 24);
    assert_eq!(tail_spans_with(run, Combine::Max), vec![400, 400, 500]);
    assert_eq!(
        tail_spans_with(run, Combine::Mean),
        vec![350_000, 250_000, 375_000]
    );
    let two = [vec![0; 128], vec![1, 2]].concat();
    assert_eq!(tail_spans_with(pts(&two, 1), Combine::Max), vec![2]);
    assert_eq!(tail_spans_with(pts(&two, 1), Combine::Mean), vec![94]);
    assert!(tail_spans_with(pts(&[7; 64], 2), Combine::Mean).is_empty());
}

/// Asserts how many spans a run is kept in: a run of 25 hours holds [`MAX_TAIL_SPANS`] spans, the
/// last the one that ends at 24 hours, where it is taken to have ended; [`tail_spans_of`], which
/// the earlier record and a memory curve read, folds them to 56, the last the most of the rest.
#[test]
fn a_run_is_kept_in_at_most_2696_spans_and_folded_to_56_for_the_earlier_record() {
    let long = series(&[(1_888, 100), (100, 900), (86_400, 50)]);
    let full = tail_spans_with(pts(&long, 1), Combine::Max);
    assert_eq!(full.len(), MAX_TAIL_SPANS);
    assert_eq!(full[54], 100);
    assert_eq!(full[55], 900);
    assert_eq!(full[56], 900);
    assert_eq!(full[58], 900, "the span the 900 MiB ends in");
    assert_eq!(full[59], 50);
    assert_eq!(full[MAX_TAIL_SPANS - 1], 50);
    let folded = tail_spans_of(pts(&long, 1));
    assert_eq!(folded.len(), TAIL_SPANS);
    assert_eq!(folded[..55], full[..55]);
    assert_eq!(folded[55], 900);
    let few = tail_spans_of(pts(&series(&[(200, 5)]), 1));
    assert_eq!(few, vec![5, 5, 5]);
}

/// Asserts the spans of a class keep the combine they were made with: `TailSpans::default()` keeps
/// the most, as memory does; one made for the mean keeps the means; both keep up to the
/// [`MAX_TAIL_SPANS`] spans of a run in RAM, and a run's spans leave with the oldest run at 64.
#[test]
fn spans_are_kept_by_their_combine_up_to_2696_spans_a_run() {
    let run = series(&[(128, 0), (16, 10), (16, 30), (86_400, 20)]);
    let mut most = TailSpans::default();
    let mut mean = TailSpans::new(Combine::Mean);
    assert_eq!(
        (most.combine(), mean.combine()),
        (Combine::Max, Combine::Mean)
    );
    most.learn(pts(&run, 1), E);
    mean.learn(pts(&run, 1), E);
    assert_eq!(most.of(0, E).map(<[u32]>::len), Some(MAX_TAIL_SPANS));
    assert_eq!(most.of(0, E).unwrap()[..2], [30, 20]);
    assert_eq!(mean.of(0, E).unwrap()[..2], [20_000, 20_000]);
    for n in 0..70 {
        mean.learn(pts(&run, 1), E + 1 + n);
    }
    assert_eq!(mean.len(), 64);
    assert!(mean.heap_bytes() >= 64 * MAX_TAIL_SPANS * size_of::<u32>());
}

/// Builds a record of the earlier form by hand: `runs` runs ending at 0, each of `spans` spans of
/// one byte each, the value 1.
fn earlier_record(runs: usize, spans: usize) -> Vec<u8> {
    let run = [vec![0], vec![u8::try_from(spans).unwrap()], vec![1; spans]].concat();
    [vec![1, u8::try_from(runs).unwrap()], run.repeat(runs)].concat()
}

/// Asserts the earlier record keeps its shape on new data: the spans of a run of 3000 s (100 MiB
/// to 1888 s, 700 MiB after) are written as 56 spans, the first 55 as they are (100) and the 56th
/// the most of the rest (700), byte for byte what a build of that record reads and writes; read
/// back, they are those 56 spans, and they re-encode to the same bytes.
#[test]
fn the_earlier_record_is_written_in_its_own_shape_from_the_full_spans() {
    let run = series(&[(1_888, 100), (1_112, 700)]);
    let mut spans = TailSpans::default();
    spans.learn(pts(&run, 1), 0);
    assert_eq!(spans.of(0, 0).map(<[u32]>::len), Some(90));
    let bytes = StoredTailSpans { spans }.encode();
    let expected = [vec![1, 1, 0, 56], vec![100; 55], vec![0xbc, 0x05]].concat();
    assert_eq!(bytes, expected);
    let read = StoredTailSpans::decode(&bytes).unwrap();
    assert_eq!(read.spans.of(0, 0).unwrap().len(), 56);
    assert_eq!(read.spans.of(0, 0).unwrap()[55], 700);
    assert_eq!(read.encode(), bytes);
}

/// Asserts the earlier record is read by the full one's rules: a class's run of 3000 s whose
/// spans came from the earlier record (56 of them) is read with its 56th span's value (the most of
/// what followed, 700 MiB) for each later span it reached, where the full spans hold 700 MiB to
/// 2016 s and 100 MiB after; the rows agree up to the 56th span and differ after it.
#[test]
fn a_class_read_from_the_earlier_record_holds_its_last_span_for_the_later_ones() {
    let run = series(&[(1_888, 100), (128, 700), (984, 100)]);
    let mut profile = Profile::new(MEMORY_UNIT);
    let mut full = TailSpans::default();
    profile.check_and_learn(pts(&run, 1), E, true);
    full.learn(pts(&run, 1), E);
    let earlier = StoredTailSpans {
        spans: full.clone(),
    };
    let earlier = StoredTailSpans::decode(&earlier.encode()).unwrap().spans;
    let (exact, folded) = (
        ClassCurve::of((&profile, &full), E)
            .unwrap()
            .ahead(0)
            .unwrap(),
        ClassCurve::of((&profile, &earlier), E)
            .unwrap()
            .ahead(0)
            .unwrap(),
    );
    assert_eq!(exact.len(), 64 + 90);
    assert_eq!(folded.len(), exact.len());
    assert_eq!(exact[64..64 + 55], folded[64..64 + 55]);
    assert_eq!(folded[64 + 55], 700 * MIB);
    assert_eq!(exact[64 + 55], 700 * MIB);
    assert_eq!(exact[64 + 58], 700 * MIB, "to 2016 s");
    assert_eq!(exact[64 + 59], 100 * MIB);
    assert_eq!(exact[64 + 89], 100 * MIB);
    assert_eq!(folded[64 + 59], 700 * MIB, "held at the 56th span's value");
    assert_eq!(folded[64 + 89], 700 * MIB);
}

/// Asserts the full record round-trips and decodes only whole: both resources' runs come back
/// equal and encode to the same bytes; a record cut short or followed by a byte, of another
/// version, of 65 runs, with a run of 2697 spans or a span past `u32` decodes to `None`; 64 runs
/// of 2696 spans decode; and an empty record is a version byte and two zeros.
#[test]
fn the_full_record_round_trips_and_decodes_only_whole() {
    let run = series(&[(1_888, 100), (100, 900), (700, 50)]);
    let mut stored = StoredRunSpans::default();
    stored.memory.learn(pts(&run, 1), E);
    stored.cpu.learn(pts(&run, 1), E);
    stored.cpu.learn(pts(&[3; 150], 1), E + 1);
    let bytes = stored.encode();
    assert_eq!(StoredRunSpans::decode(&bytes), Some(stored.clone()));
    assert_eq!(StoredRunSpans::decode(&bytes).unwrap().encode(), bytes);
    assert_eq!(StoredRunSpans::decode(&[]), None);
    for len in 1..bytes.len() {
        assert_eq!(StoredRunSpans::decode(&bytes[..len]), None, "cut at {len}");
    }
    assert_eq!(
        StoredRunSpans::decode(&[bytes.clone(), vec![0]].concat()),
        None
    );
    let mut later = bytes.clone();
    later[0] = 2;
    assert_eq!(StoredRunSpans::decode(&later), None, "another version");
    assert_eq!(StoredRunSpans::default().encode(), vec![1, 0, 0]);
    let record = |runs: usize, spans: usize| {
        let len = |n: usize| {
            let mut out = Vec::new();
            let mut n = n;
            while n >= 0x80 {
                out.push((n & 0x7f) as u8 | 0x80);
                n >>= 7;
            }
            out.push(n as u8);
            out
        };
        let run = [vec![0], len(spans), vec![1; spans]].concat();
        [vec![1], len(runs), run.repeat(runs), vec![0]].concat()
    };
    assert!(StoredRunSpans::decode(&record(64, MAX_TAIL_SPANS)).is_some());
    assert_eq!(StoredRunSpans::decode(&record(65, 1)), None, "65 runs");
    assert_eq!(
        StoredRunSpans::decode(&record(1, MAX_TAIL_SPANS + 1)),
        None,
        "2697 spans"
    );
    let past_u32 = [
        vec![1, 1, 0, 1],
        vec![0x80, 0x80, 0x80, 0x80, 0x10],
        vec![0],
    ]
    .concat();
    assert_eq!(StoredRunSpans::decode(&past_u32), None, "a span past u32");
}

/// Asserts the earlier record's decoder still refuses what it always did, on the same bytes the
/// full record accepts: a run of 57 spans, which the full record holds, is refused by it.
#[test]
fn the_earlier_record_refuses_a_list_of_more_than_56_spans() {
    assert!(StoredTailSpans::decode(&earlier_record(64, 56)).is_some());
    assert_eq!(StoredTailSpans::decode(&earlier_record(1, 57)), None);
    assert_eq!(StoredTailSpans::decode(&earlier_record(65, 1)), None);
}
