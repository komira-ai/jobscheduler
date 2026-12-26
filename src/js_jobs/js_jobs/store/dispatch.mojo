# =============================================================================
# dispatch.mojo: the dispatch queue (`docs/design/multi-instance.md` section
# 0.2): the messages `dispatch/<host>/<seq>` that tell a host's agent to start
# or stop one allocation, handed out by any server and deleted when the agent
# acknowledges them.
#
# The port of crates/js-jobs/src/store/dispatch.rs.
#   - A start is written in the transaction that books the host for a job that
#     starts on its placement (`with_start`), and, for a whole-host job, in the
#     transaction that moves it from placed to starting (`start_on_move`).
#   - A stop is written in the transaction that asks for a placed job's cancel
#     or that ends a job by the server's own decision (`queue_stop`,
#     `stop_on_cancel`), only when the start may have reached the host.
#   - Every end deletes the job's start; the retention sweep deletes the rest of
#     a job's messages with its row (`drop_messages`).
#   - A claim (`claim_dispatch`) takes each due message of a host in its own
#     claimed transaction and holds it for a lease on the store's clock.
#   - An acknowledgement (`ack_dispatch`) deletes the messages that were handed
#     out.
# A row this build cannot read is left as it is and logged.
#
# Differences from the Rust code:
#   - Each `JobStore` method and each `pub(super)` helper is a free function
#     over a `_Core`; those the other topic modules call say "for the store".
#   - A `Duration` is a `UInt64` count of nanoseconds (`lease_ns`), and a
#     `StoreTime` is nanoseconds, so `millis` is `ns / 1_000_000` and cannot
#     saturate: the largest time sends 18446744073709 ms, where Rust's
#     `Duration::from_secs(u64::MAX)` saturated to `u64::MAX`.
#   - The tuple `Queued` is the struct `QueuedMessage`; `BTreeSet`s are
#     `OrderedSet`s, and the set of acknowledged names is searched linearly.
#   - A decider that fails keeps its error (`Decided.failed`), and `claim_one`
#     raises it after the store call, with Rust's order: a committed claim wins
#     over a failure.
#   - `read_allocation` and `allocation_at` belong to store.rs; the private
#     `_read_allocation` and `_allocation_at` here do what they do.
#   - `readable` takes the core, to log through its sink.
# =============================================================================

from js_state import Cond, Entry, Store, StoreTime, Txn, TxnRead, Version
from js_types import HostId, JobId
from js_wire import JobStartSpec

from .._log import LogField, LogLevel
from .._ordered import OrderedSet
from ..codec.alloc_row import decode_allocation
from ..codec.dispatch_fields import decode_dispatch, encode_dispatch
from ..codec.error import DecodeError
from ..error import JobStoreError
from ..ids import AllocationId, IdSource
from ..keys import allocation as allocation_key
from ..keys import dispatch as dispatch_key
from ..keys import dispatch_prefix
from ..record_rows import AllocationRecord, DispatchMessage, JobRecord
from ..result import JobEnd
from ..states import AllocationStep, DispatchKind, JobState, StartFailure
from ._io import (
    CheckedDecider,
    Decided,
    claim_decide,
    get_row,
    now,
    scan_prefix,
    view_get,
    write,
)
from .core import _Core


@fieldwise_init
struct QueuedMessage(Copyable, Movable):
    """A message of the queue as read: its key, its version and the message
    (Rust's tuple `Queued`)."""

    var key: String
    var version: Version
    var message: DispatchMessage


@fieldwise_init
struct _AllocationRead(Copyable, Movable):
    """An allocation row as read."""

    var allocation: AllocationRecord
    var version: Version


def message_key(message: DispatchMessage) -> String:
    """The key of `message`."""
    return dispatch_key(
        message.host, message.queued_at, message.allocation_id, message.kind
    )


def message_at(key: String, value: List[UInt8]) raises DecodeError -> DispatchMessage:
    """The message the row `key` holds: a row under another message's key is
    `DecodeError.wrong_key`."""
    var message = decode_dispatch(value)
    if key != message_key(message):
        raise DecodeError.wrong_key()
    return message^


def readable[
    S: Store, I: IdSource
](core: _Core[S, I], rows: List[Entry]) -> List[QueuedMessage]:
    """The messages of `rows`, in their order; a row this build cannot read is
    left out and logged."""
    var read = List[QueuedMessage]()
    for i in range(len(rows)):
        try:
            var message = message_at(rows[i].key, rows[i].row.value)
            read.append(
                QueuedMessage(
                    key=rows[i].key.copy(),
                    version=rows[i].row.version,
                    message=message^,
                )
            )
        except why:
            var fields = List[LogField]()
            fields.append(LogField("key", rows[i].key.copy()))
            fields.append(LogField("why", String(why)))
            core.say_fields(
                LogLevel.Warn,
                "a dispatch message this build cannot read is left as it is",
                fields,
            )
    return read^


