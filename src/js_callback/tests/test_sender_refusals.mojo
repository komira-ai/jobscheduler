# =============================================================================
# test_sender_refusals.mojo: the sender judges every address before it dials
# any, and dials only an address it judged. No byte goes over a network.
#
# The port of the inline tests of crates/js-callback/src/sender/tests.rs that
# are about which address a try goes to:
#   * `the_server_rule_refuses_inward_addresses_before_connecting`, which is
#     the named test of step J31 here:
#     `test_a_callback_to_a_refused_address_class_is_never_dialled`;
#   * `a_name_that_turns_inward_is_refused_on_that_try` (DNS rebinding), with
#     the dial counted in place of the receiver's heads: a try that is let
#     through reaches the connector, and fails there (its stream holds no
#     script), so its answer is `Failed`, not `RefusedAddress`;
#   * `the_sender_connects_only_to_a_checked_address`, the same way;
#   * from `each_failure_is_retried_with_backoff`: a name that does not resolve
#     and a name with no address are `Failed` and dial nothing.
# Cases added for what komira's client does differently from Rust's ureq
# (`docs/design/mojo-jobscheduler.md`, section 3.2): which address of an answer
# is dialled and with which port; an answer whose admitted addresses are all
# IPv6 is `Failed` and dials nothing, because komira's `http_client` dials IPv4
# only (the stated gap of komira's client); an answer with a denied IPv6
# address among admitted IPv4 ones is still refused.
#
# The connector is a counting one: `_CountingSource` makes, for each try, a
# connector over komira's `ScriptedConnector` that adds one to a count it shares
# with the test each time it is asked to dial, and keeps the address and port it
# was asked to dial. The resolver is a fake that records every name it is asked.
#
# Not ported here (HTTPS against a receiver, in test_sender_https.mojo):
# everything that needs a server on the other end. Not ported at all, and why:
# `a_failure_reports_only_its_class` reads the operator's log lines, which
# komira's `log` writes to stderr and offers no way to capture; its other half
# (the words of the two failure classes) is test_sign.mojo.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from async_rt.reactor.reactor import Reactor
from async_rt.runtime.runtime_trait import Runtime
from http_client import TlsTrust
from http_core.transport.io_stream import Connector
from http_core.transport.scripted import ScriptedConnector
from net.dns import parse_ip_literal

from js_callback import (
    Address,
    AddressRule,
    CallbackAnswer,
    CallbackUrl,
    FailureClass,
    Resolve,
    ResolveError,
    Sender,
    SigningKey,
    TcpSource,
    check_url,
)

comptime _ID = "AAECAwQFBgcICQoLDA0ODw"
comptime _TS = UInt64(1_798_761_600)
comptime _HOST = "hooks.test"
comptime _LIMIT_NS = UInt64(60_000_000_000)


def _ip(text: String) raises -> Address:
    var found = Address.parse(text)
    if not found:
        raise Error("not an address: " + text)
    return found.value()


# ----------------------------------------------------------------- the fakes


struct _Answer(Copyable, Movable):
    """What a lookup answers: the addresses, or a failure, or a timeout."""

    var kind: Int
    var addresses: List[Address]

    def __init__(out self, kind: Int, var addresses: List[Address]):
        self.kind = kind
        self.addresses = addresses^


def _at(texts: List[String]) raises -> _Answer:
    """An answer of the addresses `texts`."""
    var found = List[Address]()
    for ref text in texts:
        found.append(_ip(text))
    return _Answer(0, found^)


def _unknown() -> _Answer:
    """A failed lookup: `the lookup failed: no such name`."""
    return _Answer(1, List[Address]())


def _timed_out() -> _Answer:
    """A lookup that did not answer within its limit."""
    return _Answer(2, List[Address]())


struct _Lookups(Movable):
    var answers: List[_Answer]
    var asked: List[String]
    var within: List[UInt64]

    def __init__(out self, var answers: List[_Answer]):
        self.answers = answers^
        self.asked = List[String]()
        self.within = List[UInt64]()


