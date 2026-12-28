# =============================================================================
# node.mojo: a host's presence as a row (`node/<host>`, `NodeRecord`): its
# session (the epoch of its last hello and the digest of that hello's secret),
# what the hello announced, and what its last applied beat left (its phase, its
# load, its listing flags and the time the store's clock read when the beat was
# applied). Every server that shares the store reads the same row, so a beat
# that reaches any of them is judged and applied alike (`JobStore.hello_node`,
# `JobStore.beat_node`).
#
# The port of crates/js-jobs/src/node.rs.
#
# Differences from the Rust code:
# - Rust's `BTreeMap` fields are `OrderedMap`s, which have no `__eq__`: the
#   records compare them with `map_eq`.
# - `Beat` and `Retire` are tagged structs: a tag byte, the payload fields, a
#   static constructor per variant (`Beat.applied(row)`, `Retire.refused(kept)`)
#   and an `is_<variant>` predicate. `Beat.row()` answers the row the beat
#   carries (nothing for a `NoSession` beat of a host with no row).
# - `Kept` is an enum of unit variants in the shape of `states.mojo`.
# - `SessionDigest.new` takes a `List[UInt8]` of exactly 32 bytes (anything else
#   aborts, where Rust's `[u8; 32]` cannot be another length); `as_bytes()`
#   returns a copy.
# - Only `SessionDigest` has a text form (`SessionDigest(..)`); the other
#   records have no `Debug` text, since nothing asserts or logs it.
# - `NodeRecord.carried` is public (Rust: `pub(crate)`), so the codec writes it.
# =============================================================================

from std.os import abort

from js_state import StoreTime, Version
from js_types import HostId, Shape
from js_wire import Phase

from ._eq import _opt_eq
from ._ordered import OrderedMap, map_eq
from .codec.core import Carried
from .ids import JobId


struct SessionDigest(Copyable, Equatable, Movable, Writable):
    """The digest of the secret a host's hello was given, so a beat's secret is
    checked against the row and the row holds no secret. Its text form shows no
    bytes."""

    var _bytes: List[UInt8]

    def __init__(out self, var bytes: List[UInt8]):
        """The digest `bytes`, which must be 32 bytes (anything else aborts)."""
        if len(bytes) != 32:
            abort("SessionDigest: a digest is 32 bytes")
        self._bytes = bytes^

    @staticmethod
    def new(var bytes: List[UInt8]) -> Self:
        """The digest `bytes` (32 bytes)."""
        return Self(bytes^)

    def as_bytes(self) -> List[UInt8]:
        """The digest's bytes."""
        return self._bytes.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._bytes == other._bytes

    def write_to(self, mut writer: Some[Writer]):
        """Writes `SessionDigest(..)`, whatever the bytes."""
        writer.write("SessionDigest(..)")


@fieldwise_init
struct LoadReading(Copyable, Equatable, Movable):
    """The scalar part of a load a host reported in a beat, in the units of
    `js_wire.NodeLoad`: what a placement reads of a host's load. The per-lease
    parts of the wire's load are usage, which the usage rows keep, and are not
    in the row."""

    # The reading's sequence number.
    var seq: UInt64
    # The agent's monotonic clock at the reading, in microseconds.
    var mono_usec: UInt64
    # Cumulative CPU busy time of the whole host, in microseconds.
    var cpu_usage_usec: UInt64
    # Memory in use by the actions, in bytes.
    var working_set_bytes: UInt64
    # Active file cache, in bytes.
    var active_file_bytes: UInt64
    # Whether the actions cgroup has a CPU limit.
    var actions_cpu_limited: Bool

    @staticmethod
    def default() -> Self:
        """The reading of all zeros, with no CPU limit (Rust's `Default`)."""
        return Self(
            seq=0,
            mono_usec=0,
            cpu_usage_usec=0,
            working_set_bytes=0,
            active_file_bytes=0,
            actions_cpu_limited=False,
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.seq == other.seq
            and self.mono_usec == other.mono_usec
            and self.cpu_usage_usec == other.cpu_usage_usec
            and self.working_set_bytes == other.working_set_bytes
            and self.active_file_bytes == other.active_file_bytes
            and self.actions_cpu_limited == other.actions_cpu_limited
        )


