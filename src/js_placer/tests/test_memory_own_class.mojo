# =============================================================================
# test_memory_own_class.mojo: a job whose own class has kept memory runs is
# charged by that class's curve alone, under `--placement-curves on`: its term
# ends where its class's runs end, and a job that has outlived every one of them
# is charged its class's flat figure for as long as it runs. Neither is read by
# the curve of its target class, whose long part is the target's largest compiles.
#
# The port of crates/js-sched-placer/src/memory_own_class_tests.rs: the tests
# a_job_of_a_short_action_is_charged_nothing_past_its_actions_runs,
# a_job_past_all_its_actions_runs_is_charged_its_actions_flat_figure,
# a_host_of_thirty_short_jobs_started_apart_admits_a_thirty_first and
# a_new_action_is_read_by_its_target_class.
#
# The shape is that of one large target on the build farm whose actions peak at 6
# MB to 38 GB, most at 2 to 3 GB, while its biggest compile peaks at 48 GB late in
# its run. Here the target's `big` action ran three times at 48 GiB for 80 minutes
# (75 points of 64 s) and its `small` action three times at 2 GiB for 5 minutes
# (75 points of 4 s).
#
# Differences from Rust:
#
#   - The rig is `testing_memory.mojo`'s; a tuple argument is separate arguments.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import Booked, JobId, JobRecord, JobSpec
from js_placer.engine import Engine
from js_placer.sizes_class import Curves
from js_placer.sizes_observe_on import observe
from js_placer.testing import Tables
from js_placer.testing_curves import memory_run_of, queued_spec, run_booking, spec_of_action
from js_placer.testing_memory import (
    BIG,
    assert_list,
    bytes_list,
    charge,
    ms_list,
    naming,
    names_of,
    open_of,
    placed_on,
    running,
    walk,
    world,
)
from js_sizing import GIB

# The farm time of the walks, in milliseconds.
comptime NOW_MS: UInt64 = 5_000_000
# The host's name.
comptime HOST = "build-1"
# What the host books: room for thirty-one of the small action's jobs and not for one of the big action's.
comptime ROOM: UInt64 = 70 * GIB
# The `size-class` label of the target both actions belong to.
comptime TARGET = "sdk.mojo-compile.build"
# The `size-fallback` label of every compile: its kind.
comptime KIND = "mojo-compile.build.kind"
# The action whose runs are the target's largest compiles.
comptime BIG_ACTION = "komira//src/sdk:sdk mojo_compile build/tests/sdk/big"
# The action of the target whose runs are short and small.
comptime SMALL_ACTION = "komira//src/sdk:sdk mojo_compile build/tests/sdk/small"
# An action of the target that has kept no run.
comptime NEW_ACTION = "komira//src/sdk:sdk mojo_compile build/tests/sdk/new"
# Where the small action's runs end: 75 points of 4 s.
comptime SMALL_ENDS_MS: UInt64 = 300_000
# Where the big action's runs end: 75 points of 64 s.
comptime BIG_ENDS_MS: UInt64 = 4_800_000


def _offer(memory: Optional[UInt64]) -> List[Tuple[String, Optional[UInt64]]]:
    # The offer of the host alone, held to `memory`.
    var out = List[Tuple[String, Optional[UInt64]]]()
    out.append(Tuple[String, Optional[UInt64]](String(HOST), memory))
    return out^


def _spec_of(action: String) raises -> JobSpec:
    # The spec of a job of `action`.
    return spec_of_action(action, TARGET, KIND)


def _queued(mut tables: Tables, id: String, action: String) raises -> JobRecord:
    # The queued job `id` of `action`.
    return queued_spec(tables, id, _spec_of(action))


struct _Farm(Movable):
    var engine: Engine
    var tables: Tables

    def __init__(out self) raises:
        # An engine over `HOST`, taught the big action's three runs and the small action's three.
        var w = world(Curves.On, naming(names_of(HOST)), names_of(HOST), BIG)
        var big = List[UInt32]()
        var small = List[UInt32]()
        for _ in range(75):
            big.append(48 * 1024)
            small.append(2 * 1024)
        for pass_ in range(2):
            var action = String(BIG_ACTION) if pass_ == 0 else String(SMALL_ACTION)
            var every = UInt32(64) if pass_ == 0 else UInt32(4)
            for n in range(3):
                var id = "run-" + String(n) + "-" + String(action.byte_length())
                var points = big.copy() if pass_ == 0 else small.copy()
                var run = memory_run_of(w.tables, id, _spec_of(action), every, points)
                assert_true(observe(w.engine.sizes, run, run_booking()), id)
        self.tables = Tables()
        self.engine = w^.split(self.tables)


def _no_booked() -> List[Tuple[String, Booked]]:
    return List[Tuple[String, Booked]]()


def _one(var job: JobRecord) -> List[JobRecord]:
    var out = List[JobRecord]()
    out.append(job^)
    return out^


