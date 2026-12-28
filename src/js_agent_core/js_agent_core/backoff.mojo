# =============================================================================
# backoff.mojo: how long to wait after a failed exchange with the server:
# doubling, capped, jittered, and never shorter than the wait the server asked
# for with `Retry-After` (within a bound).
#
# The port of crates/js-agent/src/backoff.rs. The ceiling of the first wait is
# `BASE_MS`; each failure before it doubles the ceiling, up to the cap
# (`CAP_MS` unless `Backoff.up_to` gave another). The wait is somewhere from
# half the ceiling to the ceiling, so a fleet that failed together does not
# return together, and a `Retry-After` raises it to that many seconds, at most
# `RETRY_AFTER_CAP_MS`. Times are whole milliseconds.
#
# komira's `retry` draws its jitter over the whole ceiling (or a band around
# it), not from half of it, so this keeps Rust's own rule.
# =============================================================================

from crypto.rng import system_entropy

from js_wire.defaults import RETRY_AFTER_CAP_MS


comptime BASE_MS: UInt64 = 1_000
"""The ceiling of the first wait."""
comptime CAP_MS: UInt64 = 4_000
"""The longest ceiling a run of failures reaches: well under the server's
grace (15 s by default), so a host whose requests fail for a while is back
within the grace once they work again."""
comptime _MAX_DOUBLINGS: UInt64 = 6


trait Jitter(Movable, Deinitable):
    """A source of randomness for the wait, so a test picks the number."""

    def up_to(mut self, max: UInt64) -> UInt64:
        """A number from 0 to `max`, both included."""
        ...


struct SystemJitter(Jitter, Copyable, Movable):
    """Randomness from the operating system. When it cannot be read the jitter
    is zero, which keeps the lower end of every wait."""

    def __init__(out self):
        pass

    def up_to(mut self, max: UInt64) -> UInt64:
        var bytes = List[UInt8](length=8, fill=0)
        try:
            system_entropy(Span(bytes))
        except:
            return 0
        var value: UInt64 = 0
        for i in range(8):
            value |= UInt64(bytes[i]) << UInt64(8 * i)
        return value % (max + 1) if max < UInt64.MAX else value % max


struct Backoff(Copyable, Movable):
    """The run of failures since the last success."""

    var _failures: UInt64
    var _cap_ms: UInt64

    def __init__(out self):
        """A backoff up to `CAP_MS`: the wait after a failed exchange with the
        server."""
        self._failures = 0
        self._cap_ms = CAP_MS

    @staticmethod
    def up_to(cap_ms: UInt64) -> Backoff:
        """A backoff whose ceiling stops at `cap_ms` instead of `CAP_MS`."""
        var backoff = Backoff()
        backoff._cap_ms = cap_ms
        return backoff^

    def reset(mut self):
        """A success: the next failure waits the shortest time again."""
        self._failures = 0

    def next[J: Jitter](mut self, mut jitter: J, retry_after_ms: Optional[UInt64]) -> UInt64:
        """The wait after one more failure, in milliseconds: from half the
        ceiling to the ceiling, raised to `retry_after_ms` (at most
        `RETRY_AFTER_CAP_MS`) when the server asked for one."""
        var doublings = min(self._failures, _MAX_DOUBLINGS)
        self._failures += 1
        var ceiling = min(BASE_MS << doublings, self._cap_ms)
        var half = ceiling // 2
        var spread = min(jitter.up_to(half), half)
        var asked: UInt64 = 0
        if retry_after_ms:
            asked = min(retry_after_ms.value(), RETRY_AFTER_CAP_MS)
        return max(half + spread, asked)
