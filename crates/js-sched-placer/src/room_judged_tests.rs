//! What the room holds a host whose memory the walk judges by its jobs' remaining maximum to
//! ([`Room::judge_memory`]): a memory capacity of `(capacity + F) - H`, `F` the flat memory its
//! line books when judged and `H` the memory charge, and the refusal of a host it fills. The host
//! of these tests offers 16 GiB of memory and books 4 GiB flat when judged.

use std::collections::BTreeMap;

use js_jobs::{Booked, Capacity};
use js_sched::{Refusal, RefusalKind};

use super::{OpenHost, Room};
use crate::engine::rig::host;

const GIB: u64 = 1 << 30;

/// A booking of 1000 m and `memory` bytes that names no disk.
fn shape(memory: u64) -> Booked {
    Booked::Shape {
        cpu_millis: 1_000,
        memory_bytes: memory,
        disk_bytes: 0,
        accelerators: 0,
    }
}

/// What the host `a` can book: 8 cores, 16 GiB of memory and no disk.
fn capacity() -> Capacity {
    Capacity {
        cpu_millis: 8_000,
        memory_bytes: 16 * GIB,
        disk_bytes: 0,
        accelerators: 0,
    }
}

/// A room of host `a`, which has a capacity, and host `b`, which has none, with 4 GiB booked on
/// `a` and `judged` as `H` when set.
fn room_of(judged: Option<u64>) -> Room {
    let with = OpenHost {
        capacity: Some(capacity()),
        ..OpenHost::default()
    };
    let open = BTreeMap::from([(host("a"), with), (host("b"), OpenHost::default())]);
    let mut room = Room::of(&open, &[]);
    room.add(&host("a"), shape(4 * GIB));
    if let Some(charge) = judged {
        room.judge_memory(&host("a"), charge);
    }
    room
}

/// The refusal of `kind` with these figures.
fn refusal(kind: RefusalKind, counted: u64, new: u64, limit: u64) -> Refusal {
    Refusal {
        kind,
        counted,
        new,
        limit,
        measured_cpu_millis: None,
    }
}

/// Asserts that judging holds the host's memory to `(capacity + F) - H` and that `fits` and
/// `fits_without_cpu` follow it: with 4 GiB booked when judged and `H` 10 GiB the host takes
/// 10 GiB of flat bookings (4 GiB held, 6 GiB more), where unjudged it takes 12 GiB more; a
/// placement the walk adds counts against it; a second judging replaces the first and reads the
/// flat bookings its line then holds. Catches a capacity that ignores `F` or `H`, a `fits` that
/// reads the host's own capacity, and a second call that keeps the first's `F`.
#[test]
fn judging_a_hosts_memory_holds_it_to_its_capacity_plus_f_less_h() {
    let a = host("a");
    let unjudged = room_of(None);
    assert!(unjudged.fits(&a, shape(12 * GIB)));
    assert!(!unjudged.fits(&a, shape(12 * GIB + 1)));
    let mut room = room_of(Some(10 * GIB));
    assert!(room.fits(&a, shape(6 * GIB)));
    assert!(!room.fits(&a, shape(6 * GIB + 1)));
    assert!(room.fits_without_cpu(&a, shape(6 * GIB)));
    assert!(!room.fits_without_cpu(&a, shape(6 * GIB + 1)));
    room.add(&a, shape(2 * GIB));
    assert!(room.fits(&a, shape(4 * GIB)));
    assert!(!room.fits(&a, shape(4 * GIB + 1)));
    room.judge_memory(&a, 8 * GIB);
    let held = room.capacity(&a).unwrap();
    assert_eq!(held.memory_bytes, 14 * GIB);
}

/// Asserts the capacity the room reports: the host's own for a host not judged, the judged memory
/// `(16 + 4 - 10)` GiB for one that is (every other axis its own), `None` for a host with no
/// capacity and for one the room does not list; and the memory a host can book stays its own
/// schedulable memory. Catches a capacity reported with the unjudged memory on a judged host, an
/// axis other than memory changed, and a host with no capacity given one.
#[test]
fn the_capacity_of_a_host_is_its_own_unless_its_memory_is_judged() {
    let unjudged = room_of(None);
    assert_eq!(unjudged.capacity(&host("a")), Some(capacity()));
    let judged = room_of(Some(10 * GIB));
    let expected = Capacity {
        memory_bytes: 10 * GIB,
        ..capacity()
    };
    assert_eq!(judged.capacity(&host("a")), Some(expected));
    assert_eq!(judged.capacity(&host("b")), None);
    assert_eq!(judged.capacity(&host("c")), None);
    assert_eq!(judged.memory_capacity(&host("a")), Some(16 * GIB));
}

