# =============================================================================
# test_spread.mojo: placement spreads load: a queued action goes to the worker
# with the least booked, as a share of its capacity (the larger of its CPU share
# and its memory share), then the one holding the fewest leases, then the first by
# name; not to the first worker in name order that has room.
#
# The port of crates/js-sched/tests/spread.rs: the tests
# a_burst_loads_every_worker_alike, light_load_is_not_concentrated_either,
# equal_workers_split_the_leases_to_within_one,
# a_worker_with_half_the_cores_takes_half_the_leases,
# a_worker_with_less_memory_free_gets_fewer_leases,
# memory_booked_past_the_worker_still_counts,
# equal_shares_go_to_the_worker_with_fewer_leases,
# the_least_booked_worker_is_chosen_among_those_with_room,
# spreading_does_not_strand_capacity, the_platform_is_matched_before_the_spread,
# a_whole_memory_action_waits_for_a_node_to_empty_and_holds_none and
# a_large_cpu_action_waits_beside_leases_spread_over_the_workers.
#
# This suite asserts the booked rule's layout itself, so it stays on the booked
# rule (the rollback switch) and does not run under placement by load.
#
# Differences from the Rust tests: the digest of action `n` is `n` big endian in
# the first four bytes, size `n`; the fleet is a list of `Node` values.
#
# Catches: first fit in name order, which filled the node named first before the
# others held any lease; a spread that ignores the cores, reads CPUs only, stops
# its memory share at the worker's memory, or decides a tie by name alone; a
# choice that does not look at room; a spread that strands capacity; a platform
# filter applied after the spread; a hold for whole-memory actions.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_caps import CapEntry, NodeCaps, node_caps_from_report, request_from_platform
from js_sched.input import Event, Request
from js_sched.scheduler.core import with_load_config
from js_sched.scheduler.view import booked, leases_on, queued
from js_sched.testing import booked_config
from js_sched.testing_rig import Farm, GIB, entry, grants_in, prefix_hash, result_of, w, work_key
from js_types.sched import LeaseGrant, LeaseKind, OperationId, Outcome, Qos, Resources, WaiterId

comptime NODE_MEMORY: UInt64 = 223 * GIB


@fieldwise_init
struct Node(Copyable, Movable):
    """A worker of the fleet: its name and its cores."""

    var name: String
    var cores: UInt64


def _fleet() -> List[Node]:
    """Four nodes, in cores: the first, which sorts first, offers half the
    others."""
    var out = List[Node]()
    out.append(Node("n1", 44))
    out.append(Node("n2", 87))
    out.append(Node("n3", 87))
    out.append(Node("n4", 87))
    return out^


def _small() -> Resources:
    """An action of one core and 1 GiB: on a node of `NODE_MEMORY`, its cores
    are the larger share of what it books."""
    return Resources.new(1_000, GIB)


def _caps(arch: String, os: String, driver: String) raises -> NodeCaps:
    var report = List[CapEntry]()
    report.append(entry("arch", arch))
    report.append(entry("os", os))
    var drivers = List[String]()
    drivers.append(driver)
    return node_caps_from_report(report).with_drivers(drivers)


def _linux() raises -> NodeCaps:
    return _caps("x86_64", "linux", "container")


def _mac() raises -> NodeCaps:
    return _caps("arm64", "macos", "native")


def _request(n: UInt64, var resources: Resources, platform: List[CapEntry]) raises -> Request:
    """Action `n` with `resources`, needing what the platform asks for."""
    var r = Request.new(work_key(prefix_hash(n, 4), n), LeaseKind.Action, resources^)
    r.qos = Qos.Ci()
    r.needs = request_from_platform(platform)
    return r^


def _os(family: String) -> List[CapEntry]:
    var out = List[CapEntry]()
    out.append(entry("OSFamily", family))
    return out^