struct _Names(Resolve, Copyable, Movable):
    """A fake resolver: answers each lookup with the next of its answers (the
    last one again once they run out) and records every name it was asked and
    the limit it was given. A copy shares what the original keeps."""

    var _state: ArcPointer[_Lookups]

    def __init__(out self, var answers: List[_Answer]):
        self._state = ArcPointer[_Lookups](_Lookups(answers^))

    def __init__(out self, *, copy: Self):
        self._state = copy._state

    def asked(self) -> List[String]:
        ref state = self._state[]
        return state.asked.copy()

    def within(self) -> List[UInt64]:
        ref state = self._state[]
        return state.within.copy()

    def resolve(
        mut self, host: String, within_ns: UInt64
    ) raises ResolveError -> List[Address]:
        ref state = self._state[]
        state.asked.append(host)
        state.within.append(within_ns)
        var at = len(state.asked) - 1
        if at > len(state.answers) - 1:
            at = len(state.answers) - 1
        if state.answers[at].kind == 1:
            raise ResolveError.Lookup("no such name")
        if state.answers[at].kind == 2:
            raise ResolveError.TimedOut()
        return state.answers[at].addresses.copy()


struct _Dials(Movable):
    """What the connectors were asked to dial, in order."""

    var ips: List[UInt32]
    var ports: List[UInt16]

    def __init__(out self):
        self.ips = List[UInt32]()
        self.ports = List[UInt16]()


struct _Counting(Connector, Movable):
    """A connector that counts the dials it is asked for, then fails them: its
    inner connector holds no script."""

    comptime Stream = ScriptedConnector.Stream

    var _inner: ScriptedConnector
    var _dials: ArcPointer[_Dials]

    def __init__(out self, dials: ArcPointer[_Dials]):
        self._inner = ScriptedConnector()
        self._dials = dials

    def connect[RT: Runtime](
        mut self,
        mut reactor: Reactor[RT.Sink],
        ip_be: UInt32,
        port: UInt16,
    ) raises -> Self.Stream:
        ref state = self._dials[]
        state.ips.append(ip_be)
        state.ports.append(port)
        return self._inner.connect[RT](reactor, ip_be, port)

    def transport_kind(self) -> UInt8:
        return self._inner.transport_kind()

    def is_tls(self) -> Bool:
        return self._inner.is_tls()

    def set_dial_host(mut self, var host: String):
        self._inner.set_dial_host(host^)


struct _CountingSource(TcpSource):
    """Makes a counting connector for each try; all share one `_Dials`."""

    comptime Tcp = _Counting

    var _dials: ArcPointer[_Dials]

    def __init__(out self, dials: ArcPointer[_Dials]):
        self._dials = dials

    def make(mut self) raises -> _Counting:
        return _Counting(self._dials)


def _key() raises -> SigningKey:
    var bytes = List[UInt8]()
    for i in range(32):
        bytes.append(UInt8(i))
    return SigningKey.new(bytes^)


def _url(host: String, port: Int, path: String) raises -> CallbackUrl:
    return check_url("https://" + host + ":" + String(port) + path)


def _sender(
    names: _Names, rule: AddressRule, dials: ArcPointer[_Dials]
) raises -> Sender[_Names, _CountingSource]:
    return Sender(
        _LIMIT_NS,
        rule.copy(),
        names.copy(),
        TlsTrust.bundled(),
        _CountingSource(dials),
    )


def _production() -> AddressRule:
    return AddressRule(List[Address]())


def _loopback_rule() -> AddressRule:
    return AddressRule(List[Address]()).admit_loopback()


def _send(mut sender: Sender[_Names, _CountingSource], url: CallbackUrl) raises -> CallbackAnswer:
    return sender.send(url, _key(), _ID, _TS)


def _refused() -> CallbackAnswer:
    return CallbackAnswer.Failed(FailureClass.RefusedAddress)


def _failed() -> CallbackAnswer:
    return CallbackAnswer.Failed(FailureClass.Failed)


