# =============================================================================
# test_rank.mojo: a registered host's machine provider and its rank, from its
# binding alone, and the order of the Default platform a configuration gives.
#
# The port of crates/js-lease-server/src/sched/rank_tests.rs: the tests
# rank_of_a_static_host_and_a_bound_elastic_host,
# without_a_platform_static_comes_before_the_pools_launched_hosts and
# the_order_is_the_default_platforms_machine_providers.
#
# Differences from the Rust tests: Rust writes the server's configuration file
# in a directory of its own and resolves it with a fake cloud kind. The Mojo
# port takes the resolved part the order is made from (`RankConfig`), so the
# tests build it by hand: the declared machine providers and platforms the
# file of the Rust test declares, and the providers and the platform the
# shorthand `provider = { ... }` of a pool makes (a `static` machine provider,
# the launching one, and a `default` platform naming the two).
# The tests after the third are new: they hold the order to the rules the
# file's resolution gives it (a platform whose jobs do not run on hosts of ours
# is skipped, a platform or provider that is not declared is skipped, and a
# pool that reaches no provider has no order).
#
# Catches: a wrong index, a default rank for a host the platform does not
# list, and a provider read from the instance's text, which the mint route
# takes as it is given; a default order that puts the launched hosts first; an
# order taken from anywhere but the platforms, one that drops a platform after
# the first, a provider listed twice, and a launching provider named by its
# table name, which no binding carries.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_registry import Binding, Credential
from js_types import ProviderId
from js_wire import InstanceIdentity

from js_server_passes.rank import (
    RankConfig,
    RankPlatform,
    RankPool,
    RankProvider,
    order_of,
    rank,
    static_provider,
    static_then,
)


def _texts(*items: String) -> List[String]:
    """The texts `items`, in order."""
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


def _id(name: String) raises -> ProviderId:
    return ProviderId.new(name)


def _bound(provider: String, instance_id: String) -> Binding:
    """A binding of a credential held from before certificates, naming the
    instance `instance_id` of `provider`."""
    return Binding(
        Credential.of_token("join-token-0123456789"),
        Optional[InstanceIdentity](InstanceIdentity(provider, instance_id)),
    )


def _joined() -> Binding:
    """A binding that names no instance."""
    return Binding(
        Credential.of_token("join-token-0123456789"),
        Optional[InstanceIdentity](),
    )


def _at(order: List[ProviderId], binding: Optional[Binding]) raises -> String:
    """The position `binding` ranks at in `order`, and the provider it names,
    as `<position> <provider>`; `none` when it has no rank."""
    var found = rank(order, binding)
    if not found:
        return String("none")
    return String(found.value().position()) + " " + String(found.value().provider())


def _order(*names: String) raises -> List[ProviderId]:
    var out = List[ProviderId]()
    for name in names:
        out.append(ProviderId.new(name))
    return out^


def _same(got: Optional[List[ProviderId]], expected: List[ProviderId]) raises:
    assert_true(Bool(got))
    ref order = got.value()
    assert_equal(len(order), len(expected))
    for i in range(len(expected)):
        assert_equal(order[i].as_str(), expected[i].as_str())


def test_rank_of_a_static_host_and_a_bound_elastic_host() raises:
    var joined = Optional[Binding](_joined())
    var launched = Optional[Binding](_bound("cloud", "cloud-7"))
    var minted = Optional[Binding](_bound("lambdalabs", "i-1"))
    var order = _order("static", "cloud")
    assert_equal(_at(order, Optional[Binding]()), "0 static")
    assert_equal(_at(order, joined), "0 static")
    assert_equal(_at(order, launched), "1 cloud")
    assert_equal(_at(order, minted), "1 cloud")
    var reversed = _order("cloud", "static")
    assert_equal(_at(reversed, joined), "1 static")
    assert_equal(_at(reversed, launched), "0 cloud")

    assert_equal(_at(_order("static"), launched), "none")
    assert_equal(_at(_order("cloud"), joined), "none")
    assert_equal(_at(_order("cloud"), Optional[Binding]()), "none")


def test_without_a_platform_static_comes_before_the_pools_launched_hosts() raises:
    var order = static_then(_id("burst"))
    assert_equal(len(order), 2)
    assert_true(order[0] == static_provider())
    assert_equal(order[1].as_str(), "burst")
    assert_equal(static_provider().as_str(), "static")