def put_message(
    var txn: Txn, message: DispatchMessage, cond: Cond
) raises JobStoreError -> Txn:
    """`txn` with a put of `message` under its key, on `cond`."""
    return txn^.put(message_key(message), encode_dispatch(message), cond)


def told_by_host(end: JobEnd) -> Bool:
    """Whether `end` is one the host reported, so the host has already acted on
    it and is sent no stop: an exit, a stop at the wall limit or for memory (the
    agent enforces both), a kill for its host's memory (the kernel's, which the
    agent saw), a failed input, and the agent's own refusal of the start. For
    the store."""
    var tag = end.tag()
    if (
        tag == JobEnd.EXITED
        or tag == JobEnd.WALL_LIMIT
        or tag == JobEnd.MEMORY
        or tag == JobEnd.HOST_MEMORY
        or tag == JobEnd.INPUT_FAILED
        or tag == JobEnd.REFUSED
    ):
        return True
    if tag == JobEnd.FAILED_TO_START:
        var failure = end.state().failure().value()
        return (
            failure == StartFailure.AgentRefused
            or failure == StartFailure.InputUnavailable
        )
    return False


def millis(at: StoreTime) -> UInt64:
    """The time in milliseconds since the clock's origin of `at`, as a start's
    placement time is sent."""
    return at.ns // 1_000_000


def with_start(
    var txn: Txn,
    allocation: AllocationRecord,
    body: Optional[JobStartSpec],
    now: StoreTime,
) raises JobStoreError -> Txn:
    """`txn` with the start of `allocation` queued at `now`, when its job starts
    on its placement (a whole-host job starts once its host is ready,
    `start_on_move`). `body` is the start the agent is sent, given its job id,
    allocation id and placement time here. For the store."""
    if allocation.booked.is_whole_host():
        return txn^
    var start = Optional[JobStartSpec]()
    if body:
        var spec = body.value().copy()
        spec.vm_outputs = List[String]()
        spec.job_id = allocation.job.as_str()
        spec.allocation_id = String(allocation.allocation_id)
        spec.placed_at_ms = Optional[UInt64](millis(now))
        start = Optional[JobStartSpec](spec^)
    var message = DispatchMessage.new(DispatchKind.Start, allocation, now)
    message.start = start^
    return put_message(txn^, message, Cond.absent())


struct _DecideClaim(CheckedDecider, Copyable, Movable):
    """The decision of one claim of the message `key` for `claimer`, on what its
    view shows at `at`: the transaction that holds it until `until`, and the
    message as it then stands (`taken`)."""

    var key: String
    var claimer: String
    var at: StoreTime
    var until: StoreTime
    var taken: Optional[DispatchMessage]

    def __init__(
        out self, key: String, claimer: String, at: StoreTime, until: StoreTime
    ):
        self.key = key.copy()
        self.claimer = claimer.copy()
        self.at = at
        self.until = until
        self.taken = None

    def decide[
        R: TxnRead
    ](mut self, mut view: R) raises JobStoreError -> Optional[Txn]:
        var row = view_get(view, self.key)
        var message = Optional[DispatchMessage]()
        if row:
            try:
                message = Optional[DispatchMessage](
                    message_at(self.key, row.value().value)
                )
            except:
                message = None
        # A claimed key with no live row never reaches a decision (the store
        # answers `Held`); a row that went is declined as one that is not due
        # is.
        if not row or not message or not message.value().is_due(self.at):
            return None
        var claimed = message.take()
        claimed.claimed_by = Optional[String](self.claimer.copy())
        claimed.claim_until = Optional[StoreTime](self.until)
        var txn = put_message(
            Txn(), claimed, Cond.version(row.value().version)
        )
        self.taken = Optional[DispatchMessage](claimed^)
        return Optional[Txn](txn^)


def queue_of[
    S: Store, I: IdSource
](core: _Core[S, I], host: HostId) raises JobStoreError -> List[QueuedMessage]:
    """The readable messages of `host`, in queue order. For the store."""
    return readable(core, scan_prefix(core, dispatch_prefix(host)))


