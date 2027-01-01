# =============================================================================
# node_usage.mojo: the sink the server runs on: `js_usage`'s recorder and node
# series over a `js_state` `Store`.
#
# The port of crates/js-lease-server/src/usage_js.rs (the sink, without the open,
# which is open.mojo). A reading goes into the `Recorder`, which judges it (a
# lying node, a resend, a counter that went back) and keeps the node's minute
# being built. A flush moves the closed wall minutes into a `NodeBuffer` and
# writes the buffer through `NodeSeries`, as this instance (`InstanceTag`): a
# minute another instance sharing the store wrote first is kept beside its part,
# not over it. A minute leaves the buffer only when its write succeeded. A prune
# removes hours past `NODE_RETENTION_MINUTES`.
#
# The daily prune has two halves. The deletes of the shared rows (the node hours
# and the history records past retention) are a duty of the servers sharing the
# job store: the prune runs them only when it claims `usage-prune`
# (`JobStore.claim_duty`) for `USAGE_PRUNE_PERIOD_NS`, so one server deletes in a
# period and the others pass. A server whose usage rows are not in the job store
# (its own usage file, or no job service) is their one writer and deletes at each
# prune. The other half is this instance's own (the curves' day and the days its
# keys were used) and runs at every prune of every server. A failure of one half
# does not skip the other, and the first failure is raised (this instance's half
# first).
#
# The profile side: a run that ended cleanly goes into the `ProfileStore` under
# its key, which refits the key's curve; the daily prune tells the curves what
# day it is and writes the days keys were last used. The history side: the record
# of each ended allocation is written under its key in `EndedHistory` (once: a
# row already there is kept), and the daily prune also removes the records older
# than the retention.
#
# One mutex guards the recorder, the buffer and the profiles, and is held across
# the store's write in a flush: readings wait for it. The caller runs a flush
# where blocking is allowed.
#
# Differences from the Rust code:
# - `NodeUsage[S, I]` is generic over the state store `S` and the job store's id
#   source `I`, where Rust holds an `Arc<dyn Store>` and an `Arc<ServerJobs>`.
# - Rust's `NodeUsage::over` takes a `NameMap` (how admission finds the profile
#   name of a work key) and builds `ProfileCurves` over it. Mojo's `ProfileCurves`
#   is keyed by name alone and `MappedCurves` pairs it with a `KeyMap`, so `over`
#   takes no map; `curves()` is the handle on the set the profile store fills.
# - The mutex is a `SpinMutex`; it cannot be poisoned.
# - The sink's `tail` is always empty: it keeps no tail counters.
# =============================================================================

from std.memory import ArcPointer

from js_jobs import IdSource, JobStore
from js_state import Store
from js_types import HostId
from js_usage import (
    EndedHistory,
    EndedPage,
    EndedQuery,
    EndedRow,
    HostMinute,
    InstanceTag,
    KeyProfile,
    Limits,
    LoadIn,
    NoTail,
    NodeBuffer,
    NodeMinute,
    NodeSeries,
    Observation,
    ProfileCurves,
    ProfileError,
    ProfileKey,
    ProfileStore,
    Recorder,
    RunEnd,
    SinkCounters,
    UsageFault,
    UsageSink,
)
from sync import SpinMutex

comptime USAGE_PRUNE = "usage-prune"
"""The periodic duty of the deletes of the usage prune, as the servers claim it."""

comptime USAGE_PRUNE_PERIOD_NS: UInt64 = 23 * 3600 * 1_000_000_000
"""How long a claim of the usage prune keeps the other servers off it, in
nanoseconds: a day less an hour, so that the prune of each server's next day, run
at its first tick of the day, finds the claim of the day before due though the
servers' clocks and ticks are some minutes apart."""

comptime DEFAULT_HISTORY_RETENTION_DAYS: UInt64 = 90
"""The default of `--history-retention-days`."""

comptime MINUTES_PER_DAY: UInt64 = 1440
"""Minutes in a day."""

comptime MILLIS_PER_DAY: UInt64 = 86_400_000
"""Milliseconds in a day."""

comptime MILLIS_PER_MINUTE: UInt64 = 60_000
"""Milliseconds in a minute."""


def _saturating_mul(a: UInt64, b: UInt64) -> UInt64:
    """`a * b`, stopping at `UInt64.MAX`."""
    if a != 0 and b > UInt64.MAX // a:
        return UInt64.MAX
    return a * b


def fault_of[E: Writable](err: E) -> UsageFault:
    """The fault that carries the text of `err`, whatever store or sink error it
    is."""
    return UsageFault(String(err))


