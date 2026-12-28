//! The stored records, byte for byte: each format has a fixture file under `tests/fixtures/`, the
//! bytes of one value that has lived (runs observed, profiles learned), and the Mojo package
//! `src/js_sizing` reads the same files in its own tests. A record's bytes never change under a
//! release, so a change to an encoder that moves a byte fails here before it reaches a stored row.

use super::*;
use crate::codec::checksum;

const SUMMARY_V3: &[u8] = include_bytes!("../../tests/fixtures/summary_v3.bin");
const SUMMARY_V2: &[u8] = include_bytes!("../../tests/fixtures/summary_v2.bin");
const SUMMARY_V1: &[u8] = include_bytes!("../../tests/fixtures/summary_v1.bin");
const KEY_CFG: &[u8] = include_bytes!("../../tests/fixtures/key_cfg.bin");
const KEY_NO_CFG: &[u8] = include_bytes!("../../tests/fixtures/key_no_cfg.bin");
const CLASS: &[u8] = include_bytes!("../../tests/fixtures/class.bin");
const MEMORY_CHECKS: &[u8] = include_bytes!("../../tests/fixtures/memory_checks.bin");
const TAIL_SPANS: &[u8] = include_bytes!("../../tests/fixtures/tail_spans.bin");
const RUN_CURVES: &[u8] = include_bytes!("../../tests/fixtures/run_curves.bin");

/// Asserts `actual` is `file`; a mismatch prints the encoding as hex, 64 bytes a line, so that a
/// fixture can be rewritten from it when a format is meant to change.
fn same_bytes(name: &str, actual: &[u8], file: &[u8]) {
    if actual != file {
        let lines: Vec<String> = actual
            .chunks(64)
            .map(|line| line.iter().map(|byte| format!("{byte:02x}")).collect())
            .collect();
        panic!(
            "{name}: the encoding is {} bytes, the file {}:\nHEX-BEGIN\n{}\nHEX-END",
            actual.len(),
            file.len(),
            lines.join("\n")
        );
    }
}

/// A key's name for a summary: instance `main`, 64-bit Linux, cgroup basis, shape 7, cfg 5.
fn lived_key() -> Key {
    linux(5)
}

/// A summary that lived 300 runs over 15 days: successes of 2 to 90 s with peaks that wrap every
/// ring, CPU means and peaks (some held, some pressured), one run that reached its booking, one
/// that swapped, and two own-limit kills 130 runs apart (the second at the floor the first set)
/// that raise the floor and set raise-only days.
fn lived_summary() -> Summary {
    let key = lived_key();
    let bounds = Bounds::default();
    let mut summaries = Summaries::default();
    for n in 0..300u64 {
        let secs = if n % 4 == 0 { 70 + n % 40 } else { 2 + n % 9 };
        let mean = 250 + n * 53 % 1700;
        let run = if n == 120 {
            kill(4 * GIB, 6 * GIB + GIB / 2 + n * MIB, Some(16 * GIB))
        } else if n == 250 {
            kill(16 * GIB, 17 * GIB + n * MIB, Some(32 * GIB))
        } else {
            Run {
                outcome: Outcome::Success,
                wall_us: secs * 1_000_000,
                peak_memory_bytes: Some((200 + n * 37 % 1500) * MIB),
                booked_memory_bytes: 4 * GIB,
                raised_memory_bytes: None,
                limit_hits: u64::from(n % 41 == 0),
                swap_peak_bytes: if n % 50 == 0 { 100 * MIB } else { 0 },
                cpu_usage_us: secs * mean * 1000,
                cpu_peak_millis: (n % 7 != 0)
                    .then(|| u32::try_from(mean + n * 29 % 900).expect("a peak fits u32")),
                node_cpu_pressure_permille: Some(if n % 11 == 0 { 900 } else { 50 }),
                cpu_held: n % 13 == 0,
            }
        };
        let day = Day(100 + u32::try_from(n / 20).expect("a day fits u32"));
        summaries.observe(&key, &run, day, &bounds);
    }
    summaries.get(&key).expect("the key has a summary").clone()
}