struct Harness(Movable):
    """A scheduler at a fixed farm time: nothing here waits on a grace period."""

    var farm: Farm
    # The number of requests submitted so far: the next one's digest and
    # waiter.
    var submitted: UInt64
    # The workers registered.
    var names: List[String]

    def __init__(out self):
        self.farm = Farm(1_000)
        with_load_config(self.farm.s, booked_config())
        self.submitted = 0
        self.names = List[String]()

    @staticmethod
    def linux(fleet: List[Node], memory: UInt64) raises -> Self:
        """A farm of Linux workers `fleet`, each with `memory`."""
        var h = Self()
        for node in fleet:
            h.worker(node.name, node.cores, memory, _linux())
        return h^

    def worker(mut self, name: String, cores: UInt64, memory: UInt64, var caps: NodeCaps) raises:
        """Registers `name` with `cores` and `memory`."""
        self.names.append(name)
        self.farm.up(name, Resources.new(cores * 1_000, memory), caps^)

    def submit_many(mut self, count: Int, resources: Resources) raises:
        """Submits `count` actions of `resources`, as the front asks."""
        for _ in range(count):
            self.submit(resources, List[CapEntry]())

    def submit(mut self, resources: Resources, platform: List[CapEntry]) raises:
        """Submits one action of `resources` for `platform`."""
        var request = _request(self.submitted, resources.copy(), platform)
        var waiter = self.submitted
        self.submitted += 1
        self.farm.submit_quiet(waiter, request^)

    def tick(mut self) raises -> List[LeaseGrant]:
        """Ticks; the grants proposed."""
        var effects = self.farm.feed(Event.Tick())
        for e in effects:
            assert_true(e.is_waiting() or (e.is_commit() and Bool(e.record.value().lease)))
        return grants_in(effects)

    def one_grant(mut self) raises -> LeaseGrant:
        """Ticks; the one grant proposed."""
        var grants = self.tick()
        assert_equal(len(grants), 1)
        return grants[0].copy()

    def chosen(mut self, resources: Resources) raises -> String:
        """Ticks after a submission of `resources`; the one worker that was
        chosen."""
        self.submit(resources, List[CapEntry]())
        return self.one_grant().worker.as_str()

    def place_on(mut self, worker: String, resources: Resources) raises -> LeaseGrant:
        """Books `resources` on `worker` whatever placement would choose: every
        other worker is cordoned while the action is placed, so a test's setup
        does not depend on the choice it tests."""
        var others = List[String]()
        for n in self.names:
            if n != worker:
                others.append(n)
        for other in others:
            _ = self.farm.feed(Event.Cordon(w(other)))
        self.submit(resources, List[CapEntry]())
        var grant = self.one_grant()
        for other in others:
            var placed = self.farm.feed(Event.Uncordon(w(other)))
            assert_equal(len(placed), 0)
        assert_true(grant.worker == w(worker))
        return grant^

    def start(mut self, grant: LeaseGrant) raises:
        """Commits `grant` and reports it started."""
        _ = self.farm.start(grant)

    def finish(mut self, grant: LeaseGrant) raises:
        """Reports `grant` completed and commits the result: its lease ends."""
        self.farm.finish(grant, Outcome.Completed(result_of(255)))

    def held(self, name: String) -> Int:
        """How many leases `name` holds."""
        return len(leases_on(self.farm.s, w(name)))


def _assert_loaded_alike(h: Harness, fleet: List[Node]) raises:
    """Asserts that, of any two workers of `fleet`, the first holds a share of
    its cores that is at most the second's plus one lease of its own:
    `held(a) / cores(a) <= held(b) / cores(b) + 1 / cores(a)`, multiplied out."""
    for a in fleet:
        for b in fleet:
            var held_a = UInt64(h.held(a.name))
            var held_b = UInt64(h.held(b.name))
            assert_true(held_a * b.cores <= held_b * a.cores + b.cores)


