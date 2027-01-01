# =============================================================================
# test_vm_slots.mojo: VM slots on a Mac: the slots and the memory a VM books, and
# the leases that never share a Mac with one.
#
# The port of crates/js-sched/tests/vm_slots.rs: the tests
# a_third_vm_waits_for_a_slot, a_mac_without_slots_takes_no_vm_and_the_caller_is_told,
# a_vm_and_a_whole_machine_lease_never_share_a_mac, vm_memory_is_never_overcommitted,
# a_vm_waits_for_the_memory_actions_hold,
# a_mac_that_goes_away_and_returns_takes_its_vms_again,
# a_vm_at_the_whole_macs_memory_runs_alone,
# a_vm_with_a_free_vm_slot_but_no_free_lease_slot_is_refused and
# a_vm_with_a_free_lease_slot_but_no_free_vm_slot_is_refused.
#
# Differences from the Rust tests:
# - `LEASE_GRACE` is `LEASE_GRACE_NS` nanoseconds, and the farm time is in
#   milliseconds.
#
# Catches: a third VM placed on a Mac that has two slots, a slot not given back
# when its VM ends, a VM placed on a Mac that reports no slot, a whole-machine
# lease beside a running VM or the reverse, a VM's memory not counted against what
# other leases hold, a VM refused for good when its only Mac is away, a VM at the
# host's memory placed beside another lease, and the VM checks skipping the lease
# cap or the slot count.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import CapEntry, node_caps_from_report
from js_sched.fence import LEASE_GRACE_NS
from js_sched.input import Event
from js_sched.scheduler.view import booked as booked_of
from js_sched.testing_rig import Farm, GIB, entry, key_n, result_of, w
from js_sched.input import Request
from js_types.sched import (
    FarmTime,
    LeaseGrant,
    LeaseKind,
    Outcome,
    Qos,
    Resources,
)


def _mac_resources() -> Resources:
    """What the server books on a 12-core, 32 GiB Mac that reports two VM
    slots, after the default host floor of 2 cores and 8 GiB."""
    return Resources.new(10_000, 24 * GIB).with_vms(2)


def _request(n: UInt8, kind: LeaseKind, var resources: Resources) -> Request:
    var r = Request.new(key_n(n), kind, resources^)
    r.qos = Qos.Ci()
    return r^


def _vm(n: UInt8, mem_gib: UInt64) -> Request:
    """A VM of 4 cores and `mem_gib` GiB."""
    return _request(n, LeaseKind.Vm, Resources.new(4_000, mem_gib * GIB).with_vms(1))


def _action(n: UInt8, mem_gib: UInt64) -> Request:
    """An action of 1 core and `mem_gib` GiB."""
    return _request(n, LeaseKind.Action, Resources.new(1_000, mem_gib * GIB))


def _whole(n: UInt8) -> Request:
    return _request(n, LeaseKind.WholeMachine, _mac_resources())


struct Ticked(Movable):
    """The grants a tick proposed, and the reasons it gave operations that
    wait."""

    var grants: List[LeaseGrant]
    var reasons: List[String]

    def __init__(out self):
        self.grants = List[LeaseGrant]()
        self.reasons = List[String]()


