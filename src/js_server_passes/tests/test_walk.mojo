# =============================================================================
# test_walk.mojo: the server's pass over the queued jobs walks the Default
# platform's machine providers in order (design section 5.6, pass 1): a host
# whose binding names no instance is of the `static` provider, one whose hello
# named an instance of the pool's launching provider, and a free host of the
# first provider in order takes a job before any other. Everything runs in
# process on a manual clock; no listener is bound.
#
# The port of crates/js-lease-server/src/sched/walk_tests.rs: the tests
# default_platform_without_config_keeps_static_then_registered,
# a_free_host_of_a_later_provider_is_used_before_any_launch,
# hosts_rank_by_their_binding_alone and
# a_placed_job_stays_on_its_host_when_an_earlier_provider_frees.
#
# Differences from the Rust tests: the platform's order is the `providers`
# argument of `rig_of`; a cordon's length is nanoseconds; `queued` is the ids
# of the jobs the job tables hold queued.
#
# Catches: a default order that ranks the launched hosts first, and one that
# ranks every host alike and lets the score decide; a pass that leaves the job
# waiting for the first provider's host while a later provider's sits idle; a
# provider inferred from a host's name or its instance's text, and a default
# rank for a host the platform does not list; a pass that walks a placed job
# again.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import JobId
from js_registry.testing import taint_of
from js_server_passes.rank import static_provider
from js_types import HostId, ProviderId
from js_types.cordon import Asker
from js_wire import Hello, InstanceIdentity

from js_server_passes.place import place_jobs
from js_server_passes.testing_engine import GIB, Rig, config_of, hello_of, pool, rig_of

comptime _TEN_MINUTES: UInt64 = 600 * 1_000_000_000


def _host(name: String) raises -> HostId:
    return HostId.new(name)


def _launched(name: String, provider: String) raises -> Hello:
    """The hello of `name`, launched for the pool: it names an instance, under
    `provider`."""
    var hello = hello_of(name, 16_000, 32 * GIB)
    hello.instance = Optional[InstanceIdentity](InstanceIdentity(provider, "i-" + name))
    return hello^


def _two_providers(order: Optional[List[ProviderId]]) raises -> Rig:
    """The agent side of a server whose pool lists 8 cores and 16 GiB, and
    whose two hosts claim 16 cores and 32 GiB and are booked so, from the flags
    (no platform), with `static-1` joined with the pool's token and `cloud-1`
    launched for the pool; `order` replaces the order of no configuration when
    given."""
    var config = config_of(pool(3, 8_000, ""), List[String]())
    var r = rig_of(config, order)
    r.hello(hello_of("static-1", 16_000, 32 * GIB))
    r.hello(_launched("cloud-1", "burst"))
    return r^


def _place_on(mut r: Rig, id: String, on: String, others: List[String]) raises:
    """Places a job on `on` alone: the `others` are cordoned for the pass."""
    var registry = r.registry()
    for other in others:
        _ = registry.cordon(_host(other), _TEN_MINUTES, Asker.Unnamed())
    assert_equal(r.place(id, 1_000, GIB).value(), on)
    for other in others:
        _ = registry.uncordon(_host(other), None)


def _queued(r: Rig) raises -> List[String]:
    """The jobs still queued: what the scaler reads its demand from, so none
    means it launches nothing for them."""
    var out = List[String]()
    for job in r.jobs[].queued():
        out.append(String(job.id))
    return out^


def _names(first: String, second: String = "") -> List[String]:
    var out = List[String]()
    out.append(first)
    if second != "":
        out.append(second)
    return out^


def test_default_platform_without_config_keeps_static_then_registered() raises:
    var r = _two_providers(Optional[List[ProviderId]]())
    _place_on(r, "warm", "cloud-1", _names("static-1"))
    assert_equal(r.place("job", 1_000, GIB).value(), "static-1")


def test_a_free_host_of_a_later_provider_is_used_before_any_launch() raises:
    var full = _two_providers(Optional[List[ProviderId]]())
    assert_equal(full.place("fill", 16_000, GIB).value(), "static-1")
    assert_equal(full.place("fill-slack", 1_600, GIB).value(), "static-1")
    assert_equal(full.place("job", 1_000, GIB).value(), "cloud-1")
    assert_equal(len(_queued(full)), 0)

    var cordoned = _two_providers(Optional[List[ProviderId]]())
    _ = cordoned.registry().cordon(_host("static-1"), _TEN_MINUTES, Asker.Unnamed())
    assert_equal(cordoned.place("job", 1_000, GIB).value(), "cloud-1")
    assert_equal(len(_queued(cordoned)), 0)

    var tainted = _two_providers(Optional[List[ProviderId]]())
    assert_true(tainted.registry().taint_host(_host("static-1"), taint_of("disk-errors")))
    assert_equal(tainted.place("job", 1_000, GIB).value(), "cloud-1")
    assert_equal(len(_queued(tainted)), 0)


def test_hosts_rank_by_their_binding_alone() raises:
    var r = _two_providers(Optional[List[ProviderId]]())
    r.hello(_launched("static-2", "lambdalabs"))
    _place_on(r, "warm", "static-2", _names("static-1", "cloud-1"))
    assert_equal(r.place("job", 1_000, GIB).value(), "static-1")
    _place_on(r, "other", "static-2", _names("static-1", "cloud-1"))

    var only = List[ProviderId]()
    only.append(static_provider())
    var only_static = _two_providers(Optional[List[ProviderId]](only^))
    _ = only_static.registry().cordon(_host("static-1"), _TEN_MINUTES, Asker.Unnamed())
    assert_false(Bool(only_static.place("job", 1_000, GIB)))
    var found = False
    for view in only_static.registry().hosts():
        if view.id == _host("cloud-1"):
            found = True
    assert_true(found)


def test_a_placed_job_stays_on_its_host_when_an_earlier_provider_frees() raises:
    var r = _two_providers(Optional[List[ProviderId]]())
    _place_on(r, "job", "cloud-1", _names("static-1"))
    _ = place_jobs(r.agents)
    var id = JobId.parse("job")
    var allocation = r.jobs[].get_allocation(id).value().copy()
    assert_true(allocation.host == _host("cloud-1"))
    var live = r.jobs[].live_allocations()
    var count = 0
    for row in live:
        if row.job == id:
            count += 1
    assert_equal(count, 1)
    assert_equal(len(_queued(r)), 0)


def main() raises:
    test_default_platform_without_config_keeps_static_then_registered()
    test_a_free_host_of_a_later_provider_is_used_before_any_launch()
    test_hosts_rank_by_their_binding_alone()
    test_a_placed_job_stays_on_its_host_when_an_earlier_provider_frees()
    print("test_walk: PASS")
