# Ported from crates/js-registry/tests/admission.rs. The test
# `timing_is_validated_and_sent_in_the_welcome` builds its registry with
# `Registry` over a `ManualClock` at time zero, as Rust builds it over a default
# clock.

from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_registry import Binding, Credential, NullPlacer, Refusal, Registry, SequentialSessions, ShapeFault
from js_registry.testing import (
    TestPlacer,
    class_,
    config,
    cred,
    fixture,
    heartbeat,
    hello,
    host,
    map,
    pool_shape,
)
from js_types import HostId, HostState, TextMap
from js_wire import DEFAULT_GRACE_MS, HeldRun, HeldState, Hello, Phase, ProtocolRange, Taint
from js_wire import refusal as wire_refusal


def _caps_of(pairs: List[Tuple[String, String]]) -> TextMap:
    return map(pairs)


# (ported)
def test_wrong_shape_refused() raises:
    var fx = fixture(4)
    var no_os = hello("no-os")
    no_os.capabilities = TextMap()
    var linux = hello("linux")
    var pairs = List[Tuple[String, String]]()
    pairs.append(("os", "linux"))
    linux.capabilities = map(pairs)
    var bad = List[Hello]()
    bad.append(no_os^)
    bad.append(linux^)
    for one in bad:
        var refused = fx.refused_hello(one, cred("t"))
        assert_true(refused == Refusal.ShapeNotAccepted(ShapeFault.BelowFloor))
        assert_equal(String(refused.code()), String(wire_refusal.SHAPE_NOT_ACCEPTED))
        assert_equal(String(refused.reason().value()), String(wire_refusal.SHAPE_BELOW_FLOOR))
    assert_equal(len(fx.registry.hosts()), 0)
    var small = hello("small")
    small.shape.cpu_millis = 3999
    _ = fx.hello(small, cred("t"))
    var listed = fx.registry.hosts()
    assert_equal(len(listed), 1)
    assert_equal(listed[0].id.as_str(), "small")
    assert_equal(listed[0].shape.resources().cpu_millis(), UInt64(3999))


# (ported)
def test_booked_shape_is_the_claim_not_the_pool_shape() raises:
    var fx = fixture(4)
    _ = fx.join("big", "t")
    var listed = fx.registry.hosts()
    var booked = listed[0].shape.resources()
    assert_equal(booked.cpu_millis(), UInt64(8000))
    assert_equal(booked.memory_bytes(), UInt64(16) << 30)
    assert_true(listed[0].shape.capabilities() == pool_shape().capabilities())
    var claim = listed[0].claim.value().copy()
    assert_equal(claim.resources().cpu_millis(), UInt64(8000))
    assert_equal(claim.resources().memory_bytes(), UInt64(16) << 30)


# (ported)
def test_pool_full_refused_but_rehello_of_known_host_ok() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    _ = fx.join("b", "t")
    var full = fx.refused_hello(hello("c"), cred("t"))
    assert_true(full == Refusal.PoolFull())
    assert_equal(String(full.code()), String(wire_refusal.POOL_FULL))
    assert_equal(len(fx.registry.hosts()), 2)
    fx.pass_grace()
    assert_equal(fx.join("a", "t"), UInt64(2))


def _tainted(reason: String) -> Binding:
    var taint = Taint(reason.copy(), Optional[String](), Optional[String]())
    return Binding(Credential.of_token("t"), None).with_taint(Optional[Taint](taint^))


# (ported)
def test_restoring_a_host_ignores_the_limit_but_counts_toward_it() raises:
    var fx = fixture(1)
    fx.registry.restore_tainted(host("a"), _tainted("one"))
    fx.registry.restore_tainted(host("b"), _tainted("two"))
    assert_equal(len(fx.registry.hosts()), 2)
    var full = fx.refused_hello(hello("c"), cred("t"))
    assert_true(full == Refusal.PoolFull())


# (ported)
def test_second_hello_while_live_refused() raises:
    var fx = fixture(4)
    var epoch = fx.join("a", "t")
    var refused = fx.refused_hello(hello("a"), cred("t"))
    assert_true(refused == Refusal.HostLive())
    assert_equal(String(refused.code()), String(wire_refusal.HOST_LIVE))
    fx.beat("a", epoch)
    assert_equal(fx.registry.hosts()[0].epoch, epoch)


# (ported)
def test_hello_after_grace_replaces_and_bumps_epoch() raises:
    var fx = fixture(4)
    var first = fx.join("a", "t")
    fx.advance_ms(DEFAULT_GRACE_MS)
    assert_true(fx.registry.hosts()[0].state == HostState.Live)
    assert_true(fx.refused_hello(hello("a"), cred("t")) == Refusal.HostLive())
    fx.advance_ms(1)
    assert_true(fx.registry.hosts()[0].state == HostState.Lost)
    var second = fx.join("a", "t")
    assert_equal(second, first + 1)
    assert_true(fx.registry.hosts()[0].state == HostState.Live)
    var stale = fx.refused_beat(heartbeat("a", first), cred("t"))
    assert_true(stale == Refusal.StaleEpoch())
    assert_equal(String(stale.code()), String(wire_refusal.STALE_EPOCH))
    fx.beat("a", second)


