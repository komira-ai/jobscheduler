//! The stored form, staleness, and the bounds on the map.

use std::collections::BTreeSet;

use super::*;
use crate::codec::{LEN, checksum};

fn lived_in() -> Summary {
    let mut s = Summaries::default();
    let k = linux(1);
    let mut rng = Rng(7);
    for i in 0..700u32 {
        let run = if rng.below(50) == 0 {
            heavy_kill()
        } else {
            Run {
                cpu_peak_millis: (rng.below(2) == 0).then(|| rng.below(40_000) as u32),
                ..busy(rng.below(6000) + 1, Some(0))
            }
        };
        s.observe(&k, &run, Day(DAY.0 + i / 40), &Bounds::default());
    }
    s.get(&k).unwrap().clone()
}

/// Rule 3.5: a summary round-trips, and the bytes are deterministic and fixed-size.
#[test]
fn a_summary_round_trips() {
    let summary = lived_in();
    assert!(summary.oom_floor() > 0 && summary.samples() == 700);
    let bytes = summary.encode();
    assert_eq!(bytes.len(), LEN);
    assert_eq!(bytes, summary.encode());
    assert_eq!(Summary::decode(&bytes), Some(summary));
    let fresh = Summary::new(Basis::MacFootprint, Day(3));
    assert_eq!(Summary::decode(&fresh.encode()), Some(fresh));
}

fn reseal(mut bytes: Vec<u8>) -> Vec<u8> {
    let sum = checksum(&bytes[..LEN - 8]);
    bytes[LEN - 8..].copy_from_slice(&sum.to_le_bytes());
    bytes
}

/// Rule 3.5: anything that is not exactly one valid record decodes to `None`.
#[test]
fn a_corrupt_row_does_not_decode() {
    let bytes = lived_in().encode();
    assert_eq!(Summary::decode(&[]), None);
    assert_eq!(Summary::decode(&bytes[..LEN - 1]), None);
    assert_eq!(Summary::decode(&[bytes.clone(), vec![0]].concat()), None);
    for at in 0..LEN {
        let mut flipped = bytes.clone();
        flipped[at] ^= 0x01;
        assert_eq!(Summary::decode(&flipped), None, "byte {at}");
    }
    // Damage that keeps the checksum valid is caught by the field checks.
    let with = |at: usize, value: &[u8]| {
        let mut bytes = bytes.clone();
        bytes[at..at + value.len()].copy_from_slice(value);
        reseal(bytes)
    };
    assert_eq!(Summary::decode(&with(0, &[4])), None, "version");
    assert_eq!(
        Summary::decode(&with(0, &[2])),
        None,
        "version 2 at length 3"
    );
    assert_eq!(Summary::decode(&with(1, &[3])), None, "basis");
    assert_eq!(Summary::decode(&with(1, &[0])), None, "basis 0");
    let n = u64::from_le_bytes(bytes[2..10].try_into().unwrap());
    let beyond = (n + 1).to_le_bytes();
    assert!(
        Summary::decode(&with(2, &0u64.to_le_bytes())).is_none(),
        "anchor and kill after n"
    );
    assert!(
        Summary::decode(&with(30, &beyond)).is_none(),
        "anchor after n"
    );
    assert!(
        Summary::decode(&with(42, &beyond)).is_none(),
        "kill after n"
    );
}

/// A row that claims impossible counters or days is corrupt, so a decoded summary can
/// never overflow a counter or sit beyond staleness.
#[test]
fn absurd_counters_and_days_do_not_decode() {
    let bytes = lived_in().encode();
    let with = |at: usize, value: &[u8]| {
        let mut bytes = bytes.clone();
        bytes[at..at + value.len()].copy_from_slice(value);
        reseal(bytes)
    };
    let huge = u64::MAX.to_le_bytes();
    assert!(Summary::decode(&with(2, &huge)).is_none(), "n_total");
    assert!(Summary::decode(&with(10, &huge)).is_none(), "cpu_n");
    let day = (MAX_DAY + 1).to_le_bytes();
    assert!(Summary::decode(&with(18, &day)).is_none(), "last_seen");
    assert!(Summary::decode(&with(38, &day)).is_none(), "floor_day");
    assert!(Summary::decode(&with(50, &(MAX_DAY + RAISE_ONLY_DAYS + 1).to_le_bytes())).is_none());
    let stamp_at = LEN - 8 - 4 * 32 - 32 - 4 * 32 - 8 * 8 - 4 * 8;
    assert!(
        Summary::decode(&with(stamp_at, &day)).is_none(),
        "day_stamp"
    );
    assert!(Summary::decode(&with(18, &MAX_DAY.to_le_bytes())).is_some());
    // The state a caller cannot push past the bound: far-future days are clamped.
    let mut s = Summaries::default();
    s.observe(&linux(1), &success(GIB), Day(u32::MAX), &Bounds::default());
    assert_eq!(s.get(&linux(1)).unwrap().last_seen(), Day(MAX_DAY));
    assert!(Summary::decode(&s.get(&linux(1)).unwrap().encode()).is_some());
}