def test_a_burst_loads_every_worker_alike() raises:
    var fleet = _fleet()
    var h = Harness.linux(fleet, NODE_MEMORY)
    h.submit_many(130, _small())
    assert_equal(len(h.tick()), 130)

    _assert_loaded_alike(h, fleet)
    # The node offering the fewest cores holds a share in proportion.
    assert_true(h.held("n1") <= 20)


def test_light_load_is_not_concentrated_either() raises:
    var fleet = _fleet()
    var h = Harness.linux(fleet, NODE_MEMORY)
    for _ in range(13):
        h.submit_many(1, _small())
        assert_equal(len(h.tick()), 1)
        _assert_loaded_alike(h, fleet)
        assert_true(h.held("n1") <= 3)


def test_equal_workers_split_the_leases_to_within_one() raises:
    var workers = List[Int]()
    var leases = List[Int]()
    workers.append(2)
    leases.append(5)
    workers.append(3)
    leases.append(7)
    workers.append(4)
    leases.append(10)
    workers.append(5)
    leases.append(12)
    workers.append(6)
    leases.append(3)
    workers.append(4)
    leases.append(2)
    for idx in range(len(workers)):
        var count = workers[idx]
        var fleet = List[Node]()
        for i in range(count):
            fleet.append(Node("w" + String(i), 8))
        var h = Harness.linux(fleet, 16 * GIB)
        h.submit_many(leases[idx], _small())
        assert_equal(len(h.tick()), leases[idx])

        var low = leases[idx] // count
        var high = (leases[idx] + count - 1) // count
        for node in fleet:
            var n = h.held(node.name)
            assert_true(low <= n and n <= high)


def test_a_worker_with_half_the_cores_takes_half_the_leases() raises:
    for pass_ in range(2):
        var leases = 3 * (pass_ + 1)
        var small = 1 * (pass_ + 1)
        var large = 2 * (pass_ + 1)
        var fleet = List[Node]()
        fleet.append(Node("a", 2))
        fleet.append(Node("b", 4))
        var h = Harness.linux(fleet, 16 * GIB)
        h.submit_many(leases, _small())
        assert_equal(len(h.tick()), leases)
        assert_equal(h.held("a"), small)
        assert_equal(h.held("b"), large)


def _two(a_cores: UInt64, b_cores: UInt64) -> List[Node]:
    var out = List[Node]()
    out.append(Node("a", a_cores))
    out.append(Node("b", b_cores))
    return out^


def test_a_worker_with_less_memory_free_gets_fewer_leases() raises:
    var h = Harness.linux(_two(8, 8), 16 * GIB)
    assert_equal(h.chosen(Resources.new(4_000, 12 * GIB)), "a")
    assert_equal(h.chosen(Resources.new(4_000, GIB)), "b")
    # b has the memory.
    assert_equal(h.chosen(_small()), "b")


def test_memory_booked_past_the_worker_still_counts() raises:
    var h = Harness.linux(_two(8, 8), 16 * GIB)
    for _ in range(4):
        _ = h.place_on("a", Resources.new(1_000, 6 * GIB))
        _ = h.place_on("b", Resources.new(1_000, 4 * GIB))
    assert_equal(h.chosen(_small()), "b")


def test_equal_shares_go_to_the_worker_with_fewer_leases() raises:
    var h = Harness.linux(_two(8, 4), 16 * GIB)
    _ = h.place_on("a", Resources.new(2_000, GIB))
    _ = h.place_on("a", Resources.new(2_000, GIB))
    _ = h.place_on("b", Resources.new(2_000, GIB))
    assert_equal(h.chosen(_small()), "b")


def test_the_least_booked_worker_is_chosen_among_those_with_room() raises:
    var h = Harness.linux(_two(4, 16), 64 * GIB)
    _ = h.place_on("a", _small())
    for _ in range(6):
        _ = h.place_on("b", _small())
    assert_equal(h.chosen(Resources.new(4_000, GIB)), "b")


