# =============================================================================
# hub_types.mojo: the constants and the plain values of the hub: the counters, the
# beat a server hands it, and what its ticks and flushes answer (see hub.mojo).
#
# The port of the public types of crates/js-usage/src/hub.rs. Differences from the
# Rust code are those listed in the header of hub.mojo: Rust's `Result<_,
# UsageFault>` values are a value and an optional fault, and "does the server hold
# this lease for this host" is a `LeaseHolds` trait.
# =============================================================================

from js_types import HostId, LeaseId

from ._ordered import OrderedMap, map_eq
from .history import EndedRow
from .input import ClockIn, LoadIn, MinuteIn
from .recorder_types import DropReason, HostMinute
from .sink import SinkCounters, UsageFault
from .tail import TailSinkCounters

# Heartbeats of a host after the one that carried a run's acknowledgement, at
# which the run is handed to the sink: the lease's last partial minute is sent on
# a later beat.
comptime GRACE_BEATS: UInt8 = 2

# How often, in wall minutes, the sink is flushed.
comptime FLUSH_EVERY_MINUTES: UInt64 = 5

# The most leases whose minutes are kept at once, running and waiting out their
# grace.
comptime MAX_TRACKS: Int = 1024

# How long, in wall minutes, a lease's minutes are kept without a heartbeat adding
# to them: a lease that never produced a result does not stay for ever.
comptime TRACK_IDLE_MINUTES: UInt64 = 1440

# The most records of ended allocations queued for the sink at once; past it the
# oldest is dropped and counted (`history_dropped`).
comptime MAX_PENDING_ENDED: Int = 4096

# Wall minutes in a day.
comptime MINUTES_PER_DAY: UInt64 = 1440