/// Rule 3.5: a stored row that does not decode, or is another basis, leaves the key
/// cold; a good row restores the same estimate, in the table its state belongs in.
#[test]
fn a_corrupt_row_leaves_the_key_cold() {
    let mut original = Summaries::default();
    let k = linux(1);
    original.observe(&k, &heavy_kill(), DAY, &Bounds::default());
    feed(&mut original, &k, &success(GIB), 10);
    let bytes = original.get(&k.l2()).unwrap().encode();

    let mut restored = Summaries::default();
    let mut bad = bytes.clone();
    bad[40] ^= 0xff;
    assert_eq!(
        restored.insert_encoded(&k.l2(), &bad),
        Err(Fallback::Corrupt)
    );
    assert!(restored.is_empty());
    assert_eq!(estimate(&restored, &k.l2()), Err(Fallback::Missing));
    let mac = key(Basis::MacFootprint, None);
    assert_eq!(
        restored.insert_encoded(&mac, &bytes),
        Err(Fallback::Corrupt)
    );
    assert_eq!(restored.insert_encoded(&k.l2(), &bytes), Ok(()));
    assert_eq!(restored.len(), 1);
    assert_eq!(floor(&restored, &k), 16 * GIB);
    assert_eq!(estimate(&restored, &k.l2()), estimate(&original, &k.l2()));
    // Restoring over a key already held replaces it, wherever it was held.
    let clean = Summary::new(Basis::Cgroup, DAY).encode();
    assert_eq!(restored.insert_encoded(&k.l2(), &clean), Ok(()));
    assert_eq!(restored.len(), 1);
    assert_eq!(floor(&restored, &k), 0);
    assert_eq!(restored.insert_encoded(&k.l2(), &bytes), Ok(()));
    assert_eq!(restored.len(), 1);
}

// ---- staleness and the bounds on the map -------------------------------------------

/// Rule 4.3: idle more than 60 days is stale (no estimate, no floor); expire drops it.
#[test]
fn a_stale_summary_is_no_estimate() {
    let mut s = Summaries::default();
    let k = linux(1);
    let b = Bounds::default();
    assert_eq!(estimate(&s, &k), Err(Fallback::Missing));
    feed(&mut s, &k, &success(GIB), 5);
    s.observe(&k, &heavy_kill(), DAY, &b);
    let at = |days: u32| s.estimate(&k, Day(DAY.0 + days), &b, &Hint::default());
    assert!(at(STALE_DAYS).is_ok());
    assert_eq!(at(STALE_DAYS + 1), Err(Fallback::Stale));
    assert_eq!(s.key_floor(&k, &b), 16 * GIB);
    // A clock that reads before the last sighting is not stale.
    assert!(s.estimate(&k, Day(DAY.0 - 5), &b, &Hint::default()).is_ok());
    s.expire(Day(DAY.0 + STALE_DAYS));
    assert_eq!(s.len(), 2);
    // A key with no safety state goes the same way when idle.
    feed(&mut s, &linux(2), &success(GIB), 5);
    assert_eq!(s.len(), 3);
    s.expire(Day(DAY.0 + STALE_DAYS + 1));
    assert_eq!(s.len(), 2, "only the keys holding a floor remain");
}

