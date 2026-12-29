# =============================================================================
# test_registry_edges.mojo: Mojo-only tests of the edges of the registry's own
# types and of the test support the other tests build on: the sentence of every
# error, the equality of values that differ, the map that replaces a value, an
# adopted host that keeps no claim and no binding, and the helpers that refuse.
# None of these has a Rust test of its own: the Rust `Display` and `PartialEq`
# are derived there.
#
# Catches: an error whose text drifts from the Rust one, an equality that
# ignores the length or a member, a map that adds a second entry for a key, a
# heartbeat that invents a claim for a host that has none, a binding listed for a
# host that has none, a quota default that wraps around past `UInt64.MAX`, and a
# test helper that answers when it should refuse.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_registry import (
    Adopted,
    Binding,
    ConfigError,
    Credential,
    NodeSession,
    OrderedMap,
    Refusal,
    session_digest,
)
from js_registry.config_shape import quota_default
from js_registry.load import BadLease, LoadSeconds
from js_registry.testing import (
    Fixture,
    bound_taint,
    cred,
    fixture,
    hello,
    host,
    host_view,
    map,
)
from js_registry.testing_capacity import same_bindings, same_hosts
from js_types import HostId
from js_types import Shape
from js_wire import Phase


def test_every_config_error_reads_as_its_rust_sentence() raises:
    assert_equal(
        String(ConfigError.LostRetention()),
        "the lost-host retention must be between one minute and thirty days",
    )
    assert_equal(
        String(ConfigError.WholeNodeClass()),
        "whole-node settings need a class that offers the whole-node lease",
    )
    assert_true(String(ConfigError.WholeZero("max_whole_node")).byte_length() > 0)
    assert_equal(
        String(ConfigError.PoolNamedTwice("farm")),
        'two pools are named "farm": a hello could not say which it joins',
    )
    assert_equal(
        String(ConfigError.DedicatedKeep()),
        "keep_for_ordinary is for mixed pools; a dedicated pool keeps none",
    )
    assert_true(String(ConfigError.WholeCeiling()).byte_length() > 0)
    assert_true(String(ConfigError.WholeAboveMachines()).byte_length() > 0)
    assert_equal(
        String(ConfigError.QuotaWithoutDisk()),
        "a pool that names scratch-quota must set a disk_bytes above zero",
    )
    assert_equal(
        String(ConfigError.ShareClass()),
        "must name a class that books part of a host, other than the pool's class",
    )
    assert_true(ConfigError.WholeZero("a") != ConfigError.WholeZero("b"))
    assert_false(ConfigError.WholeZero("a") != ConfigError.WholeZero("a"))


def test_the_session_refusals_read_as_their_sentences_and_differ_by_variant() raises:
    assert_equal(String(Refusal.StaleEpoch()), "the session epoch is not the current one")
    assert_equal(String(Refusal.SessionMismatch()), "the heartbeat does not carry the session secret")
    assert_equal(String(Refusal.SessionUnavailable()), "no session secret could be made")
    assert_true(Refusal.PoolFull() != Refusal.HostLive())
    assert_true(Refusal.HostContract("a") != Refusal.HostContract("b"))
    assert_true(Refusal.HostContract("a") == Refusal.HostContract("a"))


def test_a_bad_lease_error_reads_as_its_sentence() raises:
    assert_equal(String(BadLease()), "the load names a lease that is not of the form term-seq")
    assert_true(BadLease() == BadLease())
    assert_false(BadLease() != BadLease())


def seconds(cpu: List[UInt32], pressure: List[UInt16]) -> LoadSeconds:
    return LoadSeconds(cpu_millis=cpu.copy(), cpu_pressure_some_permille=pressure.copy())


def test_a_load_series_differs_by_length_and_by_value() raises:
    var cpu = List[UInt32]()
    cpu.append(100)
    cpu.append(200)
    var pressure = List[UInt16]()
    pressure.append(5)
    var same = seconds(cpu, pressure)
    assert_true(same == seconds(cpu, pressure))
    var shorter = List[UInt32]()
    shorter.append(100)
    assert_true(same != seconds(shorter, pressure))
    assert_true(same != seconds(cpu, List[UInt16]()))
    var other_cpu = List[UInt32]()
    other_cpu.append(100)
    other_cpu.append(201)
    assert_true(same != seconds(other_cpu, pressure))
    var other_pressure = List[UInt16]()
    other_pressure.append(6)
    assert_true(same != seconds(cpu, other_pressure))
    assert_true(LoadSeconds() == LoadSeconds())


def test_a_credential_of_another_length_is_another_credential() raises:
    var short = List[UInt8]()
    short.append(1)
    assert_true(Credential(_bytes=short) != cred("a"))
    assert_true(Credential(_bytes=short) == Credential(_bytes=short))


