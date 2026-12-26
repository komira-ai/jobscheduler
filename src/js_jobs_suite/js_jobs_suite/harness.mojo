# =============================================================================
# harness.mojo: the store a suite check runs against (`Rig`): its clock, the
# wrapper that interferes with its commits, and the job store over the wrapper,
# with the writes the checks share.
#
# The port of crates/js-jobs/src/suite/harness.rs: `Rig`, `rig` and the methods
# `tick`, `queue`, `queue_spec`, `queue_portless`, `placed`, `running`, `raw`,
# `put_raw`, `delete_raw`, `reindex`, `other`, `minting`, `snapshot` and
# `job_rows`; and the restart that the checks of lifecycle.rs, logs.rs, marks.rs,
# retention.rs and scrub.rs make by hand (`Rig.restart`).
#
# Differences from the Rust code:
# - `Rig[B]` is generic over the back end `B` (the store type is `B.S`). The
#   wrapped store is a `Shared[B.S]` (shared.mojo), so a restart can take the
#   store out of it and put the restarted one back; the interference is an
#   `ArcPointer[Interfere[Shared[B.S]]]` and the job store is a
#   `JobStore[Interfere[Shared[B.S]], RandomIds]`. A second writer
#   (`other`) is a `JobStore[Shared[B.S], RandomIds]`.
# - `clock` is komira's `ManualClock`; the store keeps a copy that shares its
#   time, so `rig.clock.advance_ns(..)` moves the store's clock. Rust's
#   `clock.advance(Duration)` is `advance_ns(<ns>)` (see `secs`).
# - `snapshot` answers a `Snapshot` (its `rows` and its `stats`) where Rust
#   answers a tuple; two snapshots compare with `==`.
# - `restart(backend)` replaces the job store of the rig by a new one over the
#   restarted store, as the Rust checks build `JobStore::new(Arc::new(
#   backend.restart(store)), RandomIds)`; the interference stays as it is (the
#   checks that restart have armed none).
# - Every method raises a plain `Error` whose text is Rust's `expect` message
#   and the error that was refused.
# =============================================================================

from std.memory import ArcPointer

from clock import ManualClock
from js_state import CommitStats, Cond, Entry, Outcome, Txn, Versioned
from js_state_conformance import Backend
from js_types import JobId

from js_jobs.ids import IdSource, RandomIds
from js_jobs.keys import JOB
from js_jobs.record import DeclaredPort, JobSpec
from js_jobs.states import JobState
from js_jobs.store.job_store import JobStore
from js_jobs.store.jobs import Inserted, NewJob

from .fixtures import full_spec, host, job_id, secs, share
from .interfere import Interfere
from .shared import Shared


struct Snapshot(Copyable, Movable, Equatable, Writable):
    """Every row of the store and its commit counters, as `Rig.snapshot` read
    them (Rust's `(Vec<(String, Versioned)>, CommitStats)`)."""

    # Every row, in key order.
    var rows: List[Entry]
    # The commit counters.
    var stats: CommitStats

    def __init__(out self, var rows: List[Entry], stats: CommitStats):
        """A snapshot of `rows` and `stats`."""
        self.rows = rows^
        self.stats = stats

    def __eq__(self, other: Self) -> Bool:
        return self.rows == other.rows and self.stats == other.stats

    def keys(self) -> List[String]:
        """The key of every row, in order."""
        var out = List[String]()
        for i in range(len(self.rows)):
            out.append(self.rows[i].key.copy())
        return out^

    def write_to(self, mut writer: Some[Writer]):
        """Writes the number of rows and the counters."""
        writer.write("Snapshot { rows: ", len(self.rows), ", stats: ", self.stats, " }")


