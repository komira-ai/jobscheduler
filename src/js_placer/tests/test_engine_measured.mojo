# =============================================================================
# test_engine_measured.mojo: the hosts' measured load in a walk over the queued
# jobs: which host a job goes to when several fit, and what a host whose reading
# went stale is charged.
#
# Covers js_placer/engine_hosts.mojo and engine_walk.mojo; the port of
# crates/js-sched-placer/src/engine_measured_tests.rs.
#
# Differences from Rust:
#
#   - `walk` answers `Optional[HostId]`; the hosts it opens are a sorted map.
#   - The `for (busy, idle) in [...]` loops are loops over two-name lists.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import JobRecord, Needs
from js_placer.engine import Engine
from js_placer.engine_hosts import heard, load_of
from js_placer.engine_predict import take_refused
from js_placer.engine_walk import walk_jobs
from js_placer.room import OpenHost
from js_placer.testing import Tables, at, host, spec_of
from js_placer.testing_engine import engine
from js_sched import RefusalKind
from js_sched.ordered import OrderedMap
from js_types import HostId, Resources
from js_types.sched.usage import NodeLoad

comptime GIB: UInt64 = 1 << 30


def _reading(seq: UInt64, used: UInt64) -> NodeLoad:
    """A reading numbered `seq`, taken at `seq * 5` seconds on the agent's clock,
    of a host whose actions cgroup has used `used` millicores over each 5 s
    window since the agent started."""
    var load = NodeLoad.default()
    load.seq = seq
    load.mono_usec = seq * 5_000_000
    load.cpu_usage_usec = seq * used * 5_000
    load.memory_working_set_bytes = GIB
    return load^


def _four_jobs_on(names: List[String]) raises -> Engine:
    """The engine over the hosts `names`, each holding the four one-core jobs
    `held-<n>`."""
    var spec = List[Tuple[String, List[UInt64]]]()
    for i in range(len(names)):
        var seqs = List[UInt64]()
        for j in range(4):
            seqs.append(UInt64(i * 4 + j) + 1)
        spec.append((names[i], seqs^))
    return engine(spec)


def _measures(mut e: Engine, name: String, used: UInt64) raises:
    """Tells the engine two readings of `name` at 5 s and 10 s farm time, so its
    newest window, fresh at 10 s, measured `used` millicores."""
    heard(e, host(name), Optional[NodeLoad](_reading(1, used)), at(5_000))
    heard(e, host(name), Optional[NodeLoad](_reading(2, used)), at(10_000))


def _walk(
    mut e: Engine, names: List[String], id: String, cpu: UInt64, now_ms: UInt64
) raises -> Optional[HostId]:
    """Walks one new job `id` of `cpu` millicores and 1 GiB over the hosts
    `names` at `now_ms`: the host it was placed on."""
    var tables = Tables()
    var needs = Needs.shape(Resources.new(cpu, GIB, 0, Optional[String]()))
    var job = tables.submit_with(id, spec_of(needs^, 600))
    var open = OrderedMap[HostId, OpenHost]()
    for name in names:
        open.insert(host(name), OpenHost())
    var queued = List[JobRecord]()
    queued.append(job^)
    var result = walk_jobs(e, queued, open, at(now_ms))
    if len(result[0]) == 0:
        return Optional[HostId]()
    return Optional[HostId](result[0][0].host.copy())


def _names(*names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(String(name))
    return out^


def test_of_two_hosts_that_fit_the_job_goes_to_the_one_measured_lower() raises:
    var pairs = List[Tuple[String, String]]()
    pairs.append(("a", "b"))
    pairs.append(("b", "a"))
    for pair in pairs:
        var busy = pair[0]
        var idle = pair[1]
        var e = _four_jobs_on(_names("a", "b"))
        _measures(e, busy, 8_500)
        _measures(e, idle, 4_000)
        assert_equal(load_of(e, busy).value().left_cpu_millis, 8_500)
        assert_equal(load_of(e, idle).value().left_cpu_millis, 4_000)
        var chosen = _walk(e, _names("a", "b"), "j1", 200, 10_000)
        assert_true(Bool(chosen))
        assert_equal(chosen.value(), host(idle))


def test_a_host_measured_over_its_limit_takes_no_job_whatever_it_books() raises:
    var e = _four_jobs_on(_names("a", "b"))
    _measures(e, "a", 9_000)
    _measures(e, "b", 4_000)
    var first = _walk(e, _names("a", "b"), "j1", 200, 10_000)
    assert_true(Bool(first))
    assert_equal(first.value(), host("b"))
    assert_true(not Bool(_walk(e, _names("a"), "j2", 200, 10_000)))
    var refused = take_refused(e)
    var latest = refused.latest(host("a"), RefusalKind.Cpu)
    assert_true(Bool(latest))
    var r = latest.value().refusal.copy()
    assert_equal(r.counted, 9_000)
    assert_equal(r.new, 200)
    assert_equal(r.limit, 8_800)
    assert_true(Bool(r.measured_cpu_millis))
    assert_equal(r.measured_cpu_millis.value(), 9_000)


def test_a_stale_reading_charges_the_bookings_and_carries_no_measurement() raises:
    var e = _four_jobs_on(_names("a"))
    _measures(e, "a", 6_000)
    assert_true(not Bool(_walk(e, _names("a"), "j1", 4_000, 25_000)))
    var refused = take_refused(e)
    var fresh = refused.latest(host("a"), RefusalKind.Cpu).value().refusal.copy()
    assert_equal(fresh.counted, 6_000)
    assert_true(Bool(fresh.measured_cpu_millis))
    assert_equal(fresh.measured_cpu_millis.value(), 6_000)

    assert_true(not Bool(_walk(e, _names("a"), "j2", 5_000, 25_001)))
    var view = load_of(e, "a").value().copy()
    assert_true(view.fallback)
    assert_equal(view.left_cpu_millis, 4_000)
    refused = take_refused(e)
    var stale = refused.latest(host("a"), RefusalKind.Cpu).value().refusal.copy()
    assert_equal(stale.counted, 4_000)
    assert_equal(stale.new, 5_000)
    assert_true(not Bool(stale.measured_cpu_millis))

    var pairs = List[Tuple[String, String]]()
    pairs.append(("a", "b"))
    pairs.append(("b", "a"))
    for pair in pairs:
        var e2 = _four_jobs_on(_names("a", "b"))
        _measures(e2, pair[0], 4_000)
        heard(e2, host(pair[1]), Optional[NodeLoad](_reading(1, 4_000)), at(20_000))
        heard(e2, host(pair[1]), Optional[NodeLoad](_reading(2, 4_000)), at(25_000))
        var chosen = _walk(e2, _names("a", "b"), "j3", 200, 30_000)
        assert_true(Bool(chosen))
        assert_equal(chosen.value(), host(pair[1]))


def main() raises:
    test_of_two_hosts_that_fit_the_job_goes_to_the_one_measured_lower()
    test_a_host_measured_over_its_limit_takes_no_job_whatever_it_books()
    test_a_stale_reading_charges_the_bookings_and_carries_no_measurement()
    print("test_engine_measured: PASS")
