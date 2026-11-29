//! The start and the prediction of an ended-allocation row: their stored form after the memory
//! series, a row from before them, and bytes that are not a prediction.

use js_types::{
    CpuBasis, CpuPrediction, CurveMode, HostProjection, MemoryBasis, MemoryPrediction,
    PREDICTION_SLOTS, Slots,
};

use super::tests::row;
use super::*;
use crate::codec::put_varint;
use crate::testkit::TestStore;

/// The prediction the rows of these tests carry: a curve for CPU, none for memory, one host.
fn prediction() -> Prediction {
    let slots = |step: u64| Slots::new((0..PREDICTION_SLOTS as u64).map(|i| i * step).collect());
    Prediction {
        at_ms: 1_800_000_000_000,
        mode: CurveMode::On,
        cpu: CpuPrediction {
            flat_millis: 2_000,
            basis: CpuBasis::Curve(slots(7).unwrap()),
            booked_by_curve: true,
            kind_curve: Some(slots(5).unwrap()),
        },
        memory: MemoryPrediction {
            flat_mib: 512,
            basis: MemoryBasis::Unscored,
        },
        host_cpu: Some(HostProjection {
            charged: slots(3).unwrap(),
            residual: 40,
            limit: 8_800,
        }),
        host_memory: None,
    }
}

/// The row of [`row`] with a start and a prediction.
fn with(started_ms: Option<u64>, prediction: Option<Prediction>) -> EndedRow {
    EndedRow {
        started_ms,
        prediction,
        ..row(9)
    }
}

/// The stored form of [`row`], which ends where a row from before the memory series ends.
fn base() -> Vec<u8> {
    encode(&row(9))
}

/// The prediction as the row stores it: a byte 1, the length as a varint, the bytes.
fn stored(prediction: &Prediction) -> Vec<u8> {
    let bytes = prediction.encode();
    let mut out = vec![1];
    put_varint(&mut out, bytes.len() as u64);
    out.extend_from_slice(&bytes);
    out
}

/// Asserts a row with a start and a prediction and nothing else stores, after `used`, a byte 0
/// for each of the CPU series, the class, the attempt and the memory series, then the start (a
/// byte 1 and a varint) and the prediction (a byte 1, its length, its bytes), and reads back
/// equal. Catches a slot left out, a start stored after the prediction and a length that is
/// not the prediction's.
#[test]
fn a_start_and_a_prediction_are_stored_after_four_absent_slots() {
    let name = "a_start_and_a_prediction_are_stored_after_four_absent_slots";
    let full = with(Some(1_800_000_000_123), Some(prediction()));
    let bytes = encode(&full);
    let base = base();
    assert_eq!(bytes[..base.len()], base[..], "{name}: prefix");
    let mut tail = vec![0, 0, 0, 0, 1];
    put_varint(&mut tail, 1_800_000_000_123);
    tail.extend_from_slice(&stored(&prediction()));
    assert_eq!(bytes[base.len()..], tail[..], "{name}: tail");
    assert_eq!(decode(&bytes), Ok(full), "{name}: back");
}

/// Asserts a start without a prediction ends after the start, and a prediction without a start
/// stores a byte 0 for the start, and each reads back equal. Catches a prediction that forces a
/// start to be written as present and a start that writes bytes for an absent prediction.
#[test]
fn a_start_and_a_prediction_each_read_back_without_the_other() {
    let name = "a_start_and_a_prediction_each_read_back_without_the_other";
    let started = with(Some(300), None);
    let bytes = encode(&started);
    assert_eq!(
        bytes[base().len()..],
        [0, 0, 0, 0, 1, 0xac, 0x02],
        "{name}: start"
    );
    assert_eq!(decode(&bytes), Ok(started), "{name}: start back");

    let predicted = with(None, Some(prediction()));
    let bytes = encode(&predicted);
    let mut tail = vec![0, 0, 0, 0, 0];
    tail.extend_from_slice(&stored(&prediction()));
    assert_eq!(bytes[base().len()..], tail[..], "{name}: prediction");
    assert_eq!(decode(&bytes), Ok(predicted), "{name}: prediction back");
}

