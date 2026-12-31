# Ported from crates/js-sched-placer/src/open_files_learned_tests.rs
#
# All five tests of that file are ported. The Rust test-local `of_class(class, open_files)`
# is `_of_class` here, built over `js_placer.testing_sizes.of_class` (the same spec: a share of a
# core and 64 MiB of the class that asks for `open_files` open files, 600 s of wall limit);
# `ran`, `queued` and `asked` are test-local too. `bounds_of` takes a `List[OpenHost]`.

from std.testing import assert_equal, assert_false, assert_true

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
from js_types import JobId, MAX_OPEN_FILES, MIN_OPEN_FILES, Resources
from js_caps import HostOpenFiles

from js_placer.open_files_learned import LearnedOpenFiles, RUNS_KEPT, bounds_of
from js_placer.room import OpenHost
from js_placer.testing import Tables, host
from js_placer.testing_sizes import of_class


def _of_class(class_: String, open_files: UInt64) raises -> JobSpec:
    """A share of a core and 64 MiB of the class `class_` that asks for `open_files` open files."""
    var resources = Resources.new(1000, UInt64(64) << 20, 0, None).with_open_files(open_files)
    return of_class(class_, Needs.shape(resources^))


def _ran(mut tables: Tables, id_text: String, class_: String, peak: Optional[UInt64]) raises -> JobRecord:
    """A run `id_text` of `class_` that ended reporting `peak` open files at most (none for `None`): its
    ended record."""
    var id = JobId.parse(id_text)
    var new = NewJob(
        id=Optional[JobId](id.copy()),
        spec=_of_class(class_, 0),
        priority=0,
        client=None,
    )
    _ = tables.jobs.insert_queued(new)
    var booked = Booked.shape(1000, UInt64(64) << 20, 0, 0, 2_457)
    _ = tables.jobs.place(id, host("a"), booked)
    _ = tables.jobs.transition(id, JobState.Placed, JobState.Starting)
    _ = tables.jobs.transition(id, JobState.Starting, JobState.Running)
    var usage = ResourceUsage(
        cpu_time_ns=1_000_000_000,
        peak_memory_bytes=UInt64(1) << 20,
        cpu_throttle=None,
        cpu_pressure_some_ns=None,
        cpu_peak=None,
        peak_swap_bytes=None,
        peak_open_files=peak,
    )
    var output = Output()
    output.usage = Optional[ResourceUsage](usage^)
    var ended = tables.jobs.end_and_free(id, JobEnd.exited(0, output^), EndReason.Exited)
    return ended[0].copy()


def _queued(class_: String, open_files: UInt64) raises -> JobRecord:
    """A queued job of `class_` that asks for `open_files`, recorded in fresh tables."""
    var new = NewJob(
        id=Optional[JobId](JobId.parse("next")),
        spec=_of_class(class_, open_files),
        priority=0,
        client=None,
    )
    var tables = Tables()
    return tables.jobs.insert_queued(new).record.copy()


def _asked(job: JobRecord) raises -> UInt64:
    """The open files `job`'s needs ask for."""
    assert_true(job.spec.needs.is_shape(), "a share is sized as a share")
    return job.spec.needs.resources().open_files()


def _charge(learned: LearnedOpenFiles, class_: String, bounds: Optional[Tuple[UInt64, UInt64]]) raises -> Optional[UInt64]:
    return learned.charge(_queued(class_, 0), bounds)


def _is(charge: Optional[UInt64], expected: UInt64) raises:
    assert_true(Bool(charge))
    assert_equal(charge.value(), expected)


# Asserts that a job that asks for no open files is walked asking for its class's largest
# peak plus a quarter (8000 and 6000 kept: 10000), that a job of another class and a class
# with no peak kept (a run that reported none, or a peak of zero, which a sample of no process
# gives) ask for none (their host charges its default), and that a job that asks
# for its own number keeps it. Catches a learned charge taken from the last run and not the
# largest, one shared across classes, an ask overridden by what the class learned, and a zero
# peak taken for a class that needs nothing, which would hold its next run to 256.
def test_a_job_that_asks_for_none_is_charged_its_class_largest_peak_and_a_quarter() raises:
    var tables = Tables()
    var learned = LearnedOpenFiles()
    learned.learn(_ran(tables, "r1", "tests", Optional[UInt64](8_000)))
    learned.learn(_ran(tables, "r2", "tests", Optional[UInt64](6_000)))
    learned.learn(_ran(tables, "r3", "quiet", None))
    learned.learn(_ran(tables, "r4", "quiet", Optional[UInt64](0)))
    assert_equal(_asked(learned.sized(_queued("tests", 0), None)), UInt64(10_000))
    assert_equal(_asked(learned.sized(_queued("other", 0), None)), UInt64(0))
    assert_equal(_asked(learned.sized(_queued("quiet", 0), None)), UInt64(0))
    assert_equal(_asked(learned.sized(_queued("tests", 4_096), None)), UInt64(4_096))


