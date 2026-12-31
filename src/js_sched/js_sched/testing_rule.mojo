# =============================================================================
# testing_rule.mojo: the helpers of the tests of the flat load predicate.
#
# The port of the helpers of crates/js-sched/tests/admission_rule.rs that more
# than one test file of the Mojo port uses: the worker `node`, the cost a lease
# is charged with its key hash checked and zeroed, the load view of a worker,
# `fill`, and `measured`, with the reading of a worker that has two windows in.
#
# Differences from the Rust code:
# - `measured` answers a `Measured` (the rig and the leases) where Rust answers a
#   tuple;
# - `holds` tells whether an `Optional` holds a figure, where Rust compares with
#   `Some(figure)`.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.admission.counters import Prediction
from js_sched.admission.state import LoadView
from js_sched.scheduler.view import lease_cost, load_view, request
from js_sched.testing_load import GIB, Rig, leases, w, warm
from js_types.sched import LeaseId, Resources, StartLease
from js_types.sched.usage import LeaseCost, key_hash


def node() -> Resources:
    """An 8-core worker with 32 GiB."""
    return Resources.new(8_000, 32 * GIB)


def cost_of(r: Rig, start: StartLease) raises -> Optional[LeaseCost]:
    """The cost `start`'s lease is charged, with its key hash checked against its
    request's key and then zeroed, so a test compares the other figures."""
    var found = lease_cost(r.s, start.lease)
    if not found:
        return Optional[LeaseCost]()
    var cost = found.value()
    var held = request(r.s, start.operation)
    assert_true(Bool(held))
    assert_equal(cost.key_hash, key_hash(held.value().key))
    cost.key_hash = 0
    return Optional[LeaseCost](cost)


def view(r: Rig, name: String) raises -> LoadView:
    """How the registered worker `name` is charged."""
    var got = load_view(r.s, w(name))
    assert_true(Bool(got))
    return got.value().copy()


def fill(mut r: Rig, count: Int, hint: Prediction) raises -> List[LeaseId]:
    """`count` actions that book one core and are predicted at `hint`, placed in
    one round."""
    for _ in range(count):
        _ = r.action(1_000, 8 * GIB, Optional[Prediction](hint))
    return leases(r.tick())


struct Measured(Movable):
    """A rig and the leases it holds on its worker `a`."""

    var r: Rig
    var held: List[LeaseId]

    def __init__(out self, var r: Rig, var held: List[LeaseId]):
        self.r = r^
        self.held = held^


def measured(busy: UInt64, working_set: UInt64) raises -> Measured:
    """A worker `a` holding eight leases predicted at 500 m, with two readings
    in: a baseline and a window of `busy` millicores over them."""
    var r = Rig.on()
    r.up("a", node())
    var held = fill(r, 8, warm(500, 0))
    assert_equal(len(held), 8)
    r.window("a", 0, 0, held)
    r.window("a", busy, working_set, held)
    return Measured(r^, held^)


def holds(found: Optional[UInt32], figure: UInt32) -> Bool:
    """Whether `found` holds `figure`."""
    return Bool(found) and found.value() == figure


def holds(found: Optional[UInt64], figure: UInt64) -> Bool:
    """Whether `found` holds `figure`."""
    return Bool(found) and found.value() == figure