/// A floor is safety state: it does not expire by idleness. After 60 idle days the
/// estimate is gone but the floor is not, and `expire` keeps it and drops the samples;
/// it then decays only by 256 new runs and 7 days.
#[test]
fn idleness_does_not_expire_a_floor() {
    let mut s = Summaries::default();
    let k = linux(1);
    let b = Bounds::default();
    feed(&mut s, &k, &success(GIB), 10);
    s.observe(&k, &heavy_kill(), DAY, &b);
    let idle = Day(DAY.0 + 400);
    assert_eq!(
        s.estimate(&k, idle, &b, &Hint::default()),
        Err(Fallback::Stale)
    );
    assert_eq!(s.key_floor(&k, &b), 16 * GIB);
    s.expire(idle);
    assert_eq!(s.len(), 2);
    assert_eq!(s.key_floor(&k, &b), 16 * GIB);
    let kept = s.get(&k).unwrap().clone();
    assert_eq!((kept.samples(), kept.oom_floor()), (0, 16 * GIB));
    // Stripping is idempotent, and a new run revives the key under its floor.
    s.expire(idle);
    assert_eq!(s.get(&k).unwrap(), &kept);
    s.observe(&k, &success(GIB), idle, &b);
    assert_eq!(s.key_floor(&k, &b), 16 * GIB);
    assert!(
        s.estimate(&k, idle, &b, &Hint::default())
            .unwrap()
            .memory_bytes
            >= 16 * GIB
    );
}

fn shape_key(instance: &str, shape: u64) -> Key {
    Key::new(
        Instance::new(instance),
        PlatformClass::new("p"),
        Basis::Cgroup,
        Shape(shape),
        None,
    )
}

/// The bytes `n` keys named like `key` take in a table.
fn room(n: usize, key: &Key) -> usize {
    n * Summaries::entry_bytes(key)
}

/// Rule 3.2: the main table holds at most its bytes; the key whose last run is the oldest goes,
/// whatever its name or its day. Asserts that a fifth key at room for four drops the first; that
/// a key just run is kept even when its day is older than every other's (the key run longest ago
/// goes); that of keys run on one day the one run first goes, not the smallest; and that a key
/// with a configuration takes the room of two (its own and its L2's), so another configuration of
/// the shape, run later, drops the first configuration and keeps the L2 both share. Catches
/// a trim by day then key order (it drops the smallest key of the oldest day) and one that drops
/// the key just taught.
#[test]
fn the_keys_whose_last_run_is_the_oldest_are_evicted() {
    let b = Bounds::default();
    let none = |shape| shape_key("main", shape);
    let four = room(4, &none(0));
    let mut s = Summaries::with_limits(four, four, four);
    for (shape, day) in [(5, 10), (6, 11), (7, 12), (8, 13)] {
        s.observe(&none(shape), &success(GIB), Day(day), &b);
    }
    assert_eq!(s.len(), 4);
    s.observe(&none(9), &success(GIB), Day(14), &b);
    assert_eq!(s.len(), 4);
    assert!(s.get(&none(5)).is_none() && s.get(&none(9)).is_some());
    s.observe(&none(1), &success(GIB), Day(1), &b);
    assert!(s.get(&none(1)).is_some() && s.get(&none(6)).is_none());
    let two = room(2, &none(0));
    let mut tie = Summaries::with_limits(two, two, two);
    for shape in [3, 2, 4] {
        tie.observe(&none(shape), &success(GIB), Day(1), &b);
    }
    assert!(
        tie.get(&none(3)).is_none() && tie.get(&none(2)).is_some() && tie.get(&none(4)).is_some(),
        "the key run first goes, not the smallest"
    );
    let two = room(2, &linux(1));
    let mut cfg = Summaries::with_limits(two, two, two);
    cfg.observe(&linux(1), &success(GIB), DAY, &b);
    assert_eq!(cfg.len(), 2);
    cfg.observe(&linux(2), &success(GIB), Day(DAY.0 + 1), &b);
    assert_eq!(cfg.len(), 2);
    assert!(cfg.get(&linux(2)).is_some() && cfg.get(&linux(2).l2()).is_some());
    assert!(cfg.get(&linux(1)).is_none());
}

/// Asserts that a key run again moves to the newest place: of three keys at room for three, the
/// first run again, a fourth drops the second, not the first. Catches an order kept by the first
/// run of a key, or by its day alone (all four run on one day).
#[test]
fn a_run_of_a_held_key_makes_it_the_last_to_go() {
    let b = Bounds::default();
    let key = |shape| shape_key("main", shape);
    let three = room(3, &key(0));
    let mut s = Summaries::with_limits(three, three, three);
    for shape in [1, 2, 3, 1, 4] {
        s.observe(&key(shape), &success(GIB), DAY, &b);
    }
    let held: Vec<u64> = (1..=4).filter(|n| s.get(&key(*n)).is_some()).collect();
    assert_eq!(held, [1, 3, 4]);
}

