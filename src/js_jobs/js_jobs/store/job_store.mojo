# =============================================================================
# job_store.mojo: `JobStore`, the job tables of jobscheduler over a state store.
#
# The port of the `JobStore` struct of crates/js-jobs/src/store.rs and of every
# public method its `impl` blocks carry in crates/js-jobs/src/store/*.rs. A
# `JobStore` holds one `_Core` (store/core.mojo); each method forwards in one
# line to the free function of the topic module that ports the Rust file the
# method is in (attempts.mojo ports attempts.rs, and so on), so the topic
# modules never import this one.
#
# Differences from the Rust code:
#   - The methods are grouped by topic module, in the order of the Rust files
#     of the `store` directory, and keep Rust's names. `Duration` arguments are
#     `UInt64` nanoseconds (`lease_ns`, `grace_ns`, `period_ns`).
#   - Rust's closures (`free_with`, `end_and_free_with`, `requeue_held`,
#     `fail_prepare_with`, `beat_node`, `beat_node_with`) are the traits
#     `Beside`, `NodeUpdate` and `BeatUpdate`, taken `mut`.
#   - `JobStore.new` reads and writes the schema row through the helpers of
#     `_io` over a core whose schema is filled in once the step is done; its
#     instance number is 64 random bits, not a process-wide counter.
#   - `with_retention`, `with_allocation_retention` and `with_log` take `var self`
#     and return a `JobStore`; `with_log` sets the sink the warnings go to.
#   - `guarded` and `guarded_absent` answer a `JobStore` that shares the store and
#     the state with this one, as the Rust views do.
#   - `backfill_live` (Rust `pub(crate)`), `place_claimed` and the index checks
#     `index_by_scan` and `index_entries` are methods, as the suite uses them.
# =============================================================================


from js_state import ResumeToken, Revision, Store, StoreTime, Txn, Version
from js_types import CallbackAnswer, CordonHolder, HostId, QueueNote
from js_types.cordon import Asker, Cordon
from std.memory import ArcPointer

