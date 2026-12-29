//! The stored rows, byte for byte: each row format has a fixture file under `tests/fixtures/`,
//! the bytes of one value, and the Mojo package `src/js_usage` reads the same files in its own
//! tests (`tests/test_fixtures.mojo`). A stored row's bytes never change under a release, so a
//! change to an encoder that moves a byte fails here before it reaches a stored row.

use std::collections::BTreeMap;
use std::num::NonZeroUsize;
use std::sync::Arc;

use js_state::fake::{Fake, Flaw};
use js_state::{Cond, ManualClock, Store, Txn};
use js_types::{
    CpuBasis, CpuPrediction, CpuSeries, CurveMode, HostId, MemoryBasis, MemoryPrediction,
    MemorySeries, Prediction,
};
use js_usage::minute::{decode_hour, encode_hour};
use js_usage::{
    AllocationId, Booked, DrainOutcome, EndedHistory, EndedReason, EndedRow, JobOutcome,
    NodeMinute, OutcomeReason, OutcomeState, ProfileCurves, ProfileKey, ProfileStore, Ring,
    RunMinute, RunSeries, StoreTailSink, TailDelta, TailFlush, TailSink, TailTotals, Used,
    ended_key, ended_writes, fit,
};

const HOUR: &[u8] = include_bytes!("fixtures/hour.bin");
const PROFILE: &[u8] = include_bytes!("fixtures/profile.bin");
const TAIL_EDGES: &[u8] = include_bytes!("fixtures/tail_edges.bin");
const TAIL_COUNT: &[u8] = include_bytes!("fixtures/tail_count.bin");
const TAIL_SUM: &[u8] = include_bytes!("fixtures/tail_sum.bin");
const ENDED_FULL: &[u8] = include_bytes!("fixtures/ended_full.bin");
const ENDED_BEFORE: &[u8] = include_bytes!("fixtures/ended_before.bin");

/// The edges the edges row file holds.
const TAIL_EDGE_VALUES: [i64; 7] = [-300_000, -60_000, -10_000, 0, 10_000, 60_000, 300_000];

/// The hour the hour row's minutes are within.
const HOUR_OF_ROW: u64 = 411_000;

fn hour_rows() -> Vec<NodeMinute> {
    vec![
        NodeMinute {
            minute: HOUR_OF_ROW * 60,
            cpu_millis: 1500,
            ws_max_bytes: 0x0102_0304_0506_0708,
            leases: 3,
        },
        NodeMinute {
            minute: HOUR_OF_ROW * 60 + 5,
            cpu_millis: 0,
            ws_max_bytes: 0,
            leases: 0,
        },
        NodeMinute {
            minute: HOUR_OF_ROW * 60 + 59,
            cpu_millis: u32::MAX,
            ws_max_bytes: u64::MAX,
            leases: u32::MAX,
        },
    ]
}

fn run(minutes: &[(u32, u32, u64)], flags: u8) -> RunSeries {
    RunSeries {
        minutes: minutes
            .iter()
            .map(|&(minute, cores_milli, ws_bytes)| RunMinute {
                minute,
                cores_milli,
                ws_bytes,
            })
            .collect(),
        flags,
    }
}

/// The ring of the profile row: a run of two minutes, a run of five that lacks its minute 2
/// and was under node pressure and censored, and a run of one minute at the largest values.
fn profile_ring() -> Ring {
    let mut ring = Ring::new();
    ring.push(&run(&[(0, 100, 1 << 40), (1, 250, 7)], 0));
    ring.push(&run(&[(0, 1, 1), (1, 2, 2), (3, 4, 4), (4, 5, 5)], 0b11));
    ring.push(&run(&[(0, u32::MAX, u64::MAX)], 0));
    ring
}

/// The state-store key of the one profile row.
const KEY: &str = "usage/key/fixture";

