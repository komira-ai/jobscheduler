# Ported from crates/js-registry/tests/binding.rs. The registry of the two
# secret-source tests is built over a `ManualClock` at time zero, with
# `NullPlacer` as its placer, and the OS source is `os_registry`.

from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_registry import (
    Binding,
    ConfigError,
    Credential,
    DEFAULT_LOST_RETENTION_MS,
    MAX_LOST_RETENTION_MS,
    MIN_LOST_RETENTION_MS,
    NullPlacer,
    Refusal,
    Registry,
    SequentialSessions,
    SessionSource,
    os_registry,
)
from js_registry.session import SECRET_BYTES
from js_registry.testing import Fixture, config, cred, fixture, fixture_of, heartbeat, hello, host
from js_types import HostState
from js_wire import DEFAULT_GRACE_MS, InstanceIdentity, Phase, Taint, Hello
from js_wire import refusal as wire_refusal

comptime RETENTION_MS: UInt64 = MIN_LOST_RETENTION_MS


def instance(id: String) -> InstanceIdentity:
    return InstanceIdentity("aws", id.copy())


def on(host_name: String, id: String) -> Hello:
    var claim = hello(host_name)
    claim.instance = Optional[InstanceIdentity](instance(id))
    return claim^


def short_retention(max_machines: Int) raises -> Fixture:
    return fixture_of(config(max_machines).with_lost_retention(RETENTION_MS))


def tainted(var binding: Binding) -> Binding:
    var taint = Taint(String("check"), Optional[String](), Optional[String]())
    return binding^.with_taint(Optional[Taint](taint^))


def lost_for_retention(fx: Fixture):
    fx.advance_ms(DEFAULT_GRACE_MS + RETENTION_MS)


# (ported)
def test_instance_bound_host_refuses_another_instance_with_the_same_token() raises:
    var fx = fixture(4)
    _ = fx.hello(on("a", "i-1"), cred("t"))
    fx.pass_grace()
    var other = fx.refused_hello(on("a", "i-2"), cred("t"))
    assert_true(other == Refusal.HostBound())
    assert_equal(String(other.code()), String(wire_refusal.HOST_BOUND))
    var none = fx.refused_hello(hello("a"), cred("t"))
    assert_true(none == Refusal.HostBound())
    var other_provider = on("a", "i-1")
    other_provider.instance.value().provider = "gcp"
    var elsewhere = fx.refused_hello(other_provider, cred("t"))
    assert_true(elsewhere == Refusal.HostBound())
    assert_true(fx.registry.hosts()[0].state == HostState.Lost)
    var welcome = fx.hello(on("a", "i-1"), cred("t"))
    assert_equal(welcome.epoch, UInt64(2))
    assert_true(fx.registry.hosts()[0].state == HostState.Live)


# (ported)
def test_host_without_instance_is_bound_to_the_pool_credential_only() raises:
    var fx = fixture(4)
    _ = fx.join("a", "t")
    fx.pass_grace()
    var welcome = fx.hello(on("a", "i-9"), cred("t"))
    assert_equal(welcome.epoch, UInt64(2))
    assert_true(fx.registry.hosts()[0].state == HostState.Live)
    fx.pass_grace()
    assert_equal(fx.join("a", "t"), UInt64(3))
    fx.pass_grace()
    var other_token = fx.refused_hello(on("a", "i-9"), cred("u"))
    assert_true(other_token == Refusal.HostBound())


# (ported)
def test_a_restored_host_refuses_a_hello_that_does_not_match_its_binding() raises:
    var fx = fixture(4)
    var binding = tainted(Binding(cred("t"), Optional[InstanceIdentity](instance("i-1"))))
    fx.registry.restore_tainted(host("a"), binding^)
    assert_true(fx.refused_hello(on("a", "i-1"), cred("u")) == Refusal.HostBound())
    assert_true(fx.refused_hello(on("a", "i-2"), cred("t")) == Refusal.HostBound())
    assert_true(fx.refused_hello(hello("a"), cred("t")) == Refusal.HostBound())
    assert_true(fx.registry.hosts()[0].state == HostState.Awaiting)
    assert_equal(fx.hello(on("a", "i-1"), cred("t")).epoch, UInt64(1))
    assert_true(fx.registry.hosts()[0].state == HostState.Live)


