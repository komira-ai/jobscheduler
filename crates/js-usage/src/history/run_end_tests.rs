//! The run end of an ended-allocation row: its names, its stored form after the prediction, a
//! row from before it, names a later build adds, and the bytes a reader refuses.

use super::tests::row;
use super::*;
use crate::testkit::TestStore;

/// Every run state.
const STATES: [RunState; 5] = [
    RunState::Succeeded,
    RunState::Failed,
    RunState::Cancelled,
    RunState::Lost,
    RunState::FailedToStart,
];

/// Every run reason, and none.
const REASONS: [Option<RunReason>; 7] = [
    None,
    Some(RunReason::Exit),
    Some(RunReason::WallLimit),
    Some(RunReason::Memory),
    Some(RunReason::Cancelled),
    Some(RunReason::InputFailed),
    Some(RunReason::HostMemory),
];

/// The row of [`row`] with the run end `end`.
fn ending(end: Option<RunEnd>) -> EndedRow {
    EndedRow { end, ..row(9) }
}

/// The run end of `state` and `reason`.
fn run(state: RunState, reason: Option<RunReason>) -> RunEnd {
    RunEnd { state, reason }
}

/// The stored form of [`row`], which ends where a row from before the series ends.
fn base() -> Vec<u8> {
    encode(&row(9))
}

/// A run end as the row stores it after its presence byte: the state's name and the reason's
/// name (empty for none), each a length byte and its bytes.
fn names(state: &str, reason: &str) -> Vec<u8> {
    let mut out = vec![u8::try_from(state.len()).unwrap()];
    out.extend_from_slice(state.as_bytes());
    out.push(u8::try_from(reason.len()).unwrap());
    out.extend_from_slice(reason.as_bytes());
    out
}

/// `base()` followed by the six absent slots before the run end and `tail`.
fn after_slots(tail: &[u8]) -> Vec<u8> {
    let mut bytes = base();
    bytes.extend_from_slice(&[0; 6]);
    bytes.extend_from_slice(tail);
    bytes
}

/// Asserts each state's and each reason's stored name, that every name reads back as its own
/// value, and that a name no build wrote reads as none. Catches a name changed after release,
/// which would make every stored row read as another end, and two values sharing a name.
#[test]
fn each_run_state_and_reason_has_its_own_stable_name() {
    let name = "each_run_state_and_reason_has_its_own_stable_name";
    let states = STATES.map(RunState::name);
    assert_eq!(
        states,
        [
            "succeeded",
            "failed",
            "cancelled",
            "lost",
            "failed-to-start"
        ],
        "{name}: states"
    );
    let reasons = REASONS.map(|reason| reason.map(RunReason::name));
    assert_eq!(
        reasons,
        [
            None,
            Some("exit"),
            Some("wall-limit"),
            Some("memory"),
            Some("cancelled"),
            Some("input-failed"),
            Some("host-memory"),
        ],
        "{name}: reasons"
    );
    for state in STATES {
        assert_eq!(RunState::from_name(state.name()), Some(state), "{name}");
    }
    for reason in REASONS.into_iter().flatten() {
        assert_eq!(RunReason::from_name(reason.name()), Some(reason), "{name}");
    }
    for unknown in ["", "queued", "Succeeded", "exited"] {
        assert_eq!(RunState::from_name(unknown), None, "{name}: {unknown:?}");
        assert_eq!(RunReason::from_name(unknown), None, "{name}: {unknown:?}");
    }
}

/// Asserts a run end on a row with no series, class, attempt, memory series, start or
/// prediction is stored after six absent slots as a byte 1, the state's name and the reason's
/// name (empty for none), and reads back equal. Catches a run end stored before the prediction
/// slot, a slot left out, and a reason written for none.
#[test]
fn a_run_end_alone_is_stored_after_six_absent_slots() {
    let name = "a_run_end_alone_is_stored_after_six_absent_slots";
    let cases = [
        (
            run(RunState::Succeeded, Some(RunReason::Exit)),
            "succeeded",
            "exit",
        ),
        (
            run(RunState::Failed, Some(RunReason::Exit)),
            "failed",
            "exit",
        ),
        (run(RunState::FailedToStart, None), "failed-to-start", ""),
    ];
    for (end, state, reason) in cases {
        let row = ending(Some(end));
        let bytes = encode(&row);
        let mut tail = vec![1];
        tail.extend_from_slice(&names(state, reason));
        assert_eq!(bytes, after_slots(&tail), "{name}: {end:?}");
        assert_eq!(decode(&bytes), Ok(row), "{name}: {end:?} back");
    }
}