struct _Inner[S: Store](Movable):
    """What the sink's one mutex guards."""

    var mutex: SpinMutex
    var recorder: Recorder
    var buffer: NodeBuffer
    var profiles: ProfileStore[Self.S]

    def __init__(out self, var profiles: ProfileStore[Self.S]):
        self.mutex = SpinMutex()
        self.recorder = Recorder()
        self.buffer = NodeBuffer()
        self.profiles = profiles^


struct NodeUsage[S: Store, I: IdSource](UsageSink, Movable):
    """The node series over the state store `S`, as a `UsageSink`."""

    comptime Tail = NoTail

    var _store: ArcPointer[Self.S]
    var _curves: ProfileCurves
    var _inner: ArcPointer[_Inner[Self.S]]
    # How long a record of an ended allocation is kept, in milliseconds.
    var _history_retention_ms: UInt64
    # The instance the node series is written as; empty writes it as the one
    # writer.
    var _instance: Optional[InstanceTag]
    # The job store the prune's deletes claim the `usage-prune` duty of; empty
    # deletes at every prune.
    var _prune_duty: Optional[ArcPointer[JobStore[Self.S, Self.I]]]

    def __init__(
        out self,
        var store: ArcPointer[Self.S],
        budget_bytes: UInt64,
        today: UInt64,
    ) raises ProfileError:
        """The sink over `store`, keeping at most `budget_bytes` of profiles;
        `today` is the day (days since the epoch) the curves start from. Raises
        the profile store's error when its rows cannot be read."""
        var curves = ProfileCurves()
        var profiles = ProfileStore[Self.S].open(
            store.copy(), curves, budget_bytes, today
        )
        self._store = store^
        self._curves = curves^
        self._inner = ArcPointer[_Inner[Self.S]](_Inner[Self.S](profiles^))
        self._history_retention_ms = (
            DEFAULT_HISTORY_RETENTION_DAYS * MILLIS_PER_DAY
        )
        self._instance = Optional[InstanceTag]()
        self._prune_duty = Optional[ArcPointer[JobStore[Self.S, Self.I]]]()

    def writing_as(var self, var instance: InstanceTag) -> Self:
        """The same sink, writing the node series as the instance `instance`."""
        self._instance = Optional[InstanceTag](instance^)
        return self^

    def with_prune_duty(
        var self, var jobs: Optional[ArcPointer[JobStore[Self.S, Self.I]]]
    ) -> Self:
        """The same sink, its prune's deletes claimed by the `usage-prune` duty
        of `jobs` when there is one."""
        self._prune_duty = jobs^
        return self^

    def with_history_retention_days(var self, days: UInt64) -> Self:
        """The same sink, keeping a record of an ended allocation for `days`
        days (`DEFAULT_HISTORY_RETENTION_DAYS` unless set)."""
        self._history_retention_ms = _saturating_mul(days, MILLIS_PER_DAY)
        return self^

    def has_prune_duty(self) -> Bool:
        """Whether the prune's deletes are claimed by a job store's
        `usage-prune` duty."""
        return Bool(self._prune_duty)

    def _series(self) -> NodeSeries[Self.S]:
        """The node series over the store, as this instance when it has a
        name."""
        var series = NodeSeries[Self.S](self._store.copy())
        if self._instance:
            return series.with_instance(self._instance.value())
        return series^

    def _prune_claimed(self) raises UsageFault -> Bool:
        """Whether this server runs the prune's deletes now: always without a
        duty, else when it claims the `usage-prune` duty for
        `USAGE_PRUNE_PERIOD_NS`."""
        if not self._prune_duty:
            return True
        try:
            return self._prune_duty.value()[].claim_duty(
                String(USAGE_PRUNE), USAGE_PRUNE_PERIOD_NS
            )
        except e:
            raise fault_of(e)

    def _prune_store(self, now_minute: UInt64) raises UsageFault:
        """The prune's deletes of the shared rows: the node hours past retention
        and the history records older than the retention, when this server
        claims them."""
        if not self._prune_claimed():
            return
        try:
            _ = NodeSeries[Self.S](self._store.copy()).prune(now_minute)
        except e:
            raise fault_of(e)
        var now_ms = _saturating_mul(now_minute, MILLIS_PER_MINUTE)
        try:
            _ = EndedHistory[Self.S](self._store.copy()).prune(
                now_ms, self._history_retention_ms
            )
        except e:
            raise fault_of(e)

    def observe(
        self,
        host: HostId,
        epoch: UInt64,
        load: LoadIn,
        limits: Limits,
        now_minute: UInt64,
    ) -> Observation:
        """Takes the reading into the recorder."""
        ref st = self._inner[]
        st.mutex.lock()
        var out = st.recorder.observe(host, epoch, load, limits, now_minute)
        st.mutex.unlock()
        return out^

    def run_ended(self, end: RunEnd, now_minute: UInt64) raises UsageFault:
        """Teaches the profile store the run that ended cleanly."""
        ref st = self._inner[]
        var failure = Optional[UsageFault]()
        st.mutex.lock()
        try:
            _ = st.profiles.run_ended(
                end.key, end.series, now_minute // MINUTES_PER_DAY
            )
        except e:
            failure = Optional[UsageFault](fault_of(e))
        st.mutex.unlock()
        if failure:
            raise failure.take()

    def flush(self, now_minute: UInt64) raises UsageFault -> List[HostMinute]:
        """Closes the wall minutes that are over, writes every closed minute not
        yet written and returns the minutes this call closed. A minute whose
        write failed stays buffered; the failure is raised."""
        ref st = self._inner[]
        var failure = Optional[UsageFault]()
        st.mutex.lock()
        var due = st.recorder.node_minutes_due(now_minute)
        for i in range(len(due)):
            st.buffer.push(due[i].host, due[i].minute)
        try:
            _ = st.buffer.flush(self._series())
        except e:
            failure = Optional[UsageFault](fault_of(e))
        st.mutex.unlock()
        if failure:
            raise failure.take()
        return due^

    def prune(self, now_minute: UInt64) raises UsageFault:
        """This instance's half first (the curves' day and the days its keys
        were used), then the deletes of the shared rows when this server claims
        them; the first failure is raised, and a failure of one half does not
        skip the other."""
        ref st = self._inner[]
        var mine = Optional[UsageFault]()
        st.mutex.lock()
        st.profiles.curves().set_today(now_minute // MINUTES_PER_DAY)
        try:
            _ = st.profiles.persist_touches()
        except e:
            mine = Optional[UsageFault](fault_of(e))
        st.mutex.unlock()
        var shared = Optional[UsageFault]()
        try:
            self._prune_store(now_minute)
        except e:
            shared = Optional[UsageFault](e^)
        if mine:
            raise mine.take()
        if shared:
            raise shared.take()

    def node_rows(
        self, host: HostId, start: UInt64, end: UInt64, limit: Int
    ) raises UsageFault -> List[NodeMinute]:
        """The stored rows of `host` from minute `start` to `end`, oldest first,
        at most `limit`."""
        try:
            return NodeSeries[Self.S](self._store.copy()).read_range(
                host, start, end, limit
            )
        except e:
            raise fault_of(e)

    def key_profile(
        self, key: ProfileKey
    ) raises UsageFault -> Optional[KeyProfile]:
        """What is stored for `key`."""
        ref st = self._inner[]
        var failure = Optional[UsageFault]()
        var found = Optional[KeyProfile]()
        st.mutex.lock()
        try:
            found = st.profiles.profile(key)
        except e:
            failure = Optional[UsageFault](fault_of(e))
        st.mutex.unlock()
        if failure:
            raise failure.take()
        return found^

    def curves(self) -> Optional[ProfileCurves]:
        """The learned curves: the same set the profile store fills."""
        return Optional[ProfileCurves](self._curves.copy())

    def tail(self) -> Optional[ArcPointer[NoTail]]:
        """Keeps no tail counters."""
        return Optional[ArcPointer[NoTail]]()

    def allocation_ended(self, row: EndedRow) raises UsageFault:
        """Writes the record of an ended allocation, once."""
        try:
            _ = EndedHistory[Self.S](self._store.copy()).put(row)
        except e:
            raise fault_of(e)

    def ended_rows(
        self, from_ms: UInt64, to_ms: UInt64, limit: Int
    ) raises UsageFault -> List[EndedRow]:
        """The records of the allocations that ended from `from_ms` to `to_ms`,
        oldest first, at most `limit`."""
        try:
            return EndedHistory[Self.S](self._store.copy()).range(
                from_ms, to_ms, limit
            ).rows.copy()
        except e:
            raise fault_of(e)

    def ended_rows_after(
        self, query: EndedQuery
    ) raises UsageFault -> EndedPage:
        """One page of the history, as `query` asks for it."""
        try:
            return EndedHistory[Self.S](self._store.copy()).page(query)
        except e:
            raise fault_of(e)

    def counters(self) -> SinkCounters:
        """What the recorder has counted."""
        ref st = self._inner[]
        st.mutex.lock()
        var counts = st.recorder.counters()
        st.mutex.unlock()
        var out = SinkCounters()
        out.dropped = counts.dropped.copy()
        out.minutes_deduped = counts.minutes_deduped
        return out^