def _charged_new(action: String, at_ms: List[UInt64]) raises -> List[UInt64]:
    # What the job `job_00`, placed by a walk that offers it alone, is charged `at_ms` after its start.
    var farm = _Farm()
    var job = _queued(farm.tables, "job_00", action)
    var open = open_of(_offer(Optional[UInt64](ROOM)))
    var decided = walk(farm.engine, _one(job^), open, _no_booked(), NOW_MS)
    var placed = placed_on(decided)
    assert_equal(len(placed), 1)
    assert_equal(placed[0], "job_00@" + String(HOST))
    var held = charge(farm.engine, HOST).value().copy()
    var id = JobId.parse("job_00")
    var out = List[UInt64]()
    for at in at_ms:
        out.append(held.job_at(id, at).value())
    return out^


# Asserts a job of the small action, whose runs all end by 5 minutes at 2 GiB under a target whose
# big action holds 48 GiB for 80 minutes, is charged 2 GiB to the end of its class's runs and
# nothing after it, at the walk that places it. Catches the job read past its class's runs by its
# target's curve, which charges it 48 GiB from the 5th minute to the 80th.
def test_a_job_of_a_short_action_is_charged_nothing_past_its_actions_runs() raises:
    var at = ms_list(0, Int(SMALL_ENDS_MS) - 1, Int(SMALL_ENDS_MS), 3_600_000, Int(BIG_ENDS_MS) - 1)
    var held = _charged_new(SMALL_ACTION, at)
    assert_list(held, bytes_list(2 * GIB, 2 * GIB, 0, 0, 0))


# Asserts a job of the small action 6 minutes old, past all its class's runs, is charged its
# class's flat 2 GiB for as long as it runs (at its start, 1 minute and 79 minutes on), and not
# its target's 48 GiB. Catches the overdue job read by its target's curve at its age.
def test_a_job_past_all_its_actions_runs_is_charged_its_actions_flat_figure() raises:
    var farm = _Farm()
    var job = _queued(farm.tables, "job_00", SMALL_ACTION)
    var open = open_of(_offer(Optional[UInt64](ROOM)))
    var booked = running(
        farm.engine, HOST, "job_00", Optional[JobRecord](job^), 2 * GIB, Optional[UInt64](360_000)
    )
    var on = List[Tuple[String, Booked]]()
    on.append(Tuple[String, Booked](String(HOST), booked^))
    _ = walk(farm.engine, List[JobRecord](), open, on, NOW_MS)
    var held = charge(farm.engine, HOST).value().copy()
    var id = JobId.parse("job_00")
    var at = ms_list(0, 60_000, 79 * 60_000)
    for ms in at:
        assert_equal(held.job_at(id, ms).value(), 2 * GIB)


# Asserts a host running thirty jobs of the small action, started 20 s apart (the older half past
# its class's runs), admits a thirty-first: the sum is 60 GiB now and 62 GiB with the new job, of
# the 70 GiB the host books. Catches every one of them charged the target's 48 GiB at some
# offset, which refuses the thirty-first as `memory-curve`.
def test_a_host_of_thirty_short_jobs_started_apart_admits_a_thirty_first() raises:
    var farm = _Farm()
    var open = open_of(_offer(Optional[UInt64](ROOM)))
    var booked = List[Tuple[String, Booked]]()
    for n in range(30):
        var name = "live_" + (String("0") if n < 10 else String("")) + String(n)
        var job = _queued(farm.tables, name, SMALL_ACTION)
        var on = running(
            farm.engine, HOST, name, Optional[JobRecord](job^), 2 * GIB, Optional[UInt64](UInt64(n) * 20_000)
        )
        booked.append(Tuple[String, Booked](String(HOST), on^))
    var next = _queued(farm.tables, "next_00", SMALL_ACTION)
    var decided = walk(farm.engine, _one(next^), open, booked, NOW_MS)
    var placed = placed_on(decided)
    assert_equal(len(placed), 1)
    assert_equal(placed[0], "next_00@" + String(HOST))


# Asserts a new action of the target, whose own class has kept no run, is read as before: by its
# target class's curve, which at each moment is the largest mean over the runs that go on: at the
# start the small action's runs are 2 GiB and the big action's 48 GiB, so the mean of all six
# (25 GiB) is below the mean of the three that go on past the 5th minute, and the new action is
# charged the latter, 48 GiB, from its start to the end of the big action's runs, 80 minutes, and
# nothing after. Catches the young job charged the mean of the runs still running, 25 GiB for its
# first 5 minutes, which books it less than the runs that go on will use.
def test_a_new_action_is_read_by_its_target_class() raises:
    var held = _charged_new(NEW_ACTION, ms_list(0, 400_000, Int(BIG_ENDS_MS) - 1, Int(BIG_ENDS_MS)))
    assert_list(held, bytes_list(48 * GIB, 48 * GIB, 48 * GIB, 0))


def main() raises:
    test_a_job_of_a_short_action_is_charged_nothing_past_its_actions_runs()
    test_a_job_past_all_its_actions_runs_is_charged_its_actions_flat_figure()
    test_a_host_of_thirty_short_jobs_started_apart_admits_a_thirty_first()
    test_a_new_action_is_read_by_its_target_class()
    print("test_memory_own_class: PASS")
