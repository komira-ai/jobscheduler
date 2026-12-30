# =============================================================================
# js_job_service/tables.mojo -- the job service's reads and writes of the job
# tables, behind the gate
# =============================================================================
#
# The port of `JobApi::on_tables` and of the error mappings the groups of
# crates/js-lease-server/src/job_api/ share: `submit::not_written`,
# `submit::id_conflict`, `read::read_failed`, `read::unknown_job`, and of the
# gate. Every call a group makes of the job tables goes
# through a `Tables`: it takes a place of the gate (`STORE_CALLS` at most at
# once, each waiting `STORE_CALL_WAIT_NS` at most), runs the store call on the
# calling thread (decision D-g of step J28), and answers a store that fails as
# the group's calls answer it:
#
#   | the store                | a write                     | a read                      |
#   |--------------------------|-----------------------------|-----------------------------|
#   | too busy (UNAVAILABLE)   | UNAVAILABLE state-write-failed | UNAVAILABLE store-unavailable |
#   | any other failure        | INTERNAL state-write-failed    | INTERNAL internal             |
#   | an id of another job     | ALREADY_EXISTS job-id-conflict | (not reached)                 |
#
# The cause is logged at warn, never answered.
#
# Differences from the Rust code:
#
#   - The call is not handed to a pool for blocking calls: the store is shared
#     by threads and its calls wait for a session of the store lane, so the
#     call runs where it is made, and the place is held until it ends.
#   - The callback statuses of the jobs of an answer (read/statuses.rs, in
#     statuses.mojo) are read here, in one call of the tables, and in the same
#     call as the insert that needs them.
# =============================================================================

from std.memory import ArcPointer

from clock import Clock
from js_state import ResumeToken, Store, StoreError, StoreTime

from js_jobs import (
    IdSource,
    Inserted,
    JobClass,
    JobId,
    JobPage,
    JobRecord,
    JobState,
    JobStore,
    JobStoreError,
    LiveFilter,
    NewJob,
)

from js_job_service.gate import (
    Gate,
    Place,
    STORE_CALLS,
    STORE_CALL_WAIT_NS,
)
from js_job_service.log import CallLog
from js_job_service.status import CallStatus
from js_job_service.statuses import Statuses, asking, read as read_statuses
from js_proto.job import RefusalCode

comptime STATE_WRITE_FAILED = "state-write-failed"
"""The message of the status a failed write of the job tables answers."""

comptime STORE_UNAVAILABLE = "store-unavailable"
"""The message of UNAVAILABLE for a read of a store too busy to take it."""

comptime INTERNAL = "internal"
"""The message of INTERNAL for a read of the store that failed."""


def id_conflict() -> CallStatus:
    """The refusal of a job id that names a different job, or another client's
    job: ALREADY_EXISTS with the refusal `job-id-conflict`."""
    return CallStatus.refused(
        RefusalCode(RefusalCode.REFUSAL_CODE_JOB_ID_CONFLICT),
        String("the job id names a different job"),
    )