def dispatch_queue[
    S: Store, I: IdSource
](core: _Core[S, I], host: HostId) raises JobStoreError -> List[DispatchMessage]:
    """Every message queued for `host` that this build can read, in the order
    the agent takes them, whether handed out or not. Raises `Store`."""
    var queued = queue_of(core, host)
    var messages = List[DispatchMessage]()
    for i in range(len(queued)):
        messages.append(queued[i].message.copy())
    return messages^


def _claim_one[
    S: Store, I: IdSource
](
    core: _Core[S, I], key: String, claimer: String, at: StoreTime, until: StoreTime
) raises JobStoreError -> Optional[DispatchMessage]:
    """One claim of `claim_dispatch`: the message `key` as claimed, or nothing
    when it was not."""
    var decided = Decided[_DecideClaim](_DecideClaim(key, claimer, at, until))
    var claim = List[String]()
    claim.append(key.copy())
    var outcome = claim_decide(core, claim, decided)
    if outcome.is_committed() and decided.inner.taken:
        return decided.inner.taken.copy()
    if decided.failed:
        raise decided.failed.value().copy()
    return Optional[DispatchMessage]()


def claim_dispatch[
    S: Store, I: IdSource
](
    core: _Core[S, I], host: HostId, claimer: String, lease_ns: UInt64
) raises JobStoreError -> List[DispatchMessage]:
    """Hands out the messages of `host` that are due when the store's clock is
    read: each one never handed out, or whose last hand-out's hold ended before
    that reading (`DispatchMessage.is_due`). Each is claimed in a transaction of
    its own on its locked row and read again there, so a message another server
    holds or has just claimed is left to it. A claimed message takes `claimer`
    as `claimed_by` and the reading plus `lease_ns` as `claim_until`. Returns
    the messages it claimed, as written, in queue order. Raises `Store`, also
    when the store's clock cannot be read; what was claimed before the failure
    stays claimed until its lease ends."""
    var at = now(core)
    var until = at.saturating_add(lease_ns)
    var claimed = List[DispatchMessage]()
    var queued = queue_of(core, host)
    for i in range(len(queued)):
        if queued[i].message.is_due(at):
            var one = _claim_one(core, queued[i].key, claimer, at, until)
            if one:
                claimed.append(one.take())
    return claimed^


def ack_dispatch[
    S: Store, I: IdSource
](
    core: _Core[S, I],
    host: HostId,
    acks: List[Tuple[AllocationId, DispatchKind]],
) raises JobStoreError -> Int:
    """The agent of `host` acknowledges the messages `acks` names, each by its
    allocation and its kind: every message of the host so named that was handed
    out (`claimed_by`) is deleted, in one transaction, and their number
    returned. A name with no such message changes nothing, and neither does a
    message not yet handed out. Raises `Store`; nothing is deleted then."""
    var txn = Txn()
    var acked = 0
    var queued = queue_of(core, host)
    for i in range(len(queued)):
        ref message = queued[i].message
        var named = False
        for j in range(len(acks)):
            if acks[j][0] == message.allocation_id and acks[j][1] == message.kind:
                named = True
        if message.claimed_by is not None and named:
            # A message's key is never used again, so whatever claim it holds
            # now, it is the message the agent saw: the delete needs no
            # precondition.
            txn = txn^.delete(queued[i].key.copy(), Cond.any())
            acked += 1
    if acked > 0:
        # A delete with no precondition has nothing to conflict on.
        _ = write(core, txn^)
    return acked


def _allocation_at(
    key: String, value: List[UInt8]
) raises JobStoreError -> AllocationRecord:
    """The allocation the row `key` holds (store.rs `allocation_at`)."""
    try:
        var allocation = decode_allocation(value)
        if key != allocation_key(allocation.job):
            raise DecodeError.wrong_key()
        return allocation^
    except why:
        raise JobStoreError.row(key, why)


def _read_allocation[
    S: Store, I: IdSource
](core: _Core[S, I], id: JobId) raises JobStoreError -> Optional[_AllocationRead]:
    """The allocation row of job `id` with its version (store.rs
    `read_allocation`)."""
    var key = allocation_key(id)
    var row = get_row(core, key)
    if not row:
        return Optional[_AllocationRead]()
    return Optional[_AllocationRead](
        _AllocationRead(
            allocation=_allocation_at(key, row.value().value),
            version=row.value().version,
        )
    )


