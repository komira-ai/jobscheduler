# Ported from crates/js-sched-placer/src/curve_reading_tests.rs
#
# All seven tests of that file are ported. The Rust window tuple `(opened, closed)` and the run
# tuple `(started, ended)` are separate `UInt64` arguments, as the contract fixes, and the
# tuple `(predicted, left, vm)` of the test helper `view` is three `UInt64` arguments of `_view`.

from std.testing import assert_equal, assert_false, assert_true

from js_placer.curve_reading import (
    ended_in_reading,
    host_term,
    in_reading,
    leases_of,
    ran_in,
    ran_ms,
    reading_of,
)
from js_sched import LoadView


def _view(fallback: Bool, predicted: UInt64, left: UInt64, vm: UInt64, newest: Optional[UInt32]) -> LoadView:
    """A host charged by its bookings (`predicted` CPU of its leases, `left` the CPU the predicate
    charges before a new lease, `vm` of VMs), whose newest window demanded `newest` millicores
    (`None`: no window), `fallback` when its reading is not usable."""
    return LoadView(
        fallback=fallback,
        measured_cpu_millis=newest,
        measured_newest_cpu_millis=newest,
        measured_busy_cpu_millis=newest,
        working_set_bytes=None,
        left_cpu_millis=left,
        left_memory_bytes=0,
        predicted_cpu_millis=predicted,
        uncovered_cpu_millis=0,
        predicted_memory_bytes=0,
        uncovered_memory_bytes=0,
        vm_cpu_millis=vm,
        vm_memory_bytes=0,
        cold_this_window=0,
        implausible_lease_cpu=False,
        implausible_idle=False,
        unchecked_usec=0,
    )


# Asserts what the scheduler holds beyond the jobs is its leases and VMs less the jobs' flat
# numbers, at least 0, and the same for a host in fallback: 12 000 m of leases and 3000 m of VMs
# under jobs booked 10 000 m flat is 5000 m; jobs booked more than that is 0 (saturating, never
# negative); a host in fallback that the scheduler charges 20 000 m before a new lease (a floor
# on each lease, not booked CPU) holds 5000 m all the same, as with less charged. Catches a lease
# count that drops the VMs, one that goes below 0, and a fallback host charged the scheduler's
# floor on top of the jobs' terms, which hold their bookings already.
def test_what_the_scheduler_holds_beyond_the_jobs_is_its_leases_and_vms_less_their_flat_numbers() raises:
    var read = _view(False, 12_000, 0, 3_000, Optional[UInt32](1))
    assert_equal(leases_of(read, 10_000), UInt64(5_000))
    assert_equal(leases_of(read, 15_000), UInt64(0))
    assert_equal(leases_of(read, 40_000), UInt64(0), "saturating")
    var fallback = _view(True, 12_000, 20_000, 3_000, None)
    assert_equal(leases_of(fallback, 10_000), UInt64(5_000))
    var low = _view(True, 12_000, 9_000, 3_000, None)
    assert_equal(leases_of(low, 10_000), UInt64(5_000))


# Asserts the reading is the newest window's demand and the VMs' CPU, and none when the host has
# no usable reading or no window: 84 000 m demanded and 3000 m of VMs read 87 000 m; a host in
# fallback and one with no newest window read none. Catches the larger of two windows used in
# place of the newest, a reading of a host the scheduler charges by its bookings, and VMs left
# out.
def test_the_reading_is_the_newest_window_and_the_vms_and_none_when_it_is_not_usable() raises:
    var newest = reading_of(_view(False, 0, 0, 3_000, Optional[UInt32](84_000)))
    assert_true(Bool(newest))
    assert_equal(newest.value(), UInt64(87_000))
    var zero = reading_of(_view(False, 0, 0, 0, Optional[UInt32](0)))
    assert_true(Bool(zero))
    assert_equal(zero.value(), UInt64(0))
    assert_false(Bool(reading_of(_view(True, 0, 0, 0, Optional[UInt32](84_000)))))
    assert_false(Bool(reading_of(_view(False, 0, 0, 0, None))))
    var older = _view(False, 0, 0, 0, None)
    older.measured_cpu_millis = Optional[UInt32](50_000)
    assert_false(Bool(reading_of(older)), "the older window is not the newest")


def _held(started: Optional[UInt64]) -> UInt64:
    """The share of a predicted 10 000 m the window (5000, 10000) holds of a job that started at `started`."""
    return in_reading(10_000, started, 5_000, 10_000)


# Asserts the share of a job's predicted figure the reading of the window `(opened, closed)` holds:
# all of it when the job started by the time the window opened (at the opening itself, or
# before); the share of the window it ran when it started inside it (1/5 of 10 000 m for 1 s of a
# 5 s window, 2000 m; 4/5 for 4 s); none when it started when the window closed, or after it,
# or is not started. Catches a job subtracted in full from a window it was only in for a part
# (the reading counted twice), and one not subtracted at all (the jobs' use missing from the sum).
def test_a_job_is_in_the_reading_by_the_share_of_the_window_it_ran() raises:
    assert_equal(_held(Optional[UInt64](0)), UInt64(10_000))
    assert_equal(_held(Optional[UInt64](5_000)), UInt64(10_000), "started as the window opened")
    assert_equal(_held(Optional[UInt64](5_001)), UInt64(9_998))
    assert_equal(_held(Optional[UInt64](6_000)), UInt64(8_000))
    assert_equal(_held(Optional[UInt64](9_000)), UInt64(2_000))
    assert_equal(_held(Optional[UInt64](9_999)), UInt64(2))
    assert_equal(_held(Optional[UInt64](10_000)), UInt64(0), "started as the window closed")
    assert_equal(_held(Optional[UInt64](12_000)), UInt64(0))
    assert_equal(_held(None), UInt64(0))
    assert_equal(
        in_reading(UInt64.MAX, Optional[UInt64](6_000), 5_000, 10_000),
        UInt64.MAX // 5 * 4,
    )


