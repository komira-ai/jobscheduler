//! Tests of the job, allocation, mark and dispatch records.

use super::*;

const ALL_STATES: [JobState; 12] = [
    JobState::Queued,
    JobState::Placed,
    JobState::Starting,
    JobState::Running,
    JobState::Succeeded,
    JobState::Failed,
    JobState::Cancelled,
    JobState::Lost,
    JobState::FailedToStart(StartFailure::NoCapacity),
    JobState::FailedToStart(StartFailure::StartTimeout),
    JobState::FailedToStart(StartFailure::ExclusiveNotReady),
    JobState::FailedToStart(StartFailure::AgentRefused),
];

// Catches any move the design does not name (out of an ended state, back to queued or
// placed, a start failure from the wrong state) and any move it names that is refused:
// the whole table of pairs is compared with the list of legal moves.
#[test]
fn the_legal_moves_are_exactly_the_designs() {
    use JobState::*;
    use StartFailure::*;
    let live = [Queued, Placed, Starting, Running];
    let mut legal = vec![
        (Placed, Starting),
        (Starting, Running),
        (Running, Succeeded),
        (Running, Failed),
        (Queued, FailedToStart(NoCapacity)),
        (Placed, FailedToStart(StartTimeout)),
        (Starting, FailedToStart(StartTimeout)),
        (Placed, FailedToStart(AgentRefused)),
        (Starting, FailedToStart(AgentRefused)),
        (Placed, FailedToStart(ExclusiveNotReady)),
    ];
    for from in live {
        legal.push((from, Cancelled));
        legal.push((from, Lost));
    }
    for from in ALL_STATES {
        for to in ALL_STATES {
            assert_eq!(
                may_move(from, to),
                legal.contains(&(from, to)),
                "{from:?} -> {to:?}"
            );
        }
    }
}

// Catches files digested twice (a digest replaced by the digest of its own bytes) and a
// digest that is not the SHA-256 of the contents: digesting is done once and stays done.
#[test]
fn files_are_digested_once() {
    let contents = JobFiles::Contents(BTreeMap::from([("a".to_owned(), b"abc".to_vec())]));
    let digested = contents.clone().digested();
    // SHA-256 of "abc", from FIPS 180-2, appendix B.1.
    let abc = [
        0xba, 0x78, 0x16, 0xbf, 0x8f, 0x01, 0xcf, 0xea, 0x41, 0x41, 0x40, 0xde, 0x5d, 0xae, 0x22,
        0x23, 0xb0, 0x03, 0x61, 0xa3, 0x96, 0x17, 0x7a, 0x9c, 0xb4, 0x10, 0xff, 0x61, 0xf2, 0x00,
        0x15, 0xad,
    ];
    assert_eq!(
        digested,
        JobFiles::Digests(BTreeMap::from([(
            "a".to_owned(),
            FileDigest::from_bytes(abc)
        )]))
    );
    assert_eq!(digested.clone().digested(), digested);
    assert_eq!(contents.contents().map(BTreeMap::len), Some(1));
    assert_eq!(digested.contents(), None);
    assert_eq!(digested.names(), ["a"]);
}

// Catches an ended state read as live (it could then move again) or a live one read as
// ended (its allocation would be released while it runs).
#[test]
fn only_the_end_states_are_ended() {
    let ended: Vec<JobState> = ALL_STATES.into_iter().filter(|s| s.is_ended()).collect();
    assert_eq!(ended, ALL_STATES[4..].to_vec());
}

// Catches a sum that drops a dimension, counts a whole host as a share, or wraps on
// overflow instead of saying so.
#[test]
fn a_booking_sums_each_dimension_and_refuses_to_overflow() {
    let shape = Booked::Shape {
        cpu_millis: 1,
        memory_bytes: 2,
        disk_bytes: 3,
        accelerators: 4,
        open_files: 0,
    };
    let sum = HostBooking::default()
        .plus(&shape)
        .and_then(|sum| sum.plus(&shape))
        .and_then(|sum| sum.plus(&Booked::WholeHost));
    assert_eq!(
        sum,
        Some(HostBooking {
            cpu_millis: 2,
            memory_bytes: 4,
            disk_bytes: 6,
            accelerators: 8,
            whole_host: true,
            allocations: 3,
            open_files: 0,
        })
    );
    // Each dimension on its own: the largest sum is answered, one more is refused, with
    // every other dimension small.
    let one = |dimension: usize, count: u64| {
        let mut counts = [1u64; 4];
        counts[dimension] = count;
        let [cpu_millis, memory_bytes, disk_bytes, accelerators] = counts;
        Booked::Shape {
            cpu_millis,
            memory_bytes,
            disk_bytes,
            accelerators,
            open_files: 0,
        }
    };
    for dimension in 0..4 {
        let start = HostBooking::default()
            .plus(&one(dimension, u64::MAX - 1))
            .expect("one booking fits");
        let largest = start
            .plus(&one(dimension, 1))
            .expect("the largest sum fits");
        let counts = [
            largest.cpu_millis,
            largest.memory_bytes,
            largest.disk_bytes,
            largest.accelerators,
        ];
        let mut want = [2u64; 4];
        want[dimension] = u64::MAX;
        assert_eq!(counts, want, "dimension {dimension}");
        assert_eq!(
            largest.plus(&one(dimension, 1)),
            None,
            "dimension {dimension}"
        );
    }
    let counted_out = HostBooking {
        allocations: u64::MAX,
        ..HostBooking::default()
    };
    assert_eq!(counted_out.plus(&Booked::WholeHost), None);
}