@fieldwise_init
struct UsageCounters(Copyable, Movable, Equatable):
    """What the usage side has counted since the hub was made."""

    # Loads the caller discarded as invalid (`BeatLoad.rejected`). The heartbeat
    # that carried one was served as if it had none.
    var loads_rejected: UInt64
    # Records left out of loads and results, as the caller counted them
    # (`BeatLoad.read`, `UsageHub.note_records_dropped`).
    var records_dropped: UInt64
    # Readings the sink did not take.
    var loads_dropped: UInt64
    # Clean runs for which the key source had no key: nothing was learned.
    var runs_without_key: UInt64
    # Clean results whose lease had no minutes on file.
    var runs_without_series: UInt64
    # Runs the sink learned from.
    var runs_learned: UInt64
    # Lease minutes not filed because the most leases the hub keeps minutes for
    # (`MAX_TRACKS`) were already on file.
    var minutes_refused: UInt64
    # Lease minutes not filed because the server does not hold their lease for the
    # host that sent them, or because another host's minutes of the lease are on
    # file.
    var minutes_unheld: UInt64
    # Calls to the sink that failed (`UsageHub.note_fault` adds the faults the
    # caller met).
    var faults: UInt64
    # Records of ended allocations the sink wrote.
    var history_written: UInt64
    # Writes of a record of an ended allocation that failed; the record stays
    # queued.
    var history_failed: UInt64
    # Records of ended allocations dropped because `MAX_PENDING_ENDED` were
    # queued.
    var history_dropped: UInt64
    # What the sink counted.
    var sink: SinkCounters
    # What the sink's tail sink counted: tail counter writes that did not land, and
    # stored rows passed over.
    var tail: TailSinkCounters

    @staticmethod
    def zero() -> Self:
        """Counters that have counted nothing."""
        return Self(
            loads_rejected=0,
            records_dropped=0,
            loads_dropped=0,
            runs_without_key=0,
            runs_without_series=0,
            runs_learned=0,
            minutes_refused=0,
            minutes_unheld=0,
            faults=0,
            history_written=0,
            history_failed=0,
            history_dropped=0,
            sink=SinkCounters(),
            tail=TailSinkCounters.zero(),
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.loads_rejected == other.loads_rejected
            and self.records_dropped == other.records_dropped
            and self.loads_dropped == other.loads_dropped
            and self.runs_without_key == other.runs_without_key
            and self.runs_without_series == other.runs_without_series
            and self.runs_learned == other.runs_learned
            and self.minutes_refused == other.minutes_refused
            and self.minutes_unheld == other.minutes_unheld
            and self.faults == other.faults
            and self.history_written == other.history_written
            and self.history_failed == other.history_failed
            and self.history_dropped == other.history_dropped
            and self.sink == other.sink
            and self.tail == other.tail
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Finish(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """How a run whose result the server accepted ended, as far as usage is
    concerned."""

    var _v: UInt8

    # The job ran to its own end (it succeeded, or failed on its own): its
    # measurements are a sample of what the work costs.
    comptime Clean = Finish(_v=0)
    # The job was stopped, timed out, ran out of memory or never started: what was
    # measured is discarded.
    comptime Unclean = Finish(_v=1)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the variant."""
        if self._v == 0:
            writer.write("Clean")
        else:
            writer.write("Unclean")


@fieldwise_init
struct AcceptedResult(Copyable, Movable, Equatable):
    """A result of a run that the server accepted (a duplicate or stale one is not
    passed)."""

    # The lease the run was under.
    var lease: LeaseId
    # The run's id, which the `KeySource` is asked about.
    var run_id: String
    # How the run ended.
    var finish: Finish

    def __eq__(self, other: Self) -> Bool:
        return (
            self.lease == other.lease
            and self.run_id == other.run_id
            and self.finish == other.finish
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct BeatLoad(Copyable, Movable):
    """What the load of a beat came to, after the caller's checks on it: absent,
    rejected, or read."""

    # The beat carried no load.
    comptime ABSENT: UInt8 = 0
    # The beat carried a load that failed the caller's checks; it is counted and
    # not given to the sink.
    comptime REJECTED: UInt8 = 1
    # The load, as plain values.
    comptime READ: UInt8 = 2

    # Which variant this is.
    var kind: UInt8
    # The reading (`READ`); a placeholder for the others.
    var load: LoadIn
    # How many of its records the caller left out (wire drops, ids that did not
    # parse), to be counted (`READ`).
    var records_dropped: UInt64

    def __init__(out self, *, kind: UInt8, var load: LoadIn, records_dropped: UInt64):
        """The variant `kind` with its payload."""
        self.kind = kind
        self.load = load^
        self.records_dropped = records_dropped

    @staticmethod
    def _none() -> LoadIn:
        return LoadIn(
            seq=0,
            mono_usec=0,
            cpu_usage_usec=0,
            working_set_bytes=0,
            actions_cpu_limited=False,
            covered=List[LeaseId](),
            minutes=List[MinuteIn](),
            clocks=List[ClockIn](),
        )

    @staticmethod
    def absent() -> Self:
        """The beat carried no load."""
        return Self(kind=Self.ABSENT, load=Self._none(), records_dropped=0)

    @staticmethod
    def rejected() -> Self:
        """The beat carried a load that failed the caller's checks."""
        return Self(kind=Self.REJECTED, load=Self._none(), records_dropped=0)

    @staticmethod
    def read(var load: LoadIn, records_dropped: UInt64) -> Self:
        """The load, with how many of its records the caller left out."""
        return Self(kind=Self.READ, load=load^, records_dropped=records_dropped)


@fieldwise_init
struct Beat(Copyable, Movable):
    """One heartbeat of a host, as the plain values the hub reads."""

    # The host that sent the beat.
    var host: HostId
    # The epoch of the host's session.
    var epoch: UInt64
    # The beat's load.
    var load: BeatLoad
    # The results of the beat that the server accepted, in the beat's order.
    var results: List[AcceptedResult]


@fieldwise_init
struct DroppedReadings(Copyable, Movable, Equatable):
    """Node readings the sink dropped in one wall minute of one host, by reason;
    reported by a flush once the minute is over."""

    # The wall minute the readings arrived in.
    var minute: UInt64
    # The host that sent them.
    var host: HostId
    # How many were dropped for each reason.
    var reasons: OrderedMap[DropReason, UInt32]

    def __eq__(self, other: Self) -> Bool:
        return (
            self.minute == other.minute
            and self.host == other.host
            and map_eq(self.reasons, other.reasons)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Flushed(Copyable, Movable):
    """What a flush did."""

    # The node minutes the flush closed (none when it failed).
    var closed: List[HostMinute]
    # The sink's failure, if it had one (counted as a fault; the sink keeps what it
    # could not write).
    var fault: Optional[UsageFault]
    # The dropped readings of minutes that are over, now cleared from the hub.
    var dropped: List[DroppedReadings]


@fieldwise_init
struct HistoryWritten(Copyable, Movable, Equatable):
    """What one `UsageHub.write_history` did: how many records of ended
    allocations it wrote, and the failure that stopped it, if one did (counted; the
    record stays queued)."""

    # How many records the sink took.
    var written: UInt64
    # The failure that stopped the write.
    var fault: Optional[UsageFault]

    def is_ok(self) -> Bool:
        """Whether the write ended with the queue empty."""
        return not self.fault

    def __eq__(self, other: Self) -> Bool:
        if self.written != other.written:
            return False
        if Bool(self.fault) != Bool(other.fault):
            return False
        return not self.fault or self.fault.value() == other.fault.value()

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct PruneRan(Copyable, Movable):
    """A prune of the sink that a tick made, with the sink's failure if it had one
    (counted as a fault)."""

    # The failure, if the prune had one.
    var fault: Optional[UsageFault]


@fieldwise_init
struct Ticked(Copyable, Movable):
    """What one tick of the hub did."""

    # The flush, if one was due.
    var flush: Optional[Flushed]
    # The prune, if one was due.
    var prune: Optional[PruneRan]
    # The write of the queued records of ended allocations, if any were queued.
    var history: Optional[HistoryWritten]


trait LeaseHolds(Movable, Deinitable):
    """Whether the server holds a lease for a host. The hub asks it before it takes
    its own mutex, so a lock of the caller's (a registry's) may be taken inside
    it."""

    def holds(self, lease: LeaseId, host: HostId) -> Bool:
        """Whether the server holds `lease` for `host`."""
        ...