/// Asserts every state with every reason and none round-trips, on a bare row and on a row with
/// a start (so the prediction slot is written absent), and that a row without a run end is the
/// bytes it was before the field. Catches a pair stored as another, the slot before the run end
/// dropped when a start is present, and a byte written for an absent run end.
#[test]
fn every_run_end_round_trips_and_a_row_without_one_is_unchanged() {
    let name = "every_run_end_round_trips_and_a_row_without_one_is_unchanged";
    assert_eq!(encode(&ending(None)), base(), "{name}: no run end");
    let started = EndedRow {
        started_ms: Some(7),
        ..ending(None)
    };
    let started_bytes = encode(&started);
    for state in STATES {
        for reason in REASONS {
            let end = Some(run(state, reason));
            let bare = ending(end);
            assert_eq!(decode(&encode(&bare)), Ok(bare), "{name}: {end:?}");
            let with_start = EndedRow {
                end,
                ..started.clone()
            };
            let bytes = encode(&with_start);
            assert_eq!(
                bytes[..started_bytes.len()],
                started_bytes[..],
                "{name}: {end:?} prefix"
            );
            assert_eq!(
                bytes[started_bytes.len()],
                0,
                "{name}: {end:?} absent prediction"
            );
            assert_eq!(decode(&bytes), Ok(with_start), "{name}: {end:?} start back");
        }
    }
}

/// Asserts a row from before the run end (ending after `used`, or after a byte 0 in each slot
/// up to the prediction) reads with none, and that the bytes of a row with a run end are the
/// bytes of the same row without it, its prediction slot and then the run end, so a build from
/// before the field, which ignores the bytes after the fields it knows, reads the row as it
/// was; and that bytes after the run end (a field a later build adds) are ignored. Catches a
/// reader that refuses a row from before the field, and a run end that shifts the fields an
/// older build reads.
#[test]
fn rows_from_before_and_after_the_run_end_read_both_ways() {
    let name = "rows_from_before_and_after_the_run_end_read_both_ways";
    for slots in 0..=6 {
        let mut bytes = base();
        bytes.resize(bytes.len() + slots, 0);
        assert_eq!(decode(&bytes), Ok(row(9)), "{name}: {slots} slots");
    }
    let end = Some(run(RunState::Failed, Some(RunReason::Memory)));
    let bytes = encode(&ending(end));
    let mut older = after_slots(&[]);
    assert_eq!(bytes[..older.len()], older[..], "{name}: prefix");
    assert_eq!(
        decode(&older),
        Ok(row(9)),
        "{name}: an older build's fields"
    );
    older.push(1);
    older.extend_from_slice(&names("failed", "memory"));
    assert_eq!(bytes, older, "{name}: the run end follows");
    let mut later = bytes.clone();
    later.extend_from_slice(&[1, 3, 9, 9, 9]);
    assert_eq!(decode(&later), Ok(ending(end)), "{name}: a later field");
}

/// Asserts a state name this build does not know reads as no run end and a reason name it
/// does not know as no reason, with the rest of the row intact. Catches a row refused, or read
/// as another end, for a name a later build adds.
#[test]
fn names_a_later_build_adds_read_as_none_and_the_row_still_reads() {
    let name = "names_a_later_build_adds_read_as_none_and_the_row_still_reads";
    let mut tail = vec![1];
    tail.extend_from_slice(&names("paused", "exit"));
    assert_eq!(decode(&after_slots(&tail)), Ok(row(9)), "{name}: state");
    let mut tail = vec![1];
    tail.extend_from_slice(&names("failed", "preempted"));
    let failed = Some(run(RunState::Failed, None));
    assert_eq!(
        decode(&after_slots(&tail)),
        Ok(ending(failed)),
        "{name}: reason"
    );
}

/// Asserts a presence byte that is not 0 or 1, a run end cut at every length, and a name that
/// is not UTF-8 are each refused by the field's name or as truncated. Catches a byte taken for a
/// presence it is not and a short read taken for a run end.
#[test]
fn a_bad_or_truncated_run_end_is_refused() {
    let name = "a_bad_or_truncated_run_end_is_refused";
    assert_eq!(
        decode(&after_slots(&[2])),
        Err(EndedRowError::Field("end")),
        "{name}: presence"
    );
    let end = Some(run(RunState::Succeeded, Some(RunReason::Exit)));
    let bytes = encode(&ending(end));
    let start = after_slots(&[]).len() + 1;
    for cut in start..bytes.len() {
        assert_eq!(
            decode(&bytes[..cut]),
            Err(EndedRowError::Truncated),
            "{name}: cut at {cut}"
        );
    }
    assert_eq!(
        decode(&after_slots(&[1, 1, 0xff, 0])),
        Err(EndedRowError::Field("end")),
        "{name}: not UTF-8"
    );
}

/// Asserts a row with a run end written through [`EndedHistory`] reads back equal through
/// `range`, next to a row without one that reads back with none. Catches the field lost between
/// the row and the store.
#[test]
fn a_row_with_a_run_end_reads_back_through_the_history() {
    let name = "a_row_with_a_run_end_reads_back_through_the_history";
    let store = TestStore::new();
    let history = EndedHistory::new(&*store);
    let with = EndedRow {
        id: AllocationId::parse("7-124").unwrap(),
        ..ending(Some(run(RunState::Succeeded, Some(RunReason::Exit))))
    };
    assert_eq!(history.put(&ending(None)), Ok(true), "{name}: put without");
    assert_eq!(history.put(&with), Ok(true), "{name}: put with");
    let read = history
        .range(0, u64::MAX, NonZeroUsize::new(10).unwrap())
        .unwrap();
    assert_eq!(read.skipped, 0, "{name}: skipped");
    assert_eq!(read.rows, [ending(None), with], "{name}: rows");
}