def _declared(first: String, second: String) -> RankConfig:
    """The tables the file of the Rust test declares: the machine providers
    `rack` (static) and `cloud` (launching), and the Default platform `ours`
    that lists `first` and `second`, with the pool `gpu` listing `ours`."""
    var config = RankConfig()
    config.machine_providers.append(RankProvider(name="rack", launches=False))
    config.machine_providers.append(RankProvider(name="cloud", launches=True))
    var listed = List[String]()
    listed.append(first)
    listed.append(second)
    config.platforms.append(
        RankPlatform(id="ours", has_hosts=True, machine_providers=listed^)
    )
    var named = List[String]()
    named.append("ours")
    config.pools.append(RankPool(name="gpu", platforms=named^))
    return config^


def _racks(mut config: RankConfig, pool_lists: List[String]):
    """Adds the Default platform `racks` that lists `rack` alone, and makes
    the pool `gpu` list `pool_lists`."""
    var listed = List[String]()
    listed.append("rack")
    config.platforms.append(
        RankPlatform(id="racks", has_hosts=True, machine_providers=listed^)
    )
    config.pools[0].platforms = pool_lists.copy()


def _shorthand() -> RankConfig:
    """What the shorthand `provider = { ... }` of the pool `gpu` makes: the
    `static` machine provider, the launching one, and the Default platform
    that names them."""
    var config = RankConfig()
    config.machine_providers.append(RankProvider(name="made.static", launches=False))
    config.machine_providers.append(RankProvider(name="made.gpu.fake-cloud", launches=True))
    var listed = List[String]()
    listed.append("made.static")
    listed.append("made.gpu.fake-cloud")
    config.platforms.append(
        RankPlatform(id="made.gpu", has_hosts=True, machine_providers=listed^)
    )
    var named = List[String]()
    named.append("made.gpu")
    config.pools.append(RankPool(name="gpu", platforms=named^))
    return config^


def test_the_order_is_the_default_platforms_machine_providers() raises:
    var explicit = _declared("rack", "cloud")
    var shorthand = _shorthand()
    _same(order_of(explicit, _id("gpu")), _order("static", "gpu"))
    _same(order_of(shorthand, _id("gpu")), _order("static", "gpu"))
    assert_false(Bool(order_of(explicit, _id("other"))))
    assert_false(Bool(order_of(shorthand, _id("other"))))

    # The launching provider listed first, and a pool over two platforms that
    # both list `rack`: the platforms' order, then each platform's, each
    # provider once.
    var reversed = _declared("cloud", "rack")
    _same(order_of(reversed, _id("gpu")), _order("gpu", "static"))
    var racks_first = _declared("rack", "cloud")
    _racks(racks_first, _texts("racks", "ours"))
    _same(order_of(racks_first, _id("gpu")), _order("static", "gpu"))
    var ours_first = _declared("cloud", "rack")
    _racks(ours_first, _texts("ours", "racks"))
    _same(order_of(ours_first, _id("gpu")), _order("gpu", "static"))


def test_a_platform_whose_jobs_do_not_run_on_hosts_of_ours_adds_no_provider() raises:
    var config = _declared("rack", "cloud")
    var listed = List[String]()
    listed.append("cloud")
    config.platforms.append(
        RankPlatform(id="remote", has_hosts=False, machine_providers=listed^)
    )
    config.platforms[0].machine_providers = _texts("rack")
    config.pools[0].platforms = _texts("remote", "ours")
    _same(order_of(config, _id("gpu")), _order("static"))


def test_a_platform_or_provider_that_is_not_declared_adds_nothing() raises:
    var config = _declared("rack", "missing")
    config.pools[0].platforms = _texts("nowhere", "ours")
    _same(order_of(config, _id("gpu")), _order("static"))


def test_a_pool_that_reaches_no_provider_has_no_order() raises:
    var config = _declared("missing", "absent")
    assert_false(Bool(order_of(config, _id("gpu"))))
    config.pools[0].platforms = List[String]()
    assert_false(Bool(order_of(config, _id("gpu"))))


def test_several_launching_providers_are_one_entry_at_the_first_place() raises:
    var config = _declared("cloud", "rack")
    config.machine_providers.append(RankProvider(name="other-cloud", launches=True))
    config.platforms[0].machine_providers = _texts(
        "cloud", "other-cloud", "rack", "cloud"
    )
    _same(order_of(config, _id("gpu")), _order("gpu", "static"))


def main() raises:
    test_rank_of_a_static_host_and_a_bound_elastic_host()
    test_without_a_platform_static_comes_before_the_pools_launched_hosts()
    test_the_order_is_the_default_platforms_machine_providers()
    test_a_platform_whose_jobs_do_not_run_on_hosts_of_ours_adds_no_provider()
    test_a_platform_or_provider_that_is_not_declared_adds_nothing()
    test_a_pool_that_reaches_no_provider_has_no_order()
    test_several_launching_providers_are_one_entry_at_the_first_place()
    print("test_rank: PASS")
