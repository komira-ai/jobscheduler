# =============================================================================
# js_agent_service/limit.mojo -- the hello rate limit
# =============================================================================
#
# The port of crates/js-lease-server/src/agent_api/limit.rs and rate.rs: each
# credential (one per host, from its certificate) has a bucket of `burst`
# hellos, earning one back every `interval_ms`. A hello that finds its
# bucket empty is answered 429 `rate-limited` with a `Retry-After` of whole
# seconds, at least 1. Only the hello route is limited, and any hello counts,
# whatever its body; another host's hellos are not held.
#
# A bucket is made full when its credential is first seen, and a bucket that
# has earned back to full is forgotten at the next hello, as Rust's `retain`
# does: the table holds only the credentials that said a hello within the
# last `burst` intervals.
#
# Time is the clock's, in milliseconds; a test moves a `ManualClock`.
# =============================================================================

from std.memory import ArcPointer

from clock import Clock
from js_config.config import HelloLimit
from js_registry import Credential
from sync import SpinMutex


comptime _NS_PER_MS = UInt64(1_000_000)


struct _Bucket(Copyable, Movable):
    """The hellos one credential has left, and when it last earned one."""

    var who: String  # the credential's hex digest
    var available: UInt64
    var since: UInt64  # milliseconds on the clock

    def __init__(out self, var who: String, available: UInt64, since: UInt64):
        self.who = who^
        self.available = available
        self.since = since


def _earned(since: UInt64, now: UInt64, interval: UInt64) -> UInt64:
    if now <= since:
        return 0
    return (now - since) // interval


def _refilled(bucket: _Bucket, now: UInt64, burst: UInt64, interval: UInt64) -> UInt64:
    var earned = _earned(bucket.since, now, interval)
    var sum = UInt64.MAX if earned > UInt64.MAX - bucket.available else bucket.available + earned
    return min(sum, burst)


def _take(mut bucket: _Bucket, now: UInt64, burst: UInt64, interval: UInt64) -> Optional[UInt64]:
    """Takes one hello from `bucket` at `now`: none when there was one, else
    the wait in milliseconds until there is (at least 1)."""
    var earned = _earned(bucket.since, now, interval)
    var refilled = _refilled(bucket, now, burst, interval)
    if refilled == burst:
        bucket.since = max(now, bucket.since)
    else:
        bucket.since = bucket.since + earned * interval
    if refilled >= 1:
        bucket.available = refilled - 1
        return None
    bucket.available = 0
    var gone = now - bucket.since if now > bucket.since else UInt64(0)
    var left = interval - gone if interval > gone else UInt64(0)
    return max(UInt64(1), left)


struct _Limits[C: Clock & Copyable](Movable):
    var burst: UInt64
    var interval: UInt64
    var clock: Self.C
    var mutex: SpinMutex
    var buckets: List[_Bucket]

    def __init__(out self, burst: UInt64, interval: UInt64, var clock: Self.C):
        self.burst = burst
        self.interval = interval
        self.clock = clock^
        self.mutex = SpinMutex()
        self.buckets = List[_Bucket]()


struct HelloLimiter[C: Clock & Copyable](Copyable, Movable):
    """The hello rate limit, on the clock `C`. Copies share one table."""

    var _shared: ArcPointer[_Limits[Self.C]]

    def __init__(out self, limit: HelloLimit, var clock: Self.C):
        """A limiter of `limit`'s burst and interval (an interval of 0 counts
        as 1 ms), reading `clock`."""
        var interval = max(UInt64(1), limit.interval_ms)
        self._shared = ArcPointer[_Limits[Self.C]](_Limits[Self.C](UInt64(limit.burst), interval, clock^))

    def admit(self, who: Credential) -> Optional[UInt64]:
        """Takes one hello of `who`: none when it is admitted, else the wait
        in milliseconds before the next one would be."""
        ref cell = self._shared[]
        var now = cell.clock.now_ns() // _NS_PER_MS
        var key = who.to_hex()
        cell.mutex.lock()
        var at = -1
        for i in range(len(cell.buckets)):
            if cell.buckets[i].who == key:
                at = i
        if at < 0:
            cell.buckets.append(_Bucket(key^, cell.burst, now))
            at = len(cell.buckets) - 1
        var wait = _take(cell.buckets[at], now, cell.burst, cell.interval)
        # Forget the other buckets that earned back to full: the next hello
        # of theirs starts a full bucket, which is the same.
        var kept = List[_Bucket]()
        for i in range(len(cell.buckets)):
            if i == at or _refilled(cell.buckets[i], now, cell.burst, cell.interval) < cell.burst:
                kept.append(cell.buckets[i].copy())
        cell.buckets = kept^
        cell.mutex.unlock()
        return wait

    def held(self) -> Int:
        """How many credentials the table holds a bucket for."""
        ref cell = self._shared[]
        cell.mutex.lock()
        var n = len(cell.buckets)
        cell.mutex.unlock()
        return n


def retry_after(wait_ms: UInt64) -> UInt64:
    """The `Retry-After` of a wait: whole seconds, rounded up, at least 1."""
    var secs = wait_ms // 1000
    if wait_ms % 1000 != 0:
        secs += 1
    return max(UInt64(1), secs)
