# =============================================================================
# sink.mojo: the seam between a server and whatever measures usage:
# `UsageSink`, the plain values that cross it, and `KeySource`.
#
# The port of crates/js-usage/src/sink.rs. The server does the transport work (a
# heartbeat's load is checked, its lease ids parsed, the node's identity taken
# from the registry's answer) and hands plain values to a sink. The sink owns the
# arithmetic and the storage: which readings are lies, how a reading becomes a
# node minute, how minutes are kept and pruned, and how a run becomes a cost
# curve. Nothing in the seam names a wire type, a store or a clock.
#
# Time is an argument: every call that needs the time is given the current wall
# minute (minutes since the Unix epoch, from the server's clock).
#
# `NoUsage` is the sink that records nothing, and `NoKeys` the key source that
# knows no run's key.
#
# Differences from the Rust code:
# - Mojo has no trait objects: `UsageSink.tail` answers an `ArcPointer` to the
#   sink's own `Tail` type, an associated type of the trait. The trait has no
#   default methods; every sink writes all of them (`NoUsage` is the model).
# - A sink is used from any thread in Rust (`Send + Sync`); Mojo cannot say so,
#   so an implementation locks its own state.
# - `observe` answers an `Observation`, `flush` a list of `HostMinute`, and
#   `node_rows` takes its limit as an `Int` that the caller keeps at 1 or more.
# - `UsageFault` is a struct with its text, raised as a typed error.
# - The history methods `allocation_ended`, `ended_rows` and `ended_rows_after`
#   have no default body either (`NoUsage` keeps no history); `ended_rows` takes
#   its limit as an `Int` that the caller keeps at 1 or more.
# =============================================================================

from std.memory import ArcPointer

from js_types import HostId, LeaseId

from .curves import ProfileCurves
from .history import EndedPage, EndedQuery, EndedRow
from .key import ProfileKey
from .minute import NodeMinute
from .profile_store import KeyProfile
from .recorder_types import (
    DropReason,
    HostMinute,
    Limits,
    Observation,
    Observed,
)
from .input import LoadIn, MinuteIn
from .ring import RunSeries
from .tail import NoTail, TailSink
from ._ordered import OrderedMap, map_eq


def drop_name(reason: DropReason) -> String:
    """A short fixed name for a drop reason, for logs."""
    if reason == DropReason.NoBaseline:
        return "no-baseline"
    if reason == DropReason.EpochChanged:
        return "epoch-changed"
    if reason == DropReason.SeqNotAbove:
        return "seq-not-above"
    if reason == DropReason.ClockBack:
        return "clock-back"
    if reason == DropReason.CounterBack:
        return "counter-back"
    if reason == DropReason.ImpliedCoresOverFourXThreads:
        return "implied-cores-over-4x-threads"
    return "memory-over-4x-capacity"


