# =============================================================================
# test_memory_charge.mojo: a host's memory over the offsets ahead
# (`HostCharge`), the book of the memory charge (`RemainingBook`, `HeldNow`)
# and the swap facts a host's capabilities state.
#
# The tests of `HostCharge` of crates/js-sched-placer/src/memory_room_tests.rs
# and memory_sum_tests.rs build an `Engine` (their `world`, `walk` and `place`
# helpers) and are not ported here: every one of them reads a charge the engine
# built from a scheduler's hosts. The pure parts of `HostCharge` they and
# curve_fill_tests.rs read (`limit`, `leases`, `held_at`, `fits`, `first_over`,
# `earliest`, `fullest`, `with_waiter`, `add`, `projected`, `view`, `peak`,
# `job_at`, `curves`, `correction_at`, `total_at`, `nonjob`) are asserted here on
# sums written out term by term; `swap_backed` and `swap_facts` are asserted on
# the capabilities the Rust tests of memory_switch_tests.rs state.
#
# Differences from the Rust tests: these are new tests of the same behaviour, on
# charges built by hand, with no scheduler.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_placer.memory_charge import HeldNow, HostCharge, RemainingBook, swap_backed, swap_facts
from js_placer.curves import SumView
from js_sched import CurveTerms, Refusal, RefusalKind
from js_sizing import HostSum, JobCurve, JobTerm, faded
from js_types import HostId, JobId, PREDICTION_SLOTS, TextMap
from js_types.sched import FarmTime

comptime GIB: UInt64 = 1 << 30


def _charge(host: Int64) raises -> HostCharge:
    """A host that can book 24 GiB with `job-0` holding 10 GiB for 20 s and
    `job-1` 5 GiB for 10 s, 4 GiB of flat part of which 1 GiB is `N`, and `host`
    as the readings' correction."""
    var terms = List[JobTerm]()
    terms.append(JobTerm(JobCurve.held(10 * GIB, 20_000)))
    terms.append(JobTerm(JobCurve.held(5 * GIB, 10_000)))
    var jobs = List[JobId]()
    jobs.append(JobId.parse("job-0"))
    jobs.append(JobId.parse("job-1"))
    return HostCharge(HostSum(terms^, 4 * GIB, host), jobs^, 24 * GIB, GIB)


def _is(found: Optional[UInt64], expected: UInt64) raises:
    assert_true(Bool(found))
    assert_equal(found.value(), expected)


# Asserts the figures a charge reads of its sum: the limit it was given, `L` as
# the flat part less `N`, and what the actions group holds at an offset as the
# total less `N`, never below 0. Catches `N` left in `L` or in what the group
# holds, and a subtraction that wraps once the jobs' terms have ended.
def test_a_charge_reads_the_leases_and_the_held_memory_less_what_is_outside_the_jobs() raises:
    var charge = _charge(0)
    assert_equal(charge.limit(), 24 * GIB)
    assert_equal(charge.nonjob(), GIB)
    assert_equal(charge.leases(), 3 * GIB)
    assert_equal(charge.total_at(0), 19 * GIB)
    assert_equal(charge.held_at(0), 18 * GIB)
    assert_equal(charge.held_at(10_000), 13 * GIB)
    assert_equal(charge.held_at(20_000), 3 * GIB)
    var bare = HostCharge(HostSum(List[JobTerm](), 0, 0), List[JobId](), 8 * GIB, GIB)
    assert_equal(bare.held_at(0), UInt64(0))