def start_on_move[
    S: Store, I: IdSource
](
    core: _Core[S, I],
    var txn: Txn,
    job: JobRecord,
    next: JobState,
    at: StoreTime,
) raises JobStoreError -> Txn:
    """`txn`, which moves `job` (as read) to `next` at `at`, with the start of
    its allocation queued when the move is the one a whole-host job's start
    waits for, placed to starting, and the allocation is booked and its cancel
    not asked for; the allocation's row, at the version read, is then a
    precondition. Any other move is `txn` as it is. For the store."""
    var whole = (
        job.spec.needs.is_whole_host()
        and job.state == JobState.Placed
        and next == JobState.Starting
        and not job.cancel_requested
    )
    if not whole:
        return txn^
    var read = _read_allocation(core, job.id)
    if not read or read.value().allocation.step != AllocationStep.Booked:
        return txn^
    ref allocation = read.value().allocation
    var checked = txn^.check(
        allocation_key(job.id), Cond.version(read.value().version)
    )
    var message = DispatchMessage.new(DispatchKind.Start, allocation, at)
    return put_message(checked^, message, Cond.absent())


def queue_stop[
    S: Store, I: IdSource
](
    core: _Core[S, I],
    var txn: Txn,
    job: JobRecord,
    allocation: Optional[AllocationRecord],
    stop: Bool,
    at: StoreTime,
) raises JobStoreError -> Txn:
    """`txn`, which ends `job` (as read before it) or asks for its cancel, with
    the queue of `allocation`'s host brought in line when the allocation is
    live: its starts deleted, one not yet handed out at the version read (a
    claim in between makes the commit stale) and one handed out at no
    precondition, and, when `stop` (the end is the server's decision, not the
    host's report), a stop queued at `at` if the start may have reached the host
    and no stop is queued yet. The start may have reached it when it was handed
    out, when the job is starting or running, or when none is queued for a job
    whose start was due (a whole-host job's start is not due until it is
    starting) and whose cancel was not asked for before. For the store."""
    if not allocation or allocation.value().step == AllocationStep.Freed:
        return txn^
    ref live = allocation.value()
    var started = False
    var handed_out = False
    var stopped = False
    var queued = queue_of(core, live.host)
    for i in range(len(queued)):
        ref message = queued[i].message
        if message.allocation_id != live.allocation_id:
            continue
        if message.kind == DispatchKind.Start:
            started = True
            var sent = Bool(message.claimed_by)
            handed_out = handed_out or sent
            # A message's key is never used again, and a start handed out may
            # have reached the host whatever happens to it now: the stop below
            # is decided.
            var read = Cond.any()
            if not sent:
                read = Cond.version(queued[i].version)
            txn = txn^.delete(queued[i].key.copy(), read)
        else:
            stopped = True
    var due = not (job.spec.needs.is_whole_host() and job.state == JobState.Placed)
    var started_on_host = (
        job.state == JobState.Starting or job.state == JobState.Running
    )
    var reached = (
        handed_out
        or started_on_host
        or (not started and due and not job.cancel_requested)
    )
    if not (stop and reached and not stopped):
        return txn^
    var message = DispatchMessage.new(DispatchKind.Stop, live, at)
    return put_message(txn^, message, Cond.absent())


def stop_on_cancel[
    S: Store, I: IdSource
](
    core: _Core[S, I], var txn: Txn, job: JobRecord, at: StoreTime
) raises JobStoreError -> Txn:
    """`txn`, which asks for the cancel of `job` (as read before it), with its
    allocation's queue brought in line as `queue_stop` does for a decision of
    the server. For the store."""
    var read = _read_allocation(core, job.id)
    var allocation = Optional[AllocationRecord]()
    if read:
        var found = read.take()
        allocation = Optional[AllocationRecord](found.allocation.copy())
    return queue_stop(core, txn^, job, allocation, True, at)


def drop_messages[
    S: Store, I: IdSource
](
    core: _Core[S, I], var txn: Txn, jobs: List[JobRecord]
) raises JobStoreError -> Txn:
    """`txn` with every readable message of the jobs of `jobs` deleted, whatever
    claim it holds: the messages of jobs whose rows the retention sweep deletes.
    A job's messages are on the host of its last placement, the only one that
    can hold any. For the store."""
    var hosts = OrderedSet[HostId]()
    var ids = OrderedSet[JobId]()
    for i in range(len(jobs)):
        if jobs[i].host:
            _ = hosts.insert(jobs[i].host.value().copy())
        _ = ids.insert(jobs[i].id.copy())
    for h in range(len(hosts)):
        var queued = queue_of(core, hosts.key_at(h))
        for i in range(len(queued)):
            if ids.contains(queued[i].message.job):
                txn = txn^.delete(queued[i].key.copy(), Cond.any())
    return txn^