# (ported)
def test_a_restored_binding_with_a_credential_and_no_instance_holds_the_credential_only() raises:
    var fx = fixture(4)
    var credential_only = tainted(Binding(cred("t"), None))
    fx.registry.restore_tainted(host("a"), credential_only^)
    assert_true(fx.refused_hello(hello("a"), cred("u")) == Refusal.HostBound())
    _ = fx.hello(on("a", "i-5"), cred("t"))
    fx.pass_grace()
    assert_true(fx.refused_hello(on("a", "i-5"), cred("else")) == Refusal.HostBound())
    assert_equal(fx.hello(on("a", "i-6"), cred("t")).epoch, UInt64(2))


# (ported)
def test_squatting_ids_stop_blocking_real_hosts_after_the_retention() raises:
    var fx = short_retention(2)
    _ = fx.join("squat-1", "t")
    _ = fx.join("squat-2", "t")
    lost_for_retention(fx)
    assert_true(fx.refused_hello(hello("real"), cred("t")) == Refusal.PoolFull())
    assert_equal(len(fx.registry.hosts()), 2)
    fx.advance_ms(1)
    assert_equal(fx.join("real", "t"), UInt64(1))
    var listed = fx.registry.hosts()
    assert_equal(len(listed), 1)
    assert_true(listed[0].id == host("real"))


# (ported)
def test_a_lost_host_the_placer_holds_work_on_is_kept_until_it_holds_none() raises:
    var fx = fixture_of(config(4).with_lost_retention(RETENTION_MS))
    _ = fx.join("a", "t")
    _ = fx.join("b", "t")
    fx.placer.hold(host("a"))
    lost_for_retention(fx)
    fx.advance_ms(1)
    var listed = fx.registry.hosts()
    assert_equal(len(listed), 1)
    assert_true(listed[0].id == host("a"))
    assert_true(listed[0].state == HostState.Lost)
    fx.advance_ms(MIN_LOST_RETENTION_MS * 1000)
    assert_equal(len(fx.registry.hosts()), 1)
    assert_equal(fx.hello(hello("a"), cred("t")).epoch, UInt64(2))
    fx.pass_grace()
    fx.advance_ms(RETENTION_MS)
    fx.placer.release(host("a"))
    assert_equal(len(fx.registry.hosts()), 0)


# (ported)
def test_a_host_bound_to_a_rotated_token_registers_again_after_eviction() raises:
    var fx = short_retention(4)
    _ = fx.join("a", "old-token")
    fx.pass_grace()
    assert_true(fx.refused_hello(hello("a"), cred("new-token")) == Refusal.HostBound())
    fx.advance_ms(RETENTION_MS)
    assert_true(fx.refused_beat(heartbeat("a", 1), cred("old-token")) == Refusal.UnknownHost())
    assert_equal(fx.hello(hello("a"), cred("new-token")).epoch, UInt64(1))


# (ported)
def test_a_tainted_awaiting_host_is_not_forgotten() raises:
    var fx = short_retention(4)
    fx.registry.restore_tainted(host("a"), tainted(Binding(cred("t"), None)))
    fx.advance_ms(MAX_LOST_RETENTION_MS * 2)
    assert_true(fx.registry.hosts()[0].state == HostState.Awaiting)