# Asserts a job fits when, at every point of its curve above 0, the largest total
# plus its figure is within the limit, and that the refusal of one that does not
# names the memory-curve kind, the sum at the first point over, the job's figure
# there, the limit, the offset the sum is largest at and the readings' correction.
# Catches a fit read at the first offset alone, a refusal of another kind and a
# correction left out of the refusal.
def test_a_job_fits_where_every_point_is_within_the_limit_and_a_refusal_names_the_first_over() raises:
    var charge = _charge(0)
    assert_true(charge.fits(JobCurve.held(5 * GIB, 5_000)))
    assert_false(charge.fits(JobCurve.held(6 * GIB, 5_000)))
    assert_false(Bool(charge.first_over(JobCurve.held(5 * GIB, 5_000))))
    var over = charge.first_over(JobCurve.held(6 * GIB, 5_000))
    assert_true(Bool(over))
    assert_true(
        over.value()
        == Refusal(
            kind=RefusalKind.MemoryCurve,
            counted=19 * GIB,
            new=6 * GIB,
            limit=24 * GIB,
            measured_cpu_millis=Optional[UInt64](),
            terms=Optional[CurveTerms](CurveTerms(offset_ms=0, correction=Int128(0))),
        )
    )
    var corrected = _charge(Int64(2 * GIB))
    var refused = corrected.first_over(JobCurve.held(4 * GIB, 5_000))
    assert_true(Bool(refused))
    assert_equal(refused.value().terms.value().correction, Int128(faded(Int64(2 * GIB), 0)))


# Asserts the first start from which a job fits: at once when it fits now, from
# 10 s when the first 10 s are full, never when its first point above 0 comes only
# where a job charged for its life ends, and the start at or after the offset
# asked for. Catches a start read at 0 alone and one that ignores `from_ms`.
def test_the_earliest_start_is_the_first_offset_at_or_after_the_one_asked_for_that_fits() raises:
    var charge = _charge(0)
    _is(charge.earliest(JobCurve.held(5 * GIB, 5_000), 0), 0)
    _is(charge.earliest(JobCurve.held(8 * GIB, 5_000), 0), 10_000)
    _is(charge.earliest(JobCurve.held(8 * GIB, 5_000), 12_000), 12_000)
    var terms = List[JobTerm]()
    terms.append(JobTerm(JobCurve.held(20 * GIB, UInt64(1) << 62)))
    var jobs = List[JobId]()
    jobs.append(JobId.parse("job-0"))
    var for_life = HostCharge(HostSum(terms^, 0, 0), jobs^, 24 * GIB, 0)
    assert_false(Bool(for_life.earliest(JobCurve.held(8 * GIB, 5_000), 0)))


# Asserts the fullest the sum gets over a job's curve with the job added, the
# sum's view and its peak. Catches a fullest that leaves the job out or reads the
# sum at its emptiest offset.
def test_the_fullest_the_view_and_the_peak_are_read_off_the_sum() raises:
    var charge = _charge(0)
    assert_equal(charge.fullest(JobCurve.held(2 * GIB, 30_000)), 21 * GIB)
    assert_equal(charge.fullest(JobCurve.held(2 * GIB, 15_000)), 21 * GIB)
    assert_equal(charge.peak().total, 19 * GIB)
    assert_equal(charge.peak().at_ms, UInt64(0))
    assert_true(charge.view() == SumView(19 * GIB, 19 * GIB, 0))


# Asserts a job added to the charge is a term of its sum from age 0 and one that
# waits is a term from its start, and that the charge it was made from is left as
# it was. Catches a waiter charged from now, a job added to the charge it was
# copied from and a job list that does not follow the terms.
def test_a_job_added_is_a_term_from_age_0_and_a_waiter_a_term_from_its_start() raises:
    var charge = _charge(0)
    var waiting = charge.with_waiter(JobId.parse("job-2"), JobCurve.held(2 * GIB, 5_000), 20_000)
    assert_equal(waiting.total_at(0), 19 * GIB)
    assert_equal(waiting.total_at(20_000), 6 * GIB)
    assert_equal(charge.total_at(20_000), 4 * GIB)
    assert_equal(len(waiting.job_ids()), 3)
    assert_equal(len(charge.job_ids()), 2)
    _is(waiting.job_at(JobId.parse("job-2"), 0), 0)
    _is(waiting.job_at(JobId.parse("job-2"), 20_000), 2 * GIB)
    charge.add(JobId.parse("job-3"), JobCurve.held(GIB, 5_000))
    assert_equal(charge.total_at(0), 20 * GIB)
    assert_equal(charge.total_at(5_000), 19 * GIB)
    _is(charge.job_at(JobId.parse("job-3"), 0), GIB)
    _is(charge.job_at(JobId.parse("job-3"), 5_000), 0)
    _is(charge.job_at(JobId.parse("job-0"), 0), 10 * GIB)
    assert_false(Bool(charge.job_at(JobId.parse("absent"), 0)))


