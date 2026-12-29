# =============================================================================
# refusal.mojo: why the registry refuses a hello or a heartbeat, with the code
# each refusal has on the wire.
#
# The port of crates/js-registry/src/refusal.rs. Every refusal reads as a fixed
# sentence that repeats nothing the peer sent.
#
# Differences from Rust:
#   - `Refusal` is one struct with a tag and the payload of each variant (the
#     `ValidationError`, the `IdError`, the `ShapeFault`, the capability name),
#     as `js_caps.Breach` is; a variant is built by a static method of its name
#     (`Refusal.PoolFull()`), and reads back through `is_*` methods and the
#     payload accessors.
#   - The capability field of `HostContract` and `ExecutionMismatch` is a
#     `String`, as `js_caps.Breach.field` is.
#   - `Refusal.from_breach` is Rust's `From<Breach>`.
#   - A refusal's text is its `write_to`, as Rust's `Display` is; `Debug` is
#     not reproduced.
# =============================================================================

from js_caps import Breach
from js_types import IdError
from js_wire import ValidationError
from js_wire.refusal import (
    EXECUTION_MISMATCH,
    HOST_BOUND,
    HOST_CONTRACT,
    HOST_LISTED,
    HOST_LIVE,
    INVALID_HEARTBEAT,
    INVALID_HELLO,
    POOL_FULL,
    SESSION_MISMATCH,
    SESSION_UNAVAILABLE,
    SHAPE_BELOW_FLOOR,
    SHAPE_NOT_ACCEPTED,
    SHAPE_QUOTA_DEFAULT,
    SHAPE_QUOTA_WITHOUT_DISK,
    STALE_EPOCH,
    UNKNOWN_HOST,
    UNKNOWN_POOL,
)

comptime _INVALID: UInt8 = 0
comptime _BAD_HOST_ID: UInt8 = 1
comptime _BAD_HEARTBEAT_HOST_ID: UInt8 = 2
comptime _UNKNOWN_POOL: UInt8 = 3
comptime _HOST_BOUND: UInt8 = 4
comptime _HOST_LIVE: UInt8 = 5
comptime _HOST_LISTED: UInt8 = 6
comptime _SHAPE_NOT_ACCEPTED: UInt8 = 7
comptime _HOST_CONTRACT: UInt8 = 8
comptime _EXECUTION_MISMATCH: UInt8 = 9
comptime _POOL_FULL: UInt8 = 10
comptime _UNKNOWN_HOST: UInt8 = 11
comptime _STALE_EPOCH: UInt8 = 12
comptime _SESSION_MISMATCH: UInt8 = 13
comptime _SESSION_UNAVAILABLE: UInt8 = 14


