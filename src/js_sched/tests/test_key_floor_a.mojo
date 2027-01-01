# =============================================================================
# test_key_floor_a.mojo: the kill-driven key floor: what an action killed at its
# own limit leaves under its size key, and what the floor applies to and is
# bounded by.
#
# The port of the first eight tests of crates/js-sched/tests/key_floor.rs:
# `a_whole_worker_request_takes_no_key_floor`,
# `a_new_digest_of_a_killed_key_starts_at_the_floor`,
# `queued_operations_pick_up_the_floor_at_placement`,
# `another_key_and_no_key_are_unchanged`,
# `only_an_action_without_gpus_has_a_key_floor`,
# `a_burst_of_kills_is_one_event`,
# `a_key_floor_stays_below_the_largest_node` and
# `the_bound_is_the_largest_live_node_that_could_run_it`. The rest are in
# test_key_floor_b.mojo and test_key_floor_c.mojo. The rig is
# `js_sched.testing_key_floor`.
#
# Differences from the Rust tests: each `both_rules!` test runs its body once for
# each rule of `js_sched.testing_whole.rules()`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import Consumable
from js_sched.admission.config import LoadConfig
from js_sched.fence import LEASE_GRACE_NS
from js_sched.scheduler.memory import key_floor, key_floor_bound, key_floor_bound_of, memory_floor
from js_sched.scheduler.view import booked, twin
from js_sched.testing_key_floor import (
    KEY,
    cpu_node,
    end_starts,
    farm_with_floor_16,
    node_disk,
    only,
    submit_keyed,
    tick,
)
from js_sched.testing_memory import Farm, GIB, key, linux, mac, ok, oom, request, whole_only
from js_sched.testing_whole import rules, w
from js_types.sched import LeaseKind, OperationId, Resources, StartLease

comptime MIB: UInt64 = 1 << 20


def _a_whole_worker_request_takes_no_key_floor(rule: LoadConfig) raises:
    # With a floor on its size key an action that owns its worker is placed at
    # once on an idle worker, books the whole worker, and leaves the floor as it
    # was.
    var f = farm_with_floor_16(rule)
    var asks = request(2, 4 * GIB)
    asks.whole_worker = True
    submit_keyed(f, 2, asks^, KEY)
    var start = only(tick(f))
    assert_true(start.resources == Resources.new(8_000, 64 * GIB))
    assert_equal(key_floor(f.s, KEY).value(), 16 * GIB)


def _a_new_digest_of_a_killed_key_starts_at_the_floor(rule: LoadConfig) raises:
    # A changed digest of a key that was killed starts at the floor, not at 4 GiB,
    # and climbs from there: killed at 16 it retries at 32.
    var f = farm_with_floor_16(rule)
    submit_keyed(f, 2, request(2, 4 * GIB), KEY)
    var start = only(tick(f))
    assert_equal(start.resources.memory_bytes, 16 * GIB)
    assert_false(Bool(memory_floor(f.s, key(2))), "the digest has no floor of its own")
    var third = f.killed(start, oom())
    assert_equal(third.resources.memory_bytes, 32 * GIB)
    assert_equal(key_floor(f.s, KEY).value(), 32 * GIB)


def _queued_operations_pick_up_the_floor_at_placement(rule: LoadConfig) raises:
    # Operations of the key already waiting when the kill happens start at the
    # floor. One core, so two of them wait.
    var f = Farm(rule)
    cpu_node(f, "one-core", 1, 64)
    for n in range(1, 4):
        submit_keyed(f, UInt64(n), request(UInt8(n), 4 * GIB), KEY)
    var first = only(tick(f))
    assert_equal(first.resources.memory_bytes, 4 * GIB)
    var rerun = f.killed(first, oom())
    assert_equal(rerun.resources.memory_bytes, 16 * GIB)
    assert_equal(key_floor(f.s, KEY).value(), 16 * GIB)
    var second = only(end_starts(f, rerun, ok()))
    assert_true(second.operation != first.operation)
    assert_equal(second.resources.memory_bytes, 16 * GIB, "queued before")
    var third = only(end_starts(f, second, ok()))
    assert_equal(third.resources.memory_bytes, 16 * GIB, "queued before")
    # The grant, not only the request, books it: the node counts it.
    assert_equal(booked(f.s, w("one-core")).value().memory_bytes, 16 * GIB)


def _another_key_and_no_key_are_unchanged(rule: LoadConfig) raises:
    # An action under another key (another class), or with no key, is untouched.
    var f = farm_with_floor_16(rule)
    var other = request(2, 4 * GIB)
    other.key.class_ = "other"
    submit_keyed(f, 2, other^, KEY + 1)
    assert_equal(len(f.submit(3, request(3, 4 * GIB))), 0)
    var started = tick(f)
    assert_equal(len(started), 2)
    for start in started:
        assert_equal(start.resources.memory_bytes, 4 * GIB)
    assert_false(Bool(key_floor(f.s, KEY + 1)))


