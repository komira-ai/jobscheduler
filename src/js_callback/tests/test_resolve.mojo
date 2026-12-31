# =============================================================================
# test_resolve.mojo: how the sender learns a host's addresses.
#
# The port of the inline tests of crates/js-callback/src/resolve.rs
# (`the_system_resolver_gives_what_the_lookup_gives` and
# `a_lookup_ends_at_its_limit_or_with_its_error`), as far as komira allows:
#   * ported: the system resolver answers an IPv4 literal with that address
#     (getaddrinfo reads a literal without a lookup); the two texts of
#     `ResolveError` ("the lookup failed: <text>" and "the lookup did not
#     answer within its limit"), whole; a fake resolver conforms to `Resolve`
#     and its error reaches the caller as the type `ResolveError`; a lookup
#     that does not answer ends as `TimedOut` at its limit, and a lookup's
#     error is passed on with its whole text (both through `_bounded`, the
#     seam `SystemResolver` runs its lookup through, given an injected lookup
#     as Rust's test gives `bounded` one);
#   * added: a lookup that answers within its limit gives its addresses whole
#     and in order, also at the largest limit; it runs on a thread of its own,
#     named `js-resolve`; a hung lookup ends as `TimedOut` both at a zero limit
#     and after a wait;
#   * not ported, and why: the IPv6 literal `::1` answer and the NUL-byte
#     refusal (komira's `net.dns` resolver gives IPv4 addresses only, and a name
#     with a NUL byte would be cut at the NUL by the C call and looked up, which
#     no hermetic test may do).
#
# The hung lookup waits on a channel the test sends on only after `_bounded`
# answered, so its limit is the only way `_bounded` can end; no test reads
# how long anything took.
# =============================================================================

from std.testing import assert_equal, assert_true

from async_rt.channel.mpsc import MpscReceiver, MpscSender, channel
from async_rt.channel.spsc import TRY_RECV_OK
from async_rt.runtime.named_thread import current_thread_name
from clock import MonotonicClock

from js_callback import IpAddr, Resolve, ResolveError, SystemResolver
from js_callback.resolve import _bounded, _Lookup


struct _Fixed(Resolve, Movable):
    """A resolver that answers `answer`, or fails with `failure` when that is
    set."""

    var answer: List[IpAddr]
    var failure: Optional[String]
    var asked_within: UInt64

    def __init__(out self, var answer: List[IpAddr], failure: Optional[String]):
        self.answer = answer^
        self.failure = failure.copy()
        self.asked_within = 0

    def resolve(
        mut self, host: String, within_ns: UInt64
    ) raises ResolveError -> List[IpAddr]:
        self.asked_within = within_ns
        if self.failure:
            raise ResolveError.Lookup(self.failure.value())
        return self.answer.copy()


def _ask[R: Resolve](mut resolver: R, host: String) raises ResolveError -> List[IpAddr]:
    return resolver.resolve(host, UInt64(60_000_000_000))


def test_a_resolve_error_has_its_whole_text() raises:
    """Asserts the whole text of each `ResolveError`: a lookup that answered
    with an error repeats that error's text after `the lookup failed: `, and a
    timeout names its limit. Catches a text that drops the cause, and a timeout
    worded as a failure."""
    assert_equal(
        String(ResolveError.Lookup("no such name")),
        "the lookup failed: no such name",
    )
    assert_equal(
        String(ResolveError.TimedOut()),
        "the lookup did not answer within its limit",
    )
    assert_true(ResolveError.Lookup("a") == ResolveError.Lookup("a"))
    assert_true(ResolveError.Lookup("a") != ResolveError.Lookup("b"))
    assert_true(ResolveError.TimedOut() != ResolveError.Lookup(""))
    assert_true(ResolveError.TimedOut() == ResolveError.TimedOut())


def test_the_system_resolver_gives_an_ipv4_literal_as_that_address() raises:
    """Asserts that the system resolver answers `127.0.0.1` with exactly that
    address and no other. Catches an answer that drops or adds what the lookup
    gave."""
    var resolver = SystemResolver()
    var found = resolver.resolve("127.0.0.1", UInt64(60_000_000_000))
    assert_equal(len(found), 1)
    assert_true(found[0] == IpAddr.v4(127, 0, 0, 1))


def test_a_resolver_answers_through_the_trait_and_its_error_is_a_resolve_error() raises:
    """Asserts that a resolver is used through `Resolve`: its answer comes back
    whole and in order, the time it was given reaches it, and its failure is
    raised as `ResolveError` with its text. Catches a trait that cannot carry
    the limit or the typed error."""
    var answer: List[IpAddr] = [IpAddr.v4(10, 0, 0, 1), IpAddr.v4(10, 0, 0, 2)]
    var good = _Fixed(answer^, Optional[String]())
    var found = _ask(good, "hooks.test")
    assert_equal(len(found), 2)
    assert_true(found[0] == IpAddr.v4(10, 0, 0, 1))
    assert_true(found[1] == IpAddr.v4(10, 0, 0, 2))
    assert_equal(good.asked_within, UInt64(60_000_000_000))
    var bad = _Fixed(List[IpAddr](), Optional[String]("no such name"))
    var text = String("")
    try:
        _ = _ask(bad, "hooks.test")
    except e:
        text = String(e)
    assert_equal(text, "the lookup failed: no such name")
    var empty = _Fixed(List[IpAddr](), Optional[String]())
    assert_equal(len(_ask(empty, "hooks.test")), 0)


