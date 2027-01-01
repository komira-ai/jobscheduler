# =============================================================================
# test_verify.mojo: matching a machine's first hello to the instance this
# provider launched: by its name, by its instance id and by its signed identity.
#
# The port of the seven tests of crates/js-provider-ec2/tests/offline/verify.rs.
# The provider of the rig checks identities with the `FakeIdentityVerifier` of key
# "test-key" (`Rig.verifier`), the verifier of the Rust `rig_checking`; `sign`
# makes the identity of a document that verifier accepts.
#
# The rig is js_provider_ec2.rig, whose API test_acquire.mojo lists.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Held, Hello, HostRef, SignedIdentity

from js_provider_ec2.identity import FakeIdentityVerifier
from js_provider_ec2.launch import InstanceState
from js_provider_ec2.rig import (
    REGION,
    SCHEDULER,
    X86_IMAGE,
    Rig,
    ask,
    host,
    id,
    live,
    name_of,
    ours,
    rig,
    rig_over,
    stranger,
)


def _launch(r: Rig, acquire: String) raises -> Held:
    var answer = r.provider.acquire(ask(acquire))
    if not answer.is_accepted():
        raise Error("not accepted: " + String(answer))
    return answer.held.value().copy()


def _document(instance: String, region: String, image: String) -> String:
    """The identity document of the instance `instance` in `region` from
    `image`."""
    return '{"instanceId":"' + instance + '","region":"' + region + '","imageId":"' + image + '"}'


def _hello(name: String, instance: Optional[HostRef], var identity: Optional[SignedIdentity]) -> Hello:
    var text = Optional[String]()
    if instance:
        text = Optional[String](instance.value().as_str())
    return Hello(name=name, instance_id=text^, identity=identity^)


def _signed(r: Rig, document: String) -> Optional[SignedIdentity]:
    return Optional[SignedIdentity](r.verifier.sign(document))


def _matches(r: Rig, hello: Hello, want: HostRef) -> Bool:
    var found = r.provider.verify_instance(hello.copy())
    return Bool(found) and found.value() == want


def test_a_hello_with_a_valid_identity_matches_its_acquire() raises:
    """A hello whose identity verifies, and names the instance, the configured
    region and the image the instance was launched from, is matched to that
    instance, with the instance id in the hello and without it."""
    var r = rig(live(2))
    var held = _launch(r, "a1")
    var document = _document(held.id.as_str(), REGION, X86_IMAGE)
    var name = name_of(SCHEDULER, "a1")
    assert_true(_matches(r, _hello(name, Optional[HostRef](held.id.copy()), _signed(r, document)), held.id))
    assert_true(_matches(r, _hello(name, Optional[HostRef](), _signed(r, document)), held.id))


def test_a_hello_with_another_instances_identity_is_rejected() raises:
    """A hello whose identity does not describe the machine it names is
    rejected: the identity of another instance, one in another region, and one of
    another image, each signed with the right key. It catches a match that
    trusts the name without the document."""
    var r = rig(live(2))
    var one = _launch(r, "a1")
    var two = _launch(r, "a2")
    var name = name_of(SCHEDULER, "a1")
    var wrong = List[String]()
    wrong.append(_document(two.id.as_str(), REGION, X86_IMAGE))
    wrong.append(_document(one.id.as_str(), "region-b", X86_IMAGE))
    wrong.append(_document(one.id.as_str(), REGION, "ami-0123456789abcdef9"))
    for document in wrong:
        var hello = _hello(name, Optional[HostRef](one.id.copy()), _signed(r, document))
        assert_false(Bool(r.provider.verify_instance(hello^)), document)


def test_a_hello_with_a_bad_signature_is_rejected() raises:
    """A hello with an identity whose signature does not verify is rejected: a
    signature made with another key, a document changed after it was signed, and
    a signed text that is not an identity document; and the same hello with no
    identity is matched by its name and instance id."""
    var r = rig(live(1))
    var held = _launch(r, "a1")
    var name = name_of(SCHEDULER, "a1")
    var right = _document(held.id.as_str(), REGION, X86_IMAGE)
    var other_key = FakeIdentityVerifier.new("another-key")
    var changed = SignedIdentity(String(right.replace(REGION, "region-b")), r.verifier.sign(right).signature)
    var identities = List[SignedIdentity]()
    identities.append(other_key.sign(right))
    identities.append(changed^)
    identities.append(r.verifier.sign("not a document"))
    for identity in identities:
        var hello = _hello(name, Optional[HostRef](held.id.copy()), Optional[SignedIdentity](identity.copy()))
        assert_false(Bool(r.provider.verify_instance(hello^)))
    assert_true(_matches(r, _hello(name, Optional[HostRef](held.id.copy()), Optional[SignedIdentity]()), held.id))


