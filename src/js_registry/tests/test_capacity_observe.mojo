# =============================================================================
# test_capacity_observe.mojo: what a read of one host by its reference finds as
# the host goes silent, is held by its placer or a taint or a cordon, recovers,
# and is removed, with the boundaries of the grace period and the retention.
#
# The port of the observe tests of crates/js-registry/tests/capacity.rs:
# a_silent_host_observes_unknown_and_a_removed_host_absent,
# a_silent_host_with_work_or_a_taint_never_observes_absent,
# a_host_recovers_from_silence and
# grace_and_retention_boundaries_decide_unknown_and_absent. The manual clock
# moves by `Fixture.advance_ms`.
#
# Catches: a provider that frees a host for being silent, a removed host that
# stays unknown, a retention path that forgets a host that holds work or a
# taint, a recovered host kept unknown, an off-by-one at either deadline, a
# retention that ignores its setting, and one that forgets a host kept for its
# taint or cordon.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import HostStatus, Observed
from js_registry import Binding, DEFAULT_LOST_RETENTION_MS, MIN_LOST_RETENTION_MS
from js_registry.testing import config, cred, fixture, fixture_of, host, taint_of
from js_registry.testing_capacity import (
    HOUR_MS,
    Provider,
    open_pool,
    provider,
    reference,
    reporting,
    restore_awaiting,
)
from js_types import HostState
from js_types.cordon import Asker
from js_wire import DEFAULT_GRACE_MS, Taint

comptime RETENTION_MS: UInt64 = MIN_LOST_RETENTION_MS


def is_unknown(static_hosts: Provider, id: String) -> Bool:
    return static_hosts.observe(reference(id)) == Observed.Unknown()


def is_absent(static_hosts: Provider, id: String) -> Bool:
    return static_hosts.observe(reference(id)) == Observed.Absent()


def is_active(static_hosts: Provider, id: String) -> Bool:
    return static_hosts.observe(reference(id)) == Observed.Present(HostStatus.Active())


# (ported)
def test_a_silent_host_observes_unknown_and_a_removed_host_absent() raises:
    var fx = fixture(4)
    _ = fx.join("a", "t")
    _ = fx.join("c", "t")
    var static_hosts = provider(fx)
    assert_true(is_active(static_hosts, "a"))

    fx.pass_grace()
    assert_true(fx.registry.hosts()[0].state == HostState.Lost)
    assert_true(is_unknown(static_hosts, "a"))
    assert_false(static_hosts.is_gone(reference("a")))
    fx.advance_ms(HOUR_MS)
    assert_true(is_unknown(static_hosts, "a"))
    assert_true(is_unknown(static_hosts, "c"))

    var host_a = host("a")
    fx.registry.retire(host_a)
    assert_true(is_unknown(static_hosts, "a"))
    fx.registry.release_host(host_a)
    assert_true(is_unknown(static_hosts, "a"))
    fx.registry.remove(host_a)
    assert_true(is_absent(static_hosts, "a"))
    assert_true(static_hosts.is_gone(reference("a")))

    assert_true(is_unknown(static_hosts, "c"))
    fx.advance_ms(DEFAULT_LOST_RETENTION_MS)
    assert_true(is_absent(static_hosts, "c"))

    assert_true(is_absent(static_hosts, "zz"))
    assert_true(is_unknown(static_hosts, "not a host id: at all"))


# (ported)
def test_a_silent_host_with_work_or_a_taint_never_observes_absent() raises:
    var fx = fixture_of(config(4))
    _ = fx.join("a", "t")
    fx.placer.hold(host("a"))
    restore_awaiting(fx, "w")
    var static_hosts = provider(fx)
    assert_true(is_unknown(static_hosts, "w"))

    fx.pass_grace()
    fx.advance_ms(DEFAULT_LOST_RETENTION_MS + 1)
    for id in ["a", "w"]:
        assert_true(is_unknown(static_hosts, id), id)
    var statuses = String()
    for held in static_hosts.list():
        statuses += held.id.as_str() + ":" + String(held.status) + " "
    assert_equal(statuses, 'a:Unknown("lost") w:Unknown("awaiting") ')
    assert_equal(static_hosts.capacity().supplied, UInt32(2))


# (ported)
def test_a_host_recovers_from_silence() raises:
    var fx = fixture(4)
    var a = fx.join("a", "t")
    restore_awaiting(fx, "w")
    var static_hosts = provider(fx)
    fx.pass_grace()
    for id in ["a", "w"]:
        assert_true(is_unknown(static_hosts, id), id)
    fx.beat("a", a)
    _ = fx.join("w", "t")
    for id in ["a", "w"]:
        assert_true(is_active(static_hosts, id), id)


# (ported)
def test_grace_and_retention_boundaries_decide_unknown_and_absent() raises:
    var fx = open_pool(4, RETENTION_MS)
    var static_hosts = provider(fx)
    _ = fx.hello(reporting("a", Optional[String](), Optional[String](), Optional[String]()), cred("t"))
    fx.advance_ms(DEFAULT_GRACE_MS)
    assert_true(is_active(static_hosts, "a"))
    fx.advance_ms(1)
    assert_true(is_unknown(static_hosts, "a"))
    fx.advance_ms(RETENTION_MS - 1)
    assert_true(is_unknown(static_hosts, "a"))
    fx.advance_ms(1)
    assert_true(is_absent(static_hosts, "a"))

    var cordon_fx = open_pool(4, RETENTION_MS)
    var cordon_hosts = provider(cordon_fx)
    var until = cordon_fx.clock.now_ns() // 1_000_000 + 1_000
    var cordoned = Binding(cred("t"), None).with_cordon(Optional[UInt64](until))
    cordon_fx.registry.restore_tainted(host("w"), cordoned^)
    cordon_fx.advance_ms(DEFAULT_GRACE_MS + RETENTION_MS)
    assert_true(is_unknown(cordon_hosts, "w"))
    cordon_fx.advance_ms(1)
    assert_true(is_absent(cordon_hosts, "w"))

    var kept_fx = open_pool(4, RETENTION_MS)
    var kept_hosts = provider(kept_fx)
    var tainted = kept_fx.hello(
        reporting("t", Optional[String](), Optional[String](), Optional[String]()), cred("t")
    ).epoch
    _ = kept_fx.hello(reporting("c", Optional[String](), Optional[String](), Optional[String]()), cred("t"))
    var report = kept_fx.heartbeat("t", tainted)
    report.taint = Optional[Taint](taint_of("residue"))
    _ = kept_fx.registry.heartbeat(report, cred("t"))
    var kept_for = DEFAULT_GRACE_MS + RETENTION_MS
    var cordon = (kept_for + 2 * HOUR_MS) * 1_000_000
    _ = kept_fx.registry.cordon(host("c"), cordon, Asker.Unnamed())
    kept_fx.advance_ms(kept_for + HOUR_MS)
    for id in ["t", "c"]:
        assert_true(is_unknown(kept_hosts, id), id)
    kept_fx.advance_ms(2 * HOUR_MS)
    assert_true(is_unknown(kept_hosts, "t"))
    assert_true(is_absent(kept_hosts, "c"))


def main() raises:
    test_a_silent_host_observes_unknown_and_a_removed_host_absent()
    test_a_silent_host_with_work_or_a_taint_never_observes_absent()
    test_a_host_recovers_from_silence()
    test_grace_and_retention_boundaries_decide_unknown_and_absent()
    print("test_capacity_observe: PASS")
