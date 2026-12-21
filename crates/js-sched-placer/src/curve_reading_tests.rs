//! What a host's reading says in the terms of the host sum ([`super`]): what the scheduler holds
//! beyond the jobs, the reading itself, the share of a job it holds, and the host term.

use js_sched::LoadView;

use super::{host_term, in_reading, leases_of, reading_of};

/// A host charged by its bookings (`predicted` CPU of its leases, `left` the CPU the predicate
/// charges before a new lease, `vm` of VMs), whose newest window demanded `newest` millicores
/// (`None`: no window), `fallback` when its reading is not usable.
fn view(fallback: bool, (predicted, left, vm): (u64, u64, u64), newest: Option<u32>) -> LoadView {
    LoadView {
        fallback,
        measured_cpu_millis: newest,
        measured_newest_cpu_millis: newest,
        measured_busy_cpu_millis: newest,
        working_set_bytes: None,
        left_cpu_millis: left,
        left_memory_bytes: 0,
        predicted_cpu_millis: predicted,
        uncovered_cpu_millis: 0,
        predicted_memory_bytes: 0,
        uncovered_memory_bytes: 0,
        vm_cpu_millis: vm,
        vm_memory_bytes: 0,
        cold_this_window: 0,
        implausible_lease_cpu: false,
        implausible_idle: false,
        unchecked_usec: 0,
    }
}

/// Asserts what the scheduler holds beyond the jobs is its leases and VMs less the jobs' flat
/// numbers, at least 0, and the same for a host in fallback: 12 000 m of leases and 3000 m of VMs
/// under jobs booked 10 000 m flat is 5000 m; jobs booked more than that is 0 (saturating, never
/// negative); a host in fallback that the scheduler charges 20 000 m before a new lease (a floor
/// on each lease, not booked CPU) holds 5000 m all the same, as with less charged. Catches a lease
/// count that drops the VMs, one that goes below 0, and a fallback host charged the scheduler's
/// floor on top of the jobs' terms, which hold their bookings already.
#[test]
fn what_the_scheduler_holds_beyond_the_jobs_is_its_leases_and_vms_less_their_flat_numbers() {
    let read = view(false, (12_000, 0, 3_000), Some(1));
    assert_eq!(leases_of(&read, 10_000), 5_000);
    assert_eq!(leases_of(&read, 15_000), 0);
    assert_eq!(leases_of(&read, 40_000), 0, "saturating");
    let fallback = view(true, (12_000, 20_000, 3_000), None);
    assert_eq!(leases_of(&fallback, 10_000), 5_000);
    let low = view(true, (12_000, 9_000, 3_000), None);
    assert_eq!(leases_of(&low, 10_000), 5_000);
}

/// Asserts the reading is the newest window's demand and the VMs' CPU, and none when the host has
/// no usable reading or no window: 84 000 m demanded and 3000 m of VMs read 87 000 m; a host in
/// fallback and one with no newest window read none. Catches the larger of two windows used in
/// place of the newest, a reading of a host the scheduler charges by its bookings, and VMs left
/// out.
#[test]
fn the_reading_is_the_newest_window_and_the_vms_and_none_when_it_is_not_usable() {
    assert_eq!(
        reading_of(&view(false, (0, 0, 3_000), Some(84_000))),
        Some(87_000)
    );
    assert_eq!(reading_of(&view(false, (0, 0, 0), Some(0))), Some(0));
    assert_eq!(reading_of(&view(true, (0, 0, 0), Some(84_000))), None);
    assert_eq!(reading_of(&view(false, (0, 0, 0), None)), None);
    let mut older = view(false, (0, 0, 0), None);
    older.measured_cpu_millis = Some(50_000);
    assert_eq!(
        reading_of(&older),
        None,
        "the older window is not the newest"
    );
}

/// Asserts the share of a job's predicted figure the reading of the window `(opened, closed)` holds:
/// all of it when the job started by the time the window opened (at the opening itself, or
/// before); the share of the window it ran when it started inside it (1/5 of 10 000 m for 1 s of a
/// 5 s window, 2000 m; 4/5 for 4 s); none when it started when the window closed, or after it,
/// or is not started. Catches a job subtracted in full from a window it was only in for a part
/// (the reading counted twice), and one not subtracted at all (the jobs' use missing from the sum).
#[test]
fn a_job_is_in_the_reading_by_the_share_of_the_window_it_ran() {
    let window = (5_000, 10_000);
    let held = |started| in_reading(10_000, started, window);
    assert_eq!(held(Some(0)), 10_000);
    assert_eq!(held(Some(5_000)), 10_000, "started as the window opened");
    assert_eq!(held(Some(5_001)), 9_998);
    assert_eq!(held(Some(6_000)), 8_000);
    assert_eq!(held(Some(9_000)), 2_000);
    assert_eq!(held(Some(9_999)), 2);
    assert_eq!(held(Some(10_000)), 0, "started as the window closed");
    assert_eq!(held(Some(12_000)), 0);
    assert_eq!(held(None), 0);
    assert_eq!(in_reading(u64::MAX, Some(6_000), window), u64::MAX / 5 * 4);
}

/// Asserts the host term is the reading less the jobs it holds less the leases, signed in both
/// directions and with no floor: 87 000 m read over 60 000 m held and 2000 m leased is +25 000 m;
/// 10 000 m read over 30 000 m held is -20 000 m; a reading equal to what is held is 0; and the
/// largest figures do not wrap. Catches a term held at 0 or at the larger of two figures, and
/// an overflow.
#[test]
fn the_host_term_is_the_reading_less_what_is_held_signed() {
    assert_eq!(host_term(87_000, 60_000, 2_000), 25_000);
    assert_eq!(host_term(10_000, 30_000, 0), -20_000);
    assert_eq!(host_term(5_000, 3_000, 2_000), 0);
    assert_eq!(host_term(0, u64::MAX, u64::MAX), -2 * i128::from(u64::MAX));
    assert_eq!(host_term(u64::MAX, 0, 0), i128::from(u64::MAX));
}