/// Asserts the room a host of a capacity has for a booking: a share needs every axis within
/// the capacity and no whole-host booking beside it, a whole host needs nothing live on the
/// host, and a sum that overflows is no room. It catches an axis left out of the check, a
/// whole host booked beside a share, and a wrapped sum read as small.
#[test]
fn a_capacity_has_room_for_a_booking_only_when_every_axis_fits() {
    let capacity = Capacity {
        cpu_millis: 4000,
        memory_bytes: 8,
        disk_bytes: 8,
        accelerators: 2,
        open_files: None,
    };
    let share = |cpu_millis, memory_bytes, disk_bytes, accelerators| Booked::Shape {
        cpu_millis,
        memory_bytes,
        disk_bytes,
        accelerators,
        open_files: 0,
    };
    let held = |cpu_millis, memory_bytes, disk_bytes, accelerators, whole_host| HostBooking {
        cpu_millis,
        memory_bytes,
        disk_bytes,
        accelerators,
        whole_host,
        allocations: 1,
        open_files: 0,
    };
    let empty = HostBooking::default();
    assert!(
        capacity.has_room(&empty, &share(4000, 8, 8, 2)),
        "all of it fits an empty host"
    );
    assert!(capacity.has_room(&empty, &Booked::WholeHost));
    let some = held(2000, 4, 4, 1, false);
    assert!(
        capacity.has_room(&some, &share(2000, 4, 4, 1)),
        "the rest fits"
    );
    for (axis, over) in [
        ("cpu", share(2001, 4, 4, 1)),
        ("memory", share(2000, 5, 4, 1)),
        ("disk", share(2000, 4, 5, 1)),
        ("accelerators", share(2000, 4, 4, 2)),
    ] {
        assert!(!capacity.has_room(&some, &over), "{axis} is over");
    }
    assert!(
        !capacity.has_room(&some, &Booked::WholeHost),
        "a whole host beside a share"
    );
    assert!(
        !capacity.has_room(&held(0, 0, 0, 0, true), &share(1, 0, 0, 0)),
        "a share beside a whole host"
    );
    assert!(
        !capacity.has_room(&held(u64::MAX, 0, 0, 0, false), &share(1, 0, 0, 0)),
        "a sum that overflows is no room"
    );
}

/// Asserts, over every mix of layers, mounts and host ports, each with and without a VM, which
/// host key a job's start needs: `layered-rootfs` for layers, host ports, or a container job's
/// mounts, and `vm-mounts` for a VM job's mounts alone, so a VM job with mounts and a host
/// port needs both and a VM job with none needs neither. Catches a VM job's mounts sent only
/// to a host with a container runtime's layered root, and the key asked of a VM job that names
/// no mount.
#[test]
fn a_vm_job_s_mounts_need_vm_mounts_and_every_other_root_field_a_layered_root() {
    let image = js_types::VmImage::of("guest", &"c".repeat(64)).expect("an image");
    for vm in [false, true] {
        for named in 0..8_u8 {
            let (layers, mounts, ports) = (named & 1 != 0, named & 2 != 0, named & 4 != 0);
            let mut spec = crate::suite::full_spec();
            if !layers {
                spec.layers.clear();
            }
            if !mounts {
                spec.mounts.clear();
            }
            if !ports {
                spec.host_ports.clear();
            }
            spec.vm = vm.then(|| VmJob {
                image: image.clone(),
                outputs: Vec::new(),
            });
            let case = format!("vm {vm} layers {layers} mounts {mounts} ports {ports}");
            let layered = layers | ports | (mounts & !vm);
            assert_eq!(spec.uses_layered_rootfs(), layered, "{case}");
            assert_eq!(spec.uses_vm_mounts(), mounts & vm, "{case}");
        }
    }
}

/// Asserts the open-file axis of a host's room: on a host with an open-file budget a share
/// whose charge fits what its live allocations are charged has room, and one a file over it
/// has none; a host with no budget has room whatever the charge; and a sum adds the charges and
/// refuses one that overflows. It catches a budget left out of the check, a host without a table
/// read as a table of zero, and a wrapped sum of charges read as small.
#[test]
fn open_files_are_held_to_a_budget_only_on_a_host_that_has_one() {
    let files = |open_files| Booked::Shape {
        cpu_millis: 1,
        memory_bytes: 1,
        disk_bytes: 0,
        accelerators: 0,
        open_files,
    };
    let budgeted = Capacity {
        cpu_millis: u64::MAX,
        memory_bytes: u64::MAX,
        disk_bytes: u64::MAX,
        accelerators: u64::MAX,
        open_files: Some(245_760),
    };
    let held = HostBooking::default()
        .plus(&files(245_760 - 16_384))
        .expect("no overflow");
    assert_eq!(held.open_files, 245_760 - 16_384);
    assert!(budgeted.has_room(&held, &files(16_384)));
    assert!(!budgeted.has_room(&held, &files(16_385)));
    assert!(!budgeted.has_room(&held, &files(u64::MAX)));
    let untabled = Capacity {
        open_files: None,
        ..budgeted
    };
    assert!(untabled.has_room(&held, &files(u64::MAX)));
    assert_eq!(held.plus(&files(u64::MAX)), None);
}
