# =============================================================================
# complete.mojo: when the shell vouches for the registry's view of its hosts.
#
# The port of crates/js-lease-server/src/scaler/complete.rs. The registry is not
# persisted: after a restart it holds the hosts that were tainted or cordoned
# (waiting for a hello) and the hosts that have said hello since. A machine the
# scaler launched is absent until its agent says hello again, and the step must not
# read that absence as "gone". The view is complete when every host that can be
# known has had its chance to announce itself:
#
#     complete = uptime >= REGISTRY_FLOOR
#                && (every host of the roster has been heard since start
#                    || uptime >= REGISTRY_QUIET)
#
# The roster is the scaler's records in `Booting`, `Registered` or `Draining`. A
# host is heard when a tick saw it `Live`. Once the view is complete it stays
# complete until the process ends: a machine launched later is not the restart's to
# wait for.
#
# Uptime is counted from the gate's start and counted again from the moment the
# listeners are bound (`bound`), so the time the server spends in startup is not
# part of it. It is the sum of the forward steps of the injected clock between two
# observations, never the difference of two readings: a clock that steps back adds
# nothing and does not stretch the uptime of a process that has already counted it.
#
# A forward leap of the wall clock (an NTP or RTC correction at boot, which is when a
# server restarts) must not complete the view at once. In production the server
# gives `bound` a cap of twice its tick interval, and no observation adds more than
# that. A tick that stalls longer than the cap counts as the cap, which only delays
# the verdict. Tests that jump the clock on purpose pass no cap.
# =============================================================================

from js_config.joined import DEFAULT_GRACE_MS
from js_config.numbers import DEFAULT_HELLO_BURST, DEFAULT_HELLO_INTERVAL_MS
from js_scaler import MINUTE_NS, Millis, NS_PER_MS, Phase, Records, set_contains, set_insert
from js_wire.defaults import RETRY_AFTER_CAP_MS

# How long a machine the herd has just launched takes to open its connection, in
# milliseconds: the time the agents of a restarted fleet spend dialling in.
comptime CONNECT_MS: UInt64 = 25_000

# How many agents a restart of the fleet is taken to bring back at once.
comptime HERD: UInt64 = 200


def hello_drain_ms(herd: UInt64, burst: UInt32, interval_ns: UInt64) -> UInt64:
    """How long, in milliseconds, the hello limiter takes to let `herd` agents in
    when it lets `burst` in at once and one more every `interval_ns`."""
    var rest = herd - UInt64(burst) if herd > UInt64(burst) else UInt64(0)
    return rest * (interval_ns // NS_PER_MS)


# The least uptime, in nanoseconds, before the view can be complete: the longest a
# host is told to wait before it calls again, the grace of a joined host, the time
# to connect, and the time the limiter takes to let a herd in.
comptime REGISTRY_FLOOR_NS: UInt64 = (
    RETRY_AFTER_CAP_MS
    + DEFAULT_GRACE_MS
    + CONNECT_MS
    + hello_drain_ms(HERD, DEFAULT_HELLO_BURST, DEFAULT_HELLO_INTERVAL_MS * NS_PER_MS)
) * NS_PER_MS

# The uptime, in nanoseconds, after which the view is complete whoever has not been
# heard: ten minutes.
comptime REGISTRY_QUIET_NS: UInt64 = 10 * MINUTE_NS


struct Gate(Copyable, Movable):
    """Whether the registry's view of its hosts is complete (the module docs)."""

    var _last: Millis
    var _uptime_ns: UInt64
    var _cap_ns: Optional[UInt64]
    var _heard: List[String]
    var _done: Bool

    def __init__(out self, last: Millis):
        self._last = last
        self._uptime_ns = 0
        self._cap_ns = None
        self._heard = List[String]()
        self._done = False

    @staticmethod
    def starting(now: Millis) -> Self:
        """A gate that starts counting at `now`."""
        return Self(now)

    def bound(mut self, now: Millis, cap_ns: Optional[UInt64]):
        """Counts the uptime again from `now`, the moment the listeners are bound;
        `cap_ns` limits what one observation adds."""
        self._last = now
        self._uptime_ns = 0
        self._cap_ns = cap_ns

    def observe(mut self, now: Millis, records: Records, live: List[String]) -> Bool:
        """Counts the time since the last observation, notes the hosts of `live` as
        heard, and answers whether the view is complete."""
        var forward = now.since(self._last)
        if self._cap_ns and self._cap_ns.value() < forward:
            forward = self._cap_ns.value()
        self._uptime_ns += forward
        self._last = now
        for ref name in live:
            _ = set_insert(self._heard, name.copy())
        var all_heard = True
        for ref record in records.instances:
            var ours = (
                record.phase == Phase.Booting
                or record.phase == Phase.Registered
                or record.phase == Phase.Draining
            )
            if ours and not set_contains(self._heard, record.name):
                all_heard = False
                break
        if self._uptime_ns >= REGISTRY_FLOOR_NS and (all_heard or self._uptime_ns >= REGISTRY_QUIET_NS):
            self._done = True
        return self._done