# Asserts the host term of a reading a job ran in is the reading less the jobs it holds less the
# leases, signed in both directions and with no floor: 87 000 m read over 60 000 m held and 2000 m
# leased is +25 000 m; 10 000 m read over 30 000 m held is -20 000 m; a reading equal to what is
# held is 0; and the largest figures do not wrap. Catches a term held at 0 or at the larger of two
# figures, and an overflow.
def test_the_host_term_is_the_reading_less_what_is_held_signed() raises:
    assert_equal(host_term(87_000, 60_000, 2_000, True), Int128(25_000))
    assert_equal(host_term(10_000, 30_000, 0, True), Int128(-20_000))
    assert_equal(host_term(5_000, 3_000, 2_000, True), Int128(0))
    assert_equal(
        host_term(0, UInt64.MAX, UInt64.MAX, True),
        Int128(-2) * Int128(UInt64.MAX),
    )
    assert_equal(host_term(UInt64.MAX, 0, 0, True), Int128(UInt64.MAX))


# Asserts the host term of a reading no job ran in is never above 0 and still below it: a host
# with no job read at 1320 m of its own use has a term of 0, not +1320 m; one read at 500 m under
# 2000 m of leases has -1500 m, as with a job in the reading; one read at exactly its leases has
# 0; and the largest reading does not wrap. Catches the host's own use counted as a correction
# when no job is running, which kept a job held to the host's cores off an idle host, and a
# reading below the leases that no longer lowers the sum.
def test_the_host_term_of_a_reading_no_job_ran_in_is_never_above_0() raises:
    assert_equal(host_term(1_320, 0, 0, False), Int128(0))
    assert_equal(host_term(500, 0, 2_000, False), Int128(-1_500))
    assert_equal(host_term(2_000, 0, 2_000, False), Int128(0))
    assert_equal(host_term(UInt64.MAX, 0, 0, False), Int128(0))
    assert_equal(host_term(0, 0, UInt64.MAX, False), -Int128(UInt64.MAX))


# Asserts which jobs ran in the window `(opened, closed)`: one that started before it opened, as
# it opened and inside it did; one that started as it closed, after it, or not at all did not;
# and in a window that opened as it closed, a job that started then did. Catches a job that
# started inside the window taken for none (its host's own use and its use dropped together),
# and one that started when the window closed taken for one in it (the host's own use counted
# beside it).
def test_a_job_ran_in_the_window_when_it_started_before_the_window_closed() raises:
    assert_true(ran_in(Optional[UInt64](0), 5_000, 10_000))
    assert_true(ran_in(Optional[UInt64](5_000), 5_000, 10_000), "as the window opened")
    assert_true(ran_in(Optional[UInt64](9_999), 5_000, 10_000))
    assert_false(ran_in(Optional[UInt64](10_000), 5_000, 10_000), "as the window closed")
    assert_false(ran_in(Optional[UInt64](12_000), 5_000, 10_000))
    assert_false(ran_in(None, 5_000, 10_000))
    assert_true(ran_in(Optional[UInt64](7_000), 7_000, 7_000), "a window of no length")
    assert_false(ran_in(Optional[UInt64](7_001), 7_000, 7_000))


def _checked(started: UInt64, ended: UInt64, ms: UInt64, held: UInt64) raises:
    """One run `(started, ended)` of the window (5000, 10000): it ran `ms` in it and the reading holds `held` of its mean 10 000."""
    var run = "(" + String(started) + ", " + String(ended) + ")"
    assert_equal(ran_ms(started, ended, 5_000, 10_000), ms, run)
    assert_equal(ended_in_reading(10_000, started, ended, 5_000, 10_000), held, run)


# Asserts how much of a window `(opened, closed)` a job that ended ran in, and the share of its
# mean the reading holds: the whole window for one that ran through it, also when its end was
# recorded after the window closed; the part before its end or after its start for one that ended
# or started inside it, both for one that did both; nothing for one that ended by the time it
# opened or started once it closed; and nothing, with no division by zero, in a window of no
# length. Catches an ended job subtracted for time it did not run in the window.
def test_an_ended_job_is_in_the_reading_by_the_part_of_the_window_it_ran() raises:
    _checked(0, 10_000, 5_000, 10_000)
    _checked(0, 12_000, 5_000, 10_000)
    _checked(0, 6_000, 1_000, 2_000)
    _checked(9_000, 12_000, 1_000, 2_000)
    _checked(6_000, 8_000, 2_000, 4_000)
    _checked(0, 5_000, 0, 0)
    _checked(10_000, 12_000, 0, 0)
    assert_equal(ended_in_reading(10_000, 0, 12_000, 7_000, 7_000), UInt64(0))


def main() raises:
    test_what_the_scheduler_holds_beyond_the_jobs_is_its_leases_and_vms_less_their_flat_numbers()
    test_the_reading_is_the_newest_window_and_the_vms_and_none_when_it_is_not_usable()
    test_a_job_is_in_the_reading_by_the_share_of_the_window_it_ran()
    test_the_host_term_is_the_reading_less_what_is_held_signed()
    test_the_host_term_of_a_reading_no_job_ran_in_is_never_above_0()
    test_a_job_ran_in_the_window_when_it_started_before_the_window_closed()
    test_an_ended_job_is_in_the_reading_by_the_part_of_the_window_it_ran()
    print("test_curve_reading: PASS")