def test_a_hello_without_identity_matches_by_name_and_instance_id() raises:
    """A hello with no identity is matched by its name, and by its name and
    instance id when it carries one."""
    var r = rig(live(1))
    var held = _launch(r, "a1")
    var name = name_of(SCHEDULER, "a1")
    assert_true(_matches(r, _hello(name, Optional[HostRef](), Optional[SignedIdentity]()), held.id))
    assert_true(_matches(r, _hello(name, Optional[HostRef](held.id.copy()), Optional[SignedIdentity]()), held.id))


def test_a_hello_with_the_right_name_and_the_wrong_instance_id_is_rejected() raises:
    """A hello with the right name and the wrong instance id is rejected, and
    so is a name this scheduler derives for an acquire it never launched."""
    var r = rig(live(1))
    _ = _launch(r, "a1")
    var name = name_of(SCHEDULER, "a1")
    var wrong = _hello(name, Optional[HostRef](host(stranger(1))), Optional[SignedIdentity]())
    assert_false(Bool(r.provider.verify_instance(wrong^)))
    var never = _hello(name_of(SCHEDULER, "never-launched"), Optional[HostRef](), Optional[SignedIdentity]())
    assert_false(Bool(r.provider.verify_instance(never^)))


def test_a_name_two_instances_carry_needs_the_instance_id() raises:
    """A hello by name alone, when two instances that are not ending carry the
    name, is matched to neither, and the instance id tells them apart; and an
    instance that is ending is not matched by name alone."""
    var r = rig(live(5))
    var one = stranger(1)
    var two = stranger(2)
    r.account.fake.add_instance(ours(one, InstanceState.Running, "a1"))
    r.account.fake.add_instance(ours(two, InstanceState.Running, "a1"))
    _ = r.provider.list()
    var name = name_of(SCHEDULER, "a1")
    assert_false(Bool(r.provider.verify_instance(_hello(name, Optional[HostRef](), Optional[SignedIdentity]()))))
    assert_true(_matches(r, _hello(name, Optional[HostRef](host(two)), Optional[SignedIdentity]()), host(two)))
    r.account.fake.set_state(id(two), InstanceState.Terminated)
    _ = r.provider.list()
    assert_true(_matches(r, _hello(name, Optional[HostRef](), Optional[SignedIdentity]()), host(one)))


def test_a_restarted_provider_checks_an_identity_against_the_listed_image() raises:
    """A provider that restarted knows which image an instance runs from a
    list, so a valid identity is matched to an instance only a list showed it:
    before the list the hello matches nothing, after it, the instance."""
    var first = rig(live(1))
    var held = _launch(first, "a1")
    var restarted = rig_over(first.account.copy(), live(1))
    var signed = _signed(first, _document(held.id.as_str(), REGION, X86_IMAGE))
    var name = name_of(SCHEDULER, "a1")
    var with_identity = _hello(name, Optional[HostRef](), signed^)
    assert_false(Bool(restarted.provider.verify_instance(with_identity.copy())))
    _ = restarted.provider.list()
    assert_true(_matches(restarted, with_identity, held.id))


def main() raises:
    test_a_hello_with_a_valid_identity_matches_its_acquire()
    test_a_hello_with_another_instances_identity_is_rejected()
    test_a_hello_with_a_bad_signature_is_rejected()
    test_a_hello_without_identity_matches_by_name_and_instance_id()
    test_a_hello_with_the_right_name_and_the_wrong_instance_id_is_rejected()
    test_a_name_two_instances_carry_needs_the_instance_id()
    test_a_restarted_provider_checks_an_identity_against_the_listed_image()
    print("test_verify: PASS")