@fieldwise_init
struct ShapeFault(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Why the shape a host claims is not accepted by the pool."""

    var _v: UInt8

    # A capability, label or GPU class the pool names is missing or differs.
    comptime BelowFloor = ShapeFault(_v=0)
    # The pool names scratch-quota and the host's scratch default does not fit.
    comptime QuotaDefaultUnfit = ShapeFault(_v=1)
    # The host enforces a scratch quota and is booked no disk, in a pool that
    # does not name scratch-quota.
    comptime QuotaWithoutPoolDisk = ShapeFault(_v=2)

    def code(self) -> StaticString:
        """The wire reason of the fault."""
        if self._v == 0:
            return SHAPE_BELOW_FLOOR
        if self._v == 1:
            return SHAPE_QUOTA_DEFAULT
        return SHAPE_QUOTA_WITHOUT_DISK

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the fault's sentence."""
        if self._v == 0:
            writer.write(
                "the host's capabilities do not meet the pool's: a capability, label or GPU ",
                "class the pool names is missing or has another value",
            )
        elif self._v == 1:
            writer.write(
                "the pool names scratch-quota and the host's scratch default is absent, zero ",
                "or more than the scratch disk the host reports: set the host's ",
                "scratch-default-gib within that disk, or give the host more scratch disk",
            )
        else:
            writer.write(
                "the host enforces a scratch quota and is booked no disk (the pool books none, ",
                "or the host reports none) in a pool that does not name scratch-quota: give ",
                "the pool disk_bytes and scratch-quota and the host scratch disk, or run the ",
                "host without --scratch-quota",
            )


struct Refusal(Copyable, Movable, Equatable, Writable):
    """Why a hello or a heartbeat is refused. Each variant has a code
    (`code`) for the wire."""

    var _tag: UInt8
    # The wire rule of `Invalid`.
    var _invalid: Optional[ValidationError]
    # The id error of `BadHostId` and `BadHeartbeatHostId`.
    var _id: Optional[IdError]
    # The fault of `ShapeNotAccepted`.
    var _fault: ShapeFault
    # The capability of `HostContract` and `ExecutionMismatch`.
    var _field: String

    def __init__(
        out self,
        *,
        _tag: UInt8,
        var _invalid: Optional[ValidationError] = None,
        var _id: Optional[IdError] = None,
        _fault: ShapeFault = ShapeFault.BelowFloor,
        var _field: String = String(),
    ):
        self._tag = _tag
        self._invalid = _invalid^
        self._id = _id^
        self._fault = _fault
        self._field = _field^

    @staticmethod
    def Invalid(error: ValidationError) -> Self:
        """The message breaks a wire rule."""
        return Self(_tag=_INVALID, _invalid=Optional[ValidationError](error))

    @staticmethod
    def BadHostId(var error: IdError) -> Self:
        """The hello's host id is not a valid host id."""
        return Self(_tag=_BAD_HOST_ID, _id=Optional[IdError](error^))

    @staticmethod
    def BadHeartbeatHostId(var error: IdError) -> Self:
        """The heartbeat's host id is not a valid host id."""
        return Self(_tag=_BAD_HEARTBEAT_HOST_ID, _id=Optional[IdError](error^))

    @staticmethod
    def UnknownPool() -> Self:
        """The pool is not served here."""
        return Self(_tag=_UNKNOWN_POOL)

    @staticmethod
    def HostBound() -> Self:
        """The host id is bound to another credential or instance."""
        return Self(_tag=_HOST_BOUND)

    @staticmethod
    def HostLive() -> Self:
        """The host id has a live session."""
        return Self(_tag=_HOST_LIVE)

    @staticmethod
    def HostListed() -> Self:
        """The host id belongs to another source of hosts."""
        return Self(_tag=_HOST_LISTED)

    @staticmethod
    def ShapeNotAccepted(fault: ShapeFault) -> Self:
        """The shape the host claims is not accepted, for `fault`."""
        return Self(_tag=_SHAPE_NOT_ACCEPTED, _fault=fault)

    @staticmethod
    def HostContract(var field: String) -> Self:
        """The host does not report the capability `field` the pool's host
        contract needs."""
        return Self(_tag=_HOST_CONTRACT, _field=field^)

    @staticmethod
    def ExecutionMismatch(var field: String) -> Self:
        """The host runs jobs in another mode than the pool's, as the
        capability `field` says."""
        return Self(_tag=_EXECUTION_MISMATCH, _field=field^)

    @staticmethod
    def PoolFull() -> Self:
        """The pool holds its most hosts."""
        return Self(_tag=_POOL_FULL)

    @staticmethod
    def UnknownHost() -> Self:
        """The host has no session."""
        return Self(_tag=_UNKNOWN_HOST)

    @staticmethod
    def StaleEpoch() -> Self:
        """The heartbeat's epoch is not the session's."""
        return Self(_tag=_STALE_EPOCH)

    @staticmethod
    def SessionMismatch() -> Self:
        """The heartbeat does not carry the session secret."""
        return Self(_tag=_SESSION_MISMATCH)

    @staticmethod
    def SessionUnavailable() -> Self:
        """No session secret could be made."""
        return Self(_tag=_SESSION_UNAVAILABLE)

    @staticmethod
    def from_breach(breach: Breach) -> Self:
        """The refusal of a breach of the host contract: a missing capability
        is `HostContract`, a mismatched one `ExecutionMismatch`."""
        if breach.is_missing():
            return Self.HostContract(breach.field())
        return Self.ExecutionMismatch(breach.field())

    def is_invalid(self) -> Bool:
        """Whether this is `Invalid`."""
        return self._tag == _INVALID

    def is_bad_host_id(self) -> Bool:
        """Whether this is `BadHostId`."""
        return self._tag == _BAD_HOST_ID

    def is_bad_heartbeat_host_id(self) -> Bool:
        """Whether this is `BadHeartbeatHostId`."""
        return self._tag == _BAD_HEARTBEAT_HOST_ID

    def is_shape_not_accepted(self) -> Bool:
        """Whether this is `ShapeNotAccepted`."""
        return self._tag == _SHAPE_NOT_ACCEPTED

    def field(self) -> Optional[String]:
        """The capability a `HostContract` or `ExecutionMismatch` names, and
        nothing for any other refusal."""
        if self._tag == _HOST_CONTRACT or self._tag == _EXECUTION_MISMATCH:
            return Optional[String](self._field)
        return Optional[String]()

    def reason(self) -> Optional[StaticString]:
        """The wire reason of a `ShapeNotAccepted`, and nothing for any other
        refusal."""
        if self._tag == _SHAPE_NOT_ACCEPTED:
            return Optional[StaticString](self._fault.code())
        return Optional[StaticString]()

    def code(self) -> StaticString:
        """The refusal code the wire carries."""
        var tag = self._tag
        if tag == _INVALID:
            return self._invalid.value().code
        if tag == _BAD_HOST_ID:
            return INVALID_HELLO
        if tag == _BAD_HEARTBEAT_HOST_ID:
            return INVALID_HEARTBEAT
        if tag == _UNKNOWN_POOL:
            return UNKNOWN_POOL
        if tag == _HOST_BOUND:
            return HOST_BOUND
        if tag == _HOST_LIVE:
            return HOST_LIVE
        if tag == _HOST_LISTED:
            return HOST_LISTED
        if tag == _SHAPE_NOT_ACCEPTED:
            return SHAPE_NOT_ACCEPTED
        if tag == _HOST_CONTRACT:
            return HOST_CONTRACT
        if tag == _EXECUTION_MISMATCH:
            return EXECUTION_MISMATCH
        if tag == _POOL_FULL:
            return POOL_FULL
        if tag == _UNKNOWN_HOST:
            return UNKNOWN_HOST
        if tag == _STALE_EPOCH:
            return STALE_EPOCH
        if tag == _SESSION_MISMATCH:
            return SESSION_MISMATCH
        return SESSION_UNAVAILABLE

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == _INVALID:
            return self._invalid.value() == other._invalid.value()
        if self._tag == _BAD_HOST_ID or self._tag == _BAD_HEARTBEAT_HOST_ID:
            return self._id.value() == other._id.value()
        if self._tag == _SHAPE_NOT_ACCEPTED:
            return self._fault == other._fault
        if self._tag == _HOST_CONTRACT or self._tag == _EXECUTION_MISMATCH:
            return self._field == other._field
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the refusal's sentence, which repeats nothing the peer
        sent."""
        var tag = self._tag
        if tag == _INVALID:
            writer.write(self._invalid.value())
        elif tag == _BAD_HOST_ID or tag == _BAD_HEARTBEAT_HOST_ID:
            writer.write("the host id is not a valid host id")
        elif tag == _UNKNOWN_POOL:
            writer.write("the pool is not served here")
        elif tag == _HOST_BOUND:
            writer.write("the host id is bound to another credential or instance")
        elif tag == _HOST_LIVE:
            writer.write("the host id has a live session")
        elif tag == _HOST_LISTED:
            writer.write("the host id belongs to another source of hosts")
        elif tag == _SHAPE_NOT_ACCEPTED:
            writer.write(self._fault)
        elif tag == _HOST_CONTRACT:
            writer.write("the host contract is not met: the capability ", self._field, " is missing")
        elif tag == _EXECUTION_MISMATCH:
            writer.write("the host runs jobs in another mode than the pool's: the capability ", self._field)
        elif tag == _POOL_FULL:
            writer.write("the pool is full")
        elif tag == _UNKNOWN_HOST:
            writer.write("the host has no session")
        elif tag == _STALE_EPOCH:
            writer.write("the session epoch is not the current one")
        elif tag == _SESSION_MISMATCH:
            writer.write("the heartbeat does not carry the session secret")
        else:
            writer.write("no session secret could be made")