# (ported)
def test_host_bound_to_first_credential() raises:
    var fx = fixture(4)
    _ = fx.join("a", "token-one")
    var live = fx.refused_hello(hello("a"), cred("token-two"))
    assert_true(live == Refusal.HostBound())
    assert_equal(String(live.code()), String(wire_refusal.HOST_BOUND))
    fx.pass_grace()
    var lost = fx.refused_hello(hello("a"), cred("token-two"))
    assert_true(lost == Refusal.HostBound())
    assert_equal(fx.join("a", "token-one"), UInt64(2))


# (ported)
def test_reserved_label_refused() raises:
    var fx = fixture(4)
    var claimed = hello("a")
    claimed.labels.insert("jobscheduler.dev/taint", "none")
    var refused = fx.refused_hello(claimed, cred("t"))
    assert_equal(String(refused.code()), String(wire_refusal.RESERVED_LABEL))
    assert_equal(len(fx.registry.hosts()), 0)


# (ported)
def test_other_hellos_refused_with_their_codes() raises:
    var fx = fixture(4)
    var elsewhere = hello("a")
    elsewhere.pool = "other"
    var upper = hello("a")
    upper.host_id = "Mac-01"
    var future = hello("a")
    future.protocol = ProtocolRange(9, 9)
    var empty = hello("a")
    empty.agent_version = String()
    var bad = List[Hello]()
    var codes = List[String]()
    bad.append(elsewhere^)
    codes.append(String(wire_refusal.UNKNOWN_POOL))
    bad.append(upper^)
    codes.append(String(wire_refusal.INVALID_HELLO))
    bad.append(future^)
    codes.append(String(wire_refusal.UNSUPPORTED_PROTOCOL))
    bad.append(empty^)
    codes.append(String(wire_refusal.INVALID_HELLO))
    for i in range(len(bad)):
        var refused = fx.refused_hello(bad[i], cred("t"))
        assert_equal(String(refused.code()), codes[i])
        assert_false("Mac-01" in String(refused))
    assert_equal(len(fx.registry.hosts()), 0)


# (ported)
def test_heartbeat_refusals_and_revival() raises:
    var fx = fixture(4)
    var unknown = fx.refused_beat(heartbeat("a", 1), cred("t"))
    assert_true(unknown == Refusal.UnknownHost())
    assert_equal(String(unknown.code()), String(wire_refusal.UNKNOWN_HOST))
    var upper = fx.refused_beat(heartbeat("A", 1), cred("t"))
    assert_equal(String(upper.code()), String(wire_refusal.INVALID_HEARTBEAT))
    assert_equal(String(upper), "the host id is not a valid host id")
    var epoch = fx.join("a", "t")
    var broken = heartbeat("a", epoch)
    broken.held.append(HeldRun(String(), HeldState.Running))
    var invalid = fx.refused_beat(broken, cred("t"))
    assert_equal(String(invalid.code()), String(wire_refusal.INVALID_HEARTBEAT))
    fx.pass_grace()
    assert_true(fx.registry.hosts()[0].state == HostState.Lost)
    fx.beat("a", epoch)
    assert_true(fx.registry.hosts()[0].state == HostState.Live)


# (ported)
def test_heartbeat_from_another_credential_refused_and_changes_nothing() raises:
    var fx = fixture(4)
    var epoch = fx.join("a", "t")
    var three_quarters = DEFAULT_GRACE_MS // 4 * 3
    fx.advance_ms(three_quarters)
    var intruder = heartbeat("a", epoch)
    intruder.phase = Phase.Draining
    var other = cred("token-two")
    var refused = fx.refused_beat(intruder, other)
    assert_true(refused == Refusal.HostBound())
    assert_equal(String(refused.code()), String(wire_refusal.HOST_BOUND))
    var guessed = heartbeat("a", epoch + 7)
    var wrong_epoch = fx.refused_beat(guessed, other)
    assert_true(wrong_epoch == Refusal.HostBound())
    fx.advance_ms(three_quarters)
    var view = fx.registry.hosts()[0].copy()
    assert_true(view.state == HostState.Lost)
    assert_true(view.phase == Phase.Serving)
    assert_equal(view.epoch, epoch)
    fx.beat("a", epoch)
    assert_true(fx.registry.hosts()[0].state == HostState.Live)


