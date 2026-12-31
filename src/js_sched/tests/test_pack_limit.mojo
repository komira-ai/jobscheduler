# =============================================================================
# test_pack_limit.mojo: the pack limit through the scheduler: a host is packed
# (the tightest fit first) only while its bookings with the new lease stay
# within 0.5x of its CPU and of its memory; once no host stays within it, the
# lease goes to the least full by booked share. Logical time only.
#
# The port of crates/js-sched/tests/pack_limit.rs: the tests
# a_burst_fills_each_host_to_the_limit_then_goes_to_the_least_full,
# when_every_host_is_past_the_limit_the_job_goes_to_the_least_full,
# a_job_goes_to_the_30_percent_host_not_the_85_percent_one,
# below_the_limit_the_fuller_host_is_still_packed,
# a_job_that_would_take_the_fuller_host_past_the_limit_goes_to_the_other,
# a_whole_machine_request_still_holds_the_worker_with_the_least_remaining_time
# and small_jobs_beside_a_held_worker_follow_the_pack_limit_on_the_others.
#
# Differences from the Rust tests: the rig is `js_sched.testing_load`; the
# scheduler's methods are free functions of `js_sched.scheduler.*`; the model of
# the bookings is `_Model`, two parallel lists in the order of the Rust `BTreeMap`
# (names sorted); a both-ways-round loop is a loop over the two orders.
#
# Catches: best fit with no pack limit, which packs the first host to its whole
# ten cores before the second is touched, takes the fuller host once every host
# is past the limit, and packs the fuller host whatever it is booked to; a
# whole-machine request that holds another worker than the one with the least time
# left on its leases; a small job placed on the held worker.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.input import Event
from js_sched.scheduler.core import with_whole_node
from js_sched.scheduler.view import booked, reservation
from js_sched.scheduler.whole_api import set_max_wall
from js_sched.testing_load import GIB, Rig, caps, w, warm
from js_types.sched import LeaseKind, OperationId, Resources, StartLease
from js_whole import WholeNodeConfig

# A host of ten cores: 5 000 millicores is its 0.5x pack limit, 10 000 its capacity.
comptime CPU: UInt64 = 10_000
comptime LIMIT: UInt64 = 5_000
comptime CORE: UInt64 = 1_000


def _node() -> Resources:
    return Resources.new(CPU, 64 * GIB)


def _names(*names: String) -> List[String]:
    var out = List[String]()
    for n in names:
        out.append(n)
    return out^


def _farm(names: List[String]) raises -> Rig:
    """A scheduler with the default placement settings and the workers `names`
    up."""
    var r = Rig.on()
    for name in names:
        r.up(name, _node())
    return r^


def _load(mut r: Rig, worker: String, others: List[String], count: Int, cpu: UInt64) raises:
    """Puts `count` actions of `cpu` millicores on `worker`: the others are
    cordoned for the round, so the placement is forced there."""
    for other in others:
        _ = r.feed(Event.Cordon(w(other)))
    for _ in range(count):
        _ = r.action(cpu, GIB, Optional(warm(cpu, 0)))
    var placed = 0
    for _ in range(8):
        var starts = r.tick()
        for s in starts:
            assert_true(s.worker == w(worker))
        placed += len(starts)
    assert_equal(placed, count)
    for other in others:
        _ = r.feed(Event.Uncordon(w(other)))


def _booked(r: Rig, worker: String) raises -> UInt64:
    """The CPU booked on `worker`, in millicores."""
    return booked(r.s, w(worker)).value().cpu_millis


def _place(mut r: Rig, cpu: UInt64) raises -> String:
    """Submits one action of `cpu` millicores, runs a round and says where it
    went."""
    _ = r.action(cpu, GIB, Optional(warm(cpu, 0)))
    var starts = r.tick()
    assert_equal(len(starts), 1)
    return starts[0].worker.as_str()


struct _Model(Copyable, Movable):
    """The CPU the replay books on each host, hosts in name order."""

    var names: List[String]
    var values: List[UInt64]

    def __init__(out self):
        self.names = List[String]()
        self.values = List[UInt64]()

    def add_host(mut self, name: String, value: UInt64):
        self.names.append(name)
        self.values.append(value)

    def at(self, name: String) -> UInt64:
        for i in range(len(self.names)):
            if self.names[i] == name:
                return self.values[i]
        return 0

    def book(mut self, name: String, value: UInt64):
        for i in range(len(self.names)):
            if self.names[i] == name:
                self.values[i] += value

    def least(self) -> UInt64:
        var out = self.values[0]
        for v in self.values:
            out = min(out, v)
        return out

    def within(self, limit: UInt64) -> List[String]:
        """The hosts that stay within `limit` with one more core."""
        var out = List[String]()
        for i in range(len(self.names)):
            if self.values[i] + CORE <= limit:
                out.append(self.names[i])
        return out^

    def fullest_of(self, hosts: List[String]) -> UInt64:
        var out = UInt64(0)
        for h in hosts:
            out = max(out, self.at(h))
        return out


