# =============================================================================
# testing_score_pool.mojo: helpers shared by the placement-score simulations z
# and ad, over the load rig.
#
# The port of crates/js-sched/tests/support_score_z_ad/mod.rs: `host`, `on`,
# `hold` and `place`.
#
# Differences from the Rust code:
# - `hold` and `place` raise an `Error` where Rust's `assert!` panics.
# - `on` answers the names as `String` values.
# =============================================================================

from std.testing import assert_equal

from js_sched.admission.counters import Prediction
from js_sched.input import Event
from js_sched.testing_load import GIB, Rig, w
from js_types.sched import Resources, StartLease


def host(memory_gib: UInt64) -> Resources:
    """An 88-thread host with `memory_gib` GiB of memory."""
    return Resources.new(88_000, memory_gib * GIB)


def on(starts: List[StartLease]) -> List[String]:
    """The names of the workers `starts` went to, in order."""
    var out = List[String]()
    for s in starts:
        out.append(s.worker.as_str())
    return out^


def hold(mut r: Rig, worker: String, others: List[String], count: Int, hint: Prediction) raises:
    """Puts `count` actions charged `hint` on `worker`: the other workers are
    cordoned for the round, so the predicate leaves one worker and the placement
    is forced. The request limit is the predicted memory (at least one GiB)."""
    for other in others:
        _ = r.feed(Event.Cordon(w(other)))
    var limit = max(hint.memory_bytes, GIB)
    for _ in range(count):
        _ = r.action(hint.cpu_millis, limit, Optional[Prediction](hint))
    var names = on(r.tick())
    assert_equal(len(names), count, "forced onto " + worker)
    for name in names:
        assert_equal(name, worker, "forced onto " + worker)
    for other in others:
        _ = r.feed(Event.Uncordon(w(other)))


def place(mut r: Rig, hint: Prediction) raises -> String:
    """Submits one action charged `hint` and runs a round; the worker it went
    to."""
    _ = r.action(hint.cpu_millis, max(hint.memory_bytes, GIB), Optional[Prediction](hint))
    var starts = r.tick()
    assert_equal(len(starts), 1, "the lease was placed, never refused")
    return starts[0].worker.as_str()