# (ported)
def test_an_awaiting_host_with_a_lapsed_cordon_is_forgotten_from_its_restoring() raises:
    var fx = short_retention(1)
    var until = fx.clock.now_ns() // 1_000_000 + 1_000
    var binding = Binding(cred("t"), None).with_cordon(Optional[UInt64](until))
    fx.registry.restore_tainted(host("a"), binding^)
    assert_equal(len(fx.registry.bindings()), 1)
    lost_for_retention(fx)
    assert_true(fx.registry.hosts()[0].state == HostState.Awaiting)
    assert_false(Bool(fx.registry.hosts()[0].lease))
    assert_true(fx.refused_hello(hello("b"), cred("t")) == Refusal.PoolFull())
    fx.advance_ms(1)
    assert_equal(len(fx.registry.hosts()), 0)
    assert_equal(len(fx.registry.bindings()), 0)
    assert_equal(fx.join("b", "t"), UInt64(1))


def _retention_refused(bad: UInt64) raises -> Bool:
    try:
        _ = config(1).with_lost_retention(bad)
    except e:
        return e == ConfigError.LostRetention() and "retention" in String(e)
    return False


# (ported)
def test_lost_retention_is_validated() raises:
    _ = config(1).with_lost_retention(MIN_LOST_RETENTION_MS)
    _ = config(1).with_lost_retention(MAX_LOST_RETENTION_MS)
    assert_true(_retention_refused(0))
    assert_true(_retention_refused(MIN_LOST_RETENTION_MS - 1))
    assert_true(_retention_refused(MAX_LOST_RETENTION_MS + 1))
    assert_true(MIN_LOST_RETENTION_MS <= DEFAULT_LOST_RETENTION_MS)
    assert_true(DEFAULT_LOST_RETENTION_MS <= MAX_LOST_RETENTION_MS)
    var fx = fixture(1)
    _ = fx.join("a", "t")
    fx.advance_ms(DEFAULT_GRACE_MS + DEFAULT_LOST_RETENTION_MS)
    assert_equal(len(fx.registry.hosts()), 1)
    fx.advance_ms(1)
    assert_equal(len(fx.registry.hosts()), 0)


# (ported)
def test_heartbeat_from_a_peer_with_the_same_token_but_no_session_is_refused_and_changes_nothing() raises:
    var fx = fixture(4)
    var welcome = fx.hello(on("a", "i-1"), cred("pool"))
    fx.pass_grace()
    var before = fx.registry.hosts()
    assert_true(before[0].state == HostState.Lost)
    var peer = heartbeat("a", welcome.epoch)
    peer.phase = Phase.Draining
    var guesses = List[String]()
    guesses.append("")
    guesses.append("guess")
    guesses.append(String("0") * welcome.session.byte_length())
    for guess in guesses:
        peer.session = guess.copy()
        var refused = fx.refused_beat(peer, cred("pool"))
        assert_true(refused == Refusal.SessionMismatch())
        assert_equal(String(refused.code()), String(wire_refusal.SESSION_MISMATCH))
        assert_true(fx.registry.hosts() == before)
    var real = fx.heartbeat("a", welcome.epoch)
    real.phase = Phase.Draining
    _ = fx.registry.heartbeat(real, cred("pool"))
    var view = fx.registry.hosts()[0].copy()
    assert_true(view.state == HostState.Live)
    assert_true(view.phase == Phase.Draining)
    assert_equal(view.epoch, welcome.epoch)
    assert_true(fx.refused_beat(real, cred("outside")) == Refusal.HostBound())


# (ported)
def test_a_new_hello_invalidates_the_old_session() raises:
    var fx = fixture(4)
    var first = fx.hello(hello("a"), cred("t"))
    fx.pass_grace()
    var second = fx.hello(hello("a"), cred("t"))
    assert_equal(second.epoch, first.epoch + 1)
    assert_true(second.session != first.session)
    var old = heartbeat("a", second.epoch)
    old.session = first.session.copy()
    assert_true(fx.refused_beat(old, cred("t")) == Refusal.SessionMismatch())
    old.epoch = first.epoch
    assert_true(fx.refused_beat(old, cred("t")) == Refusal.StaleEpoch())
    fx.beat("a", second.epoch)
    assert_true(fx.registry.hosts()[0].state == HostState.Live)


