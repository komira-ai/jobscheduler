# Ported from crates/js-sched-placer/src/curve_table_tests.rs
#
# All seven tests of that file are ported. `table(terms, leases, host)` of the Rust file is
# `_table` here (`host` is an `Int64`); `curve(values)` is `_curve`. The Rust test-only
# accessors `HostTable::now` and `HostTable::correction_at` are methods of `HostTable`
# in Mojo, as `total_at` and `peak` are.

from std.testing import assert_equal, assert_false, assert_true

from js_placer.curve_table import HostTable
from js_placer.memory_room import FOR_LIFE_MS
from js_sched import RefusalKind
from js_sizing import HostSum, JobCurve, JobTerm, Peak

# A host of 88 cores.
comptime CORES: UInt64 = 88_000


def _curve(*values: UInt64) -> JobCurve:
    """A curve of points of 1 s."""
    var out = List[UInt64]()
    for i in range(len(values)):
        out.append(values[i])
    return JobCurve(1_000, 0, out^)


def _terms(*terms: JobTerm) -> List[JobTerm]:
    var out = List[JobTerm]()
    for i in range(len(terms)):
        out.append(terms[i].copy())
    return out^


def _table(var terms: List[JobTerm], leases: UInt64, host: Int64) -> HostTable:
    """The table of a host of `CORES` whose sum is of `terms`, `leases` and a host term of `host`."""
    return HostTable.new(HostSum(terms^, leases, host), CORES)


# Asserts a new job is refused as `cpu-curve` at the first point where the sum with it is over the
# host's cores, with that sum, the job's figure there, the cores as the limit, and the offset at
# which the sum is largest over the point: a host of 2000 m of leases and a job of 80 000 m for
# seconds 1 and 2 totals 82 000 m from 1 s, so a job of 0 and 10 000 m is refused with 82 000 m
# counted, 10 000 m new, 88 000 m limit and offset 1000 ms; one of 0 and 6000 m fits (88 000 m is
# the limit), one of 6001 m does not. Catches a limit above the cores (the slack), a refusal that
# names a point other than the first that does not fit, and a refusal of another kind.
def test_a_new_job_is_refused_where_the_sum_with_it_passes_the_hosts_cores() raises:
    var host = _table(_terms(JobTerm(_curve(0, 80_000, 80_000))), 2_000, 0)
    assert_equal(host.limit(), UInt64(88_000))
    var refusal = host.first_over(_curve(0, 10_000))
    assert_true(Bool(refusal))
    var refused = refusal.value().copy()
    assert_true(refused.kind == RefusalKind.CpuCurve)
    assert_equal(refused.counted, UInt64(82_000))
    assert_equal(refused.new, UInt64(10_000))
    assert_equal(refused.limit, UInt64(88_000))
    assert_false(Bool(refused.measured_cpu_millis))
    assert_true(Bool(refused.terms))
    var terms = refused.terms.value().copy()
    assert_equal(terms.offset_ms, UInt64(1_000))
    assert_equal(terms.correction, Int128(0))
    assert_false(host.fits(_curve(0, 10_000)))
    assert_true(host.fits(_curve(0, 6_000)))
    assert_false(Bool(host.first_over(_curve(0, 6_000))))
    assert_false(host.fits(_curve(0, 6_001)))


# Asserts a new job's figure is held to the host's cores before it is judged: a job of 100 000 m
# on a host of 88 cores with 2000 m of leases is refused with 88 000 m new (not 100 000 m), and on
# a host with nothing on it fits. Catches a job above the host's cores refused or reported at a
# figure no host could take.
def test_a_new_job_above_the_hosts_cores_is_held_to_them() raises:
    var leased = _table(List[JobTerm](), 2_000, 0)
    var refusal = leased.first_over(_curve(100_000))
    assert_true(Bool(refusal))
    var refused = refusal.value().copy()
    assert_equal(refused.counted, UInt64(2_000))
    assert_equal(refused.new, UInt64(88_000))
    assert_true(leased.held(_curve(100_000)) == _curve(88_000))
    var empty = _table(List[JobTerm](), 0, 0)
    assert_true(empty.fits(_curve(100_000)))
    assert_equal(empty.fullest(_curve(100_000)), UInt64(88_000))


# Asserts a refusal says what the readings added to the sum where it was largest: a job reporting
# 16 000 m against a curve of 10 000 m (correction +6000 m) on a host whose reading is 1000 m
# below its jobs (host term -1000 m) totals 15 000 m at 0, so a job of 80 000 m is refused with
# 15 000 m counted, offset 0 and a correction of +5000 m. Catches a correction that leaves out the
# host's term or the jobs' own, or one that is not signed.
def test_a_refusal_names_the_correction_the_readings_made_to_the_sum() raises:
    var reporting = JobTerm.reported(JobCurve.held(10_000, 100_000), 16_000)
    var host = _table(_terms(reporting^), 0, -1_000)
    assert_equal(host.total_at(0), UInt64(15_000))
    assert_equal(host.correction_at(0), Int64(5_000))
    var refusal = host.first_over(_curve(80_000))
    assert_true(Bool(refusal))
    var refused = refusal.value().copy()
    assert_equal(refused.counted, UInt64(15_000))
    assert_equal(refused.new, UInt64(80_000))
    assert_equal(refused.limit, UInt64(88_000))
    assert_true(Bool(refused.terms))
    var terms = refused.terms.value().copy()
    assert_equal(terms.offset_ms, UInt64(0))
    assert_equal(terms.correction, Int128(5_000))


