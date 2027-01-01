# =============================================================================
# test_gpu.mojo: GPUs are booked whole, one lease at a time per GPU.
#
# The port of crates/js-sched/tests/gpu.rs: the tests
# a_one_gpu_node_holds_one_gpu_lease_at_a_time,
# a_gpu_request_waits_for_a_node_with_a_gpu and a_given_up_lease_frees_its_gpu.
#
# Differences from the Rust tests: `booked`, `queued` and `state` are free
# functions of `js_sched.scheduler.view`; a tick whose effects are not grants or
# waiting notices fails the test.
#
# Catches: a GPU booked as if it were shared, a GPU not given back when its lease
# ends or is given up, CPU-only work held back by a booked GPU, a GPU request
# placed on a node without a GPU or with fewer GPUs than it asks for.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.input import Event
from js_sched.scheduler.view import booked, queued, state
from js_sched.state import OpState
from js_sched.testing_rig import Farm, GIB, grants_in, key_n, linux, result_of, w
from js_types.sched import LeaseGrant, LeaseId, LeaseKind, OperationId, Outcome, Qos, Resources
from js_sched.input import Request


def _request(n: UInt8, gpus: UInt64) -> Request:
    """Action `n`, one core and 1 GiB, and `gpus` GPUs."""
    var r = Request.new(
        key_n(n), LeaseKind.Action, Resources.new(1_000, GIB).with_gpus(gpus)
    )
    r.qos = Qos.Ci()
    return r^


struct Harness(Movable):
    """A scheduler at a fixed farm time: nothing here waits on a grace period."""

    var farm: Farm

    def __init__(out self):
        self.farm = Farm(1_000)

    def worker(mut self, name: String, gpus: UInt64) raises:
        """Registers `name` (again) with 8 cores, 16 GiB and `gpus` GPUs."""
        self.farm.up(name, Resources.new(8_000, 16 * GIB).with_gpus(gpus), linux())

    def submit(mut self, waiter: UInt64, var request: Request) raises:
        self.farm.submit_quiet(waiter, request^)

    def tick(mut self) raises -> List[LeaseGrant]:
        """Ticks and returns the grants proposed. A request larger than every
        node waits with a reason; that is checked elsewhere, and skipped here."""
        var effects = self.farm.feed(Event.Tick())
        for e in effects:
            assert_true(e.is_waiting() or (e.is_commit() and Bool(e.record.value().lease)))
        return grants_in(effects)

    def start(mut self, grant: LeaseGrant) raises:
        _ = self.farm.start(grant)

    def finish(mut self, grant: LeaseGrant) raises:
        self.farm.finish(grant, Outcome.Completed(result_of(200)))

    def gpus_booked(self, name: String) -> UInt64:
        return booked(self.farm.s, w(name)).value().gpus


def _one(grants: List[LeaseGrant]) raises -> LeaseGrant:
    assert_equal(len(grants), 1)
    return grants[0].copy()


def test_a_one_gpu_node_holds_one_gpu_lease_at_a_time() raises:
    var h = Harness()
    h.worker("g", 1)
    h.submit(1, _request(1, 1))
    h.submit(2, _request(2, 1))
    var first = _one(h.tick())
    assert_true(first.worker == w("g"))
    assert_equal(h.gpus_booked("g"), UInt64(1))
    # No second GPU lease on a one-GPU node.
    assert_equal(len(h.tick()), 0)

    # The node has room for CPU-only work beside the GPU lease.
    h.submit(3, _request(3, 0))
    var plain = _one(h.tick())
    assert_true(plain.worker == w("g"))
    assert_equal(h.gpus_booked("g"), UInt64(1))

    h.start(first)
    h.finish(first)
    # The GPU did not outlive its lease.
    assert_equal(h.gpus_booked("g"), UInt64(0))
    var second = _one(h.tick())
    assert_true(second.worker == w("g"))
    assert_true(
        state(h.farm.s, second.operation).value()
        == OpState.Leased(second.lease, w("g"), committed=False)
    )


def test_a_gpu_request_waits_for_a_node_with_a_gpu() raises:
    var h = Harness()
    h.worker("a", 0)
    h.worker("b", 1)
    h.submit(1, _request(1, 2))
    h.submit(2, _request(2, 1))
    var one = _one(h.tick())
    assert_true(one.operation == OperationId(value=1))
    assert_true(one.worker == w("b"))
    # The two-GPU request was not placed.
    var waiting = queued(h.farm.s)
    assert_equal(len(waiting), 1)
    assert_true(waiting[0] == OperationId(value=0))
    assert_equal(h.gpus_booked("a"), UInt64(0))

    h.worker("c", 2)
    var two = _one(h.tick())
    assert_true(two.operation == OperationId(value=0))
    assert_true(two.worker == w("c"))
    assert_equal(h.gpus_booked("c"), UInt64(2))


def test_a_given_up_lease_frees_its_gpu() raises:
    var h = Harness()
    h.worker("g", 1)
    h.submit(1, _request(1, 1))
    var grant = _one(h.tick())
    h.start(grant)

    h.worker("g", 1)
    assert_equal(len(h.farm.heartbeat("g", List[LeaseId]())), 0)
    assert_true(state(h.farm.s, grant.operation).value() == OpState.Queued())
    assert_equal(h.gpus_booked("g"), UInt64(0))
    var again = _one(h.tick())
    assert_true(again.operation == grant.operation)
    assert_true(again.worker == w("g"))
    assert_false(again.lease == grant.lease)


def main() raises:
    test_a_one_gpu_node_holds_one_gpu_lease_at_a_time()
    test_a_gpu_request_waits_for_a_node_with_a_gpu()
    test_a_given_up_lease_frees_its_gpu()
    print("test_gpu: PASS")
