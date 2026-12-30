# =============================================================================
# hub.mojo: what a server keeps between heartbeats to feed the usage seam, and
# when it asks the sink to write and prune: the `UsageHub`.
#
# The port of crates/js-usage/src/hub.rs. The hub owns the sink and the key source.
# After the server accepted a heartbeat it calls `UsageHub.on_beat` on a thread that
# may block: the node's load is given to the sink, the lease minutes the sink had
# not seen are filed per lease, and the results the beat carried are read for runs
# that ended cleanly. The hub reads no wire type, no clock and no registry: a `Beat`
# is plain values, the wall minute is an argument, and "does the server hold this
# lease for this host" is a `LeaseHolds` the caller supplies. A load that is bad
# costs the usage data of that beat and nothing else.
#
# Whose minutes. A track is bound to the host that began it. A lease's minutes are
# filed only when `holds` says the server holds that lease for the host whose beat
# carried them (and, once filed, only from that host); such minutes are counted in
# `minutes_unheld`.
#
# Clean runs. A result accepted as `Finish.Clean` is a run that ended cleanly; one
# accepted as `Finish.Unclean` discards what was measured for its lease. The
# `KeySource` names the work a clean run did; with none, the run is counted
# (`runs_without_key`) and nothing is learned. The final partial minute of a lease
# rides on a later heartbeat, so a clean run is handed to the sink `GRACE_BEATS`
# heartbeats of its host after the one that carried its acknowledgement. The key is
# asked for when the acknowledgement is read and held with the run through its
# grace.
#
# Differences from the Rust code: Mojo has no panic, and the traits `UsageSink.observe` and
# `KeySource.key_of` do not raise, so these calls cannot fail. The Rust tests
# `a_panic_in_the_sink_leaves_the_hub_usable` and `a_panic_in_the_key_source_leaves_the_hub_usable`
# guard against a failure that does not exist here and are not ported.
#
# Locks. The one mutex of the books is a leaf: nothing is called while it is held
# but the key source, and it is never held across a call to the sink. `holds` is
# asked before the mutex is taken.
#
# Time. `UsageHub.tick` acts by the wall minute it is given: the sink is flushed
# every `FLUSH_EVERY_MINUTES` minutes, and pruned at the first tick and at each
# change of day.
#
# Ended allocations. The hub is an `AllocationLog`. Beside the tracks it keeps, per
# lease the server holds, what its beats carried (`Used`). When the registry hands
# the hub the row of an allocation that ended, the hub fills the row's `used` from
# them (when the row has none) and queues it, under its mutex only. Every tick
# writes the queue through the sink, oldest first (`UsageHub.write_history`); a row
# leaves the queue only once the sink has taken it. At most `MAX_PENDING_ENDED`
# rows are queued; past that the oldest is dropped and counted.
#
# The constants and the plain values (counters, beat, results) are in hub_types.mojo.
#
# Differences from the Rust code:
# - Mojo has no trait objects: `UsageHub[S: UsageSink, K: KeySource]` holds the sink
#   and the key source behind `ArcPointer`s. The hub's state is behind an
#   `ArcPointer` too (`HubState`), so `HubLog` (`UsageHub.log`) is a second handle
#   on the same queue that is an `AllocationLog` of its own.
# - `holds` is a `LeaseHolds` (a trait with one method) given to `on_beat`.
# - A `Beat` holds its host and its results by value.
# - Rust's `Result<_, UsageFault>` values are a value and an optional fault: `Flushed`
#   has `closed` and `fault`, `HistoryWritten` a count and a fault, `PruneRan` a
#   fault. A fault is raised by the calls that return a plain value.
# - There is no panic in Mojo, so Rust's `catch_unwind` around the sink's write of a
#   record is not here: a sink that cannot take a record raises `UsageFault`.
# - The mutex of the writes (`writing`) is a `SpinMutex` held for one `write_history`.
# - `Books.pending` is a list (Rust's `VecDeque`), at most `MAX_PENDING_ENDED` long.
# - The saturating add of the CPU sum is a plain add: at most 65536 minute indices of
#   at most 32 bits each.
# =============================================================================

from std.memory import ArcPointer

from js_types import HostId, LeaseId
from sync import SpinMutex