/// Asserts the order of rows loaded from the durable store, which keep only the day their key
/// was last seen: a row of an earlier day goes before a key run on a later one; a key run after
/// a row of a later day loaded is newer than that row; of a row and a key on one day, the one
/// put first goes first; and a load is trimmed to the bound too. Catches a loaded row taken as
/// the newest (a load of old rows would drop every key run since) or as the oldest whatever its
/// day.
#[test]
fn a_loaded_row_counts_as_last_run_on_the_day_it_was_last_seen() {
    let b = Bounds::default();
    let key = |shape| shape_key("main", shape);
    let row = |day| Summary::new(Basis::Cgroup, Day(day)).encode();
    let three = room(3, &key(0));
    let mut s = Summaries::with_limits(three, three, three);
    s.observe(&key(1), &success(GIB), Day(10), &b);
    assert_eq!(s.insert_encoded(&key(2), &row(4)), Ok(()));
    assert_eq!(s.insert_encoded(&key(3), &row(12)), Ok(()));
    s.observe(&key(4), &success(GIB), Day(11), &b);
    let held =
        |s: &Summaries| -> Vec<u64> { (1..=6).filter(|n| s.get(&key(*n)).is_some()).collect() };
    assert_eq!(held(&s), [1, 3, 4], "the row of day 4 went first");
    s.observe(&key(5), &success(GIB), Day(12), &b);
    assert_eq!(held(&s), [3, 4, 5], "then the key run on day 10");
    assert_eq!(s.insert_encoded(&key(6), &row(12)), Ok(()));
    assert_eq!(
        held(&s),
        [4, 5, 6],
        "then the row of day 12 put before the keys run after it"
    );
}

/// Asserts that the bytes each table counts are the sum of its keys' bytes, and that every bound
/// holds, after every run and every load: keys of instances whose names differ in length (so in
/// bytes), keys with and without a configuration, kills that pin a floor, rows loaded, and an
/// expiry. Catches a count that drifts from the keys held (a take or a put that forgets its
/// bytes, a share left behind) and a bound passed by one key.
#[test]
fn the_bytes_counted_are_the_keys_bytes_and_stay_under_the_bounds() {
    let b = Bounds::default();
    let instances = ["a", "bb", "a-much-longer-client-name"];
    let key = |i: usize, shape: u64, cfg: bool| {
        Key::new(
            Instance::new(instances[i % 3]),
            PlatformClass::new("linux/x86_64"),
            Basis::Cgroup,
            Shape(shape),
            cfg.then_some(Cfg(shape)),
        )
    };
    let unit = Summaries::entry_bytes(&key(0, 0, false));
    let (max, per, pinned) = (40 * unit, 16 * unit, 8 * unit);
    let mut s = Summaries::with_limits(max, per, pinned);
    let mut seen = BTreeSet::new();
    let mut rng = Rng(11);
    for step in 0..2000u32 {
        let k = key(rng.below(3) as usize, rng.below(60), rng.below(2) == 0);
        let day = Day(DAY.0 + step / 50);
        match rng.below(20) {
            0 => {
                s.observe(&k, &heavy_kill(), day, &b);
            }
            1 => {
                let row = Summary::new(Basis::Cgroup, day).encode();
                assert_eq!(s.insert_encoded(&k.l2(), &row), Ok(()));
            }
            2 => s.expire(Day(day.0 + STALE_DAYS + 1)),
            _ => {
                s.observe(&k, &success(GIB), day, &b);
            }
        }
        seen.insert(k.clone());
        seen.insert(k.l2());
        let held: usize = seen
            .iter()
            .filter(|k| s.get(k).is_some())
            .map(Summaries::entry_bytes)
            .sum();
        let (main, safety) = s.bytes();
        assert_eq!(main + safety, held, "step {step}");
        assert!(main <= max && safety <= pinned, "step {step}");
    }
    assert!(s.unpinned() > 0 && !s.is_empty());
}