# (ported)
def test_hosts_lists_what_the_operator_needs() raises:
    var fx = fixture(4)
    var epoch = fx.join("a", "t")
    _ = fx.join("b", "t")
    var listed = fx.registry.hosts()
    assert_equal(len(listed), 2)
    assert_true(listed[0].id == host("a"))
    assert_true(listed[0].state == HostState.Live)
    assert_true(listed[0].phase == Phase.Serving)
    var rack = List[Tuple[String, String]]()
    rack.append(("rack", "r1"))
    assert_true(listed[0].labels == map(rack))
    assert_equal(listed[0].agent_version.value(), "0.1.0")
    assert_equal(listed[0].epoch, epoch)
    assert_false(Bool(listed[0].lease))
    assert_equal(len(listed[0].leases), 0)
    assert_false(Bool(listed[1].lease))


# (ported)
def test_timing_is_validated_and_sent_in_the_welcome() raises:
    var rejected = False
    try:
        _ = config(1).with_timing(1_000, 2_000)
    except:
        rejected = True
    assert_true(rejected)
    rejected = False
    try:
        _ = config(1).with_timing(0, 10_000)
    except:
        rejected = True
    assert_true(rejected)
    var timed = config(4).with_timing(1_000, 5_000)
    var registry = Registry[NullPlacer, SequentialSessions, ManualClock](
        timed^, ManualClock(0), SequentialSessions(), NullPlacer()
    )
    var welcome = registry.hello(hello("a"), cred("t"))
    assert_equal(welcome.heartbeat_interval_ms, UInt64(1_000))
    assert_equal(welcome.grace_ms, UInt64(5_000))
    assert_equal(welcome.pool, "builders")
    assert_equal(welcome.protocol, UInt32(1))
    assert_equal(welcome.epoch, UInt64(1))
    assert_equal(registry.heartbeat_interval(), UInt64(1_000_000_000))


# (ported)
def test_credential_debug_hides_the_digest() raises:
    assert_equal(String(cred("secret")), "Credential(..)")


# (ported)
def test_every_refusal_has_a_fixed_text_without_peer_data() raises:
    var fx = fixture(1)
    var id = String("peer-chosen-id")
    var epoch = fx.join(id, "t")
    var refusals = List[Refusal]()
    refusals.append(fx.refused_hello(hello(id), cred("t")))
    refusals.append(fx.refused_hello(hello(id), cred("u")))
    refusals.append(fx.refused_hello(hello("newcomer"), cred("t")))
    refusals.append(fx.refused_beat(heartbeat("nobody", 1), cred("t")))
    refusals.append(fx.refused_beat(heartbeat(id, epoch + 1), cred("t")))
    var elsewhere = hello(id)
    elsewhere.pool = "other"
    refusals.append(fx.refused_hello(elsewhere, cred("t")))
    var linux = hello(id)
    var pairs = List[Tuple[String, String]]()
    pairs.append(("os", "linux"))
    linux.capabilities = map(pairs)
    fx.pass_grace()
    refusals.append(fx.refused_hello(linux, cred("t")))
    assert_equal(len(refusals), 7)
    var texts = List[String]()
    for r in refusals:
        var text = String(r)
        assert_true(text.byte_length() > 0)
        assert_false(id in text)
        assert_false("newcomer" in text)
        texts.append(text^)
    for i in range(len(texts)):
        for j in range(i + 1, len(texts)):
            assert_true(texts[i] != texts[j])


# (ported)
def test_a_reserved_id_is_refused_at_hello() raises:
    var fx = fixture(1)
    var one = List[HostId]()
    one.append(host("gpu-01"))
    fx.registry.reserve(one)
    var two = List[HostId]()
    two.append(host("gpu-02"))
    fx.registry.reserve(two)
    var names = List[String]()
    names.append("gpu-01")
    names.append("gpu-02")
    for reserved in names:
        var refused = fx.refused_hello(hello(reserved), cred("t"))
        assert_true(refused == Refusal.HostListed())
        assert_equal(String(refused.code()), String(wire_refusal.HOST_LISTED))
        assert_false(reserved in String(refused))
    assert_equal(len(fx.registry.hosts()), 0)
    assert_equal(len(fx.registry.bindings()), 0)
    _ = fx.hello(hello("free"), cred("t"))


def main() raises:
    test_wrong_shape_refused()
    test_booked_shape_is_the_claim_not_the_pool_shape()
    test_pool_full_refused_but_rehello_of_known_host_ok()
    test_restoring_a_host_ignores_the_limit_but_counts_toward_it()
    test_second_hello_while_live_refused()
    test_hello_after_grace_replaces_and_bumps_epoch()
    test_host_bound_to_first_credential()
    test_reserved_label_refused()
    test_other_hellos_refused_with_their_codes()
    test_heartbeat_refusals_and_revival()
    test_heartbeat_from_another_credential_refused_and_changes_nothing()
    test_hosts_lists_what_the_operator_needs()
    test_timing_is_validated_and_sent_in_the_welcome()
    test_credential_debug_hides_the_digest()
    test_every_refusal_has_a_fixed_text_without_peer_data()
    test_a_reserved_id_is_refused_at_hello()
    print("test_admission: PASS")