def _only_an_action_without_gpus_has_a_key_floor(rule: LoadConfig) raises:
    # A request for GPUs books by another measure, and a whole-machine lease books
    # the machine: both ignore a size key they carry, in what they book and in
    # what they leave behind when killed.
    var f = farm_with_floor_16(rule)
    var gpu_caps = linux()
    _ = gpu_caps.consumables.insert(Consumable.Gpus, 1)
    f.up("gpu", Resources.new(8_000, 64 * GIB).with_gpus(1), gpu_caps^)
    f.up("whole", Resources.new(8_000, 8 * GIB), whole_only())
    var gpu = request(2, 4 * GIB)
    gpu.resources = gpu.resources.with_gpus(1)
    var machine = request(3, 4 * GIB)
    machine.kind = LeaseKind.WholeMachine
    submit_keyed(f, 2, gpu.copy(), KEY)
    submit_keyed(f, 3, machine^, KEY)
    var started = tick(f)
    assert_equal(len(started), 2)
    var gpu_start = Optional[StartLease]()
    var whole_start = Optional[StartLease]()
    for s in started:
        if s.worker == w("gpu"):
            gpu_start = Optional[StartLease](s.copy())
        if s.worker == w("whole"):
            whole_start = Optional[StartLease](s.copy())
    assert_equal(gpu_start.value().resources.memory_bytes, 4 * GIB, "a GPU request")
    # The whole-machine lease would not fit its 8 GiB node at 16 GiB.
    assert_equal(whole_start.value().resources.memory_bytes, 8 * GIB)
    # And a GPU request killed under a key of its own leaves no key floor.
    assert_equal(len(end_starts(f, gpu_start.value(), ok())), 0)
    var other = gpu^
    other.key = key(4)
    submit_keyed(f, 4, other^, KEY + 1)
    var start = only(tick(f))
    var rerun = f.killed(start, oom())
    assert_equal(rerun.resources.memory_bytes, 16 * GIB)
    assert_false(Bool(key_floor(f.s, KEY + 1)), "a GPU kill left a key floor")


def _a_burst_of_kills_is_one_event(rule: LoadConfig) raises:
    # 50 concurrent kills of one key are one event: the floor is one rung (16 GiB),
    # not a rung per kill, and every retry and every later digest books exactly it.
    var f = Farm(rule)
    # 50 retries at 16 GiB are charged 800 GiB together under placement by load (a
    # retry is charged the rung it runs under), so the node has the memory for all
    # of them at once.
    cpu_node(f, "wide", 128, 1_024)
    for n in range(1, 51):
        submit_keyed(f, UInt64(n), request(UInt8(n), 4 * GIB), KEY)
    var running = tick(f)
    assert_equal(len(running), 50)
    var reruns = List[StartLease]()
    for start in running:
        for next in end_starts(f, start, oom()):
            reruns.append(next.copy())
    assert_equal(len(reruns), 50)
    for r in reruns:
        assert_equal(r.resources.memory_bytes, 16 * GIB)
    assert_equal(key_floor(f.s, KEY).value(), 16 * GIB)
    # The key is not disabled: the next 50 digests book the raised rung.
    for n in range(51, 101):
        submit_keyed(f, UInt64(n), request(UInt8(n), 4 * GIB), KEY)
    var next = tick(f)
    assert_equal(len(next), 50)
    for s in next:
        assert_equal(s.resources.memory_bytes, 16 * GIB)


def _a_key_floor_stays_below_the_largest_node(rule: LoadConfig) raises:
    # The ladder's last step is the whole host, and a floor there would put every
    # digest of the key on a whole host. On a 16 GiB farm the kill at 4 GiB retries
    # at the cap, 16 GiB, and the key floor stays at 15.75 GiB, so a new digest runs
    # beside another lease.
    var f = Farm(rule)
    cpu_node(f, "a", 8, 16)
    submit_keyed(f, 1, request(1, 4 * GIB), KEY)
    var first = only(tick(f))
    var rerun = f.killed(first, oom())
    assert_equal(rerun.resources.memory_bytes, 16 * GIB, "the digest's cap")
    assert_equal(key_floor(f.s, KEY).value(), 16 * GIB - 256 * MIB)
    # The digest's own retry owns the host; once it ends, a new digest of the key
    # runs beside another lease.
    assert_equal(len(end_starts(f, rerun, ok())), 0)
    submit_keyed(f, 2, request(2, 4 * GIB), KEY)
    var second = only(tick(f))
    assert_equal(second.resources.memory_bytes, 16 * GIB - 256 * MIB)
    assert_equal(len(f.submit(3, request(3, 4 * GIB))), 0)
    assert_equal(only(tick(f)).resources.memory_bytes, 4 * GIB)


