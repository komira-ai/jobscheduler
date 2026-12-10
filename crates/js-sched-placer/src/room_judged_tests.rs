//! What the room holds a host whose memory the walk judges slot by slot by its jobs' memory
//! charges ([`Room::judge_memory`]): its memory is left to the walk, so the room's own memory
//! tests (`fits`, `fits_without_cpu`, `capacity`, `memory_refusal`) no longer apply to it, while
//! every other axis does and the flat booked-memory refusal still reports the flat bookings. The
//! host of these tests offers 8 cores and 16 GiB of memory and books 1 core and 4 GiB flat.

use std::collections::BTreeMap;

use js_jobs::{Booked, Capacity};
use js_sched::{Refusal, RefusalKind};

use super::{OpenHost, Room};
use crate::engine::rig::host;

const GIB: u64 = 1 << 30;

/// A booking of 1000 m and `memory` bytes that names no disk.
fn shape(memory: u64) -> Booked {
    shape_of(1_000, memory)
}

/// A booking of `cpu_millis` and `memory` bytes that names no disk.
fn shape_of(cpu_millis: u64, memory: u64) -> Booked {
    Booked::Shape {
        cpu_millis,
        memory_bytes: memory,
        disk_bytes: 0,
        accelerators: 0,
        open_files: 0,
    }
}

/// What the host `a` can book: 8 cores, 16 GiB of memory and no disk.
fn capacity() -> Capacity {
    Capacity {
        cpu_millis: 8_000,
        memory_bytes: 16 * GIB,
        disk_bytes: 0,
        accelerators: 0,
        open_files: None,
    }
}

/// A room of host `a`, which has a capacity, and host `b`, which has none, with 1 core and 4 GiB
/// booked on `a` and its memory judged when `judged` is set.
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
        terms: None,
    }
}

/// Asserts that judging lifts a host's memory from the room's tests and nothing else: with 4 GiB
/// booked an unjudged host takes 12 GiB more and not a byte beyond; judged it takes a thousand
/// GiB in `fits` and in `fits_without_cpu`, while its CPU still counts (1 core booked of 8, so
/// 7000 m fit and 7001 m do not, and without CPU 7001 m fit). Catches a judged host still held to
/// its flat memory and a judged host with its other axes lifted too.
#[test]
fn judging_a_hosts_memory_lifts_its_memory_test_and_keeps_the_other_axes() {
    let a = host("a");
    let unjudged = room_of(false);
    assert!(unjudged.fits(&a, shape(12 * GIB)));
    assert!(!unjudged.fits(&a, shape(12 * GIB + 1)));
    assert!(!unjudged.fits_without_cpu(&a, shape(12 * GIB + 1)));
    let judged = room_of(true);
    assert!(judged.fits(&a, shape(1_000 * GIB)));
    assert!(judged.fits_without_cpu(&a, shape(1_000 * GIB)));
    assert!(judged.fits(&a, shape_of(7_000, GIB)));
    assert!(!judged.fits(&a, shape_of(7_001, GIB)));
    assert!(judged.fits_without_cpu(&a, shape_of(7_001, GIB)));
}

/// Asserts the capacity the room reports: the host's own for a host not judged, the same with its
/// memory lifted to the largest `u64` for one that is (every other axis its own), `None` for a
/// host with no capacity and for one the room does not list; and the memory a host can book stays
/// its own schedulable memory whether or not it is judged. Catches a judged host reported with its
/// own memory, an axis other than memory changed, and a host with no capacity given one.
#[test]
fn the_capacity_of_a_host_is_its_own_unless_its_memory_is_judged() {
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
    assert_eq!(unjudged.memory_capacity(&host("a")), Some(16 * GIB));
}

/// Asserts the memory refusal of the room: a host not judged with 4 GiB booked refuses a job
/// adding 13 GiB as booked memory (4 GiB counted, 13 GiB new, 16 GiB limit) and not one adding 12
/// GiB; the same host judged refuses neither, nor a job adding a thousand GiB, because the walk
/// refuses a judged host itself. Catches a judged host refused by the room's flat memory and an
/// unjudged host that is not.
#[test]
fn a_judged_host_is_not_refused_by_the_room_for_memory_and_an_unjudged_one_is() {
    let a = host("a");
    let unjudged = room_of(false);
    let booked = refusal(RefusalKind::BookedMemory, 4 * GIB, 13 * GIB, 16 * GIB);
    assert_eq!(unjudged.memory_refusal(&a, shape(13 * GIB)), Some(booked));
    assert_eq!(unjudged.memory_refusal(&a, shape(12 * GIB)), None);
    let judged = room_of(true);
    assert_eq!(judged.memory_refusal(&a, shape(13 * GIB)), None);
    assert_eq!(judged.memory_refusal(&a, shape(1_000 * GIB)), None);
}

/// Asserts that the booked-memory refusal ignores judging: on the judged host with a 2 GiB
/// placement added, a job adding 11 GiB is refused as booked memory by the flat bookings (6 GiB:
/// the 4 GiB held and the 2 GiB placement, 16 GiB limit), and one adding 10 GiB is not, while
/// `memory_refusal` of the same job is `None`. Catches a booked-memory refusal that is lifted with
/// the host's memory.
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
    assert_eq!(room.memory_refusal(&a, shape(11 * GIB)), None);
}

/// Asserts that a judged host stays lifted as placements are added: after 100 GiB of flat
/// bookings (far above its 16 GiB) a job of a thousand GiB still fits and has no memory refusal,
/// the capacity still reports the largest `u64`, and the booked-memory refusal counts the 104 GiB
/// held. Catches a lift that a placement undoes and a sum that wraps.
#[test]
fn a_judged_host_stays_lifted_however_much_is_booked_on_it() {
    let a = host("a");
    let mut room = room_of(true);
    room.add(&a, shape(100 * GIB));
    assert!(room.fits(&a, shape(1_000 * GIB)));
    assert_eq!(room.memory_refusal(&a, shape(1_000 * GIB)), None);
    assert_eq!(room.capacity(&a).unwrap().memory_bytes, u64::MAX);
    let expected = refusal(RefusalKind::BookedMemory, 104 * GIB, 1, 16 * GIB);
    assert_eq!(room.booked_memory_refusal(&a, shape(1)), Some(expected));
}

/// Asserts that judging a host the room has no line of does nothing: host `b` has no capacity and
/// `c` is not listed, so neither is held to anything (a job of any size fits and is not refused)
/// and the judged host `a` is as it was. Catches a line made for a host with no capacity.
#[test]
fn judging_a_host_with_no_line_changes_nothing() {
    let mut room = room_of(true);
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

/// Asserts that a whole-host booking has no memory refusal, on a judged host and on one not judged:
/// it books no memory, so neither the memory nor the booked-memory refusal applies. Catches a whole
/// host refused as memory.
#[test]
fn a_whole_host_booking_has_no_memory_refusal_on_a_judged_host() {
    let a = host("a");
    for judged in [false, true] {
        let room = room_of(judged);
        assert_eq!(room.memory_refusal(&a, Booked::WholeHost), None);
        assert_eq!(room.booked_memory_refusal(&a, Booked::WholeHost), None);
    }
}