# Asserts the jobs of the sum come with their curves in the order of the sum, and
# that the readings' correction is the faded host term. Catches curves out of
# order with their jobs and a correction that is not the host term faded.
def test_the_curves_follow_the_jobs_and_the_correction_is_the_faded_host_term() raises:
    var charge = _charge(Int64(2 * GIB))
    var ids = charge.job_ids()
    var curves = charge.curves()
    assert_equal(len(ids), 2)
    assert_equal(len(curves), 2)
    assert_equal(ids[0].as_str(), "job-0")
    assert_equal(ids[1].as_str(), "job-1")
    assert_true(curves[0] == JobCurve.held(10 * GIB, 20_000))
    assert_true(curves[1] == JobCurve.held(5 * GIB, 10_000))
    assert_equal(charge.correction_at(0), faded(Int64(2 * GIB), 0))
    assert_equal(charge.correction_at(62_000), Int64(0))
    assert_equal(charge.total_at(0), 19 * GIB + UInt64(faded(Int64(2 * GIB), 0)))


# Asserts the sum is recorded in the 65 slots of a prediction, each the largest
# total over its 2 s, less what the scheduler holds beyond the jobs and less `N`:
# what is left is what the jobs' readings would show. Catches `N` or the leases
# left in a recorded slot.
def test_the_sum_is_projected_in_the_slots_of_a_prediction_less_the_flat_part() raises:
    var projected = _charge(0).projected()
    assert_equal(len(projected), PREDICTION_SLOTS)
    assert_equal(projected[0], 15 * GIB)
    assert_equal(projected[4], 15 * GIB)
    assert_equal(projected[5], 10 * GIB)
    assert_equal(projected[9], 10 * GIB)
    assert_equal(projected[10], UInt64(0))
    assert_equal(projected[PREDICTION_SLOTS - 1], UInt64(0))


# Asserts that two charges are equal when their sums, jobs, limits and `N` are,
# and not when any one differs. Catches an equality that leaves a field out.
def test_charges_are_equal_when_every_part_is() raises:
    assert_true(_charge(0) == _charge(0))
    assert_true(_charge(0) != _charge(Int64(GIB)))
    var other_jobs = _charge(0)
    other_jobs.jobs[1] = JobId.parse("job-9")
    assert_true(other_jobs != _charge(0))
    var shorter = _charge(0)
    _ = shorter.jobs.pop()
    assert_true(shorter != _charge(0))
    var terms = List[JobTerm]()
    terms.append(JobTerm(JobCurve.held(10 * GIB, 20_000)))
    terms.append(JobTerm(JobCurve.held(5 * GIB, 10_000)))
    var jobs = List[JobId]()
    jobs.append(JobId.parse("job-0"))
    jobs.append(JobId.parse("job-1"))
    var smaller = HostCharge(HostSum(terms.copy(), 4 * GIB, 0), jobs.copy(), 23 * GIB, GIB)
    assert_true(smaller != _charge(0))
    var no_nonjob = HostCharge(HostSum(terms^, 4 * GIB, 0), jobs^, 24 * GIB, 0)
    assert_true(no_nonjob != _charge(0))


