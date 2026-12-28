# =============================================================================
# backfill.mojo: backfill on a held worker: which later work may be placed on
# a worker held for a large request (a whole-machine mark, an action that owns
# its worker, a blocked head) while the worker empties for it.
#
# The port of crates/js-sched/src/backfill.rs.
#
# A held worker has a start time: when the request it is held for is
# expected to start there (for a whole-machine mark or an owner action, the
# end of the worker's tail; for a blocked head, the first instant its charge
# fits, `start_time` of `admission.head`). Work after the request in queue
# order is placed there only if its own end, plus the margin kept spare
# (`Backfill.with_margin`, `Backfill.DEFAULT_MARGIN_NS` unless set), is no
# later than that start (`fits_in_tail` of `js_whole.cost`). Work whose end is
# not known never is, nor is any work on a worker whose start time is not
# known.
#
# The end of work is its start plus its duration: the P90 of its key's wall
# minutes (the raw P90 the tail reads, not the charge's expected life, which
# adds `expected_life_delta_minutes`) cut to its max wall time, else the max
# wall time. It counts only when the max wall time is enforced: something
# ends the work at that bound without the scheduler's help
# (`Backfill.enforced`). A bound above the ceiling is taken as no bound, and
# work with no bound has no end.
#
# The same setting gives the scheduler two readings of a lease's end outside
# backfill. A lease at or past its end is read as ending the margin from now,
# the time for whatever enforces its bound to end it. And with bounds
# enforced, a lease with neither an estimate nor a bound counts, for the order
# in which workers are picked to drain, as ending at its start plus the
# ceiling (`Backfill.ceiling_ms`); its worker's start time stays unknown, so
# nothing backfills there.
#
# Differences from the Rust code:
# - A Rust `Duration` is `UInt64` nanoseconds, as everywhere in this package:
#   the ceiling, the margin and a max wall time. Their milliseconds truncate
#   as `Duration::as_millis` does. The longest is `UInt64.MAX` nanoseconds
#   (about 584 years), whose milliseconds fit a `UInt64`, so the saturation
#   Rust applies to a `Duration` past `u64::MAX` milliseconds has no case
#   here: the ceiling of `enforced(UInt64.MAX)`, the most a caller can pass
#   for "no ceiling", is `UInt64.MAX // 1_000_000` milliseconds.
# - Rust's `ask` and `duration` take the P90 as a closure, read only when the
#   bound counts. Here they take the P90 as a value; the answer does not
#   depend on it when the bound does not count, as in Rust.
# - `Ask`, `kept`, `margin_ms`, `ceiling_ms`, `ask` and `duration`,
#   crate-private in Rust, are public here: Mojo has no crate privacy, and the
#   scheduler of a later step calls them.
# =============================================================================

from js_whole.cost import DEFAULT_BACKFILL_MARGIN_MS, fits_in_tail

# A millisecond, in nanoseconds.
comptime _NS_PER_MS: UInt64 = 1_000_000
# A minute, in milliseconds.
comptime _MS_PER_MIN: UInt64 = 60_000