/// Asserts that one instance's keys never hold more than its quota, after every run, while the
/// table's other instances keep theirs: the quota's keys of a long name are fewer than those of
/// a short one. Catches a quota counted in keys rather than bytes.
#[test]
fn an_instance_is_held_to_its_quota_in_bytes() {
    let b = Bounds::default();
    let short = |shape| shape_key("s", shape);
    let long = |shape| shape_key(&"l".repeat(200), shape);
    let per = room(4, &long(0));
    let mut s = Summaries::with_limits(4 * per, per, 0);
    let fits = |key: &Key| per / Summaries::entry_bytes(key);
    assert!(fits(&short(0)) > fits(&long(0)));
    for shape in 0..40 {
        s.observe(&short(shape), &success(GIB), DAY, &b);
        s.observe(&long(shape), &success(GIB), DAY, &b);
        assert!(s.bytes().0 <= 2 * per);
    }
    let held = |of: &dyn Fn(u64) -> Key| (0..40).filter(|n| s.get(&of(*n)).is_some()).count();
    assert_eq!((held(&short), held(&long)), (fits(&short(0)), 4));
    assert!(s.get(&short(39)).is_some() && s.get(&long(39)).is_some());
}

/// Asserts that a bound below one key's bytes holds no key, and that a run is still observed:
/// the main table drops the key as it is taught, and the safety table refuses a floor (counted).
/// Catches a limit raised under the caller (the old count bound raised a limit under two to two).
#[test]
fn a_bound_below_one_key_holds_none() {
    let b = Bounds::default();
    let mut s = Summaries::with_limits(0, 0, 0);
    let observed = s.observe(&linux(1), &success(GIB), DAY, &b);
    assert_eq!(observed.memory, Ok(()));
    s.observe(&shape_key("main", 1), &heavy_kill(), DAY, &b);
    assert_eq!((s.len(), s.unpinned(), s.bytes()), (0, 1, (0, 0)));
}

/// The documented bound: 256 MiB of keys in the main table and a quarter of it one instance's,
/// 4 MiB in the safety table; a key of the farm's one client takes about 1.1 KB, so its quarter
/// holds at least 60,000 keys (more than twice the 27,579 classes it ran in three days). Asserts
/// that filling one instance past its quarter keeps it at the quarter, the keys run first going,
/// and the key run last kept. Catches a bound back at 16,384 keys an instance.
#[test]
fn an_instance_holds_a_quarter_of_256_mib() {
    assert_eq!(
        (MAX_BYTES, MAX_BYTES_PER_INSTANCE, MAX_PINNED_BYTES),
        (256 << 20, 64 << 20, 4 << 20)
    );
    let farm = |shape| {
        Key::new(
            Instance::new("kbf"),
            PlatformClass::new("linux/x86_64"),
            Basis::Cgroup,
            Shape(shape),
            None,
        )
    };
    let fits = MAX_BYTES_PER_INSTANCE / Summaries::entry_bytes(&farm(0));
    assert!(fits >= 60_000, "{fits}");
    let b = Bounds::default();
    let mut s = Summaries::default();
    let total = fits as u64 + 10;
    for shape in 0..total {
        s.observe(&farm(shape), &success(GIB), DAY, &b);
    }
    assert_eq!(s.len(), fits);
    assert!(s.bytes().0 <= MAX_BYTES_PER_INSTANCE);
    assert!(s.get(&farm(9)).is_none() && s.get(&farm(10)).is_some());
    assert!(s.get(&farm(total - 1)).is_some());
}

/// S13: a key holding a floor lives in a separate table that the main table's
/// eviction never touches.
#[test]
fn a_key_with_a_floor_outlives_eviction() {
    let b = Bounds::default();
    let first = shape_key("main", 1);
    let mut s = Summaries::with_limits(room(3, &first), room(3, &first), room(4, &first));
    s.observe(&first, &heavy_kill(), Day(1), &b);
    for shape in 2..12 {
        s.observe(
            &shape_key("main", shape),
            &success(GIB),
            Day(1 + shape as u32),
            &b,
        );
    }
    assert_eq!(s.len(), 4, "three evictable keys and the one with a floor");
    assert_eq!(s.key_floor(&first, &b), 16 * GIB);
}

