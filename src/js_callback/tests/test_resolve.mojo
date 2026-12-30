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
#     and its error reaches the caller as the type `ResolveError`;
#   * not ported, and why: the IPv6 literal `::1` answer and the NUL-byte
#     refusal (komira's `net.dns` resolver gives IPv4 addresses only, and a name
#     with a NUL byte would be cut at the NUL by the C call and looked up, which
#     no hermetic test may do); the hung lookup that ends at its limit (Rust
#     races a real timeout on a thread; komira's getaddrinfo takes no timeout
#     and a test may not wait on one: the sender's bound on a whole try is the
#     `limit_ns` it gives komira's client, which no test reads).
# =============================================================================

from std.testing import assert_equal, assert_true

from js_callback import IpAddr, Resolve, ResolveError, SystemResolver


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


def main() raises:
    test_a_resolve_error_has_its_whole_text()
    test_the_system_resolver_gives_an_ipv4_literal_as_that_address()
    test_a_resolver_answers_through_the_trait_and_its_error_is_a_resolve_error()
    print("test_resolve: PASS")