/// The key's row in a fresh store, put there as the bytes of `PROFILE`.
fn store_with_row() -> Arc<Fake> {
    let store = Arc::new(Fake::with_flaw(
        Arc::new(ManualClock::default()),
        Flaw::None,
    ));
    store
        .txn(Txn::new().put(KEY, PROFILE, Cond::Any))
        .expect("the store is reachable")
        .expect("an unconditional put commits");
    store
}

/// Asserts the hour row file reads as `hour_rows` and that those rows encode to its bytes.
#[test]
fn the_hour_row_is_the_bytes_of_the_file() {
    assert_eq!(decode_hour(HOUR_OF_ROW, HOUR).unwrap(), hour_rows());
    let map: BTreeMap<u64, NodeMinute> = hour_rows().into_iter().map(|r| (r.minute, r)).collect();
    assert_eq!(encode_hour(&map), HOUR);
}

/// Asserts the profile row file reads as the ring `profile_ring` makes, with its day, its
/// length and its fit, and that writing the row again changes only the day: a touch to day
/// 130 stores the file's bytes with the day's varint `0x81 0x01` replaced by `0x82 0x01`.
#[test]
fn the_profile_row_is_the_bytes_of_the_file() {
    let store = store_with_row();
    let curves = Arc::new(ProfileCurves::new(Box::new(|_| None)));
    let mut profiles = ProfileStore::open(store.clone(), curves, 1 << 20, 129).unwrap();
    let key = ProfileKey::parse("fixture").unwrap();
    let held = profiles.profile(&key).unwrap().unwrap();
    assert_eq!(held.runs, 3);
    assert_eq!(held.last_used_day, 129);
    assert_eq!(held.bytes as usize, PROFILE.len());
    assert_eq!(held.fit, fit(&profile_ring()));
    assert!(held.fit.is_some());

    profiles.touch(&key, 130);
    assert_eq!(profiles.persist_touches().unwrap(), 1);
    let stored = store.get(KEY).unwrap().unwrap().value;
    assert_eq!(&stored[..1], &PROFILE[..1], "the version");
    assert_eq!(&stored[1..3], &[0x82, 0x01], "the day 130");
    assert_eq!(&PROFILE[1..3], &[0x81, 0x01], "the day 129");
    assert_eq!(&stored[3..], &PROFILE[3..], "the runs");
}

/// Asserts the tail rows files are what a flush stores and what a load reads: a delta of five starts
/// and a sum of -40 000 ms stores the count file under `started_on_marked`, the sum file under
/// `error_sum_ms` and the edges file under `error_edges_ms`, and a store holding those files loads as the
/// same totals.
#[test]
fn the_tail_rows_are_the_bytes_of_the_files() {
    let delta = TailDelta {
        started_on_marked: 5,
        error_sum_ms: -40_000,
        ..TailDelta::default()
    };
    let store = Arc::new(Fake::with_flaw(
        Arc::new(ManualClock::default()),
        Flaw::None,
    ));
    let sink = StoreTailSink::new(store.clone(), TAIL_EDGE_VALUES);
    sink.add(&delta);
    assert_eq!(sink.flush(), Ok(TailFlush::Written));
    let stored = |name: &str| {
        store
            .get(&format!("usage/tail/{name}"))
            .unwrap()
            .unwrap()
            .value
    };
    assert_eq!(stored("started_on_marked"), TAIL_COUNT);
    assert_eq!(stored("error_sum_ms"), TAIL_SUM);
    assert_eq!(stored("error_edges_ms"), TAIL_EDGES);

    let fresh = Arc::new(Fake::with_flaw(
        Arc::new(ManualClock::default()),
        Flaw::None,
    ));
    for (name, bytes) in [
        ("started_on_marked", TAIL_COUNT),
        ("error_sum_ms", TAIL_SUM),
        ("error_edges_ms", TAIL_EDGES),
    ] {
        let put = Txn::new().put(format!("usage/tail/{name}"), bytes, Cond::Any);
        fresh.txn(put).unwrap().unwrap();
    }
    let loaded = StoreTailSink::new(fresh, TAIL_EDGE_VALUES).load().unwrap();
    let mut expected = TailTotals::default();
    expected.add(&delta);
    assert_eq!(loaded, expected);
}

