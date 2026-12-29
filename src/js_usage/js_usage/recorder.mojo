# =============================================================================
# recorder.mojo: the pure state machine behind the node series and the lease
# minute feed.
#
# The port of `Recorder` of crates/js-usage/src/recorder.rs (its plain values
# are in `js_usage.recorder_types`, its private state in
# `js_usage._recorder_host`).
#
# `Recorder.observe` takes one reading per node at a time, judges it against
# the last one accepted, and answers with what to do: the node's CPU and working
# set go into the wall minute the caller names, and the lease minutes it carries
# come back deduplicated. It reads no clock and holds only ordered collections;
# time is the `now_wall_minute` argument.
#
# Time bases never mix. A reading's `mono_usec` is the node's own monotonic
# clock and is compared only with the same node's earlier readings, so two nodes
# whose clocks differ by hours do not interact. The wall minute is the server's,
# supplied by the caller.
#
# A reading is refused, never an error, when it cannot be trusted (see
# `DropReason`); the refusal is counted in `Counters`. The state is in memory:
# after a restart the first reading of each node only sets a baseline.
#
# A caller that keeps no node series builds the recorder with
# `Recorder.leases_only()`: the lease side behaves the same, but node minutes
# are never stored, so none pile up and `node_minutes_due` has nothing to drain.
#
# Differences from the Rust code:
# - The state of each node sits behind an `ArcPointer`, so a reading changes it
#   in place and `elapsed_minute` copies nothing; a `Recorder` is therefore not
#   copyable.
# - `observe` answers an `Observation`; `node_minutes_due` answers `HostMinute`
#   values; `counters` answers a copy.
# - The ended leases are an `OrderedSet` and a `List` in the order they ended (the
#   `VecDeque` of Rust).
# =============================================================================

from std.memory import ArcPointer

from js_types import HostId, LeaseId

from ._ordered import OrderedMap, OrderedSet
from ._recorder_host import (
    Accum,
    HostState,
    Reading,
    SeenKey,
    millis_of,
)
from .input import LoadIn, MinuteIn
from .minute import NodeMinute
from .recorder_types import (
    Counters,
    DropReason,
    HostMinute,
    IMPLAUSIBLE_FACTOR,
    Limits,
    MAX_ENDED_LEASES,
    MINUTE_USEC,
    Observation,
    Observed,
)


