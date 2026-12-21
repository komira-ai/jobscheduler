//! The stored form of a class's kept runs' series ([`StoredRunCurves`]): a record of its own, version
//! 1, written beside the class's other records.

use super::*;

/// The unsigned LEB128 varint of `value`, as the stored forms write it.
fn varint(value: u64) -> Vec<u8> {
    let mut out = Vec::new();
    let mut value = value;
    while value >= 0x80 {
        out.push((value & 0x7f) as u8 | 0x80);
        value >>= 7;
    }
    out.push(value as u8);
    out
}

/// One stored run: its end time, granularity, length in milliseconds and points.
fn run(ended_ms: u64, granularity: u64, run_ms: u64, points: &[u64]) -> Vec<u8> {
    let held: Vec<u8> = points.iter().flat_map(|point| varint(*point)).collect();
    [
        varint(ended_ms),
        varint(granularity),
        varint(run_ms),
        varint(points.len() as u64),
        held,
    ]
    .concat()
}

/// One stored resource: its period and its runs.
fn resource(period: u64, runs: &[Vec<u8>]) -> Vec<u8> {
    [varint(period), varint(runs.len() as u64), runs.concat()].concat()
}

/// A record of version 1 of a CPU resource and a memory resource.
fn record(cpu: &[u8], memory: &[u8]) -> Vec<u8> {
    [vec![1], cpu.to_vec(), memory.to_vec()].concat()
}

/// A record whose CPU resource holds `runs` at the period `period` and whose memory is empty.
fn with_cpu(period: u64, runs: &[Vec<u8>]) -> Vec<u8> {
    record(&resource(period, runs), &resource(1, &[]))
}

/// Series of runs of both resources: one of 20 points at 1 s, one of 75 at 16 s ended at the
/// largest time, one of 128 points, one with a partial last point, in each resource.
fn lived() -> StoredRunCurves {
    let mut cpu = RunCurves::default();
    let mut memory = RunCurves::default();
    let long: Vec<u32> = (0..75).map(|n| n * 7 % 300).collect();
    let wide: Vec<u32> = (0..128).map(|n| 4_000_000 + n).collect();
    let runs = [
        (vec![9u32; 20], 1, 20_000_000u64, 5u64),
        (long, 16, 1_190_500_000, u64::MAX),
        (wide, 1, 128_000_000, 1 << 40),
        (vec![3, 1, 4], 2, 5_000_000, 9),
    ];
    for (points, granularity, run_usec, ended_ms) in &runs {
        let series = RunSeries {
            granularity_secs: *granularity,
            points,
            run_usec: *run_usec,
        };
        assert!(cpu.learn(series, *ended_ms));
        assert!(memory.learn(series, ended_ms / 2));
    }
    StoredRunCurves { cpu, memory }
}

/// Asserts a class's series round-trip: the bytes decode to the same series, the same value always
/// encodes to the same bytes, an empty record is five bytes (version 1, period 1 and no run, twice),
/// and a decoded class reads the curve it was written from. Catches a stored record that loses a
/// run, a point, a length or an end time, so that a restarted server would read a class's curve
/// differently from the server that learned it.
#[test]
fn stored_run_curves_round_trip() {
    let stored = lived();
    assert_eq!(stored.cpu.len(), 4);
    assert_eq!(stored.cpu.period_secs(), 16);
    let bytes = stored.encode();
    assert_eq!(bytes[0], 1, "version 1");
    assert_eq!(bytes, stored.encode());
    let decoded = StoredRunCurves::decode(&bytes).expect("a record decodes");
    assert_eq!(decoded, stored);
    let empty = StoredRunCurves::default();
    assert_eq!(empty.encode(), vec![1, 1, 0, 1, 0]);
    assert_eq!(StoredRunCurves::decode(&empty.encode()), Some(empty));

    let mut profile = Profile::new(CPU_UNIT);
    let ended = [5u64, u64::MAX, 1 << 40, 9];
    for (at, ended_ms) in ended.iter().enumerate() {
        let points: &[&[u32]] = &[&[9; 20], &[0; 75], &[0; 128], &[3, 1, 4]];
        let series = RunSeries {
            granularity_secs: [1, 16, 1, 2][at],
            points: points[at],
            run_usec: [20_000_000, 1_190_500_000, 128_000_000, 5_000_000][at],
        };
        assert!(profile.check_and_learn(series, *ended_ms, true).learned);
    }
    let read = |curves: &RunCurves| {
        let class = ClassCurve::of(&profile, curves, &TailSpans::default(), 1 << 41);
        class.map(|class| class.at(0))
    };
    assert_eq!(read(&decoded.cpu), read(&stored.cpu));
    assert!(read(&decoded.cpu).is_some());
}

