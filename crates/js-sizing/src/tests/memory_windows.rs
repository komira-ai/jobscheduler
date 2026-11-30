//! The two windows of a class's memory checks and their stored form (`StoredMemoryChecks`).

use super::*;

/// Checks that never ran, and a window that records both flags of each run, for a test to fill.
fn windows(series: &[bool], scored: &[(bool, bool)]) -> StoredMemoryChecks {
    let mut checks = StoredMemoryChecks::default();
    series.iter().for_each(|usable| checks.series.push(*usable));
    scored
        .iter()
        .for_each(|(held, under)| checks.scored.push(*held, *under));
    checks
}

/// Windows that wrapped past 16 runs, with a mix of set and unset flags in each.
fn full() -> StoredMemoryChecks {
    let series: Vec<bool> = (0..20).map(|n| n % 3 != 0).collect();
    let scored: Vec<(bool, bool)> = (0..20).map(|n| (n % 2 == 0, n % 5 == 0)).collect();
    windows(&series, &scored)
}

/// Asserts that windows round-trip: empty ones are the version byte and two zero lengths, ones
/// that wrapped past 16 runs keep their last 16 and decode to the same windows, mixed flags in
/// the second window keep their order, and the same windows always encode to the same bytes.
/// Catches a stored record that drops a flag, swaps the two flags of a run or the two windows, or
/// loses the order of the runs.
#[test]
fn stored_memory_checks_round_trip() {
    let empty = StoredMemoryChecks::default();
    assert_eq!(empty.encode(), vec![1, 0, 0]);
    assert_eq!(StoredMemoryChecks::decode(&[1, 0, 0]), Some(empty));

    let full = full();
    assert_eq!(full.series.runs(), 16);
    assert_eq!(full.scored.runs(), 16);
    let bytes = full.encode();
    assert_eq!(bytes, full.encode());
    assert_eq!(bytes.len(), 1 + 1 + 16 + 1 + 32);
    assert_eq!(StoredMemoryChecks::decode(&bytes), Some(full));

    let mixed = windows(
        &[true, false],
        &[(true, false), (false, true), (true, true), (false, false)],
    );
    assert_eq!(mixed.encode(), vec![1, 2, 1, 0, 4, 1, 0, 0, 1, 1, 1, 0, 0]);
    assert_eq!(StoredMemoryChecks::decode(&mixed.encode()), Some(mixed));
}

/// Asserts that a stored record decodes only when it is exactly what the windows encode to:
/// nothing, a record cut short anywhere or followed by a byte, another version, a flag of 2 in
/// either window, a list of 17 runs in either window and a length not in its shortest form all
/// decode to `None`. Catches a decoder that loads part of a record, or a record a later build
/// wrote, as if it were whole.
#[test]
fn a_stored_memory_checks_record_that_is_not_exactly_one_record_does_not_decode() {
    let bytes = full().encode();
    assert_eq!(StoredMemoryChecks::decode(&[]), None);
    for len in 0..bytes.len() {
        assert_eq!(
            StoredMemoryChecks::decode(&bytes[..len]),
            None,
            "cut at {len}"
        );
    }
    assert_eq!(
        StoredMemoryChecks::decode(&[bytes.clone(), vec![0]].concat()),
        None
    );
    let mut later = bytes.clone();
    later[0] = 2;
    assert_eq!(StoredMemoryChecks::decode(&later), None, "another version");
    assert_eq!(
        StoredMemoryChecks::decode(&[1, 1, 2, 0]),
        None,
        "series flag 2"
    );
    assert_eq!(
        StoredMemoryChecks::decode(&[1, 0, 1, 2, 0]),
        None,
        "held flag 2"
    );
    assert_eq!(
        StoredMemoryChecks::decode(&[1, 0, 1, 0, 2]),
        None,
        "under-peak flag 2"
    );
    let long_series = [vec![1, 17], vec![1; 17], vec![0]].concat();
    assert_eq!(
        StoredMemoryChecks::decode(&long_series),
        None,
        "17 series runs"
    );
    let long_scored = [vec![1, 0, 17], vec![0; 34]].concat();
    assert_eq!(
        StoredMemoryChecks::decode(&long_scored),
        None,
        "17 scored runs"
    );
    assert_eq!(
        StoredMemoryChecks::decode(&[1, 0x80, 0, 0]),
        None,
        "long length"
    );
}

/// Asserts what a held-out window counts toward the byte bound: a new window holds nothing, one
/// run makes it hold at least one pair of flags (2 bytes) and always a whole number of pairs,
/// and a window that wrapped past 16 runs holds at least 16 pairs (32 bytes). Catches a window
/// whose buffer is not counted, or counted by its flags' count rather than its capacity.
#[test]
fn a_held_out_window_counts_the_capacity_of_its_pairs_of_flags() {
    let mut window = HeldOutWindow::default();
    assert_eq!(window.heap_bytes(), 0);
    window.push(true, false);
    assert!(window.heap_bytes() >= 2);
    assert_eq!(window.heap_bytes() % 2, 0);
    for n in 0..30 {
        window.push(n % 2 == 0, n % 3 == 0);
    }
    assert_eq!(window.runs(), CHECK_RUNS);
    assert!(window.heap_bytes() >= 2 * CHECK_RUNS);
    assert_eq!(window.heap_bytes() % 2, 0);
}