from .._log import LogSink
from .._ordered import OrderedMap, OrderedSet
from ..attempt import AttemptRecord, AttemptRow
from ..callback import CallbackClaim, CallbackStatus
from ..class_ import JobClass
from ..error import JobStoreError
from ..ids import AllocationId, IdSource, InstanceId, JobId
from ..node import Beat, NodeHello, NodeRow, NodeState, Retire
from ..record import Booked, Capacity, HostBooking, HostTaint
from ..record_rows import AllocationRecord, DispatchMessage, JobRecord, MarkRecord
from ..result import JobEnd, Retention
from ..states import DispatchKind, EndReason, JobState, ScaleMark
from .cordons import CordonWrite, UncordonWrite
from .freed import FreedPage
from .held import HeldRequeue
from .host_rows import HostMarkRead
from .hosts import JobRows, LiveJob
from .index import Backfill
from .jobs import Beside, Inserted, JobPage, NewJob
from .live import LiveFilter
from .nodes import BeatUpdate, NodeUpdate, NodesRead
from .sizes import SizesOutcome, SizesPage, SizesWrite, StoredHead
from .table_changes import TableChanges
from .whole import Placement
from .whole_prepare import FailedPrepare
from .written import Written
from .attempts import (
    attempt_row as _attempt_row,
    retry_for_host_memory as _retry_for_host_memory,
    retry_for_memory as _retry_for_memory,
    retry_txn as _retry_txn,
)
from .callbacks import (
    answer_callback as _answer_callback,
    callback_status as _callback_status,
    callbacks_pending as _callbacks_pending,
    claim_callbacks as _claim_callbacks,
)
from .cordons import (
    cordon_host as _cordon_host,
    cordons as _cordons,
    restore_cordon as _restore_cordon,
    restore_cordons as _restore_cordons,
    uncordon_host as _uncordon_host,
)
from .dispatch import (
    ack_dispatch as _ack_dispatch,
    claim_dispatch as _claim_dispatch,
    dispatch_queue as _dispatch_queue,
)
from .duties import claim_duty as _claim_duty
from .ending import delete_swept as _delete_swept, end_job as _end_job, tick as _tick
from .ending_boot import (
    raise_at_boot as _raise_at_boot,
    raise_deadlines_at_boot as _raise_deadlines_at_boot,
)
from .freed import freed_page as _freed_page, freed_page_oldest_first as _freed_page_oldest_first
from .held import requeue_held as _requeue_held
from .host_rows import (
    host_marks as _host_marks,
    mark_host as _mark_host,
    read_host_mark as _read_host_mark,
    unmark_host as _unmark_host,
)
from .hosts import (
    end_and_free as _end_and_free,
    end_and_free_with as _end_and_free_with,
    live_on as _live_on,
    rows_of_jobs as _rows_of_jobs,
)
from .index_backfill import (
    backfill_indexes as _backfill_indexes,
    backfill_live as _backfill_live,
    index_by_scan as _index_by_scan,
    index_entries as _index_entries,
)
from .indexing import index_pass as _index_pass, open_indexes as _open_indexes
from .jobs import (
    booked_on as _booked_on,
    get_allocation as _get_allocation,
    get_job as _get_job,
    list_jobs as _list_jobs,
)
from .jobs_insert import (
    insert_queued as _insert_queued,
    insert_queued_after_get as _insert_queued_after_get,
    insert_queued_classed as _insert_queued_classed,
)
from .jobs_moves import (
    free as _free,
    free_with as _free_with,
    mark_releasing as _mark_releasing,
    place as _place,
    request_cancel as _request_cancel,
    requeue_failed_prepare as _requeue_failed_prepare,
    transition as _transition,
)
from .live import list_live_jobs as _list_live_jobs
from .marks import (
    delete_mark as _delete_mark,
    end_and_unmark as _end_and_unmark,
    get_mark as _get_mark,
    marks as _marks,
    put_mark as _put_mark,
    wait_for_hello as _wait_for_hello,
)
from .nodes import (
    beat_node as _beat_node,
    beat_node_with as _beat_node_with,
    hello_node as _hello_node,
    hello_node_in_pool as _hello_node_in_pool,
    live_nodes as _live_nodes,
    live_nodes_reusing as _live_nodes_reusing,
    nodes as _nodes,
    pool_admits as _pool_admits,
    read_node as _read_node,
    settle_node as _settle_node,
)
from .nodes_forget import (
    forget_node as _forget_node,
    forget_silent_nodes as _forget_silent_nodes,
    retire_node as _retire_node,
)
from .queue import live_allocations as _live_allocations, queued as _queued, unended as _unended
from .sizes import sizes_head as _sizes_head, sizes_rows as _sizes_rows, write_sizes as _write_sizes
from .status import note_queue as _note_queue
from .table_changes import feed_head as _feed_head, table_changes as _table_changes
from .taints import drop_taints as _drop_taints, host_taints as _host_taints
from .unclean import unclean_nodes as _unclean_nodes
from .whole import place_claimed as _place_claimed, place_with as _place_with
from .whole_prepare import (
    fail_prepare_with as _fail_prepare_with,
    restart_prepare as _restart_prepare,
    start_untainted as _start_untainted,
)
from .written_write import written as _written

from ..keys import SCHEMA
from ._io import get_row, now as _now, txn_plain
from .core import EndRecorder, SCHEMA_VERSION, _Core
from .ends import tell_ends as _tell_ends
from .`guard` import guarded as _guarded, guarded_absent as _guarded_absent
from .indexing import first_open
from .jobs import schema_of