def _contains(items: List[String], item: String) -> Bool:
    for i in items:
        if i == item:
            return True
    return False


def _check_choice(model: _Model, host: String, n: Int) raises:
    """Checks that the job `n` went to the host the pack rule names."""
    var within = model.within(LIMIT)
    if len(within) == 0:
        assert_equal(model.at(host), model.least(), String("job ") + String(n) + ": all past the limit, least full")
    else:
        assert_true(_contains(within, host), String("job ") + String(n) + ": went past the limit")
        assert_equal(
            model.at(host), model.fullest_of(within), String("job ") + String(n) + ": packs the fullest within it"
        )


def test_a_burst_fills_each_host_to_the_limit_then_goes_to_the_least_full() raises:
    var hosts = _names("h1", "h2", "h3", "h4", "h5", "h6")
    var r = _farm(hosts)
    var first = UInt64(0)
    for i in range(60):
        var op = r.action(CORE, GIB, Optional(warm(CORE, 0)))
        if i == 0:
            first = op.value
    var unsorted = r.tick()
    assert_equal(len(unsorted), 60, "every job is placed in the burst")
    # In submission order.
    var starts = List[StartLease]()
    for pos in range(60):
        for s in unsorted:
            if s.operation.value == first + UInt64(pos):
                starts.append(s.copy())
    assert_equal(len(starts), 60)

    var model = _Model()
    for h in hosts:
        model.add_host(h, 0)
    var order = List[String]()
    for n in range(len(starts)):
        var host = starts[n].worker.as_str()
        assert_true(_contains(hosts, host), "a known host")
        order.append(host)
        _check_choice(model, host, n)
        var roomy = False
        for h in hosts:
            if model.at(h) + CORE <= CPU:
                roomy = True
        model.book(host, CORE)
        assert_true(
            not roomy or model.at(host) <= CPU,
            String("job ") + String(n) + ": " + host + " booked past 1.0x while another host fit the job within it",
        )
    for i in range(5):
        assert_true(order[i] == order[0])
    assert_true(order[5] != order[0], "the sixth job leaves the full host")
    for block in range(6):
        for i in range(5):
            assert_true(order[block * 5 + i] == order[block * 5], String("block ") + String(block))
    # The scheduler's own bookings are what the replay says, host by host.
    for h in hosts:
        assert_equal(_booked(r, h), model.at(h), h)
        assert_equal(model.at(h), CPU, h + " is full at 1.0x")


def _two_hosts_of_twenty_cores() raises -> Rig:
    var r = Rig.on()
    r.up("a", Resources.new(2 * CPU, 64 * GIB))
    r.up("b", Resources.new(2 * CPU, 64 * GIB))
    return r^


def test_when_every_host_is_past_the_limit_the_job_goes_to_the_least_full() raises:
    var orders = List[List[String]]()
    orders.append(_names("a", "b"))
    orders.append(_names("b", "a"))
    for order in orders:
        var heavy = order[0]
        var light = order[1]
        var r = _two_hosts_of_twenty_cores()
        _load(r, heavy, _names(light), 17, CORE)
        _load(r, light, _names(heavy), 12, CORE)
        assert_equal(_place(r, CORE), light, "heavy is " + heavy)
        assert_equal(_booked(r, heavy), UInt64(17_000))
        assert_equal(_booked(r, light), UInt64(13_000))


def test_a_job_goes_to_the_30_percent_host_not_the_85_percent_one() raises:
    var orders = List[List[String]]()
    orders.append(_names("a", "b"))
    orders.append(_names("b", "a"))
    for order in orders:
        var heavy = order[0]
        var light = order[1]
        var r = _two_hosts_of_twenty_cores()
        _load(r, heavy, _names(light), 17, CORE)
        _load(r, light, _names(heavy), 6, CORE)
        assert_equal(_booked(r, heavy), UInt64(17_000))
        assert_equal(_booked(r, light), UInt64(6_000))
        assert_equal(_place(r, CORE), light, "heavy is " + heavy)
        assert_equal(_booked(r, heavy), UInt64(17_000))
        assert_equal(_booked(r, light), UInt64(7_000))


def test_below_the_limit_the_fuller_host_is_still_packed() raises:
    var orders = List[List[String]]()
    orders.append(_names("a", "b"))
    orders.append(_names("b", "a"))
    for order in orders:
        var full = order[0]
        var light = order[1]
        var r = _farm(_names("a", "b"))
        _load(r, full, _names(light), 4, CORE)
        _load(r, light, _names(full), 1, CORE)
        assert_equal(_place(r, CORE), full, "fuller is " + full)
        assert_equal(_booked(r, full), UInt64(5_000))
        assert_equal(_booked(r, light), UInt64(1_000))


