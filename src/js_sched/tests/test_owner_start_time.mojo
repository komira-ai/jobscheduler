# =============================================================================
# test_owner_start_time.mojo: when a request that needs a whole worker can start
# there: once the worker holds no lease, so its start time on a worker is the
# latest end of the worker's leases, the drain order's tail. That holds for an
# action that owns its worker as for a whole-machine request: neither needs only
# part of a worker, so neither is held by when enough of a worker's cores free
# up, the start time of a blocked head (test_head_start_time.mojo). Every time
# is farm time fed to the scheduler.
#
# The port of crates/js-sched/tests/owner_start_time.rs: the tests
# `an_owner_action_holds_the_worker_that_empties_first_not_the_one_with_free_cores`
# and `a_whole_machine_request_starts_when_the_worker_empties`.
#
# Differences from the Rust tests: the rig is `js_sched.testing_whole`; the
# layout is a struct `Layout` of the grants of `a`'s leases and `b`'s short one.
# =============================================================================

from std.testing import assert_false, assert_true

from js_sched.scheduler.core import Scheduler, with_load_config, with_whole_node
from js_sched.scheduler.view import next_operation
from js_sched.testing_whole import Farm, booked, request, secs, w
from js_types.sched import LeaseGrant, LeaseKind, OperationId, WorkerId
from js_whole import WholeNodeConfig


struct Layout(Movable):
    """The grants of `a`'s leases, then `b`'s short one."""

    var on_a: List[LeaseGrant]
    var short: LeaseGrant

    def __init__(out self, var on_a: List[LeaseGrant], var short: LeaseGrant):
        self.on_a = on_a^
        self.short = short^


def _with_settings() -> Farm:
    var s = Scheduler(1)
    with_load_config(s, booked())
    with_whole_node(s, WholeNodeConfig.dedicated(Optional[UInt64](UInt64(4))))
    return Farm(s^)


def _full_but_short_and_free_but_long(mut f: Farm) raises -> Layout:
    """Two 8-core workers. `a` runs seven one-core leases that all end at 200 s,
    so it is nearly full but empties first. `b` runs two: one ends at 100 s, the
    other at 900 s, so it has the cores now and frees more at 100 s, but empties
    last."""
    f.worker("a")
    f.worker("b")
    var on_a = List[LeaseGrant]()
    for _ in range(7):
        on_a.append(f.lease_on("a", secs(200)))
    var short = f.lease_on("b", secs(100))
    _ = f.lease_on("b", secs(900))
    return Layout(on_a^, short^)


struct Ran(Movable):
    """What `_run_to_a_empty` saw: whether the operation was granted at 100 s,
    and the worker it is granted at 200 s."""

    var granted_early: Bool
    var granted: Optional[WorkerId]

    def __init__(out self, granted_early: Bool, var granted: Optional[WorkerId]):
        self.granted_early = granted_early
        self.granted = granted^


def _run_to_a_empty(mut f: Farm, layout: Layout, operation: OperationId) raises -> Ran:
    """Runs the farm to 100 s, when `b`'s short lease ends, then to 200 s, when
    `a`'s end."""
    var early = f.advance(100_000)
    f.finish(layout.short)
    for g in f.grants():
        early.append(g.copy())
    var granted_early = False
    for g in early:
        if g.operation == operation:
            granted_early = True
    var late = f.advance(200_000)
    for grant in layout.on_a:
        f.finish(grant)
    for g in f.grants():
        late.append(g.copy())
    var granted = Optional[WorkerId]()
    for g in late:
        if g.operation == operation and not granted:
            granted = Optional[WorkerId](g.worker.copy())
    return Ran(granted_early, granted^)


def _is(got: Optional[WorkerId], name: String) -> Bool:
    return Bool(got) and got.value() == w(name)


def test_an_owner_action_holds_the_worker_that_empties_first_not_the_one_with_free_cores() raises:
    var f = _with_settings()
    var layout = _full_but_short_and_free_but_long(f)
    f.next_n += 1
    var owner = next_operation(f.s)
    var owning = request(f.next_n, LeaseKind.Action)
    owning.whole_worker = True
    owning.pin = Optional[WorkerId]()
    f.submit(owning^)
    assert_true(len(f.grants()) == 0, "no worker is empty")
    assert_true(_is(f.held_for(owner), "a"))
    var ran = _run_to_a_empty(f, layout, owner)
    assert_false(ran.granted_early, "b still runs a lease at 100 s")
    assert_true(_is(ran.granted, "a"))


def test_a_whole_machine_request_starts_when_the_worker_empties() raises:
    var f = _with_settings()
    var layout = _full_but_short_and_free_but_long(f)
    var whole = f.whole()
    assert_true(_is(f.held_for(whole), "a"))
    var ran = _run_to_a_empty(f, layout, whole)
    assert_false(ran.granted_early, "no worker is empty at 100 s")
    assert_true(_is(ran.granted, "a"))


def main() raises:
    test_an_owner_action_holds_the_worker_that_empties_first_not_the_one_with_free_cores()
    test_a_whole_machine_request_starts_when_the_worker_empties()
    print("test_owner_start_time: PASS")
