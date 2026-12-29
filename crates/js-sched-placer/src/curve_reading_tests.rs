//! What a host's reading says in the terms of the host sum ([`super`]): what the scheduler holds
//! beyond the jobs, the reading itself, the share of a job it holds, and the host term.

use js_sched::LoadView;

use super::{
    charged, ended_in_reading, host_term, in_reading, leases_of, ran_in, ran_ms, reading_of,
};

/// A host charged by its bookings (`predicted` CPU of its leases, `left` the CPU the predicate
/// charges before a new lease, `vm` of VMs), whose newest window demanded `newest` millicores, all
/// of them busy (`None`: no window), `fallback` when its reading is not usable.
fn view(fallback: bool, (predicted, left, vm): (u64, u64, u64), newest: Option<u32>) -> LoadView {
    LoadView {
        fallback,
        measured_cpu_millis: newest,
        measured_newest_cpu_millis: newest,
        measured_newest_busy_cpu_millis: newest,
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

/// The cores of the hosts of these tests: 88 000 m.
const CORES: u64 = 88_000;

/// Asserts the reading is the newest window's and the VMs' CPU, and none when the host has no
/// usable reading or no window: 84 000 m busy with none waiting and 3000 m of VMs read 87 000 m; a
/// host in fallback and one with no newest window read none. Of a window 60 000 m busy and 90 000
/// m demanded on 88 cores, the 30 000 m waiting is beyond the 28 000 m idle by 2000 m: it reads
/// 62 000 m, and 65 000 m with the VMs. A view that gives the demand without the busy cores is
/// charged the demand whole. Catches the larger of two windows used in place of the newest, a
/// reading of a host the scheduler charges by its bookings, VMs left out, the whole demand charged
/// where cores stood idle, and a view without busy cores read as idle.
#[test]
fn the_reading_is_the_newest_window_and_the_vms_and_none_when_it_is_not_usable() {
    assert_eq!(
        reading_of(&view(false, (0, 0, 3_000), Some(84_000)), CORES),
        Some(87_000)
    );
    assert_eq!(reading_of(&view(false, (0, 0, 0), Some(0)), CORES), Some(0));
    assert_eq!(
        reading_of(&view(true, (0, 0, 0), Some(84_000)), CORES),
        None
    );
    assert_eq!(reading_of(&view(false, (0, 0, 0), None), CORES), None);
    let mut older = view(false, (0, 0, 0), None);
    older.measured_cpu_millis = Some(50_000);
    assert_eq!(
        reading_of(&older, CORES),
        None,
        "the older window is not the newest"
    );
    let mut waited = view(false, (0, 0, 3_000), Some(90_000));
    waited.measured_newest_busy_cpu_millis = Some(60_000);
    assert_eq!(reading_of(&waited, CORES), Some(65_000));
    waited.measured_newest_busy_cpu_millis = None;
    assert_eq!(
        reading_of(&waited, CORES),
        Some(93_000),
        "no busy cores said"
    );
}

/// Asserts what a window charges: the busy cores, and of the waiting only what is beyond the idle
/// cores. On 112 000 m: 60 000 m busy and 54 000 m waiting (52 000 m idle) is 62 000 m; 80 000 m
/// busy and 32 000 m waiting, exactly the idle cores, is 80 000 m; 56 000 m busy and 28 000 m
/// waiting, within them, is 56 000 m; none waiting is the busy cores; 112 000 m busy and 56 000 m
/// waiting (none idle) is 168 000 m, and 111 000 m busy and 55 500 m waiting is 165 500 m. Busy
/// cores above the host's (a reading over its cores) have none idle and charge the whole demand,
/// as does a host whose cores are not known (0). A demand below the busy cores adds nothing, and
/// the charge never passes the demand, up to the largest. Catches the waiting charged before the
/// idle cores are full, the idle cores subtracted from the busy ones, an idle count that wraps when
/// the busy cores pass the host's, and an overflow.
#[test]
fn a_window_charges_its_busy_cores_and_the_waiting_beyond_its_idle_cores() {
    let cores = 112_000;
    assert_eq!(charged(60_000, 114_000, cores), 62_000);
    assert_eq!(charged(80_000, 112_000, cores), 80_000);
    assert_eq!(charged(56_000, 84_000, cores), 56_000);
    assert_eq!(charged(100_000, 100_000, cores), 100_000);
    assert_eq!(charged(112_000, 168_000, cores), 168_000);
    assert_eq!(charged(111_000, 166_500, cores), 165_500);
    assert_eq!(
        charged(120_000, 150_000, cores),
        150_000,
        "busy above the cores"
    );
    assert_eq!(charged(60_000, 114_000, 0), 114_000, "cores not known");
    assert_eq!(charged(60_000, 50_000, cores), 60_000, "demand below busy");
    assert_eq!(charged(u64::MAX, u64::MAX, cores), u64::MAX);
    assert_eq!(
        charged(u64::MAX - 1, u64::MAX, 0),
        u64::MAX,
        "the largest demand"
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

/// Asserts the host term of a reading a job ran in is the reading less the jobs it holds less the
/// leases, signed in both directions and with no floor: 87 000 m read over 60 000 m held and 2000 m
/// leased is +25 000 m; 10 000 m read over 30 000 m held is -20 000 m; a reading equal to what is
/// held is 0; and the largest figures do not wrap. Catches a term held at 0 or at the larger of two
/// figures, and an overflow.
#[test]
fn the_host_term_is_the_reading_less_what_is_held_signed() {
    assert_eq!(host_term(87_000, 60_000, 2_000, true), 25_000);
    assert_eq!(host_term(10_000, 30_000, 0, true), -20_000);
    assert_eq!(host_term(5_000, 3_000, 2_000, true), 0);
    assert_eq!(
        host_term(0, u64::MAX, u64::MAX, true),
        -2 * i128::from(u64::MAX)
    );
    assert_eq!(host_term(u64::MAX, 0, 0, true), i128::from(u64::MAX));
}

/// Asserts the host term of a reading no job ran in is never above 0 and still below it: a host
/// with no job read at 1320 m of its own use has a term of 0, not +1320 m; one read at 500 m under
/// 2000 m of leases has -1500 m, as with a job in the reading; one read at exactly its leases has
/// 0; and the largest reading does not wrap. Catches the host's own use counted as a correction
/// when no job is running, which kept a job held to the host's cores off an idle host, and a
/// reading below the leases that no longer lowers the sum.
#[test]
fn the_host_term_of_a_reading_no_job_ran_in_is_never_above_0() {
    assert_eq!(host_term(1_320, 0, 0, false), 0);
    assert_eq!(host_term(500, 0, 2_000, false), -1_500);
    assert_eq!(host_term(2_000, 0, 2_000, false), 0);
    assert_eq!(host_term(u64::MAX, 0, 0, false), 0);
    assert_eq!(host_term(0, 0, u64::MAX, false), -i128::from(u64::MAX));
}

/// Asserts which jobs ran in the window `(opened, closed)`: one that started before it opened, as
/// it opened and inside it did; one that started as it closed, after it, or not at all did not;
/// and in a window that opened as it closed, a job that started then did. Catches a job that
/// started inside the window taken for none (its host's own use and its use dropped together),
/// and one that started when the window closed taken for one in it (the host's own use counted
/// beside it).
#[test]
fn a_job_ran_in_the_window_when_it_started_before_the_window_closed() {
    let window = (5_000, 10_000);
    assert!(ran_in(Some(0), window));
    assert!(ran_in(Some(5_000), window), "as the window opened");
    assert!(ran_in(Some(9_999), window));
    assert!(!ran_in(Some(10_000), window), "as the window closed");
    assert!(!ran_in(Some(12_000), window));
    assert!(!ran_in(None, window));
    assert!(ran_in(Some(7_000), (7_000, 7_000)), "a window of no length");
    assert!(!ran_in(Some(7_001), (7_000, 7_000)));
}

/// Asserts how much of a window `(opened, closed)` a job that ended ran in, and the share of its
/// mean the reading holds: the whole window for one that ran through it, also when its end was
/// recorded after the window closed; the part before its end or after its start for one that ended
/// or started inside it, both for one that did both; nothing for one that ended by the time it
/// opened or started once it closed; and nothing, with no division by zero, in a window of no
/// length. Catches an ended job subtracted for time it did not run in the window.
#[test]
fn an_ended_job_is_in_the_reading_by_the_part_of_the_window_it_ran() {
    let window = (5_000, 10_000);
    for (run, ms, held) in [
        ((0, 10_000), 5_000, 10_000),
        ((0, 12_000), 5_000, 10_000),
        ((0, 6_000), 1_000, 2_000),
        ((9_000, 12_000), 1_000, 2_000),
        ((6_000, 8_000), 2_000, 4_000),
        ((0, 5_000), 0, 0),
        ((10_000, 12_000), 0, 0),
    ] {
        assert_eq!(ran_ms(run, window), ms, "{run:?}");
        assert_eq!(ended_in_reading(10_000, run, window), held, "{run:?}");
    }
    assert_eq!(ended_in_reading(10_000, (0, 12_000), (7_000, 7_000)), 0);
}
