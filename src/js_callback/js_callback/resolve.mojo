# =============================================================================
# resolve.mojo: how the sender learns a callback host's addresses (section 5.3
# of docs/design/job-retry-and-completion-callback.md).
#
# The port of crates/js-callback/src/resolve.rs. The sender asks a `Resolve`
# once per try, and judges every address the answer holds before it connects to
# any. The server passes `SystemResolver`; a test passes a fake, so no test
# looks a name up.
#
# What differs from Rust: komira's `net.dns` resolver (getaddrinfo) answers
# IPv4 addresses only and has no time limit of its own, and the port starts no
# thread per lookup, so `SystemResolver`'s lookup is bounded by the system
# resolver's own time limits, not by `within_ns`. A fake resolver may honour
# `within_ns` and answer `ResolveError.TimedOut()`.
# =============================================================================

from net.dns import resolve_host

from .ip import IpAddr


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


struct SystemResolver(Resolve, Movable, Deinitable):
    """The system's resolver (`getaddrinfo`, through komira's `net.dns`): IPv4
    addresses only. Its lookup is bounded by the system resolver's own time
    limits, not by `within_ns`."""

    def __init__(out self):
        """The system's resolver."""
        pass

    def resolve(
        mut self, host: String, within_ns: UInt64
    ) raises ResolveError -> List[IpAddr]:
        """The IPv4 addresses `host` names, in the order the system gave them.
        `within_ns` is not read (see the header of this module)."""
        _ = within_ns
        var found = List[IpAddr]()
        try:
            for target in resolve_host(host, UInt16(0)):
                found.append(IpAddr.from_u32(_swap32(target.ip.v4_be)))
        except e:
            raise ResolveError.Lookup(String(e))
        return found^
