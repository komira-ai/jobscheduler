# =============================================================================
# test_forget_host.mojo: the forgetting of one host now (`Registry.forget_host`),
# for the operator's retirement of a host id: a lost or awaiting host leaves the
# pool's count, the bindings and the placer's picture, and a live host is kept.
#
# The port of crates/js-registry/tests/forget_host.rs: every test, and the
# `pool_cap` cases of crates/js-registry/tests/uncapped_pool.rs that read the
# cap (see test_uncapped_pool).
#
# Catches: a forget of a live host, a forgotten host that still counts toward
# the cap or keeps its binding, a repeat that tells the placer again, and a
# forget that keeps every host it has not heard from.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_registry import Binding, Refusal
from js_registry.testing import cred, fixture, hello, host, taint_of
from js_wire import Taint


# (ported)
def test_a_lost_host_is_forgotten_and_its_place_in_the_pool_is_free_again() raises:
    var fx = fixture(1)
    _ = fx.join("old", "t")
    var old = host("old")
    var full = fx.refused_hello(hello("new"), cred("t"))
    assert_true(full == Refusal.PoolFull())

    assert_false(fx.registry.forget_host(old))  # a live host is kept
    assert_equal(len(fx.registry.hosts()), 1)
    fx.pass_grace()
    assert_true(fx.registry.forget_host(old))  # a lost host is forgotten
    assert_equal(len(fx.registry.hosts()), 0)
    assert_false(fx.registry.bindings().contains(old))
    var told = fx.placer.gone_hosts()
    assert_equal(len(told), 1)
    assert_equal(told[0].as_str(), "old")

    assert_equal(fx.join("new", "t"), UInt64(1))
    assert_false(fx.registry.forget_host(old))  # a repeat forgets nothing
    assert_false(fx.registry.forget_host(host("never")))
    assert_equal(len(fx.placer.gone_hosts()), 1)


# (ported)
def test_an_awaiting_host_is_forgotten() raises:
    var fx = fixture(1)
    var binding = Binding(cred("t"), None).with_taint(Optional[Taint](taint_of("residue")))
    fx.registry.restore_tainted(host("old"), binding^)
    var full = fx.refused_hello(hello("new"), cred("t"))
    assert_true(full == Refusal.PoolFull())
    assert_true(fx.registry.forget_host(host("old")))
    assert_equal(len(fx.registry.bindings()), 0)
    assert_equal(fx.join("new", "t"), UInt64(1))


def main() raises:
    test_a_lost_host_is_forgotten_and_its_place_in_the_pool_is_free_again()
    test_an_awaiting_host_is_forgotten()
    print("test_forget_host: PASS")
