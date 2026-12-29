# Ported from crates/js-registry/tests/judge_hello.rs: every test.

from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_caps import SCRATCH_DEFAULT_GIB, SCRATCH_QUOTA
from js_registry import Credential, NullPlacer, Refusal, Registry, SessionSource
from js_registry.testing import (
    Fixture,
    config,
    cred,
    fixture,
    fixture_of,
    heartbeat,
    hello,
    host,
)
from js_types import ExecMode, HostId
from js_types.cordon import Asker
from js_wire import Hello, ProtocolRange
from js_wire import refusal as wire_refusal


def hex64(n: Int) -> String:
    var digits = String(n)
    return String("0") * (64 - digits.byte_length()) + digits


def check(name: String, fx: Fixture, claim: Hello, credential: Credential, certified: Bool, code: StringSlice) raises:
    var _refusal_try = Optional[Refusal]()
    try:
        _ = fx.registry.judge_hello(claim, credential, certified)
    except e:
        _refusal_try = Optional[Refusal](e^)
    if not _refusal_try:
        raise Error(name + ": the judgement admitted the hello")
    var refusal = _refusal_try.value().copy()
    assert_equal(String(refusal.code()), String(code))
    var _again_try = Optional[Refusal]()
    try:
        if certified:
            _ = fx.registry.hello_as_certified_host(claim, credential)
        else:
            _ = fx.registry.hello(claim, credential)
    except e:
        _again_try = Optional[Refusal](e^)
    if not _again_try:
        raise Error(name + ": the hello was admitted")
    var again = _again_try.value().copy()
    assert_true(again == refusal)


# (ported)
def test_judge_hello_refuses_exactly_what_hello_refuses() raises:
    var bad_id = hello("a")
    bad_id.host_id = "not a host"
    check("bad host id", fixture(2), bad_id, cred("t"), False, wire_refusal.INVALID_HELLO)

    var protocol = hello("a")
    protocol.protocol = ProtocolRange(90, 99)
    check("protocol", fixture(2), protocol, cred("t"), False, wire_refusal.UNSUPPORTED_PROTOCOL)

    var invalid = hello("a")
    invalid.agent_process = Optional[String]("not an id")
    check("invalid", fixture(2), invalid, cred("t"), False, wire_refusal.INVALID_HELLO)

    var elsewhere = hello("a")
    elsewhere.pool = "elsewhere"
    check("pool", fixture(2), elsewhere, cred("t"), False, wire_refusal.UNKNOWN_POOL)

    var listed = fixture(2)
    var reserved = List[HostId]()
    reserved.append(host("a"))
    listed.registry.reserve(reserved)
    check("listed", listed, hello("a"), cred("t"), False, wire_refusal.HOST_LISTED)

    var bound = fixture(2)
    _ = bound.join("a", "other")
    bound.pass_grace()
    check("bound", bound, hello("a"), cred("t"), False, wire_refusal.HOST_BOUND)

    var live = fixture(2)
    _ = live.join("a", "t")
    check("live", live, hello("a"), cred("t"), False, wire_refusal.HOST_LIVE)

    var contract = fixture_of(config(2).with_exec(ExecMode.Container))
    check("contract", contract, hello("a"), cred("t"), False, wire_refusal.HOST_CONTRACT)

    var linux = hello("a")
    linux.capabilities.insert("os", "linux")
    check("capability", fixture(2), linux, cred("t"), False, wire_refusal.SHAPE_NOT_ACCEPTED)

    var quota = hello("a")
    quota.capabilities.insert(String(SCRATCH_QUOTA), "project")
    quota.capabilities.insert(String(SCRATCH_DEFAULT_GIB), "1")
    check("quota without disk", fixture(2), quota, cred("t"), False, wire_refusal.SHAPE_NOT_ACCEPTED)

    var full = fixture(1)
    _ = full.join("b", "t")
    check("full", full, hello("a"), cred("t"), False, wire_refusal.POOL_FULL)

    var certified = fixture(2)
    _ = certified.join("a", "t")
    check("certified live", certified, hello("a"), cred("t"), True, wire_refusal.HOST_LIVE)


# (ported)
def test_judge_hello_draws_the_secret_and_records_nothing() raises:
    var fx = fixture(2)
    var admission = fx.registry.judge_hello(hello("a"), cred("t"), False)
    assert_equal(len(fx.registry.hosts()), 0)
    var other = fx.hello(hello("b"), cred("t"))
    assert_equal(other.session, hex64(2))
    var welcome = fx.registry.take_hello(admission^)
    assert_equal(welcome.epoch, UInt64(1))
    assert_equal(welcome.session, hex64(1))

    fx.pass_grace()
    var certificate = Credential.of_host_certificate(host("a"))
    var _refused_try = Optional[Refusal]()
    try:
        _ = fx.registry.judge_hello(hello("a"), certificate, False)
    except e:
        _refused_try = Optional[Refusal](e^)
    if not _refused_try:
        raise Error("the judgement admitted the hello")
    var refused = _refused_try.value().copy()
    assert_true(refused == Refusal.HostBound())
    _ = fx.registry.judge_hello(hello("a"), certificate, True)
    var bindings = fx.registry.bindings()
    assert_true(bindings.get(host("a")).value().credential() == cred("t"))