struct Recorder(Movable):
    """The state of every node a server hears from."""

    var _leases_only: Bool
    var _hosts: OrderedMap[HostId, ArcPointer[HostState]]
    var _ended: OrderedSet[LeaseId]
    var _ended_order: List[LeaseId]
    var _counters: Counters

    def __init__(out self):
        """A recorder that has heard from no node."""
        self._leases_only = False
        self._hosts = OrderedMap[HostId, ArcPointer[HostState]]()
        self._ended = OrderedSet[LeaseId]()
        self._ended_order = List[LeaseId]()
        self._counters = Counters()

    @staticmethod
    def leases_only() -> Self:
        """A recorder that has heard from no node and keeps lease series only:
        the run series, lease clocks and checks work as in `Recorder()`, but a
        reading's CPU and working set are not stored as node minutes, so
        `node_minutes_due` is always empty and memory does not grow with node
        minutes. For a caller that keeps no node series and so would never
        drain them."""
        var out = Self()
        out._leases_only = True
        return out^

    def observe(
        mut self,
        host: HostId,
        epoch: UInt64,
        load: LoadIn,
        limits: Limits,
        now_wall_minute: UInt64,
    ) -> Observation:
        """Judges `load`, the reading of node `host` under `epoch`, received in
        wall minute `now_wall_minute`. Returns what was done with the reading
        and the lease minutes that are new: a repeat of a `(lease, minute)`
        already seen is left out, except that a repeat of the tail minute is
        merged by maximum per field and returned when it raised any.

        The lease minutes of a first reading and of an epoch change are returned
        (they describe leases, not the counter that has no baseline); those of
        a reading refused as untrustworthy are not."""
        var reading = Reading(
            seq=load.seq, mono=load.mono_usec, cpu=load.cpu_usage_usec
        )
        var found = self._hosts.get(host)
        if not found:
            var handle = ArcPointer[HostState](HostState(epoch, reading))
            _ = self._hosts.insert(host.copy(), handle.copy())
            var minutes = handle[].take(
                load, now_wall_minute, self._ended, self._counters
            )
            return Observation(self._refuse(DropReason.NoBaseline), minutes^)
        var handle = found.take()
        if handle[].epoch != epoch:
            handle[] = HostState(epoch, reading)
            var minutes = handle[].take(
                load, now_wall_minute, self._ended, self._counters
            )
            return Observation(self._refuse(DropReason.EpochChanged), minutes^)
        return self._step(handle, reading, load, limits, now_wall_minute)

    def _step(
        mut self,
        handle: ArcPointer[HostState],
        reading: Reading,
        load: LoadIn,
        limits: Limits,
        now: UInt64,
    ) -> Observation:
        """The checks of a reading of a node that has a baseline under the same
        epoch, and the booking of an accepted one."""
        ref state = handle[]
        if reading.seq <= state.last.seq:
            return self._none(DropReason.SeqNotAbove)
        if reading.mono <= state.last.mono:
            state.last = reading
            return self._none(DropReason.ClockBack)
        if reading.cpu < state.last.cpu:
            state.last = reading
            return self._none(DropReason.CounterBack)
        var d_mono = UInt128(reading.mono - state.last.mono)
        var d_cpu = UInt128(reading.cpu - state.last.cpu)
        var factor = UInt128(IMPLAUSIBLE_FACTOR)
        if limits.threads != 0 and d_cpu > d_mono * UInt128(
            limits.threads
        ) * factor:
            return self._none(DropReason.ImpliedCoresOverFourXThreads)
        if limits.memory_bytes != 0 and UInt128(
            load.working_set_bytes
        ) > UInt128(limits.memory_bytes) * factor:
            return self._none(DropReason.MemoryOverFourXCapacity)
        state.last = reading
        if not self._leases_only:
            var running = OrderedSet[LeaseId]()
            for i in range(len(load.covered)):
                _ = running.insert(load.covered[i])
            for i in range(len(load.clocks)):
                _ = running.insert(load.clocks[i].lease)
            var acc = Accum.empty()
            var held = state.minutes.get(now)
            if held:
                acc = held.value().copy()
            acc.cpu_usec += d_cpu
            acc.mono_usec += d_mono
            if load.working_set_bytes > acc.ws_max:
                acc.ws_max = load.working_set_bytes
            var count = UInt32.MAX
            if UInt64(len(running)) < UInt64(UInt32.MAX):
                count = UInt32(UInt64(len(running)))
            if count > acc.leases:
                acc.leases = count
            _ = state.minutes.insert(now, acc^)
        var minutes = state.take(load, now, self._ended, self._counters)
        return Observation(Observed.Accepted, minutes^)

    def _none(mut self, reason: DropReason) -> Observation:
        """A refusal that returns no lease minutes."""
        return Observation(self._refuse(reason), List[MinuteIn]())

    def _refuse(mut self, reason: DropReason) -> Observed:
        """Counts a reading not used, for `reason`."""
        self._counters.count_drop(reason)
        return Observed.dropped(reason)

    def node_minutes_due(mut self, now_wall_minute: UInt64) -> List[HostMinute]:
        """The wall minutes before `now_wall_minute` that have readings, as
        rows, removed from the recorder. Rows come host by host, minute by
        minute."""
        var due = List[HostMinute]()
        for i in range(len(self._hosts)):
            var host = self._hosts.key_at(i)
            var handle = self._hosts.value_at(i)
            ref state = handle[]
            var later = state.minutes.split_off(now_wall_minute)
            var closed = state.minutes.copy()
            state.minutes = later^
            for j in range(len(closed)):
                var acc = closed.value_at(j)
                due.append(
                    HostMinute(
                        host=host.copy(),
                        minute=NodeMinute(
                            minute=closed.key_at(j),
                            cpu_millis=millis_of(acc.cpu_usec, acc.mono_usec),
                            ws_max_bytes=acc.ws_max,
                            leases=acc.leases,
                        ),
                    )
                )
        return due^

    def held_node_minutes(self) -> Int:
        """How many node minutes are held, not yet handed out by
        `node_minutes_due`; always 0 for a `leases_only` recorder."""
        var held = 0
        for i in range(len(self._hosts)):
            held += len(self._hosts.value_at(i)[].minutes)
        return held

    def forget_host(mut self, host: HostId):
        """Forgets a node, as when it leaves the pool. Its open minutes are
        lost."""
        _ = self._hosts.remove(host)

    def lease_ended(mut self, lease: LeaseId):
        """Reports that `lease` has ended: its result was accepted and its
        grace beats are over. On every host the recorder forgets the `(lease,
        minute)` records it holds for it at once, without waiting for them to
        age out.

        The lease is then remembered as ended, and a later reading that still
        carries a minute naming it adds nothing: the minute is left out of what
        `observe` returns and counted in `Counters.minutes_after_end`. Were it
        not, the forgotten records would take a late repeat for new and count
        the lease twice. Lease clocks are not touched. At most
        `MAX_ENDED_LEASES` ended leases are remembered, the least recently ended
        forgotten first; a reading naming a lease forgotten that way is judged
        as any other. Ending a lease already ended, or one the recorder holds
        nothing for, forgets nothing more (the latter is still remembered as
        ended). The same on a `leases_only` recorder."""
        for i in range(len(self._hosts)):
            var handle = self._hosts.value_at(i)
            ref state = handle[]
            var at = state.seen.lower_bound(SeenKey(lease=lease, minute=0))
            while at < len(state.seen) and state.seen.key_at(at).lease == lease:
                state.seen.remove_at(at)
        if self._ended.insert(lease):
            self._ended_order.append(lease)
            while len(self._ended_order) > MAX_ENDED_LEASES:
                var oldest = self._ended_order.pop(0)
                _ = self._ended.remove(oldest)

    def remembered_minutes(self, lease: LeaseId) -> Int:
        """How many `(lease, minute)` records are remembered for `lease`, over
        all nodes."""
        var count = 0
        for i in range(len(self._hosts)):
            var handle = self._hosts.value_at(i)
            ref state = handle[]
            var at = state.seen.lower_bound(SeenKey(lease=lease, minute=0))
            while at < len(state.seen) and state.seen.key_at(at).lease == lease:
                count += 1
                at += 1
        return count

    def remembered_ended(self) -> Int:
        """How many ended leases are remembered; at most `MAX_ENDED_LEASES`."""
        return len(self._ended)

    def elapsed_minute(self, host: HostId, lease: LeaseId) -> UInt32:
        """Whole minutes since `lease` started, on `host`'s own clock at its
        latest accepted reading, rounded down; 0 for a lease with no known
        start or a start after the reading."""
        var found = self._hosts.get(host)
        if not found:
            return 0
        var handle = found.take()
        ref state = handle[]
        var clock = state.clocks.get(lease)
        if not clock:
            return 0
        var elapsed = UInt64(0)
        if state.last.mono > clock.value().started:
            elapsed = (state.last.mono - clock.value().started) // MINUTE_USEC
        if elapsed > UInt64(UInt32.MAX):
            return UInt32.MAX
        return UInt32(elapsed)

    def counters(self) -> Counters:
        """What has been counted (a copy)."""
        return self._counters.copy()
