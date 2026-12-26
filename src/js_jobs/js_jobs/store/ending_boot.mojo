# =============================================================================
# ending_boot.mojo: raising retention ends, deadline floors and mark deadlines
# at boot (design sections 6.7, step 7).
#
# The port of crates/js-jobs/src/store/ending.rs from `raise_deadlines_at_boot`
# on: `raise_deadlines_at_boot`, `raise_at_boot` and `raised_row`. The rest of
# the Rust file (the ends, the sweeps, the tick, `raise_said_again`) is in
# `ending.mojo`.
#
# Differences from the Rust code:
#   - Each `JobStore` method is a free function over the `_Core`.
#   - Rust's `Vec<(String, Txn)>` of rows to raise is two lists of the same
#     length, `keys` and `txns`; `raised_row` appends to them instead of
#     returning an `Option`.
#   - `Duration` arithmetic is nanosecond arithmetic (`BOOT_GRACE_NS`).
#   - `write_each` is the one of `written_write.mojo`
#     (`List[Txn] -> List[Bool]`).
# =============================================================================

from js_state import Cond, Store, StoreTime, Txn, Versioned

from ..codec.mark_fields import encode_mark
from ..error import JobStoreError
from ..ids import IdSource
from ..keys import ACTIVE, DUE, MARK, UNREAD_JOB, due_below
from ..record_rows import JobRecord, MarkRecord
from ..result import BOOT_GRACE_NS
from ..result_ops import digested_at_boot, floored_at_boot, raised_at_boot
from ._io import get_row, scan_prefix
from .callbacks import raise_callbacks_at_boot
from .core import _Core
from .ending import raise_said_again
from .index import IndexSpan, indexed_rows, put_job
from .marks import mark_at, marked_at_boot
from .jobs import job_at
from .written_write import write_each


def raise_deadlines_at_boot[
    S: Store, I: IdSource
](
    core: _Core[S, I], var txn: Txn, boot: StoreTime
) raises JobStoreError -> Txn:
    """`txn` with every stored retention end raised to at least `boot` plus
    `BOOT_GRACE_NS` (design section 6.7, step 7): an end earlier than that is
    put at that instant, and the job's row is written at the version read; a
    later end, and a job with none (one that has not ended), is left as it is.
    Nothing else of a record changes: its result, its state and its other times
    are kept. The raise is from the boot, never from the stored end plus the
    grace, so restarts in a loop do not stretch a window, and it never lowers an
    end. It runs before the first `tick`; the caller commits `txn`, which may
    carry the other deadlines it raises at the same boot. A row a later build
    wrote is left as it is. Raises `corrupt` when a row does not parse, and
    `store`."""
    var spans = List[IndexSpan]()
    spans.append(
        IndexSpan(
            String(DUE),
            Optional[String](due_below(boot.saturating_add(BOOT_GRACE_NS))),
        )
    )
    spans.append(IndexSpan.all(String(UNREAD_JOB)))
    var rows = indexed_rows(core, spans^)
    for i in range(len(rows)):
        var job = Optional[JobRecord]()
        try:
            job = Optional[JobRecord](job_at(core, rows[i].key, rows[i].row.value))
        except e:
            if e.is_unknown_row():
                continue
            raise e^
        var raised = raised_at_boot(job.value(), boot)
        if raised:
            txn = put_job(
                txn^,
                job.copy(),
                raised.value(),
                Cond.version(rows[i].row.version),
            )
    return txn^