# ------------------------------------------------------------------ the cases


def test_a_callback_to_a_refused_address_class_is_never_dialled() raises:
    """Asserts, under the server's rule, that a name the resolver answers with
    the metadata address, a carrier-grade NAT address or loopback, and the
    literal hosts `2130706433`, `0x7f.1`, `[::1]`, `[::ffff:a9fe:a9fe]` and
    `168.63.129.16`, each end as `Failed(RefusedAddress)` with the connector
    asked to dial nothing, and that the resolver was asked the three names and
    none of the literals; then that a name whose answer holds one denied address
    among admitted ones is refused whole, whichever place the denied one has,
    and an IPv6 answer holding a denied address too. Catches a numeric host
    passed to a resolver, an inward address dialled because the rule of the
    tests was in force, a denied address skipped while the rest is used, and a
    connect made before the judgement."""
    var answers = List[_Answer]()
    answers.append(_at(["169.254.169.254"]))
    answers.append(_at(["100.100.100.200"]))
    answers.append(_at(["127.0.0.1"]))
    var names = _Names(answers^)
    var dials = ArcPointer[_Dials](_Dials())
    var sender = _sender(names, _production(), dials)
    var hosts: List[String] = [
        _HOST,
        _HOST,
        _HOST,
        "2130706433",
        "0x7f.1",
        "[::1]",
        "[::ffff:a9fe:a9fe]",
        "168.63.129.16",
    ]
    for ref host in hosts:
        assert_true(_send(sender, _url(host, 443, "/x")) == _refused(), host)
    assert_equal(len(dials[].ips), 0)
    var asked = names.asked()
    assert_equal(len(asked), 3)
    for ref name in asked:
        assert_equal(name, _HOST)

    # An answer with one denied address among admitted ones, at each place.
    var mixed = List[_Answer]()
    mixed.append(_at(["169.254.169.254", "8.8.8.8", "10.0.0.1"]))
    mixed.append(_at(["8.8.8.8", "169.254.169.254", "10.0.0.1"]))
    mixed.append(_at(["8.8.8.8", "10.0.0.1", "169.254.169.254"]))
    mixed.append(_at(["8.8.8.8", "fe80::1"]))
    mixed.append(_at(["2001:4860:4860::8888", "127.0.0.1"]))
    mixed.append(_at(["8.8.8.8", "fd00:ec2::254"]))
    var mixed_names = _Names(mixed^)
    var mixed_dials = ArcPointer[_Dials](_Dials())
    var mixed_sender = _sender(mixed_names, _production(), mixed_dials)
    for _ in range(6):
        assert_true(_send(mixed_sender, _url(_HOST, 443, "/")) == _refused())
    assert_equal(len(mixed_dials[].ips), 0)
    assert_equal(len(mixed_names.asked()), 6)


def test_the_cluster_addresses_are_refused_too_and_learned_later() raises:
    """Asserts that an address of the cluster, given when the rule was made or
    learned after the sender was made, is refused as `RefusedAddress` before any
    dial, and that an address next to it is let through to the connector.
    Catches a sender that holds a copy of the cluster set of its own."""
    var cluster: List[Address] = [_ip("10.0.0.5")]
    var rule = AddressRule(cluster^)
    var answers = List[_Answer]()
    answers.append(_at(["10.0.0.5"]))
    answers.append(_at(["10.0.0.6"]))
    answers.append(_at(["10.0.0.6"]))
    var names = _Names(answers^)
    var dials = ArcPointer[_Dials](_Dials())
    var sender = _sender(names, rule, dials)
    assert_true(_send(sender, _url(_HOST, 443, "/")) == _refused())
    assert_equal(len(dials[].ips), 0)
    assert_true(_send(sender, _url(_HOST, 443, "/")) == _failed())
    assert_equal(len(dials[].ips), 1)
    rule.add_cluster_address(_ip("10.0.0.6"))
    assert_true(_send(sender, _url(_HOST, 443, "/")) == _refused())
    assert_equal(len(dials[].ips), 1)


