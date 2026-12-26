# =============================================================================
# start.mojo: the start of one attempt: `StartSpec`, a request already checked
# against the start contract, and `RefusalCode`, why a start was refused.
#
# The port of `js_types::start` (crates/js-types/src/start.rs).
#
# `RefusalCode` is a unit enum: a struct with one private byte and a constant
# per variant, ordered by declaration, written as its variant name (Rust's
# `Debug`); `as_str` is the constant string a wire answers. The Rust `From<
# RequestError> for RefusalCode` is `RefusalCode.from_request_error`. The Rust
# `StartSpec::new` returns `Result<Self, RefusalCode>`; here it raises the
# `RefusalCode`. The `#[non_exhaustive]` marker has no counterpart.
# =============================================================================

from .class_ import ResourceClass
from .ids import LeaseId, RequestId
from .labels import Labels
from .job import Request, RequestError


struct RefusalCode(
    ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable
):
    """A plain, constant code for a refusal. No central code table exists
    beyond this enum; a pool may add a code and may never remove a
    start-contract one."""

    var _v: UInt8

    def __init__(out self, v: UInt8):
        self._v = v

    # Start contract: the maximum wall time was zero.
    comptime WallTimeNotPositive = RefusalCode(0)
    # Start contract: a caller label was under the reserved prefix.
    comptime ReservedLabel = RefusalCode(1)
    # Start contract: a label key or value was malformed.
    comptime InvalidLabel = RefusalCode(2)
    # Start contract: the class is not one the pool serves.
    comptime UnknownClass = RefusalCode(3)
    # The request is below its class's minimum.
    comptime BelowClassMinimum = RefusalCode(4)
    # The pool does not serve this class.
    comptime UnsupportedClass = RefusalCode(5)
    # No host of the pool could ever satisfy the request.
    comptime NoFit = RefusalCode(6)
    # A host would fit, but every fitting host is booked.
    comptime NoCapacity = RefusalCode(7)
    # The lease id was stopped, and a stopped lease id never starts again: the
    # start is a late or duplicate one and books nothing.
    comptime LeaseEnded = RefusalCode(8)
    # A whole-node request that no registered host could ever be given whole:
    # none is live, lost within retention or awaiting, untainted and of a
    # fitting shape. Waiting will not help, unlike `NoCapacity`.
    comptime NoCapableHost = RefusalCode(9)
    # A whole-node request that used up its tries to get a host ready: it will
    # not be placed again.
    comptime ExclusiveNotReady = RefusalCode(10)
    # A probe (`Request.probe_host`) the pool cannot place: it places no probe
    # at all (a registry with no placer to judge one).
    comptime ProbeUnsupported = RefusalCode(11)
    # A probe whose host the pool does not hold live.
    comptime ProbeHostUnknown = RefusalCode(12)
    # A probe whose host is not serving.
    comptime ProbeHostNotServing = RefusalCode(13)
    # A probe whose host is not cordoned: it takes ordinary work, and a probe
    # is only for a host kept from it.
    comptime ProbeHostNotCordoned = RefusalCode(14)
    # A probe whose host is being drained, or was.
    comptime ProbeHostDraining = RefusalCode(15)
    # A probe whose host cannot run its platform or its kind of lease.
    comptime ProbeHostMismatch = RefusalCode(16)
    # A probe larger than its host's whole bookable capacity.
    comptime ProbeHostTooSmall = RefusalCode(17)

    @staticmethod
    def START_CONTRACT() -> List[RefusalCode]:
        """The codes of the start-contract rules this slice models, one per
        rule that `StartSpec.new` refuses with a code of its own: wall time,
        reserved label, malformed label and unknown class. The conformance
        suite holds a check for each."""
        return [
            RefusalCode.WallTimeNotPositive,
            RefusalCode.ReservedLabel,
            RefusalCode.InvalidLabel,
            RefusalCode.UnknownClass,
        ]

    @staticmethod
    def from_request_error(err: RequestError) -> Self:
        """The code a request's refusal is answered with: the wall time, a
        reserved label, any other label fault, or (a `disk-gib` or `exec`
        that is not a requirement names no host) no fit."""
        if err.is_wall_time_not_positive():
            return Self.WallTimeNotPositive
        if err.is_label():
            if err.label.value().is_reserved():
                return Self.ReservedLabel
            return Self.InvalidLabel
        return Self.NoFit

    def as_str(self) -> StaticString:
        """The code as a constant string."""
        if self == Self.WallTimeNotPositive:
            return "wall-time-not-positive"
        if self == Self.ReservedLabel:
            return "reserved-label"
        if self == Self.InvalidLabel:
            return "invalid-label"
        if self == Self.UnknownClass:
            return "unknown-class"
        if self == Self.BelowClassMinimum:
            return "below-class-minimum"
        if self == Self.UnsupportedClass:
            return "unsupported-class"
        if self == Self.NoFit:
            return "no-fit"
        if self == Self.NoCapacity:
            return "no-capacity"
        if self == Self.LeaseEnded:
            return "lease-ended"
        if self == Self.NoCapableHost:
            return "no-capable-host"
        if self == Self.ExclusiveNotReady:
            return "exclusive-not-ready"
        if self == Self.ProbeUnsupported:
            return "probe-unsupported"
        if self == Self.ProbeHostUnknown:
            return "probe-host-unknown"
        if self == Self.ProbeHostNotServing:
            return "probe-host-not-serving"
        if self == Self.ProbeHostNotCordoned:
            return "probe-host-not-cordoned"
        if self == Self.ProbeHostDraining:
            return "probe-host-draining"
        if self == Self.ProbeHostMismatch:
            return "probe-host-mismatch"
        return "probe-host-too-small"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def __le__(self, other: Self) -> Bool:
        return self._v <= other._v

    def __gt__(self, other: Self) -> Bool:
        return self._v > other._v

    def __ge__(self, other: Self) -> Bool:
        return self._v >= other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant's name."""
        if self == Self.WallTimeNotPositive:
            writer.write("WallTimeNotPositive")
        elif self == Self.ReservedLabel:
            writer.write("ReservedLabel")
        elif self == Self.InvalidLabel:
            writer.write("InvalidLabel")
        elif self == Self.UnknownClass:
            writer.write("UnknownClass")
        elif self == Self.BelowClassMinimum:
            writer.write("BelowClassMinimum")
        elif self == Self.UnsupportedClass:
            writer.write("UnsupportedClass")
        elif self == Self.NoFit:
            writer.write("NoFit")
        elif self == Self.NoCapacity:
            writer.write("NoCapacity")
        elif self == Self.LeaseEnded:
            writer.write("LeaseEnded")
        elif self == Self.NoCapableHost:
            writer.write("NoCapableHost")
        elif self == Self.ExclusiveNotReady:
            writer.write("ExclusiveNotReady")
        elif self == Self.ProbeUnsupported:
            writer.write("ProbeUnsupported")
        elif self == Self.ProbeHostUnknown:
            writer.write("ProbeHostUnknown")
        elif self == Self.ProbeHostNotServing:
            writer.write("ProbeHostNotServing")
        elif self == Self.ProbeHostNotCordoned:
            writer.write("ProbeHostNotCordoned")
        elif self == Self.ProbeHostDraining:
            writer.write("ProbeHostDraining")
        elif self == Self.ProbeHostMismatch:
            writer.write("ProbeHostMismatch")
        else:
            writer.write("ProbeHostTooSmall")