/// Asserts a record decodes only when it is exactly the bytes its value encodes to: nothing, a
/// record cut short anywhere or followed by a byte, another version, and a varint not in its
/// shortest form all decode to `None`. Catches a decoder that loads part of a row, or a row a later
/// build wrote, as if it were whole.
#[test]
fn stored_run_curves_that_are_not_exactly_one_record_do_not_decode() {
    let bytes = lived().encode();
    assert_eq!(StoredRunCurves::decode(&[]), None);
    for len in 0..bytes.len() {
        assert_eq!(StoredRunCurves::decode(&bytes[..len]), None, "cut at {len}");
    }
    assert_eq!(
        StoredRunCurves::decode(&[bytes.clone(), vec![0]].concat()),
        None
    );
    let mut later = bytes.clone();
    later[0] = 2;
    assert_eq!(StoredRunCurves::decode(&later), None, "another version");
    let whole = with_cpu(1, &[run(9, 1, 2_000, &[3, 4])]);
    assert!(StoredRunCurves::decode(&whole).is_some());
    let long_period = record(
        &[vec![0x81, 0], vec![0], vec![]].concat(),
        &resource(1, &[]),
    );
    assert_eq!(
        StoredRunCurves::decode(&long_period),
        None,
        "period 1 in two bytes"
    );
}

/// Asserts a record holds only series a class keeps: a run of no point, of 129 points, of a
/// granularity that is not a power of two (3, or 0) or is past 2^15, of a length at or under its
/// before-last point's end or past its last point's, a point past `u32`, more than 64 runs and a
/// period the runs do not give all decode to `None`, where the same record with each corrected
/// decodes. Catches a decoder whose runs a class would never have kept, which could not be combined
/// to a period or would hold memory without bound.
#[test]
fn stored_run_curves_hold_only_series_a_class_keeps() {
    let ok = |runs: &[Vec<u8>]| StoredRunCurves::decode(&with_cpu(1, runs)).is_some();
    assert!(ok(&[run(9, 1, 2_000, &[3, 4])]));
    assert!(!ok(&[run(9, 1, 1_000, &[])]), "no point");
    let points_128 = vec![1; 128];
    assert!(ok(&[run(9, 1, 128_000, &points_128)]), "128 points");
    let points_129 = vec![1; 129];
    assert!(!ok(&[run(9, 1, 129_000, &points_129)]), "129 points");
    assert!(!ok(&[run(9, 3, 4_000, &[3, 4])]), "3 s points");
    assert!(!ok(&[run(9, 0, 1_000, &[3, 4])]), "0 s points");
    assert!(
        StoredRunCurves::decode(&with_cpu(1 << 15, &[run(9, 1 << 15, 32_768_000, &[3])])).is_some(),
        "2^15 s points"
    );
    assert!(
        StoredRunCurves::decode(&with_cpu(1 << 16, &[run(9, 1 << 16, 65_536_000, &[3])])).is_none(),
        "2^16 s points"
    );
    assert!(
        !ok(&[run(9, 1, 1_000, &[3, 4])]),
        "a length at the end of the point before its last"
    );
    assert!(ok(&[run(9, 1, 1_001, &[3, 4])]));
    assert!(
        !ok(&[run(9, 1, 2_001, &[3, 4])]),
        "a length past its last point"
    );
    assert!(!ok(&[run(9, 1, 2_000, &[3, 1 << 32])]), "a point past u32");
    let sixty_four = vec![run(9, 1, 2_000, &[3, 4]); 64];
    assert!(ok(&sixty_four));
    let sixty_five = vec![run(9, 1, 2_000, &[3, 4]); 65];
    assert!(!ok(&sixty_five));
    let two_s = run(9, 1, 2_000, &[3, 4]);
    assert!(StoredRunCurves::decode(&with_cpu(2, std::slice::from_ref(&two_s))).is_none());
    assert!(
        StoredRunCurves::decode(&record(
            &resource(1, &[]),
            &resource(2, std::slice::from_ref(&two_s))
        ))
        .is_none(),
        "memory's period too"
    );
    assert!(
        StoredRunCurves::decode(&record(&resource(1, &[]), &resource(1, &[two_s]))).is_some(),
        "memory's runs"
    );
}