/// The ended-allocation row of `ended_full.bin`: every field present, so every slot after `used`
/// (the CPU series, the class, the attempt, the memory series, the start, the prediction and the
/// outcome) is written.
fn ended_full() -> EndedRow {
    EndedRow {
        id: AllocationId::parse("7-123").unwrap(),
        profile: Some(ProfileKey::parse("build.fast").unwrap()),
        host: Some(HostId::new("h1").unwrap()),
        booked: Some(Booked {
            whole_host: true,
            cpu_milli: 4000,
            memory_bytes: 8 << 30,
        }),
        queued_ms: Some(40_000),
        run_ms: Some(150_000),
        ended_reason: EndedReason::StoppedAtWallLimit,
        drain_outcome: DrainOutcome::MarkDropped,
        give_up_outcome: Some(1),
        estimated_end: Some(1_800_000_120_000),
        actual_end: 1_800_000_150_000,
        error_ms: Some(30_000),
        used: Some(Used {
            cpu_milli: 1500,
            memory_bytes: 1 << 30,
            cpu_mean_milli: 1100,
        }),
        cpu_series: CpuSeries::new(2, vec![0, 16, 300, 65535], 12_345_678, true),
        class: Some("cell//pkg:name build".to_owned()),
        attempt: Some(2),
        memory_series: MemorySeries::new(2, vec![0, 128, 70_000, u32::MAX], 12_345_678, true),
        started_ms: Some(1_800_000_000_123),
        prediction: Some(Prediction {
            at_ms: 1_800_000_000_000,
            mode: CurveMode::On,
            cpu: CpuPrediction {
                flat_millis: 2_000,
                basis: CpuBasis::Named,
                booked_by_curve: true,
                kind_curve: None,
            },
            memory: MemoryPrediction {
                flat_mib: 512,
                basis: MemoryBasis::Named,
            },
            host_cpu: None,
            host_memory: None,
        }),
        end: Some(JobOutcome {
            state: OutcomeState::Failed,
            reason: Some(OutcomeReason::Memory),
        }),
    }
}

/// The row of `ended_before.bin`: the fields of `ended_full` up to `used`, as a build from before
/// the later slots wrote them, which ends there.
fn ended_before() -> EndedRow {
    EndedRow {
        cpu_series: None,
        class: None,
        attempt: None,
        memory_series: None,
        started_ms: None,
        prediction: None,
        end: None,
        ..ended_full()
    }
}

/// Asserts each ended-allocation row file is the stored form of its row and reads back as it: the
/// row with every slot encodes to `ended_full.bin`, the row from before the later slots encodes
/// to `ended_before.bin` (which ends after `used`), and a store holding either file reads it as
/// its row with nothing skipped.
#[test]
fn the_ended_rows_are_the_bytes_of_the_files() {
    for (bytes, row) in [(ENDED_FULL, ended_full()), (ENDED_BEFORE, ended_before())] {
        let [_, (key, stored)] = ended_writes(&row);
        assert_eq!(key, ended_key(row.actual_end, &row.id));
        assert_eq!(stored, bytes);

        let store = Arc::new(Fake::with_flaw(
            Arc::new(ManualClock::default()),
            Flaw::None,
        ));
        store
            .txn(Txn::new().put(key, bytes, Cond::Any))
            .unwrap()
            .unwrap();
        let limit = NonZeroUsize::new(10).unwrap();
        let read = EndedHistory::new(&*store)
            .range(0, u64::MAX, limit)
            .unwrap();
        assert_eq!(read.skipped, 0);
        assert_eq!(read.rows, vec![row]);
    }
}
