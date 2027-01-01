# =============================================================================
# test_curve_fill_engine.mojo: from when a waiting job fits a host by both of its
# curves, on the engine's tables and sums the tests write out term by term.
#
# The port of the three tests of crates/js-sched-placer/src/curve_fill_tests.rs
# that build an `Engine`:
# a_start_is_the_first_moment_both_curves_fit_not_the_later_of_their_earliest_starts,
# a_start_is_told_on_curve_hosts_only_and_only_where_both_sums_ever_have_room and
# the_earliest_start_from_an_offset_is_the_first_fit_at_or_after_it. The others
# are in test_curve_fill.mojo.
#
# Differences from the Rust tests: a start is an `Optional[UInt64]`, a `CpuStart`
# is compared with `==`, and the fit tests are the sums' `fit`, which raises
# where it does not fit.
# =============================================================================

from js_jobs import JobRecord
from js_placer.curve_room_book import CpuStart, Shaped
from js_placer.curve_table import HostTable
from js_placer.engine import Engine
from js_placer.engine_curve import cpu_start, start_on
from js_placer.engine_memory import memory_start
from js_placer.map import worker
from js_placer.memory_charge import HostCharge
from js_placer.memory_room import FOR_LIFE_MS
from js_placer.sizes_class import Curves
from js_placer.testing import Tables, at, host
from js_placer.testing_curve_room import NOW_MS, engine_in, mode, names_of
from js_placer.testing_curves import queued_of
from js_placer.walker import Walker, walker as walker_of
from js_sizing import HostSum, JobCurve, JobTerm
from js_types import JobId
from js_placer.curves import CurveSettings
from std.testing import assert_equal, assert_false, assert_true

comptime GIB: UInt64 = 1 << 30


def _sum_of(terms: List[JobCurve], leases: UInt64, on: Int64) raises -> HostCharge:
    # The host sum of 100 GiB of room that holds `terms`, one job each, `leases` for the leases and `on` as the readings' correction.
    var jobs = List[JobId]()
    var held = List[JobTerm]()
    for i in range(len(terms)):
        jobs.append(JobId.parse("job-" + String(i)))
        held.append(JobTerm(terms[i].copy()))
    return HostCharge(HostSum(held^, leases, on), jobs^, 100 * GIB, 0)


def _host(held: UInt64, secs: UInt64) raises -> HostCharge:
    # A host of 100 GiB whose running jobs hold `held` GiB for the first `secs` seconds ahead and nothing after, with nothing else in use.
    var terms = List[JobCurve]()
    terms.append(JobCurve.held(held * GIB, secs * 1_000))
    return _sum_of(terms, 0, 0)


def _job(gib: UInt64, secs: UInt64) -> JobCurve:
    # A job that holds `gib` for `secs` seconds.
    return JobCurve.held(gib * GIB, secs * 1_000)


def _per_second(values: List[UInt64]) -> JobCurve:
    # A curve of `values` per second.
    return JobCurve(1_000, 0, values.copy())


def _cores_sum(leases: UInt64) -> HostSum:
    # The sum of the cores: 8000 m for the first 4 s, nothing for 2 s and 8000 m for 6 s.
    var busy = List[UInt64]()
    for _ in range(4):
        busy.append(8_000)
    busy.append(0)
    busy.append(0)
    for _ in range(6):
        busy.append(8_000)
    var terms = List[JobTerm]()
    terms.append(JobTerm(_per_second(busy^)))
    return HostSum(terms^, leases, 0)


def _cores_with(leases: UInt64) -> HostTable:
    # A host of 10 000 m of cores whose running jobs use 8000 m for the first 4 s, nothing for 2 s and 8000 m again for 6 s, with `leases`
    # held beyond them.
    return HostTable.new(_cores_sum(leases), 10_000)


def _two_sums(gib: UInt64, mut tables: Tables) raises -> Tuple[Engine, Walker]:
    # The engine of the tests, in mode `on`, whose host `a` has `_cores_with` its CPU sum and 70 GiB held for 5 s in its memory sum (100
    # GiB to book) judged by the walk, host `b` the same CPU sum and a memory the room judges, and host `c` neither, with a waiting job that
    # asks 4000 m for 2 s and `gib` GiB for 2 s.
    var engine = engine_in(mode(Curves.On), CurveSettings(), names_of("a", "b", "c"))
    engine.book.tables.insert(host("a"), _cores_with(0))
    engine.book.tables.insert(host("b"), _cores_with(0))
    engine.remaining.charges.insert(host("a"), _host(70, 5))
    engine.remaining.judged.append(worker(host("a")))
    var record = queued_of(tables, "new-job", "any")
    var waiting = walker_of(record, at(NOW_MS), engine.sizes.log).value().copy()
    waiting.curve = Optional[Shaped](Shaped(JobCurve.held(4_000, 2_000)))
    waiting.memory = _job(gib, 2)
    return (engine^, waiting^)