# Asserts the earliest start is the first moment the job fits, from the sum's own steps and with
# no cap: a host holding 80 000 m for 2 s fits a job of 10 000 m from 2000 ms; a job of 1000 m on
# a host leased 90 000 m (above its cores, for ever) fits at no start; a job of 100 000 m held to
# the cores fits an empty host at 0; a host whose jobs hold all its cores for 300 s fits a job of
# 1000 m from 300 000 ms, past the first 128 s. Catches a start that ignores the host's cores, a search that
# stops at 128 s, and a job that cannot fit given a start.
def test_the_earliest_start_is_the_first_moment_the_job_fits_and_none_when_it_never_does() raises:
    var busy = _table(_terms(JobTerm(_curve(80_000, 80_000))), 0, 0)
    var start = busy.earliest(_curve(10_000), 0)
    assert_true(Bool(start))
    assert_equal(start.value(), UInt64(2_000))
    var leased = _table(List[JobTerm](), 90_000, 0)
    assert_false(Bool(leased.earliest(_curve(1_000), 0)))
    var empty = _table(List[JobTerm](), 0, 0)
    var now = empty.earliest(_curve(100_000), 0)
    assert_true(Bool(now))
    assert_equal(now.value(), UInt64(0))
    var long = _table(_terms(JobTerm(JobCurve.held(88_000, 300_000))), 0, 0)
    var late = long.earliest(_curve(1_000), 0)
    assert_true(Bool(late))
    assert_equal(late.value(), UInt64(300_000))


# Asserts a job charged for its life leaves no start where it ends: on a host whose cores a job
# of 88 000 m holds for its life ([`FOR_LIFE_MS`]), a job of 1000 m has no start (the only point
# it could start from is where the first ends), and beside a job of 80 000 m for its life one of
# 8000 m starts now, one of 8001 m never, and one of 0 and 8000 m (its first point above 0 the
# second) also now. Catches a start reported at the far end of a job charged for its life.
def test_a_start_is_none_where_it_would_come_only_when_a_job_charged_for_its_life_ends() raises:
    var full = _table(_terms(JobTerm(JobCurve.held(88_000, FOR_LIFE_MS))), 0, 0)
    assert_false(Bool(full.earliest(_curve(1_000), 0)))
    var most = _table(_terms(JobTerm(JobCurve.held(80_000, FOR_LIFE_MS))), 0, 0)
    var first = most.earliest(_curve(8_000), 0)
    assert_true(Bool(first))
    assert_equal(first.value(), UInt64(0))
    assert_false(Bool(most.earliest(_curve(8_001), 0)))
    var third = most.earliest(_curve(0, 8_000), 0)
    assert_true(Bool(third))
    assert_equal(third.value(), UInt64(0))


# Asserts a job added to the table is a term at age 0 with no correction, held to the host's
# cores, and moves the sum, the fullest figure and the peak: a host leased 1000 m takes a job of
# 5000 m for 2 s (6000 m now and 1000 m from 2 s), then one of 100 000 m held to 88 000 m
# (89 000 m for the first second), and the fullest with a job of 1000 m added is its largest
# total in the first second plus that. Catches a term added at its age or above the cores, and a
# peak that is not the largest total with where it is first reached.
def test_a_job_added_to_the_table_is_a_term_at_age_0_held_to_the_cores() raises:
    var host = _table(List[JobTerm](), 1_000, 0)
    host.add(_curve(5_000, 5_000))
    assert_equal(host.now(), UInt64(6_000))
    assert_equal(host.total_at(2_000), UInt64(1_000))
    assert_true(host.peak() == Peak(total=6_000, at_ms=0))
    assert_equal(host.fullest(_curve(1_000)), UInt64(7_000))
    host.add(_curve(100_000))
    assert_equal(host.now(), UInt64(94_000))
    assert_true(host.peak() == Peak(total=94_000, at_ms=0))
    assert_equal(host.total_at(1_000), UInt64(6_000))


# Asserts the sum is recorded in the 65 slots a stored prediction keeps, each the largest total
# over its 2 s (the last from 128 s on), less what the scheduler holds beyond the jobs, which the
# prediction keeps apart: a host leased 500 m with a job of 2000 m for 5 s records 2000 m for the
# first three slots and nothing after, and 500 m as its leases. Catches a slot that is the total
# at its start and not the largest in it, and leases counted in the slots as well as apart.
def test_the_sum_is_recorded_in_the_slots_of_a_prediction_less_the_leases() raises:
    var host = _table(_terms(JobTerm(JobCurve.held(2_000, 5_000))), 500, 0)
    var slots = List[UInt64]()
    for _ in range(3):
        slots.append(2_000)
    while len(slots) < 65:
        slots.append(0)
    assert_true(host.projected() == slots)
    assert_equal(host.leases(), UInt64(500))


def main() raises:
    test_a_new_job_is_refused_where_the_sum_with_it_passes_the_hosts_cores()
    test_a_new_job_above_the_hosts_cores_is_held_to_them()
    test_a_refusal_names_the_correction_the_readings_made_to_the_sum()
    test_the_earliest_start_is_the_first_moment_the_job_fits_and_none_when_it_never_does()
    test_a_start_is_none_where_it_would_come_only_when_a_job_charged_for_its_life_ends()
    test_a_job_added_to_the_table_is_a_term_at_age_0_held_to_the_cores()
    test_the_sum_is_recorded_in_the_slots_of_a_prediction_less_the_leases()
    print("test_curve_table: PASS")