def test_a_job_that_would_take_the_fuller_host_past_the_limit_goes_to_the_other() raises:
    var orders = List[List[String]]()
    orders.append(_names("a", "b"))
    orders.append(_names("b", "a"))
    for order in orders:
        var full = order[0]
        var light = order[1]
        var r = _farm(_names("a", "b"))
        _load(r, full, _names(light), 4, CORE)
        _load(r, light, _names(full), 1, CORE)
        # 40% + 10% = 50% exactly: within.
        assert_equal(_place(r, CORE), full, "to exactly the limit, fuller " + full)
        assert_equal(_booked(r, full), LIMIT)
        # 50% + 10% = 60%: past; the other host (10%, 20% with it) is within.
        assert_equal(_place(r, CORE), light, "past the limit, fuller " + full)
        assert_equal(_booked(r, full), LIMIT)
        assert_equal(_booked(r, light), UInt64(2_000))


struct _Held(Movable):
    """The farm of `_held_farm`: the rig, the leases of `a`, and the request."""

    var r: Rig
    var a_leases: List[StartLease]
    var head: OperationId

    def __init__(out self, var r: Rig, var a_leases: List[StartLease], head: OperationId):
        self.r = r^
        self.a_leases = a_leases^
        self.head = head


def _held_farm() raises -> _Held:
    """Three workers, each with leases that may run 100 s on `a` and 900 s on `b`
    and `c`; `a` holds the most leases (two), `b` and `c` one each. A
    whole-machine request queued after them is blocked, and holds a worker: with
    whole-node settings the one cheapest to drain (the earliest latest end bound
    of its leases), here `a`, though it holds more leases than the others."""
    var drivers = List[String]()
    drivers.append("container")
    drivers.append("native-whole-machine")
    var whole = caps("container").with_drivers(drivers)
    var r = Rig.on()
    with_whole_node(r.s, WholeNodeConfig.dedicated(Optional[UInt64](UInt64(4))))
    for name in _names("a", "b", "c"):
        r.up_with(name, _node(), whole.copy())
    var a_leases = List[StartLease]()
    var workers = _names("a", "b", "c")
    var counts: List[Int] = [2, 1, 1]
    var walls: List[UInt64] = [100, 900, 900]
    for i in range(3):
        var worker = workers[i]
        var others = List[String]()
        for j in range(3):
            if j != i:
                others.append(workers[j])
        for other in others:
            _ = r.feed(Event.Cordon(w(other)))
        var ops = List[OperationId]()
        for _ in range(counts[i]):
            ops.append(r.action(CORE, GIB, Optional(warm(CORE, 0))))
        for op in ops:
            set_max_wall(r.s, op, walls[i] * 1_000_000_000)
        var starts = r.tick()
        assert_equal(len(starts), counts[i])
        for s in starts:
            assert_true(s.worker == w(worker))
        if worker == "a":
            a_leases = starts.copy()
        for other in others:
            _ = r.feed(Event.Uncordon(w(other)))
    var whole_request = r.request(LeaseKind.WholeMachine, CPU, 64 * GIB)
    whole_request.resources = _node()
    var head = r.submit(whole_request^)
    assert_equal(len(r.round(1_000)), 0, "no worker is empty")
    return _Held(r^, a_leases^, head)


def test_a_whole_machine_request_still_holds_the_worker_with_the_least_remaining_time() raises:
    var f = _held_farm()
    assert_true(reservation(f.r.s, f.head).value() == w("a"))
    for lease in f.a_leases:
        f.r.finish(lease)
    var starts = f.r.round(1_000)
    assert_equal(len(starts), 1)
    assert_true(starts[0].operation == f.head)
    assert_true(starts[0].worker == w("a"))


def test_small_jobs_beside_a_held_worker_follow_the_pack_limit_on_the_others() raises:
    var f = _held_farm()
    var model = _Model()
    model.add_host("b", CORE)
    model.add_host("c", CORE)
    var order = List[String]()
    for n in range(16):
        var host = _place(f.r, CORE)
        assert_true(host == "b" or host == "c", String("job ") + String(n) + " went to " + host + ", not to b or c")
        order.append(host)
        _check_choice(model, host, n)
        model.book(host, CORE)
        assert_equal(_booked(f.r, host), model.at(host), String("job ") + String(n))
        assert_equal(_booked(f.r, "a"), 2 * CORE, String("job ") + String(n) + ": nothing went to a")
        assert_true(reservation(f.r.s, f.head).value() == w("a"), String("job ") + String(n))
    # One host to 5 cores (4 jobs), the other to 5 (4 more), then alternating (9 cores each).
    for i in range(4):
        assert_true(order[i] == order[0])
    assert_true(order[4] != order[0])
    assert_equal(model.at("b"), UInt64(9_000))
    assert_equal(model.at("c"), UInt64(9_000))


def main() raises:
    test_a_burst_fills_each_host_to_the_limit_then_goes_to_the_least_full()
    test_when_every_host_is_past_the_limit_the_job_goes_to_the_least_full()
    test_a_job_goes_to_the_30_percent_host_not_the_85_percent_one()
    test_below_the_limit_the_fuller_host_is_still_packed()
    test_a_job_that_would_take_the_fuller_host_past_the_limit_goes_to_the_other()
    test_a_whole_machine_request_still_holds_the_worker_with_the_least_remaining_time()
    test_small_jobs_beside_a_held_worker_follow_the_pack_limit_on_the_others()
    print("test_pack_limit: PASS")