def _validated(request: Request) raises RefusalCode -> Labels:
    """The labels of `request` once it passes the start contract's rules;
    otherwise the code of the rule it broke."""
    try:
        return request.validate()
    except e:
        raise RefusalCode.from_request_error(e)


struct StartSpec(Copyable, Movable, Equatable):
    """Everything a pool, or the placement engine, needs to start one
    attempt, already checked.

    The only constructor, `StartSpec.new`, runs the wall-time and
    reserved-label rules of the start contract of design 5.2 and the class
    checks, so a pool or the engine never sees a request that broke one of
    them. The fence and retry rules of 5.2 are not modelled yet."""

    var _lease: LeaseId
    var _class: ResourceClass
    var _request: Request
    var _labels: Labels
    var _request_id: Optional[RequestId]

    def __init__(
        out self,
        *,
        var _lease: LeaseId,
        var _class: ResourceClass,
        var _request: Request,
        var _labels: Labels,
        var _request_id: Optional[RequestId],
    ):
        self._lease = _lease^
        self._class = _class^
        self._request = _request^
        self._labels = _labels^
        self._request_id = _request_id^

    @staticmethod
    def new(
        lease: LeaseId, var request: Request, known: List[ResourceClass]
    ) raises RefusalCode -> Self:
        """Checks `request` against the start contract and the classes the
        pool serves, in this order: wall time positive, labels free of
        reserved keys and well formed, class known, class minimum met. The
        first failure is the code."""
        var labels = _validated(request)
        var found = Optional[ResourceClass]()
        for i in range(len(known)):
            if known[i].id() == request.class_:
                found = Optional[ResourceClass](known[i].copy())
                break
        if not found:
            raise RefusalCode.UnknownClass
        var resolved = found.take()
        try:
            resolved.check(request.resources)
        except:
            raise RefusalCode.BelowClassMinimum
        return Self(
            _lease=lease.copy(),
            _class=resolved^,
            _request=request^,
            _labels=labels^,
            _request_id=Optional[RequestId](),
        )

    def with_request_id(var self, id: RequestId) -> Self:
        """This spec carrying the id the consumer gave the request. A pool
        that queues reads it to tell a repeat of a request from a new one. A
        caller that keeps it with the request it was made for can find that
        request again from the id; a spec without one is unchanged."""
        self._request_id = Optional[RequestId](id.copy())
        return self^

    def request_id(self) -> Optional[RequestId]:
        """The consumer's id for the request, if it gave one."""
        return self._request_id.copy()

    def lease(self) -> LeaseId:
        """The lease this attempt runs under."""
        return self._lease.copy()

    def class_(self) -> ResourceClass:
        """The resolved class of the request."""
        return self._class.copy()

    def request(self) -> Request:
        """The request."""
        return self._request.copy()

    def labels(self) -> Labels:
        """The labels to write onto every billable resource of the attempt,
        the validation run label included."""
        return self._labels.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self._lease == other._lease
            and self._class == other._class
            and self._request == other._request
            and self._labels == other._labels
            and self._request_id == other._request_id
        )