@fieldwise_init
struct StartStreak(Copyable, Equatable, Movable):
    """The starts a host's agent refused in a row for a cause of the host, as
    its row keeps them (`NodeState.starts`): what the server reads to stop
    treating a host whose starts all fail as free room. The server decides what
    counts and when the host is held back; the row only keeps the count and the
    time."""

    # The starts refused for a cause of the host since the host last moved a
    # job to running; 0 for a host that started its last job, or was never sent
    # one.
    var failed: UInt32
    # Of those, the ones refused at or after the probe time while the server
    # held the host back: its probes that were refused, each of which makes the
    # next wait longer.
    var probes: UInt32
    # When the host may next be sent a job, on the store's clock, while the
    # server holds it back; nothing while it does not.
    var next_probe: Optional[StoreTime]

    @staticmethod
    def default() -> Self:
        """No start refused (Rust's `Default`)."""
        return Self(failed=0, probes=0, next_probe=Optional[StoreTime]())

    def __eq__(self, other: Self) -> Bool:
        return (
            self.failed == other.failed
            and self.probes == other.probes
            and _opt_eq(self.next_probe, other.next_probe)
        )


@fieldwise_init
struct Orphan(Copyable, Equatable, Movable):
    """A job a host lists that the store holds no record of, as the host's row
    keeps it (`NodeState.orphans`)."""

    # When an applied beat first listed it, on the store's clock: its age is
    # counted from here, across hellos of the host.
    var first_seen: StoreTime
    # Whether an operator asked that the host stop it; the beats after that
    # tell the host to.
    var end_asked: Bool

    def __eq__(self, other: Self) -> Bool:
        return (
            self.first_seen == other.first_seen
            and self.end_asked == other.end_asked
        )


@fieldwise_init
struct NodeState(Copyable, Equatable, Movable):
    """What a beat writes into a host's row, decided by its caller on the row
    as the beat read it (`JobStore.beat_node`): the host's phase and load, its
    listing flags, and the count of applied beats in a row that left out each
    confirmed container."""

    # The phase the host last announced.
    var phase: Phase
    # The load of the last applied beat that carried one; nothing after a
    # hello, or when the beat carried none.
    var load: Optional[LoadReading]
    # Whether the first job listing since the hello is still to be applied: a
    # hello sets it, and the beat that applies that listing clears it in its own
    # write.
    var first_listing_pending: Bool
    # Whether the host's last job listing named only jobs it holds a live
    # allocation for; a host whose last listing was not clean takes no job.
    var last_listing_clean: Bool
    # For a host whose agent sends no beat sequence: how many applied beats in
    # a row left out each job whose container the host had confirmed, by job.
    # Its container is freed only once two applied beats in a row leave it out.
    var missing_in_a_row: OrderedMap[JobId, UInt32]
    # The jobs the host's last applied listing named that the store holds no
    # record of (its orphans), by the id the host listed: no placement of the
    # job on the host, no end, no cancel and no later attempt. They are held
    # here with their age until the host stops listing them, and the host takes
    # no job while it lists one. Empty for a row a build from before the field
    # wrote.
    var orphans: OrderedMap[String, Orphan]
    # The starts the host's agent refused for a cause of the host, in a row
    # since it last started a job, and when the host may next be sent one. A
    # hello keeps it; the default for a row a build from before the field wrote.
    var starts: StartStreak

    def __eq__(self, other: Self) -> Bool:
        return (
            self.phase == other.phase
            and _opt_eq(self.load, other.load)
            and self.first_listing_pending == other.first_listing_pending
            and self.last_listing_clean == other.last_listing_clean
            and map_eq(self.missing_in_a_row, other.missing_in_a_row)
            and map_eq(self.orphans, other.orphans)
            and self.starts == other.starts
        )


