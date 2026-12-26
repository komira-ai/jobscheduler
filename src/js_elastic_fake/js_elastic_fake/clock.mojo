# =============================================================================
# clock.mojo: the fake cloud's clock: a number the test moves.
#
# The port of `crates/js-elastic-fake/src/clock.rs`. Rust's `Duration` is a
# count of milliseconds (`UInt64`) here, so Rust's `millis` helper is not
# needed.
# =============================================================================

from std.memory import ArcPointer


struct FakeClock(Copyable, Movable):
    """A clock that moves only when told to. Copies share one time, so the
    test and the fake cloud read the same instant. The cloud keeps its bill
    from this clock and from nothing else: it never reads the system clock."""

    # The time now, in milliseconds, shared by every copy.
    var _t: ArcPointer[UInt64]

    def __init__(out self, start_ms: UInt64):
        """A clock that reads `start_ms` milliseconds."""
        self._t = ArcPointer[UInt64](start_ms)

    def now_ms(self) -> UInt64:
        """The time now, in milliseconds."""
        return self._t[]

    def advance(self, by_ms: UInt64):
        """Moves the clock forward by `by_ms` milliseconds. Past its largest
        value it wraps, as Rust's `fetch_add` on the clock's `AtomicU64`
        does."""
        self._t[] = self._t[] + by_ms
