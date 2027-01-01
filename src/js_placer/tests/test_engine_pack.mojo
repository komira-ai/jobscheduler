# =============================================================================
# test_engine_pack.mojo: the pack limit in a walk over the queued jobs: a host
# is packed only to the limit (0.5 of its cores at the default), and past it the
# least full host takes the job.
#
# Covers js_placer/engine_walk.mojo; the port of
# crates/js-sched-placer/src/engine_pack_tests.rs.
#
# Differences from Rust:
#
#   - The booked CPU of each host is an `OrderedMap[HostId, UInt64]`.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import JobRecord, Needs
from js_placer.engine import Engine
from js_placer.engine_walk import walk_jobs
from js_placer.room import OpenHost
from js_placer.testing import Tables, at, host, spec_of
from js_placer.testing_engine import engine
from js_sched.ordered import OrderedMap
from js_types import HostId, JobId, Resources

comptime JOB_CPU: UInt64 = 1_000
"""What a queued job books: one core."""
comptime CORES: UInt64 = 8_000
"""What a host's cores are: 8000 m."""
comptime LIMIT: UInt64 = CORES // 2
"""50% of a host's cores: the default pack limit."""


def _burst(mut e: Engine, names: List[String], count: Int) raises -> List[HostId]:
    """Walks `count` new jobs of `JOB_CPU` over the hosts `names` in ONE walk: the
    host each was placed on, in queue order."""
    var tables = Tables()
    var queued = List[JobRecord]()
    for n in range(count):
        var needs = Needs.shape(Resources.new(JOB_CPU, UInt64(1) << 20, 0, Optional[String]()))
        var id = String(n)
        while id.byte_length() < 3:
            var joined = "0" + id
            id = joined^
        queued.append(tables.submit_with("new-" + id, spec_of(needs^, 600)))
    var open = OrderedMap[HostId, OpenHost]()
    for name in names:
        open.insert(host(name), OpenHost())
    var result = walk_jobs(e, queued, open, at(0))
    assert_equal(len(result[1]), 0)
    var placed = OrderedMap[JobId, HostId]()
    for d in result[0]:
        placed.insert(d.job.copy(), d.host.copy())
    var out = List[HostId]()
    for job in queued:
        out.append(placed.get(job.id).value().copy())
    return out^


def test_a_burst_packs_a_host_to_half_then_places_on_the_least_full() raises:
    var names = List[String]()
    for n in range(1, 7):
        names.append("h" + String(n))
    var none = List[Tuple[String, List[UInt64]]]()
    for name in names:
        none.append((name, List[UInt64]()))
    var e = engine(none)
    var chosen = _burst(e, names, 48)

    var booked = OrderedMap[HostId, UInt64]()
    for name in names:
        booked.insert(host(name), 0)
    for n in range(len(chosen)):
        var on = chosen[n].copy()
        var before = booked.get(on).value()
        if n < 24:
            assert_true(before + JOB_CPU <= LIMIT)
            assert_true(on == chosen[n // 4 * 4])
        else:
            var least = booked.value_at(0)
            for i in range(len(booked)):
                if booked.value_at(i) < least:
                    least = booked.value_at(i)
            assert_equal(before, least)
        booked.insert(on^, before + JOB_CPU)
    var started = List[HostId]()
    for i in range(6):
        var h = chosen[i * 4].copy()
        var seen = False
        for s in started:
            if s == h:
                seen = True
        if not seen:
            started.append(h^)
    assert_equal(len(started), 6)
    for i in range(len(booked)):
        assert_equal(booked.value_at(i), CORES)


def test_a_host_past_the_limit_is_passed_over_for_one_within_it() raises:
    var seven = List[UInt64]()
    for n in range(1, 8):
        seven.append(UInt64(n))
    var two = List[UInt64]()
    two.append(101)
    two.append(102)
    var pairs = List[Tuple[String, String]]()
    pairs.append(("a", "b"))
    pairs.append(("b", "a"))
    for pair in pairs:
        var spec = List[Tuple[String, List[UInt64]]]()
        spec.append((pair[0], seven.copy()))
        spec.append((pair[1], two.copy()))
        var e = engine(spec)
        var names = List[String]()
        names.append("a")
        names.append("b")
        var chosen = _burst(e, names, 1)
        assert_equal(len(chosen), 1)
        assert_true(chosen[0] == host(pair[1]))


def main() raises:
    test_a_burst_packs_a_host_to_half_then_places_on_the_least_full()
    test_a_host_past_the_limit_is_passed_over_for_one_within_it()
    print("test_engine_pack: PASS")