/// `v3` (a version 3 record) cut down to the older version `version`: its first `body` bytes
/// after the version byte, then the checksum of the shorter record.
fn older(v3: &[u8], version: u8, body: usize) -> Vec<u8> {
    let mut out = vec![version];
    out.extend_from_slice(&v3[1..body]);
    out.extend_from_slice(&checksum(&out).to_le_bytes());
    out
}

/// The record `v3` has when its CPU peaks (from `peaks`, the 128 bytes before the checksum) and
/// minute ring (`minutes`, the 32 bytes before them) are zeroed, which is what a decoded older
/// record encodes back to.
fn zeroed(v3: &[u8], from: usize) -> Vec<u8> {
    let mut out = v3[..from].to_vec();
    out.resize(v3.len() - 8, 0);
    let sum = checksum(&out);
    out.extend_from_slice(&sum.to_le_bytes());
    out
}

/// Asserts the summary of 300 lived runs encodes to the bytes of `summary_v3.bin`, 846 of them
/// with their checksum, that the file decodes to the same summary and encodes back to the file,
/// and that the summary holds most of its fields (a ring wrapped, a floor, raise-only days, CPU
/// peaks and minutes). Catches an encoder that moves, widens or drops a field of the stored
/// summary, which a stored row of a previous release would then read as another key's.
#[test]
fn a_lived_summary_encodes_to_the_bytes_of_its_version_3_record() {
    let summary = lived_summary();
    assert_eq!(summary.n_total, 300);
    assert!(summary.cpu_n > 50, "cpu_n {}", summary.cpu_n);
    assert!(summary.oom_floor > 0);
    assert!(summary.floor_anchor > 0);
    assert!(summary.last_kill_n.is_some());
    assert!(summary.raise_only_until.0 > 0);
    assert!(summary.ring.iter().all(|sample| *sample > 0));
    assert!(summary.cpu_ring.iter().all(|cpu| *cpu > 0));
    assert!(summary.cpu_peak_ring.iter().any(|peak| *peak > 0));
    assert!(summary.minute_ring.iter().any(|minute| *minute > 0));
    assert!(summary.chunk_held.iter().any(|held| *held > 0));
    let bytes = summary.encode();
    assert_eq!(bytes.len(), 846);
    same_bytes("summary_v3", &bytes, SUMMARY_V3);
    let decoded = Summary::decode(SUMMARY_V3).expect("the file decodes");
    assert_eq!(decoded, summary);
    same_bytes("summary_v3 again", &decoded.encode(), SUMMARY_V3);
}

/// Asserts the version 2 record of the same summary (718 bytes: no CPU peaks, its own checksum)
/// is the bytes of `summary_v2.bin`, that it decodes to the summary with every CPU peak zero,
/// and that this encodes to the version 3 record with those 128 bytes zero. Catches a decoder
/// that refuses a record of the release before peaks, or reads its minutes in the wrong place.
#[test]
fn a_version_2_summary_record_decodes_with_no_cpu_peak() {
    let v3 = lived_summary().encode();
    same_bytes("summary_v2", &older(&v3, 2, 710), SUMMARY_V2);
    assert_eq!(SUMMARY_V2.len(), 718);
    let decoded = Summary::decode(SUMMARY_V2).expect("a version 2 record decodes");
    let mut expected = lived_summary();
    expected.cpu_peak_ring = [0; 32];
    assert_eq!(decoded, expected);
    assert!(decoded.minute_ring.iter().any(|minute| *minute > 0));
    same_bytes("summary_v2 as 3", &decoded.encode(), &zeroed(&v3, 710));
}

