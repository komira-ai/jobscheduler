# =============================================================================
# test_verify.mojo: matching a machine's first hello to the instance this
# provider launched, from the provider's own records and with no call.
#
# The port of the eight tests of crates/js-provider-gce/tests/offline/
# verify.rs. A provider that checks identities is made with a
# `FakeIdentityVerifier` (a constructor argument of the provider).
#
# The API these tests assume (js_provider_gce/testing.mojo, the rig the tests
# of the provider share; the clock is komira's `ManualClock`, the log a
# capturing `GceLog`):
#   Rig[V: IdentityVerifier]: `account: Account` (the in-memory project, a
#     `GceApi`), `fake: FakeGce` (the same project: a copy of a fake is the
#     same project), `clock: ManualClock`, `log: GceLog`, `provider:
#     GceProvider[Account, ManualClock, V]`.
#   rig(config) -> Rig[GoogleIdentityVerifier]; rig_checking(config, verifier)
#     -> Rig[V]; rig_over(account, config) -> Rig[GoogleIdentityVerifier] and
#     rig_over_checking(account, config, verifier) -> Rig[V]: a provider that
#     restarted over the same project (it remembers nothing).
#   live(max_machines: Int) -> GceConfig (enabled, live); SCHEDULER, PROJECT,
#     ZONE, OTHER_ZONE; ask(acquire) -> AcquireRequest; name_of(scheduler,
#     acquire) -> String; host(id_text) -> HostRef of the id in ZONE;
#     stranger(n: Int) -> String (the id 9000 and n in three digits); ours(
#     id_text, status, acquire) -> Instance of the rig's scheduler; id(text)
#     -> InstanceId.
# The provider's calls: acquire(request) -> Acquired, list() raises
# ProviderError -> List[Held], verify_instance(hello) -> Optional[HostRef].
#
# Catches: an identity check that is never reached or refuses the machine it
# was made for, a match that trusts the name without the document, an identity
# accepted without its signature, a match that needs an identity the agent does
# not send yet, a match on the name's prefix alone, a match that reads the
# instance (a hello would cost a request), a guess between two machines of one
# name, a machine on its way out taken for the one that is coming up, and a
# restarted provider that matches from nothing or never learns from a list.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Hello, Held, HostRef, SignedIdentity

from js_provider_gce.identity import FakeIdentityVerifier, IdentityVerifier
from js_provider_gce.launch import InstanceStatus
from js_provider_gce.testing import (
    OTHER_ZONE,
    PROJECT,
    SCHEDULER,
    ZONE,
    Rig,
    ask,
    host,
    id,
    live,
    name_of,
    ours,
    rig,
    rig_checking,
    rig_over_checking,
    stranger,
)

comptime _KEY = "test-key"


def _launch[V: IdentityVerifier](r: Rig[V], acquire: String) raises -> Held:
    var answer = r.provider.acquire(ask(acquire))
    assert_true(answer.is_accepted(), "not accepted: " + String(answer))
    return answer.held.value().copy()


def _bare(held: Held) -> String:
    """The instance id inside the scheduler's reference `<zone>/<id>`."""
    var text = held.id.as_str()
    return String(text[byte = text.rfind("/").or_else(-1) + 1 :])


def _document(project: String, zone: String, instance: String, name: String) -> String:
    """The identity document of the instance `instance` named `name` in `zone`
    of `project`."""
    return (
        '{"project_id":"'
        + project
        + '","zone":"'
        + zone
        + '","instance_id":"'
        + instance
        + '","instance_name":"'
        + name
        + '"}'
    )


def _hello(name: String, instance: Optional[String], identity: Optional[SignedIdentity]) -> Hello:
    return Hello(name=name, instance_id=instance.copy(), identity=identity.copy())


def _is[V: IdentityVerifier](r: Rig[V], hello: Hello, want: HostRef) -> Bool:
    var found = r.provider.verify_instance(hello)
    return Bool(found) and found.value() == want


def _none[V: IdentityVerifier](r: Rig[V], hello: Hello) -> Bool:
    return not Bool(r.provider.verify_instance(hello))


