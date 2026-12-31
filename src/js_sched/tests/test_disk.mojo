# =============================================================================
# test_disk.mojo: scratch disk is booked by the byte, on the node that has it.
#
# The port of crates/js-sched/tests/disk.rs: the tests
# a_hundred_gib_node_holds_one_sixty_gib_lease_at_a_time and
# a_disk_request_waits_for_a_node_with_the_disk.
#
# Differences from the Rust tests: `booked` and `queued` are free functions of
# `js_sched.scheduler.view`; a tick whose effects are not grants or waiting
# notices fails the test.
#
# Catches: disk booked as if it were shared, so two 60 GiB requests run on a
# 100 GiB node at once; disk not given back when its lease ends, so the next
# request queues for ever; disk-free work held back by a booked disk; a request
# placed on a node with less disk than it asks for, or larger than every node
# being granted anywhere.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.input import Event
from js_sched.scheduler.view import booked, queued
from js_sched.testing_rig import Farm, GIB, grants_in, key_n, linux, result_of, w
from js_types.sched import LeaseGrant, LeaseKind, OperationId, Outcome, Qos, Resources
from js_sched.input import Request


def _request(n: UInt8, disk: UInt64) -> Request:
    """Action `n`, one core and 1 GiB, and `disk` bytes of disk."""
    var r = Request.new(
        key_n(n), LeaseKind.Action, Resources.new(1_000, GIB).with_disk_bytes(disk)
    )
    r.qos = Qos.Ci()
    return r^


struct Harness(Movable):
    """A scheduler at a fixed farm time: nothing here waits on a grace period."""

    var farm: Farm

    def __init__(out self):
        self.farm = Farm(1_000)

    def worker(mut self, name: String, disk: UInt64) raises:
        """Registers `name` (again) with 8 cores, 16 GiB and `disk` bytes of disk."""
        self.farm.up(name, Resources.new(8_000, 16 * GIB).with_disk_bytes(disk), linux())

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

    def disk_booked(self, name: String) -> UInt64:
        return booked(self.farm.s, w(name)).value().disk_bytes


def _one(grants: List[LeaseGrant]) raises -> LeaseGrant:
    assert_equal(len(grants), 1)
    return grants[0].copy()


def test_a_hundred_gib_node_holds_one_sixty_gib_lease_at_a_time() raises:
    var h = Harness()
    h.worker("d", 100 * GIB)
    h.submit(1, _request(1, 60 * GIB))
    h.submit(2, _request(2, 60 * GIB))
    var first = _one(h.tick())
    assert_true(first.worker == w("d"))
    assert_equal(h.disk_booked("d"), 60 * GIB)
    # No second 60 GiB lease on a 100 GiB node.
    assert_equal(len(h.tick()), 0)

    # The node has room for work that names no disk beside the disk lease.
    h.submit(3, _request(3, 0))
    var plain = _one(h.tick())
    assert_true(plain.worker == w("d"))
    assert_equal(h.disk_booked("d"), 60 * GIB)

    h.start(first)
    h.finish(first)
    # The disk did not outlive its lease.
    assert_equal(h.disk_booked("d"), UInt64(0))
    var second = _one(h.tick())
    assert_true(second.worker == w("d"))
    assert_equal(h.disk_booked("d"), 60 * GIB)


def test_a_disk_request_waits_for_a_node_with_the_disk() raises:
    var h = Harness()
    h.worker("a", 10 * GIB)
    h.worker("b", 50 * GIB)
    h.submit(1, _request(1, 80 * GIB))
    h.submit(2, _request(2, 30 * GIB))
    var one = _one(h.tick())
    assert_true(one.operation == OperationId(value=1))
    assert_true(one.worker == w("b"))
    # The 80 GiB request was not placed.
    var waiting = queued(h.farm.s)
    assert_equal(len(waiting), 1)
    assert_true(waiting[0] == OperationId(value=0))
    assert_equal(h.disk_booked("a"), UInt64(0))

    h.worker("c", 100 * GIB)
    var two = _one(h.tick())
    assert_true(two.operation == OperationId(value=0))
    assert_true(two.worker == w("c"))
    assert_equal(h.disk_booked("c"), 80 * GIB)


def main() raises:
    test_a_hundred_gib_node_holds_one_sixty_gib_lease_at_a_time()
    test_a_disk_request_waits_for_a_node_with_the_disk()
    print("test_disk: PASS")