/// Asserts the version 1 record of the same summary (686 bytes: no minutes, no CPU peaks) is the
/// bytes of `summary_v1.bin`, that it decodes to the summary with no run over a minute and no CPU
/// peak, and that this encodes to the version 3 record with those 160 bytes zero. Catches a
/// decoder that refuses the oldest record or reads a later field where a version 1 record has the
/// checksum.
#[test]
fn a_version_1_summary_record_decodes_with_no_run_over_a_minute() {
    let v3 = lived_summary().encode();
    same_bytes("summary_v1", &older(&v3, 1, 678), SUMMARY_V1);
    assert_eq!(SUMMARY_V1.len(), 686);
    let decoded = Summary::decode(SUMMARY_V1).expect("a version 1 record decodes");
    let mut expected = lived_summary();
    expected.cpu_peak_ring = [0; 32];
    expected.minute_ring = [0; 32];
    assert_eq!(decoded, expected);
    same_bytes("summary_v1 as 3", &decoded.encode(), &zeroed(&v3, 678));
}

/// The key of the fixture with a configuration: a non-ASCII instance, the Mac footprint (the flag
/// set), a shape and a configuration hash that each need several bytes of a varint.
fn key_with_cfg() -> Key {
    Key::new(
        Instance::new("kbf-é"),
        PlatformClass::new("macos-arm64"),
        Basis::MacFootprint,
        Shape(300),
        Some(Cfg(0x1234_5678_9abc)),
    )
}

/// The key of the fixture with no configuration: the cgroup basis (the flag unset) and a shape
/// past a varint's first byte.
fn key_without_cfg() -> Key {
    Key::new(
        Instance::new("main"),
        PlatformClass::new("linux-x86_64"),
        Basis::Cgroup,
        Shape(u64::MAX),
        None,
    )
}

/// Asserts a key with a configuration and one without encode to the bytes of `key_cfg.bin` and
/// `key_no_cfg.bin`, and that each file decodes to its key and encodes back to the file. Catches a
/// key record that changes its flag, text or varint form, so that a stored row name of a previous
/// release would read back as another key.
#[test]
fn stored_keys_encode_to_the_bytes_of_their_fixtures() {
    same_bytes("key_cfg", &key_with_cfg().encode(), KEY_CFG);
    same_bytes("key_no_cfg", &key_without_cfg().encode(), KEY_NO_CFG);
    let with = Key::decode(KEY_CFG).expect("the key with a cfg decodes");
    assert_eq!(with, key_with_cfg());
    same_bytes("key_cfg again", &with.encode(), KEY_CFG);
    let without = Key::decode(KEY_NO_CFG).expect("the key with no cfg decodes");
    assert_eq!(without, key_without_cfg());
    same_bytes("key_no_cfg again", &without.encode(), KEY_NO_CFG);
}

/// A profile in `unit` that learned `runs` runs, each `secs` seconds long (some past the 128 s of
/// the start slots), so it holds kept runs, a tail and scores.
fn learned(unit: Unit, runs: u32, secs: u32) -> Profile {
    let mut profile = Profile::new(unit);
    for run in 0..runs {
        let points: Vec<u32> = (0..secs + run).map(|s| 3 + (s + run) % 17).collect();
        let series = RunSeries {
            granularity_secs: 1,
            points: &points,
            run_usec: u64::from(secs + run) * 1_000_000,
        };
        let _ = profile.check_and_learn(series, 1_000_000 + u64::from(run) * 60_000, run % 5 != 0);
    }
    profile
}

/// A class that learned enough runs to hold every field: kept runs with a tail, scores, both
/// windows with a set and an unset flag, and an end time that needs all ten bytes of a varint.
fn lived_class() -> StoredClass {
    let mut series = SeriesWindow::default();
    let mut held_out = HeldOut::default();
    for n in 0..20 {
        series.push(n % 3 != 0);
        held_out.push(n % 4 == 0);
    }
    StoredClass {
        cpu: learned(CPU_UNIT, 80, 150),
        series,
        memory: learned(MEMORY_UNIT, 12, 40),
        held_out,
        last_ended_ms: u64::MAX,
    }
}

/// Asserts a class that learned 80 CPU and 12 memory runs encodes to the bytes of `class.bin` and
/// that the file decodes to the same class and encodes back to the file. Catches a stored class
/// that moves a profile's run, score, tail or window, so that a restarted server would book a
/// class's curve differently from the one that learned it.
#[test]
fn a_lived_class_encodes_to_the_bytes_of_its_fixture() {
    let class = lived_class();
    same_bytes("class", &class.encode(), CLASS);
    let decoded = StoredClass::decode(CLASS).expect("the class decodes");
    assert_eq!(decoded, class);
    same_bytes("class again", &decoded.encode(), CLASS);
}