def test_a_hello_with_a_valid_identity_matches_its_acquire() raises:
    """A hello whose identity verifies, and names the configured project and
    the zone, id and name of the instance, is matched to that instance, with
    the instance id of the hello written as the reference, written as the bare
    id, and left out. It catches an identity check that is never reached or
    that refuses the machine it was made for."""
    var verifier = FakeIdentityVerifier.new(_KEY)
    var r = rig_checking(live(2), verifier.copy())
    var held = _launch(r, "a1")
    var name = name_of(SCHEDULER, "a1")
    var signed = verifier.sign(_document(PROJECT, ZONE, _bare(held), name))
    var instances: List[Optional[String]] = [
        Optional[String](held.id.as_str()),
        Optional[String](_bare(held)),
        Optional[String](),
    ]
    for instance in instances:
        assert_true(_is(r, _hello(name, instance, Optional[SignedIdentity](signed.copy())), held.id))


def test_a_hello_with_another_instances_identity_is_rejected() raises:
    """A hello whose identity does not describe the machine it names is
    rejected: the identity of another instance, one of another project, one of
    another zone and one of another name, each signed with the right key,
    whether or not the hello names its instance id. It catches a match that
    trusts the name without the document."""
    var verifier = FakeIdentityVerifier.new(_KEY)
    var r = rig_checking(live(2), verifier.copy())
    var one = _launch(r, "a1")
    var two = _launch(r, "a2")
    var name = name_of(SCHEDULER, "a1")
    var other_name = name_of(SCHEDULER, "a2")
    var wrong: List[String] = [
        _document(PROJECT, ZONE, _bare(two), name),
        _document("other-project", ZONE, _bare(one), name),
        _document(PROJECT, OTHER_ZONE, _bare(one), name),
        _document(PROJECT, ZONE, _bare(one), other_name),
    ]
    var instances: List[Optional[String]] = [Optional[String](one.id.as_str()), Optional[String]()]
    for document in wrong:
        var signed = verifier.sign(document)
        for instance in instances:
            assert_true(_none(r, _hello(name, instance, Optional[SignedIdentity](signed.copy()))), document)


def test_a_hello_with_a_bad_signature_is_rejected() raises:
    """A hello with an identity whose signature does not verify is rejected: a
    signature made with another key, a document changed after it was signed, a
    signed text that is not a document, and a signed document that lacks a
    claim; and the same hello with no identity is matched. It catches an
    identity accepted without its signature."""
    var verifier = FakeIdentityVerifier.new(_KEY)
    var r = rig_checking(live(1), verifier.copy())
    var held = _launch(r, "a1")
    var name = name_of(SCHEDULER, "a1")
    var right = _document(PROJECT, ZONE, _bare(held), name)
    var stranger_key = FakeIdentityVerifier.new("another-key")
    var changed = SignedIdentity(
        document=String(right.replace(ZONE, OTHER_ZONE)), signature=verifier.sign(right).signature
    )
    var bad = List[SignedIdentity]()
    bad.append(stranger_key.sign(right))
    bad.append(changed^)
    bad.append(verifier.sign("not a document"))
    bad.append(verifier.sign('{"project_id":"sample-project"}'))
    for identity in bad:
        assert_true(_none(r, _hello(name, Optional[String](held.id.as_str()), Optional[SignedIdentity](identity.copy()))))
    assert_true(_is(r, _hello(name, Optional[String](held.id.as_str()), Optional[SignedIdentity]()), held.id))


def test_a_hello_without_identity_matches_by_name_and_instance_id() raises:
    """A hello with no identity is matched by its name alone, and by its name
    and instance id when it carries one, as the reference and as the bare id.
    It catches a match that needs an identity the agent does not send yet."""
    var r = rig(live(1))
    var held = _launch(r, "a1")
    var name = name_of(SCHEDULER, "a1")
    var no_identity = Optional[SignedIdentity]()
    assert_true(_is(r, _hello(name, Optional[String](), no_identity), held.id))
    assert_true(_is(r, _hello(name, Optional[String](held.id.as_str()), no_identity), held.id))
    assert_true(_is(r, _hello(name, Optional[String](_bare(held)), no_identity), held.id))


def test_a_hello_with_the_right_name_and_the_wrong_instance_id_is_rejected() raises:
    """A hello with the right name and the wrong instance id is rejected (a
    reference and a bare id of another instance), and so is a name this
    scheduler derives for an acquire it never launched, a name another
    scheduler derives, and a name nobody derives. It catches a match on the
    name's prefix alone."""
    var r = rig(live(1))
    _ = _launch(r, "a1")
    var name = name_of(SCHEDULER, "a1")
    var other = host(stranger(1))
    var no_identity = Optional[SignedIdentity]()
    assert_true(_none(r, _hello(name, Optional[String](other.as_str()), no_identity)))
    assert_true(_none(r, _hello(name, Optional[String](stranger(1)), no_identity)))
    var foreign: List[String] = [name_of(SCHEDULER, "never-launched"), name_of("sched-two", "a1"), "plain-vm"]
    for text in foreign:
        assert_true(_none(r, _hello(text, Optional[String](), no_identity)), text)


