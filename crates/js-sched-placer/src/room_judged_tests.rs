//! What the room holds a host whose memory the walk judges by its jobs' memory curves to
//! ([`Room::judge_memory`]): every axis but its memory, which the walk tests slot by slot itself,
//! and no memory refusal of its own. The host of these tests offers 8 cores and 16 GiB of memory
//! and books 4 GiB flat when judged.

use std::collections::BTreeMap;

use js_jobs::{Booked, Capacity};
use js_sched::{Refusal, RefusalKind};

use super::{OpenHost, Room};
use crate::engine::rig::host;

const GIB: u64 = 1 << 30;

/// A booking of `cpu_millis` and `memory` bytes that names no disk.
fn sized(cpu_millis: u64, memory: u64) -> Booked {
    Booked::Shape {
        cpu_millis,
        memory_bytes: memory,
        disk_bytes: 0,
        accelerators: 0,
    }
}

/// A booking of 1000 m and `memory` bytes that names no disk.
fn shape(memory: u64) -> Booked {
    sized(1_000, memory)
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
/// `a`, its memory judged by the walk when `judged`.
fn room_of(judged: bool) -> Room {
    let with = OpenHost {
        capacity: Some(capacity()),
        ..OpenHost::default()
    };
    let open = BTreeMap::from([(host("a"), with), (host("b"), OpenHost::default())]);
    let mut room = Room::of(&open, &[]);
    room.add(&host("a"), shape(4 * GIB));
    if judged {
        room.judge_memory(&host("a"));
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

/// Asserts that judging leaves the host's memory to the walk and holds every other axis: unjudged,
/// the host takes 12 GiB more and not a byte past it; judged, it takes 100 GiB by `fits` and by
/// `fits_without_cpu`, and still so after a placement the walk adds, while its 8 cores (6 left
/// after the two bookings' cores) take a booking of 6000 m and refuse one of 6001 m by `fits`.
/// Catches a judged host held to its memory, and one whose other axes are lifted with it.
#[test]
fn judging_a_hosts_memory_leaves_its_memory_to_the_walk_and_holds_the_rest() {
    let a = host("a");
    let unjudged = room_of(false);
    assert!(unjudged.fits(&a, shape(12 * GIB)));
    assert!(!unjudged.fits(&a, shape(12 * GIB + 1)));
    let mut room = room_of(true);
    assert!(room.fits(&a, shape(100 * GIB)));
    assert!(room.fits_without_cpu(&a, shape(100 * GIB)));
    room.add(&a, shape(30 * GIB));
    assert!(room.fits(&a, shape(100 * GIB)));
    assert!(room.fits(&a, sized(6_000, 0)));
    assert!(!room.fits(&a, sized(6_001, 0)));
}

/// Asserts the capacity the room reports, which the store is handed: the host's own for a host
/// not judged, no memory bound (every other axis its own) for one that is, `None` for a host with
/// no capacity and for one the room does not list; and the memory a host can book stays its own
/// schedulable memory. Catches a judged host's store test left on its memory, an axis other than
/// memory changed, and a host with no capacity given one.
#[test]
fn the_capacity_of_a_judged_host_has_no_memory_bound() {
    let unjudged = room_of(false);
    assert_eq!(unjudged.capacity(&host("a")), Some(capacity()));
    let judged = room_of(true);
    let expected = Capacity {
        memory_bytes: u64::MAX,
        ..capacity()
    };
    assert_eq!(judged.capacity(&host("a")), Some(expected));
    assert_eq!(judged.capacity(&host("b")), None);
    assert_eq!(judged.capacity(&host("c")), None);
    assert_eq!(judged.memory_capacity(&host("a")), Some(16 * GIB));
}

/// Asserts that a judged host gives no memory refusal of its own, however much a job adds (the
/// walk refuses it by curve), while a host not judged gives a booked-memory refusal of its flat
/// bookings (4 GiB counted) past its 16 GiB. Catches a judged host refused by its flat bookings.
#[test]
fn a_judged_host_is_not_refused_by_memory_in_the_room() {
    let a = host("a");
    let room = room_of(true);
    assert_eq!(room.memory_refusal(&a, shape(100 * GIB)), None);
    let unjudged = room_of(false);
    let booked = refusal(RefusalKind::BookedMemory, 4 * GIB, 13 * GIB, 16 * GIB);
    assert_eq!(unjudged.memory_refusal(&a, shape(13 * GIB)), Some(booked));
    assert_eq!(unjudged.memory_refusal(&a, shape(12 * GIB)), None);
}

/// Asserts that the booked-memory refusal, which the memory shadow reads, ignores judging: on the
/// judged host with a 2 GiB placement added a job adding 11 GiB is refused as booked memory by the
/// flat bookings (6 GiB: the 4 GiB held and the 2 GiB placement), and one adding 10 GiB is not.
/// Catches a booked-memory refusal that judging turns off.
#[test]
fn the_booked_memory_refusal_reads_the_flat_bookings_whether_or_not_the_host_is_judged() {
    let a = host("a");
    let mut room = room_of(true);
    room.add(&a, shape(2 * GIB));
    let booked = refusal(RefusalKind::BookedMemory, 6 * GIB, 11 * GIB, 16 * GIB);
    assert_eq!(
        room.booked_memory_refusal(&a, shape(11 * GIB)),
        Some(booked)
    );
    assert_eq!(room.booked_memory_refusal(&a, shape(10 * GIB)), None);
}

/// Asserts that judging a host the room has no line of does nothing: host `b` has no capacity and
/// `c` is not listed, so neither is held to anything (a job of any size fits and is not refused)
/// and host `a` is as it was. Catches a line made for a host with no capacity.
#[test]
fn judging_a_host_with_no_line_changes_nothing() {
    let mut room = room_of(false);
    let before = room.capacity(&host("a"));
    room.judge_memory(&host("b"));
    room.judge_memory(&host("c"));
    assert_eq!(room.capacity(&host("a")), before);
    for none in [host("b"), host("c")] {
        assert_eq!(room.capacity(&none), None);
        assert!(room.fits(&none, shape(1_000 * GIB)));
        assert_eq!(room.memory_refusal(&none, shape(1_000 * GIB)), None);
    }
}

/// Asserts that a whole-host booking has no memory refusal, on a judged host and on one not
/// judged: it books no memory. Catches a whole host refused as memory.
#[test]
fn a_whole_host_booking_has_no_memory_refusal_on_a_judged_host() {
    let a = host("a");
    for judged in [false, true] {
        let room = room_of(judged);
        assert_eq!(room.memory_refusal(&a, Booked::WholeHost), None);
        assert_eq!(room.booked_memory_refusal(&a, Booked::WholeHost), None);
    }
}