def test_a_name_that_turns_inward_is_refused_on_that_try() raises:
    """Asserts that a name that answers loopback, then the metadata address,
    then both, then loopback again is resolved again at each try (the resolver
    is asked the name four times) and refused on exactly the tries whose answer
    holds a denied address, which dial nothing; the other tries reach the
    connector once each. Catches a sender that caches the first answer (DNS
    rebinding), and one that checks a name once and dials it again later."""
    var answers = List[_Answer]()
    answers.append(_at(["127.0.0.1"]))
    answers.append(_at(["169.254.169.254"]))
    answers.append(_at(["127.0.0.1", "169.254.169.254"]))
    answers.append(_at(["127.0.0.1"]))
    var names = _Names(answers^)
    var dials = ArcPointer[_Dials](_Dials())
    var sender = _sender(names, _loopback_rule(), dials)
    var url = _url(_HOST, 443, "/")
    assert_true(_send(sender, url) == _failed())
    assert_equal(len(dials[].ips), 1)
    assert_true(_send(sender, url) == _refused())
    assert_equal(len(dials[].ips), 1)
    assert_true(_send(sender, url) == _refused())
    assert_equal(len(dials[].ips), 1)
    assert_true(_send(sender, url) == _failed())
    assert_equal(len(dials[].ips), 2)
    var asked = names.asked()
    assert_equal(len(asked), 4)
    for ref name in asked:
        assert_equal(name, _HOST)


def test_the_sender_dials_only_a_checked_address_and_reads_a_literal_itself() raises:
    """Asserts that a try goes to the address the resolver gave and the rule
    admitted (the name is asked once and the connector is asked to dial that
    address, on the URL's port), that a literal host is dialled with no lookup,
    and that an answer holding one denied address among admitted ones refuses
    the whole try before any dial. Catches a sender that resolves the name a
    second way, one that dials an unchecked address, and one that skips the
    denied address and uses the rest."""
    var answers = List[_Answer]()
    answers.append(_at(["127.0.0.1"]))
    answers.append(_at(["127.0.0.1", "169.254.169.254"]))
    var names = _Names(answers^)
    var dials = ArcPointer[_Dials](_Dials())
    var sender = _sender(names, _loopback_rule(), dials)
    var loopback = parse_ip_literal("127.0.0.1").value()
    assert_true(_send(sender, _url(_HOST, 8443, "/")) == _failed())
    assert_true(_send(sender, _url("127.0.0.1", 9443, "/")) == _failed())
    assert_true(_send(sender, _url(_HOST, 443, "/")) == _refused())
    assert_equal(len(dials[].ips), 2)
    assert_equal(dials[].ips[0], loopback.v4_be)
    assert_equal(dials[].ips[1], loopback.v4_be)
    assert_equal(Int(dials[].ports[0]), 8443)
    assert_equal(Int(dials[].ports[1]), 9443)
    var asked = names.asked()
    assert_equal(len(asked), 2)
    assert_equal(asked[0], _HOST)
    assert_equal(asked[1], _HOST)


def test_the_first_ipv4_address_of_an_answer_is_the_one_dialled() raises:
    """Asserts that an answer of admitted addresses is dialled at its first IPv4
    address in the order given, skipping an IPv6 address before it, on the
    URL's port, and that the default port is 443. Catches a dial of the last
    address, an unordered pick, and a port other than the URL's."""
    var answers = List[_Answer]()
    answers.append(_at(["10.0.0.5", "10.0.0.6"]))
    answers.append(_at(["2001:4860:4860::8888", "8.8.4.4", "8.8.8.8"]))
    var names = _Names(answers^)
    var dials = ArcPointer[_Dials](_Dials())
    var sender = _sender(names, _production(), dials)
    assert_true(_send(sender, _url(_HOST, 4443, "/")) == _failed())
    assert_true(_send(sender, check_url("https://" + _HOST + "/")) == _failed())
    assert_equal(len(dials[].ips), 2)
    assert_equal(dials[].ips[0], parse_ip_literal("10.0.0.5").value().v4_be)
    assert_equal(dials[].ips[1], parse_ip_literal("8.8.4.4").value().v4_be)
    assert_equal(Int(dials[].ports[0]), 4443)
    assert_equal(Int(dials[].ports[1]), 443)


