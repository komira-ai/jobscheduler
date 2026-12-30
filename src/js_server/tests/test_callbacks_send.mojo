# =============================================================================
# test_callbacks_send.mojo: the production send of the callbacks
# (js_server.callbacks: `SenderSend`, `SystemSend`, `system_sender`,
# `SystemLookup`, `KernelDial`).
#
# Step J31 of docs/design/mojo-jobscheduler.md. The Rust `sender(rule)` builds
# a js_callback `Sender` with the send limit, the rule, the system's resolver
# and the bundled roots; here that is `system_sender`, a send that makes its
# `Sender` from copies, so each delivery thread has one of its own. The request's
# bytes are js_callback's tests; these tests make only tries that end before a
# connection is made (an address the rule refuses, a lookup that fails), so no
# test reaches a network.
# The cases:
#   * a try at a name that resolves to an address the rule denies is a
#     `RefusedAddress` and asks the resolver once, within the limit given;
#   * a try at an address written in the URL is judged without a lookup;
#   * a name that does not resolve is `Failed`;
#   * a copy of the send shares the rule's cluster addresses, so an address
#     added after the copy is denied to it;
#   * `system_sender` judges by its rule, `SystemLookup` answers an address
#     literal as the system does, and `KernelDial` makes the kernel's connector.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from js_callback import (
    Address,
    AddressRule,
    CallbackUrl,
    Resolve,
    ResolveError,
    check_url,
)
from js_jobs.callback import CallbackClaim, Held
from js_jobs.ids import InstanceId
from js_jobs_suite import signing_key
from js_types import CallbackAnswer, FailureClass, JobId
from http_client import TlsTrust

from js_server.callbacks import (
    KernelDial,
    SEND_LIMIT_NS,
    SenderSend,
    SystemLookup,
    system_sender,
)


def _addr(text: String) raises -> Address:
    var parsed = Address.parse(text)
    assert_true(Bool(parsed), text)
    return parsed.take()


struct _Asked(Movable):
    """The names a resolver was asked for, and the limit of each ask."""

    var hosts: List[String]
    var withins: List[UInt64]

    def __init__(out self):
        self.hosts = List[String]()
        self.withins = List[UInt64]()


struct _Fixed(Resolve, Copyable, Movable):
    """A resolver that answers one address for every name, or fails when it
    holds none; a copy shares what it was asked."""

    var answer: List[Address]
    var asked: ArcPointer[_Asked]

    def __init__(out self, var answer: List[Address]):
        self.answer = answer^
        self.asked = ArcPointer[_Asked](_Asked())

    def resolve(
        mut self, host: String, within_ns: UInt64
    ) raises ResolveError -> List[Address]:
        self.asked[].hosts.append(host.copy())
        self.asked[].withins.append(within_ns)
        if len(self.answer) == 0:
            raise ResolveError.TimedOut()
        return self.answer.copy()


def _claim(url: String) raises -> CallbackClaim:
    return CallbackClaim(
        job=JobId.parse("cl-1"),
        url=url.copy(),
        key=signing_key(),
        webhook_id=String("wid-0123456789abcdefgh"),
        held=Held(by=InstanceId("server-a"), tries=UInt32(1)),
    )


def _try(
    mut send: SenderSend[_Fixed, KernelDial], url: String
) raises -> CallbackAnswer:
    var claim = _claim(url)
    return send.send(check_url(url), claim, UInt64(1))


def _rule_denying(text: String) raises -> AddressRule:
    var cluster = List[Address]()
    cluster.append(_addr(text))
    return AddressRule(cluster^)


def test_a_name_that_resolves_to_a_denied_address_is_refused_and_not_dialled() raises:
    """Asserts a try at a name whose address the rule denies as one of the
    cluster's own answers `RefusedAddress` (no connection is made), after one
    lookup of that name within the limit given. Catches a name judged by its
    text only, and a lookup without the limit."""
    var answer = List[Address]()
    answer.append(_addr("10.1.2.3"))
    var resolver = _Fixed(answer^)
    var asked = resolver.asked.copy()
    var send = SenderSend[_Fixed, KernelDial](
        SEND_LIMIT_NS,
        _rule_denying("10.1.2.3"),
        resolver^,
        TlsTrust.bundled(),
        KernelDial(),
    )
    var answered = _try(send, "https://hooks.test/x")
    assert_true(answered == CallbackAnswer.Failed(FailureClass.RefusedAddress))
    assert_equal(len(asked[].hosts), 1)
    assert_equal(asked[].hosts[0], "hooks.test")
    assert_equal(asked[].withins[0], SEND_LIMIT_NS)