# Asserts a swap takes what the jobs hold beyond their charge only when the host
# reports swap bytes above 0 with zswap on, or the compressor on; a capability of
# another value, a swap of 0 bytes and a swap that is no number do not. Catches
# a swap of 0 bytes, a zswap that is off and a compressor that is off taken for a
# swap.
def test_a_swap_backs_the_jobs_with_swap_bytes_and_zswap_on_or_the_compressor_on() raises:
    var swap = TextMap()
    assert_false(swap_backed(swap))
    _ = swap.insert(String("swap-bytes"), String("1073741824"))
    assert_false(swap_backed(swap))
    _ = swap.insert(String("zswap"), String("true"))
    assert_true(swap_backed(swap))
    _ = swap.insert(String("zswap"), String("false"))
    assert_false(swap_backed(swap))
    _ = swap.insert(String("zswap"), String("true"))
    _ = swap.insert(String("swap-bytes"), String("0"))
    assert_false(swap_backed(swap))
    _ = swap.insert(String("swap-bytes"), String("many"))
    assert_false(swap_backed(swap))
    var mac = TextMap()
    _ = mac.insert(String("compressor"), String("true"))
    assert_true(swap_backed(mac))
    _ = mac.insert(String("compressor"), String("false"))
    assert_false(swap_backed(mac))


# Asserts the swap facts a refusal says: each of the three the agent stated with
# its value, `none` for each it did not. Catches a fact left out, in another
# order, or an absent one written as empty.
def test_the_swap_facts_say_each_one_the_agent_stated_and_none_for_the_rest() raises:
    var caps = TextMap()
    assert_equal(swap_facts(caps), "swap-bytes=none zswap=none compressor=none")
    _ = caps.insert(String("swap-bytes"), String("1024"))
    assert_equal(swap_facts(caps), "swap-bytes=1024 zswap=none compressor=none")
    _ = caps.insert(String("zswap"), String("true"))
    _ = caps.insert(String("compressor"), String("false"))
    assert_equal(swap_facts(caps), "swap-bytes=1024 zswap=true compressor=false")


# Asserts a new book holds nothing, and that a job's last report is equal to
# another of the same host, time and bytes only. Catches a book that starts with
# something in it and an equality that leaves a field out.
def test_a_new_book_holds_nothing_and_a_report_is_equal_by_its_host_time_and_bytes() raises:
    var book = RemainingBook()
    assert_equal(len(book.held_now), 0)
    assert_equal(len(book.charges), 0)
    assert_equal(len(book.held), 0)
    assert_equal(len(book.judged), 0)
    assert_equal(len(book.no_swap), 0)
    assert_equal(len(book.standing), 0)
    var host = HostId.new("a")
    var report = HeldNow(host.copy(), FarmTime.from_millis(5), 7)
    assert_true(report == HeldNow(host.copy(), FarmTime.from_millis(5), 7))
    assert_true(report != HeldNow(HostId.new("b"), FarmTime.from_millis(5), 7))
    assert_true(report != HeldNow(host.copy(), FarmTime.from_millis(6), 7))
    assert_true(report != HeldNow(host.copy(), FarmTime.from_millis(5), 8))


def main() raises:
    test_a_charge_reads_the_leases_and_the_held_memory_less_what_is_outside_the_jobs()
    test_a_job_fits_where_every_point_is_within_the_limit_and_a_refusal_names_the_first_over()
    test_the_earliest_start_is_the_first_offset_at_or_after_the_one_asked_for_that_fits()
    test_the_fullest_the_view_and_the_peak_are_read_off_the_sum()
    test_a_job_added_is_a_term_from_age_0_and_a_waiter_a_term_from_its_start()
    test_the_curves_follow_the_jobs_and_the_correction_is_the_faded_host_term()
    test_the_sum_is_projected_in_the_slots_of_a_prediction_less_the_flat_part()
    test_charges_are_equal_when_every_part_is()
    test_a_swap_backs_the_jobs_with_swap_bytes_and_zswap_on_or_the_compressor_on()
    test_the_swap_facts_say_each_one_the_agent_stated_and_none_for_the_rest()
    test_a_new_book_holds_nothing_and_a_report_is_equal_by_its_host_time_and_bytes()
    print("test_memory_charge: PASS")