# Behaviour: a job's start on a host is the first moment both its curves fit, not the later of the two sums' earliest starts: host `a`'s
# cores are used 8000 m of 10 000 for 4 s, free for 2 s and used again for 6 s, and its memory holds 70 of 100 GiB for 5 s. A job asking
# 4000 m and 40 GiB for 2 s fits the cores from 4 s (the free 2 s) and the memory from 5 s, but at 5 s its CPU meets the 8000 m at 6 s, so
# it is told 12 s: the cores' own earliest start from 5 s is 12 s, and the memory's from 0 is 5 s and from 12 s is 12 s. The start is the
# first moment the fit test of both sums accepts the job: at 12 s both accept it, and at no millisecond before it do both. Catches a start
# taken as the later of the two earliest starts (5 s), where the CPU is over its cores.
def test_a_start_is_the_first_moment_both_curves_fit_not_the_later_of_their_earliest_starts() raises:
    var tables = Tables()
    var made = _two_sums(40, tables)
    ref engine = made[0]
    ref waiting = made[1]
    var a = host("a")
    assert_true(cpu_start(engine, waiting, a, 0) == CpuStart.At(4_000), "cpu from 0")
    assert_equal(memory_start(engine, a, waiting, 0).value(), UInt64(5_000))
    assert_true(cpu_start(engine, waiting, a, 5_000) == CpuStart.At(12_000), "cpu from 5 s")
    assert_equal(memory_start(engine, a, waiting, 12_000).value(), UInt64(12_000))
    var started = start_on(engine, waiting, a)
    assert_true(started[0], "a curve host")
    assert_equal(started[1].value(), UInt64(12_000))
    var cores = _cores_sum(0)
    var memory_terms = List[JobTerm]()
    memory_terms.append(JobTerm(_job(70, 5)))
    var memory = HostSum(memory_terms^, 0, 0)
    var cpu = waiting.curve.value().curve.copy()
    assert_true(_fits(cores, cpu, 12_000, 10_000) and _fits(memory, waiting.memory, 12_000, 100 * GIB), "both fit at 12 s")
    assert_true(_fits(memory, waiting.memory, 5_000, 100 * GIB) and not _fits(cores, cpu, 5_000, 10_000), "memory fits, cores do not, at 5 s")
    for at_ms in range(12_000):
        var both = _fits(cores, cpu, UInt64(at_ms), 10_000) and _fits(memory, waiting.memory, UInt64(at_ms), 100 * GIB)
        assert_false(both, "both fit at " + String(at_ms) + " ms")


def _fits(sum: HostSum, curve: JobCurve, at_ms: UInt64, limit: UInt64) -> Bool:
    try:
        sum.fit(curve, at_ms, limit)
        return True
    except:
        return False


# Behaviour: what a start is on the other hosts: the first moment the CPU fits (4 s) on a curve host whose memory the room judges, where
# the memory start is the offset itself; none on a host with no CPU sum in the walk, which the walk cannot tell ahead (it is not curved);
# none on a host whose cores never leave room for the job (10 000 m leased beyond its jobs); and none on a host whose memory sum never has
# room (a job of 101 GiB beside a host of 100). Catches a host that books no CPU by curve told a start, a job that fits no sum told one, and
# a host whose memory the room judges held to a memory sum.
def test_a_start_is_told_on_curve_hosts_only_and_only_where_both_sums_ever_have_room() raises:
    var tables = Tables()
    var made = _two_sums(40, tables)
    ref engine = made[0]
    ref waiting = made[1]
    var on_b = start_on(engine, waiting, host("b"))
    assert_true(on_b[0], "b is curved")
    assert_equal(on_b[1].value(), UInt64(4_000))
    var on_c = start_on(engine, waiting, host("c"))
    assert_false(on_c[0], "c is not curved")
    assert_false(Bool(on_c[1]), "c has no start")
    engine.book.tables.insert(host("a"), _cores_with(10_000))
    var full = start_on(engine, waiting, host("a"))
    assert_true(full[0], "a is curved")
    assert_false(Bool(full[1]), "no start where the cores never have room")
    var other_tables = Tables()
    var big = _two_sums(101, other_tables)
    var on_a = start_on(big[0], big[1], host("a"))
    assert_true(on_a[0], "a is curved")
    assert_false(Bool(on_a[1]), "no start where the memory never has room")
    var on_big_b = start_on(big[0], big[1], host("b"))
    assert_true(on_big_b[0], "b is curved")
    assert_equal(on_big_b[1].value(), UInt64(4_000))


# Behaviour: the earliest start of a sum from an offset: the memory of host `a` fits a job of 40 GiB for 60 s from 20 s and from no
# earlier, so from 0 it is 20 s, from 25 s it is 25 s (the offset itself), and a job charged for a life, where the host holds a job for
# its life, has none from any offset. The CPU table of the host does the same: from 0 the job fits from 4 s, from 4 s at 4 s, and from
# 4.001 s only from 12 s (its 2 s no longer fit the 2 s the cores are free). Catches a search from an offset that begins at 0, and one that
# returns a start before the offset.
def test_the_earliest_start_from_an_offset_is_the_first_fit_at_or_after_it() raises:
    assert_equal(_host(70, 20).earliest(_job(40, 60), 0).value(), UInt64(20_000))
    assert_equal(_host(70, 20).earliest(_job(40, 60), 25_000).value(), UInt64(25_000))
    assert_equal(_host(70, 20).earliest(_job(40, 60), 19_999).value(), UInt64(20_000))
    var life = List[JobCurve]()
    life.append(JobCurve.held(70 * GIB, FOR_LIFE_MS))
    var for_life = _sum_of(life, 0, 0)
    assert_false(Bool(for_life.earliest(_job(40, 60), 25_000)), "a job for life has no start")
    var cores = _cores_with(0)
    var new = JobCurve.held(4_000, 2_000)
    assert_equal(cores.earliest(new, 0).value(), UInt64(4_000))
    assert_equal(cores.earliest(new, 4_000).value(), UInt64(4_000))
    assert_equal(cores.earliest(new, 4_001).value(), UInt64(12_000))
    assert_equal(cores.earliest(new, 5_000).value(), UInt64(12_000))


def main() raises:
    test_a_start_is_the_first_moment_both_curves_fit_not_the_later_of_their_earliest_starts()
    test_a_start_is_told_on_curve_hosts_only_and_only_where_both_sums_ever_have_room()
    test_the_earliest_start_from_an_offset_is_the_first_fit_at_or_after_it()
    print("test_curve_fill_engine: PASS")
