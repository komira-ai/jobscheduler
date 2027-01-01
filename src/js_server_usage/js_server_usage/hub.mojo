# =============================================================================
# hub.mojo: the server's side of the usage hub: what turns a heartbeat into the
# plain values `js_usage.UsageHub` reads.
#
# The port of crates/js-lease-server/src/usage_hub.rs. The hub itself (what is
# kept between heartbeats, whose minutes, the schedule of flushes and prunes) is
# `js_usage`'s. `Usage` is the part that knows the wire:
#
# * the heartbeat's load is checked (`NodeLoad.vet`) and mapped to plain values,
#   and the records that did not map are counted (`beat_load`);
# * the results a heartbeat carried are not handed on: no lease is held, so none
#   is accepted (`NoLeases`), and the hub learns nothing from a run;
# * what a flush found is returned as log lines (`report`).
#
# Differences from the Rust code:
# - `Usage[S]` is generic over the sink, where Rust holds an `Arc<dyn UsageSink>`.
# - Rust's `Usage` holds the server's clock and reads it for the minute; here the
#   caller passes the wall minute (`wall_minute` turns a clock reading into one),
#   so the module reads no clock.
# - `on_beat` takes the heartbeat's host id, epoch and load, which are all it
#   reads of the heartbeat (its results are ignored); the registry's acceptance
#   of the beat is the caller's.
# - `tick` and `finish` are plain blocking calls, where Rust runs them on the pool
#   for blocking calls and awaits them; the caller picks the lane they run on.
#   They return the lines they would log.
# - Rust catches a panic in the sink around `on_beat` and counts it as a fault.
#   Mojo has no panic and `UsageSink.observe` does not raise, so there is nothing
#   to catch; the Rust test `a_panic_in_the_sink_is_a_fault_and_the_hook_returns`
#   is not ported.
# =============================================================================

from std.memory import ArcPointer

from js_types import HostId, LeaseId
from js_usage import (
    Beat,
    BeatLoad,
    AcceptedResult,
    KeyProfile,
    LeaseHolds,
    Limits,
    NoKeys,
    NodeMinute,
    ProfileCurves,
    ProfileKey,
    UsageCounters,
    UsageFault,
    UsageHub,
    UsageSink,
)
from js_wire import NodeLoad

from .map import host_of, load_in
from .report import Line, prune_line, report

comptime NS_PER_MINUTE: UInt64 = 60_000_000_000
"""Nanoseconds in a wall minute."""


def wall_minute(now_ns: UInt64) -> UInt64:
    """The wall minute (minutes since the Unix epoch) of a clock reading in
    nanoseconds since the epoch."""
    return now_ns // NS_PER_MINUTE


struct NoLeases(LeaseHolds, Copyable):
    """The server that holds no lease for any host: the usage side's beats carry
    no result, so no run is learned from."""

    def __init__(out self):
        """The server that holds nothing."""
        pass

    def holds(self, lease: LeaseId, host: HostId) -> Bool:
        """Holds nothing."""
        return False


def beat_load(var load: Optional[NodeLoad]) -> BeatLoad:
    """The load of a beat as the hub reads it: checked, and as plain values. A
    load with a scalar out of range is rejected whole; one with records left out
    (by the wire's decoding and checks, or an id that does not parse) is read and
    the drops counted."""
    if not load:
        return BeatLoad.absent()
    var wire = load.take()
    try:
        wire.vet()
    except:
        return BeatLoad.rejected()
    var mapped = load_in(wire)
    var dropped = UInt64(wire.dropped.total()) + mapped.unparsable
    return BeatLoad.read(mapped.load.copy(), dropped)


struct Usage[S: UsageSink](Movable):
    """The usage side of the server: the hub, and the sink it writes to."""

    var _hub: UsageHub[Self.S, NoKeys]
    # The sink the hub writes to, which the job service's `GetUsage` reads.
    var _sink: ArcPointer[Self.S]

    def __init__(
        out self,
        var sink: ArcPointer[Self.S],
        limits: Limits,
        now_minute: UInt64,
    ):
        """The usage side over `sink`, for hosts the pool books as `limits`,
        made at wall minute `now_minute`. The first flush falls due
        `FLUSH_EVERY_MINUTES` after it."""
        self._sink = sink.copy()
        self._hub = UsageHub[Self.S, NoKeys](
            sink^, ArcPointer[NoKeys](NoKeys()), limits, now_minute
        )

    def sink(self) -> ArcPointer[Self.S]:
        """The sink the hub writes to, for a reader of what it holds."""
        return self._sink.copy()

    def curves(self) -> Optional[ProfileCurves]:
        """The sink's learned curves, for admission."""
        return self._hub.curves()

    def counters(self) -> UsageCounters:
        """What has been counted so far, with the sink's own counts."""
        return self._hub.counters()

    def on_beat(
        self,
        host_id: String,
        epoch: UInt64,
        var load: Optional[NodeLoad],
        now_minute: UInt64,
    ):
        """What a heartbeat that the registry accepted tells the usage side:
        the beat's host id, session epoch and load (a copy of it: the registry
        keeps its own for the hosts view), at wall minute `now_minute`. A host id
        that is no id is counted as one record dropped. Blocks on the sink."""
        var host = host_of(host_id)
        if not host:
            self._hub.note_records_dropped(1)
            return
        # No lease holds a host: the registry queues no run.
        self._hub.on_beat(
            Beat(
                host=host.take(),
                epoch=epoch,
                load=beat_load(load^),
                results=List[AcceptedResult](),
            ),
            now_minute,
            NoLeases(),
        )

    def tick(self, now_minute: UInt64) -> List[Line]:
        """What every tick of the server does for usage, at wall minute
        `now_minute`: flush when `FLUSH_EVERY_MINUTES` have passed since the
        last flush, and prune at the first tick and when the day changes. A
        failure is counted and returned as a line, with the lines of the flush.
        Blocks on the sink."""
        var ticked = self._hub.tick(now_minute)
        var out = List[Line]()
        if ticked.flush:
            out = report(ticked.flush.value())
        if ticked.prune:
            var line = prune_line(ticked.prune.value())
            if line:
                out.append(line.take())
        return out^

    def finish(self, now_minute: UInt64) -> List[Line]:
        """The flush at shutdown, whatever the schedule says, and the lines of
        what it found. Blocks on the sink."""
        return report(self._hub.finish(now_minute))

    def node_rows(
        self, host: HostId, from_minute: UInt64, to_minute: UInt64, limit: Int
    ) raises UsageFault -> List[NodeMinute]:
        """The rows of `host` from minute `from_minute` to minute `to_minute`,
        at most `limit`. A failure is counted and raised. Blocks."""
        return self._hub.node_rows(host, from_minute, to_minute, limit)

    def key_profile(
        self, key: ProfileKey
    ) raises UsageFault -> Optional[KeyProfile]:
        """What is stored for `key`. A failure is counted and raised. Blocks."""
        return self._hub.key_profile(key)
