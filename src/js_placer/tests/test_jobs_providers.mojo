# =============================================================================
# test_jobs_providers.mojo: the mount providers a host's agent reports down: the walk keeps a share job that names one of them off that host, and places there a job that names none of them.
#
# Covers js_placer/engine_walk.mojo and js_placer/room.mojo (`OpenHost.providers_down`); the port of crates/js-sched-placer/src/jobs_providers_tests.rs.
#
# Differences from Rust:
#
#   - `placed_naming` answers an `Optional[HostId]` and, when none, whether some open host could run the job through its second result.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import mount_provider_key
from js_jobs import JobRecord
from js_placer.engine_walk import walk_jobs
from js_placer.room import OpenHost
from js_placer.testing import Tables, at, host
from js_placer.testing_engine import candidate, engine_over, share
from js_types import Candidate
from js_sched.ordered import OrderedMap
from js_types import HostId, Resources, Shape




def _placed_naming(names: List[String], down: List[String], open: List[String]) raises -> Tuple[Optional[HostId], Bool]:
    # Where a walk at 1 s over the open hosts `open` places a share job that names the providers `names`, when `a` reports `down` down and `b` none (both hosts report `cache` and `tierstore`): the host, or none with whether some open host could run it.
    var tables = Tables()
    var job = share(tables, "provided")
    for name in names:
        _ = job.spec.constraints.capabilities.insert(mount_provider_key(name), "true")
    var candidates = List[Candidate]()
    for name in ["a", "b"]:
        var one = candidate(name, List[UInt64]())
        var caps = one.shape.capabilities()
        for provider in ["cache", "tierstore"]:
            _ = caps.insert(mount_provider_key(provider), "true")
        var resources = Resources.new(8000, UInt64(16) << 30, 0, Optional[String]())
        one.shape = Shape.new(resources^, caps^)
        candidates.append(one^)
    var e = engine_over(candidates)
    var offers = OrderedMap[HostId, OpenHost]()
    for name in open:
        var offer = OpenHost()
        if name == "a":
            offer.providers_down = down.copy()
        offers.insert(host(name), offer^)
    var queue = List[JobRecord]()
    queue.append(job^)
    var walked = walk_jobs(e, queue, offers, at(1_000))
    if len(walked[0]) == 1 and len(walked[1]) == 0:
        return (Optional[HostId](walked[0][0].host.copy()), False)
    assert_equal(len(walked[0]), 0)
    assert_equal(len(walked[1]), 1)
    return (Optional[HostId](), walked[1][0].capable)


def _names(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item)
    return out^


def test_a_job_naming_a_provider_down_on_a_host_is_placed_elsewhere() raises:
    var only_a = _placed_naming(_names("tierstore"), _names("tierstore"), _names("a"))
    assert_false(Bool(only_a[0]))
    assert_false(only_a[1])
    var both_open = _placed_naming(_names("tierstore"), _names("tierstore"), _names("a", "b"))
    assert_true(both_open[0].value() == host("b"))
    var two = _placed_naming(_names("cache", "tierstore"), _names("tierstore"), _names("a"))
    assert_false(Bool(two[0]))
    assert_false(two[1])


def test_a_provider_down_bars_only_the_jobs_that_name_it() raises:
    var none_named = _placed_naming(_names(), _names("tierstore"), _names("a"))
    assert_true(none_named[0].value() == host("a"))
    var cache = _placed_naming(_names("cache"), _names("tierstore"), _names("a"))
    assert_true(cache[0].value() == host("a"))
    var up = _placed_naming(_names("tierstore"), _names(), _names("a"))
    assert_true(up[0].value() == host("a"))


def main() raises:
    test_a_job_naming_a_provider_down_on_a_host_is_placed_elsewhere()
    test_a_provider_down_bars_only_the_jobs_that_name_it()