/// Asserts the two fields round trip beside every mix of a CPU series, a class, an attempt and
/// a memory series, and that the bytes before them are those a build from before the fields
/// writes for the row without them (with a byte 0 for each absent slot up to the memory
/// series). Catches a field that drops or shifts one before it and a row an older build would
/// misread.
#[test]
fn a_start_and_a_prediction_round_trip_beside_every_earlier_field() {
    let name = "a_start_and_a_prediction_round_trip_beside_every_earlier_field";
    let cpu = CpuSeries::new(1, vec![3, 4], 2_000_000, false);
    let memory = MemorySeries::new(2, vec![5, 6], 2_000_000, false);
    for cpu_series in [None, cpu] {
        for class in [None, Some("cell//pkg:name build".to_owned())] {
            for attempt in [None, Some(2)] {
                for memory_series in [None, memory.clone()] {
                    let without = EndedRow {
                        cpu_series: cpu_series.clone(),
                        class: class.clone(),
                        attempt,
                        memory_series: memory_series.clone(),
                        ..row(9)
                    };
                    let full = EndedRow {
                        started_ms: Some(4),
                        prediction: Some(prediction()),
                        ..without.clone()
                    };
                    let bytes = encode(&full);
                    assert_eq!(decode(&bytes), Ok(full.clone()), "{name}: {full:?}");
                    let mut tail = vec![1, 4];
                    tail.extend_from_slice(&stored(&prediction()));
                    let before = bytes.len() - tail.len();
                    assert_eq!(bytes[before..], tail[..], "{name}: tail {full:?}");
                    assert_eq!(
                        decode(&bytes[..before]),
                        Ok(without.clone()),
                        "{name}: before {full:?}"
                    );
                    let mut older = encode(&without);
                    let mut absent = usize::from(memory_series.is_none());
                    if attempt.is_none() && memory_series.is_none() {
                        absent += 1;
                    }
                    if class.is_none() && attempt.is_none() && memory_series.is_none() {
                        absent += 1;
                    }
                    if cpu_series.is_none()
                        && class.is_none()
                        && attempt.is_none()
                        && memory_series.is_none()
                    {
                        absent += 1;
                    }
                    older.resize(older.len() + absent, 0);
                    assert_eq!(bytes[..before], older[..], "{name}: slots {full:?}");
                }
            }
        }
    }
}

/// Asserts a row without a start and a prediction is the bytes it was before the fields, and
/// that a row ending after `used`, or after a byte 0 in each slot up to the start or the
/// prediction, reads with both none. Catches a byte written for an absent field, which would
/// change every row an older build wrote and read, and a reader that refuses a row from before
/// the fields.
#[test]
fn a_row_from_before_the_start_and_the_prediction_reads_with_none() {
    let name = "a_row_from_before_the_start_and_the_prediction_reads_with_none";
    assert_eq!(encode(&with(None, None)), base(), "{name}: bytes");
    for slots in 0..=6 {
        let mut bytes = base();
        bytes.resize(bytes.len() + slots, 0);
        assert_eq!(decode(&bytes), Ok(row(9)), "{name}: {slots} slots");
    }
}

