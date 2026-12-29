# =============================================================================
# whole.mojo: what the registry keeps of a failed prepare of a whole-host job:
# why a prepare failed and what each reason does to the host, the exclusion a
# failure earns its host, and the taint of `host-unsafe`.
#
# The port of crates/js-registry/src/whole/reasons.rs and
# crates/js-registry/src/whole/requests.rs.
#
# Differences from Rust:
#   - Rust's `ROWS[reason as usize]` reads the table by the reason's position.
#     `RefusalReason` has no position here, so the table is a list of
#     (reason, row) pairs and `Cause.row` finds the pair whose reason is equal;
#     the test of the table checks that each reason finds its own row.
#   - `Exclusion` is one struct with a tag and a time; `Until` orders before
#     `ForLife`, and two `Until` by their time, as Rust's derived order does.
# =============================================================================

from js_types import Timestamp
from js_wire import RefusalReason, Taint

comptime _EXCLUDE_FOR_BACKOFF: UInt8 = 0
comptime _EXCLUDE_FOR_LIFE: UInt8 = 1
comptime _TAINT: UInt8 = 2


@fieldwise_init
struct HostEffect(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """What a failed prepare does to the host."""

    var _v: UInt8

    # The host is excluded from whole-host work until a backoff ends.
    comptime ExcludeForBackoff = HostEffect(_v=_EXCLUDE_FOR_BACKOFF)
    # The host is excluded from whole-host work for good.
    comptime ExcludeForLife = HostEffect(_v=_EXCLUDE_FOR_LIFE)
    # The host is tainted.
    comptime Taint = HostEffect(_v=_TAINT)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


@fieldwise_init
struct RequestEffect(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """What a failed prepare does to the request that asked for it."""

    var _v: UInt8

    # The request goes back to the queue.
    comptime Requeue = RequestEffect(_v=0)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


@fieldwise_init
struct Row(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """What a reason does: to the host, and to the request."""

    # What the host gets.
    var host: HostEffect
    # What the request gets.
    var request: RequestEffect

    def __eq__(self, other: Self) -> Bool:
        return self.host == other.host and self.request == other.request

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _backoff() -> Row:
    return Row(HostEffect.ExcludeForBackoff, RequestEffect.Requeue)


@fieldwise_init
struct RowOf(Copyable, Movable):
    """One row of the table of reasons: the reason and what it does."""

    # The reason a host refused a prepare.
    var reason: RefusalReason
    # What it does.
    var row: Row


def rows() -> List[RowOf]:
    """The table of reasons, one row for each reason a host may refuse a
    prepare for."""
    var out = List[RowOf]()
    out.append(RowOf(RefusalReason.NotQuiet, _backoff()))
    out.append(RowOf(RefusalReason.NoiseOverBound, _backoff()))
    out.append(RowOf(RefusalReason.SetupFailed, _backoff()))
    out.append(RowOf(RefusalReason.HostUnsafe, Row(HostEffect.Taint, RequestEffect.Requeue)))
    out.append(RowOf(RefusalReason.Unsupported, Row(HostEffect.ExcludeForLife, RequestEffect.Requeue)))
    return out^


struct Cause(Copyable, Movable, Equatable):
    """Why a prepare failed: the host refused it for a reason, or it timed
    out."""

    # Whether the host refused (true) or the prepare timed out (false).
    var _refused: Bool
    # The reason of a refusal.
    var _reason: RefusalReason

    def __init__(out self, *, _refused: Bool, _reason: RefusalReason):
        self._refused = _refused
        self._reason = _reason

    @staticmethod
    def Refused(reason: RefusalReason) -> Self:
        """The host refused the prepare, for `reason`."""
        return Self(_refused=True, _reason=reason)

    @staticmethod
    def Timeout() -> Self:
        """The prepare ran out of time."""
        return Self(_refused=False, _reason=RefusalReason.SetupFailed)

    def row(self) -> Row:
        """What the cause does: a timeout acts as `SetupFailed`."""
        var table = rows()
        for entry in table:
            if entry.reason == self._reason:
                return entry.row
        return _backoff()  # cov: unreachable every reason is in the table

    def __eq__(self, other: Self) -> Bool:
        return self._refused == other._refused and self._reason == other._reason

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


comptime _UNTIL: UInt8 = 0
comptime _FOR_LIFE: UInt8 = 1


struct Exclusion(ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable):
    """How long a host is excluded from whole-host work after a failed
    prepare. `Until` orders before `ForLife`, and two `Until` by their
    time."""

    var _tag: UInt8
    var _until: Timestamp

    def __init__(out self, *, _tag: UInt8, _until: Timestamp):
        self._tag = _tag
        self._until = _until

    @staticmethod
    def Until(end: Timestamp) -> Self:
        """Excluded until `end`."""
        return Self(_tag=_UNTIL, _until=end)

    @staticmethod
    def ForLife() -> Self:
        """Excluded for good."""
        return Self(_tag=_FOR_LIFE, _until=Timestamp.from_millis(0))

    def until(self) -> Optional[Timestamp]:
        """When the exclusion ends, for `Until`; none for `ForLife`."""
        if self._tag == _UNTIL:
            return Optional[Timestamp](self._until)
        return Optional[Timestamp]()

    def is_for_life(self) -> Bool:
        """Whether this is `ForLife`."""
        return self._tag == _FOR_LIFE

    def _cmp(self, other: Self) -> Int:
        if self._tag != other._tag:
            if self._tag < other._tag:
                return -1
            return 1
        if self._tag == _FOR_LIFE:
            return 0
        if self._until < other._until:
            return -1
        if other._until < self._until:
            return 1
        return 0

    def __eq__(self, other: Self) -> Bool:
        return self._cmp(other) == 0

    def __ne__(self, other: Self) -> Bool:
        return self._cmp(other) != 0

    def __lt__(self, other: Self) -> Bool:
        return self._cmp(other) < 0

    def __le__(self, other: Self) -> Bool:
        return self._cmp(other) <= 0

    def __gt__(self, other: Self) -> Bool:
        return self._cmp(other) > 0

    def __ge__(self, other: Self) -> Bool:
        return self._cmp(other) >= 0

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Until(<millis>)` or `ForLife`."""
        if self._tag == _UNTIL:
            writer.write("Until(", self._until.millis(), ")")
        else:
            writer.write("ForLife")


def _exclusion(cause: Cause, backoff_end: Timestamp) -> Optional[Exclusion]:
    var effect = cause.row().host
    if effect == HostEffect.ExcludeForBackoff:
        return Optional[Exclusion](Exclusion.Until(backoff_end))
    if effect == HostEffect.ExcludeForLife:
        return Optional[Exclusion](Exclusion.ForLife())
    return Optional[Exclusion]()


def prepare_exclusion(refused: Optional[RefusalReason], backoff_end: Timestamp) -> Optional[Exclusion]:
    """The exclusion a failed prepare earns its host: `refused` is the reason
    the host refused for, or none when the prepare timed out. A backoff reason
    excludes the host until `backoff_end`, `Unsupported` for good and
    `HostUnsafe` not at all (it taints the host instead)."""
    if refused:
        return _exclusion(Cause.Refused(refused.value()), backoff_end)
    return _exclusion(Cause.Timeout(), backoff_end)


def prepare_taint() -> Taint:
    """The taint of a host that refused a prepare as `host-unsafe`: the reason
    `host-unsafe`, no run and no check."""
    return Taint(String(RefusalReason.HostUnsafe.name()), Optional[String](), Optional[String]())