def raise_at_boot[
    S: Store, I: IdSource
](core: _Core[S, I], boot: StoreTime) raises JobStoreError -> Int:
    """The boot of a server (design section 6.7, step 7), before the first tick:
    each stored retention end is raised as `raise_deadlines_at_boot` raises it,
    and each job that waits to be placed or to start (queued, placed or
    starting) gets a deadline floor of at least `boot` plus `BOOT_GRACE_NS`, the
    earliest instant its queue wait or its start timeout may end it. A floor is
    raised to that instant, never by it, so boots in a loop do not stretch a
    wait, and a later floor is kept. An ended job whose retention end is raised
    and whose row still holds its files' contents (one ended by a build that
    kept them) has them replaced by their digests in the same put. Only an ended
    job has a retention end or contents to replace and only a waiting one gets a
    floor, so no row is put twice. Each mark's deadline is raised to at least
    `boot` plus `BOOT_GRACE_NS`, so an outage longer than a hold gives up no hold
    at the first round; its exclusions keep their ends. Each pending callback's
    delivery deadline is raised the same way, and a pending callback row whose
    job row is gone (which only an older build's sweep leaves) is deleted on that
    job row being absent still. A row a later build wrote is left as it is.

    It reads the live jobs (by `idx/job/active/`), the ended jobs whose
    retention end is before the raise (by `idx/job/due/`, up to the raise's
    instant), the rows this build cannot read, the marks, and the pending
    callbacks with their jobs' rows: no ended job whose end is past the raise,
    and no callback whose delivery is over, so what a boot reads is set by the
    live rows and by the jobs whose window ended while no server ran, not by how
    many ended jobs the window keeps.

    Each row is raised in a transaction of its own, at the version read, many
    rows to a store batch: every raise is a maximum of that row alone, and
    nothing ties one row's to another's. A row another writer changed between
    its read and its commit (the serving server of a start-first update) loses
    alone, and is read again and decided again on what it holds now (nothing for
    a row gone or no longer below the raise), until its raise holds or it needs
    none. Nothing starts over and nothing waits: the rows are read once, and a
    row is read again only as often as another writer changed it in between.
    When rows were read again it logs one line with their count. Returns how
    many rows (jobs, marks and callbacks) it wrote; with none it commits
    nothing. Raises `corrupt` when a row does not parse, `too_large`, `store`.
    The rows raised before the error stay raised."""
    # The live jobs and, of the ended ones, those whose retention end the raise
    # moves: the boot reads no job whose end is past the raise, however many the
    # window keeps.
    var spans = List[IndexSpan]()
    spans.append(
        IndexSpan(
            String(DUE),
            Optional[String](due_below(boot.saturating_add(BOOT_GRACE_NS))),
        )
    )
    spans.append(IndexSpan.all(String(ACTIVE)))
    spans.append(IndexSpan.all(String(UNREAD_JOB)))
    var rows = indexed_rows(core, spans^)
    var marks = scan_prefix(core, String(MARK))
    for i in range(len(marks)):
        rows.append(marks[i].copy())
    var due_keys = List[String]()
    var due_txns = List[Txn]()
    for i in range(len(rows)):
        raised_row(core, rows[i].key, rows[i].row, boot, due_keys, due_txns)
    var written = 0
    var again = 0
    while len(due_txns) > 0:
        var sent = len(due_keys)
        var held = write_each(core, due_txns^)
        due_txns = List[Txn]()
        var lost = List[String]()
        for i in range(min(sent, len(held))):
            if not held[i]:
                lost.append(due_keys[i].copy())
        written += sent - len(lost)
        again += len(lost)
        due_keys = List[String]()
        for i in range(len(lost)):
            var row = get_row(core, lost[i])
            if row:
                raised_row(core, lost[i], row.value(), boot, due_keys, due_txns)
    var callbacks = raise_callbacks_at_boot(core, boot)
    raise_said_again(core, again + callbacks[1])
    return written + callbacks[0]


def raised_row[
    S: Store, I: IdSource
](
    core: _Core[S, I],
    key: String,
    row: Versioned,
    boot: StoreTime,
    mut keys: List[String],
    mut txns: List[Txn],
) raises JobStoreError:
    """Appends to `keys` and `txns`, when the row `row` at `key` (a job's row or
    a mark's, by its key) needs a raise for a boot at `boot`, the key and the
    transaction that raises it at the version read; appends nothing when the row
    needs no raise or is one a later build wrote."""
    var cond = Cond.version(row.version)
    if key.startswith(String(MARK)):
        var mark = Optional[MarkRecord]()
        try:
            mark = Optional[MarkRecord](mark_at(key, row.value))
        except e:
            if e.is_unknown_row():
                return
            raise e^
        var later = marked_at_boot(mark.value(), boot)
        if not later:
            return
        var txn = Txn().put(key.copy(), encode_mark(later.value()), cond)
        keys.append(key.copy())
        txns.append(txn^)
        return
    var job = Optional[JobRecord]()
    try:
        job = Optional[JobRecord](job_at(core, key, row.value))
    except e:
        if e.is_unknown_row():
            return
        raise e^
    var made = Optional[JobRecord]()
    var raised = raised_at_boot(job.value(), boot)
    if raised:
        made = digested_at_boot(raised.value())
        if not made:
            made = raised^
    else:
        made = floored_at_boot(job.value(), boot)
        if not made:
            made = digested_at_boot(job.value())
    if made:
        var txn = put_job(Txn(), job.copy(), made.value(), cond)
        keys.append(key.copy())
        txns.append(txn^)