struct _Answers(_Lookup, Movable):
    """A lookup that answers `answer` at once."""

    var answer: List[IpAddr]

    def __init__(out self, var answer: List[IpAddr]):
        self.answer = answer^

    def lookup(mut self) raises -> List[IpAddr]:
        return self.answer.copy()


struct _Fails(_Lookup, Movable):
    """A lookup that fails at once, naming the thread it ran on."""

    def __init__(out self):
        pass

    def lookup(mut self) raises -> List[IpAddr]:
        raise Error("no such name, asked on " + current_thread_name())


struct _Hung(_Lookup, Movable):
    """A lookup that does not answer until the test sends on `release`; then
    it says so on `ended` and answers an address that no one reads."""

    var release: MpscReceiver[Int]
    var ended: MpscSender[Int]

    def __init__(out self, var release: MpscReceiver[Int], var ended: MpscSender[Int]):
        self.release = release^
        self.ended = ended^

    def lookup(mut self) raises -> List[IpAddr]:
        _ = self.release.recv_until(MonotonicClock(), UInt64.MAX)
        _ = self.ended.try_send(1)
        return [IpAddr.v4(10, 0, 0, 9)]


def _hung_until(within_ns: UInt64) raises -> ResolveError:
    """What `_bounded` answers for a lookup that does not answer within
    `within_ns`. The lookup is released only once `_bounded` returned, and
    the test then waits for it to end, so its thread does not outlive the
    test unseen."""
    var release = channel[Int](UInt(1))
    var ended = channel[Int](UInt(1))
    var let_go = release.take_sender()
    var gone = ended.take_receiver()
    var hung = _Hung(release.take_receiver(), ended.take_sender())
    var answer = ResolveError.Lookup("not refused")
    var refused = False
    try:
        _ = _bounded(hung^, within_ns)
    except e:
        answer = e.copy()
        refused = True
    assert_true(refused, "a lookup that never answered gave addresses")
    _ = let_go.try_send(1)
    assert_equal(gone.recv_until(MonotonicClock(), UInt64.MAX).status, TRY_RECV_OK)
    return answer^


def test_a_lookup_that_does_not_answer_ends_at_its_limit() raises:
    """Asserts that a lookup that does not answer ends as `TimedOut`, with
    the whole text `the lookup did not answer within its limit`, both when
    its limit has already come (zero) and when the caller has to wait for it
    (one millisecond); the lookup is released only after that. Catches a
    resolver that waits on a hung lookup past its limit, and a timeout read
    as a failed lookup or an empty answer."""
    for within_ns in [UInt64(0), UInt64(1_000_000)]:
        var answer = _hung_until(within_ns)
        assert_true(answer == ResolveError.TimedOut(), String(answer))
        assert_equal(String(answer), "the lookup did not answer within its limit")


def test_a_lookup_that_answers_in_time_gives_its_addresses() raises:
    """Asserts that a lookup that answers within its limit gives its addresses
    whole and in order, at a limit of a minute and at the largest limit (which
    no clock reading plus it may wrap past), and that an empty answer is an
    empty list, not a refusal. Catches an answer dropped, reordered or turned
    into a timeout, and a deadline that wraps to the past."""
    for within_ns in [UInt64(60_000_000_000), UInt64.MAX]:
        var found = _bounded(
            _Answers([IpAddr.v4(10, 0, 0, 1), IpAddr.v4(10, 0, 0, 2)]), within_ns
        )
        assert_equal(len(found), 2)
        assert_true(found[0] == IpAddr.v4(10, 0, 0, 1))
        assert_true(found[1] == IpAddr.v4(10, 0, 0, 2))
    assert_equal(len(_bounded(_Answers(List[IpAddr]()), UInt64(60_000_000_000))), 0)


def test_a_lookup_runs_on_a_thread_of_its_own_and_its_error_is_passed_on() raises:
    """Asserts that a lookup's error reaches the caller as
    `ResolveError.Lookup` with its whole text, and that the lookup ran on the
    thread named `js-resolve`, not on the caller's. Catches a lookup run on
    the caller's thread (which no limit can end) and a failed lookup read as
    an empty answer or a timeout."""
    var answer = ResolveError.TimedOut()
    var refused = False
    try:
        _ = _bounded(_Fails(), UInt64(60_000_000_000))
    except e:
        answer = e.copy()
        refused = True
    assert_true(refused, "a failed lookup gave addresses")
    assert_true(
        answer == ResolveError.Lookup("no such name, asked on js-resolve"),
        String(answer),
    )
    assert_equal(String(answer), "the lookup failed: no such name, asked on js-resolve")


def main() raises:
    test_a_resolve_error_has_its_whole_text()
    test_the_system_resolver_gives_an_ipv4_literal_as_that_address()
    test_a_resolver_answers_through_the_trait_and_its_error_is_a_resolve_error()
    test_a_lookup_that_does_not_answer_ends_at_its_limit()
    test_a_lookup_that_answers_in_time_gives_its_addresses()
    test_a_lookup_runs_on_a_thread_of_its_own_and_its_error_is_passed_on()
    print("test_resolve: PASS")
