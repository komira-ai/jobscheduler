# =============================================================================
# indexing.mojo: the open's index work and the tick's pass over the whole
# tables, which together keep a server's start from reading the history the
# windows keep.
#
# The port of crates/js-jobs/src/store/indexing.rs. An open reads the store's
# `meta/jobs/indexes` row and runs the backfill of the live spaces
# (`backfill_live`): the entries and rows of live jobs and allocations, and no
# others. When the row names this build's index layout (`keys.index_layout`),
# that is all there is to do. When it does not, the full backfill and the digest
# of the files' contents an ended row of an old build may still hold are left to
# the tick: `PASS_PAGES` pages of `SWEEP_BATCH` rows a tick, over the job table,
# then the allocation table, then the index spaces, each page committed in
# transactions of its own rows, and the layout row written once the last page is
# done. The first job store to open a store writes the row beside the schema row
# when the store holds no job, allocation or index row.
#
# The pass's place is kept in memory: a server that restarts before it ends
# starts it again from the start, which reads again what was read and writes
# nothing that is already right.
#
# Differences from the Rust code:
#   - `Pass` and `Stage` (with the `Sweeps` that holds the pass) live in
#     `store/core.mojo`, so that no module needs another to reach them; the
#     methods of `Stage` are the functions `stage_prefix`, `stage_start`,
#     `stage_after`, `stage_page` and `stage_after_page` here.
#   - `first_open` takes the store itself (Rust's `&dyn Store`) as a generic
#     `S: Store`, and turns a `StoreError` into a `JobStoreError`.
#   - `digest_puts` takes the core, so that each row it decodes is counted.
# =============================================================================

from js_state import (
    Cond,
    Entry,
    ResumeToken,
    ScanRange,
    Store,
    Txn,
    Versioned,
)

from ..codec.core import be_u32
from ..codec.job_row import encode_job
from ..error import JobStoreError
from ..ids import IdSource
from ..keys import (
    ALLOCATION,
    INDEX,
    INDEXED,
    JOB,
    SCHEMA,
    index_layout,
    job as job_key,
)
from ..record_rows import JobRecord
from ..result import SWEEP_BATCH
from ..result_ops import digested_at_boot
from ._io import decode_job_counted, get_row, scan_range, write
from .core import Pass, Stage, _Core
from .index_backfill import backfill_live, mend_entries, mend_rows
from .written_write import write_each

# The most pages of the pass over the tables one tick reads.
comptime PASS_PAGES: Int = 4


def _bytes(text: String) -> List[UInt8]:
    """The UTF-8 bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


# -- the stages of the pass ---------------------------------------------------------


def stage_prefix(stage: Stage) -> String:
    """The prefix `stage` reads."""
    if stage == Stage.Jobs:
        return String(JOB)
    if stage == Stage.Allocations:
        return String(ALLOCATION)
    return String(INDEX)


def stage_start(stage: Stage) -> Pass:
    """The pass from the start of `stage`."""
    return Pass.running(stage, Optional[ResumeToken]())


def stage_after(stage: Stage) -> Pass:
    """The pass after the last page of `stage`."""
    if stage == Stage.Jobs:
        return stage_start(Stage.Allocations)
    if stage == Stage.Allocations:
        return stage_start(Stage.Entries)
    return Pass.done()


def stage_page(stage: Stage, resume: Optional[ResumeToken]) -> ScanRange:
    """The scan of `stage`'s page: from its start, or past `resume`."""
    var scan = ScanRange.new(stage_prefix(stage), SWEEP_BATCH)
    if resume:
        return scan.resume(resume.value())
    return scan^


def stage_after_page(stage: Stage, var resume: Optional[ResumeToken]) -> Pass:
    """The pass after a page of `stage` that ended at `resume` (nothing: the
    stage's last)."""
    if resume:
        return Pass.running(stage, resume^)
    return stage_after(stage)


def pass_for(marked: Optional[Versioned]) -> Pass:
    """Where the tick's pass starts on a store whose layout row is `marked`:
    done when the row holds this build's layout, else at the start of the job
    table. For the store."""
    if marked and marked.value().value == _bytes(index_layout()):
        return Pass.done()
    return stage_start(Stage.Jobs)


