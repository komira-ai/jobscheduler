//! The stored form of a key's lower bounds: a record of its own beside the summary's, which stays
//! the record a build before the bounds reads ([`Summary::encode_bounds`],
//! [`Summaries::insert_encoded_bounds`]).

use super::*;
use crate::codec::{BOUNDS_LEN, LEN, checksum};

/// A cancelled run that held `peak`.
fn cancelled(peak: u64) -> Run {
    Run {
        outcome: Outcome::Cancelled,
        ..success(peak)
    }
}

/// The bare key of the class these tests feed.
fn bare() -> Key {
    key(Basis::Cgroup, None)
}

/// A history of `bare()` with three successes of 2 GiB around a cancel at 24 GiB, and the same
/// history with the cancel left out.
fn histories() -> (Summaries, Summaries) {
    let (mut with, mut without) = (Summaries::default(), Summaries::default());
    feed(&mut with, &bare(), &success(2 * GIB), 2);
    feed(&mut with, &bare(), &cancelled(24 * GIB), 1);
    feed(&mut with, &bare(), &success(2 * GIB), 1);
    feed(&mut without, &bare(), &success(2 * GIB), 3);
    (with, without)
}

/// Asserts the summary's own record is the one a build before the bounds writes and reads: a
/// history with a cancel encodes its summary to the very bytes of the same history without it,
/// a version 3 record of the length that build knows. Catches the bounds put in the summary's
/// record, which a build before them would read as corrupt, starting every key cold.
#[test]
fn a_bound_leaves_the_summary_record_as_a_build_before_it_writes_it() {
    let (with, without) = histories();
    let bytes = with.get(&bare()).unwrap().encode();
    assert_eq!(bytes.len(), LEN);
    assert_eq!(bytes[0], 3);
    assert_eq!(bytes, without.get(&bare()).unwrap().encode());
}

/// Asserts the bounds round-trip through their own record: a summary loaded from its record has
/// no bound until its bounds record is given back, and then reads the 24 GiB it had, and ages it
/// as the summary it came from does (it leaves with the 32nd run after it, not before). A summary with no
/// bound has no record. Catches bounds lost at a restart and a record that drops the count of the
/// runs that gave bounds (the bound would leave too early or too late).
#[test]
fn the_bounds_round_trip_through_their_own_record() {
    let (with, without) = histories();
    let summary = with.get(&bare()).unwrap();
    let record = summary.encode_bounds().unwrap();
    assert_eq!(record.len(), BOUNDS_LEN);
    assert_eq!(record, summary.encode_bounds().unwrap());
    assert_eq!(without.get(&bare()).unwrap().encode_bounds(), None);

    let mut restored = Summaries::default();
    assert_eq!(restored.insert_encoded(&bare(), &summary.encode()), Ok(()));
    assert_eq!(restored.memory_lower_bound(&bare(), DAY), None);
    assert_eq!(restored.insert_encoded_bounds(&bare(), &record), Ok(()));
    assert_eq!(restored.memory_lower_bound(&bare(), DAY), Some(24 * GIB));
    assert_eq!(restored.get(&bare()), Some(summary));

    let (mut live, mut back) = (with.clone(), restored);
    feed(&mut live, &bare(), &success(GIB), 30);
    feed(&mut back, &bare(), &success(GIB), 30);
    assert_eq!(back.memory_lower_bound(&bare(), DAY), Some(24 * GIB));
    feed(&mut live, &bare(), &success(GIB), 1);
    feed(&mut back, &bare(), &success(GIB), 1);
    assert_eq!(back.memory_lower_bound(&bare(), DAY), None);
    assert_eq!(live.get(&bare()), back.get(&bare()));
}

/// Asserts a key held in the safety table (it has a floor) takes its bounds back too. Catches
/// bounds given back to the main table's keys alone.
#[test]
fn a_key_with_a_floor_takes_its_bounds_back() {
    let mut s = Summaries::default();
    feed(&mut s, &bare(), &heavy_kill(), 1);
    feed(&mut s, &bare(), &cancelled(20 * GIB), 1);
    let summary = s.get(&bare()).unwrap().clone();
    assert!(summary.holds_safety_state());
    let mut restored = Summaries::default();
    assert_eq!(restored.insert_encoded(&bare(), &summary.encode()), Ok(()));
    let record = summary.encode_bounds().unwrap();
    assert_eq!(restored.insert_encoded_bounds(&bare(), &record), Ok(()));
    assert_eq!(restored.memory_lower_bound(&bare(), DAY), Some(20 * GIB));
}

/// `bytes` with its checksum written again over what it holds.
fn reseal(mut bytes: Vec<u8>) -> Vec<u8> {
    let sum = checksum(&bytes[..BOUNDS_LEN - 8]);
    bytes[BOUNDS_LEN - 8..].copy_from_slice(&sum.to_le_bytes());
    bytes
}

/// Asserts a bounds record that is not exactly one valid record is refused as corrupt and leaves
/// the key's bounds as they were: a record cut short or one byte long, any one byte flipped, an
/// unknown version, more runs than a summary may count and a ring with no bound, each resealed. A
/// record for a key with no summary held is refused as missing. Catches a damaged record read as bounds, and bounds put
/// where no summary holds them.
#[test]
fn a_bounds_record_that_is_not_exactly_one_is_refused() {
    let (with, _) = histories();
    let record = with.get(&bare()).unwrap().encode_bounds().unwrap();
    let mut target = Summaries::default();
    feed(&mut target, &bare(), &cancelled(3 * GIB), 1);
    let refused = |target: &mut Summaries, bytes: &[u8]| {
        assert_eq!(
            target.insert_encoded_bounds(&bare(), bytes),
            Err(Fallback::Corrupt)
        );
        assert_eq!(target.memory_lower_bound(&bare(), DAY), Some(3 * GIB));
    };
    refused(&mut target, &record[..BOUNDS_LEN - 1]);
    refused(&mut target, &[record.clone(), vec![0]].concat());
    for at in 0..BOUNDS_LEN {
        let mut flipped = record.clone();
        flipped[at] ^= 0x01;
        refused(&mut target, &flipped);
    }
    let mut version = record.clone();
    version[0] = 2;
    refused(&mut target, &reseal(version));
    let mut runs = record.clone();
    runs[1..9].copy_from_slice(&u64::MAX.to_le_bytes());
    refused(&mut target, &reseal(runs));
    let mut empty = record.clone();
    empty[9..BOUNDS_LEN - 8].fill(0);
    refused(&mut target, &reseal(empty));
    assert_eq!(
        Summaries::default().insert_encoded_bounds(&bare(), &record),
        Err(Fallback::Missing)
    );
}
