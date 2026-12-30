# =============================================================================
# test_open_files_more.mojo: what a class learns of open files from runs that report
# nothing, from a rising series of peaks, and the bounds of hosts whose defaults rise.
#
# Covers `learn`, `charge` and `bounds_of` of js_placer/open_files_learned.mojo.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import HostOpenFiles
from js_jobs import (
    Booked,
    EndReason,
    JobEnd,
    JobRecord,
    JobSpec,
    JobState,
    Needs,
    NewJob,
    Output,
    ResourceUsage,
)
from js_types import JobId, Resources

from js_placer.open_files_learned import LearnedOpenFiles, bounds_of
from js_placer.room import OpenHost
from js_placer.testing import Tables, host
from js_placer.testing_sizes import of_class


def _spec(class_: String) raises -> JobSpec:
    var resources = Resources.new(1000, UInt64(64) << 20, 0, None)
    return of_class(class_, Needs.shape(resources^))


# A run `id_text` of `class_` that ended with `output`: its ended record.
def _ended(mut tables: Tables, id_text: String, class_: String, var output: Output) raises -> JobRecord:
    var id = JobId.parse(id_text)
    var new = NewJob(
        id=Optional[JobId](id.copy()),
        spec=_spec(class_),
        priority=0,
        client=None,
    )
    _ = tables.jobs.insert_queued(new)
    var booked = Booked.shape(1000, UInt64(64) << 20, 0, 0, 2_457)
    _ = tables.jobs.place(id, host("a"), booked)
    _ = tables.jobs.transition(id, JobState.Placed, JobState.Starting)
    _ = tables.jobs.transition(id, JobState.Starting, JobState.Running)
    var ended = tables.jobs.end_and_free(id, JobEnd.exited(0, output^), EndReason.Exited)
    return ended[0].copy()


# A run of `class_` whose result reports `peak` open files at most.
def _ran(mut tables: Tables, id_text: String, class_: String, peak: UInt64) raises -> JobRecord:
    var usage = ResourceUsage(
        cpu_time_ns=1_000_000_000,
        peak_memory_bytes=UInt64(1) << 20,
        cpu_throttle=None,
        cpu_pressure_some_ns=None,
        cpu_peak=None,
        peak_swap_bytes=None,
        peak_open_files=Optional[UInt64](peak),
    )
    var output = Output()
    output.usage = Optional[ResourceUsage](usage^)
    return _ended(tables, id_text, class_, output^)


# The job of `class_` that waits and asks for no open files.
def _queued(class_: String) raises -> JobRecord:
    var new = NewJob(
        id=Optional[JobId](JobId.parse("next")),
        spec=_spec(class_),
        priority=0,
        client=None,
    )
    var tables = Tables()
    return tables.jobs.insert_queued(new).record.copy()


def _mac(per_job: UInt64, default: UInt64) -> OpenHost:
    var open = OpenHost()
    open.open_files = HostOpenFiles.new(245_760, per_job, default)
    return open^


# Asserts that a job with no result, and a run whose result carries no usage, teach a class
# nothing: it has no charge afterwards. Catches a class charged from a job that never ran.
def test_a_job_with_no_result_or_no_usage_teaches_nothing() raises:
    var tables = Tables()
    var learned = LearnedOpenFiles()
    learned.learn(_queued("tests"))
    learned.learn(_ended(tables, "bare", "tests", Output()))
    assert_false(Bool(learned.charge(_queued("tests"), None)))


# Asserts that peaks rising run over run charge the largest, the last: 6000 then 8000 is charged
# 10000. Catches a charge taken from the first peak kept.
def test_the_largest_peak_is_charged_when_it_is_the_last_kept() raises:
    var tables = Tables()
    var learned = LearnedOpenFiles()
    learned.learn(_ran(tables, "r1", "tests", 6_000))
    learned.learn(_ran(tables, "r2", "tests", 8_000))
    var charge = learned.charge(_queued("tests"), None)
    assert_true(Bool(charge))
    assert_equal(charge.value(), UInt64(10_000))


# Asserts that a later host with a larger default raises the floor of the bounds, and one with a
# larger per-job ceiling raises the ceiling: defaults 2457 then 4000, ceilings 65536 then 10000
# give (4000, 65536). Catches bounds taken from the first host alone.
def test_a_later_host_with_a_larger_default_raises_the_floor() raises:
    var offered = List[OpenHost]()
    offered.append(_mac(65_536, 2_457))
    offered.append(_mac(10_000, 4_000))
    var bounds = bounds_of(offered)
    assert_true(Bool(bounds))
    assert_equal(bounds.value()[0], UInt64(4_000))
    assert_equal(bounds.value()[1], UInt64(65_536))


def main() raises:
    test_a_job_with_no_result_or_no_usage_teaches_nothing()
    test_the_largest_peak_is_charged_when_it_is_the_last_kept()
    test_a_later_host_with_a_larger_default_raises_the_floor()
    print("test_open_files_more: PASS")
