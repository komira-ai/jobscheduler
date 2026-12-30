# =============================================================================
# watcher.mojo: the watcher: one tick compares the cloud with the lease
# server's own account of itself and says what is wrong through an alert sink.
#
# The port of crates/js-watch/src/watcher.rs. It holds a `CloudView` (reads), a
# `StatusSource` (reads) and an `AlertSink`, and nothing that spends: it has no
# handle to make or end anything, so it only counts and reports. Time is an
# input of `Watcher.tick` (nanoseconds from an origin that never goes back), so
# a test moves it by hand.
#
# What differs from the Rust crate: komira has no detached thread, so the
# alerts a tick queues are delivered by the caller's thread: `flush` sends what
# is queued, and `drive` calls it after each tick, before the pause. A sink
# that hangs holds up the loop by `DELIVERY_LIMIT_NS` an alert, at most the 64
# the queue holds.
# =============================================================================

import log
from log import ArgI64
from js_alert import AlertSink, Notifier
from js_types import TextMap

from ._money import dollars
from .status import Machine, Status, StatusSource, same_tick
from .view import CloudView, Seen, Stray

# The most alerts waiting for the sink; beyond it the oldest is dropped and
# counted.
comptime _ALERT_QUEUE: Int = 64
comptime _NS: UInt64 = 1_000_000_000


@fieldwise_init
struct Settings(Copyable, Movable, Equatable):
    """How the watcher judges what it reads. Times are nanoseconds."""

    var stale_after_ns: UInt64
    """How long the server's tick time may stay the same (or the page stay
    unreadable) before the heartbeat alarm."""
    var confirm_ticks: Int
    """How many ticks in a row an instance must be unexplained before it is
    reported: a launch shows in the provider's list a moment before the
    server's records show it."""
    var sweep_every_ns: UInt64
    """The time between two sweeps for leftovers."""
    var repeat_after_ns: UInt64
    """How often an alert that keeps holding is sent again."""

    def __eq__(self, other: Self) -> Bool:
        """Whether both hold the same settings."""
        return (
            self.stale_after_ns == other.stale_after_ns
            and self.confirm_ticks == other.confirm_ticks
            and self.sweep_every_ns == other.sweep_every_ns
            and self.repeat_after_ns == other.repeat_after_ns
        )

    def __ne__(self, other: Self) -> Bool:
        """Whether the settings differ."""
        return not (self == other)


@fieldwise_init
struct Report(Copyable, Movable, Equatable):
    """What one tick found, for the log and for tests."""

    var instances: Int
    """The scheduler's instances the cloud lists."""
    var unexplained: Int
    """Of those, the ones the server's status does not show, for long enough
    to report."""
    var strays: Int
    """The leftovers the last sweep found."""
    var alerts: Int
    """The alerts that hold now."""

    def __eq__(self, other: Self) -> Bool:
        """Whether both reports are the same."""
        return (
            self.instances == other.instances
            and self.unexplained == other.unexplained
            and self.strays == other.strays
            and self.alerts == other.alerts
        )

    def __ne__(self, other: Self) -> Bool:
        """Whether the reports differ."""
        return not (self == other)


trait TickClock:
    """Where `Watcher.drive` reads the time of each tick."""

    def now_ns(mut self) -> UInt64:
        """The time now, in nanoseconds from an origin that never goes back."""
        ...


trait Pause:
    """How `Watcher.drive` waits between two ticks."""

    def pause(mut self) -> Bool:
        """Waits, then says whether to go on with another tick."""
        ...


struct _Heartbeat(Copyable, Movable):
    """What the watcher has seen of one pool's heartbeat."""

    var pool: String
    # The last tick time the server showed.
    var tick_ms: Optional[UInt64]
    # When the watcher first saw that value (or first saw the pool).
    var since: UInt64
    # Whether the pool has ever shown a tick time in this watcher's life.
    var ever: Bool

    def __init__(out self, pool: String, tick_ms: Optional[UInt64], since: UInt64):
        self.pool = pool.copy()
        self.tick_ms = tick_ms
        self.since = since
        self.ever = False


struct _Count(Copyable, Movable):
    """For an instance the status does not show, in how many ticks in a row."""

    var id: String
    var ticks: Int

    def __init__(out self, id: String, ticks: Int):
        self.id = id.copy()
        self.ticks = ticks


def _since(now: UInt64, then: UInt64) -> UInt64:
    """`now - then`, nothing when `then` is later."""
    return now - then if now > then else 0