def test_spreading_does_not_strand_capacity() raises:
    var fleet = _fleet()
    var h = Harness.linux(fleet, NODE_MEMORY)
    h.submit_many(400, _small())
    var granted = len(h.tick()) + len(h.tick())
    # The cores of the farm.
    assert_equal(granted, 305)

    for node in fleet:
        # Booked to its capacity.
        assert_equal(booked(h.farm.s, w(node.name)).value().cpu_millis, node.cores * 1_000)
    assert_equal(len(queued(h.farm.s)), 95)


def test_the_platform_is_matched_before_the_spread() raises:
    var h = Harness()
    h.worker("a-mac", 4, 8 * GIB, _mac())
    h.worker("b-linux", 4, 8 * GIB, _linux())
    h.worker("c-linux", 4, 8 * GIB, _linux())
    for _ in range(4):
        h.submit(_small(), _os("linux"))
    assert_equal(len(h.tick()), 4)
    assert_equal(h.held("a-mac"), 0)
    assert_equal(h.held("b-linux"), 2)
    assert_equal(h.held("c-linux"), 2)

    h.submit(_small(), _os("Darwin"))
    var grant = h.one_grant()
    assert_true(grant.worker == w("a-mac"))


def test_a_whole_memory_action_waits_for_a_node_to_empty_and_holds_none() raises:
    var h = Harness.linux(_two(4, 4), 16 * GIB)
    var running = List[LeaseGrant]()
    var nodes = List[String]()
    nodes.append("a")
    nodes.append("b")
    nodes.append("a")
    nodes.append("b")
    for node in nodes:
        running.append(h.place_on(node, Resources.new(1_000, 4 * GIB)))
    assert_equal(h.held("a"), 2)
    assert_equal(h.held("b"), 2)
    h.submit(Resources.new(1_000, 16 * GIB), List[CapEntry]())
    var waiting = queued(h.farm.s)
    assert_equal(len(waiting), 1)
    var host = waiting[0]
    # Every node has leases.
    assert_equal(len(h.tick()), 0)

    h.submit(Resources.new(1_000, 4 * GIB), List[CapEntry]())
    var behind = h.one_grant()
    # No node is held back from it.
    assert_true(behind.worker == w("a"))
    running.append(behind^)
    for grant in running:
        h.start(grant)
    # Both nodes still have leases.
    assert_equal(len(h.tick()), 0)

    for grant in running:
        if grant.worker == w("a"):
            h.finish(grant)
    var grant = h.one_grant()
    assert_true(grant.operation == host)
    assert_true(grant.worker == w("a"))
    # The whole-host action runs alone.
    assert_equal(h.held("a"), 1)


def test_a_large_cpu_action_waits_beside_leases_spread_over_the_workers() raises:
    var h = Harness.linux(_two(8, 8), 16 * GIB)
    for _ in range(8):
        _ = h.chosen(Resources.new(1_000, GIB))
    assert_equal(h.held("a"), 4)
    assert_equal(h.held("b"), 4)
    h.submit(Resources.new(6_000, 2 * GIB), List[CapEntry]())
    # Neither worker has six cores free.
    assert_equal(len(h.tick()), 0)


def main() raises:
    test_a_burst_loads_every_worker_alike()
    test_light_load_is_not_concentrated_either()
    test_equal_workers_split_the_leases_to_within_one()
    test_a_worker_with_half_the_cores_takes_half_the_leases()
    test_a_worker_with_less_memory_free_gets_fewer_leases()
    test_memory_booked_past_the_worker_still_counts()
    test_equal_shares_go_to_the_worker_with_fewer_leases()
    test_the_least_booked_worker_is_chosen_among_those_with_room()
    test_spreading_does_not_strand_capacity()
    test_the_platform_is_matched_before_the_spread()
    test_a_whole_memory_action_waits_for_a_node_to_empty_and_holds_none()
    test_a_large_cpu_action_waits_beside_leases_spread_over_the_workers()
    print("test_spread: PASS")