# (ported)
def test_the_os_source_issues_distinct_wire_valid_secrets() raises:
    var registry = os_registry(config(4), ManualClock(0), NullPlacer())
    var a = registry.hello(hello("a"), cred("t"))
    var b = registry.hello(hello("b"), cred("t"))
    assert_true(a.session != b.session)
    a.validate()
    b.validate()
    assert_equal(a.session.byte_length(), 64)
    assert_equal(b.session.byte_length(), 64)


struct NoRandomness(SessionSource):
    """A source that can make no secret."""

    def __init__(out self):
        pass

    def fresh(self) -> Optional[List[UInt8]]:
        return None


# (ported)
def test_a_hello_is_refused_when_no_secret_can_be_made() raises:
    var registry = Registry[NullPlacer, NoRandomness, ManualClock](
        config(4), ManualClock(0), NoRandomness(), NullPlacer()
    )
    var _refused_try = Optional[Refusal]()
    try:
        _ = registry.hello(hello("a"), cred("t"))
    except e:
        _refused_try = Optional[Refusal](e^)
    if not _refused_try:
        raise Error("the hello was admitted")
    var refused = _refused_try.value().copy()
    assert_true(refused == Refusal.SessionUnavailable())
    assert_equal(String(refused.code()), String(wire_refusal.SESSION_UNAVAILABLE))
    assert_equal(len(registry.hosts()), 0)


# (ported)
def test_the_sequential_source_counts_from_one() raises:
    var source = SequentialSessions()
    var first = source.fresh().value().copy()
    var second = source.fresh().value().copy()
    assert_equal(Int(first[SECRET_BYTES - 1]), 1)
    assert_equal(Int(second[SECRET_BYTES - 1]), 2)
    for i in range(24):
        assert_equal(Int(first[i]), 0)


# (ported)
def test_bindings_list_what_each_host_is_bound_to() raises:
    var fx = fixture(4)
    assert_equal(len(fx.registry.bindings()), 0)
    _ = fx.hello(on("a", "i-1"), cred("t"))
    _ = fx.hello(hello("b"), cred("u"))
    var listed = fx.registry.bindings()
    var a = listed.get(host("a")).value().copy()
    assert_true(a.credential() == cred("t"))
    assert_true(a.instance().value() == instance("i-1"))
    var b = listed.get(host("b")).value().copy()
    assert_true(b.credential() == cred("u"))
    assert_false(Bool(b.instance()))

    var restarted = fixture(4)
    var kept = Binding(cred("t"), Optional[InstanceIdentity](instance("i-9")))
    var restored = tainted(kept.copy())
    restarted.registry.restore_tainted(host("c"), restored.copy())
    var awaiting = restarted.registry.bindings()
    assert_equal(len(awaiting), 1)
    assert_true(awaiting.get(host("c")).value() == restored)
    assert_true(awaiting.get(host("c")).value().credential() == kept.credential())


def main() raises:
    test_instance_bound_host_refuses_another_instance_with_the_same_token()
    test_host_without_instance_is_bound_to_the_pool_credential_only()
    test_a_restored_host_refuses_a_hello_that_does_not_match_its_binding()
    test_a_restored_binding_with_a_credential_and_no_instance_holds_the_credential_only()
    test_squatting_ids_stop_blocking_real_hosts_after_the_retention()
    test_a_lost_host_the_placer_holds_work_on_is_kept_until_it_holds_none()
    test_a_host_bound_to_a_rotated_token_registers_again_after_eviction()
    test_a_tainted_awaiting_host_is_not_forgotten()
    test_an_awaiting_host_with_a_lapsed_cordon_is_forgotten_from_its_restoring()
    test_lost_retention_is_validated()
    test_heartbeat_from_a_peer_with_the_same_token_but_no_session_is_refused_and_changes_nothing()
    test_a_new_hello_invalidates_the_old_session()
    test_the_os_source_issues_distinct_wire_valid_secrets()
    test_a_hello_is_refused_when_no_secret_can_be_made()
    test_the_sequential_source_counts_from_one()
    test_bindings_list_what_each_host_is_bound_to()
    print("test_binding: PASS")
