# =============================================================================
# test_input.mojo: `Request`, one execution request as the front submits it.
#
# crates/js-sched/src/input.rs has no test of its own for `Request`. These
# tests run its methods: `fence` for each value of `hermetic`, `owns_worker`
# for each lease kind and flag, `demand` (a request that owns its worker
# leaves out CPUs and memory, and keeps every other field), `joinable` for
# each of its three conditions, `new`'s defaults, and the equality, field by
# field. `runnable_on` and `serves` are tested in test_input_runnable.mojo, `Event`,
# `Input` and `DaemonInstance` in test_input_event.mojo.
#
# Catches: a hermetic request that self-fences or a networked one that runs
# on; `whole_worker` honoured for a lease kind other than an action; a demand
# that zeroes the wrong fields or none, or zeroes a request that owns no
# worker; a joinable test that ignores `hermetic`, `do_not_cache` or `pin`; an
# equality that ignores a field.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import CapEntry
from js_caps import Request as Needs
from js_sched.input import Request
from js_types.sched import FencePolicy, LeaseKind, Qos, Resources, WorkKey, WorkerId


def _res() -> Resources:
    return Resources(
        cpu_millis=UInt64(2000),
        memory_bytes=UInt64(4096),
        gpus=UInt64(1),
        vms=UInt64(2),
        disk_bytes=UInt64(777),
        leases=Optional[UInt64](UInt64(9)),
    )


def _req(kind: LeaseKind) -> Request:
    return Request.new(WorkKey.new("c", "d"), kind, _res())


# Catches: a test request that is not a plain hermetic, cacheable, unpinned
# action.
def test_new_defaults() raises:
    var r = _req(LeaseKind.Vm)
    assert_true(r.key == WorkKey.new("c", "d"))
    assert_true(r.qos == Qos.Batch())
    assert_true(r.kind == LeaseKind.Vm)
    assert_true(r.resources == _res())
    assert_true(r.needs == Needs())
    assert_true(r.hermetic)
    assert_false(r.do_not_cache)
    assert_false(r.whole_worker)
    assert_false(Bool(r.pin))


# Catches: a hermetic request that self-fences, or a networked one that runs
# on through a lost connection.
def test_a_hermetic_request_runs_on_and_a_networked_one_self_fences() raises:
    var r = _req(LeaseKind.Action)
    assert_true(r.fence() == FencePolicy.RunOn)
    r.hermetic = False
    assert_true(r.fence() == FencePolicy.SelfFence)


# Catches: `whole_worker` honoured for a lease kind other than an action, or
# an action that owns its worker without it.
def test_only_an_action_with_whole_worker_owns_its_worker() raises:
    var kinds = LeaseKind.all()
    for k in kinds:
        var r = _req(k)
        assert_false(r.owns_worker())
        r.whole_worker = True
        assert_equal(r.owns_worker(), k == LeaseKind.Action)
    var action = _req(LeaseKind.Action)
    assert_false(action.owns_worker())
    action.whole_worker = True
    assert_true(action.owns_worker())


# Catches: a demand that zeroes the wrong fields or none, or zeroes a request
# that owns no worker.
def test_demand_leaves_out_cpu_and_memory_only_for_a_request_that_owns_its_worker() raises:
    var r = _req(LeaseKind.Action)
    assert_true(r.demand() == _res())
    r.whole_worker = True
    var d = r.demand()
    assert_equal(d.cpu_millis, UInt64(0))
    assert_equal(d.memory_bytes, UInt64(0))
    assert_equal(d.gpus, UInt64(1))
    assert_equal(d.vms, UInt64(2))
    assert_equal(d.disk_bytes, UInt64(777))
    assert_true(d.leases.value() == UInt64(9))
    # Whole-worker is ignored for the other kinds.
    var vm = _req(LeaseKind.Vm)
    vm.whole_worker = True
    assert_true(vm.demand() == _res())
    var whole = _req(LeaseKind.WholeMachine)
    whole.whole_worker = True
    assert_true(whole.demand() == _res())


# Catches: a joinable test that ignores `hermetic`, `do_not_cache` or `pin`.
def test_joinable_needs_hermetic_cacheable_and_unpinned() raises:
    var r = _req(LeaseKind.Action)
    assert_true(r.joinable())
    var networked = _req(LeaseKind.Action)
    networked.hermetic = False
    assert_false(networked.joinable())
    var uncached = _req(LeaseKind.Action)
    uncached.do_not_cache = True
    assert_false(uncached.joinable())
    var pinned = _req(LeaseKind.Action)
    pinned.pin = Optional[WorkerId](WorkerId.new("w"))
    assert_false(pinned.joinable())
    var all_three = _req(LeaseKind.Action)
    all_three.hermetic = False
    all_three.do_not_cache = True
    all_three.pin = Optional[WorkerId](WorkerId.new("w"))
    assert_false(all_three.joinable())


# Catches: a request equality that ignores a field.
def test_requests_are_equal_only_when_every_field_is() raises:
    var base = _req(LeaseKind.Action)
    assert_true(base == _req(LeaseKind.Action))
    assert_false(base != _req(LeaseKind.Action))

    var key = _req(LeaseKind.Action)
    key.key = WorkKey.new("c", "other")
    assert_true(base != key)
    var qos = _req(LeaseKind.Action)
    qos.qos = Qos.Interactive()
    assert_true(base != qos)
    assert_true(base != _req(LeaseKind.Vm))
    var res = _req(LeaseKind.Action)
    res.resources.cpu_millis = 1
    assert_true(base != res)
    var needs = _req(LeaseKind.Action)
    var props = List[CapEntry]()
    props.append(CapEntry("os", "macos"))
    needs.needs = Needs.parse(props)
    assert_true(base != needs)
    assert_true(needs == needs.copy())
    var hermetic = _req(LeaseKind.Action)
    hermetic.hermetic = False
    assert_true(base != hermetic)
    var cache = _req(LeaseKind.Action)
    cache.do_not_cache = True
    assert_true(base != cache)
    var whole = _req(LeaseKind.Action)
    whole.whole_worker = True
    assert_true(base != whole)
    var pin = _req(LeaseKind.Action)
    pin.pin = Optional[WorkerId](WorkerId.new("w"))
    assert_true(base != pin)
    var pin2 = _req(LeaseKind.Action)
    pin2.pin = Optional[WorkerId](WorkerId.new("x"))
    assert_true(pin != pin2)
    assert_true(pin == pin.copy())


def main() raises:
    test_new_defaults()
    test_a_hermetic_request_runs_on_and_a_networked_one_self_fences()
    test_only_an_action_with_whole_worker_owns_its_worker()
    test_demand_leaves_out_cpu_and_memory_only_for_a_request_that_owns_its_worker()
    test_joinable_needs_hermetic_cacheable_and_unpinned()
    test_requests_are_equal_only_when_every_field_is()
    print("test_input: PASS")