/// S13: the safety table is bounded, and when it is full a new key with a floor is
/// refused a place there (counted), never dropped: it stays in the main table with
/// its floor and every pinned key keeps its own.
#[test]
fn a_full_safety_table_refuses_and_counts_never_drops() {
    let b = Bounds::default();
    let unit = shape_key("main", 0);
    let mut s = Summaries::with_limits(room(10, &unit), room(10, &unit), room(8, &unit));
    for shape in 1..=3 {
        s.observe(
            &shape_key("main", shape),
            &heavy_kill(),
            Day(shape as u32),
            &b,
        );
    }
    assert_eq!(s.unpinned(), 1);
    assert_eq!(s.len(), 3);
    for shape in 1..=3 {
        assert_eq!(s.key_floor(&shape_key("main", shape), &b), 16 * GIB);
    }
    // Observing a pinned key again is not a refusal.
    s.observe(&shape_key("main", 1), &success(GIB), Day(9), &b);
    assert_eq!(s.unpinned(), 1);
    assert_eq!(s.len(), 3);
}

/// S13: one instance cannot flush another's keys: it is held to its quota, and the
/// global limit is reached only through other instances' idle keys.
#[test]
fn an_instance_cannot_flush_another() {
    let b = Bounds::default();
    let unit = shape_key("a", 0);
    let mut s = Summaries::with_limits(room(6, &unit), room(3, &unit), room(4, &unit));
    s.observe(&shape_key("b", 1), &success(GIB), Day(1), &b);
    s.observe(&shape_key("b", 2), &success(GIB), Day(2), &b);
    for shape in 0..20 {
        s.observe(
            &shape_key("a", shape),
            &success(GIB),
            Day(3 + shape as u32),
            &b,
        );
    }
    assert!(s.get(&shape_key("b", 1)).is_some() && s.get(&shape_key("b", 2)).is_some());
    let held = (0..20)
        .filter(|shape| s.get(&shape_key("a", *shape)).is_some())
        .count();
    assert_eq!(held, 3);
    assert_eq!(s.len(), 5);
}

/// One tenant cannot fill the safety table: an instance holds at most a quarter of its
/// bytes, so another instance's new floor is still pinned (and survives eviction).
#[test]
fn an_instance_cannot_fill_the_safety_table() {
    let b = Bounds::default();
    let unit = shape_key("a", 0);
    let mut s = Summaries::with_limits(room(3, &unit), room(3, &unit), room(8, &unit));
    for shape in 0..8 {
        s.observe(
            &shape_key("a", shape),
            &heavy_kill(),
            Day(1 + shape as u32),
            &b,
        );
    }
    assert_eq!(s.unpinned(), 6, "a holds two of the eight slots");
    let theirs = shape_key("b", 1);
    s.observe(&theirs, &heavy_kill(), Day(20), &b);
    assert_eq!(s.unpinned(), 6, "b's floor was pinned");
    for shape in 0..10 {
        s.observe(
            &shape_key("c", shape),
            &success(GIB),
            Day(30 + shape as u32),
            &b,
        );
    }
    assert_eq!(s.key_floor(&theirs, &b), 16 * GIB);
}

/// When the safety table is full, by several instances within their shares, one more
/// instance's floor is refused and counted, not dropped.
#[test]
fn a_full_table_refuses_another_instance() {
    let b = Bounds::default();
    let unit = shape_key("a", 0);
    let mut s = Summaries::with_limits(room(10, &unit), room(10, &unit), room(8, &unit));
    for (instance, shape) in [
        ("a", 0),
        ("a", 1),
        ("b", 0),
        ("b", 1),
        ("c", 0),
        ("c", 1),
        ("d", 0),
        ("d", 1),
    ] {
        s.observe(&shape_key(instance, shape), &heavy_kill(), DAY, &b);
    }
    assert_eq!(s.unpinned(), 0);
    let late = shape_key("e", 0);
    s.observe(&late, &heavy_kill(), DAY, &b);
    assert_eq!((s.unpinned(), s.len()), (1, 9));
    assert_eq!(s.key_floor(&late, &b), 16 * GIB);
}

/// Catches: a key's parts unreadable or swapped (a caller that stores a summary under a
/// name made of its key cannot rebuild the key on restart, or rebuilds another key).
#[test]
fn a_key_names_its_parts() {
    let key = Key::new(
        Instance::new("main"),
        PlatformClass::new("linux/x86_64"),
        Basis::MacFootprint,
        Shape(7),
        Some(Cfg(9)),
    );
    assert_eq!(key.instance().as_str(), "main");
    assert_eq!(key.platform().as_str(), "linux/x86_64");
    assert_eq!(key.basis(), Basis::MacFootprint);
    assert_eq!((key.shape(), key.cfg()), (Shape(7), Some(Cfg(9))));
    assert_eq!(key.l2().cfg(), None);
}