from ._ordered import OrderedMap, OrderedSet, map_eq
from .curves import ProfileCurves
from .history import AllocationId, AllocationLog, EndedRow, Used
from .input import ClockIn, LoadIn, MinuteIn
from .key import ProfileKey
from .minute import NodeMinute
from .profile_store import KeyProfile
from .recorder_types import DropReason, HostMinute, Limits
from .ring import RunMinute, RunSeries
from .sink import KeySource, RunEnd, SinkCounters, UsageFault, UsageSink
from .tail import TailSink, TailSinkCounters
from .hub_types import (
    AcceptedResult,
    Beat,
    BeatLoad,
    DroppedReadings,
    FLUSH_EVERY_MINUTES,
    Finish,
    Flushed,
    GRACE_BEATS,
    HistoryWritten,
    LeaseHolds,
    MAX_PENDING_ENDED,
    MAX_TRACKS,
    MINUTES_PER_DAY,
    PruneRan,
    TRACK_IDLE_MINUTES,
    Ticked,
    UsageCounters,
)
@fieldwise_init
struct MinuteSlot(ImplicitlyCopyable, Copyable, Movable):
    """The figures of one minute of a lease: the mean cores in thousandths and the
    working set maximum."""

    var cores: UInt32
    var ws: UInt64


@fieldwise_init
struct Track(Copyable, Movable):
    """A lease whose run is not over."""

    var host: HostId
    var minutes: OrderedMap[UInt16, MinuteSlot]
    var touched: UInt64


@fieldwise_init
struct Ending(Copyable, Movable):
    """A lease whose run ended cleanly and waits out its grace beats."""

    var host: HostId
    var key: ProfileKey
    var beats_left: UInt8
    var minutes: OrderedMap[UInt16, MinuteSlot]
    var touched: UInt64


@fieldwise_init
struct DropKey(Copyable, Movable, Comparable, Equatable):
    """A wall minute and a host: where readings were dropped."""

    var minute: UInt64
    var host: HostId

    def __eq__(self, other: Self) -> Bool:
        return self.minute == other.minute and self.host == other.host

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def __lt__(self, other: Self) -> Bool:
        if self.minute != other.minute:
            return self.minute < other.minute
        return self.host < other.host

    def __le__(self, other: Self) -> Bool:
        return not (other < self)

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not (self < other)


struct Measured(Copyable, Movable):
    """What a lease the server holds was measured to use so far."""

    var used: Used
    # The highest CPU each minute index of the lease came with. An index is one
    # minute of the mean however often, and in whatever order, it comes.
    var cpu_by_minute: OrderedMap[UInt16, UInt64]
    var touched: UInt64

    def __init__(out self, m: MinuteIn, now: UInt64):
        """What the first minute taken, `m`, measured."""
        self.used = Used(cpu_milli=0, memory_bytes=0, cpu_mean_milli=0)
        self.cpu_by_minute = OrderedMap[UInt16, UInt64]()
        self.touched = now
        self.add(m, now)

    def add(mut self, m: MinuteIn, now: UInt64):
        """Takes the minute `m` into the highest of each figure and into its
        index's CPU, and sets the mean CPU to the average over the indices
        taken."""
        var cpu = UInt64(m.mean_cores_milli)
        if cpu > self.used.cpu_milli:
            self.used.cpu_milli = cpu
        if m.working_set_max_bytes > self.used.memory_bytes:
            self.used.memory_bytes = m.working_set_max_bytes
        var slot = cpu
        var held = self.cpu_by_minute.get(m.minute)
        if held and held.value() > slot:
            slot = held.value()
        _ = self.cpu_by_minute.insert(m.minute, slot)
        var sum = UInt64(0)
        var all = self.cpu_by_minute.values()
        for i in range(len(all)):
            sum += all[i]
        self.used.cpu_mean_milli = sum // UInt64(len(all))
        self.touched = now


@fieldwise_init
struct Pending(Copyable, Movable):
    """A record of an ended allocation the sink has not written yet, with the
    number it was queued under."""

    var number: UInt64
    var row: EndedRow