def _the_bound_is_the_largest_live_node_that_could_run_it(rule: LoadConfig) raises:
    # The bound is taken from the nodes that could run the request: a node that is
    # gone, one that does not satisfy the platform and one without the CPUs do not
    # count; the largest of the rest does.
    var f = Farm(rule)
    cpu_node(f, "small", 8, 16)
    cpu_node(f, "medium", 8, 32)
    cpu_node(f, "huge-few-cpus", 1, 128)
    f.up("mac", Resources.new(8_000, 256 * GIB), mac())
    # A live Linux worker of the right size that serves only whole-machine leases
    # does not run an action: it is not counted.
    f.up("whole-only", Resources.new(8_000, 512 * GIB), whole_only())
    var wants = request(1, 4 * GIB)
    wants.resources = Resources.new(2_000, 4 * GIB)
    assert_equal(key_floor_bound(f.s, wants), 32 * GIB, "the mac and the 1-CPU node do not count")
    wants.resources = Resources.new(1_000, 4 * GIB)
    assert_equal(key_floor_bound(f.s, wants), 128 * GIB)
    # A request for a GPU no worker has has no bound.
    wants.resources = wants.resources.with_gpus(1)
    assert_equal(key_floor_bound(f.s, wants), 0)
    wants.resources = Resources.new(1_000, 4 * GIB)
    # A request for disk counts only the nodes that hold it: none yet, then the
    # one with 10 GiB, and none again for more than that.
    wants.resources = wants.resources.with_disk_bytes(5 * GIB)
    assert_equal(key_floor_bound(f.s, wants), 0, "no node has the disk")
    node_disk(f, "disky", 8, 24, 10)
    assert_equal(key_floor_bound(f.s, wants), 24 * GIB)
    wants.resources = wants.resources.with_disk_bytes(11 * GIB)
    assert_equal(key_floor_bound(f.s, wants), 0, "more than any node holds")
    wants.resources = Resources.new(1_000, 4 * GIB)
    # A silent node is not live.
    f.now = f.now.saturating_add(LEASE_GRACE_NS + 1_000_000_000)
    f.heartbeat("small", List[StartLease]())
    assert_equal(key_floor_bound(f.s, wants), 16 * GIB)
    # The same bound by operation, and none for one the scheduler does not hold.
    assert_equal(len(f.submit(1, request(1, 4 * GIB))), 0)
    var op = twin(f.s, request(1, 4 * GIB)).value()
    assert_equal(key_floor_bound_of(f.s, op), 16 * GIB)
    assert_equal(key_floor_bound_of(f.s, OperationId(value=99)), 0)
    # No node at all: no bound, hence no floor.
    var empty = Farm(rule)
    assert_equal(key_floor_bound(empty.s, wants), 0)
    submit_keyed(empty, 1, request(1, 4 * GIB), KEY)
    assert_equal(len(tick(empty)), 0)


def test_a_whole_worker_request_takes_no_key_floor() raises:
    for rule in rules():
        _a_whole_worker_request_takes_no_key_floor(rule)


def test_a_new_digest_of_a_killed_key_starts_at_the_floor() raises:
    for rule in rules():
        _a_new_digest_of_a_killed_key_starts_at_the_floor(rule)


def test_queued_operations_pick_up_the_floor_at_placement() raises:
    for rule in rules():
        _queued_operations_pick_up_the_floor_at_placement(rule)


def test_another_key_and_no_key_are_unchanged() raises:
    for rule in rules():
        _another_key_and_no_key_are_unchanged(rule)


def test_only_an_action_without_gpus_has_a_key_floor() raises:
    for rule in rules():
        _only_an_action_without_gpus_has_a_key_floor(rule)


def test_a_burst_of_kills_is_one_event() raises:
    for rule in rules():
        _a_burst_of_kills_is_one_event(rule)


def test_a_key_floor_stays_below_the_largest_node() raises:
    for rule in rules():
        _a_key_floor_stays_below_the_largest_node(rule)


def test_the_bound_is_the_largest_live_node_that_could_run_it() raises:
    for rule in rules():
        _the_bound_is_the_largest_live_node_that_could_run_it(rule)


def main() raises:
    test_a_whole_worker_request_takes_no_key_floor()
    test_a_new_digest_of_a_killed_key_starts_at_the_floor()
    test_queued_operations_pick_up_the_floor_at_placement()
    test_another_key_and_no_key_are_unchanged()
    test_only_an_action_without_gpus_has_a_key_floor()
    test_a_burst_of_kills_is_one_event()
    test_a_key_floor_stays_below_the_largest_node()
    test_the_bound_is_the_largest_live_node_that_could_run_it()
    print("test_key_floor_a: PASS")