def test_an_address_in_the_url_is_judged_without_a_lookup() raises:
    """Asserts a try at an address written in the URL is judged by the rule
    and asks the resolver nothing. Catches an address sent to the resolver."""
    var resolver = _Fixed(List[Address]())
    var asked = resolver.asked.copy()
    var send = SenderSend[_Fixed, KernelDial](
        SEND_LIMIT_NS,
        _rule_denying("10.1.2.3"),
        resolver^,
        TlsTrust.bundled(),
        KernelDial(),
    )
    var answered = _try(send, "https://10.1.2.3/x")
    assert_true(answered == CallbackAnswer.Failed(FailureClass.RefusedAddress))
    assert_equal(len(asked[].hosts), 0)


def test_a_name_that_does_not_resolve_fails_the_try() raises:
    """Asserts a try at a name the resolver cannot answer is a plain failure,
    not a refusal of an address. Catches a failed lookup counted as a refused
    address."""
    var send = SenderSend[_Fixed, KernelDial](
        SEND_LIMIT_NS,
        _rule_denying("10.1.2.3"),
        _Fixed(List[Address]()),
        TlsTrust.bundled(),
        KernelDial(),
    )
    var answered = _try(send, "https://gone.test/x")
    assert_true(answered == CallbackAnswer.Failed(FailureClass.Failed))


def test_a_copy_of_the_send_shares_the_clusters_addresses() raises:
    """Asserts a copy of a send denies an address added to the rule after the
    copy was made, as the thread's copy must deny what the start learns later.
    Catches a copy with a rule of its own."""
    var rule = AddressRule(List[Address]())
    var answer = List[Address]()
    answer.append(_addr("10.1.2.9"))
    var send = SenderSend[_Fixed, KernelDial](
        SEND_LIMIT_NS,
        rule.copy(),
        _Fixed(answer^),
        TlsTrust.bundled(),
        KernelDial(),
    )
    var copied = send.copy()
    rule.add_cluster_address(_addr("10.1.2.9"))
    var answered = _try(copied, "https://hooks.test/x")
    assert_true(answered == CallbackAnswer.Failed(FailureClass.RefusedAddress))


def test_the_system_sender_judges_by_its_rule() raises:
    """Asserts the sender a server uses refuses an address its rule holds as
    the cluster's own, without a connection. Catches a system sender that
    ignores its rule."""
    var send = system_sender(_rule_denying("10.1.2.3"))
    var claim = _claim("https://10.1.2.3/x")
    var answered = send.send(check_url(claim.url), claim, UInt64(1))
    assert_true(answered == CallbackAnswer.Failed(FailureClass.RefusedAddress))


def test_the_system_lookup_and_the_kernel_dial_are_the_systems() raises:
    """Asserts the system lookup answers an address literal as the system's
    resolver does, and the kernel dial makes a connector. Catches a lookup
    that drops its answer."""
    var lookup = SystemLookup()
    var found = lookup.resolve("127.0.0.1", SEND_LIMIT_NS)
    assert_equal(len(found), 1)
    assert_true(found[0] == _addr("127.0.0.1"))
    var dial = KernelDial()
    _ = dial.make()


def main() raises:
    test_a_name_that_resolves_to_a_denied_address_is_refused_and_not_dialled()
    test_an_address_in_the_url_is_judged_without_a_lookup()
    test_a_name_that_does_not_resolve_fails_the_try()
    test_a_copy_of_the_send_shares_the_clusters_addresses()
    test_the_system_sender_judges_by_its_rule()
    test_the_system_lookup_and_the_kernel_dial_are_the_systems()
    print("test_callbacks_send: PASS")