@fieldwise_init
struct NodeBeat(Copyable, Equatable, Movable):
    """What a beat writes into a host's row through `JobStore.beat_node_with`:
    its state, and the claim and swap size the row keeps from then on, which a
    beat that reports new swap facts changes and every other beat leaves as the
    row holds them."""

    # The row's state after the beat.
    var state: NodeState
    # The row's claim after the beat (`NodeRecord.claim`).
    var claim: Optional[Shape]
    # The row's swap size after the beat (`NodeRecord.swap_bytes`).
    var swap_bytes: Optional[UInt64]

    def __eq__(self, other: Self) -> Bool:
        return (
            self.state == other.state
            and _opt_eq(self.claim, other.claim)
            and _opt_eq(self.swap_bytes, other.swap_bytes)
        )


@fieldwise_init
struct NodeHello(Copyable, Equatable, Movable):
    """What a hello announces, which `JobStore.hello_node` writes into the
    host's row with a new epoch."""

    # The digest of the secret the hello is given; nothing for a host that is
    # given none.
    var session: Optional[SessionDigest]
    # The pool the host joined.
    var pool: String
    # The shape the host announced, with the capabilities it reported; nothing
    # when its announced shape is not one.
    var claim: Optional[Shape]
    # The shape the pool books for the host.
    var shape: Optional[Shape]
    # The labels the host announced.
    var labels: OrderedMap[String, String]
    # The phase the host announced.
    var phase: Phase
    # The agent process whose hello this is (`Hello.agent_process`); nothing for
    # an agent that sends none.
    var agent_process: Optional[String]
    # The version of the agent whose hello this is (`Hello.agent_version`);
    # nothing writes no version into the row.
    var agent_version: Optional[String]
    # The host's swap size, in bytes, as the hello reported it
    # (`Hello.swap_bytes`); nothing writes no swap size into the row.
    var swap_bytes: Optional[UInt64]
    # When the agent program of the hello started, in whole seconds since the
    # Unix epoch (`Hello.agent_start_secs`); nothing writes no start time.
    var agent_start_secs: Optional[UInt64]
    # The silence limit, in milliseconds, the welcome of this hello carries;
    # nothing when the welcome carries none.
    var silence_limit_ms: Optional[UInt64]

    def __eq__(self, other: Self) -> Bool:
        return (
            _opt_eq(self.session, other.session)
            and self.pool == other.pool
            and _opt_eq(self.claim, other.claim)
            and _opt_eq(self.shape, other.shape)
            and map_eq(self.labels, other.labels)
            and self.phase == other.phase
            and _opt_eq(self.agent_process, other.agent_process)
            and _opt_eq(self.agent_version, other.agent_version)
            and _opt_eq(self.swap_bytes, other.swap_bytes)
            and _opt_eq(self.agent_start_secs, other.agent_start_secs)
            and _opt_eq(self.silence_limit_ms, other.silence_limit_ms)
        )


@fieldwise_init
struct AppliedBeat(Copyable, Equatable, Movable):
    """The epoch and sequence of the last beat a row applied."""

    # The epoch of the beat.
    var epoch: UInt64
    # The highest sequence of the beats applied in that epoch; nothing when none
    # of them carried one (an agent that sends no sequence).
    var seq: Optional[UInt64]

    def __eq__(self, other: Self) -> Bool:
        return self.epoch == other.epoch and _opt_eq(self.seq, other.seq)


