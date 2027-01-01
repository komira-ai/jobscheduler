# =============================================================================
# testing_profile.mojo: the helpers of the tests of the shape guard and of the
# settings left to the owner (`test_admission_profile_guard_a.mojo` and
# `_b.mojo`).
#
# The port of the functions of crates/js-sched/tests/admission_profile_guard.rs
# that are not tests: `run`, `shape_key` and `guarded`. The rig itself
# (`cluster`, `place`, `ahead`, `flat_ws`, `quiet_busy_at`) is `testing_load`.
#
# Differences from the Rust code:
# - `cores` builds the list of per-minute millicores a curve is made from;
# - `assert_runs` reads the pair of runs left that the guard keeps for a key and
#   asserts both figures, with the message of the Rust assertion;
# - `reading_of` is a window of one lease at one age whose minute 0 is given.
# =============================================================================

from std.testing import assert_equal

from js_sched.admission.config import LoadConfig
from js_sched.admission.counters import Prediction
from js_sched.admission.`guard` import RunsLeft
from js_sched.scheduler.memory import set_size_key
from js_sched.scheduler.view import next_operation, shape_demoted_runs
from js_sched.testing_load import GIB, LeaseAge, Rig, cluster, flat_ws, minute, place, warm
from js_types.sched import LeaseId, Outcome, StartLease, WorkKey
from js_types.sched.usage import LeaseMinute, key_hash


def cores(*values: UInt32) -> List[UInt32]:
    """The per-minute millicores given, in order."""
    var out = List[UInt32]()
    for v in values:
        out.append(v)
    return out^


def ids(*leases: LeaseId) -> List[LeaseId]:
    """The leases given, in order."""
    var out = List[LeaseId]()
    for lease in leases:
        out.append(lease.copy())
    return out^


def reading_of(
    mut r: Rig,
    lease: LeaseId,
    busy_milli: UInt64,
    working_set: UInt64,
    mean: UInt32,
    minute_ws: UInt64,
):
    """One window on worker `a` that covers `lease` (one minute old) and
    carries its minute 0 as having used `mean` millicores and `minute_ws`
    bytes."""
    var seen = List[LeaseMinute]()
    seen.append(minute(lease, 0, mean, minute_ws))
    var ages = List[LeaseAge]()
    ages.append(LeaseAge(lease, 1))
    r.window_clocked("a", busy_milli, working_set, ids(lease), ages^, seen^)


def run(mut r: Rig, key: String, mean: UInt32, end: Optional[Outcome]) raises -> StartLease:
    """One run of `key` (predicted at 20 cores, so the curve is floored at 15):
    placed, and the agent sends its minute 0 as having used `mean` millicores,
    then it ends as `end` (empty: completed)."""
    var start = place(r, key, warm(20_000, 2 * GIB))
    reading_of(r, start.lease, 5_000, GIB, mean, GIB)
    if end:
        r.end(start, end.value().copy())
    else:
        r.finish(start)
    return start^


def shape_key(key: String) -> UInt64:
    """The key the guard judges the runs of `key` under."""
    return key_hash(WorkKey.new("load", key))


def guarded() raises -> Rig:
    """A cluster whose key `g` has a curve of quiet minutes, busy at minute 2."""
    var r = cluster(LoadConfig())
    r.set_curve("g", flat_ws(cores(10_000, 10_000, 70_000, 10_000), GIB), 5)
    return r^


def assert_runs(r: Rig, key: UInt64, cpu: UInt32, memory: UInt32, msg: String = "") raises:
    """Asserts the runs left that the guard charges `key` flat in CPU and in
    memory."""
    assert_pair(shape_demoted_runs(r.s, key), cpu, memory, msg)


def assert_pair(got: RunsLeft, cpu: UInt32, memory: UInt32, msg: String = "") raises:
    """Asserts the pair of runs left `got`."""
    assert_equal(got.cpu, cpu, msg + " (cpu)")
    assert_equal(got.mem, memory, msg + " (memory)")


def place_sized(mut r: Rig, key: String, size_key: UInt64, hint: Prediction) raises -> StartLease:
    """Places one action of `key` predicted at `hint` whose operation is named
    under the size key `size_key`."""
    var operation = next_operation(r.s)
    set_size_key(r.s, operation, size_key)
    return place(r, key, hint)


def finish_again(mut r: Rig):
    """Finishes every run the next round starts: a run that is run again."""
    var again = r.tick()
    for start in again:
        r.finish(start)