def duration_text(ns: UInt64) -> String:
    """A duration as Rust's `Debug` writes the ones this service holds:
    `0ns`, whole seconds as `10s`, whole milliseconds as `250ms`, else
    nanoseconds."""
    if ns == 0:
        return "0ns"
    if ns % 1_000_000_000 == 0:
        return String(ns // 1_000_000_000) + "s"
    if ns % 1_000_000 == 0:
        return String(ns // 1_000_000) + "ms"
    return String(ns) + "ns"


struct Recorded(Movable):
    """What an insert did, and the callback statuses read in the same call."""

    var inserted: Inserted
    var statuses: Statuses

    def __init__(out self, var inserted: Inserted, var statuses: Statuses):
        self.inserted = inserted^
        self.statuses = statuses^


struct Tables[S: Store, I: IdSource, K: Clock](Movable):
    """The job store behind the gate of the calls on the job tables."""

    var jobs: ArcPointer[JobStore[Self.S, Self.I]]
    """The job tables."""
    var clock: Self.K
    """The service's clock: the gate's wait is measured on it."""
    var gate: Gate
    """The places of the calls on the tables."""
    var log: CallLog
    """Where the causes of failed calls are logged."""

    def __init__(
        out self,
        jobs: ArcPointer[JobStore[Self.S, Self.I]],
        var clock: Self.K,
        log: CallLog,
    ):
        self.jobs = jobs
        self.clock = clock^
        self.gate = Gate(STORE_CALLS, STORE_CALL_WAIT_NS)
        self.log = log.copy()

    # -- errors ----------------------------------------------------------------

    def not_written(self, error: JobStoreError) -> CallStatus:
        """The answer to a store write that did not happen: `job-id-conflict`
        for an id that names another job, else `state-write-failed`,
        UNAVAILABLE when the store was only too busy to take it and INTERNAL
        otherwise; the cause is logged, never answered."""
        if error.is_job_id_conflict():
            return id_conflict()
        if error.is_store() and error.store_error.is_unavailable():
            self.log.warn(
                "a write of the job tables did not happen: the store is busy",
                String(error.store_error.message),
            )
            return CallStatus.unavailable(String(STATE_WRITE_FAILED))
        self.log.warn("a write of the job tables did not happen", String(error))
        return CallStatus.internal(String(STATE_WRITE_FAILED))

    def read_failed(self, error: JobStoreError) -> CallStatus:
        """The answer to a read of the store that failed: `store-unavailable`
        (UNAVAILABLE) when the store was only too busy to take it, else
        `internal`. The cause is logged, never answered."""
        self.log.warn("a read of the job tables failed", String(error))
        if error.is_store() and error.store_error.is_unavailable():
            return CallStatus.unavailable(String(STORE_UNAVAILABLE))
        return CallStatus.internal(String(INTERNAL))

    def failed(self, error: JobStoreError, write: Bool) -> CallStatus:
        """The answer to a failed store call: a write's or a read's."""
        if write:
            return self.not_written(error)
        return self.read_failed(error)

    # -- the gate --------------------------------------------------------------

    def place(self, write: Bool) raises CallStatus -> Place:
        """A place of the gate for a call on the tables; with none free within
        the gate's wait, raises as a store too busy to take the call does."""
        var taken = self.gate.take(self.clock)
        if not taken:
            var busy = JobStoreError.store(
                StoreError.unavailable(
                    "all "
                    + String(self.gate.size)
                    + " calls on the job tables stayed busy for "
                    + duration_text(self.gate.wait_ns)
                )
            )
            raise self.failed(busy, write)
        return taken.take()

    # -- the calls -------------------------------------------------------------

    def get_job(
        self, id: JobId, write: Bool
    ) raises CallStatus -> Optional[JobRecord]:
        """The job `id`, if there is one; a failure is answered as a write's
        when `write`, else as a read's."""
        var place = self.place(write)
        var found = Optional[JobRecord]()
        try:
            found = self.jobs[].get_job(id)
        except e:
            raise self.failed(e, write)
        place.held()
        return found^

    def now(self) raises CallStatus -> StoreTime:
        """The store's clock now, read as a read."""
        var place = self.place(False)
        var at = StoreTime(0)
        try:
            at = self.jobs[].now()
        except e:
            raise self.read_failed(e)
        place.held()
        return at

    def list_window(
        self,
        live: Bool,
        state: Optional[JobState],
        filter: LiveFilter,
        resume: Optional[ResumeToken],
        window: Int,
    ) raises CallStatus -> JobPage:
        """One window of a listing: of the jobs that have not ended through
        their index when `live`, else of the job table in `state` when one is
        given."""
        var place = self.place(False)
        var page = JobPage(List[JobRecord](), List[String](), None)
        try:
            if live:
                page = self.jobs[].list_live_jobs(resume, window, filter)
            else:
                page = self.jobs[].list_jobs(state, resume, window)
        except e:
            raise self.read_failed(e)
        place.held()
        return page^

    def statuses(self, jobs: List[JobRecord]) raises CallStatus -> Statuses:
        """The callback status of each job of `jobs` that asked for one, in one
        call of the tables; nothing is read when none did."""
        var asked = asking(jobs)
        if len(asked) == 0:
            return Statuses()
        var place = self.place(False)
        var statuses = Statuses()
        try:
            statuses = read_statuses(self.jobs[], asked)
        except e:
            raise self.read_failed(e)
        place.held()
        return statuses^

    def insert(
        self,
        new: NewJob,
        class_: JobClass,
        stored: Optional[JobRecord],
    ) raises CallStatus -> Recorded:
        """Records `new` as queued, in one transaction of the store, and reads
        the callback status of the job it returns in the same call of the
        tables; a status that cannot be read is left out."""
        var place = self.place(True)
        var made = Optional[Recorded]()
        try:
            var inserted = self.jobs[].insert_queued_classed(new, class_, stored)
            var records = List[JobRecord]()
            records.append(inserted.record.copy())
            var statuses = Statuses()
            try:
                statuses = read_statuses(self.jobs[], asking(records))
            except e:
                statuses = Statuses()
            made = Optional[Recorded](Recorded(inserted^, statuses^))
        except e:
            raise self.not_written(e)
        place.held()
        return made.take()

    def cancel(self, id: JobId) raises CallStatus -> JobRecord:
        """Asks the cancel of the job `id` in one transaction, made again for
        as long as it fails stale (the row it read moved before its commit):
        each such failure is another writer's commit to the job, so the cancel
        is decided on the job's newest state and never answered as a failed
        write for it."""
        var place = self.place(True)
        var landed = Optional[JobRecord]()
        var failure = Optional[JobStoreError]()
        while True:
            try:
                landed = Optional[JobRecord](self.jobs[].request_cancel(id))
                break
            except e:
                if not e.is_stale():
                    failure = Optional[JobStoreError](e^)
                    break
        if failure:
            raise self.not_written(failure.value())
        place.held()
        return landed.take()