@fieldwise_init
struct NodeRecord(Copyable, Equatable, Movable):
    """The row `node/<host>`: a host's session, what its hello announced and
    what its beats left."""

    # The host.
    var host: HostId
    # The epoch of the host's last hello: one more than the row's before it, 1
    # for a host's first.
    var epoch: UInt64
    # The digest of the last hello's secret.
    var session: Optional[SessionDigest]
    # The pool the host joined.
    var pool: String
    # The shape the host announced, with the capabilities it reported, and the
    # swap facts a beat of the epoch reported since written over it
    # (`NodeBeat`).
    var claim: Optional[Shape]
    # The shape the pool books for the host.
    var shape: Optional[Shape]
    # The labels the host announced.
    var labels: OrderedMap[String, String]
    # The agent process whose hello wrote the row; nothing for an agent that
    # sent none. Beats and settles keep it.
    var agent_process: Optional[String]
    # The version of the agent whose hello began the row's epoch; nothing for a
    # row whose epoch's hello wrote none. Beats and settles keep it.
    var agent_version: Optional[String]
    # The host's swap size, in bytes, as the hello that began the row's epoch
    # reported it, or the last beat of the epoch that reported one since
    # (`NodeBeat`); nothing for a row whose epoch gave none. Settles keep it.
    var swap_bytes: Optional[UInt64]
    # When the agent program of the hello that began the row's epoch started, in
    # whole seconds since the Unix epoch; nothing for a row whose epoch's hello
    # gave none. Beats and settles keep it.
    var agent_start_secs: Optional[UInt64]
    # The silence limit, in milliseconds, the welcome of the hello that began
    # the row's epoch carried; nothing for a row whose epoch's welcome carried
    # none (the server ends no job of such a host for silence), or a row written
    # before the field. Beats and settles keep it.
    var silence_limit_ms: Optional[UInt64]
    # What the last hello or applied beat left.
    var state: NodeState
    # The last beat applied in any epoch; nothing after a hello, until a beat
    # is applied.
    var last_beat: Optional[AppliedBeat]
    # The store's clock when the last hello or applied beat was written.
    var heard_at: StoreTime
    # Fields of a later build, written back unchanged.
    var carried: Carried

    def __eq__(self, other: Self) -> Bool:
        return (
            self.host == other.host
            and self.epoch == other.epoch
            and _opt_eq(self.session, other.session)
            and self.pool == other.pool
            and _opt_eq(self.claim, other.claim)
            and _opt_eq(self.shape, other.shape)
            and map_eq(self.labels, other.labels)
            and _opt_eq(self.agent_process, other.agent_process)
            and _opt_eq(self.agent_version, other.agent_version)
            and _opt_eq(self.swap_bytes, other.swap_bytes)
            and _opt_eq(self.agent_start_secs, other.agent_start_secs)
            and _opt_eq(self.silence_limit_ms, other.silence_limit_ms)
            and self.state == other.state
            and _opt_eq(self.last_beat, other.last_beat)
            and self.heard_at == other.heard_at
            and self.carried == other.carried
        )


@fieldwise_init
struct NodeRow(Copyable, Equatable, Movable):
    """A host's row as read, with the version to write it at."""

    # The record.
    var record: NodeRecord
    # The row's version: what a write conditional on the row is checked
    # against.
    var version: Version

    def __eq__(self, other: Self) -> Bool:
        return self.record == other.record and self.version == other.version


struct Beat(Copyable, Equatable, Movable):
    """How `JobStore.beat_node` judged a beat. Every answer but `Applied` wrote
    nothing."""

    # The beat was applied: the row as written, with the version a listing's
    # writes are made conditional on.
    comptime APPLIED: UInt8 = 0
    # A beat of the row's epoch with a sequence no newer than the one applied:
    # the row as it stands, which the caller answers from.
    comptime SUPERSEDED: UInt8 = 1
    # A beat of an epoch older than the row's: a later hello passed it.
    comptime STALE_EPOCH: UInt8 = 2
    # No hello of the beat's epoch is recorded: there is no row (nothing), or
    # the row's epoch is older than the beat's. The host says hello.
    comptime NO_SESSION: UInt8 = 3

    var _tag: UInt8
    var _row: Optional[NodeRow]

    def __init__(out self, tag: UInt8, var row: Optional[NodeRow]):
        """A judgment of kind `tag` carrying `row`."""
        self._tag = tag
        self._row = row^

    @staticmethod
    def applied(var row: NodeRow) -> Self:
        """The beat was applied, writing `row`."""
        return Self(Self.APPLIED, Optional[NodeRow](row^))

    @staticmethod
    def superseded(var row: NodeRow) -> Self:
        """The beat was no newer than the applied one; `row` stands."""
        return Self(Self.SUPERSEDED, Optional[NodeRow](row^))

    @staticmethod
    def stale_epoch(var row: NodeRow) -> Self:
        """The beat's epoch is older than `row`'s."""
        return Self(Self.STALE_EPOCH, Optional[NodeRow](row^))

    @staticmethod
    def no_session(var row: Optional[NodeRow]) -> Self:
        """No hello of the beat's epoch is recorded; `row` is the row there is,
        if any."""
        return Self(Self.NO_SESSION, row^)

    def is_applied(self) -> Bool:
        """Whether the beat was applied."""
        return self._tag == Self.APPLIED

    def is_superseded(self) -> Bool:
        """Whether the beat was superseded."""
        return self._tag == Self.SUPERSEDED

    def is_stale_epoch(self) -> Bool:
        """Whether the beat's epoch was stale."""
        return self._tag == Self.STALE_EPOCH

    def is_no_session(self) -> Bool:
        """Whether no hello of the beat's epoch is recorded."""
        return self._tag == Self.NO_SESSION

    def row(self) -> Optional[NodeRow]:
        """The row the judgment carries: always there but for a `NoSession`
        beat of a host with no row."""
        return self._row.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._tag == other._tag and _opt_eq(self._row, other._row)