def test_verifying_a_hello_makes_no_call() raises:
    """Matching a hello asks the cloud nothing, with an identity and without:
    the calls the account has seen are the same before and after. It catches a
    match that reads the instance, which would make a hello cost a request and
    fail with the cloud."""
    var verifier = FakeIdentityVerifier.new(_KEY)
    var r = rig_checking(live(1), verifier.copy())
    var held = _launch(r, "a1")
    var name = name_of(SCHEDULER, "a1")
    var signed = verifier.sign(_document(PROJECT, ZONE, _bare(held), name))
    var before = r.fake.calls()
    assert_true(len(before) > 0)
    var no_identity = Optional[SignedIdentity]()
    assert_true(_is(r, _hello(name, Optional[String](), Optional[SignedIdentity](signed^)), held.id))
    assert_true(_is(r, _hello(name, Optional[String](held.id.as_str()), no_identity), held.id))
    assert_true(_none(r, _hello(name_of("sched-two", "a1"), Optional[String](), no_identity)))
    var after = r.fake.calls()
    assert_equal(len(after), len(before))
    for i in range(len(before)):
        assert_true(after[i] == before[i], String(i))


def test_a_name_two_instances_carry_needs_the_instance_id() raises:
    """A hello by name alone, when two instances that are not ending carry the
    name, is matched to neither, and the instance id (as the reference or the
    bare id) tells them apart; when one is ending the other is matched by name
    alone; and when both are ending nothing is matched by name alone, though
    the id of one still is. It catches a guess between two machines of one name
    and a machine on its way out taken for the one that is coming up."""
    var r = rig(live(5))
    var one = stranger(1)
    var two = stranger(2)
    r.fake.add_instance(ours(one, InstanceStatus.Running(), "a1"))
    r.fake.add_instance(ours(two, InstanceStatus.Running(), "a1"))
    _ = r.provider.list()
    var name = name_of(SCHEDULER, "a1")
    var no_identity = Optional[SignedIdentity]()
    assert_true(_none(r, _hello(name, Optional[String](), no_identity)))
    assert_true(_is(r, _hello(name, Optional[String](host(two).as_str()), no_identity), host(two)))
    assert_true(_is(r, _hello(name, Optional[String](two), no_identity), host(two)))
    r.fake.set_status(id(two), InstanceStatus.Terminated())
    _ = r.provider.list()
    assert_true(_is(r, _hello(name, Optional[String](), no_identity), host(one)))
    r.fake.set_status(id(one), InstanceStatus.Stopping())
    _ = r.provider.list()
    assert_true(_none(r, _hello(name, Optional[String](), no_identity)))
    assert_true(_is(r, _hello(name, Optional[String](one), no_identity), host(one)))


def test_a_restarted_provider_matches_a_hello_after_a_list() raises:
    """A provider that restarted knows an instance only once a list has shown
    it, so a valid identity (and a bare name) is matched to an instance only
    after the list. It catches a restarted provider that matches from nothing,
    and one that never learns from a list."""
    var verifier = FakeIdentityVerifier.new(_KEY)
    var first = rig_checking(live(1), verifier.copy())
    var held = _launch(first, "a1")
    var restarted = rig_over_checking(first.account.copy(), live(1), verifier.copy())
    var name = name_of(SCHEDULER, "a1")
    var signed = verifier.sign(_document(PROJECT, ZONE, _bare(held), name))
    var with_identity = _hello(name, Optional[String](), Optional[SignedIdentity](signed^))
    var by_name = _hello(name, Optional[String](), Optional[SignedIdentity]())
    assert_true(_none(restarted, with_identity))
    assert_true(_none(restarted, by_name))
    _ = restarted.provider.list()
    assert_true(_is(restarted, with_identity, held.id))
    assert_true(_is(restarted, by_name, held.id))


def main() raises:
    test_a_hello_with_a_valid_identity_matches_its_acquire()
    test_a_hello_with_another_instances_identity_is_rejected()
    test_a_hello_with_a_bad_signature_is_rejected()
    test_a_hello_without_identity_matches_by_name_and_instance_id()
    test_a_hello_with_the_right_name_and_the_wrong_instance_id_is_rejected()
    test_verifying_a_hello_makes_no_call()
    test_a_name_two_instances_carry_needs_the_instance_id()
    test_a_restarted_provider_matches_a_hello_after_a_list()
    print("test_verify: PASS")