/// Asserts a prediction whose bytes are not one (an unknown format byte, empty bytes) reads as
/// none and leaves the rest of the row, including the start, intact, and that a prediction
/// with a tag a later build added still reads. Catches a row refused, or read as another row,
/// for a prediction a later build wrote.
#[test]
fn a_prediction_that_cannot_be_read_reads_as_none_and_the_row_still_reads() {
    let name = "a_prediction_that_cannot_be_read_reads_as_none_and_the_row_still_reads";
    let mut bytes = encode(&with(Some(7), None));
    for unreadable in [&[0xee_u8, 1, 2][..], &[][..]] {
        let mut read = bytes.clone();
        read.push(1);
        put_varint(&mut read, unreadable.len() as u64);
        read.extend_from_slice(unreadable);
        assert_eq!(
            decode(&read),
            Ok(with(Some(7), None)),
            "{name}: {unreadable:?}"
        );
    }
    let mut later = prediction().encode();
    later.extend_from_slice(&[40, 1, 9]);
    bytes.push(1);
    put_varint(&mut bytes, later.len() as u64);
    bytes.extend_from_slice(&later);
    let read = decode(&bytes).unwrap();
    assert_eq!(read.started_ms, Some(7), "{name}: start");
    assert_eq!(
        read.prediction,
        Prediction::decode(&later),
        "{name}: later tag"
    );
}

/// Asserts a row cut anywhere inside the prediction, or inside the start, is refused as
/// truncated, that a row cut where the start would begin is the row without it, and that one
/// cut right after the start is the row with a start and no prediction. Catches a reader that
/// takes a partial prediction for a whole one.
#[test]
fn a_truncated_start_or_prediction_is_refused_at_every_length() {
    let name = "a_truncated_start_or_prediction_is_refused_at_every_length";
    let bytes = encode(&with(Some(1_800_000_000_123), Some(prediction())));
    let start = base().len() + 4;
    assert_eq!(decode(&bytes[..start]), Ok(row(9)), "{name}: at the start");
    // The start's presence byte and its varint.
    let mut start_bytes = vec![1];
    put_varint(&mut start_bytes, 1_800_000_000_123);
    let after_start = start + start_bytes.len();
    for cut in start + 1..bytes.len() {
        if cut == after_start {
            let started = with(Some(1_800_000_000_123), None);
            assert_eq!(
                decode(&bytes[..cut]),
                Ok(started),
                "{name}: after the start"
            );
            continue;
        }
        assert_eq!(
            decode(&bytes[..cut]),
            Err(EndedRowError::Truncated),
            "{name}: cut at {cut}"
        );
    }
}

/// Asserts a presence byte that is not 0 or 1 in the start or in the prediction is refused by
/// the field's name. Catches a byte taken for a presence it is not.
#[test]
fn a_start_or_a_prediction_with_a_bad_presence_byte_is_refused() {
    let name = "a_start_or_a_prediction_with_a_bad_presence_byte_is_refused";
    let mut bytes = base();
    bytes.extend_from_slice(&[0, 0, 0, 0, 2]);
    assert_eq!(
        decode(&bytes),
        Err(EndedRowError::Field("started_ms")),
        "{name}: start"
    );
    let mut bytes = base();
    bytes.extend_from_slice(&[0, 0, 0, 0, 0, 2]);
    assert_eq!(
        decode(&bytes),
        Err(EndedRowError::Field("prediction")),
        "{name}: prediction"
    );
}

/// Asserts a row with a start and a prediction written through [`EndedHistory`] reads back
/// equal through `range`, next to a row without them that reads back with none. Catches the
/// fields lost between the row and the store.
#[test]
fn a_row_with_a_prediction_reads_back_through_the_history() {
    let name = "a_row_with_a_prediction_reads_back_through_the_history";
    let store = TestStore::new();
    let history = EndedHistory::new(&*store);
    let held = EndedRow {
        id: AllocationId::parse("7-124").unwrap(),
        ..with(Some(5), Some(prediction()))
    };
    assert_eq!(
        history.put(&with(None, None)),
        Ok(true),
        "{name}: put without"
    );
    assert_eq!(history.put(&held), Ok(true), "{name}: put with");
    let read = history
        .range(0, u64::MAX, NonZeroUsize::new(10).unwrap())
        .unwrap();
    assert_eq!(read.skipped, 0, "{name}: skipped");
    assert_eq!(read.rows, [with(None, None), held], "{name}: rows");
}