struct Rig[B: Backend](Movable):
    """A store under test: its clock, the wrapper that interferes with its
    commits, and the job store over the wrapper."""

    # The store's clock; the store keeps a copy that shares its time.
    var clock: ManualClock
    # The wrapped store.
    var store: ArcPointer[Interfere[Shared[Self.B.S]]]
    # The job store under test.
    var jobs: JobStore[Interfere[Shared[Self.B.S]], RandomIds]

    def __init__(
        out self,
        var clock: ManualClock,
        var store: ArcPointer[Interfere[Shared[Self.B.S]]],
        var jobs: JobStore[Interfere[Shared[Self.B.S]], RandomIds],
    ):
        """A rig of its three parts; `rig` makes one over a fresh store."""
        self.clock = clock^
        self.store = store^
        self.jobs = jobs^

    def tick(self):
        """Moves the clock on a second, so the next write's time differs from
        the last one's."""
        self.clock.advance_ns(secs(1))

    def queue(self, text: String) raises -> JobId:
        """Records a queued job `text` with the full spec."""
        return self.queue_spec(text, full_spec())

    def queue_spec(self, text: String, spec: JobSpec) raises -> JobId:
        """Records a queued job `text` with `spec`."""
        var made = Optional[Inserted]()
        try:
            made = Optional[Inserted](
                self.jobs.insert_queued(
                    NewJob(
                        id=Optional[JobId](job_id(text)),
                        spec=spec.copy(),
                        priority=0,
                        client=None,
                    )
                )
            )
        except e:
            raise Error("a fresh job is recorded: " + String(e))
        var inserted = made.take()
        if not inserted.created:
            raise Error("a fresh job is created")
        return inserted.record.id.copy()

    def queue_portless(self, text: String) raises -> JobId:
        """Records a queued job `text` with the full spec but no declared
        port, so that a claimed placement of it is not refused for a port
        another job on the host holds."""
        var spec = full_spec()
        spec.ports = List[DeclaredPort]()
        return self.queue_spec(text, spec)

    def placed(self, text: String) raises -> JobId:
        """Records the job `text` and places it on `host-a` with `share`."""
        var id = self.queue(text)
        try:
            _ = self.jobs.place(id, host("host-a"), share())
        except e:
            raise Error("a queued job is placed: " + String(e))
        return id^

    def running(self, text: String) raises -> JobId:
        """Records the job `text`, places it and moves it to running."""
        var id = self.placed(text)
        try:
            _ = self.jobs.transition(id, JobState.Placed, JobState.Starting)
        except e:
            raise Error("placed to starting: " + String(e))
        try:
            _ = self.jobs.transition(id, JobState.Starting, JobState.Running)
        except e:
            raise Error("starting to running: " + String(e))
        return id^

    def raw(self, key: String) raises -> Optional[Versioned]:
        """The raw row `key`, read through the interference."""
        try:
            return self.store[].get(key)
        except e:
            raise Error("the store is reachable: " + String(e))

    def put_raw(self, key: String, value: List[UInt8]) raises:
        """Writes `value` under `key` as it is, past the job store, and then
        indexes the tables as the tick's pass over the tables does
        (`reindex`): the row is what a later build, an earlier release or a
        hand left in the tables, which that pass indexes."""
        var inner = self.store[].inner()
        var outcome = Optional[Outcome]()
        try:
            outcome = Optional[Outcome](
                inner[].txn(Txn().put(key.copy(), value.copy(), Cond.any()))
            )
        except e:
            raise Error("the store is reachable: " + String(e))
        if not outcome.value().is_ok():
            raise Error("an unconditional put commits")
        self.reindex()

    def delete_raw(self, key: String) raises:
        """Removes the row `key`, past the job store, and then indexes the
        tables as `put_raw` does."""
        var inner = self.store[].inner()
        var outcome = Optional[Outcome]()
        try:
            outcome = Optional[Outcome](
                inner[].txn(Txn().delete(key.copy(), Cond.any()))
            )
        except e:
            raise Error("the store is reachable: " + String(e))
        if not outcome.value().is_ok():
            raise Error("an unconditional delete commits")
        self.reindex()

    def reindex(self) raises:
        """Runs the full index backfill (`JobStore.backfill_indexes`), past
        the interference, over rows written past the job store."""
        try:
            var jobs = JobStore[Shared[Self.B.S], RandomIds].new(
                self.store[].inner(), RandomIds()
            )
            _ = jobs.backfill_indexes()
        except e:
            raise Error("the backfill runs: " + String(e))

    def other(self) raises -> JobStore[Shared[Self.B.S], RandomIds]:
        """A second writer over the wrapped store: its commits pass the
        interference by, so it can commit between an operation's read and its
        commit (a hook runs one: see `Hook`)."""
        try:
            return JobStore[Shared[Self.B.S], RandomIds].new(
                self.store[].inner(), RandomIds()
            )
        except e:
            raise Error("a second writer opens: " + String(e))

    def minting[
        I: IdSource
    ](self, var ids: I) raises -> JobStore[Interfere[Shared[Self.B.S]], I]:
        """A job store over the wrapped store (interference included) minting
        from `ids`."""
        try:
            return JobStore[Interfere[Shared[Self.B.S]], I].new(
                self.store.copy(), ids^
            )
        except e:
            raise Error("a job store opens: " + String(e))

    def snapshot(self) raises -> Snapshot:
        """Every row and the commit counters."""
        try:
            var rows = self.store[].scan_prefix(String(""))
            return Snapshot(rows^, self.store[].commit_stats())
        except e:
            raise Error("the store is reachable: " + String(e))

    def job_rows(self) raises -> Int:
        """How many job rows there are."""
        try:
            return len(self.store[].scan_prefix(String(JOB)))
        except e:
            raise Error("the store is reachable: " + String(e))

    def restart(mut self, backend: Self.B) raises:
        """Crashes the store and opens the same durable state again
        (`Backend.restart`): the rows the store made durable are there, a
        second writer made by `other` sees the restarted store, and the job
        store of the rig is a new one over it."""
        var inner = self.store[].inner()
        var taken = inner[].take()
        var reopened = backend.restart(taken^)
        inner[].put(reopened^)
        try:
            self.jobs = JobStore[Interfere[Shared[Self.B.S]], RandomIds].new(
                self.store.copy(), RandomIds()
            )
        except e:
            raise Error("reopens: " + String(e))


def rig[B: Backend](backend: B) raises -> Rig[B]:
    """A fresh store of `backend` with a job store over it, on a clock at time
    zero."""
    var clock = ManualClock()
    var wrapped = Interfere[Shared[B.S]](Shared[B.S](backend.open(clock)))
    var store = ArcPointer[Interfere[Shared[B.S]]](wrapped^)
    try:
        var jobs = JobStore[Interfere[Shared[B.S]], RandomIds].new(
            store.copy(), RandomIds()
        )
        return Rig[B](clock^, store^, jobs^)
    except e:
        raise Error("the job store opens: " + String(e))