/// Asserts the refusal of a judged host: with 4 GiB booked when judged, `H` 10 GiB and a 2 GiB
/// placement since, a job adding 5 GiB is refused as `memory-curve` with `H` plus the placement
/// (12 GiB) counted, 5 GiB new and the host's own 16 GiB as the limit, while one adding 4 GiB is
/// not refused, and `fits` agrees with the refusal at both. A host not judged gives a
/// booked-memory refusal of its flat bookings (4 GiB) instead. Catches a judged host refused as
/// booked memory, a figure other than `H` plus the placements counted, and a limit that is the
/// reduced capacity.
#[test]
fn a_judged_host_it_fills_is_refused_as_memory_curve_with_its_charge_counted() {
    let a = host("a");
    let mut room = room_of(Some(10 * GIB));
    room.add(&a, shape(2 * GIB));
    let expected = refusal(RefusalKind::MemoryCurve, 12 * GIB, 5 * GIB, 16 * GIB);
    assert_eq!(room.memory_refusal(&a, shape(5 * GIB)), Some(expected));
    assert!(!room.fits(&a, shape(5 * GIB)));
    assert_eq!(room.memory_refusal(&a, shape(4 * GIB)), None);
    assert!(room.fits(&a, shape(4 * GIB)));
    let unjudged = room_of(None);
    let booked = refusal(RefusalKind::BookedMemory, 4 * GIB, 13 * GIB, 16 * GIB);
    assert_eq!(unjudged.memory_refusal(&a, shape(13 * GIB)), Some(booked));
    assert_eq!(unjudged.memory_refusal(&a, shape(12 * GIB)), None);
}

/// Asserts that the booked-memory refusal ignores judging: on the judged host of the previous test
/// a job adding 11 GiB is refused as booked memory by the flat bookings (6 GiB: the 4 GiB held and
/// the 2 GiB placement), and one adding 10 GiB is not, while the judged refusal of the same job
/// is a `memory-curve` one (12 GiB counted). Catches a booked-memory refusal that reads the
/// judged charge.
#[test]
fn the_booked_memory_refusal_reads_the_flat_bookings_whether_or_not_the_host_is_judged() {
    let a = host("a");
    let mut room = room_of(Some(10 * GIB));
    room.add(&a, shape(2 * GIB));
    let booked = refusal(RefusalKind::BookedMemory, 6 * GIB, 11 * GIB, 16 * GIB);
    assert_eq!(
        room.booked_memory_refusal(&a, shape(11 * GIB)),
        Some(booked)
    );
    assert_eq!(room.booked_memory_refusal(&a, shape(10 * GIB)), None);
    let judged = refusal(RefusalKind::MemoryCurve, 12 * GIB, 10 * GIB, 16 * GIB);
    assert_eq!(room.memory_refusal(&a, shape(10 * GIB)), Some(judged));
}

/// Asserts the saturation: a charge above `capacity + F` leaves the host no memory (0, not a
/// wrapped figure): `H` 100 GiB on a host with nothing booked holds it to 0, so a job with no
/// memory still fits and one byte does not, and the refusal counts the 100 GiB; and a charge of
/// the largest `u64` refuses a job that adds anything, counting it saturated at the top. Catches
/// a subtraction that wraps and a sum that overflows.
#[test]
fn a_charge_above_the_capacity_leaves_no_memory_and_never_wraps() {
    let a = host("a");
    let with = OpenHost {
        capacity: Some(capacity()),
        ..OpenHost::default()
    };
    let open = BTreeMap::from([(a.clone(), with)]);
    let mut room = Room::of(&open, &[]);
    room.judge_memory(&a, 100 * GIB);
    assert_eq!(room.capacity(&a).unwrap().memory_bytes, 0);
    assert!(room.fits(&a, shape(0)));
    assert!(!room.fits(&a, shape(1)));
    let expected = refusal(RefusalKind::MemoryCurve, 100 * GIB, 1, 16 * GIB);
    assert_eq!(room.memory_refusal(&a, shape(1)), Some(expected));
    room.judge_memory(&a, u64::MAX);
    assert_eq!(room.capacity(&a).unwrap().memory_bytes, 0);
    let expected = refusal(RefusalKind::MemoryCurve, u64::MAX, 1, 16 * GIB);
    assert_eq!(room.memory_refusal(&a, shape(1)), Some(expected));
}

/// Asserts that judging a host the room has no line of does nothing: host `b` has no capacity and
/// `c` is not listed, so neither is held to anything (a job of any size fits and is not refused)
/// and the judged host `a` is as it was. Catches a line made for a host with no capacity.
#[test]
fn judging_a_host_with_no_line_changes_nothing() {
    let mut room = room_of(Some(10 * GIB));
    let before = room.capacity(&host("a"));
    room.judge_memory(&host("b"), 100 * GIB);
    room.judge_memory(&host("c"), 100 * GIB);
    assert_eq!(room.capacity(&host("a")), before);
    for none in [host("b"), host("c")] {
        assert_eq!(room.capacity(&none), None);
        assert!(room.fits(&none, shape(1_000 * GIB)));
        assert_eq!(room.memory_refusal(&none, shape(1_000 * GIB)), None);
    }
}

/// Asserts that a whole-host booking has no memory refusal, on a judged host and on one not judged:
/// it books no memory, so neither the memory-curve nor the booked-memory refusal applies, even
/// with a charge far above the host's memory. Catches a whole host refused as memory.
#[test]
fn a_whole_host_booking_has_no_memory_refusal_on_a_judged_host() {
    let a = host("a");
    for judged in [None, Some(100 * GIB)] {
        let room = room_of(judged);
        assert_eq!(room.memory_refusal(&a, Booked::WholeHost), None);
        assert_eq!(room.booked_memory_refusal(&a, Booked::WholeHost), None);
    }
}