struct Harness(Movable):
    var farm: Farm

    def __init__(out self):
        self.farm = Farm(1_000)

    def mac(mut self, name: String, capacity: Resources) raises:
        """Registers `name`, a Mac of `capacity` that runs VMs, actions and
        whole-machine leases."""
        var report = List[CapEntry]()
        report.append(entry("arch", "arm64"))
        report.append(entry("os", "macos"))
        var drivers = List[String]()
        drivers.append("native")
        drivers.append("native-whole-machine")
        drivers.append("vm")
        self.farm.up(name, capacity, node_caps_from_report(report).with_drivers(drivers))

    def submit(mut self, waiter: UInt64, var request: Request) raises:
        self.farm.submit_quiet(waiter, request^)

    def tick(mut self) raises -> Ticked:
        """Ticks, commits and starts every grant proposed; the grants, and the
        reasons given to operations that wait."""
        var out = Ticked()
        for effect in self.farm.feed(Event.Tick()):
            if effect.is_commit() and effect.record.value().lease:
                out.grants.append(effect.record.value().lease.value().copy())
            elif effect.is_waiting():
                if effect.waiting.value().reason:
                    out.reasons.append(effect.waiting.value().reason.value())
            else:
                assert_true(False, "a tick proposed another effect")
        for grant in out.grants:
            _ = self.farm.start(grant)
        return out^

    def finish(mut self, grant: LeaseGrant) raises:
        """Reports `grant` completed and commits the result, which frees what it
        booked."""
        var proposed = self.farm.feed(
            Event.Report(grant.operation, grant.lease, Outcome.Completed(result_of(200)))
        )
        assert_equal(len(proposed), 1)
        assert_true(proposed[0].is_commit())
        _ = self.farm.feed(Event.Committed(proposed[0].record.value().copy()))

    def grants(mut self) raises -> List[LeaseGrant]:
        """Ticks; the grants proposed."""
        var ticked = self.tick()
        var out = List[LeaseGrant]()
        for g in ticked.grants:
            out.append(g.copy())
        return out^

    def booked(self, name: String) -> Resources:
        return booked_of(self.farm.s, w(name)).value().copy()

    def tick_at(mut self, millis: UInt64) raises -> Ticked:
        """Moves farm time to `millis` and ticks."""
        self.farm.now = FarmTime.from_millis(millis)
        return self.tick()


def test_a_third_vm_waits_for_a_slot() raises:
    var h = Harness()
    h.mac("mac", _mac_resources())
    for n in range(1, 4):
        h.submit(UInt64(n), _vm(UInt8(n), 8))
    var first = h.tick()
    # Two slots, two VMs.
    assert_equal(len(first.grants), 2)
    assert_equal(h.booked("mac").vms, UInt64(2))
    # The third VM is servable.
    assert_equal(len(first.reasons), 0)
    # No third VM beside two.
    assert_equal(len(h.grants()), 0)
    h.finish(first.grants[0])
    assert_equal(h.booked("mac").vms, UInt64(1))
    # The freed slot goes to the third VM.
    assert_equal(len(h.grants()), 1)
    assert_equal(h.booked("mac").vms, UInt64(2))


def test_a_mac_without_slots_takes_no_vm_and_the_caller_is_told() raises:
    var h = Harness()
    h.mac("mac", Resources.new(12_000, 32 * GIB))
    h.submit(1, _vm(1, 8))
    var ticked = h.tick()
    assert_equal(len(ticked.grants), 0)
    assert_equal(len(ticked.reasons), 1)
    assert_true("VM slot" in ticked.reasons[0])


def test_a_vm_and_a_whole_machine_lease_never_share_a_mac() raises:
    var h = Harness()
    h.mac("mac", _mac_resources())
    h.submit(1, _whole(1))
    h.submit(2, _vm(2, 8))
    var grants = h.grants()
    assert_equal(len(grants), 1)
    # It books the whole Mac.
    assert_true(h.booked("mac") == _mac_resources())
    # No VM beside a whole-machine lease.
    assert_equal(len(h.grants()), 0)
    h.finish(grants[0])
    var next = h.grants()
    assert_equal(len(next), 1)

    h.submit(3, _whole(3))
    # No whole-machine lease beside a VM.
    assert_equal(len(h.grants()), 0)
    h.finish(next[0])
    # The Mac is free again.
    assert_equal(len(h.grants()), 1)


def test_vm_memory_is_never_overcommitted() raises:
    var h = Harness()
    h.mac("mac", _mac_resources())
    h.submit(1, _vm(1, 14))
    h.submit(2, _vm(2, 14))
    # 28 GiB of VMs on 24 GiB.
    assert_equal(len(h.grants()), 1)
    assert_equal(h.booked("mac").memory_bytes, 14 * GIB)
    h.submit(3, _vm(3, 10))
    # 10 GiB fits in the 10 left.
    assert_equal(len(h.grants()), 1)
    assert_equal(h.booked("mac").memory_bytes, 24 * GIB)

    # The pool is not held back by a VM's memory.
    h.submit(4, _action(4, 8))
    assert_equal(len(h.grants()), 1)