def test_an_answer_of_ipv6_addresses_alone_fails_and_dials_nothing() raises:
    """Asserts that an answer whose admitted addresses are all IPv6 (and a
    literal admitted IPv6 host) ends as `Failed(Failed)`, not as a refusal, with
    nothing dialled, since komira's client dials IPv4 only. Catches an IPv6
    address dialled as IPv4, and the gap reported as a refusal of the address
    class the rule admits."""
    var answers = List[_Answer]()
    answers.append(_at(["2001:4860:4860::8888"]))
    var names = _Names(answers^)
    var dials = ArcPointer[_Dials](_Dials())
    var sender = _sender(names, _production(), dials)
    assert_true(_send(sender, _url(_HOST, 443, "/")) == _failed())
    assert_true(_send(sender, check_url("https://[2001:4860:4860::8888]/x")) == _failed())
    assert_equal(len(dials[].ips), 0)
    assert_equal(len(names.asked()), 1)


def test_a_name_that_gives_no_address_fails_and_dials_nothing() raises:
    """Asserts that a name that does not resolve, one whose lookup does not
    answer in time, and one with an empty answer each end as `Failed(Failed)`,
    which the store tries again, never as a refusal, with nothing dialled.
    Catches a failed lookup read as a refused address, and a dial with no
    address."""
    var answers = List[_Answer]()
    answers.append(_unknown())
    var unknown = _Names(answers^)
    var late = List[_Answer]()
    late.append(_timed_out())
    var timed_out = _Names(late^)
    var none = List[_Answer]()
    none.append(_at(List[String]()))
    var empty = _Names(none^)
    var dials = ArcPointer[_Dials](_Dials())
    var first = _sender(unknown, _loopback_rule(), dials)
    var second = _sender(timed_out, _loopback_rule(), dials)
    var third = _sender(empty, _loopback_rule(), dials)
    assert_true(_send(first, _url(_HOST, 443, "/")) == _failed())
    assert_true(_send(second, _url(_HOST, 443, "/")) == _failed())
    assert_true(_send(third, _url(_HOST, 443, "/")) == _failed())
    assert_equal(len(dials[].ips), 0)
    assert_equal(len(unknown.asked()), 1)
    assert_equal(len(timed_out.asked()), 1)
    assert_equal(len(empty.asked()), 1)


def test_the_resolver_is_given_no_more_than_the_limit_of_a_try() raises:
    """Asserts that the time the resolver is given for its lookup is more than
    nothing and at most the limit the sender was made with. Catches a lookup
    given no bound, and one given more than a whole try may take."""
    var answers = List[_Answer]()
    answers.append(_at(["10.0.0.5"]))
    var names = _Names(answers^)
    var dials = ArcPointer[_Dials](_Dials())
    var sender = _sender(names, _production(), dials)
    _ = _send(sender, _url(_HOST, 443, "/"))
    var within = names.within()
    assert_equal(len(within), 1)
    assert_true(within[0] > UInt64(0))
    assert_true(within[0] <= _LIMIT_NS)


def main() raises:
    test_a_callback_to_a_refused_address_class_is_never_dialled()
    test_the_cluster_addresses_are_refused_too_and_learned_later()
    test_a_name_that_turns_inward_is_refused_on_that_try()
    test_the_sender_dials_only_a_checked_address_and_reads_a_literal_itself()
    test_the_first_ipv4_address_of_an_answer_is_the_one_dialled()
    test_an_answer_of_ipv6_addresses_alone_fails_and_dials_nothing()
    test_a_name_that_gives_no_address_fails_and_dials_nothing()
    test_the_resolver_is_given_no_more_than_the_limit_of_a_try()
    print("test_sender_refusals: PASS")
