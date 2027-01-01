# =============================================================================
# test_curve_own_use.mojo: what a curve host's own use (its system and services,
# with no job running) does to its CPU sum: a host of 28 cores (28 000 m, the
# limit of its sum) and a class `whole` whose runs used all 28 cores for their
# first 40 s, so a job of it is the host's cores there. The host's reading is its
# whole use, and the sum is over jobs: a reading in which no job ran adds nothing
# above 0.
#
# The port of crates/js-sched-placer/src/curve_own_use_tests.rs: the tests
# a_job_whose_curve_is_the_hosts_cores_is_placed_on_a_host_with_no_job_running,
# beside_a_running_job_the_whole_host_job_waits_and_is_placed_once_the_job_ends and
# a_job_not_started_is_not_in_the_reading_and_the_hosts_own_use_is_not_counted_beside_it.
#
# Differences from the Rust tests: a placement is the text `job@host`; what a
# `cpu-curve` refusal names is a `Said`.
#
# Catches an idle host's own use counted in its sum as a reading correction
# (which refused the job on every pass with `counted 1320m + new 28000m > limit
# 28000m`, so that a job held to a host's cores never fit a live host), a
# whole-host job placed beside a running job, one that still waits once the host
# holds no job, and a job placed and not started taken for one in the reading
# (which would count the host's own use beside it).
# =============================================================================

from js_jobs import JobId
from js_placer.curves import CurveSettings
from js_placer.engine import Engine
from js_placer.engine_hosts import heard, host_up
from js_placer.engine_jobs import job_failed
from js_placer.sizes_class import Curves
from js_placer.testing import Tables, at, host
from js_placer.testing_curve_room import (
    GIB,
    NOW_MS,
    Said,
    aged,
    assert_said,
    assert_texts,
    busy_until,
    engine_in,
    jobs_of,
    live,
    mode,
    names_of,
    named,
    no_class,
    reading,
    said,
    table_of_host,
    unstarted,
    walk,
)
from js_placer.testing_curves import queued_of, teach
from js_placer.testing_engine import capped_shape
from js_types.sched.usage import NodeLoad
from std.testing import assert_equal

comptime CORES: UInt64 = 28_000
"""The cores of the host of these tests, in millicores: the limit of its sum."""
comptime OWN: UInt64 = 1_320
"""What the host uses of its own with no job running, in millicores: 1.32 cores."""


def _whole_host(mut tables: Tables) raises -> Engine:
    # An engine over the one host `m` of `CORES` and 88 GiB, under `--placement-curves on`, with the class `whole` taught: 24 runs
    # at 28 cores (448 sixteenths) for 40 s, then a quarter core to 140 s.
    var engine = engine_in(mode(Curves.On), CurveSettings(), List[String]())
    host_up(engine, host("m"), capped_shape(CORES, 88 * GIB), at(0))
    teach(engine.sizes, tables, "whole", 24, busy_until(40, 448, 140))
    return engine^


def _read(mut engine: Engine, seq: UInt64, total: UInt64, at_ms: UInt64) raises:
    # Host `m` is read at `at_ms`, the reading numbered `seq`, its busy time since its agent started `total` millicore-windows:
    # over the 5 s since the reading before, the difference of the two.
    heard(engine, host("m"), Optional[NodeLoad](reading(seq, total)), at(at_ms))


# Asserts that a job whose curve is the host's whole cores is placed on a host with no job running whose reading shows only the
# host's own use: `m` read at 1320 m with nothing on it has a sum of 0 now and no correction, and a job of `whole` (28 000 m for
# its first 40 s, the host's cores) is placed there, with no `cpu-curve` refusal.
def test_a_job_whose_curve_is_the_hosts_cores_is_placed_on_a_host_with_no_job_running() raises:
    var tables = Tables()
    var engine = _whole_host(tables)
    _read(engine, 1, 0, NOW_MS - 5_000)
    _read(engine, 2, OWN, NOW_MS)
    var job = queued_of(tables, "new-whole", "whole")
    var walked = walk(engine, jobs_of(job), names_of("m"), NOW_MS)
    assert_texts(walked.placed_text(), names_of("new-whole@m"))
    assert_said(said(engine, "m"), Optional[Said]())
    var table = table_of_host(engine, "m")
    assert_equal(table.correction_at(0), Int64(0))
    assert_equal(table.total_at(0), CORES, "the job alone, at the host's cores")
    assert_equal(table.total_at(40_000), UInt64(250), "the job's quarter core after its 40 s")


