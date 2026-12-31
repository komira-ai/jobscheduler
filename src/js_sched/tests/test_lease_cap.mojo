# =============================================================================
# test_lease_cap.mojo: a node's lease cap (`Resources.leases`, filled from the
# `action_slots` entry of its node report): the scheduler holds no more
# concurrent Action leases on it than the cap, whatever its CPUs would allow,
# and a node without a cap is placed by CPUs alone.
#
# The port of crates/js-sched/tests/lease_cap.rs.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.input import Event, Input
from js_sched.scheduler.core import Scheduler
from js_sched.scheduler.machine import apply
from js_sched.scheduler.view import leases_on, queued
from js_sched.input import DaemonInstance
from js_sched.testing import GIB, mac_caps, request_kind, result_ref_u64, work_key_of
from js_types.sched import (
    Effect,
    FarmTime,
    LeaseGrant,
    LeaseKind,
    Outcome,
    Resources,
    WaiterId,
    WorkerId,
)
from js_types.sched.usage import LeaseCost


def _node() -> WorkerId:
    return WorkerId.new("mac")


def _capacity(cap: Optional[UInt64]) -> Resources:
    var base = Resources.new(8_000, 32 * GIB)
    if cap:
        return base.with_lease_cap(cap.value())
    return base^


struct Farm(Movable):
    """A scheduler with one 8-core Mac, and the leases it has started and not
    finished."""

    var s: Scheduler
    var secs: UInt64
    var next: UInt64
    var running: List[LeaseGrant]

    def __init__(out self, cap: Optional[UInt64]) raises:
        self.s = Scheduler(1)
        self.secs = 0
        self.next = 0
        self.running = List[LeaseGrant]()
        self.feed(
            Event.WorkerUp(
                _node(),
                DaemonInstance.new("mac"),
                False,
                _capacity(cap),
                mac_caps(),
            )
        )

    def feed(mut self, var event: Event):
        """Feeds `event`, commits what is proposed and records the leases
        started."""
        var now = FarmTime.from_millis(self.secs * 1_000)
        var effects = apply(self.s, Input.new(now, event^))
        while len(effects) > 0:
            var more = List[Effect]()
            for effect in effects:
                if effect.is_commit():
                    var committed = apply(
                        self.s,
                        Input.new(now, Event.Committed(effect.record.value().copy())),
                    )
                    for e in committed:
                        more.append(e.copy())
                elif effect.is_start():
                    var start = effect.start.value().copy()
                    self.running.append(
                        LeaseGrant(
                            lease=start.lease,
                            operation=start.operation,
                            worker=start.worker.copy(),
                            cost=LeaseCost.default(),
                        )
                    )
            effects = more^

    def submit(mut self, count: UInt64) raises:
        self.submit_kind(count, LeaseKind.Action, Resources.new(1_000, GIB))

    def submit_kind(
        mut self, count: UInt64, kind: LeaseKind, resources: Resources
    ) raises:
        for _ in range(count):
            var n = self.next
            self.next += 1
            var request = request_kind(work_key_of("main", n), kind, resources)
            self.feed(Event.Submit(WaiterId(n), request^))
        self.secs += 1
        self.feed(Event.Tick())

    def report(mut self, cap: Optional[UInt64]) raises:
        """The node's capacity becomes `cap` (its report changed on the same
        stream)."""
        self.feed(Event.Capacity(_node(), _capacity(cap), mac_caps()))
        self.secs += 1
        self.feed(Event.Tick())

    def finish_one(mut self):
        """The oldest running lease finishes."""
        var done = self.running.pop(0)
        self.feed(
            Event.Report(
                done.operation,
                done.lease,
                Outcome.Completed(result_ref_u64(1_000_000 + done.operation.value)),
            )
        )
        self.secs += 1
        self.feed(Event.Tick())

    def held(self) -> Int:
        return len(leases_on(self.s, _node()))

    def queued_count(self) -> Int:
        return len(queued(self.s))


def test_a_node_with_two_slots_never_runs_a_third_action_lease() raises:
    var farm = Farm(Optional[UInt64](2))
    farm.submit(6)
    assert_equal(farm.held(), 2)
    assert_equal(farm.queued_count(), 4)
    for i in range(4):
        var left = 3 - i
        farm.finish_one()
        # A slot freed is filled, never exceeded.
        assert_equal(farm.held(), 2)
        assert_equal(farm.queued_count(), left)
    assert_equal(farm.held(), 2)
    farm.finish_one()
    assert_equal(farm.held(), 1)
    farm.finish_one()
    assert_equal(farm.held(), 0)


def test_a_node_without_a_cap_is_placed_by_cpus_alone() raises:
    var farm = Farm(Optional[UInt64]())
    farm.submit(12)
    assert_equal(farm.held(), 8)
    assert_equal(farm.queued_count(), 4)


def test_a_lowered_cap_stops_new_placements_and_keeps_running_leases() raises:
    var farm = Farm(Optional[UInt64](4))
    farm.submit(8)
    assert_equal(farm.held(), 4)

    # Slots dirtied: two left. Four run on; nothing new is placed until under
    # the cap.
    farm.report(Optional[UInt64](2))
    assert_equal(farm.held(), 4)
    farm.finish_one()
    farm.finish_one()
    # Still at the cap: the queue waits.
    assert_equal(farm.held(), 2)
    farm.finish_one()
    # One below the cap, one placed.
    assert_equal(farm.held(), 2)

    # All dirty: running leases stay, nothing new starts.
    farm.report(Optional[UInt64](0))
    assert_equal(farm.held(), 2)
    farm.finish_one()
    farm.finish_one()
    assert_equal(farm.held(), 0)
    # Zero slots is not no cap.
    assert_true(farm.queued_count() > 0)

    # Cleaned: three slots again.
    farm.report(Optional[UInt64](3))
    assert_equal(farm.held(), 3)


def test_a_whole_machine_lease_is_placed_on_an_empty_capped_node_and_blocks_actions() raises:
    var farm = Farm(Optional[UInt64](2))
    farm.submit_kind(1, LeaseKind.WholeMachine, Resources.new(8_000, 32 * GIB))
    assert_equal(farm.held(), 1)
    farm.submit(4)
    # No action beside a whole-machine lease.
    assert_equal(farm.held(), 1)
    farm.finish_one()
    # The actions follow, up to the cap, not to the cores.
    assert_equal(farm.held(), 2)
    assert_equal(farm.queued_count(), 2)


def main() raises:
    test_a_node_with_two_slots_never_runs_a_third_action_lease()
    test_a_node_without_a_cap_is_placed_by_cpus_alone()
    test_a_lowered_cap_stops_new_placements_and_keeps_running_leases()
    test_a_whole_machine_lease_is_placed_on_an_empty_capped_node_and_blocks_actions()