struct JobStore[S: Store, I: IdSource](Movable):
    """The job, allocation, mark, taint, cordon and node tables, the dispatch
    queue and the callbacks over a state store `S`, minting ids from `I`. A
    method takes `self` immutably, so a store shared by threads is one
    `JobStore`; `guarded` and `guarded_absent` make views of it."""

    # What every operation works on: the store, the ids, the retention windows
    # and the state the guarded views share.
    var core: _Core[Self.S, Self.I]

    def __init__(out self, var core: _Core[Self.S, Self.I]):
        """The job store that works on `core`."""
        self.core = core^

    @staticmethod
    def new(
        store: ArcPointer[Self.S], var ids: Self.I
    ) raises JobStoreError -> Self:
        """The job store over `store`, minting ids from `ids`: reads the schema
        row (writing this build's with the first-open layout when there is none,
        or reading the row another store wrote first), then opens the indexes."""
        return Self.new_logged(store, ids^, LogSink())

    @staticmethod
    def new_logged(
        store: ArcPointer[Self.S], var ids: Self.I, log: LogSink
    ) raises JobStoreError -> Self:
        """`new`, with the line the opening of the indexes says (that the
        backfill read rows again) said to `log`, which the store keeps."""
        var core = _Core[Self.S, Self.I](store.copy(), ids^, SCHEMA_VERSION)
        core.set_log(log)
        var found = get_row(core, String(SCHEMA))
        if found:
            core.schema = schema_of(found)
        else:
            var mark = first_open(core.store[], SCHEMA_VERSION)
            if txn_plain(core, mark^).is_ok():
                core.schema = SCHEMA_VERSION
            else:
                core.schema = schema_of(get_row(core, String(SCHEMA)))
        _open_indexes(core)
        return Self(core^)

    def now(self) raises JobStoreError -> StoreTime:
        """The store's clock now."""
        return _now(self.core)

    def with_retention(var self, retention: Retention) -> Self:
        """This job store keeping each job that ends from now on for `retention`."""
        return Self(self.core.copy().with_retention(retention))

    def retention(self) -> Retention:
        """How long a job that ends from now on is kept after its end."""
        return self.core.retention

    def with_allocation_retention(var self, retention: Retention) -> Self:
        """This job store keeping each freed allocation for `retention`."""
        return Self(self.core.copy().with_allocation_retention(retention))

    def allocation_retention(self) -> Retention:
        """How long a freed allocation's row is kept after its free."""
        return self.core.allocation_retention

    def with_log(var self, sink: LogSink) -> Self:
        """This job store saying its warnings to `sink`."""
        return Self(self.core.copy().with_log(sink))

    def stored_schema(self) -> UInt32:
        """The schema version the store holds, which a later build may have raised."""
        return self.core.schema

    def guarded(self, host: HostId, at: Version) -> Self:
        """A view whose every write is conditional on the node row of `host` at `at`."""
        return Self(_guarded(self.core, host, at))

    def guarded_absent(self, host: HostId) -> Self:
        """A view whose every write is conditional on there being no node row of `host`."""
        return Self(_guarded_absent(self.core, host))

    def tell_ends(self, told: EndRecorder):
        """Has `told` record each job this store ends; a second call is ignored."""
        _tell_ends(self.core, told)

    # -- jobs_insert -----------------------------------------------------------

    def insert_queued(self, job: NewJob) raises JobStoreError -> Inserted:
        """Records a job as queued (design 5.3, steps 2 and 4)."""
        return _insert_queued(self.core, job)

    def insert_queued_after_get(
        self,
        job: NewJob,
        stored: Optional[JobRecord],
    ) raises JobStoreError -> Inserted:
        """`insert_queued` after the caller read the job of the id (`stored`)."""
        return _insert_queued_after_get(self.core, job, stored)

    def insert_queued_classed(
        self,
        job: NewJob,
        class_: JobClass,
        stored: Optional[JobRecord],
    ) raises JobStoreError -> Inserted:
        """`insert_queued` for a job of the class `class_`."""
        return _insert_queued_classed(self.core, job, class_, stored)

    # -- jobs_moves ------------------------------------------------------------

    def place(
        self,
        id: JobId,
        var host: HostId,
        booked: Booked,
    ) raises JobStoreError -> Tuple[JobRecord, AllocationRecord]:
        """Places a queued job on `host`, booking `booked`."""
        return _place(self.core, id, host^, booked)

    def transition(
        self,
        id: JobId,
        expected: JobState,
        next: JobState,
    ) raises JobStoreError -> JobRecord:
        """Moves a job from `expected` to `next` in one transaction."""
        return _transition(self.core, id, expected, next)

    def requeue_failed_prepare(
        self,
        id: JobId,
    ) raises JobStoreError -> Tuple[JobRecord, AllocationRecord]:
        """Requeues a job whose host failed to prepare."""
        return _requeue_failed_prepare(self.core, id)

    def request_cancel(self, id: JobId) raises JobStoreError -> JobRecord:
        """Records the request to cancel a job."""
        return _request_cancel(self.core, id)

    def mark_releasing(self, id: JobId) raises JobStoreError -> AllocationRecord:
        """Moves the allocation of a job to releasing."""
        return _mark_releasing(self.core, id)

    def free(self, id: JobId, reason: EndReason) raises JobStoreError -> AllocationRecord:
        """Frees the allocation of a job."""
        return _free(self.core, id, reason)

    def free_with[B: Beside](
        self,
        id: JobId,
        reason: EndReason,
        mut beside: B,
    ) raises JobStoreError -> AllocationRecord:
        """`free` with the rows `beside` gives for the freed allocation."""
        return _free_with(self.core, id, reason, beside)

    # -- jobs ------------------------------------------------------------------

    def get_job(self, id: JobId) raises JobStoreError -> Optional[JobRecord]:
        """The job `id`, if there is one."""
        return _get_job(self.core, id)

    def get_allocation(self, id: JobId) raises JobStoreError -> Optional[AllocationRecord]:
        """The allocation of the job `id`, if there is one."""
        return _get_allocation(self.core, id)

    def list_jobs(
        self,
        state: Optional[JobState],
        resume: Optional[ResumeToken],
        limit: Int,
    ) raises JobStoreError -> JobPage:
        """A page of jobs, those in `state` when given."""
        return _list_jobs(self.core, state, resume, limit)

    def booked_on(self, host: HostId) raises JobStoreError -> HostBooking:
        """What the live allocations on `host` book."""
        return _booked_on(self.core, host)

    # -- attempts --------------------------------------------------------------

    def retry_txn(
        self,
        id: JobId,
        var end: AttemptRecord,
        not_before: StoreTime,
    ) raises JobStoreError -> JobRecord:
        """Requeues a job after a failed attempt, not before `not_before`."""
        return _retry_txn(self.core, id, end^, not_before)

    def retry_for_memory(
        self,
        id: JobId,
        var end: AttemptRecord,
        booked: UInt64,
        at_least: UInt64,
    ) raises JobStoreError -> JobRecord:
        """Requeues a job that ran out of memory, with more."""
        return _retry_for_memory(self.core, id, end^, booked, at_least)

    def retry_for_host_memory(
        self,
        id: JobId,
        var end: AttemptRecord,
        booked: UInt64,
        at_least: UInt64,
    ) raises JobStoreError -> JobRecord:
        """Requeues a job its host ran out of memory for."""
        return _retry_for_host_memory(self.core, id, end^, booked, at_least)

    def attempt_row(self, id: JobId, attempt: UInt32) raises JobStoreError -> Optional[AttemptRow]:
        """The row of attempt `attempt` of a job."""
        return _attempt_row(self.core, id, attempt)

    # -- callbacks -------------------------------------------------------------

    def claim_callbacks(
        self,
        by: InstanceId,
        now: StoreTime,
        limit: Int,
    ) raises JobStoreError -> List[CallbackClaim]:
        """Claims up to `limit` due callbacks for `by`."""
        return _claim_callbacks(self.core, by, now, limit)

    def answer_callback(
        self,
        claim: CallbackClaim,
        answer: CallbackAnswer,
        now: StoreTime,
    ) raises JobStoreError:
        """Records the answer of a claimed callback."""
        _answer_callback(self.core, claim, answer, now)

    def callback_status(self, id: JobId) raises JobStoreError -> Optional[CallbackStatus]:
        """The state of the callback of a job."""
        return _callback_status(self.core, id)

    def callbacks_pending(self) raises JobStoreError -> UInt64:
        """How many callbacks are pending."""
        return _callbacks_pending(self.core)

    # -- cordons ---------------------------------------------------------------

    def cordon_host(
        self,
        host: HostId,
        lease_ns: UInt64,
        by: Asker,
    ) raises JobStoreError -> CordonWrite:
        """Cordons `host` for `lease_ns` nanoseconds."""
        return _cordon_host(self.core, host, lease_ns, by)

    def uncordon_host(
        self,
        host: HostId,
        holder: Optional[CordonHolder],
    ) raises JobStoreError -> UncordonWrite:
        """Lifts the cordon of `host`."""
        return _uncordon_host(self.core, host, holder)

    def cordons(self) raises JobStoreError -> OrderedMap[HostId, Cordon[UInt64]]:
        """The cordons in force."""
        return _cordons(self.core)

    def restore_cordon(self, host: HostId, held: Cordon[UInt64]) raises JobStoreError -> Bool:
        """Restores a cordon held before a restart."""
        return _restore_cordon(self.core, host, held)

    def restore_cordons(
        self,
        held: OrderedMap[HostId, Cordon[UInt64]],
    ) raises JobStoreError -> Bool:
        """Restores the cordons held before a restart, once."""
        return _restore_cordons(self.core, held)

    # -- dispatch --------------------------------------------------------------

    def dispatch_queue(self, host: HostId) raises JobStoreError -> List[DispatchMessage]:
        """The dispatch queue of `host`."""
        return _dispatch_queue(self.core, host)

    def claim_dispatch(
        self,
        host: HostId,
        claimer: String,
        lease_ns: UInt64,
    ) raises JobStoreError -> List[DispatchMessage]:
        """Hands out the messages of `host` to `claimer` for `lease_ns`."""
        return _claim_dispatch(self.core, host, claimer, lease_ns)

    def ack_dispatch(
        self,
        host: HostId,
        acks: List[Tuple[AllocationId, DispatchKind]],
    ) raises JobStoreError -> Int:
        """Deletes the acknowledged messages of `host`."""
        return _ack_dispatch(self.core, host, acks)

    # -- duties ----------------------------------------------------------------

    def claim_duty(self, duty: String, period_ns: UInt64) raises JobStoreError -> Bool:
        """Claims the periodic duty `duty` once per period."""
        return _claim_duty(self.core, duty, period_ns)

    # -- ending ----------------------------------------------------------------

    def end_job(self, id: JobId, end: JobEnd) raises JobStoreError -> JobRecord:
        """Ends a job."""
        return _end_job(self.core, id, end)

    def delete_swept(self, ids: List[JobId]) raises JobStoreError -> List[JobId]:
        """Deletes the jobs of `ids` past their retention."""
        return _delete_swept(self.core, ids)

    def tick(self) raises JobStoreError -> List[JobId]:
        """One pass of the sweeps; the ids of the jobs it deleted."""
        return _tick(self.core)

    # -- ending_boot -----------------------------------------------------------

    def raise_deadlines_at_boot(self, var txn: Txn, boot: StoreTime) raises JobStoreError -> Txn:
        """`txn` with the deadlines of the open jobs raised to `boot`."""
        return _raise_deadlines_at_boot(self.core, txn^, boot)

    def raise_at_boot(self, boot: StoreTime) raises JobStoreError -> Int:
        """Raises the deadlines of the open jobs to `boot`; how many rows."""
        return _raise_at_boot(self.core, boot)

    # -- freed -----------------------------------------------------------------

    def freed_page(
        self,
        resume: Optional[ResumeToken],
        limit: Int,
    ) raises JobStoreError -> FreedPage:
        """A page of freed runs, newest first."""
        return _freed_page(self.core, resume, limit)

    def freed_page_oldest_first(
        self,
        resume: Optional[ResumeToken],
        limit: Int,
    ) raises JobStoreError -> FreedPage:
        """A page of freed runs, oldest first."""
        return _freed_page_oldest_first(self.core, resume, limit)

    # -- held ------------------------------------------------------------------

    def requeue_held[B: Beside](
        self,
        id: JobId,
        var requeue: HeldRequeue,
        mut beside: B,
    ) raises JobStoreError -> Tuple[JobRecord, AllocationRecord]:
        """Requeues a job whose host refused its start."""
        return _requeue_held(self.core, id, requeue^, beside)

    # -- host_rows -------------------------------------------------------------

    def host_marks(self) raises JobStoreError -> OrderedMap[HostId, HostMarkRead]:
        """The scale marks of the hosts."""
        return _host_marks(self.core)

    def read_host_mark(self, host: HostId) raises JobStoreError -> Optional[HostMarkRead]:
        """The scale mark of `host`."""
        return _read_host_mark(self.core, host)

    def mark_host(
        self,
        host: HostId,
        mark: ScaleMark,
        seen: Optional[Version],
    ) raises JobStoreError -> Bool:
        """Marks `host`, at the version seen."""
        return _mark_host(self.core, host, mark, seen)

    def unmark_host(self, host: HostId, at: Version) raises JobStoreError -> Bool:
        """Deletes the mark of `host` at `at`."""
        return _unmark_host(self.core, host, at)

    # -- hosts -----------------------------------------------------------------

    def live_on(self, host: HostId) raises JobStoreError -> List[LiveJob]:
        """The live allocations on `host` with their jobs."""
        return _live_on(self.core, host)

    def rows_of_jobs(self, ids: List[JobId]) raises JobStoreError -> List[JobRows]:
        """The rows of each of `ids`."""
        return _rows_of_jobs(self.core, ids)

    def end_and_free(
        self,
        id: JobId,
        var end: JobEnd,
        reason: EndReason,
    ) raises JobStoreError -> Tuple[JobRecord, AllocationRecord]:
        """Ends a job and frees its allocation in one transaction."""
        return _end_and_free(self.core, id, end^, reason)

    def end_and_free_with[B: Beside](
        self,
        id: JobId,
        var end: JobEnd,
        reason: EndReason,
        mut beside: B,
    ) raises JobStoreError -> Tuple[JobRecord, AllocationRecord]:
        """`end_and_free` with the rows `beside` gives."""
        return _end_and_free_with(self.core, id, end^, reason, beside)

    # -- index_backfill --------------------------------------------------------

    def backfill_indexes(self) raises JobStoreError -> Backfill:
        """Brings every index in line with the rows."""
        return _backfill_indexes(self.core)

    def backfill_live(self) raises JobStoreError -> Backfill:
        """Brings the indexes of the live spaces in line with the rows."""
        return _backfill_live(self.core)

    def index_by_scan(self) raises JobStoreError -> OrderedSet[String]:
        """The index entries the rows call for."""
        return _index_by_scan(self.core)

    def index_entries(self) raises JobStoreError -> OrderedSet[String]:
        """The index entries stored."""
        return _index_entries(self.core)

    # -- indexing --------------------------------------------------------------

    def open_indexes(self) raises JobStoreError:
        """The open work of the indexes."""
        _open_indexes(self.core)

    def index_pass(self) raises JobStoreError:
        """One page of the index pass."""
        _index_pass(self.core)

    # -- live ------------------------------------------------------------------

    def list_live_jobs(
        self,
        after: Optional[ResumeToken],
        limit: Int,
        filter: LiveFilter,
    ) raises JobStoreError -> JobPage:
        """A page of live jobs that pass `filter`."""
        return _list_live_jobs(self.core, after, limit, filter)

    # -- marks -----------------------------------------------------------------

    def put_mark(self, var mark: MarkRecord) raises JobStoreError -> MarkRecord:
        """Writes the mark of a queued whole-host job."""
        return _put_mark(self.core, mark^)

    def get_mark(self, id: JobId) raises JobStoreError -> Optional[MarkRecord]:
        """The mark of a job."""
        return _get_mark(self.core, id)

    def marks(self) raises JobStoreError -> List[MarkRecord]:
        """Every mark."""
        return _marks(self.core)

    def wait_for_hello(self, id: JobId, host: HostId, by: StoreTime) raises JobStoreError -> Bool:
        """Marks a job as waiting for the hello of `host` by `by`."""
        return _wait_for_hello(self.core, id, host, by)

    def delete_mark(self, id: JobId) raises JobStoreError -> Bool:
        """Deletes the mark of a job."""
        return _delete_mark(self.core, id)

    def end_and_unmark(self, id: JobId, end: JobEnd) raises JobStoreError -> JobRecord:
        """Ends a job and deletes its mark in one transaction."""
        return _end_and_unmark(self.core, id, end)

    # -- nodes -----------------------------------------------------------------

    def read_node(self, host: HostId) raises JobStoreError -> Optional[NodeRow]:
        """The node row of `host`."""
        return _read_node(self.core, host)

    def hello_node(self, host: HostId, hello: NodeHello) raises JobStoreError -> NodeRow:
        """Records the hello of the agent of `host`."""
        return _hello_node(self.core, host, hello)

    def hello_node_in_pool(
        self,
        host: HostId,
        hello: NodeHello,
        cap: Int,
        grace_ns: UInt64,
    ) raises JobStoreError -> NodeRow:
        """`hello_node` that admits at most `cap` hosts to the pool."""
        return _hello_node_in_pool(self.core, host, hello, cap, grace_ns)

    def pool_admits(self, host: HostId, pool: String, cap: Int) raises JobStoreError -> Bool:
        """Whether `host` is admitted to `pool` of at most `cap` hosts."""
        return _pool_admits(self.core, host, pool, cap)

    def beat_node[U: NodeUpdate](
        self,
        host: HostId,
        epoch: UInt64,
        seq: Optional[UInt64],
        mut update: U,
    ) raises JobStoreError -> Beat:
        """Applies a heartbeat to the node row of `host`."""
        return _beat_node(self.core, host, epoch, seq, update)

    def beat_node_with[U: BeatUpdate](
        self,
        host: HostId,
        epoch: UInt64,
        seq: Optional[UInt64],
        mut update: U,
    ) raises JobStoreError -> Beat:
        """`beat_node` with an update that also gives the beat."""
        return _beat_node_with(self.core, host, epoch, seq, update)

    def nodes(self) raises JobStoreError -> NodesRead:
        """The store time and every node row."""
        return _nodes(self.core)

    # -- nodes_forget ----------------------------------------------------------

    def forget_silent_nodes(self, silent_for_ns: UInt64) raises JobStoreError -> List[HostId]:
        """Forgets the nodes silent for `silent_for_ns`."""
        return _forget_silent_nodes(self.core, silent_for_ns)

    # -- nodes -----------------------------------------------------------------

    def settle_node(
        self,
        row: NodeRow,
        var state: NodeState,
    ) raises JobStoreError -> Optional[NodeRow]:
        """Writes `state` to the node row read."""
        return _settle_node(self.core, row, state^)

    def live_nodes(self, grace_ns: UInt64) raises JobStoreError -> List[NodeRow]:
        """The nodes heard within `grace_ns`."""
        return _live_nodes(self.core, grace_ns)

    def live_nodes_reusing(
        self,
        grace_ns: UInt64,
        known: OrderedMap[HostId, NodeRow],
    ) raises JobStoreError -> List[NodeRow]:
        """`live_nodes`, reusing the rows of `known` that are unchanged."""
        return _live_nodes_reusing(self.core, grace_ns, known)

    # -- nodes_forget ----------------------------------------------------------

    def forget_node(self, host: HostId, at: Version) raises JobStoreError -> Bool:
        """Forgets the node `host` at `at`."""
        return _forget_node(self.core, host, at)

    def retire_node(self, host: HostId, grace_ns: UInt64) raises JobStoreError -> Retire:
        """Retires the node `host` when it holds nothing."""
        return _retire_node(self.core, host, grace_ns)

    # -- queue -----------------------------------------------------------------

    def queued(self) raises JobStoreError -> List[JobRecord]:
        """The queued jobs, in queue order."""
        return _queued(self.core)

    def unended(self) raises JobStoreError -> List[JobRecord]:
        """The jobs that have not ended."""
        return _unended(self.core)

    def live_allocations(self) raises JobStoreError -> List[AllocationRecord]:
        """The live allocations."""
        return _live_allocations(self.core)

    # -- sizes -----------------------------------------------------------------

    def sizes_head(self) raises JobStoreError -> Optional[StoredHead]:
        """The head of the sizes rows."""
        return _sizes_head(self.core)

    def sizes_rows(self, resume: Optional[ResumeToken]) raises JobStoreError -> SizesPage:
        """A page of the sizes rows."""
        return _sizes_rows(self.core, resume)

    def write_sizes(self, write: SizesWrite) raises JobStoreError -> SizesOutcome:
        """Writes the sizes rows."""
        return _write_sizes(self.core, write)

    # -- status ----------------------------------------------------------------

    def note_queue(
        self,
        id: JobId,
        notes: List[QueueNote],
    ) raises JobStoreError -> Optional[JobRecord]:
        """Applies queue notes to a queued job."""
        return _note_queue(self.core, id, notes)

    # -- table_changes ---------------------------------------------------------

    def feed_head(self) raises JobStoreError -> Optional[Revision]:
        """The head of the change feed."""
        return _feed_head(self.core)

    def table_changes(self, after: Revision) raises JobStoreError -> Optional[TableChanges]:
        """What changed in the job tables after `after`."""
        return _table_changes(self.core, after)

    # -- taints ----------------------------------------------------------------

    def host_taints(self) raises JobStoreError -> OrderedMap[HostId, HostTaint]:
        """The taints of the hosts."""
        return _host_taints(self.core)

    def drop_taints(self, kept: List[Tuple[HostId, JobId]]) raises JobStoreError:
        """Drops the taints not in `kept`."""
        _drop_taints(self.core, kept)

    # -- unclean ---------------------------------------------------------------

    def unclean_nodes(self) raises JobStoreError -> OrderedSet[HostId]:
        """The nodes that last left unclean."""
        return _unclean_nodes(self.core)

    # -- whole -----------------------------------------------------------------

    def place_with(
        self,
        id: JobId,
        var host: HostId,
        booked: Booked,
        var placement: Placement,
    ) raises JobStoreError -> Tuple[JobRecord, AllocationRecord]:
        """Places a job as `placement` says."""
        return _place_with(self.core, id, host^, booked, placement^)

    def place_claimed(
        self,
        id: JobId,
        host: HostId,
        booked: Booked,
        placement: Placement,
        capacity: Optional[Capacity],
    ) raises JobStoreError -> Tuple[JobRecord, AllocationRecord]:
        """Places a job as a claim of the store."""
        return _place_claimed(self.core, id, host, booked, placement, capacity)

    # -- whole_prepare ---------------------------------------------------------

    def fail_prepare_with[B: Beside](
        self,
        id: JobId,
        failed: FailedPrepare,
        mut beside: B,
    ) raises JobStoreError -> Tuple[JobRecord, AllocationRecord]:
        """Records a failed prepare of a whole-host job."""
        return _fail_prepare_with(self.core, id, failed, beside)

    def restart_prepare(
        self,
        id: JobId,
        deadline: StoreTime,
    ) raises JobStoreError -> AllocationRecord:
        """Moves the prepare deadline of an allocation."""
        return _restart_prepare(self.core, id, deadline)

    def start_untainted(self, id: JobId, host: HostId) raises JobStoreError -> JobRecord:
        """Starts a job on `host` if it is untainted."""
        return _start_untainted(self.core, id, host)

    # -- written_write ---------------------------------------------------------

    def written(self) raises JobStoreError -> Written:
        """What the store has written so far."""
        return _written(self.core)