struct Watcher[C: CloudView, S: StatusSource, K: AlertSink & Movable & Deinitable](Movable):
    """The watcher."""

    var _cloud: Self.C
    var _status: Self.S
    var _sink: Self.K
    var _notifier: Notifier
    var _settings: Settings
    # The last time the status page was read, or the watcher's start before
    # any read.
    var _readable_at: Optional[UInt64]
    var _beats: List[_Heartbeat]
    # The machines the server showed on the last read that worked.
    var _expected: Optional[List[Machine]]
    var _unexplained: List[_Count]
    # The leftovers of the last sweep that worked, as alerts by key.
    var _strays: TextMap
    # Why the last sweep failed, when it did.
    var _sweep_failed: Optional[String]
    var _swept_at: Optional[UInt64]

    def __init__(out self, var cloud: Self.C, var status: Self.S, var sink: Self.K, settings: Settings):
        """A watcher that reads `cloud` and `status` and alerts through
        `sink`."""
        self._cloud = cloud^
        self._status = status^
        self._sink = sink^
        self._notifier = Notifier(settings.repeat_after_ns, _ALERT_QUEUE)
        self._settings = settings.copy()
        self._readable_at = None
        self._beats = List[_Heartbeat]()
        self._expected = None
        self._unexplained = List[_Count]()
        self._strays = TextMap()
        self._sweep_failed = None
        self._swept_at = None

    def tick(mut self, now: UInt64) -> Report:
        """One look at the world at time `now` (nanoseconds from any origin
        that never goes back). The alerts that hold are queued; `flush` sends
        them."""
        var found = TextMap()
        self._heartbeat(now, found)
        var instances = self._compare(found)
        self._sweep(now, found)
        var unexplained = 0
        for ref count in self._unexplained:
            if count.ticks >= self._settings.confirm_ticks:
                unexplained += 1
        var report = Report(instances, unexplained, len(self._strays), len(found))
        self._notifier.observe(now, found)
        return report^

    def flush(mut self):
        """Sends every alert the ticks queued to the sink, on the caller's
        thread, and returns when each has been answered."""
        _ = self._notifier.deliver_all(self._sink)

    def drive[T: TickClock, P: Pause](mut self, mut clock: T, mut pause: P):
        """Runs ticks until `pause` says to go no further: `clock` gives each
        tick's time, the alerts of the tick are sent, and `pause` waits and
        returns whether to go on."""
        while True:
            var report = self.tick(clock.now_ns())
            self.flush()
            log.info["watch tick instances={} unexplained={} strays={} alerts={}", "js_watch"](
                ArgI64(Int64(report.instances)),
                ArgI64(Int64(report.unexplained)),
                ArgI64(Int64(report.strays)),
                ArgI64(Int64(report.alerts)),
            )
            if not pause.pause():
                break

    def _heartbeat(mut self, now: UInt64, mut found: TextMap):
        """Alerts when the status page has not been readable for
        `stale_after`, and for each pool whose tick time has not changed for
        `stale_after`: one wedged pool alarms whatever the others do."""
        if not self._readable_at:
            self._readable_at = Optional[UInt64](now)
        var readable_at = self._readable_at.value()
        var read = Optional[Status]()
        var why = String()
        try:
            read = Optional[Status](self._status.read())
        except e:
            why = String(e)
        if not read:
            var silent = _since(now, readable_at)
            if silent >= self._settings.stale_after_ns:
                _ = found.insert(
                    "heartbeat",
                    String(
                        "the lease server's status has not been readable for ",
                        silent // _NS,
                        " seconds (",
                        why,
                        "); check the server, and if it is down check for machines still running",
                    ),
                )
            return
        ref status = read.value()
        self._readable_at = Optional[UInt64](now)
        self._expected = Optional[List[Machine]](status.machines.copy())
        var kept = List[_Heartbeat]()
        for ref beat in self._beats:
            if status.beat(beat.pool):
                kept.append(beat.copy())
        self._beats = kept^
        var pools = status.pools()
        for p in range(len(pools)):
            var beat = status.beat(pools[p]).value().copy()
            var at = -1
            for i in range(len(self._beats)):
                if self._beats[i].pool == pools[p]:
                    at = i
            if at < 0:
                self._beats.append(_Heartbeat(pools[p], beat.tick_ms, now))
                at = len(self._beats) - 1
            ref seen = self._beats[at]
            if not same_tick(seen.tick_ms, beat.tick_ms):
                seen.tick_ms = beat.tick_ms
                seen.since = now
            if beat.tick_ms:
                seen.ever = True
            var silent = _since(now, seen.since)
            # A pool with no scaler (a static pool) has a null tick time for
            # good and no heartbeat to lose. A pool that has a scaler, or has
            # ever shown a tick time here, must keep ticking: a null that
            # lasts alarms too, for a scaler that wedges on its first tick
            # after a restart shows nothing else.
            var must_tick = beat.scaler or seen.ever
            if must_tick and silent >= self._settings.stale_after_ns:
                _ = found.insert(
                    "heartbeat:" + pools[p],
                    String(
                        "the lease server has not ticked pool ",
                        pools[p],
                        " for ",
                        silent // _NS,
                        " seconds: its status answers but the tick time does not move (or has never appeared); check the"
                        " server, and if it is down check for machines still running",
                    ),
                )

    def _compare(mut self, mut found: TextMap) -> Int:
        """Lists the cloud and alerts on each instance the server's status does
        not show. Returns how many instances the cloud lists."""
        var cloud = self._cloud.cloud()
        var seen = List[Seen]()
        try:
            seen = self._cloud.instances()
        except e:
            _ = found.insert(
                "list:" + cloud,
                String("cannot list the ", cloud, " instances (", e, "); nothing is checked"),
            )
            return 0
        if not self._expected:
            return len(seen)
        # A machine is matched by its provider id when it has one. Only a
        # machine with no id yet is matched by name, and each such name
        # explains ONE instance: a second instance with that name (a launch
        # whose answer was lost and was launched again) is not explained.
        var ids = List[String]()
        var by_name = List[String]()
        for ref machine in self._expected.value():
            if machine.provider_id:
                ids.append(machine.provider_id.value().copy())
            elif machine.host not in by_name:
                by_name.append(machine.host.copy())
        var counts = List[_Count]()
        for ref each in seen:
            var explained = each.id in ids
            if not explained and each.name:
                var at = -1
                for i in range(len(by_name)):
                    if by_name[i] == each.name.value():
                        at = i
                if at >= 0:
                    _ = by_name.pop(at)
                    explained = True
            if explained:
                continue
            var ticks = 1
            for ref before in self._unexplained:
                if before.id == each.id:
                    ticks = before.ticks + 1
            counts.append(_Count(each.id, ticks))
            if ticks >= self._settings.confirm_ticks:
                var name = each.name.value().copy() if each.name else String("none")
                _ = found.insert(
                    String("unexplained:", cloud, ":", each.id),
                    String(
                        "the ",
                        cloud,
                        " instance ",
                        each.id,
                        " (name ",
                        name,
                        ", region ",
                        each.region,
                        ") is in the provider's list and the lease server's status does not show it; it is billing and"
                        " nothing owns it: end it by hand or with `js-watch abort`",
                    ),
                )
        self._unexplained = counts^
        return len(seen)

    def _sweep(mut self, now: UInt64, mut found: TextMap):
        """Lists the leftovers when a sweep is due, and alerts on what the
        last sweep found."""
        var due = True
        if self._swept_at:
            due = _since(now, self._swept_at.value()) >= self._settings.sweep_every_ns
        if due:
            self._swept_at = Optional[UInt64](now)
            self._sweep_failed = None
            try:
                var strays = self._cloud.strays()
                var alerts = TextMap()
                for ref stray in strays:
                    _ = alerts.insert(_alert_key(stray), _alert_text(stray))
                self._strays = alerts^
            except e:
                self._sweep_failed = Optional[String](String(e))
        var keys = self._strays.keys()
        var texts = self._strays.values()
        for i in range(len(keys)):
            _ = found.insert(keys[i].copy(), texts[i].copy())
        if self._sweep_failed:
            var cloud = self._cloud.cloud()
            _ = found.insert(
                "sweep:" + cloud,
                String("cannot sweep the ", cloud, " account for leftovers (", self._sweep_failed.value(), ")"),
            )


def _alert_key(stray: Stray) -> String:
    """The key of the alert for one leftover."""
    return String("stray:", stray.kind, ":", stray.region, ":", stray.id)


def _alert_text(stray: Stray) -> String:
    """The words of the alert for one leftover."""
    var cost = String("at a price the cloud did not say")
    if stray.cents_per_hour:
        cost = String("at ", dollars(stray.cents_per_hour.value()), " USD per hour")
    return String(
        "a leftover ",
        stray.kind,
        " ",
        stray.id,
        " in ",
        stray.region,
        " carries this scheduler's marks and bills ",
        cost,
        "; the watcher counts it and does not touch it: remove it at the cloud yourself",
    )