struct Backfill(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """Whether work may be placed on a held worker before the request it is
    held for starts there, and the margin kept. The default places none (no
    bound is known to be enforced) and keeps `Backfill.DEFAULT_MARGIN_NS`."""

    # Whether the max wall time of every operation is enforced by the
    # executor.
    var _bounds_enforced: Bool
    # The longest max wall time trusted, in nanoseconds; a longer one is taken
    # as no bound.
    var _ceiling_ns: UInt64
    # What backfill keeps spare before a start, and how long a lease at or
    # past its end is read as still running, in nanoseconds.
    var _margin_ns: UInt64

    # The margin a setting keeps unless `with_margin` gives another, in
    # nanoseconds: one minute (`DEFAULT_BACKFILL_MARGIN_MS` of
    # `js_whole.cost`).
    comptime DEFAULT_MARGIN_NS: UInt64 = DEFAULT_BACKFILL_MARGIN_MS * _NS_PER_MS

    def __init__(
        out self,
        *,
        _bounds_enforced: Bool,
        _ceiling_ns: UInt64,
        _margin_ns: UInt64,
    ):
        self._bounds_enforced = _bounds_enforced
        self._ceiling_ns = _ceiling_ns
        self._margin_ns = _margin_ns

    @staticmethod
    def default() -> Self:
        """Backfill off: no bound is known to be enforced, so no work counts
        as ending; the default margin."""
        return Self(
            _bounds_enforced=False,
            _ceiling_ns=0,
            _margin_ns=Self.DEFAULT_MARGIN_NS,
        )

    @staticmethod
    def enforced(ceiling_ns: UInt64) -> Self:
        """Backfill on: the executor ends every operation at its max wall
        time, for a max wall time no longer than `ceiling_ns`, with the
        default margin. Pass the ceiling the executor enforces (the lease
        server: the most a job's wall limit may be), or `UInt64.MAX` when it
        enforces none. A max wall time above `ceiling_ns` is taken as none, so
        that work never backfills."""
        return Self(
            _bounds_enforced=True,
            _ceiling_ns=ceiling_ns,
            _margin_ns=Self.DEFAULT_MARGIN_NS,
        )

    def with_margin(self, margin_ns: UInt64) -> Self:
        """This setting with `margin_ns` kept spare: backfilled work ends at
        least `margin_ns` before the start of the request its worker is held
        for, and a lease at or past its end is read as ending `margin_ns` from
        now. Bounds stay enforced or not as they were."""
        return Self(
            _bounds_enforced=self._bounds_enforced,
            _ceiling_ns=self._ceiling_ns,
            _margin_ns=margin_ns,
        )

    def margin_ms(self) -> UInt64:
        """The margin in milliseconds."""
        return self._margin_ns // _NS_PER_MS

    def ceiling_ms(self) -> Optional[UInt64]:
        """The ceiling in milliseconds when bounds are enforced: no lease runs
        longer, so one whose end is not known still ends by its start plus
        this. None when bounds are not enforced: such a lease's end stays
        unknown."""
        if not self._bounds_enforced:
            return Optional[UInt64]()
        return Optional[UInt64](self._ceiling_ns // _NS_PER_MS)

    def ask(
        self, max_wall_ns: Optional[UInt64], p90_minutes: Optional[UInt32]
    ) -> Ask:
        """What work bounded by `max_wall_ns` and estimated at `p90_minutes`
        (of its key's wall minutes) brings to the backfill check: how long it
        counts, in milliseconds (`duration`), and this setting's margin."""
        return Ask(
            duration=self.duration(max_wall_ns, p90_minutes),
            margin_ms=self.margin_ms(),
        )

    def duration(
        self, max_wall_ns: Optional[UInt64], p90_minutes: Optional[UInt32]
    ) -> Optional[UInt64]:
        """How long work counts for backfill, in milliseconds: the estimate
        cut to the bound, else the bound. None, which never fits, when bounds
        are not enforced, the work has no bound, or its bound is above the
        ceiling, whatever the estimate."""
        if not max_wall_ns:
            return Optional[UInt64]()
        var wall = max_wall_ns.value()
        if not self._bounds_enforced or wall > self._ceiling_ns:
            return Optional[UInt64]()
        var bound = wall // _NS_PER_MS
        if not p90_minutes:
            return Optional[UInt64](bound)
        var estimate = UInt64(p90_minutes.value()) * _MS_PER_MIN
        return Optional[UInt64](min(estimate, bound))

    def __eq__(self, other: Self) -> Bool:
        return (
            self._bounds_enforced == other._bounds_enforced
            and self._ceiling_ns == other._ceiling_ns
            and self._margin_ns == other._margin_ns
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Ask(Copyable, Movable, Equatable):
    """What one request brings to the backfill check (`Backfill.ask`)."""

    # How long it counts, in milliseconds; None never fits.
    var duration: Optional[UInt64]
    # What it keeps spare before a start, in milliseconds.
    var margin_ms: UInt64

    def fits(self, now: UInt64, start: Optional[UInt64]) -> Bool:
        """Whether the work may start at `now` on a worker held until
        `start`: it ends, with the margin to spare, no later than `start`.
        Fails closed when either is unknown, for a start already past, and
        when the end with the margin is past the end of time."""
        return fits_in_tail(now, self.duration, start, self.margin_ms)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.duration == other.duration
            and self.margin_ms == other.margin_ms
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def kept(before: Optional[UInt64], now: Optional[UInt64]) -> Optional[UInt64]:
    """The start time a hold keeps when it is made again on the worker it held
    last round: the earlier of the two known ones, so work placed since cannot
    move it later. A start known before and unknown now stays; one unknown
    before takes the new one."""
    if before and now:
        return Optional[UInt64](min(before.value(), now.value()))
    if before:
        return before
    return now
