# =============================================================================
# ack.mojo: `StartAck` and `Observed`, what a host table answers about a lease.
#
# The port of `crates/js-provider/src/ack.rs`. The Rust enums with payloads are
# structs with a tag (the way `js_types.Decision` is): build one with the
# static method of its variant, ask which it is with `is_...`, read the
# payload with `host` or `refusal`. A payload a variant does not carry reads
# as empty.
# =============================================================================

from js_types import HostId, RefusalCode

comptime _STARTED: UInt8 = 0
comptime _REFUSED: UInt8 = 1

comptime _PRESENT: UInt8 = 0
comptime _ABSENT: UInt8 = 1
comptime _UNKNOWN: UInt8 = 2


def _same_host(a: Optional[HostId], b: Optional[HostId]) -> Bool:
    if Bool(a) and Bool(b):
        return a.value() == b.value()
    return Bool(a) == Bool(b)


def _same_refusal(a: Optional[RefusalCode], b: Optional[RefusalCode]) -> Bool:
    if Bool(a) and Bool(b):
        return a.value() == b.value()
    return Bool(a) == Bool(b)


struct StartAck(Copyable, Movable, Equatable, Writable):
    """The answer to a start on a host table: `StartAck.Started(host)`, the
    lease holds this host, or `StartAck.Refused(code)`, the table will not take
    it, for this reason."""

    var _tag: UInt8
    # The host that was booked: meaningful for `Started`.
    var _host: Optional[HostId]
    # The reason: meaningful for `Refused`.
    var _refusal: Optional[RefusalCode]

    def __init__(out self, _tag: UInt8, var _host: Optional[HostId], _refusal: Optional[RefusalCode]):
        """Internal: build a value from its raw parts. Use `Started` or
        `Refused`; this takes any parts, and an inconsistent value (a tag
        without its payload) still compares and writes without failing."""
        self._tag = _tag
        self._host = _host^
        self._refusal = _refusal

    @staticmethod
    def Started(var host: HostId) -> Self:
        """The lease holds `host`."""
        return Self(_STARTED, Optional[HostId](host^), Optional[RefusalCode]())

    @staticmethod
    def Refused(code: RefusalCode) -> Self:
        """The table will not take the start, for the reason `code`."""
        return Self(_REFUSED, Optional[HostId](), Optional[RefusalCode](code))

    def is_started(self) -> Bool:
        """Whether this is `Started`."""
        return self._tag == _STARTED

    def is_refused(self) -> Bool:
        """Whether this is `Refused`."""
        return self._tag == _REFUSED

    def host(self) -> Optional[HostId]:
        """The host that was booked; empty for `Refused`."""
        return self._host.copy()

    def refusal(self) -> Optional[RefusalCode]:
        """The reason of the refusal; empty for `Started`."""
        return self._refusal

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        return _same_host(self._host, other._host) and _same_refusal(self._refusal, other._refusal)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Started { host: <host> }` or `Refused(<code>)`; a value
        built without its payload writes `Invalid`."""
        if self._tag == _STARTED and self._host:
            writer.write("Started { host: ", self._host.value(), " }")
        elif self._tag == _REFUSED and self._refusal:
            writer.write("Refused(", self._refusal.value(), ")")
        else:
            writer.write("Invalid")


struct Observed(Copyable, Movable, Equatable, Writable):
    """What a read of one lease in a host table found: `Observed.Present(host)`,
    the table holds the lease on this host; `Observed.Absent()`, it holds no
    such lease; `Observed.Unknown()`, no answer."""

    var _tag: UInt8
    # The host the lease holds: meaningful for `Present`.
    var _host: Optional[HostId]

    def __init__(out self, _tag: UInt8, var _host: Optional[HostId]):
        """Internal: build a value from its raw parts. Use `Present`,
        `Absent` or `Unknown`; this takes any parts, and an inconsistent value
        (a tag without its payload) still compares and writes without
        failing."""
        self._tag = _tag
        self._host = _host^

    @staticmethod
    def Present(var host: HostId) -> Self:
        """The table holds the lease, on `host`."""
        return Self(_PRESENT, Optional[HostId](host^))

    @staticmethod
    def Absent() -> Self:
        """The table holds no such lease."""
        return Self(_ABSENT, Optional[HostId]())

    @staticmethod
    def Unknown() -> Self:
        """No answer."""
        return Self(_UNKNOWN, Optional[HostId]())

    def is_present(self) -> Bool:
        """Whether this is `Present`."""
        return self._tag == _PRESENT

    def is_absent(self) -> Bool:
        """Whether this is `Absent`."""
        return self._tag == _ABSENT

    def is_unknown(self) -> Bool:
        """Whether this is `Unknown`."""
        return self._tag == _UNKNOWN

    def host(self) -> Optional[HostId]:
        """The host the lease holds; empty unless `Present`."""
        return self._host.copy()

    def frees_booking(self) -> Bool:
        """Whether a booking may be freed: only after an explicit `Absent`.
        `Unknown` never frees it."""
        return self._tag == _ABSENT

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        return _same_host(self._host, other._host)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Present { host: <host> }`, `Absent` or `Unknown`; a value
        built without its payload writes `Invalid`."""
        if self._tag == _PRESENT and self._host:
            writer.write("Present { host: ", self._host.value(), " }")
        elif self._tag == _ABSENT:
            writer.write("Absent")
        elif self._tag == _UNKNOWN:
            writer.write("Unknown")
        else:
            writer.write("Invalid")