# Asserts that a whole-host job is walked as it is, whatever its class learned. Catches a whole
# host turned into a share by the sizing.
def test_a_whole_host_job_is_not_charged_open_files() raises:
    var tables = Tables()
    var learned = LearnedOpenFiles()
    learned.learn(_ran(tables, "r1", "tests", Optional[UInt64](8_000)))
    var whole = _queued("tests", 0)
    whole.spec.needs = Needs.whole_host()
    assert_true(learned.sized(whole.copy(), None) == whole)


# Asserts the bounds of a learned charge: a class whose runs held 10 files is charged 256 with
# no host's bounds and the hosts' default of 2457 with them, one whose run held `u64::MAX` is
# charged 2^30, and a charge above the most one job may be charged on any host offered is held
# to it (60000 below a ceiling of 65536 stays, 80000 is held to 65536), as is a ceiling below
# 256 held to 256, the ceiling winning over the floor. Catches a learned charge below what a
# job that asks for nothing gets, an overflow on a huge peak, and a class that came near its
# host's ceiling left capable of no host.
def test_a_learned_charge_is_held_to_its_floor_and_to_the_ceiling_of_the_hosts_offered() raises:
    var tables = Tables()
    var learned = LearnedOpenFiles()
    learned.learn(_ran(tables, "r1", "tiny", Optional[UInt64](10)))
    learned.learn(_ran(tables, "r2", "huge", Optional[UInt64](UInt64.MAX)))
    learned.learn(_ran(tables, "r3", "near", Optional[UInt64](48_000)))
    learned.learn(_ran(tables, "r4", "over", Optional[UInt64](64_000)))
    var mac = Optional[Tuple[UInt64, UInt64]](Tuple[UInt64, UInt64](2_457, 65_536))
    var none = Optional[Tuple[UInt64, UInt64]]()
    _is(_charge(learned, "tiny", none), MIN_OPEN_FILES)
    _is(_charge(learned, "tiny", mac), UInt64(2_457))
    _is(_charge(learned, "huge", none), MAX_OPEN_FILES)
    _is(_charge(learned, "near", mac), UInt64(60_000))
    _is(_charge(learned, "over", mac), UInt64(65_536))
    _is(
        _charge(learned, "over", Optional[Tuple[UInt64, UInt64]](Tuple[UInt64, UInt64](2_457, 100))),
        MIN_OPEN_FILES,
    )
    assert_false(Bool(_charge(learned, "none", mac)))


# Asserts that a class keeps its last [`RUNS_KEPT`] peaks: a large peak followed by that many
# small ones is dropped, and the charge comes down to the small ones'. Catches a class held
# at one old peak for good.
def test_a_class_keeps_its_last_runs_and_forgets_an_older_peak() raises:
    var tables = Tables()
    var learned = LearnedOpenFiles()
    var none = Optional[Tuple[UInt64, UInt64]]()
    learned.learn(_ran(tables, "big", "tests", Optional[UInt64](40_000)))
    for n in range(RUNS_KEPT - 1):
        learned.learn(_ran(tables, "s" + String(n), "tests", Optional[UInt64](4_000)))
    _is(_charge(learned, "tests", none), UInt64(50_000))
    learned.learn(_ran(tables, "last", "tests", Optional[UInt64](4_000)))
    _is(_charge(learned, "tests", none), UInt64(5_000))


def _mac(per_job: UInt64, default: UInt64) -> OpenHost:
    var open = OpenHost()
    open.open_files = HostOpenFiles.new(245_760, per_job, default)
    return open^


# Asserts that the bounds of a pass are the largest default and the largest per-job ceiling
# of the hosts offered that report an open-file table, and none when no host does. Catches
# bounds taken from a host with no table, which would hold a class to zero.
def test_the_bounds_are_the_largest_default_and_per_job_ceiling_offered() raises:
    var only_none = List[OpenHost]()
    only_none.append(OpenHost())
    assert_false(Bool(bounds_of(only_none)))
    var offered = List[OpenHost]()
    offered.append(_mac(10_000, 4_000))
    offered.append(OpenHost())
    offered.append(_mac(65_536, 2_457))
    var bounds = bounds_of(offered)
    assert_true(Bool(bounds))
    assert_equal(bounds.value()[0], UInt64(4_000))
    assert_equal(bounds.value()[1], UInt64(65_536))


def main() raises:
    test_a_job_that_asks_for_none_is_charged_its_class_largest_peak_and_a_quarter()
    test_a_whole_host_job_is_not_charged_open_files()
    test_a_learned_charge_is_held_to_its_floor_and_to_the_ceiling_of_the_hosts_offered()
    test_a_class_keeps_its_last_runs_and_forgets_an_older_peak()
    test_the_bounds_are_the_largest_default_and_per_job_ceiling_offered()
    print("test_open_files_learned: PASS")