@fieldwise_init
struct RunEnd(Copyable, Movable, Equatable):
    """A run that ended cleanly, with the key of the work it did and what it
    measured."""

    # What kind of work the run was.
    var key: ProfileKey
    # The lease the run was under.
    var lease: LeaseId
    # What it measured.
    var series: RunSeries

    def __eq__(self, other: Self) -> Bool:
        return (
            self.key == other.key
            and self.lease == other.lease
            and self.series == other.series
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct SinkCounters(Copyable, Movable, Equatable):
    """What a sink counts."""

    # Readings not taken, by reason.
    var dropped: OrderedMap[DropReason, UInt64]
    # Lease minutes that arrived twice and were taken once.
    var minutes_deduped: UInt64

    def __init__(out self):
        """Counters that have counted nothing."""
        self.dropped = OrderedMap[DropReason, UInt64]()
        self.minutes_deduped = 0

    def __eq__(self, other: Self) -> Bool:
        return (
            map_eq(self.dropped, other.dropped)
            and self.minutes_deduped == other.minutes_deduped
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct UsageFault(Copyable, Movable, Equatable, Writable):
    """A sink's store could not do what was asked. The text says what failed and
    never holds text a client sent."""

    # What failed.
    var text: String

    def __eq__(self, other: Self) -> Bool:
        return self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return self.text != other.text

    def write_to(self, mut writer: Some[Writer]):
        """Writes `usage store: <text>`."""
        writer.write("usage store: ", self.text)


trait UsageSink(Movable, Deinitable):
    """What the server asks of whatever measures usage.

    A call that fails costs usage data only: the server counts and logs it and
    goes on."""

    # The sink the registry keeps its tail counters in.
    comptime Tail: TailSink

    def observe(
        self,
        host: HostId,
        epoch: UInt64,
        load: LoadIn,
        limits: Limits,
        now_minute: UInt64,
    ) -> Observation:
        """Takes a reading of `host`, at `epoch` of its session. `limits` is the
        capacity the pool books for it."""
        ...

    def run_ended(self, end: RunEnd, now_minute: UInt64) raises UsageFault:
        """Learns from a run that ended cleanly."""
        ...

    def flush(self, now_minute: UInt64) raises UsageFault -> List[HostMinute]:
        """Closes the wall minutes that are over at `now_minute`, writes every
        closed row that is not yet written, and returns the rows closed by this
        call. A row not written stays buffered for the next call."""
        ...

    def prune(self, now_minute: UInt64) raises UsageFault:
        """Removes what is past its retention at `now_minute`."""
        ...

    def node_rows(
        self, host: HostId, start: UInt64, end: UInt64, limit: Int
    ) raises UsageFault -> List[NodeMinute]:
        """At most `limit` (at least 1) rows of `host` for the minutes `start` to
        `end` inclusive, oldest first."""
        ...

    def key_profile(
        self, key: ProfileKey
    ) raises UsageFault -> Optional[KeyProfile]:
        """What is stored for `key` (its run count, its fit once there are
        enough runs, the day it was last used), or empty for a key never
        seen."""
        ...

    def curves(self) -> Optional[ProfileCurves]:
        """The learned curves, for admission to read; empty for a sink that
        learns none."""
        ...

    def tail(self) -> Optional[ArcPointer[Self.Tail]]:
        """The sink the registry keeps its tail counters in, over the same store;
        empty for a sink with no store to keep them in, which leaves them in the
        registry's memory."""
        ...

    def allocation_ended(self, row: EndedRow) raises UsageFault:
        """Keeps the record of an allocation that ended
        (`EndedHistory.put`). A row kept already is not written again. A sink
        that keeps no history keeps nothing."""
        ...

    def ended_rows(
        self, from_ms: UInt64, to_ms: UInt64, limit: Int
    ) raises UsageFault -> List[EndedRow]:
        """At most `limit` (at least 1) records of the allocations that ended
        from `from_ms` to `to_ms` (milliseconds since the Unix epoch) inclusive,
        oldest end first; a row this build does not read is left out. Empty for a
        sink that keeps no history."""
        ...

    def ended_rows_after(
        self, query: EndedQuery
    ) raises UsageFault -> EndedPage:
        """One page of the records of the allocations that ended, as `query`
        asks for it (`EndedHistory.page`): the rows after its cursor, in its
        window and past its filters, oldest end first, with the cursor of the
        next page. It writes nothing. An empty page for a sink that keeps no
        history."""
        ...

    def counters(self) -> SinkCounters:
        """What the sink has counted."""
        ...


struct NoUsage(UsageSink, Copyable):
    """The sink that records nothing: every reading is taken and forgotten."""

    comptime Tail = NoTail

    def __init__(out self):
        """The sink that records nothing."""
        pass

    def observe(
        self,
        host: HostId,
        epoch: UInt64,
        load: LoadIn,
        limits: Limits,
        now_minute: UInt64,
    ) -> Observation:
        """Takes the reading and forgets it."""
        return Observation(Observed.Accepted, List[MinuteIn]())

    def run_ended(self, end: RunEnd, now_minute: UInt64) raises UsageFault:
        """Learns nothing."""
        pass

    def flush(self, now_minute: UInt64) raises UsageFault -> List[HostMinute]:
        """Closes no rows."""
        return List[HostMinute]()

    def prune(self, now_minute: UInt64) raises UsageFault:
        """Removes nothing."""
        pass

    def node_rows(
        self, host: HostId, start: UInt64, end: UInt64, limit: Int
    ) raises UsageFault -> List[NodeMinute]:
        """Holds no rows."""
        return List[NodeMinute]()

    def key_profile(
        self, key: ProfileKey
    ) raises UsageFault -> Optional[KeyProfile]:
        """Knows no key."""
        return Optional[KeyProfile]()

    def curves(self) -> Optional[ProfileCurves]:
        """Learns no curves."""
        return Optional[ProfileCurves]()

    def tail(self) -> Optional[ArcPointer[NoTail]]:
        """Keeps no tail counters."""
        return Optional[ArcPointer[NoTail]]()

    def allocation_ended(self, row: EndedRow) raises UsageFault:
        """Keeps nothing."""
        pass

    def ended_rows(
        self, from_ms: UInt64, to_ms: UInt64, limit: Int
    ) raises UsageFault -> List[EndedRow]:
        """Holds no rows."""
        return List[EndedRow]()

    def ended_rows_after(
        self, query: EndedQuery
    ) raises UsageFault -> EndedPage:
        """An empty page."""
        return EndedPage.empty()

    def counters(self) -> SinkCounters:
        """Counts nothing."""
        return SinkCounters()


trait KeySource(Movable, Deinitable):
    """Which profile a run belongs to: the name the caller supplied for the work
    the run did (a key of the caller's own, such as the digest of an estimator
    row key). A server never derives it from a work key: the action digest
    changes with every input, so a name derived from it would never be seen
    twice. A server answers from the name the client gave when it queued the run;
    a caller may supply another source."""

    def key_of(self, run_id: String) -> Optional[ProfileKey]:
        """The key of the work run `run_id` did, or empty when it has none (no
        profile is learned from it)."""
        ...


struct NoKeys(KeySource, Copyable):
    """The key source that knows no run's key: nothing is learned from any
    run."""

    def __init__(out self):
        """The key source that knows no key."""
        pass

    def key_of(self, run_id: String) -> Optional[ProfileKey]:
        """Knows no key."""
        return Optional[ProfileKey]()