struct Kept(
    ImplicitlyCopyable, Copyable, Movable, Equatable, Writable
):
    """Why a host's row is kept rather than retired or forgotten: what the host
    still is, or still holds or is owed."""

    var _v: UInt8

    # The host was heard within the grace: it is live.
    comptime Live = Kept(_v=0)
    # A job's allocation on the host is live: a job placed, starting or running
    # there, or one ending there whose stop the host has not confirmed. A
    # retirement counts the latter only while the job has not ended.
    comptime HoldsJobs = Kept(_v=1)
    # The host is tainted: a `taint/<host>` row, or a taint on its stored
    # binding.
    comptime Tainted = Kept(_v=2)
    # The host is cordoned (`cordon/<host>`).
    comptime Cordoned = Kept(_v=3)
    # The host has a scale-down mark (`hostmark/<host>`).
    comptime Marked = Kept(_v=4)

    def __init__(out self, *, _v: UInt8):
        """The reason numbered `_v` in declaration order."""
        self._v = _v

    def name(self) -> String:
        """The variant's name, as Rust's `Debug` writes it."""
        if self._v == 0:
            return "Live"
        if self._v == 1:
            return "HoldsJobs"
        if self._v == 2:
            return "Tainted"
        if self._v == 3:
            return "Cordoned"
        return "Marked"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant's name."""
        writer.write(self.name())


struct Retire(Copyable, Equatable, Movable):
    """How `JobStore.retire_node` judged the retirement of a host's row. Every
    answer but `Retired` deleted nothing."""

    # The row was deleted at the version read.
    comptime RETIRED: UInt8 = 0
    # The host has no row: there is nothing to delete.
    comptime ABSENT: UInt8 = 1
    # The row is kept, for the reason given.
    comptime REFUSED: UInt8 = 2

    var _tag: UInt8
    var _kept: Kept

    def __init__(out self, tag: UInt8, kept: Kept):
        """A judgment of kind `tag`; `kept` is read only for `REFUSED`."""
        self._tag = tag
        self._kept = kept

    @staticmethod
    def retired() -> Self:
        """The row was deleted."""
        return Self(Self.RETIRED, Kept.Live)

    @staticmethod
    def absent() -> Self:
        """The host has no row."""
        return Self(Self.ABSENT, Kept.Live)

    @staticmethod
    def refused(kept: Kept) -> Self:
        """The row is kept, for `kept`."""
        return Self(Self.REFUSED, kept)

    def is_retired(self) -> Bool:
        """Whether the row was deleted."""
        return self._tag == Self.RETIRED

    def is_absent(self) -> Bool:
        """Whether the host has no row."""
        return self._tag == Self.ABSENT

    def is_refused(self) -> Bool:
        """Whether the row is kept."""
        return self._tag == Self.REFUSED

    def kept(self) -> Optional[Kept]:
        """The reason the row is kept; nothing unless refused."""
        if self._tag == Self.REFUSED:
            return Optional[Kept](self._kept)
        return Optional[Kept]()

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        return self._tag != Self.REFUSED or self._kept == other._kept