def first_open[
    S: Store
](store: S, schema: UInt32) raises JobStoreError -> Txn:
    """The commit of the first job store to open `store` (one with no schema
    row): the schema row at `schema` on its absence, and, when the store has no
    job, allocation or index row to pass over (one key of each is read), this
    build's layout row beside it. For the store."""
    var mark = Txn().put(String(SCHEMA), be_u32(schema), Cond.absent())
    var prefixes = [String(JOB), String(ALLOCATION), String(INDEX)]
    for i in range(len(prefixes)):
        try:
            var page = store.scan_range(ScanRange.new(prefixes[i], 1))
            if len(page.rows) > 0:
                return mark^
        except e:
            raise JobStoreError.store(e)
    return mark^.put(String(INDEXED), _bytes(index_layout()), Cond.any())


# -- the open and the tick ----------------------------------------------------------


def open_indexes[
    S: Store, I: IdSource
](core: _Core[S, I]) raises JobStoreError:
    """The open's index work: the backfill of the live spaces, and where the
    tick's pass over the tables starts. For the store."""
    var pass_ = pass_for(get_row(core, String(INDEXED)))
    _ = backfill_live(core)
    var sweeps = core.sweeps_get()
    sweeps.pass_ = pass_^
    core.sweeps_set(sweeps^)


def index_pass[
    S: Store, I: IdSource
](core: _Core[S, I]) raises JobStoreError:
    """The tick's share of the pass over the tables: up to `PASS_PAGES` pages,
    its place kept after each, and the layout row written when the last page is
    done. For the store."""
    var start = core.sweeps_get()
    var pass_ = start.pass_.copy()
    for _ in range(PASS_PAGES):
        if not pass_.is_running:
            break
        pass_ = pass_page(core, pass_.stage, pass_.resume)
        var sweeps = core.sweeps_get()
        sweeps.pass_ = pass_.copy()
        core.sweeps_set(sweeps^)


def pass_page[
    S: Store, I: IdSource
](
    core: _Core[S, I], stage: Stage, resume: Optional[ResumeToken]
) raises JobStoreError -> Pass:
    """One page of `stage` from its start or past `resume`, its rows mended and
    committed, and where the pass goes on from. For the store."""
    var page = scan_range(core, stage_page(stage, resume))
    if stage == Stage.Jobs:
        digest_rows(core, page.rows)
        mend_rows(core, page.rows)
    elif stage == Stage.Allocations:
        mend_rows(core, page.rows)
    else:
        var keys = List[String]()
        for i in range(len(page.rows)):
            keys.append(page.rows[i].key.copy())
        mend_entries(core, keys)
    var next = stage_after_page(stage, page.resume.copy())
    if next.is_done():
        var mark = Txn().put(
            String(INDEXED), _bytes(index_layout()), Cond.any()
        )
        # An unconditional put has no precondition to lose.
        _ = write(core, mark^)
    return next^


def digest_rows[
    S: Store, I: IdSource
](core: _Core[S, I], rows: List[Entry]) raises JobStoreError:
    """Replaces by their digests the files' contents each ended job of `rows`
    still holds (`digest_puts`), each row in a transaction of its own. For the
    store."""
    var txns = digest_puts(core, rows)
    _ = write_each(core, txns^)


def digest_puts[
    S: Store, I: IdSource
](core: _Core[S, I], rows: List[Entry]) raises JobStoreError -> List[Txn]:
    """The puts that replace by their digests the files' contents each ended
    job of `rows` still holds (a row an old build ended), each at the version
    read: a row another writer changed in between is left to that writer, which
    writes no contents of an ended job. A row this build cannot read is left as
    it is. For the store."""
    var txns = List[Txn]()
    for i in range(len(rows)):
        var key = rows[i].key.copy()
        var job = _job_of(core, key, rows[i].row.value)
        if not job:
            continue
        var digested = digested_at_boot(job.value())
        if digested:
            txns.append(
                Txn().put(
                    key^,
                    encode_job(digested.value()),
                    Cond.version(rows[i].row.version),
                )
            )
    return txns^


def _job_of[
    S: Store, I: IdSource
](core: _Core[S, I], key: String, value: List[UInt8]) -> Optional[JobRecord]:
    """The job a row holds, nothing when this build cannot read it or it is
    under another job's key (`job_at` of Rust, whose error is not wanted)."""
    try:
        var job = decode_job_counted(core, value)
        if job_key(job.id) == key:
            return Optional[JobRecord](job^)
    except:
        pass
    return Optional[JobRecord]()