def test_a_vm_waits_for_the_memory_actions_hold() raises:
    var h = Harness()
    h.mac("mac", _mac_resources())
    h.submit(1, _action(1, 20))
    var grants = h.grants()
    assert_equal(len(grants), 1)
    h.submit(2, _vm(2, 8))
    # 8 GiB of VM on the 4 GiB left.
    assert_equal(len(h.grants()), 0)
    h.finish(grants[0])
    # The memory is free: the VM runs.
    assert_equal(len(h.grants()), 1)


def test_a_mac_that_goes_away_and_returns_takes_its_vms_again() raises:
    var h = Harness()
    h.mac("mac", _mac_resources())
    h.submit(1, _vm(1, 8))
    assert_equal(len(h.grants()), 1)

    # Silent past the lease grace: the lease goes back to the queue, and no
    # worker is connected, so the verdict says so.
    var gone = 1_000 + LEASE_GRACE_NS // 1_000_000 + 1_000
    var away = h.tick_at(gone)
    assert_equal(len(away.grants), 0)
    assert_equal(len(away.reasons), 1)
    assert_equal(away.reasons[0], "no worker is connected")

    # It returns, and the queued VM runs.
    h.mac("mac", _mac_resources())
    assert_equal(len(h.grants()), 1)
    assert_equal(h.booked("mac").vms, UInt64(1))


def test_a_vm_at_the_whole_macs_memory_runs_alone() raises:
    var h = Harness()
    h.mac("mac", _mac_resources())
    h.submit(1, _action(1, 0))
    var grants = h.grants()
    assert_equal(len(grants), 1)
    h.submit(2, _vm(2, 24))
    # No VM at the host's memory beside an action.
    assert_equal(len(h.grants()), 0)
    h.finish(grants[0])
    # The empty Mac takes it.
    assert_equal(len(h.grants()), 1)
    assert_equal(h.booked("mac").memory_bytes, 24 * GIB)


def test_a_vm_with_a_free_vm_slot_but_no_free_lease_slot_is_refused() raises:
    var h = Harness()
    h.mac("mac", _mac_resources().with_lease_cap(1))
    h.submit(1, _action(1, 1))
    h.submit(2, _vm(2, 8))
    var grants = h.grants()
    # One lease slot, one lease.
    assert_equal(len(grants), 1)
    # A VM slot is free.
    assert_equal(h.booked("mac").vms, UInt64(0))
    # No VM past the lease cap.
    assert_equal(len(h.grants()), 0)
    h.finish(grants[0])
    # The freed lease slot goes to the VM.
    assert_equal(len(h.grants()), 1)
    assert_equal(h.booked("mac").vms, UInt64(1))


def test_a_vm_with_a_free_lease_slot_but_no_free_vm_slot_is_refused() raises:
    var h = Harness()
    h.mac("mac", _mac_resources().with_vms(1).with_lease_cap(3))
    h.submit(1, _vm(1, 8))
    h.submit(2, _vm(2, 8))
    # One VM slot, one VM.
    assert_equal(len(h.grants()), 1)
    assert_equal(h.booked("mac").vms, UInt64(1))
    # No second VM on one VM slot.
    assert_equal(len(h.grants()), 0)
    h.submit(3, _action(3, 1))
    h.submit(4, _action(4, 1))
    h.submit(5, _action(5, 1))
    # The VM books one of the three lease slots.
    assert_equal(len(h.grants()), 2)


def main() raises:
    test_a_third_vm_waits_for_a_slot()
    test_a_mac_without_slots_takes_no_vm_and_the_caller_is_told()
    test_a_vm_and_a_whole_machine_lease_never_share_a_mac()
    test_vm_memory_is_never_overcommitted()
    test_a_vm_waits_for_the_memory_actions_hold()
    test_a_mac_that_goes_away_and_returns_takes_its_vms_again()
    test_a_vm_at_the_whole_macs_memory_runs_alone()
    test_a_vm_with_a_free_vm_slot_but_no_free_lease_slot_is_refused()
    test_a_vm_with_a_free_lease_slot_but_no_free_vm_slot_is_refused()
    print("test_vm_slots: PASS")