# Asserts that beside a running job the whole-host job waits, and is placed once that job ends and the next reading has no job in
# it: `m` runs a job of 1000 m (no class, charged it for its life, 60 s old) and is read at 2320 m (the job and the host's own
# 1320 m), so the whole-host job is refused as `cpu-curve` at offset 0 with 2320 m counted (the job's 1000 m and the reading's
# +1320 m, which with a job in the reading cannot be told from the job's own use beyond its figure), 28 000 m new and the limit of
# 28 000 m. The job ends; the next reading, 5 s on, shows the host's own 1320 m alone, and the whole-host job is placed.
def test_beside_a_running_job_the_whole_host_job_waits_and_is_placed_once_the_job_ends() raises:
    var tables = Tables()
    var engine = _whole_host(tables)
    live(engine, "m", "held", 1_000, no_class(), aged(60_000))
    _read(engine, 1, 0, NOW_MS - 5_000)
    _read(engine, 2, 1_000 + OWN, NOW_MS)
    var job = queued_of(tables, "new-whole", "whole")
    var walked = walk(engine, jobs_of(job), names_of("m"), NOW_MS)
    assert_texts(walked.placed_text(), List[String]())
    assert_said(said(engine, "m"), Optional[Said](Said("new-whole", 1_000 + OWN, CORES, CORES, 0, Int128(OWN))))

    var held = JobId.parse("held")
    job_failed(engine, held)
    _ = engine.book.live.remove(held)
    var later = NOW_MS + 5_000
    _read(engine, 3, 1_000 + 2 * OWN, later)
    walked = walk(engine, jobs_of(job), names_of("m"), later)
    assert_texts(walked.placed_text(), names_of("new-whole@m"))
    assert_said(said(engine, "m"), Optional[Said]())


# Asserts that a reading with no job in it still lowers the sum: `m` holds a job placed and not started (no class, 8000 m for its
# life), which no reading holds, and reads 1320 m. The sum now is the job's 8000 m, not 9320 m, and a job naming 20 000 m is placed
# beside it (28 000 m, the cores); one naming 20 001 m is refused as `cpu-curve` with 8000 m counted and no correction.
def test_a_job_not_started_is_not_in_the_reading_and_the_hosts_own_use_is_not_counted_beside_it() raises:
    var cpus = List[UInt64]()
    cpus.append(20_000)
    cpus.append(20_001)
    for n in range(2):
        var cpu = cpus[n]
        var fits = n == 0
        var label = String(cpu) + " m"
        var tables = Tables()
        var engine = _whole_host(tables)
        live(engine, "m", "placed", 8_000, no_class(), unstarted())
        _read(engine, 1, 0, NOW_MS - 5_000)
        _read(engine, 2, OWN, NOW_MS)
        var job = named(tables, "named", cpu)
        var walked = walk(engine, jobs_of(job), names_of("m"), NOW_MS)
        assert_equal(len(walked.placed_text()) == 1, fits, label)
        if fits:
            assert_said(said(engine, "m"), Optional[Said](), label)
        else:
            assert_said(said(engine, "m"), Optional[Said](Said("named", 8_000, cpu, CORES, 0, 0)), label)


def main() raises:
    test_a_job_whose_curve_is_the_hosts_cores_is_placed_on_a_host_with_no_job_running()
    test_beside_a_running_job_the_whole_host_job_waits_and_is_placed_once_the_job_ends()
    test_a_job_not_started_is_not_in_the_reading_and_the_hosts_own_use_is_not_counted_beside_it()
    print("test_curve_own_use: PASS")