def test_a_map_replaces_the_value_of_a_key_it_holds() raises:
    var table = OrderedMap[String, Int]()
    table.insert("a", 1)
    table.insert("b", 2)
    table.insert("a", 3)
    assert_equal(len(table), 2)
    assert_equal(table.get("a").value(), 3)
    assert_equal(table.get("b").value(), 2)


def test_a_quota_default_past_the_largest_count_is_none() raises:
    var caps = map(List[Tuple[String, String]]())
    _ = caps.insert("scratch-quota", "project")
    _ = caps.insert("scratch-default-gib", "99999999999999999999")
    assert_false(Bool(quota_default(caps)))
    _ = caps.insert("scratch-default-gib", "18446744073709551615")
    assert_false(Bool(quota_default(caps)))
    _ = caps.insert("scratch-default-gib", "+7")
    assert_equal(quota_default(caps).value(), UInt64(7) << 30)


def bare_session(epoch: UInt64) -> NodeSession:
    """A session with no claim and no binding."""
    return NodeSession(
        epoch=epoch,
        session=Optional[List[UInt8]](session_digest("s")),
        pool="builders",
        claim=Optional[Shape](),
        labels=map(List[Tuple[String, String]]()),
        phase=Phase.Serving,
        agent_process=Optional[String](),
        agent_version=Optional[String](),
        swap_bytes=Optional[UInt64](),
        agent_start_secs=Optional[UInt64](),
        silent_for=0,
        binding=Optional[Binding](),
    )


def test_an_adopted_host_with_no_claim_and_no_binding_keeps_neither() raises:
    var fx = fixture(2)
    assert_true(fx.registry.adopt(host("a"), bare_session(1)) == Adopted.Installed)
    assert_equal(len(fx.registry.bindings()), 0)
    assert_false(Bool(host_view(fx, "a").claim))
    var beat = fx.heartbeat("a", 1)
    beat.session = "s"
    beat.swap_bytes = Optional[UInt64](1 << 30)
    beat.zswap = Optional[Bool](True)
    _ = fx.registry.heartbeat(beat, cred("t"))
    assert_false(Bool(host_view(fx, "a").claim))
    assert_equal(len(fx.placer.reshaped()), 0)


def test_the_test_helpers_refuse_what_they_cannot_answer() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    var admitted_refused = False
    try:
        _ = fx.refused_hello(hello("b"), cred("t"))
    except:
        admitted_refused = True
    assert_true(admitted_refused)
    var taken_refused = False
    try:
        _ = fx.refused_beat(fx.heartbeat("a", 1), cred("t"))
    except:
        taken_refused = True
    assert_true(taken_refused)
    var no_view = False
    try:
        _ = host_view(fx, "ghost")
    except:
        no_view = True
    assert_true(no_view)
    var no_binding = False
    try:
        _ = bound_taint(fx, "ghost")
    except:
        no_binding = True
    assert_true(no_binding)


def test_the_recording_placer_releases_only_the_host_named() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    _ = fx.join("b", "t")
    fx.placer.hold(host("a"))
    fx.placer.hold(host("b"))
    fx.placer.release(host("a"))
    assert_false(fx.placer.holds_work_on(host("a")))
    assert_true(fx.placer.holds_work_on(host("b")))


def test_the_comparison_helpers_see_a_difference() raises:
    var fx = fixture(3)
    _ = fx.join("a", "t")
    var before = fx.registry.hosts()
    var bindings = fx.registry.bindings()
    _ = fx.join("b", "t")
    assert_false(same_hosts(before, fx.registry.hosts()))
    assert_false(same_bindings(bindings, fx.registry.bindings()))
    var changed = fx.registry.hosts()
    changed[0].epoch = 9
    assert_false(same_hosts(fx.registry.hosts(), changed))
    var other = OrderedMap[HostId, Binding]()
    other.insert(host("a"), Binding(cred("x"), None))
    other.insert(host("b"), fx.registry.bindings().get(host("b")).value().copy())
    assert_false(same_bindings(fx.registry.bindings(), other))
    assert_true(same_bindings(fx.registry.bindings(), fx.registry.bindings()))


def main() raises:
    test_every_config_error_reads_as_its_rust_sentence()
    test_the_session_refusals_read_as_their_sentences_and_differ_by_variant()
    test_a_bad_lease_error_reads_as_its_sentence()
    test_a_load_series_differs_by_length_and_by_value()
    test_a_credential_of_another_length_is_another_credential()
    test_a_map_replaces_the_value_of_a_key_it_holds()
    test_a_quota_default_past_the_largest_count_is_none()
    test_an_adopted_host_with_no_claim_and_no_binding_keeps_neither()
    test_the_test_helpers_refuse_what_they_cannot_answer()
    test_the_recording_placer_releases_only_the_host_named()
    test_the_comparison_helpers_see_a_difference()
    print("test_registry_edges: PASS")
