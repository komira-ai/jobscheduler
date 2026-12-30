# =============================================================================
# resolve.mojo: how the sender learns a callback host's addresses (section 5.3
# of docs/design/job-retry-and-completion-callback.md).
#
# The port of crates/js-callback/src/resolve.rs. The sender asks a `Resolve`
# once per try, and judges every address the answer holds before it connects to
# any. The server passes `SystemResolver`; a test passes a fake, so no test
# looks a name up.
#
# `SystemResolver` bounds each lookup by `within_ns` as Rust's `bounded` does:
# the lookup runs on a thread of its own (komira's `NamedThread`, named
# `js-resolve`), which sends its answer on a channel of one place, and the
# caller waits on that channel until the monotonic clock reads `within_ns`
# past the start of its wait (`MpscReceiver.recv_until`). An answer that has
# not come by then is `ResolveError.TimedOut()`: the thread was detached when
# it started, so it runs on to its end and its late answer is dropped with the
# channel. A lookup that never answers keeps its thread; nothing pools,
# counts or retries lookups.
#
# What differs from Rust: komira's `net.dns` resolver (getaddrinfo) answers
# IPv4 addresses only.
# =============================================================================

from async_rt.channel.mpsc import MpscReceiver, MpscSender, channel
from async_rt.channel.spsc import TRY_RECV_OK
from async_rt.runtime.named_thread import NamedThread, ThreadBody
from clock import MonotonicClock
from net.dns import resolve_host

from .ip import IpAddr

comptime _LOOKUP_THREAD: StaticString = "js-resolve"
"""The name of the thread a lookup runs on."""


def _swap32(value: UInt32) -> UInt32:
    """`value` with its four bytes reversed: komira's `net.dns.IpAddr` holds an
    IPv4 address with its first octet in the lowest byte, `IpAddr` with the
    first octet in the highest."""
    return (
        ((value & 0xFF) << 24)
        | ((value & 0xFF00) << 8)
        | ((value >> 8) & 0xFF00)
        | (value >> 24)
    )


struct ResolveError(Copyable, Equatable, Movable, Writable):
    """Why a name gave no addresses: the lookup answered with an error, or it
    did not answer within its limit."""

    var _timed_out: Bool
    var _text: String

    def __init__(out self, *, _timed_out: Bool, _text: String):
        self._timed_out = _timed_out
        self._text = _text.copy()

    @staticmethod
    def Lookup(text: String) -> Self:
        """The lookup answered with an error that reads as `text`."""
        return Self(_timed_out=False, _text=text)

    @staticmethod
    def TimedOut() -> Self:
        """The lookup did not answer within its limit."""
        return Self(_timed_out=True, _text=String(""))

    def __eq__(self, other: Self) -> Bool:
        """Whether both are the same refusal."""
        return self._timed_out == other._timed_out and self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        """Whether they are different refusals."""
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `the lookup failed: <text>`, or `the lookup did not answer
        within its limit`."""
        if self._timed_out:
            writer.write("the lookup did not answer within its limit")
        else:
            writer.write("the lookup failed: ", self._text)


trait Resolve(Movable, Deinitable):
    """What turns a callback host's name into its addresses."""

    def resolve(
        mut self, host: String, within_ns: UInt64
    ) raises ResolveError -> List[IpAddr]:
        """The addresses `host` names, looked up within `within_ns`
        nanoseconds. `host` is a name: the sender reads an address literal
        itself. Raises `ResolveError` when the lookup fails or does not answer
        within `within_ns`."""
        ...


trait _Lookup(Movable, Deinitable):
    """A lookup `_bounded` runs: `lookup` is called once, on a thread of its
    own. What it raises is the lookup's error."""

    def lookup(mut self) raises -> List[IpAddr]:
        """The addresses found."""
        ...


struct _Answer(Movable, Deinitable):
    """What a lookup answered: its addresses, or the text of its error."""

    var found: List[IpAddr]
    var failure: Optional[String]

    def __init__(out self, var found: List[IpAddr], var failure: Optional[String]):
        self.found = found^
        self.failure = failure^


struct _LookupThread[L: _Lookup](ThreadBody):
    """The body of a lookup's thread: runs the lookup once and sends what it
    answered. A send to a caller that stopped waiting is dropped."""

    var _lookup: Self.L
    var _answer: MpscSender[_Answer]

    def __init__(out self, var lookup: Self.L, var answer: MpscSender[_Answer]):
        self._lookup = lookup^
        self._answer = answer^

    def run(mut self) raises:
        """Runs the lookup and sends its answer."""
        var failure = Optional[String]()
        var found = List[IpAddr]()
        try:
            found = self._lookup.lookup()
        except e:
            failure = Optional[String](String(e))
        _ = self._answer.try_send(_Answer(found^, failure^))


def _bounded[
    L: _Lookup
](var lookup: L, within_ns: UInt64) raises ResolveError -> List[IpAddr]:
    """What `lookup` answers, run on a thread of its own, or
    `ResolveError.TimedOut()` when it has not answered within `within_ns`
    nanoseconds of the monotonic clock. A lookup that never answers keeps
    its thread. Raises `ResolveError.Lookup` with the lookup's error, or with
    the reason its thread could not be started."""
    var clock = MonotonicClock()
    var start = clock.now_ns()
    # The limit, past which no reading of the clock comes when `within_ns`
    # would carry the sum past the largest value.
    var deadline = start + min(within_ns, UInt64.MAX - start)
    var answered: MpscReceiver[_Answer]
    try:
        var pair = channel[_Answer](UInt(1))
        answered = pair.take_receiver()
        # Dropped at once: the thread is detached and runs on to its end.
        _ = NamedThread[_LookupThread[L]](
            _LOOKUP_THREAD, _LookupThread[L](lookup^, pair.take_sender())
        )
    except e:
        raise ResolveError.Lookup(String(e))
    var got = answered.recv_until(clock, deadline)
    if got.status != TRY_RECV_OK:
        raise ResolveError.TimedOut()
    var answer = got.take_value()
    if answer.failure:
        raise ResolveError.Lookup(answer.failure.value())
    return answer.found.copy()


struct _SystemLookup(_Lookup, Movable):
    """One lookup of `host` by the system's resolver."""

    var _host: String

    def __init__(out self, host: String):
        self._host = host.copy()

    def lookup(mut self) raises -> List[IpAddr]:
        """The IPv4 addresses `host` names, in the order the system gave
        them."""
        var found = List[IpAddr]()
        for target in resolve_host(self._host, UInt16(0)):
            found.append(IpAddr.from_u32(_swap32(target.ip.v4_be)))
        return found^


struct SystemResolver(Resolve, Movable, Deinitable):
    """The system's resolver (`getaddrinfo`, through komira's `net.dns`): IPv4
    addresses only. Each lookup runs on a thread of its own, so it is bounded
    by `within_ns`."""

    def __init__(out self):
        """The system's resolver."""
        pass

    def resolve(
        mut self, host: String, within_ns: UInt64
    ) raises ResolveError -> List[IpAddr]:
        """The IPv4 addresses `host` names, in the order the system gave them,
        or `ResolveError.TimedOut()` when the system has not answered within
        `within_ns` nanoseconds."""
        return _bounded(_SystemLookup(host), within_ns)