/// Windows that wrapped past 16 runs, with a mix of set and unset flags in each.
fn lived_memory_checks() -> StoredMemoryChecks {
    let mut checks = StoredMemoryChecks::default();
    for n in 0..20 {
        checks.series.push(n % 3 != 0);
        checks.scored.push(n % 2 == 0, n % 5 == 0);
    }
    checks
}

/// Asserts windows of 20 runs (16 kept) encode to the bytes of `memory_checks.bin` and that the
/// file decodes to the same windows and encodes back to the file. Catches a record that swaps the
/// two flags of a run or the two windows, or loses their order.
#[test]
fn lived_memory_checks_encode_to_the_bytes_of_their_fixture() {
    let checks = lived_memory_checks();
    same_bytes("memory_checks", &checks.encode(), MEMORY_CHECKS);
    let decoded = StoredMemoryChecks::decode(MEMORY_CHECKS).expect("the windows decode");
    assert_eq!(decoded, checks);
    same_bytes("memory_checks again", &decoded.encode(), MEMORY_CHECKS);
}

/// `points` as a series of `every` seconds whose run lasts exactly its points.
fn lasting(points: &[u32], every: u32) -> RunSeries<'_> {
    RunSeries {
        granularity_secs: every,
        points,
        run_usec: points.len() as u64 * u64::from(every) * 1_000_000,
    }
}

/// The spans of four memory runs ending a minute apart: a compile that peaks early, a flat one, a
/// ramp and a short one, in MiB that need one and two varint bytes.
fn lived_tail_spans() -> StoredTailSpans {
    let early: Vec<u32> = [(200, 1_024), (100, 10_240), (400, 2_048)]
        .iter()
        .flat_map(|&(secs, mib)| std::iter::repeat_n(mib, secs))
        .collect();
    let ramp: Vec<u32> = (0..600).map(|n| 100 + n * 3).collect();
    let runs: [(Vec<u32>, u32); 4] = [
        (early, 1),
        (vec![512; 140], 1),
        (ramp, 2),
        (vec![70; 129], 1),
    ];
    let mut spans = TailSpans::default();
    for (at, (points, every)) in runs.iter().enumerate() {
        let ended_ms = 10 * HALF_LIFE_MS + at as u64 * 60_000;
        spans.learn(lasting(points, *every), ended_ms);
    }
    StoredTailSpans { spans }
}

/// Asserts the spans of four runs encode to the bytes of `tail_spans.bin` and that the file
/// decodes to the same spans and encodes back to the file. Catches a record that loses a run's
/// end time or one of its spans.
#[test]
fn lived_tail_spans_encode_to_the_bytes_of_their_fixture() {
    let stored = lived_tail_spans();
    same_bytes("tail_spans", &stored.encode(), TAIL_SPANS);
    let decoded = StoredTailSpans::decode(TAIL_SPANS).expect("the spans decode");
    assert_eq!(decoded, stored);
    same_bytes("tail_spans again", &decoded.encode(), TAIL_SPANS);
}

/// Series of runs of both resources: one of 20 points at 1 s, one of 75 at 16 s ended at the
/// largest time, one of 128 points, one with a partial last point, in each resource.
fn lived_run_curves() -> StoredRunCurves {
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

/// Asserts the series of four runs in both resources encode to the bytes of `run_curves.bin` and
/// that the file decodes to the same series and encodes back to the file. Catches a record that
/// loses a run, a point, a length or an end time.
#[test]
fn lived_run_curves_encode_to_the_bytes_of_their_fixture() {
    let stored = lived_run_curves();
    same_bytes("run_curves", &stored.encode(), RUN_CURVES);
    let decoded = StoredRunCurves::decode(RUN_CURVES).expect("the series decode");
    assert_eq!(decoded, stored);
    same_bytes("run_curves again", &decoded.encode(), RUN_CURVES);
}
