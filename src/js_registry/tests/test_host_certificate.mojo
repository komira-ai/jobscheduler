# Ported from crates/js-registry/tests/host_certificate.rs: every test.

from std.testing import assert_equal, assert_false, assert_true

from js_registry import Credential, Refusal
from js_registry.testing import Fixture, cred, fixture, hello, host, same_taint, taint_of
from js_types import HostState
from js_types.cordon import Asker
from js_wire import InstanceIdentity, Taint, Welcome


def certified(name: String) -> Credential:
    return Credential.of_host_certificate(host(name))


def hello_certified(fx: Fixture, name: String) raises Refusal -> Welcome:
    return fx.registry.hello_as_certified_host(hello(name), certified(name))


# (ported)
def test_a_host_certificate_credential_belongs_to_its_host_alone() raises:
    assert_true(certified("a") == certified("a"))
    assert_true(certified("a") != certified("b"))
    assert_true(certified("a") != cred("a"))
    var text = certified("a").to_hex()
    assert_true(Credential.from_hex(text).value() == certified("a"))


# (ported)
def test_a_certificate_hello_binds_a_new_host_to_the_certificate_credential() raises:
    var fx = fixture(2)
    assert_equal(hello_certified(fx, "a").epoch, UInt64(1))
    assert_true(fx.registry.bindings().get(host("a")).value().credential() == certified("a"))
    fx.pass_grace()
    assert_equal(hello_certified(fx, "a").epoch, UInt64(2))


# (ported)
def test_a_certificate_hello_rebinds_a_lost_token_host_keeping_its_taint_and_cordon() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    var taint = taint_of("residue")
    assert_true(fx.registry.taint_host(host("a"), taint.copy()))
    _ = fx.registry.cordon(host("a"), UInt64(3600) * 1_000_000_000, Asker.Unnamed())
    fx.pass_grace()

    assert_equal(hello_certified(fx, "a").epoch, UInt64(2))

    var bound = fx.registry.bindings().get(host("a")).value().copy()
    assert_true(bound.credential() == certified("a"))
    assert_true(same_taint(bound.taint(), Optional[Taint](taint^)))
    assert_true(Bool(bound.cordon_until_ms()))
    fx.pass_grace()
    assert_true(fx.refused_hello(hello("a"), cred("t")) == Refusal.HostBound())


# (ported)
def test_a_certificate_hello_does_not_take_a_live_token_host() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    var _refused_try = Optional[Refusal]()
    try:
        _ = hello_certified(fx, "a")
    except e:
        _refused_try = Optional[Refusal](e^)
    if not _refused_try:
        raise Error("the certificate hello was admitted")
    var refused = _refused_try.value().copy()
    assert_true(refused == Refusal.HostLive())
    assert_true(fx.registry.bindings().get(host("a")).value().credential() == cred("t"))
    assert_true(fx.registry.hosts()[0].state == HostState.Live)


# (ported)
def test_a_non_certificate_credential_does_not_take_a_certificate_host() raises:
    var fx = fixture(2)
    _ = hello_certified(fx, "a")
    assert_true(fx.refused_hello(hello("a"), cred("t")) == Refusal.HostBound())
    fx.pass_grace()
    assert_true(fx.refused_hello(hello("a"), cred("t")) == Refusal.HostBound())


# (ported)
def test_a_rebinding_takes_the_instance_of_the_certificate_hello() raises:
    var fx = fixture(2)
    var launched = hello("a")
    launched.instance = Optional[InstanceIdentity](InstanceIdentity("aws", "i-1"))
    _ = fx.registry.hello(launched, cred("t"))
    fx.pass_grace()
    _ = hello_certified(fx, "a")
    assert_false(Bool(fx.registry.bindings().get(host("a")).value().instance()))

    var named = hello("b")
    named.instance = Optional[InstanceIdentity](InstanceIdentity("aws", "i-2"))
    _ = fx.registry.hello_as_certified_host(named, certified("b"))
    fx.pass_grace()
    var _elsewhere_try = Optional[Refusal]()
    try:
        _ = hello_certified(fx, "b")
    except e:
        _elsewhere_try = Optional[Refusal](e^)
    if not _elsewhere_try:
        raise Error("the certificate hello was admitted")
    var elsewhere = _elsewhere_try.value().copy()
    assert_true(elsewhere == Refusal.HostBound())


def main() raises:
    test_a_host_certificate_credential_belongs_to_its_host_alone()
    test_a_certificate_hello_binds_a_new_host_to_the_certificate_credential()
    test_a_certificate_hello_rebinds_a_lost_token_host_keeping_its_taint_and_cordon()
    test_a_certificate_hello_does_not_take_a_live_token_host()
    test_a_non_certificate_credential_does_not_take_a_certificate_host()
    test_a_rebinding_takes_the_instance_of_the_certificate_hello()
    print("test_host_certificate: PASS")
