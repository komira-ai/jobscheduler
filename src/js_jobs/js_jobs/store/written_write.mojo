# =============================================================================
# written_write.mojo: the writes of the job tables that give a `Step`
# (`write_stepped`, `write_stamped`, `stepped`), the batched write
# (`write_each`), and the readings of where the writes stand (`written`,
# `tables_head`).
#
# The port of the methods of crates/js-jobs/src/store/written.rs. The sending
# itself (the guard's check, the row count, the wakes, the store call, the
# count of the write, the notices) is `send_txn`, `stamped_run` and `send_group`
# of `_io.mojo`; what is here is what Rust does with their answers.
#
# Differences from the Rust code:
#   - Each `JobStore` method is a free function over the store's `_Core`.
#   - `write_stamped` takes the `Stamped` adapter (made by `stamped` of
#     `_io.mojo` around the caller's `StampedBuild`) and answers the `Stepped`;
#     what the build made beside its transaction (Rust's `T`) is read from
#     `run.inner` afterwards, the last build winning as in Rust.
#   - A `SpinMutex` has no guard that releases on `?`: `tables_head` holds the
#     heads cell only across the read of the feed, whose failure it swallows, so
#     it unlocks on its single path out. The store's head is read before the
#     lock, as in Rust, so a failure of that read leaves the heads as they
#     were.
#   - `write`, `write_node`, `commit` and `tell` are in `_io.mojo`, shared by
#     every topic module; they are not repeated here.
# =============================================================================

from js_state import Changes, Outcome, Revision, Store, Txn

from ..error import JobStoreError
from ..ids import IdSource
from ._io import (
    StampedBuild,
    Stamped,
    head,
    refuse_moved,
    send_group,
    send_txn,
    stamped_run,
)
from .core import _Core
from .written import FEED_PAGE, GROUP, Step, Stepped, Written, is_table


def write_stepped[
    S: Store, I: IdSource
](core: _Core[S, I], var txn: Txn) raises JobStoreError -> Stepped:
    """Sends `txn` to the store and counts it (`written`): the one way this job
    store writes the job tables once it is made, but for `place_claimed`. A
    commit comes with the `Step` it made, and is told of (`tell`) when it asks
    for a wake.

    A guarded view adds the check of its node row to `txn`, and a conflict on
    that row is `node_moved`. A job store that is not guarded sends `txn` as it
    is. For the store."""
    var sent = send_txn(core, txn^)
    return stepped(core, sent.outcome, sent.writes, sent.rows)


def write_stamped[
    S: Store, I: IdSource, B: StampedBuild
](core: _Core[S, I], mut run: Stamped[B]) raises JobStoreError -> Stepped:
    """`write_stepped` of the transaction the builder inside `run` makes from
    the store's clock as the transaction reads it (`Store.txn_stamped`), with
    what the builder made beside it left in `run.inner` (the record the
    transaction writes, stamped with that reading). When the store runs the
    transaction again, the builder is called again and its last answer is the
    one kept. Make `run` with `stamped(core, builder)` of `_io.mojo`.

    Raises what the builder failed with, and nothing is written; as for
    `write_stepped`. For the store."""
    var sent = stamped_run(core, run)
    return stepped(core, sent.outcome, sent.writes, sent.rows)


def stepped[
    S: Store, I: IdSource
](
    core: _Core[S, I],
    answer: Outcome,
    writes: UInt64,
    rows: Optional[UInt64],
) raises JobStoreError -> Stepped:
    """The answer of a write that `writes` writes came before, of a transaction
    of `rows` rows: a commit with its `Step`, or the conflict as
    `refuse_moved` judges it (`node_moved` when the guard's node row has
    moved). For the store."""
    if answer.is_ok():
        var step = Step(
            core.instance,
            writes,
            answer.commit().revision.copy(),
            rows.copy(),
        )
        return Stepped(answer.copy(), Optional[Step](step^))
    var conflict = refuse_moved(core, answer.conflict())
    return Stepped(Outcome.err(conflict^), Optional[Step]())


def write_each[
    S: Store, I: IdSource
](core: _Core[S, I], var txns: List[Txn]) raises JobStoreError -> List[Bool]:
    """Commits each transaction of `txns`, in order, on its own preconditions,
    `GROUP` to a store batch (`Store.apply_batch`: one round trip and one sync
    for the batch), and answers, for each in order, whether it committed. Each
    counts as one write (`written`) and carries a guarded view's check of its
    node row. A lost precondition loses that transaction alone: the others of
    its batch commit.

    Raises `node_moved` on a guarded view whose node row moved; `store`. For
    the store."""
    var held = List[Bool]()
    var at = 0
    var total = len(txns)
    while at < total:
        var stop = at + GROUP
        if stop > total:
            stop = total
        var batch = List[Txn]()
        for i in range(at, stop):
            batch.append(txns[i].copy())
        at = stop
        var answers = send_group(core, batch^)
        for i in range(len(answers)):
            if answers[i].is_ok():
                held.append(True)
            else:
                _ = refuse_moved(core, answers[i].conflict())
                held.append(False)
    return held^


def written[
    S: Store, I: IdSource
](core: _Core[S, I]) raises JobStoreError -> Written:
    """Where this job store's writes of the job tables stand, and where the
    store's head stood at the last commit that changed a job table: each
    transaction it sends counts once, after the store answered it, whether it
    committed, conflicted or failed (a failed commit may still have landed),
    except a write of a host's node row alone; and the head is taken from the
    store's head, moved only when the feed's rows since the last reading hold a
    key that is not a node row (`tables_head`). The tables change only through
    such a commit, so when two readings are equal the tables held the same rows
    at both, while the heartbeats' node writes leave a reading as it was. A
    store that does not tell its head (`Store.head`) is one only this process
    writes, and its own writes are the count. The write count is kept in memory
    and starts again with each job store; the head is one small read, and a
    page of the feed when it moved.

    Raises `store` when the store's head cannot be read."""
    var writes = core.writes_load()
    var tables = tables_head(core)
    return Written(core.instance, writes, tables^)


def tables_head[
    S: Store, I: IdSource
](core: _Core[S, I]) raises JobStoreError -> Optional[Revision]:
    """The store's head at the last commit that changed a job table, as far as
    the store's feed tells, or empty for a store that tells no head. When the
    head moved since the last reading, the feed's rows since are read: a page
    whose every row is a node row or a row of the learned sizes leaves the
    answer as it was; a row of any other key, more rows than one page, or a
    feed that cannot be read (trimmed past the last reading) moves it to the
    head now. Only ever moved too often, never too seldom: a reader then reads
    the tables again for nothing. For the store."""
    var tip = head(core)
    if not tip:
        return Optional[Revision]()
    var target = tip.value()
    core.lock_heads()
    var seen = core.shared[].heads.value.seen.copy()
    var moved = False
    if not seen:
        moved = True
    elif seen.value() != target:
        var page = Optional[Changes]()
        try:
            page = Optional[Changes](
                core.store[].changes(seen.value(), FEED_PAGE)
            )
        except:
            page = Optional[Changes]()
        if not page:
            moved = True
        else:
            ref rows = page.value().rows
            for i in range(len(rows)):
                if is_table(rows[i].key):
                    moved = True
            if page.value().cursor < target:
                moved = True
    if moved:
        core.shared[].heads.value.tables = Optional[Revision](target.copy())
    core.shared[].heads.value.seen = Optional[Revision](target.copy())
    var tables = core.shared[].heads.value.tables.copy()
    core.unlock_heads()
    return tables^