# (ported)
def test_a_refused_judgement_draws_no_secret() raises:
    var fx = fixture(2)
    var elsewhere = hello("a")
    elsewhere.pool = "elsewhere"
    var _refused_try = Optional[Refusal]()
    try:
        _ = fx.registry.judge_hello(elsewhere, cred("t"), False)
    except e:
        _refused_try = Optional[Refusal](e^)
    if not _refused_try:
        raise Error("the judgement admitted the hello")
    var refused = _refused_try.value().copy()
    assert_true(refused == Refusal.UnknownPool())
    var welcome = fx.hello(hello("a"), cred("t"))
    assert_equal(welcome.session, hex64(1))


# (ported)
def test_a_judged_admission_is_taken_after_the_pool_filled() raises:
    var fx = fixture(1)
    var admission = fx.registry.judge_hello(hello("a"), cred("t"), False)
    _ = fx.join("b", "t")
    var _refused_try = Optional[Refusal]()
    try:
        _ = fx.registry.judge_hello(hello("c"), cred("t"), False)
    except e:
        _refused_try = Optional[Refusal](e^)
    if not _refused_try:
        raise Error("the judgement admitted the hello")
    var refused = _refused_try.value().copy()
    assert_true(refused == Refusal.PoolFull())
    var welcome = fx.registry.take_hello(admission^)
    assert_equal(welcome.epoch, UInt64(1))
    assert_equal(welcome.pool, "builders")
    assert_equal(len(fx.registry.hosts()), 2)


# (ported)
def test_a_judged_admission_is_taken_after_the_host_went_live() raises:
    var fx = fixture(2)
    var admission = fx.registry.judge_hello(hello("a"), cred("t"), False)
    _ = fx.join("a", "t")
    var welcome = fx.registry.take_hello(admission^)
    assert_equal(welcome.epoch, UInt64(2))
    var stale = fx.refused_beat(fx.heartbeat("a", 1), cred("t"))
    assert_true(stale == Refusal.StaleEpoch())
    var own = heartbeat("a", 2)
    own.session = welcome.session.copy()
    _ = fx.registry.heartbeat(own, cred("t"))


# (ported)
def test_a_judged_admission_keeps_what_was_set_on_the_host_in_between() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    fx.pass_grace()
    var admission = fx.registry.judge_hello(hello("a"), cred("t"), False)
    var placed = fx.registry.cordon(host("a"), UInt64(600) * 1_000_000_000, Asker.Unnamed())
    assert_true(placed.placed)
    var welcome = fx.registry.take_hello(admission^)
    assert_equal(welcome.epoch, UInt64(2))
    assert_true(Bool(fx.registry.own_host(host("a")).value().cordon_until))


struct NoRandomness(SessionSource):
    """A source that can make no secret."""

    def __init__(out self):
        pass

    def fresh(self) -> Optional[List[UInt8]]:
        return None


# (ported)
def test_session_unavailable_is_a_refusal_of_the_judgement() raises:
    var registry = Registry[NullPlacer, NoRandomness, ManualClock](
        config(4), ManualClock(0), NoRandomness(), NullPlacer()
    )
    var _refused_try = Optional[Refusal]()
    try:
        _ = registry.judge_hello(hello("a"), cred("t"), False)
    except e:
        _refused_try = Optional[Refusal](e^)
    if not _refused_try:
        raise Error("the judgement admitted the hello")
    var refused = _refused_try.value().copy()
    assert_true(refused == Refusal.SessionUnavailable())
    var elsewhere = hello("a")
    elsewhere.pool = "elsewhere"
    var _unknown_try = Optional[Refusal]()
    try:
        _ = registry.judge_hello(elsewhere, cred("t"), False)
    except e:
        _unknown_try = Optional[Refusal](e^)
    if not _unknown_try:
        raise Error("the judgement admitted the hello")
    var unknown = _unknown_try.value().copy()
    assert_true(unknown == Refusal.UnknownPool())
    assert_equal(len(registry.hosts()), 0)


def main() raises:
    test_judge_hello_refuses_exactly_what_hello_refuses()
    test_judge_hello_draws_the_secret_and_records_nothing()
    test_a_refused_judgement_draws_no_secret()
    test_a_judged_admission_is_taken_after_the_pool_filled()
    test_a_judged_admission_is_taken_after_the_host_went_live()
    test_a_judged_admission_keeps_what_was_set_on_the_host_in_between()
    test_session_unavailable_is_a_refusal_of_the_judgement()
    print("test_judge_hello: PASS")