@fieldwise_init
struct Due(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """Whether a flush and a prune are due."""

    var flush: Bool
    var prune: Bool

    def __eq__(self, other: Self) -> Bool:
        return self.flush == other.flush and self.prune == other.prune

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _merge(mut slots: OrderedMap[UInt16, MinuteSlot], m: MinuteIn):
    """Files the minute `m` into `slots`; a minute seen again (the last index
    repeats) keeps the larger value of each field."""
    var slot = MinuteSlot(cores=0, ws=0)
    var held = slots.get(m.minute)
    if held:
        slot = held.value()
    if m.mean_cores_milli > slot.cores:
        slot.cores = m.mean_cores_milli
    if m.working_set_max_bytes > slot.ws:
        slot.ws = m.working_set_max_bytes
    _ = slots.insert(m.minute, slot)


@fieldwise_init
struct Finished(Copyable, Movable):
    """A run whose grace is over, with its lease."""

    var lease: LeaseId
    var ending: Ending


def _idle(now: UInt64, touched: UInt64) -> Bool:
    """Whether a lease touched at `touched` has been idle past
    `TRACK_IDLE_MINUTES` at `now`."""
    var since = UInt64(0)
    if now > touched:
        since = now - touched
    return since > TRACK_IDLE_MINUTES


struct Books(Movable):
    """What is kept between beats, behind the hub's one mutex."""

    var running: OrderedMap[LeaseId, Track]
    var ending: OrderedMap[LeaseId, Ending]
    var drops: OrderedMap[DropKey, OrderedMap[DropReason, UInt32]]
    var counts: UsageCounters
    var last_flush: UInt64
    var last_prune_day: Optional[UInt64]
    # What each lease the server holds was measured to use, by the id of its
    # allocation.
    var used: OrderedMap[AllocationId, Measured]
    # Records of ended allocations the sink has not written yet, oldest first.
    var pending: List[Pending]
    # The number the next queued record gets.
    var next_pending: UInt64

    def __init__(out self, now_minute: UInt64):
        """Empty books, whose first flush falls due `FLUSH_EVERY_MINUTES` after
        `now_minute`."""
        self.running = OrderedMap[LeaseId, Track]()
        self.ending = OrderedMap[LeaseId, Ending]()
        self.drops = OrderedMap[DropKey, OrderedMap[DropReason, UInt32]]()
        self.counts = UsageCounters.zero()
        self.last_flush = now_minute
        self.last_prune_day = Optional[UInt64]()
        self.used = OrderedMap[AllocationId, Measured]()
        self.pending = List[Pending]()
        self.next_pending = 0

    def add_minutes(
        mut self,
        host: HostId,
        fresh: List[MinuteIn],
        held: OrderedSet[LeaseId],
        now: UInt64,
    ):
        """Files the fresh minutes of a beat of `host`: with the lease's ending
        when it has one, else with its running track, which is begun unless
        `MAX_TRACKS` are on file. A lease on file belongs to the host that began
        it; a new one is begun only for a lease in `held` (the leases the server
        holds for `host`)."""
        for i in range(len(fresh)):
            var m = fresh[i]
            var ending = self.ending.get(m.lease)
            if ending:
                if ending.value().host == host:
                    var e = ending.value().copy()
                    _merge(e.minutes, m)
                    _ = self.ending.insert(m.lease, e^)
                else:
                    self.counts.minutes_unheld += 1
                continue
            var full = len(self.running) >= MAX_TRACKS
            var on_file = self.running.get(m.lease)
            if on_file:
                if on_file.value().host == host:
                    var track = on_file.value().copy()
                    track.touched = now
                    _merge(track.minutes, m)
                    _ = self.running.insert(m.lease, track^)
                else:
                    self.counts.minutes_unheld += 1
            elif not held.contains(m.lease):
                self.counts.minutes_unheld += 1
            elif full:
                self.counts.minutes_refused += 1
            else:
                var track = Track(
                    host=host.copy(),
                    minutes=OrderedMap[UInt16, MinuteSlot](),
                    touched=now,
                )
                _merge(track.minutes, m)
                _ = self.running.insert(m.lease, track^)

    def note_used(
        mut self, fresh: List[MinuteIn], held: OrderedSet[LeaseId], now: UInt64
    ):
        """Takes the fresh minutes of the leases in `held` (those the server holds
        for the beat's host) into what each lease was measured to use. A lease not
        yet measured is begun only while fewer than `MAX_TRACKS` are."""
        for i in range(len(fresh)):
            var m = fresh[i]
            if not held.contains(m.lease):
                continue
            var full = len(self.used) >= MAX_TRACKS
            var id = AllocationId.of_lease(m.lease)
            var kept = self.used.get(id)
            if kept:
                var measured = kept.value().copy()
                measured.add(m, now)
                _ = self.used.insert(id^, measured^)
            elif not full:
                _ = self.used.insert(id^, Measured(m, now))

    def cap_pending(mut self):
        """Drops the oldest queued records of ended allocations past
        `MAX_PENDING_ENDED`, counting them."""
        while len(self.pending) > MAX_PENDING_ENDED:
            _ = self.pending.pop(0)
            self.counts.history_dropped += 1

    def beat_done(mut self, host: HostId) -> List[Finished]:
        """Counts one beat of `host` against the grace of its endings, and returns
        those whose grace is over."""
        var due = List[Finished]()
        var leases = self.ending.keys()
        for i in range(len(leases)):
            var ending = self.ending.get(leases[i]).value().copy()
            if ending.host != host:
                continue
            if ending.beats_left > 0:
                ending.beats_left -= 1
            if ending.beats_left == 0:
                _ = self.ending.remove(leases[i])
                due.append(Finished(lease=leases[i], ending=ending^))
            else:
                _ = self.ending.insert(leases[i], ending^)
        return due^

    def results[
        K: KeySource
    ](
        mut self,
        host: HostId,
        results: List[AcceptedResult],
        keys: ArcPointer[K],
        now: UInt64,
    ):
        """Reads the accepted results of a beat of `host`: a clean one moves its
        lease from running to ending (when the key source knows its key), an
        unclean one drops the lease's minutes."""
        for i in range(len(results)):
            var result = results[i].copy()
            var track = self.running.remove(result.lease)
            if not track:
                self.counts.runs_without_series += 1
                continue
            if result.finish == Finish.Unclean:
                continue
            var key = keys[].key_of(result.run_id)
            if key:
                _ = self.ending.insert(
                    result.lease,
                    Ending(
                        host=host.copy(),
                        key=key.value().copy(),
                        beats_left=GRACE_BEATS,
                        minutes=track.value().minutes.copy(),
                        touched=now,
                    ),
                )
            else:
                self.counts.runs_without_key += 1

    def expire(mut self, now: UInt64):
        """Forgets the leases no heartbeat has added to for
        `TRACK_IDLE_MINUTES`."""
        var running = self.running.keys()
        for i in range(len(running)):
            if _idle(now, self.running.get(running[i]).value().touched):
                _ = self.running.remove(running[i])
        var ending = self.ending.keys()
        for i in range(len(ending)):
            if _idle(now, self.ending.get(ending[i]).value().touched):
                _ = self.ending.remove(ending[i])
        var used = self.used.keys()
        for i in range(len(used)):
            if _idle(now, self.used.get(used[i]).value().touched):
                _ = self.used.remove(used[i])

    def due(mut self, now: UInt64) -> Due:
        """Whether a flush and a prune are due at wall minute `now`, and notes
        that they were asked for."""
        var since = UInt64(0)
        if now > self.last_flush:
            since = now - self.last_flush
        var flush = since >= FLUSH_EVERY_MINUTES
        if flush:
            self.last_flush = now
        var day = now // MINUTES_PER_DAY
        var prune = not self.last_prune_day or self.last_prune_day.value() != day
        self.last_prune_day = Optional[UInt64](day)
        return Due(flush=flush, prune=prune)

    def take_drops(
        mut self, now: UInt64
    ) -> OrderedMap[DropKey, OrderedMap[DropReason, UInt32]]:
        """The drops of the minutes before `now`, which no reading can add to any
        more."""
        var past = OrderedMap[DropKey, OrderedMap[DropReason, UInt32]]()
        var open = OrderedMap[DropKey, OrderedMap[DropReason, UInt32]]()
        for i in range(len(self.drops)):
            var key = self.drops.key_at(i)
            if key.minute < now:
                _ = past.insert(key^, self.drops.value_at(i))
            else:
                _ = open.insert(key^, self.drops.value_at(i))
        self.drops = open^
        return past^


def series_of(minutes: OrderedMap[UInt16, MinuteSlot]) -> RunSeries:
    """The series of a lease as the sink takes it."""
    var out = List[RunMinute]()
    var keys = minutes.keys()
    for i in range(len(keys)):
        var slot = minutes.get(keys[i]).value()
        out.append(
            RunMinute(
                minute=UInt32(keys[i]),
                cores_milli=slot.cores,
                ws_bytes=slot.ws,
            )
        )
    return RunSeries(minutes=out^, flags=0)


struct HubState(Movable):
    """The state of a hub behind its `ArcPointer`: the books and the two locks.
    Public so that the tests read the books; use the hub's methods otherwise."""

    # Guards the books; a leaf lock.
    var mutex: SpinMutex
    # Held for the length of one write of the history queue, so writes take
    # turns.
    var writing: SpinMutex
    var books: Books

    def __init__(out self, now_minute: UInt64):
        """The state of a hub made at wall minute `now_minute`."""
        self.mutex = SpinMutex()
        self.writing = SpinMutex()
        self.books = Books(now_minute)


def _queue_ended(state: ArcPointer[HubState], row: EndedRow):
    """Fills the row's `used` with what the hub measured of its lease, when the
    row has none, forgets that, and queues the row for the next tick to write.
    Takes the hub's mutex and nothing else: it never blocks on the sink."""
    ref st = state[]
    var queued = row.copy()
    st.mutex.lock()
    var measured = st.books.used.remove(queued.id)
    if not queued.used and measured:
        queued.used = Optional[Used](measured.value().used)
    var number = st.books.next_pending
    st.books.next_pending += 1
    st.books.pending.append(Pending(number=number, row=queued^))
    st.books.cap_pending()
    st.mutex.unlock()


struct HubLog(AllocationLog, Copyable):
    """A handle on a hub's queue of ended allocations that is the
    `AllocationLog` the registry is given: it takes the hub's mutex and nothing
    else, so it never blocks on the sink."""

    var _state: ArcPointer[HubState]

    def __init__(out self, var state: ArcPointer[HubState]):
        """A handle on the queue of `state`."""
        self._state = state^

    def ended(self, row: EndedRow):
        """Fills the row's `used` with what the hub measured of its lease, when
        the row has none, forgets that, and queues the row for the next tick."""
        _queue_ended(self._state, row)


struct UsageHub[S: UsageSink, K: KeySource](AllocationLog, Movable):
    """The usage side of a server: the sink, the key source, and what is kept
    between heartbeats. See the module header for the rules it keeps."""

    var _sink: ArcPointer[Self.S]
    var _keys: ArcPointer[Self.K]
    var _limits: Limits
    var _state: ArcPointer[HubState]

    def __init__(
        out self,
        var sink: ArcPointer[Self.S],
        var keys: ArcPointer[Self.K],
        limits: Limits,
        now_minute: UInt64,
    ):
        """The hub over `sink` and `keys`, for hosts the pool books as `limits`,
        made at wall minute `now_minute`: the first flush falls due
        `FLUSH_EVERY_MINUTES` after it."""
        self._sink = sink^
        self._keys = keys^
        self._limits = limits
        self._state = ArcPointer[HubState](HubState(now_minute))

    def state(self) -> ArcPointer[HubState]:
        """A handle on the hub's books and locks, for the tests of its
        bookkeeping."""
        return self._state.copy()

    def log(self) -> HubLog:
        """A second handle on the hub's queue of ended allocations, which is an
        `AllocationLog` of its own."""
        return HubLog(self._state.copy())

    def curves(self) -> Optional[ProfileCurves]:
        """The sink's learned curves, for admission; empty for a sink that learns
        none."""
        return self._sink[].curves()

    def counters(self) -> UsageCounters:
        """What has been counted so far, with the sink's own counts and its tail
        sink's."""
        ref st = self._state[]
        st.mutex.lock()
        var counts = st.books.counts.copy()
        st.mutex.unlock()
        counts.sink = self._sink[].counters()
        var tail = self._sink[].tail()
        if tail:
            counts.tail = tail.value()[].counters()
        else:
            counts.tail = TailSinkCounters.zero()
        return counts^

    def tail(self) -> Optional[ArcPointer[Self.S.Tail]]:
        """The sink's tail sink, for the registry's tail counters."""
        return self._sink[].tail()

    def note_records_dropped(self, n: UInt64):
        """Counts `n` records the caller left out of a beat before the hub saw it
        (a host id that is no id, a result whose lease id does not parse)."""
        ref st = self._state[]
        st.mutex.lock()
        st.books.counts.records_dropped += n
        st.mutex.unlock()

    def note_fault(self):
        """Counts a fault the caller met."""
        ref st = self._state[]
        st.mutex.lock()
        st.books.counts.faults += 1
        st.mutex.unlock()

    def on_beat[
        H: LeaseHolds
    ](self, beat: Beat, now_minute: UInt64, holds: H):
        """What a heartbeat that the server accepted tells the usage side, at
        wall minute `now_minute`. `holds` says whether the server holds a lease for
        a host. Blocks on the sink: call it where blocking is allowed."""
        ref st = self._state[]
        var fresh = List[MinuteIn]()
        if beat.load.kind == BeatLoad.REJECTED:
            st.mutex.lock()
            st.books.counts.loads_rejected += 1
            st.mutex.unlock()
        elif beat.load.kind == BeatLoad.READ:
            fresh = self._observe(
                beat.host,
                beat.epoch,
                beat.load.load,
                beat.load.records_dropped,
                now_minute,
            )
        # Asked before the books are taken: the caller's locks are never taken
        # under them.
        var leases = OrderedSet[LeaseId]()
        for i in range(len(fresh)):
            _ = leases.insert(fresh[i].lease)
        var held = OrderedSet[LeaseId]()
        var distinct = leases.keys()
        for i in range(len(distinct)):
            if holds.holds(distinct[i], beat.host):
                _ = held.insert(distinct[i])
        st.mutex.lock()
        st.books.add_minutes(beat.host, fresh, held, now_minute)
        st.books.note_used(fresh, held, now_minute)
        var finished = st.books.beat_done(beat.host)
        st.books.results(beat.host, beat.results, self._keys, now_minute)
        st.mutex.unlock()
        var learned = UInt64(0)
        for i in range(len(finished)):
            var end = RunEnd(
                key=finished[i].ending.key.copy(),
                lease=finished[i].lease,
                series=series_of(finished[i].ending.minutes),
            )
            try:
                self._sink[].run_ended(end, now_minute)
                learned += 1
            except:
                self.note_fault()
        st.mutex.lock()
        st.books.counts.runs_learned += learned
        st.mutex.unlock()

    def _observe(
        self,
        host: HostId,
        epoch: UInt64,
        load: LoadIn,
        records_dropped: UInt64,
        now: UInt64,
    ) -> List[MinuteIn]:
        """Gives one load to the sink; returns the lease minutes that are new."""
        var seen = self._sink[].observe(host, epoch, load, self._limits, now)
        ref st = self._state[]
        st.mutex.lock()
        st.books.counts.records_dropped += records_dropped
        var reason = seen.observed.reason()
        if reason:
            st.books.counts.loads_dropped += 1
            var key = DropKey(minute=now, host=host.copy())
            var tally = OrderedMap[DropReason, UInt32]()
            var held = st.books.drops.get(key)
            if held:
                tally = held.value().copy()
            var n = UInt32(0)
            var counted = tally.get(reason.value())
            if counted:
                n = counted.value()
            _ = tally.insert(reason.value(), n + 1)
            _ = st.books.drops.insert(key^, tally^)
        st.mutex.unlock()
        return seen.fresh.copy()

    def tick(self, now_minute: UInt64) -> Ticked:
        """What every tick of the server does for usage, at wall minute
        `now_minute`: flush when `FLUSH_EVERY_MINUTES` have passed since the last
        flush, and prune at the first tick and when the day changes. Blocks on
        the sink."""
        ref st = self._state[]
        st.mutex.lock()
        var due = st.books.due(now_minute)
        st.mutex.unlock()
        var flush = Optional[Flushed]()
        if due.flush:
            flush = Optional[Flushed](self.finish(now_minute))
        var prune = Optional[PruneRan]()
        if due.prune:
            try:
                self._sink[].prune(now_minute)
                prune = Optional[PruneRan](PruneRan(fault=Optional[UsageFault]()))
            except e:
                self.note_fault()
                prune = Optional[PruneRan](PruneRan(fault=Optional[UsageFault](e^)))
        return Ticked(flush=flush^, prune=prune^, history=self.write_history())

    def write_history(self) -> Optional[HistoryWritten]:
        """Writes the queued records of ended allocations through the sink, oldest
        first, until the queue is empty or one fails; a record leaves the queue
        only once the sink has taken it, so one that fails stays queued, with the
        ones after it, for the next call. One call writes at a time. Empty when
        nothing was queued. Every tick calls it; a caller calls it once more at
        shutdown. Blocks on the sink."""
        ref st = self._state[]
        st.writing.lock()
        var out = self._write_turn()
        st.writing.unlock()
        return out^

    def _write_turn(self) -> Optional[HistoryWritten]:
        """The writes of one `write_history`, with the `writing` lock held."""
        ref st = self._state[]
        var written = UInt64(0)
        while True:
            st.mutex.lock()
            var number = UInt64(0)
            var row = Optional[EndedRow]()
            if len(st.books.pending) > 0:
                number = st.books.pending[0].number
                row = Optional[EndedRow](st.books.pending[0].row.copy())
            st.mutex.unlock()
            if not row:
                if written > 0:
                    return Optional[HistoryWritten](
                        HistoryWritten(
                            written=written, fault=Optional[UsageFault]()
                        )
                    )
                return Optional[HistoryWritten]()
            try:
                self._sink[].allocation_ended(row.value())
            except e:
                st.mutex.lock()
                st.books.counts.history_failed += 1
                st.mutex.unlock()
                return Optional[HistoryWritten](
                    HistoryWritten(written=written, fault=Optional[UsageFault](e^))
                )
            st.mutex.lock()
            # Gone already if the queue overflowed while it was written.
            for i in range(len(st.books.pending)):
                if st.books.pending[i].number == number:
                    _ = st.books.pending.pop(i)
                    break
            st.books.counts.history_written += 1
            st.mutex.unlock()
            written += 1

    def finish(self, now_minute: UInt64) -> Flushed:
        """The flush at shutdown, whatever the schedule says. Flushes the sink,
        reports the node minutes it closed and the dropped readings of minutes
        that are over, and forgets the leases that no heartbeat has touched for a
        day. A failure is counted and returned in the result; the sink keeps what
        it could not write. Blocks on the sink."""
        var closed = List[HostMinute]()
        var fault = Optional[UsageFault]()
        try:
            closed = self._sink[].flush(now_minute)
        except e:
            self.note_fault()
            fault = Optional[UsageFault](e^)
        ref st = self._state[]
        st.mutex.lock()
        st.books.expire(now_minute)
        var past = st.books.take_drops(now_minute)
        st.mutex.unlock()
        var dropped = List[DroppedReadings]()
        for i in range(len(past)):
            var key = past.key_at(i)
            dropped.append(
                DroppedReadings(
                    minute=key.minute,
                    host=key.host.copy(),
                    reasons=past.value_at(i),
                )
            )
        return Flushed(closed=closed^, fault=fault^, dropped=dropped^)

    def node_rows(
        self, host: HostId, from_minute: UInt64, to_minute: UInt64, limit: Int
    ) raises UsageFault -> List[NodeMinute]:
        """The rows of `host` from minute `from_minute` to minute `to_minute`, at
        most `limit`, oldest first. A failure is counted and raised. Blocks on the
        sink."""
        try:
            return self._sink[].node_rows(host, from_minute, to_minute, limit)
        except e:
            self.note_fault()
            raise e^

    def key_profile(
        self, key: ProfileKey
    ) raises UsageFault -> Optional[KeyProfile]:
        """What is stored for `key`, or empty for a key never seen. A failure is
        counted and raised. Blocks on the sink."""
        try:
            return self._sink[].key_profile(key)
        except e:
            self.note_fault()
            raise e^

    def ended(self, row: EndedRow):
        """Fills the row's `used` with what the hub measured of its lease, when
        the row has none, forgets that, and queues the row for the next tick to
        write. Takes the hub's mutex and nothing else: it never blocks on the
        sink."""
        _queue_ended(self._state, row)
